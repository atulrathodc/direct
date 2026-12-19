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
    private var activeLocaleID: String = "auto"
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private let synthesizer = AVSpeechSynthesizer()
    private var silenceTimer: Timer?
    private var finalFlushTimer: Timer?
    private var autoSubmitOnSilence: Bool = true
    private var hasSubmittedCurrentUtterance: Bool = false
    private var isFlushingFinalResult: Bool = false
    private var activeContextTerms: [String] = []
    private var peakSpeechRMS: Double = 0.0
    private var lastSpokenText: String = ""
    private var lastSpokenAt: Date = .distantPast
    private var activeSTTBackend: STTBackend = .appleSpeech
    private var activeWhisperPort: UInt16 = 8178
    private var whisperRecordedSamples: [Float] = []
    private var whisperSampleRate: Double = 16000
    private var whisperHeardVoice: Bool = false

    override init() {
        super.init()
        self.speechRecognizer = Self.resolveRecognizer(localeIdentifier: "auto")
        self.synthesizer.delegate = self
    }

    private static func resolveRecognizer(localeIdentifier: String) -> SFSpeechRecognizer? {
        if localeIdentifier != "auto" && !localeIdentifier.isEmpty {
            if let specific = SFSpeechRecognizer(locale: Locale(identifier: localeIdentifier)), specific.isAvailable {
                return specific
            }
        }
        if let current = SFSpeechRecognizer(locale: Locale.current), current.isAvailable {
            return current
        }
        if let enIN = SFSpeechRecognizer(locale: Locale(identifier: "en-IN")), enIN.isAvailable {
            return enIN
        }
        if let enUS = SFSpeechRecognizer(locale: Locale(identifier: "en-US")), enUS.isAvailable {
            return enUS
        }
        return SFSpeechRecognizer()
    }

    func startListening(
        autoSubmitOnSilence: Bool = true,
        contextualStrings: [String] = [],
        localeIdentifier: String = "auto",
        enableVoiceIsolation: Bool = true,
        sttBackend: STTBackend = .appleSpeech,
        whisperLocalPort: UInt16 = 8178
    ) {
        guard !isListening else { return }
        // Stop any active TTS so the microphone never hears Direct's own voice
        stopSpeaking()
        self.voiceError = nil
        self.activeSTTBackend = sttBackend
        self.activeWhisperPort = whisperLocalPort

        Task { @MainActor in
            let granted = await ensureVoicePermissions(requireAppleSpeech: sttBackend == .appleSpeech)
            guard granted else { return }
            if sttBackend == .whisperLocal {
                self.beginLocalWhisperSession(
                    autoSubmitOnSilence: autoSubmitOnSilence,
                    enableVoiceIsolation: enableVoiceIsolation,
                    port: whisperLocalPort
                )
            } else {
                self.beginRecognitionSession(
                    autoSubmitOnSilence: autoSubmitOnSilence,
                    contextualStrings: contextualStrings,
                    localeIdentifier: localeIdentifier,
                    enableVoiceIsolation: enableVoiceIsolation
                )
            }
        }
    }

    func stopListening(submit: Bool = true) {
        if submit && isListening && !isFlushingFinalResult {
            flushAndSubmitAfterEndAudio()
        } else {
            finishListening(submit: submit)
        }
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

    private func ensureVoicePermissions(requireAppleSpeech: Bool = true) async -> Bool {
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

        guard requireAppleSpeech else { return true }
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

    private func beginRecognitionSession(
        autoSubmitOnSilence: Bool,
        contextualStrings: [String],
        localeIdentifier: String,
        enableVoiceIsolation: Bool
    ) {
        self.autoSubmitOnSilence = autoSubmitOnSilence
        self.hasSubmittedCurrentUtterance = false
        self.isFlushingFinalResult = false
        self.liveTranscript = ""
        self.voiceError = nil
        self.peakSpeechRMS = 0.0
        self.activeContextTerms = Array(Set(contextualStrings.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { $0.count >= 2 }))

        if speechRecognizer == nil || speechRecognizer?.isAvailable == false || activeLocaleID != localeIdentifier {
            activeLocaleID = localeIdentifier
            speechRecognizer = Self.resolveRecognizer(localeIdentifier: localeIdentifier)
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

        let inputNode = audioEngine.inputNode
        // Enable Apple's hardware DSP voice isolation / noise suppression / AGC when available
        if enableVoiceIsolation {
            try? inputNode.setVoiceProcessingEnabled(true)
        } else {
            try? inputNode.setVoiceProcessingEnabled(false)
        }

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.taskHint = .dictation
        if !activeContextTerms.isEmpty {
            request.contextualStrings = Array(activeContextTerms.prefix(100))
        }
        if #available(macOS 13.0, *) {
            request.addsPunctuation = true
        }
        request.requiresOnDeviceRecognition = false
        self.recognitionRequest = request

        let hwFormat = inputNode.inputFormat(forBus: 0)
        guard hwFormat.sampleRate > 0 && hwFormat.channelCount > 0 else {
            voiceError = "No active microphone input detected (0 Hz audio format)."
            return
        }

        inputNode.installTap(onBus: 0, bufferSize: 1024, format: nil) { [weak self] buffer, _ in
            request.append(buffer)
            let level = Self.computeRMS(buffer: buffer)
            Task { @MainActor in
                guard let self = self else { return }
                self.audioLevel = level
                if level > self.peakSpeechRMS {
                    self.peakSpeechRMS = level
                }
            }
        }

        audioEngine.prepare()
        do {
            try audioEngine.start()
            isListening = true
        } catch {
            // Fallback without voice processing if an external audio interface rejects DSP mode
            if enableVoiceIsolation {
                try? inputNode.setVoiceProcessingEnabled(false)
                audioEngine.prepare()
                do {
                    try audioEngine.start()
                    isListening = true
                } catch {
                    voiceError = "Microphone failed to start: \(error.localizedDescription)"
                    finishListening(submit: false)
                    return
                }
            } else {
                voiceError = "Microphone failed to start: \(error.localizedDescription)"
                finishListening(submit: false)
                return
            }
        }

        recognitionTask = recognizer.recognitionTask(with: request) { [weak self] result, error in
            Task { @MainActor in
                guard let self = self, self.isListening || self.isFlushingFinalResult else { return }
                if let result = result {
                    let chosen = Self.selectBestTranscription(from: result, contextTerms: self.activeContextTerms)
                    if !chosen.isEmpty {
                        self.liveTranscript = chosen
                        self.onPartialTranscript?(chosen)
                    }

                    if result.isFinal {
                        self.finishListening(submit: true)
                        return
                    }

                    if self.autoSubmitOnSilence && !self.isFlushingFinalResult && !chosen.trimmingCharacters(in: .whitespaces).isEmpty {
                        self.resetSilenceTimer(for: chosen)
                    }
                }
                if let error = error, self.isListening || self.isFlushingFinalResult {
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

    /// Reranks Apple Speech N-best hypotheses using segment confidence + live on-screen/app vocabulary overlap.
    static func selectBestTranscription(from result: SFSpeechRecognitionResult, contextTerms: [String]) -> String {
        let candidates = result.transcriptions
        guard candidates.count > 1, !contextTerms.isEmpty else {
            return result.bestTranscription.formattedString
        }

        let lowerTerms = contextTerms.map { $0.lowercased() }
        var bestText = result.bestTranscription.formattedString
        var bestScore = -1.0

        for (rankIdx, t) in candidates.prefix(5).enumerated() {
            let text = t.formattedString.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            let lower = text.lowercased()

            // Base acoustic/LM rank preference + average segment confidence
            let segs = t.segments
            let avgConf: Double = segs.isEmpty ? 0.5 : segs.map { Double($0.confidence) }.reduce(0, +) / Double(segs.count)
            var score = avgConf + (rankIdx == 0 ? 0.12 : max(0.0, 0.08 - Double(rankIdx) * 0.02))

            // Boost hypotheses that match live on-screen window titles, OCR terms, or app names
            for term in lowerTerms where term.count >= 3 {
                if lower.contains(term) {
                    score += 0.22
                }
            }

            if score > bestScore {
                bestScore = score
                bestText = text
            }
        }
        return bestText
    }

    private func resetSilenceTimer(for text: String) {
        silenceTimer?.invalidate()
        let wordCount = text.split(separator: " ").count
        let delay: TimeInterval = (wordCount <= 2) ? 1.35 : 1.95
        silenceTimer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
            Task { @MainActor in
                self?.flushAndSubmitAfterEndAudio()
            }
        }
    }

    /// Stops mic capture and signals endAudio() so Apple Speech runs its full-sentence final-pass refinement
    /// (fixing trailing words) before we submit, instead of abruptly cancelling the recognition task.
    // MARK: - Loopback-Only Local Whisper STT ("Voice Stays on This Mac")

    static func isValidLoopbackWhisperURL(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" else { return false }
        guard let host = url.host?.lowercased(), host == "127.0.0.1" else { return false }
        guard let port = url.port, port > 0 && port <= 65535 else { return false }
        return true
    }

    static func localWhisperURL(port: UInt16, path: String) -> URL? {
        var comps = URLComponents()
        comps.scheme = "http"
        comps.host = "127.0.0.1"
        comps.port = Int(port)
        comps.path = path
        guard let url = comps.url, isValidLoopbackWhisperURL(url) else { return nil }
        return url
    }

    private func beginLocalWhisperSession(autoSubmitOnSilence: Bool, enableVoiceIsolation: Bool, port: UInt16) {
        self.autoSubmitOnSilence = autoSubmitOnSilence
        self.hasSubmittedCurrentUtterance = false
        self.isFlushingFinalResult = false
        self.liveTranscript = "Recording (Local Whisper 127.0.0.1:\(port))…"
        self.voiceError = nil
        self.peakSpeechRMS = 0.0
        self.whisperRecordedSamples = []
        self.whisperHeardVoice = false

        if audioEngine.isRunning { audioEngine.stop() }
        audioEngine.inputNode.removeTap(onBus: 0)
        audioEngine.reset()

        let inputNode = audioEngine.inputNode
        try? inputNode.setVoiceProcessingEnabled(enableVoiceIsolation)
        let hwFormat = inputNode.inputFormat(forBus: 0)
        guard hwFormat.sampleRate > 0 && hwFormat.channelCount > 0 else {
            voiceError = "No active microphone input detected."
            return
        }
        self.whisperSampleRate = hwFormat.sampleRate

        inputNode.installTap(onBus: 0, bufferSize: 1024, format: nil) { [weak self] buffer, _ in
            let level = Self.computeRMS(buffer: buffer)
            var chunk: [Float] = []
            if let data = buffer.floatChannelData?[0] {
                let n = Int(buffer.frameLength)
                chunk = Array(UnsafeBufferPointer(start: data, count: n))
            }
            Task { @MainActor in
                guard let self = self, self.isListening else { return }
                self.audioLevel = level
                if level > self.peakSpeechRMS { self.peakSpeechRMS = level }
                if self.whisperRecordedSamples.count < Int(self.whisperSampleRate * 30) {
                    self.whisperRecordedSamples.append(contentsOf: chunk)
                }
                if level >= 0.035 {
                    self.whisperHeardVoice = true
                    if self.autoSubmitOnSilence {
                        self.resetSilenceTimer(for: "whisper")
                    }
                }
            }
        }

        audioEngine.prepare()
        do {
            try audioEngine.start()
            isListening = true
        } catch {
            voiceError = "Local Whisper mic failed: \(error.localizedDescription)"
            finishListening(submit: false)
        }
    }

    private func submitLocalWhisperRecording() {
        let samples = whisperRecordedSamples
        let sr = whisperSampleRate
        let port = activeWhisperPort
        let heardVoice = whisperHeardVoice || peakSpeechRMS >= 0.02
        whisperRecordedSamples = []
        isListening = false
        audioLevel = 0.0

        guard heardVoice, samples.count > Int(sr * 0.25) else {
            onSessionEndedEmpty?()
            return
        }

        liveTranscript = "Transcribing locally (127.0.0.1:\(port))…"
        Task { @MainActor in
            let wav = Self.encodeMonoWAV16(samples: samples, sampleRate: Int(sr))
            do {
                let text = try await Self.transcribeViaLoopbackWhisper(wavData: wav, port: port)
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                self.liveTranscript = trimmed
                if !trimmed.isEmpty && !self.hasSubmittedCurrentUtterance {
                    self.hasSubmittedCurrentUtterance = true
                    self.onFinalTranscript?(trimmed)
                } else {
                    self.onSessionEndedEmpty?()
                }
            } catch {
                self.voiceError = "Local Whisper error: \(error.localizedDescription)"
                self.onSessionEndedEmpty?()
            }
        }
    }

    private static func transcribeViaLoopbackWhisper(wavData: Data, port: UInt16) async throws -> String {
        let delegate = LoopbackNoRedirectDelegate()
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        config.timeoutIntervalForRequest = 20
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        for path in ["/v1/audio/transcriptions", "/inference"] {
            guard let url = localWhisperURL(port: port, path: path) else { continue }
            let boundary = "DirectWhisperBoundary\(UUID().uuidString)"
            var body = Data()
            body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"audio.wav\"\r\nContent-Type: audio/wav\r\n\r\n".utf8))
            body.append(wavData)
            body.append(Data("\r\n--\(boundary)\r\nContent-Disposition: form-data; name=\"model\"\r\n\r\nwhisper-1\r\n--\(boundary)--\r\n".utf8))

            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
            req.httpBody = body

            let (data, resp) = try await session.data(for: req)
            if let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) {
                if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let text = obj["text"] as? String {
                    return text
                }
                if let plain = String(data: data, encoding: .utf8), !plain.isEmpty {
                    return plain
                }
            }
        }
        throw NSError(domain: "DirectWhisper", code: 1, userInfo: [NSLocalizedDescriptionKey: "No local Whisper server responded on 127.0.0.1:\(port)"])
    }

    private static func encodeMonoWAV16(samples: [Float], sampleRate: Int) -> Data {
        let dataSize = UInt32(samples.count * 2)
        var wav = Data(capacity: 44 + Int(dataSize))
        func appendU32(_ v: UInt32) { var le = v.littleEndian; wav.append(Data(bytes: &le, count: 4)) }
        func appendU16(_ v: UInt16) { var le = v.littleEndian; wav.append(Data(bytes: &le, count: 2)) }
        wav.append(Data("RIFF".utf8))
        appendU32(36 + dataSize)
        wav.append(Data("WAVEfmt ".utf8))
        appendU32(16)
        appendU16(1)
        appendU16(1)
        appendU32(UInt32(sampleRate))
        appendU32(UInt32(sampleRate * 2))
        appendU16(2)
        appendU16(16)
        wav.append(Data("data".utf8))
        appendU32(dataSize)
        for s in samples {
            let clamped = max(-1.0, min(1.0, s))
            var pcm = Int16(clamped * 32767.0).littleEndian
            wav.append(Data(bytes: &pcm, count: 2))
        }
        return wav
    }

    private func flushAndSubmitAfterEndAudio() {
        silenceTimer?.invalidate()
        silenceTimer = nil
        if activeSTTBackend == .whisperLocal {
            if audioEngine.isRunning { audioEngine.stop() }
            audioEngine.inputNode.removeTap(onBus: 0)
            submitLocalWhisperRecording()
            return
        }
        guard !isFlushingFinalResult else { return }
        isFlushingFinalResult = true

        if audioEngine.isRunning {
            audioEngine.stop()
        }
        audioEngine.inputNode.removeTap(onBus: 0)
        recognitionRequest?.endAudio()

        finalFlushTimer?.invalidate()
        finalFlushTimer = Timer.scheduledTimer(withTimeInterval: 0.35, repeats: false) { [weak self] _ in
            Task { @MainActor in
                self?.finishListening(submit: true)
            }
        }
    }

    private func finishListening(submit: Bool) {
        silenceTimer?.invalidate()
        silenceTimer = nil
        finalFlushTimer?.invalidate()
        finalFlushTimer = nil
        isFlushingFinalResult = false

        if audioEngine.isRunning {
            audioEngine.stop()
        }
        audioEngine.inputNode.removeTap(onBus: 0)

        if activeSTTBackend == .whisperLocal {
            if submit {
                submitLocalWhisperRecording()
            } else {
                whisperRecordedSamples = []
                isListening = false
                audioLevel = 0.0
            }
            return
        }

        recognitionRequest?.endAudio()
        recognitionTask?.cancel()
        recognitionRequest = nil
        recognitionTask = nil

        let finalText = liveTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        let hadRealVoiceEnergy = peakSpeechRMS >= 0.015 || finalText.count >= 4
        isListening = false
        audioLevel = 0.0

        if submit && !finalText.isEmpty && hadRealVoiceEnergy && !hasSubmittedCurrentUtterance {
            hasSubmittedCurrentUtterance = true
            onFinalTranscript?(finalText)
        } else if submit {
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

/// Refuses any HTTP redirect so local Whisper audio never leaves 127.0.0.1.
private final class LoopbackNoRedirectDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}
