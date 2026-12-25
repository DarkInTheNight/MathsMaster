import Foundation

/// Pure rules for voice dictation, kept in Core so they are unit-testable.
enum VoiceRecordingPolicy {
    /// Safety ceiling only (an abandoned mic must not fill the disk overnight): 30 minutes.
    /// Reaching it auto-stops and transcribes the whole recording; it never discards audio.
    static let maxRecordingSeconds = 1800
    /// Transcription request timeout: the server chunks long recordings, which takes a while.
    static let transcribeTimeout: TimeInterval = 300

    /// `M:SS` (`0:07`, `1:42`, `12:34`).
    static func formatElapsed(_ seconds: Int) -> String {
        let s = max(0, seconds)
        return String(format: "%d:%02d", s / 60, s % 60)
    }

    /// True once the safety ceiling is reached (and only then: 2 minutes is not special).
    static func shouldAutoStop(elapsedSeconds: Int) -> Bool {
        elapsedSeconds >= maxRecordingSeconds
    }
}
