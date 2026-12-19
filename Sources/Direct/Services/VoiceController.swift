import Foundation
import AVFoundation
import Speech

@MainActor
final class VoiceController: NSObject, ObservableObject, AVSpeechSynthesizerDelegate {
    @Published var isListening: Bool = false
    @Published var isSpeaking: Bool = false
    @Published var liveTranscript: String = ""
    @Published var audioLevel: Double = 0.0
    @Published var voiceError: String? = nil

    var onPartialTranscript: ((String) -> Void)?
    var onFinalTranscript: ((String) -> Void)?
    var onSpeechFinished: (() -> Void)?
    var onSessionEndedEmpty: (() -> Void)?

    private let audioEngine = AVAudioEngine()
    private var speechRecognizer: SFSpeechRecognizer?
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private let synthesizer = AVSpeechSynthesizer()
    private var silenceTimer: Timer?
    private var autoSubmitOnSilence: Bool = true
    private var hasSubmittedCurrentUtterance: Bool = false
    private var lastSpokenText: String = ""
    private var lastSpokenAt: Date = .distantPast

    override init() {
        super.init()
        self.speechRecognizer = Self.resolveBestRecognizer()
        self.synthesizer.delegate = self
    }

    private static func resolveBestRecognizer() -> SFSpeechRecognizer? {
        if let current = SFSpeechRecognizer(locale: Locale.current), current.isAvailable {
            return current
        }
        if let enUS = SFSpeechRecognizer(locale: Locale(identifier: "en-US")), enUS.isAvailable {
            return enUS
        }
        return SFSpeechRecognizer()
    }

    func startListening(autoSubmitOnSilence: Bool = true) {
        guard !isListening else { return }
        // Stop any active TTS so the microphone never hears Direct's own voice
        stopSpeaking()
        self.voiceError = nil

        Task { @MainActor in
            let granted = await ensureVoicePermissions()
            guard granted else { return }
            self.beginRecognitionSession(autoSubmitOnSilence: autoSubmitOnSilence)
        }
    }

    func stopListening(submit: Bool = true) {
        finishListening(submit: submit)
    }

    func speak(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        // Prevent repeating the exact same spoken phrase back-to-back
        if trimmed == lastSpokenText && Date().timeIntervalSince(lastSpokenAt) < 5.0 {
            return
        }

        // Always stop listening before speaking to prevent acoustic feedback loops
        if isListening {
            finishListening(submit: false)
        }

        if synthesizer.isSpeaking {
            synthesizer.stopSpeaking(at: .immediate)
        }

        lastSpokenText = trimmed
        lastSpokenAt = Date()
        isSpeaking = true

        let utterance = AVSpeechUtterance(string: trimmed)
        utterance.rate = AVSpeechUtteranceDefaultSpeechRate * 1.04
        synthesizer.speak(utterance)
    }

    func stopSpeaking() {
        if synthesizer.isSpeaking {
            synthesizer.stopSpeaking(at: .immediate)
        }
        isSpeaking = false
    }

