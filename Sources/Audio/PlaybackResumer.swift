import Foundation

/// Restarts what the earbuds paused when they were taken out.
///
/// The buds send the Mac a Pause as soon as one of them leaves the ear, so by
/// the time the sound has moved to the speakers the video has stopped. Only a
/// pause that coincides with a bud coming out is undone: something the user
/// had paused before stays paused.
///
/// What is playing, and since when it has been paused, is only known to the
/// private MediaRemote framework, which answers Apple's own binaries and not
/// us — hence the script run through `osascript`.
enum PlaybackResumer {
    /// How far the pause may be from a removal: the buds send it a moment
    /// before they report the new placement.
    private static let before: TimeInterval = 1
    private static let after: TimeInterval = 1.5
    /// A bud taken out long before the other is a pause the user wanted.
    private static let pairWindow: TimeInterval = 10

    /// The removals that belong to the gesture that ended with the last one.
    static func gesture(_ removals: [Date]) -> [Date] {
        guard let last = removals.max() else { return [] }
        return removals.filter { last.timeIntervalSince($0) <= pairWindow }
    }

    static func resumeIfPaused(byRemovals removals: [Date]) {
        #if !APPSTORE
        let times = gesture(removals)
        guard !times.isEmpty else { return }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-l", "JavaScript", "-e", script, "\(before)", "\(after)"]
            + times.map { "\($0.timeIntervalSince1970)" }
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        process.terminationHandler = { _ in
            let text = String(decoding: output.fileHandleForReading.availableData, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            DiagnosticsLog.shared.log("playback: \(text)")
        }
        do { try process.run() } catch {
            DiagnosticsLog.shared.log("playback: couldn't run osascript: \(error)")
        }
        #endif
    }

    private static let script = """
    function run(argv) {
      ObjC.import('Foundation');
      $.NSBundle.bundleWithPath('/System/Library/PrivateFrameworks/MediaRemote.framework').load;
      const request = $.NSClassFromString('MRNowPlayingRequest');
      if (request.localIsPlaying) return 'already playing';
      const item = request.localNowPlayingItem;
      if (item.isNil() || item.nowPlayingInfo.isNil()) return 'nothing to resume';
      const stamp = item.nowPlayingInfo.objectForKey('kMRMediaRemoteNowPlayingInfoTimestamp');
      if (stamp.isNil()) return 'nothing to resume';
      const [before, after, ...removals] = argv.map(Number);
      const offsets = removals.map(t => stamp.timeIntervalSince1970 - t);
      const detail = ' (paused ' + offsets.map(o => o.toFixed(2)).join(', ') + 's from removal)';
      if (!offsets.some(o => o >= -before && o <= after)) return 'left paused' + detail;
      ObjC.bindFunction('MRMediaRemoteSendCommand', ['bool', ['int', 'id']]);
      return ($.MRMediaRemoteSendCommand(0, $()) ? 'resumed' : 'resume refused') + detail;
    }
    """
}
