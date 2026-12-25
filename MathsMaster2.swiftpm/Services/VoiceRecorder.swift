import AVFoundation
import Foundation
import Observation

/// Lightweight microphone recorder (44.1 kHz mono AAC `.m4a`, PCM `.wav` fallback) with live pulse metering and
/// 1-tap transcription via `VPSClient.transcribeAudio(data:mediaType:contextHint:)`.
@MainActor
@Observable
final class VoiceRecorder {
    enum State: Equatable {
        case idle
        case recording
        case transcribing
    }

    /// Safety ceiling only (30 min); reaching it auto-stops and transcribes, never discards.
    static let maxRecordingSeconds = VoiceRecordingPolicy.maxRecordingSeconds

    private(set) var state: State = .idle
    private(set) var elapsedSeconds: Int = 0
    /// Normalized 0...1 input loudness for the live recording pulse ring.
    private(set) var audioLevel: Double = 0
    var lastError: String?
    /// A recording whose transcription failed; the audio file is kept so "Retry transcribe" can resend it.
    private(set) var hasPendingRetry = false
    /// Called with the text when a recording auto-stops at the safety ceiling.
    @ObservationIgnored var onAutoTranscript: ((String) -> Void)?
    @ObservationIgnored private var pendingRetry: (url: URL, mediaType: String)?
    @ObservationIgnored private var lastContextHint: String?

    @ObservationIgnored private var recorder: AVAudioRecorder?
    @ObservationIgnored private var recordingURL: URL?
    @ObservationIgnored private var meterTask: Task<Void, Never>?
    @ObservationIgnored private var startedAt: Date?
    @ObservationIgnored private var recordingMediaType = "audio/m4a"

    static var hasMicrophoneUsageDescription: Bool {
        guard let text = Bundle.main.object(forInfoDictionaryKey: "NSMicrophoneUsageDescription") as? String else { return false }
        return !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var isRecording: Bool { state == .recording }
    var isTranscribing: Bool { state == .transcribing }

    var formattedElapsed: String {
        VoiceRecordingPolicy.formatElapsed(elapsedSeconds)
    }

    /// Requests microphone permission if needed and begins recording 44.1 kHz mono AAC `.m4a`.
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

        // A second tap during the permission prompt must not configure the session twice.
        guard state == .idle, recorder == nil else { return false }

        do {
            let session = AVAudioSession.sharedInstance()
            try Self.activateSession(session)

            guard let (rec, fileURL, mediaType) = Self.startRecorder() else {
                try? session.setActive(false, options: .notifyOthersOnDeactivation)
                lastError = "Couldn't start the microphone (the recorder refused to start). Close other apps that use the mic and try again."
                return false
            }

            recorder = rec
            recordingURL = fileURL
            recordingMediaType = mediaType
            if let old = pendingRetry { try? FileManager.default.removeItem(at: old.url); pendingRetry = nil; hasPendingRetry = false }
            startedAt = Date()
            elapsedSeconds = 0
            audioLevel = 0.2
            state = .recording
            startMeteringLoop()
            return true
        } catch {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            let ns = error as NSError
            AppLog.shared.error("Voice recorder failed to start: \(ns.domain) \(ns.code) \(ns.localizedDescription)")
            lastError = "Couldn't start recording: \(error.localizedDescription)"
            return false
        }
    }

    // MARK: Session & recorder setup

