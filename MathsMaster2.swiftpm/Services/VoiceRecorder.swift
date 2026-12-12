import AVFoundation
import Foundation
import Observation

/// Lightweight microphone recorder (16 kHz mono AAC `.m4a`) with live pulse metering and
/// 1-tap transcription via `VPSClient.transcribeAudio(data:mediaType:contextHint:)`.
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
    /// Normalized 0...1 input loudness for the live recording pulse ring.
    private(set) var audioLevel: Double = 0
    var lastError: String?

    @ObservationIgnored private var recorder: AVAudioRecorder?
    @ObservationIgnored private var recordingURL: URL?
    @ObservationIgnored private var meterTask: Task<Void, Never>?
    @ObservationIgnored private var startedAt: Date?

    static var hasMicrophoneUsageDescription: Bool {
        guard let text = Bundle.main.object(forInfoDictionaryKey: "NSMicrophoneUsageDescription") as? String else { return false }
        return !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var isRecording: Bool { state == .recording }
    var isTranscribing: Bool { state == .transcribing }

    var formattedElapsed: String {
        let mins = elapsedSeconds / 60
        let secs = elapsedSeconds % 60
        return String(format: "%d:%02d", mins, secs)
    }

    /// Requests microphone permission if needed and begins recording compact 16 kHz mono AAC `.m4a`.
    func startRecording() async -> Bool {
        guard state == .idle else { return false }
        lastError = nil

        // Without an NSMicrophoneUsageDescription in Info.plist, iOS terminates the app the moment it asks for the
        // microphone. Package.swift deliberately declares no capabilities (v0.16-v0.18's `.microphone(purposeString:)`
        // coincided with Playgrounds 4.7 build failures), so unless the owner adds Microphone under Playgrounds'
        // App Settings > Capabilities, show a message instead of crashing.
        guard Self.hasMicrophoneUsageDescription else {
            lastError = "Microphone isn't enabled for this build. In Playgrounds: App Settings › Capabilities › Microphone."
            return false
        }

        let granted = await ensureMicrophonePermission()
        guard granted else {
            lastError = "Microphone access is off. Enable Microphone for MathsMaster in Settings."
            return false
        }

        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("mm-voice-\(UUID().uuidString).m4a")

        let settings: [String: Any] = [
            AVFormatIDKey: Int(kAudioFormatMPEG4AAC),
            AVSampleRateKey: 16_000.0,
            AVNumberOfChannelsKey: 1,
            AVEncoderAudioQualityKey: AVAudioQuality.medium.rawValue,
            AVEncoderBitRateKey: 32_000,
        ]

        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.record, mode: .spokenAudio)
            try session.setActive(true)

            let rec = try AVAudioRecorder(url: fileURL, settings: settings)
            rec.isMeteringEnabled = true
            guard rec.prepareToRecord(), rec.record() else {
                try? FileManager.default.removeItem(at: fileURL)
                try? session.setActive(false, options: .notifyOthersOnDeactivation)
                lastError = "Couldn't start the microphone."
                return false
            }

            recorder = rec
            recordingURL = fileURL
            startedAt = Date()
            elapsedSeconds = 0
            audioLevel = 0.2
            state = .recording
            startMeteringLoop()
            return true
        } catch {
            try? FileManager.default.removeItem(at: fileURL)
            lastError = "Couldn't start recording: \(error.localizedDescription)"
            return false
        }
    }

    /// Stops recording, uploads the `.m4a` audio to the VPS transcription endpoint, and returns the text.
    func stopAndTranscribe(contextHint: String? = nil) async -> String? {
        guard state == .recording else { return nil }
        let audioData = finishRecordingAndReadBytes()
        guard let audioData, !audioData.isEmpty else {
            state = .idle
            lastError = "Recording was empty — try speaking a little closer to the mic."
            return nil
        }

        state = .transcribing
        lastError = nil
        defer { state = .idle }

        do {
            let client = try VPSConnection.shared.makeClient()
            let response = try await client.transcribeAudio(
                data: audioData,
                mediaType: "audio/m4a",
                contextHint: contextHint
            )
            let cleaned = response.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if cleaned.isEmpty {
                lastError = "No speech was detected in that recording."
                return nil
            }
            return cleaned
        } catch {
            let vpsError = VPSError.from(error)
            lastError = vpsError.userMessage
            AppLog.shared.error("Voice transcription failed: \(vpsError.userMessage)")
            return nil
        }
    }

    /// Cancels an active recording and cleans up temporary audio files without calling the server.
    func cancel() {
        // Called from every `TextEntryField.onDisappear`: do nothing (and never touch AVAudioSession) unless a
        // recording is actually in progress.
        guard state == .recording || recorder != nil || recordingURL != nil else { return }
        meterTask?.cancel()
        meterTask = nil
        recorder?.stop()
        recorder = nil
        if let url = recordingURL {
            try? FileManager.default.removeItem(at: url)
        }
        recordingURL = nil
        startedAt = nil
        elapsedSeconds = 0
        audioLevel = 0
        if state == .recording {
            state = .idle
        }
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    private func finishRecordingAndReadBytes() -> Data? {
        meterTask?.cancel()
        meterTask = nil
        recorder?.stop()
        recorder = nil
        startedAt = nil
        audioLevel = 0
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)

        guard let url = recordingURL else { return nil }
        recordingURL = nil
        defer { try? FileManager.default.removeItem(at: url) }
        return try? Data(contentsOf: url)
    }

    private func startMeteringLoop() {
        meterTask?.cancel()
        meterTask = Task { @MainActor [weak self] in
            while let self, self.state == .recording, !Task.isCancelled {
                if let rec = self.recorder {
                    rec.updateMeters()
                    let db = Double(rec.averagePower(forChannel: 0))
                    // Map -55 dB ... -5 dB cleanly onto 0.1 ... 1.0
                    let norm = max(0.1, min(1.0, (db + 55.0) / 50.0))
                    self.audioLevel = norm
                }
                if let startedAt = self.startedAt {
                    let secs = max(0, Int(Date().timeIntervalSince(startedAt)))
                    self.elapsedSeconds = secs
                    if secs >= Self.maxRecordingSeconds {
                        self.cancel()
                        self.lastError = "Recording reached the 2-minute limit."
                        return
                    }
                }
                try? await Task.sleep(for: .milliseconds(140))
            }
        }
    }

    private func ensureMicrophonePermission() async -> Bool {
        switch AVAudioApplication.shared.recordPermission {
        case .granted:
            return true
        case .denied:
            return false
        case .undetermined:
            return await AVAudioApplication.requestRecordPermission()
        @unknown default:
            return await AVAudioApplication.requestRecordPermission()
        }
    }
}
