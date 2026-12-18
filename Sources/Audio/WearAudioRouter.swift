import CoreAudio
import Foundation

/// Moves the Mac's sound to the built-in speakers while neither earbud is worn,
/// and back to the earbuds once one is.
///
/// macOS keeps playing into Galaxy Buds that are lying on the desk: it only
/// looks at whether they are connected. The buds do report where each side is,
/// so the manager feeds that in here and this class changes the default output.
@MainActor
final class WearAudioRouter {
    enum Output { case buds, speakers, other }
    enum Action { case none, toSpeakers, toBuds }

    private static let enabledKey = "speakersWhenNotWorn"
    private static let resumesKey = "resumePlaybackWhenNotWorn"
    private static let movedKey = "speakersWhenNotWorn.moved"

    /// On unless the user turned it off.
    var isEnabled: Bool {
        get { UserDefaults.standard.object(forKey: Self.enabledKey) as? Bool ?? true }
        set {
            UserDefaults.standard.set(newValue, forKey: Self.enabledKey)
            if !newValue { movedFromBuds = false }
            evaluate()
        }
    }

    /// Opt-in: also restart what the buds paused on their way out.
    var resumesPlayback: Bool {
        get { UserDefaults.standard.bool(forKey: Self.resumesKey) }
        set { UserDefaults.standard.set(newValue, forKey: Self.resumesKey) }
    }

    /// True while the sound is on the speakers because of us, so that wearing
    /// the buds never overrides an output the user picked by hand. Persisted:
    /// macOS remembers our switch as a preference for the speakers and may not
    /// pick the buds by itself the next time they connect.
    private var movedFromBuds: Bool {
        get { UserDefaults.standard.bool(forKey: Self.movedKey) }
        set { UserDefaults.standard.set(newValue, forKey: Self.movedKey) }
    }

    /// Dashed uppercase address, the prefix of the buds' CoreAudio device UID
    /// ("A8-D1-62-00-00-00:output").
    private var budsUIDPrefix: String?
    /// nil while unknown: not connected, or no placement reported yet.
    private var worn: Bool?
    private var left = BudsStatus.Placement.unknown
    private var right = BudsStatus.Placement.unknown
    private var leftRemoved: Date?
    private var rightRemoved: Date?
    private var pendingMove: Task<Void, Never>?
    private var isListening = false
    /// Taking a bud out to adjust it shouldn't make the speakers blare.
    private let removalDelay: Duration = .seconds(1)

    // MARK: - Input

    func start() {
        guard !isListening else { return }
        isListening = true
        // The default output changes when macOS picks the buds on connect or the
        // user picks a device; the device list, when the buds' audio comes up
        // after their control channel did.
        for selector in [kAudioHardwarePropertyDefaultOutputDevice, kAudioHardwarePropertyDevices] {
            var address = Self.address(selector)
            AudioObjectAddPropertyListenerBlock(
                AudioObjectID(kAudioObjectSystemObject), &address, .main
            ) { [weak self] _, _ in
                MainActor.assumeIsolated { self?.evaluate() }
            }
        }
    }

    func update(address: String?, left: BudsStatus.Placement, right: BudsStatus.Placement) {
        budsUIDPrefix = address.map {
            $0.uppercased().replacingOccurrences(of: ":", with: "-")
        }
        if (left, right) != (self.left, self.right) {
            DiagnosticsLog.shared.log("placement: left \(left), right \(right)")
        }
        if self.left == .wearing, left != .wearing { leftRemoved = Date() }
        if self.right == .wearing, right != .wearing { rightRemoved = Date() }
        self.left = left
        self.right = right
        worn = Self.worn(left: left, right: right)
        evaluate()
    }

    /// The control channel is gone, so nobody tells us where the buds are.
    func reset() {
        (left, right, worn) = (.unknown, .unknown, nil)
        (leftRemoved, rightRemoved) = (nil, nil)
        budsUIDPrefix = nil
        evaluate()
    }

    // MARK: - Decision

    /// Whether a bud is worn, or nil when neither side says where it is.
    nonisolated static func worn(
        left: BudsStatus.Placement, right: BudsStatus.Placement
    ) -> Bool? {
        if left == .wearing || right == .wearing { return true }
        return left == .unknown && right == .unknown ? nil : false
    }

    nonisolated static func action(
        worn: Bool?, current: Output, movedFromBuds: Bool
    ) -> Action {
        switch (worn, current) {
        case (false, .buds): .toSpeakers
        case (true, .speakers) where movedFromBuds: .toBuds
        default: .none
        }
    }