    /// `OSStatus -50` (`kAudio_ParamError`) on iPadOS 26 came from an over-specified request (a 16 kHz AAC encoder with an
    /// explicit 32 kbps bit rate and `.spokenAudio` mode). Use plain `.playAndRecord` / `.default`, and fall back to `.record`.
    private static func activateSession(_ session: AVAudioSession) throws {
        do {
            try session.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker, .allowBluetoothA2DP])
            try session.setActive(true)
        } catch {
            AppLog.shared.error("playAndRecord session failed (\((error as NSError).code)); falling back to .record")
            try session.setCategory(.record, mode: .default)
            try session.setActive(true)
        }
    }

    /// Settings that every iPad's encoder accepts: 44.1 kHz mono, no explicit bit rate.
    static var aacSettings: [String: Any] {
        [
            AVFormatIDKey: Int(kAudioFormatMPEG4AAC),
            AVSampleRateKey: 44_100.0,
            AVNumberOfChannelsKey: 1,
            AVEncoderAudioQualityKey: AVAudioQuality.medium.rawValue,
        ]
    }

    /// 16-bit mono linear PCM `.wav`, used only if the AAC encoder won't initialise.
    static var wavSettings: [String: Any] {
        [
            AVFormatIDKey: Int(kAudioFormatLinearPCM),
            AVSampleRateKey: 44_100.0,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]
    }

    /// Starts AAC `.m4a` first, then PCM `.wav` if AAC fails to initialise or `record()` returns false.
    /// Returns nil only when neither format can record.
    private static func startRecorder() -> (AVAudioRecorder, URL, String)? {
        let tmp = FileManager.default.temporaryDirectory
        let candidates: [(ext: String, mediaType: String, settings: [String: Any])] = [
            ("m4a", "audio/m4a", aacSettings),
            ("wav", "audio/wav", wavSettings),
        ]
        for candidate in candidates {
            let url = tmp.appendingPathComponent("mm-voice-\(UUID().uuidString).\(candidate.ext)")
            do {
                let rec = try AVAudioRecorder(url: url, settings: candidate.settings)
                rec.isMeteringEnabled = true
                if rec.prepareToRecord(), rec.record() { return (rec, url, candidate.mediaType) }
                rec.stop()
                AppLog.shared.error("AVAudioRecorder.record() returned false for \(candidate.ext)")
            } catch {
                AppLog.shared.error("AVAudioRecorder(\(candidate.ext)) failed: \((error as NSError).code) \(error.localizedDescription)")
            }
            try? FileManager.default.removeItem(at: url)
        }
        return nil
    }

    /// Stops recording, uploads the audio to the VPS transcription endpoint, and returns the text.
    /// On failure the audio file is kept (see `retryTranscribe`).
    func stopAndTranscribe(contextHint: String? = nil) async -> String? {
        guard state == .recording else { return nil }
        lastContextHint = contextHint
        guard let (url, mediaType) = finishRecordingKeepingFile() else {
            state = .idle
            lastError = "Recording was empty — try speaking a little closer to the mic."
            return nil
        }
        return await transcribe(url: url, mediaType: mediaType, contextHint: contextHint)
    }

    /// Re-sends the kept audio after a failed transcription.
    func retryTranscribe(contextHint: String? = nil) async -> String? {
        guard state == .idle, let pending = pendingRetry else { return nil }
        return await transcribe(url: pending.url, mediaType: pending.mediaType, contextHint: contextHint ?? lastContextHint)
    }

    /// Gives up on the kept audio and deletes it.
    func dismissPending() {
        if let pending = pendingRetry { try? FileManager.default.removeItem(at: pending.url) }
        pendingRetry = nil
        hasPendingRetry = false
        lastError = nil
    }

    private func transcribe(url: URL, mediaType: String, contextHint: String?) async -> String? {
        state = .transcribing
        lastError = nil
        defer { state = .idle }
        do {
            let audioData = try Data(contentsOf: url)
            let client = try VPSConnection.shared.makeClient()
            let response = try await client.transcribeAudio(data: audioData, mediaType: mediaType, contextHint: contextHint)
            let cleaned = response.text.trimmingCharacters(in: .whitespacesAndNewlines)
            try? FileManager.default.removeItem(at: url)
            pendingRetry = nil
            hasPendingRetry = false
            if cleaned.isEmpty {
                lastError = "No speech was detected in that recording."
                return nil
            }
            return cleaned
        } catch {
            // Never lose the recording: keep the file so the student can retry.
            pendingRetry = (url, mediaType)
            hasPendingRetry = true
            let vpsError = VPSError.from(error)
            lastError = "Couldn't transcribe: \(vpsError.userMessage)"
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

    private func finishRecordingKeepingFile() -> (URL, String)? {
        meterTask?.cancel()
        meterTask = nil
        recorder?.stop()
        recorder = nil
        startedAt = nil
        audioLevel = 0
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)

        guard let url = recordingURL else { return nil }
        recordingURL = nil
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
        guard size > 0 else {
            try? FileManager.default.removeItem(at: url)
            return nil
        }
        return (url, recordingMediaType)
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
                    if VoiceRecordingPolicy.shouldAutoStop(elapsedSeconds: secs) {
                        // Safety ceiling: stop and transcribe everything recorded; never discard.
                        let text = await self.stopAndTranscribe(contextHint: self.lastContextHint)
                        if let text, !text.isEmpty { self.onAutoTranscript?(text) }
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
