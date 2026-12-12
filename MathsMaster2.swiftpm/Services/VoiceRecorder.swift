import Foundation
import Observation

/// BISECT BUILD STUB: no AVFoundation / AVFAudio. Same API surface as the real recorder; recording is disabled.
@MainActor
@Observable
final class VoiceRecorder {
    enum State: Equatable {
        case idle
        case recording
        case transcribing
    }

    static let maxRecordingSeconds = 120

    private(set) var state: State = .idle
    private(set) var elapsedSeconds: Int = 0
    private(set) var audioLevel: Double = 0
    var lastError: String?

    static var hasMicrophoneUsageDescription: Bool { false }

    var isRecording: Bool { state == .recording }
    var isTranscribing: Bool { state == .transcribing }
    var formattedElapsed: String { "0:00" }

    func startRecording() async -> Bool {
        lastError = "Voice recording disabled in bisect build"
        return false
    }

    func stopAndTranscribe(contextHint: String? = nil) async -> String? { nil }

    func cancel() {}
}