    // MARK: - AVSpeechSynthesizerDelegate

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor in
            self.isSpeaking = false
            self.onSpeechFinished?()
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        Task { @MainActor in
            self.isSpeaking = false
        }
    }

    // MARK: - Async Permission Gating

    private func ensureVoicePermissions() async -> Bool {
        let micStatus = AVCaptureDevice.authorizationStatus(for: .audio)
        if micStatus == .notDetermined {
            let allowed = await withCheckedContinuation { cont in
                AVCaptureDevice.requestAccess(for: .audio) { ok in
                    cont.resume(returning: ok)
                }
            }
            if !allowed {
                voiceError = "Microphone permission denied. Enable it in System Settings → Privacy & Security → Microphone."
                return false
            }
        } else if micStatus != .authorized {
            voiceError = "Microphone permission denied. Enable it in System Settings → Privacy & Security → Microphone."
            return false
        }

        let speechStatus = SFSpeechRecognizer.authorizationStatus()
        if speechStatus == .notDetermined {
            let status = await withCheckedContinuation { cont in
                SFSpeechRecognizer.requestAuthorization { s in
                    cont.resume(returning: s)
                }
            }
            if status != .authorized {
                voiceError = "Speech Recognition denied. Enable it in System Settings → Privacy & Security → Speech Recognition."
                return false
            }
        } else if speechStatus != .authorized {
            voiceError = "Speech Recognition denied. Enable it in System Settings → Privacy & Security → Speech Recognition."
            return false
        }

        return true
    }

    // MARK: - Recognition Session

    private func beginRecognitionSession(autoSubmitOnSilence: Bool) {
        self.autoSubmitOnSilence = autoSubmitOnSilence
        self.hasSubmittedCurrentUtterance = false
        self.liveTranscript = ""
        self.voiceError = nil

        if speechRecognizer == nil || speechRecognizer?.isAvailable == false {
            speechRecognizer = Self.resolveBestRecognizer()
        }
        guard let recognizer = speechRecognizer, recognizer.isAvailable else {
            voiceError = "Speech recognition is unavailable. Check Dictation / Speech Recognition in macOS System Settings."
            return
        }

        if audioEngine.isRunning {
            audioEngine.stop()
        }
        audioEngine.inputNode.removeTap(onBus: 0)
        audioEngine.reset()

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        if #available(macOS 13.0, *) {
            request.addsPunctuation = false
        }
        request.requiresOnDeviceRecognition = false
        self.recognitionRequest = request

        let inputNode = audioEngine.inputNode
        let hwFormat = inputNode.inputFormat(forBus: 0)
        guard hwFormat.sampleRate > 0 && hwFormat.channelCount > 0 else {
            voiceError = "No active microphone input detected (0 Hz audio format)."
            return
        }

        inputNode.installTap(onBus: 0, bufferSize: 1024, format: nil) { [weak self] buffer, _ in
            request.append(buffer)
            let level = Self.computeRMS(buffer: buffer)
            Task { @MainActor in
                self?.audioLevel = level
            }
        }

        audioEngine.prepare()
        do {
            try audioEngine.start()
            isListening = true
        } catch {
            voiceError = "Microphone failed to start: \(error.localizedDescription)"
            finishListening(submit: false)
            return
        }

        recognitionTask = recognizer.recognitionTask(with: request) { [weak self] result, error in
            Task { @MainActor in
                guard let self = self, self.isListening else { return }
                if let result = result {
                    let text = result.bestTranscription.formattedString
                    self.liveTranscript = text
                    self.onPartialTranscript?(text)

                    if self.autoSubmitOnSilence && !text.trimmingCharacters(in: .whitespaces).isEmpty {
                        self.resetSilenceTimer()
                    }
                    if result.isFinal {
                        self.finishListening(submit: true)
                        return
                    }
                }
                if let error = error, self.isListening {
                    let trimmed = self.liveTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty {
                        self.finishListening(submit: true)
                    } else {
                        self.voiceError = "Voice recognition stopped: \(error.localizedDescription)"
                        self.finishListening(submit: false)
                    }
                }
            }
        }
    }

    private func resetSilenceTimer() {
        silenceTimer?.invalidate()
        silenceTimer = Timer.scheduledTimer(withTimeInterval: 1.6, repeats: false) { [weak self] _ in
            Task { @MainActor in
                self?.finishListening(submit: true)
            }
        }
    }

    private func finishListening(submit: Bool) {
        silenceTimer?.invalidate()
        silenceTimer = nil

        if audioEngine.isRunning {
            audioEngine.stop()
        }
        audioEngine.inputNode.removeTap(onBus: 0)

        recognitionRequest?.endAudio()
        recognitionTask?.cancel()
        recognitionRequest = nil
        recognitionTask = nil

        let finalText = liveTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        isListening = false
        audioLevel = 0.0

        if submit && !finalText.isEmpty && !hasSubmittedCurrentUtterance {
            hasSubmittedCurrentUtterance = true
            onFinalTranscript?(finalText)
        } else if finalText.isEmpty && submit {
            onSessionEndedEmpty?()
        }
    }

    private static func computeRMS(buffer: AVAudioPCMBuffer) -> Double {
        guard let data = buffer.floatChannelData?[0] else { return 0 }
        let frameLength = Int(buffer.frameLength)
        guard frameLength > 0 else { return 0 }
        var sum: Float = 0
        for i in 0..<frameLength {
            let s = data[i]
            sum += s * s
        }
        let rms = sqrt(sum / Float(frameLength))
        return min(1.0, Double(rms * 10.0))
    }
}