    private func evaluate() {
        guard isEnabled, worn != nil else { return cancelPendingMove() }
        let current = currentOutput()
        // The user (or macOS) chose something else, or the buds already have
        // the sound back: there is nothing left for us to undo.
        if movedFromBuds, current == .other || (current == .buds && worn == true) {
            movedFromBuds = false
        }
        switch Self.action(worn: worn, current: current, movedFromBuds: movedFromBuds) {
        case .none:
            cancelPendingMove()
        case .toBuds:
            cancelPendingMove()
            // Not there yet when the control channel beats the audio link; the
            // device-list listener brings us back here.
            guard let buds = budsDevice() else { return }
            if setDefaultOutput(buds, label: "earbuds (worn)") { movedFromBuds = false }
        case .toSpeakers:
            guard pendingMove == nil else { return }
            pendingMove = Task { [weak self, removalDelay] in
                try? await Task.sleep(for: removalDelay)
                guard !Task.isCancelled else { return }
                self?.moveToSpeakers()
            }
        }
    }

    private func moveToSpeakers() {
        pendingMove = nil
        guard isEnabled,
              Self.action(worn: worn, current: currentOutput(), movedFromBuds: movedFromBuds)
                == .toSpeakers
        else { return }
        guard let speakers = speakersDevice() else {
            DiagnosticsLog.shared.log("audio: no built-in speakers to switch to")
            return
        }
        guard setDefaultOutput(speakers, label: "Mac speakers (not worn)") else { return }
        movedFromBuds = true
        if resumesPlayback {
            PlaybackResumer.resumeIfPaused(
                byRemovals: [leftRemoved, rightRemoved].compactMap { $0 })
        }
    }

    private func cancelPendingMove() {
        pendingMove?.cancel()
        pendingMove = nil
    }

    // MARK: - CoreAudio

    private func currentOutput() -> Output {
        var device = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var address = Self.address(kAudioHardwarePropertyDefaultOutputDevice)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device) == noErr
        else { return .other }
        if isBuds(device) { return .buds }
        return device == speakersDevice() ? .speakers : .other
    }

    private func budsDevice() -> AudioDeviceID? {
        Self.outputDevices().first(where: isBuds)
    }

    private func isBuds(_ device: AudioDeviceID) -> Bool {
        guard let budsUIDPrefix, let uid = Self.uid(of: device) else { return false }
        return uid.uppercased().hasPrefix(budsUIDPrefix)
    }

    /// The speakers by their well-known UID; a Mac that names them differently
    /// falls back to its first built-in output.
    private func speakersDevice() -> AudioDeviceID? {
        let devices = Self.outputDevices()
        return devices.first { Self.uid(of: $0) == "BuiltInSpeakerDevice" }
            ?? devices.first { Self.transport(of: $0) == kAudioDeviceTransportTypeBuiltIn }
    }

    private func setDefaultOutput(_ device: AudioDeviceID, label: String) -> Bool {
        var device = device
        var address = Self.address(kAudioHardwarePropertyDefaultOutputDevice)
        let result = AudioObjectSetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil,
            UInt32(MemoryLayout<AudioDeviceID>.size), &device)
        DiagnosticsLog.shared.log(
            "audio: output to \(label)\(result == noErr ? "" : " failed, status \(result)")")
        return result == noErr
    }

    private static func address(
        _ selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
    ) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    private static func outputDevices() -> [AudioDeviceID] {
        let system = AudioObjectID(kAudioObjectSystemObject)
        var address = address(kAudioHardwarePropertyDevices)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr
        else { return [] }
        var devices = [AudioDeviceID](
            repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &devices) == noErr
        else { return [] }
        // The list may have shrunk between the two calls.
        return devices.prefix(Int(size) / MemoryLayout<AudioDeviceID>.size).filter { device in
            var streams = Self.address(
                kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeOutput)
            var streamsSize: UInt32 = 0
            return AudioObjectGetPropertyDataSize(device, &streams, 0, nil, &streamsSize) == noErr
                && streamsSize > 0
        }
    }

    private static func uid(of device: AudioDeviceID) -> String? {
        var address = address(kAudioDevicePropertyDeviceUID)
        var uid: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &uid) == noErr
        else { return nil }
        return uid?.takeRetainedValue() as String?
    }

    private static func transport(of device: AudioDeviceID) -> UInt32? {
        var address = address(kAudioDevicePropertyTransportType)
        var transport: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &transport) == noErr
        else { return nil }
        return transport
    }
}
