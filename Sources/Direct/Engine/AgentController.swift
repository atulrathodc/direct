import Foundation
import AppKit
import Combine

@MainActor
final class AgentController: ObservableObject {
    @Published var settings: AppSettings {
        didSet {
            settings.save()
            syncLocalServerState()
        }
    }
    @Published var dropState: DropState = .idle
    @Published var dropPosition: CGPoint = CGPoint(x: 160, y: 160)
    @Published var dropCallout: String = ""
    @Published var dropRippleCounter: Int = 0
    @Published var annotations: [ScreenAnnotation] = []

    @Published var promptText: String = ""
    @Published var hudDraftText: String = ""
    @Published var showHUDTextInput: Bool = false
    @Published var activeGoal: String = ""
    @Published var steeringNotes: [String] = []
    @Published var isRunning: Bool = false
    @Published var isMicMuted: Bool = false
    @Published var onScreenReplyText: String = ""
    @Published var liveFramesCaptured: Int = 0
    @Published var elapsedSeconds: Int = 0
    @Published var budgetWarningShown: Bool = false
    @Published var conversationTurns: [ConversationTurn] = []
    @Published var steps: [StepLogEntry] = []
    @Published var pendingConfirmation: PendingConfirmation? = nil
    @Published var frameStatus: FrameStatusInfo = FrameStatusInfo()
    @Published var statusMessage: String = "Ready"
    @Published var availableModels: [String] = []
    @Published var runningApps: [RunningAppOption] = []
    @Published var isFetchingModels: Bool = false
    @Published var dropPulsePhase: Bool = false
    @Published var recentClocks: [SixClocksRecord] = []

    let permissions = PermissionsManager()
    let voice = VoiceController()
    let understanding = InputUnderstandingEngine()
    var onBeforeDriveAction: (() -> Void)?
    var onHUDTextInputChanged: ((Bool) -> Void)?

    private var continuousVoiceSessionActive: Bool = false
    private var currentIntentHint: String = ""
    private var lastScreenContextTerms: [String] = []
    private var lastExecutedAction: AgentAction? = nil
    private let capture = ScreenAndAXCapture()
    private let executor = ActionExecutor()
    private let llm = LLMClient()
    private let apiServer = LocalAPIServer()

    private var runTask: Task<Void, Never>?
    private var elapsedTimer: Timer?
    private var confirmationTimer: Timer?
    private var confirmationContinuation: CheckedContinuation<Bool, Never>?
    private var globalKeyMonitor: Any?
    private var globalMouseMonitor: Any?
    private var lastEscPressTime: Date = .distantPast
    private var lastAgentMousePosition: CGPoint?
    private var isAgentDrivingPointer: Bool = false
    private var agentPointerGraceUntil: Date = .distantPast
    private var isAgentSendingKeystrokes: Bool = false
    private var agentKeystrokeGraceUntil: Date = .distantPast

    init() {
        self.settings = AppSettings.load()
        self.permissions.refresh()
        self.runningApps = ScreenAndAXCapture.listVisibleApps()

        voice.onPartialTranscript = { [weak self] partial in
            guard let self = self else { return }
            self.promptText = partial
            self.dropCallout = partial.isEmpty ? "Listening…" : "“\(partial)”"
        }

        voice.onFinalTranscript = { [weak self] transcript in
            guard let self = self else { return }
            self.promptText = transcript
            self.steerOrStartTask(transcript)
        }

        voice.onSpeechFinished = { [weak self] in
            self?.scheduleContinuousListeningResume(delaySeconds: 0.45)
        }

        voice.onSessionEndedEmpty = { [weak self] in
            self?.scheduleContinuousListeningResume(delaySeconds: 0.5)
        }

        setupGlobalSafetyMonitors()
        configureLocalAPIServer()
        syncLocalServerState()
    }

    deinit {
        if let m = globalKeyMonitor { NSEvent.removeMonitor(m) }
        if let m = globalMouseMonitor { NSEvent.removeMonitor(m) }
    }

    // MARK: - Refresh Helpers

    func refreshRunningApps() {
        runningApps = ScreenAndAXCapture.listVisibleApps()
    }

    func fetchModels() async {
        do {
            let models = try await llm.fetchAvailableModels(baseURL: settings.baseURL, apiKey: settings.apiKey)
            availableModels = models
            if let first = models.first, settings.modelName.isEmpty {
                settings.modelName = first
            }
            statusMessage = models.isEmpty ? "Connected, no models listed." : "Found \(models.count) model(s)."
        } catch {
            statusMessage = error.localizedDescription
        }
    }

    // MARK: - Annotations & On-Screen Reply Management

    func clearAnnotations() {
        annotations.removeAll()
        onScreenReplyText = ""
        if !isRunning {
            dropCallout = ""
            dropState = .idle
        }
    }

    func removeAnnotation(id: UUID) {
        annotations.removeAll { $0.id == id }
    }

    func dismissOnScreenReply() {
        onScreenReplyText = ""
    }

    // MARK: - Voice Control & Mic Mute (⌘D / ⌃Space)

    func toggleMicMute() {
        isMicMuted.toggle()
        if isMicMuted {
            continuousVoiceSessionActive = false
            if voice.isListening {
                voice.stopListening(submit: false)
            }
            if !isRunning {
                dropState = .idle
                dropCallout = ""
            }
        } else if settings.liveVoiceMode {
            continuousVoiceSessionActive = true
            scheduleContinuousListeningResume(delaySeconds: 0.2)
        }
    }

    func toggleListening() {
        if voice.isListening {
            continuousVoiceSessionActive = false
            voice.stopListening(submit: true)
            if !isRunning {
                dropState = .idle
                dropCallout = ""
            }
        } else {
            if showHUDTextInput {
                showHUDTextInput = false
                onHUDTextInputChanged?(false)
            }
            isMicMuted = false
            continuousVoiceSessionActive = settings.liveVoiceMode
            dropState = .listening
            dropCallout = isRunning ? "Listening to steer…" : "Listening… speak now"
            voice.startListening(
                autoSubmitOnSilence: true,
                contextualStrings: buildSpeechVocabulary(),
                localeIdentifier: settings.speechLocaleIdentifier,
                enableVoiceIsolation: settings.enableVoiceIsolation,
                sttBackend: settings.sttBackend,
                whisperLocalPort: settings.whisperLocalPort
            )
        }
    }

    private func buildSpeechVocabulary() -> [String] {
        var vocab = ["Direct", "oMLX", "VS Code", "Cursor", "Terminal", "Safari", "Google Chrome", "Finder", "ChatGPT", "Claude", "GitHub", "WhatsApp", "Xcode", "backend", "frontend", "clear marks", "dry run", "guide mode", "drive mode", "scroll down", "scroll up", "next tab", "previous tab", "new session"]
        vocab.append(contentsOf: runningApps.map { $0.name })
        vocab.append(contentsOf: lastScreenContextTerms)
        return vocab
    }

    private func updateScreenContextTerms(from snapshot: ScreenSnapshot) {
        var terms: [String] = []
        for win in snapshot.visibleWindows.prefix(15) {
            terms.append(win.ownerName)
            for token in win.title.split(whereSeparator: { !$0.isLetter && !$0.isNumber && $0 != "-" && $0 != "_" }) where token.count >= 4 {
                terms.append(String(token))
            }
        }
        for line in snapshot.ocrLines.prefix(35) {
            let trimmed = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.count >= 3 && trimmed.count <= 28 { terms.append(trimmed) }
        }
        lastScreenContextTerms = Array(Set(terms)).prefix(80).map { $0 }
    }

    func toggleHUDTextInput() {
        showHUDTextInput.toggle()
        if showHUDTextInput {
            continuousVoiceSessionActive = false
            if voice.isListening {
                voice.stopListening(submit: false)
            }
        }
        onHUDTextInputChanged?(showHUDTextInput)
    }

    func submitHUDText() {
        let text = hudDraftText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        hudDraftText = ""
        steerOrStartTask(text)
    }

    private func scheduleContinuousListeningResume(delaySeconds: Double) {
        guard continuousVoiceSessionActive, settings.liveVoiceMode, !isMicMuted, !showHUDTextInput else { return }
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(delaySeconds * 1_000_000_000))
            guard self.continuousVoiceSessionActive,
                  self.settings.liveVoiceMode,
                  !self.isMicMuted,
                  !self.showHUDTextInput,
                  !self.voice.isListening,
                  !self.voice.isSpeaking else { return }
            self.dropState = .listening
            self.dropCallout = self.isRunning ? "Listening to steer…" : "Live listening…"
            self.voice.startListening(
                autoSubmitOnSilence: true,
                contextualStrings: self.buildSpeechVocabulary(),
                localeIdentifier: self.settings.speechLocaleIdentifier,
                enableVoiceIsolation: self.settings.enableVoiceIsolation,
                sttBackend: self.settings.sttBackend,
                whisperLocalPort: self.settings.whisperLocalPort
            )
        }
    }

    // MARK: - Mid-Task Steering OR New Task (Skydive-style Live Collaboration)

    func steerOrStartTask(_ rawInput: String, overrideMode: AgentMode? = nil) {
        let raw = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return }
        guard FastDecisionGate.isSpeechForAgent(raw) else {
            promptText = ""
            scheduleContinuousListeningResume(delaySeconds: 0.35)
            return
        }

        let intent = understanding.understand(
            raw,
            runningAppNames: runningApps.map { $0.name },
            screenContextTerms: lastScreenContextTerms,
            hasRunningApp: { [weak self] name in self?.executor.hasRunningApp(named: name) ?? false }
        )

        switch intent {
        case .ignoreNoise:
            promptText = ""
            scheduleContinuousListeningResume(delaySeconds: 0.35)
            return

        case .control(let cmd):
            promptText = ""
            applyControlCommand(cmd)
            return

        case .instantAction(let action, let cleaned):
            if isRunning && overrideMode == nil {
                steeringNotes.append(cleaned)
                promptText = ""
                steps.append(StepLogEntry(title: "Steered: “\(cleaned)”", detail: "Injected live into next step", status: .completed))
                dropCallout = "Steering: \(cleaned)"
                return
            }
            runInstantAction(action, cleanedGoal: cleaned, overrideMode: overrideMode)
            return

        case .agentTask(let normalizedGoal, let intentHint, let suggestedMode):
            if isRunning && overrideMode == nil {
                steeringNotes.append(normalizedGoal)
                promptText = ""
                steps.append(StepLogEntry(title: "Steered: “\(normalizedGoal)”", detail: "Injected live into next step", status: .completed))
                dropCallout = "Steering: \(normalizedGoal)"
                return
            }
            currentIntentHint = intentHint
            startTask(normalizedGoal, overrideMode: overrideMode ?? suggestedMode)
        }
    }

    private func applyControlCommand(_ cmd: DirectControlCommand) {
        switch cmd {
        case .stop:
            stopTask(reason: "Stopped by voice/text command")
        case .clearAnnotations:
            clearAnnotations()
        case .resetConversation:
            conversationTurns.removeAll()
            steps.removeAll()
            lastExecutedAction = nil
            onScreenReplyText = "Started a fresh conversation session."
        case .repeatLastAction:
            if let last = lastExecutedAction {
                runInstantAction(last, cleanedGoal: "again (\(last.shortLabel))", overrideMode: nil)
            } else {
                onScreenReplyText = "Nothing to repeat yet."
            }
        case .setMode(let mode):
            settings.mode = mode
            onScreenReplyText = "Switched to \(mode.rawValue) mode."
        case .setMouseSpeed(let speed):
            settings.mouseSpeed = speed
            onScreenReplyText = "Mouse speed set to \(speed.rawValue)."
        case .setInferenceSpeed(let speed):
            settings.inferenceSpeed = speed
            onScreenReplyText = "Response speed set to \(speed.rawValue)."
        case .setSpeakReplies(let enabled):
            settings.speakReplies = enabled
            onScreenReplyText = enabled ? "Spoken replies turned ON." : "Spoken replies muted."
        case .setColor(let target, let name, let hex):
            switch target {
            case "text":
                settings.replyTextColorHex = hex
                onScreenReplyText = "Updated reply text color to \(name)."
            case "background":
                settings.replyBgColorHex = hex
                onScreenReplyText = "Updated reply background to \(name)."
            default:
                settings.annotationColorHex = hex
                settings.replyBgColorHex = hex
                onScreenReplyText = "Updated overlay color to \(name)."
            }
        }
    }

    private func runInstantAction(_ instantAction: AgentAction, cleanedGoal: String, overrideMode: AgentMode?) {
        stopTask(reason: nil)
        if let mode = overrideMode { settings.mode = mode }
        activeGoal = cleanedGoal
        promptText = ""
        steps = [StepLogEntry(title: "Heard \"\(cleanedGoal)\"", detail: "Instant offline command", status: .completed)]
        if instantAction.action == .clearAnnotations {
            clearAnnotations()
            steps.append(StepLogEntry(title: instantAction.shortLabel, detail: "Removed all visual overlays.", status: .completed))
            recordTurn(user: cleanedGoal, assistant: "Cleared marks.")
            finishTask(state: .done, message: "Cleared marks.")
            return
        }
        Task { @MainActor in
            let tObs = Date()
            let snapshot = await self.capture.capture(
                targetBundleID: self.settings.privateTargetAppBundleID,
                excludedBundleIDs: self.settings.excludedBundleIDs,
                includeScreenshot: false
            )
            let obsMs = Int(Date().timeIntervalSince(tObs) * 1000)
            self.dropState = .working
            self.dropCallout = instantAction.shortLabel
            let execMode: AgentMode = (self.settings.mode == .dryRun) ? .dryRun : .drive
            if execMode == .drive { self.onBeforeDriveAction?() }
            self.isAgentDrivingPointer = true
            self.isAgentSendingKeystrokes = true
            let tDisp = Date()
            let result = self.executor.execute(instantAction, mode: execMode, mouseSpeed: self.settings.mouseSpeed, snapshot: snapshot)
            let dispMs = Int(Date().timeIntervalSince(tDisp) * 1000)
            self.isAgentDrivingPointer = false
            self.isAgentSendingKeystrokes = false
            self.agentPointerGraceUntil = Date().addingTimeInterval(0.25)
            self.agentKeystrokeGraceUntil = Date().addingTimeInterval(0.25)
            let tFeed = Date()
            switch result {
            case .success(let detail):
                self.lastExecutedAction = instantAction
                self.steps.append(StepLogEntry(title: instantAction.shortLabel, detail: detail, status: .completed, isDryRun: execMode == .dryRun))
                self.recordTurn(user: cleanedGoal, assistant: instantAction.say ?? detail)
                if self.settings.speakReplies, let say = instantAction.say { self.voice.speak(say) }
                let feedMs = Int(Date().timeIntervalSince(tFeed) * 1000)
                let rec = SixClocksTelemetry.shared.record(
                    goal: cleanedGoal, action: instantAction.shortLabel, mode: execMode.rawValue,
                    observationMs: obsMs, transportMs: 0, inferenceMs: 0, dispatchMs: dispMs, appResponseMs: 0, feedbackMs: feedMs,
                    persistToDisk: self.settings.enableSixClocksLogging
                )
                self.recentClocks.append(rec)
                if self.recentClocks.count > 30 { self.recentClocks.removeFirst() }
                self.finishTask(state: .done, message: detail)
            case .failure(let err):
                self.steps.append(StepLogEntry(title: instantAction.shortLabel, detail: err.localizedDescription, status: .failed))
                self.finishTask(state: .error, message: err.localizedDescription)
            }
        }
    }

    private func recordTurn(user: String, assistant: String) {
        conversationTurns.append(ConversationTurn(user: user, assistant: assistant))
        if conversationTurns.count > 8 {
            conversationTurns.removeFirst(conversationTurns.count - 8)
        }
    }

    func parseColorChangeCommand(_ lower: String) -> (target: String, name: String, hex: String)? {
        guard lower.contains("color") || lower.contains("colour") else { return nil }
        let palette: [(String, String)] = [
            ("blue", "#2563EB"), ("cyan", "#0891B2"), ("teal", "#0D9488"),
            ("green", "#16A34A"), ("purple", "#7C3AED"), ("violet", "#7C3AED"),
            ("orange", "#EA580C"), ("red", "#DC2626"), ("yellow", "#FACC15"),
            ("pink", "#DB2777"), ("white", "#F8FAFC"), ("black", "#0F172A"), ("dark", "#0F172A")
        ]
        guard let matched = palette.first(where: { lower.contains($0.0) }) else { return nil }
        let target: String
        if lower.contains("text") || lower.contains("font") {
            target = "text"
        } else if lower.contains("background") || lower.contains("bg") {
            target = "background"
        } else {
            target = "overlay"
        }
        return (target, matched.0, matched.1)
    }

    func startTask(_ rawGoal: String, overrideMode: AgentMode? = nil) {
        let goal = rawGoal.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !goal.isEmpty else { return }

        stopTask(reason: nil)
        if let mode = overrideMode {
            settings.mode = mode
        }

        activeGoal = goal
        steeringNotes = []
        promptText = ""
        steps = []
        elapsedSeconds = 0
        budgetWarningShown = false
        liveFramesCaptured = 0
        isRunning = true
        statusMessage = "Working on \"\(goal)\""
        capture.resetDiffCache()

        // Start continuous ScreenCaptureKit live feed if screenshots are enabled
        if settings.sendScreenshots {
            let bundleID = settings.privateTargetAppBundleID
            let excluded = settings.excludedBundleIDs
            capture.startLiveFeed(
                targetBundleIDProvider: { bundleID },
                excludedBundleIDsProvider: { excluded },
                frameIntervalNs: settings.inferenceSpeed.liveFeedIntervalNs
            ) { [weak self] changed, count in
                Task { @MainActor in
                    guard let self = self else { return }
                    self.liveFramesCaptured = count
                    self.frameStatus = FrameStatusInfo(
                        lastChanged: changed,
                        timestamp: Date(),
                        summary: changed ? "Live feed · Frame #\(count) · Changed" : "Live feed · Frame #\(count) · Steady"
                    )
                }
            }
        }

        elapsedTimer?.invalidate()
        elapsedTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self = self else { return }
                self.elapsedSeconds += 1
                let budgetSec = max(1, self.settings.sessionBudgetMinutes) * 60
                let warnSec = max(1, Int(Double(budgetSec) * 0.8))
                if !self.budgetWarningShown && self.elapsedSeconds >= warnSec && self.elapsedSeconds < budgetSec {
                    self.budgetWarningShown = true
                    let remaining = max(1, budgetSec - self.elapsedSeconds)
                    self.onScreenReplyText = "Session budget 80% used (\(remaining)s remaining)."
                }
                if self.elapsedSeconds >= budgetSec {
                    self.stopTask(reason: "Paused — reached \(self.settings.sessionBudgetMinutes)m session budget")
                }
            }
        }

        // 1. Instant Offline Commands (zero latency, no model required)
        if let instantAction = executor.tryParseInstantCommand(goal) {
            steps.append(StepLogEntry(title: "Heard \"\(goal)\"", detail: "Instant offline command", status: .completed))
            if instantAction.action == .clearAnnotations {
                clearAnnotations()
                steps.append(StepLogEntry(title: instantAction.shortLabel, detail: "Removed all visual overlays.", status: .completed))
                finishTask(state: .done, message: "Cleared marks.")
                return
            }
            Task { @MainActor in
                let tObs = Date()
                let snapshot = await self.capture.capture(
                    targetBundleID: self.settings.privateTargetAppBundleID,
                    excludedBundleIDs: self.settings.excludedBundleIDs,
                    includeScreenshot: false
                )
                let obsMs = Int(Date().timeIntervalSince(tObs) * 1000)
                self.dropState = .working
                self.dropCallout = instantAction.shortLabel
                let execMode: AgentMode = self.settings.mode == .dryRun ? .dryRun : .drive
                let tDisp = Date()
                let result = self.executor.execute(instantAction, mode: execMode, mouseSpeed: self.settings.mouseSpeed, snapshot: snapshot)
                let dispMs = Int(Date().timeIntervalSince(tDisp) * 1000)
                switch result {
                case .success(let detail):
                    self.lastExecutedAction = instantAction
                    self.steps.append(StepLogEntry(title: instantAction.shortLabel, detail: detail, status: .completed, isDryRun: execMode == .dryRun))
                    if self.settings.speakReplies, let say = instantAction.say { self.voice.speak(say) }
                    let rec = SixClocksTelemetry.shared.record(
                        goal: goal, action: instantAction.shortLabel, mode: execMode.rawValue,
                        observationMs: obsMs, transportMs: 0, inferenceMs: 0, dispatchMs: dispMs, appResponseMs: 0, feedbackMs: 0,
                        persistToDisk: self.settings.enableSixClocksLogging
                    )
                    self.recentClocks.append(rec)
                    if self.recentClocks.count > 30 { self.recentClocks.removeFirst() }
                    self.finishTask(state: .done, message: detail)
                case .failure(let err):
                    self.steps.append(StepLogEntry(title: instantAction.shortLabel, detail: err.localizedDescription, status: .failed))
                    self.finishTask(state: .error, message: err.localizedDescription)
                }
            }
            return
        }

        // 2. Full Observe → Plan → Safety Check → Act / Annotate loop
        steps.append(StepLogEntry(title: "Heard \"\(goal)\"", detail: "\(settings.mode.rawValue) · \(settings.provider.rawValue)", status: .completed))

        runTask = Task { [weak self] in
            await self?.executeAgentLoop(goal: goal)
        }
    }

    func stopTask(reason: String? = "Stopped by user") {
        runTask?.cancel()
        runTask = nil
        elapsedTimer?.invalidate()
        elapsedTimer = nil
        confirmationTimer?.invalidate()
        confirmationTimer = nil
        if let cont = confirmationContinuation {
            confirmationContinuation = nil
            cont.resume(returning: false)
        }
        pendingConfirmation = nil
        capture.stopLiveFeed()
        executor.releaseAllModifiers()
        voice.stopSpeaking()
        isRunning = false

        if let reason = reason {
            statusMessage = reason
            dropState = .paused
            dropCallout = reason
            steps.append(StepLogEntry(title: reason, detail: "All held keys released.", status: .cancelled))
        }
    }

    func confirmPendingActionNow() {
        confirmationTimer?.invalidate()
        confirmationTimer = nil
        pendingConfirmation = nil
        if let cont = confirmationContinuation {
            confirmationContinuation = nil
            cont.resume(returning: true)
        }
    }

    func cancelPendingAction() {
        confirmationTimer?.invalidate()
        confirmationTimer = nil
        pendingConfirmation = nil
        if let cont = confirmationContinuation {
            confirmationContinuation = nil
            cont.resume(returning: false)
        }
    }

    // MARK: - Core Agent Loop

    private func executeAgentLoop(goal: String) async {
        var history: [String] = []
        var lastActionSignature: String? = nil
        let maxSteps = max(1, settings.maxStepsPerTask)

        for stepIdx in 0..<maxSteps {
            if Task.isCancelled { return }

            dropState = .thinking
            dropCallout = "Watching \(settings.privateTargetAppBundleID == nil ? "screen" : "app")…"
            let tObs = Date()
            let snapshot = await capture.capture(
                targetBundleID: settings.privateTargetAppBundleID,
                excludedBundleIDs: settings.excludedBundleIDs,
                includeScreenshot: settings.sendScreenshots,
                maxOCRLines: settings.inferenceSpeed.maxOCRLines
            )
            let obsMs = Int(Date().timeIntervalSince(tObs) * 1000)
            updateScreenContextTerms(from: snapshot)
            frameStatus = FrameStatusInfo(
                lastChanged: snapshot.frameChanged,
                timestamp: Date(),
                summary: "\(snapshot.frontmostAppName) · \(snapshot.visibleWindows.count) win · \(snapshot.ocrLines.count) OCR · \(snapshot.elements.count) AX"
            )

            // Optional Freefall-style line-by-line streaming command execution
            if settings.enableStreamingCommands {
                let tStream = Date()
                var streamFinished = false
                do {
                    try await llm.streamActions(
                        goal: goal, intentHint: currentIntentHint, mode: settings.mode,
                        snapshot: snapshot, history: history, recentTurns: conversationTurns,
                        steeringNotes: steeringNotes, stepIndex: stepIdx, settings: settings
                    ) { [weak self] streamedAction in
                        guard let self = self, !Task.isCancelled else { return false }
                        let inferMs = Int(Date().timeIntervalSince(tStream) * 1000)
                        if streamedAction.action == .done {
                            let summary = streamedAction.say ?? streamedAction.reason
                            self.steps.append(StepLogEntry(title: "Done", detail: summary, status: .completed, isDryRun: self.settings.mode == .dryRun))
                            self.recordTurn(user: goal, assistant: summary)
                            if self.settings.showOnScreenReplies && !summary.isEmpty { self.onScreenReplyText = summary }
                            if self.settings.speakReplies { self.voice.speak(summary) }
                            streamFinished = true
                            self.finishTask(state: .done, message: summary)
                            return false
                        }
                        if self.settings.requireConfirmationForRiskyActions,
                           self.settings.mode == .background || self.settings.mode == .drive,
                           let riskReason = self.executor.detectRiskReason(for: streamedAction, snapshot: snapshot) {
                            let ok = await self.requestUserConfirmation(action: streamedAction, riskReason: riskReason)
                            if !ok { streamFinished = true; self.finishTask(state: .paused, message: "Cancelled risky step."); return false }
                        }
                        let tDisp = Date()
                        if self.settings.mode == .drive { self.onBeforeDriveAction?() }
                        self.isAgentDrivingPointer = true; self.isAgentSendingKeystrokes = true
                        let res = self.executor.execute(streamedAction, mode: self.settings.mode, mouseSpeed: self.settings.mouseSpeed, snapshot: snapshot)
                        let dispMs = Int(Date().timeIntervalSince(tDisp) * 1000)
                        self.isAgentDrivingPointer = false; self.isAgentSendingKeystrokes = false
                        self.agentPointerGraceUntil = Date().addingTimeInterval(0.25)
                        self.agentKeystrokeGraceUntil = Date().addingTimeInterval(0.25)
                        switch res {
                        case .success(let detail):
                            self.lastExecutedAction = streamedAction
                            self.steps.append(StepLogEntry(title: "Stream: \(streamedAction.shortLabel)", detail: detail, status: .completed, isDryRun: self.settings.mode == .dryRun))
                            history.append("\(streamedAction.shortLabel) -> \(detail)")
                            let rec = SixClocksTelemetry.shared.record(
                                goal: goal, action: streamedAction.shortLabel, mode: self.settings.mode.rawValue,
                                observationMs: obsMs, transportMs: 0, inferenceMs: inferMs, dispatchMs: dispMs, appResponseMs: 0, feedbackMs: 0,
                                persistToDisk: self.settings.enableSixClocksLogging
                            )
                            self.recentClocks.append(rec)
                            if self.recentClocks.count > 30 { self.recentClocks.removeFirst() }
                            return true
                        case .failure(let err):
                            self.steps.append(StepLogEntry(title: streamedAction.shortLabel, detail: err.localizedDescription, status: .failed))
                            streamFinished = true
                            self.finishTask(state: .error, message: err.localizedDescription)
                            return false
                        }
                    }
                } catch {
                    if Task.isCancelled { return }
                    steps.append(StepLogEntry(title: "Stream error", detail: error.localizedDescription, status: .failed))
                    finishTask(state: .error, message: error.localizedDescription)
                    return
                }
                if streamFinished { return }
                try? await Task.sleep(nanoseconds: settings.mouseSpeed.stepSettleNanoseconds)
                continue
            }

            let tInfer = Date()
            let planned: AgentAction
            do {
                planned = try await llm.planNextAction(
                    goal: goal,
                    intentHint: currentIntentHint,
                    mode: settings.mode,
                    snapshot: snapshot,
                    history: history,
                    recentTurns: conversationTurns,
                    steeringNotes: steeringNotes,
                    stepIndex: stepIdx,
                    settings: settings
                )
            } catch {
                if Task.isCancelled { return }
                steps.append(StepLogEntry(title: "Model error", detail: error.localizedDescription, status: .failed))
                finishTask(state: .error, message: error.localizedDescription)
                return
            }
            let inferMs = Int(Date().timeIntervalSince(tInfer) * 1000)

            if Task.isCancelled { return }

            if planned.action == .ask {
                let question = planned.say ?? planned.reason
                steps.append(StepLogEntry(title: "Clarifying question", detail: question, status: .completed))
                onScreenReplyText = question
                recordTurn(user: goal, assistant: question)
                if settings.speakReplies { voice.speak(question) }
                finishTask(state: .done, message: question)
                return
            }

            if planned.action == .done {
                let summary = planned.say ?? planned.reason
                steps.append(StepLogEntry(title: "Done", detail: summary, status: .completed, isDryRun: settings.mode == .dryRun))
                recordTurn(user: goal, assistant: summary)
                if settings.showOnScreenReplies && !summary.isEmpty {
                    onScreenReplyText = summary
                }
                if settings.speakReplies { voice.speak(summary) }
                finishTask(state: .done, message: summary)
                return
            }

            // Duplicate-action loop breaker via FastDecisionGate
            let sig = "\(planned.action.rawValue)|\(planned.elementId ?? -1)|\(planned.reason)|\(planned.say ?? "")"
            if FastDecisionGate.isActionRepeated(signature: sig, lastSignature: lastActionSignature) {
                let msg = "Stopped repeated step: \(planned.shortLabel)"
                steps.append(StepLogEntry(title: "Completed (stopped repeat)", detail: msg, status: .completed, isDryRun: settings.mode == .dryRun))
                finishTask(state: .done, message: msg)
                return
            }
            lastActionSignature = sig

            // Handle On-Screen Visual Annotations (Skydive-style circle/box/arrow/note)
            if planned.action == .clearAnnotations {
                clearAnnotations()
                steps.append(StepLogEntry(title: "Cleared on-screen marks", detail: "", status: .completed))
                history.append("Cleared annotations")
                continue
            }

            if planned.action == .annotate {
                let pt = executor.resolveTargetPoint(for: planned, snapshot: snapshot) ?? CGPoint(x: snapshot.screenSize.width / 2, y: snapshot.screenSize.height / 2)
                let matchedNode = planned.elementId.flatMap { id in snapshot.elements.first { $0.id == id } }
                let ann = ScreenAnnotation(
                    kind: planned.annotationKind ?? .circle,
                    x: pt.x,
                    y: pt.y,
                    width: planned.width ?? max(76, matchedNode?.width ?? 110),
                    height: planned.height ?? max(44, matchedNode?.height ?? 48),
                    endX: planned.endX,
                    endY: planned.endY,
                    label: planned.say ?? planned.reason,
                    colorHex: planned.color ?? settings.annotationColorHex
                )
                annotations.append(ann)
                dropPosition = pt
                dropState = .guiding
                dropCallout = ann.label
                steps.append(StepLogEntry(title: "Annotated: \(ann.kind.rawValue)", detail: ann.label, status: .completed))
                if settings.speakReplies || settings.mode == .guide, let say = planned.say {
                    voice.speak(say)
                }
                if settings.mode == .guide {
                    finishTask(state: .done, message: ann.label)
                    return
                }
                history.append("Annotated \(ann.kind.rawValue) at (\(Int(pt.x)),\(Int(pt.y)))")
                continue
            }

            if let pt = executor.resolveTargetPoint(for: planned, snapshot: snapshot) {
                dropPosition = pt
                lastAgentMousePosition = pt
            }

            // Safety check for risky actions
            if settings.requireConfirmationForRiskyActions,
               settings.mode == .background || settings.mode == .drive,
               let riskReason = executor.detectRiskReason(for: planned, snapshot: snapshot) {
                dropState = .confirming
                dropCallout = "Confirm: \(planned.shortLabel)"
                if settings.speakReplies {
                    voice.speak("Waiting for your OK before: \(planned.shortLabel)")
                }

                let approved = await requestUserConfirmation(action: planned, riskReason: riskReason)
                if Task.isCancelled { return }
                if !approved {
                    steps.append(StepLogEntry(title: planned.shortLabel, detail: "Cancelled at safety check.", status: .cancelled))
                    finishTask(state: .paused, message: "Cancelled risky step.")
                    return
                }
            }

            let entryIndex = steps.count
            steps.append(StepLogEntry(
                title: planned.shortLabel,
                detail: settings.mode == .dryRun ? "Dry-run preview (not clicked)" : "Running…",
                status: .active,
                isDryRun: settings.mode == .dryRun
            ))

            dropState = (settings.mode == .guide || planned.action == .guide) ? .guiding : .working
            dropCallout = planned.say ?? planned.shortLabel
            dropRippleCounter += 1

            if settings.mode == .drive {
                onBeforeDriveAction?()
            }
            isAgentDrivingPointer = true
            isAgentSendingKeystrokes = true
            let tDisp = Date()
            let execResult = executor.execute(planned, mode: settings.mode, mouseSpeed: settings.mouseSpeed, snapshot: snapshot)
            let dispMs = Int(Date().timeIntervalSince(tDisp) * 1000)
            isAgentDrivingPointer = false
            isAgentSendingKeystrokes = false
            agentPointerGraceUntil = Date().addingTimeInterval(0.25)
            agentKeystrokeGraceUntil = Date().addingTimeInterval(0.25)
            if let cur = CGEvent(source: nil)?.location {
                lastAgentMousePosition = cur
            }
            let tFeed = Date()
            switch execResult {
            case .success(let detail):
                lastExecutedAction = planned
                steps[entryIndex].status = .completed
                steps[entryIndex].detail = detail
                history.append("\(planned.shortLabel) -> \(detail)")
                if settings.speakReplies || settings.mode == .guide, let say = planned.say {
                    voice.speak(say)
                }
                let feedMs = Int(Date().timeIntervalSince(tFeed) * 1000)
                let appMs = Int(settings.mouseSpeed.stepSettleNanoseconds / 1_000_000)
                let rec = SixClocksTelemetry.shared.record(
                    goal: goal, action: planned.shortLabel, mode: settings.mode.rawValue,
                    observationMs: obsMs, transportMs: 0, inferenceMs: inferMs, dispatchMs: dispMs, appResponseMs: appMs, feedbackMs: feedMs,
                    persistToDisk: settings.enableSixClocksLogging
                )
                recentClocks.append(rec)
                if recentClocks.count > 30 { recentClocks.removeFirst() }
            case .failure(let err):
                steps[entryIndex].status = .failed
                steps[entryIndex].detail = err.localizedDescription
                if case ActionExecutionError.accessibilityRequired = err {
                    permissions.refresh()
                    permissions.requestAccessibility()
                }
                finishTask(state: .error, message: err.localizedDescription)
                return
            }

            if settings.mode == .guide || planned.action == .guide {
                finishTask(state: .done, message: planned.say ?? planned.shortLabel)
                return
            }

            try? await Task.sleep(nanoseconds: settings.mouseSpeed.stepSettleNanoseconds)
        }

        finishTask(state: .done, message: "Reached step limit (\(maxSteps)).")
    }

    private func requestUserConfirmation(action: AgentAction, riskReason: String) async -> Bool {
        let initialSeconds = max(3, settings.confirmationCountdownSeconds)
        pendingConfirmation = PendingConfirmation(action: action, riskReason: riskReason, remainingSeconds: initialSeconds)

        return await withCheckedContinuation { continuation in
            self.confirmationContinuation = continuation
            self.confirmationTimer?.invalidate()
            self.confirmationTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
                Task { @MainActor in
                    guard let self = self, var pending = self.pendingConfirmation else { return }
                    pending.remainingSeconds -= 1
                    if pending.remainingSeconds <= 0 {
                        self.cancelPendingAction()
                    } else {
                        self.pendingConfirmation = pending
                    }
                }
            }
        }
    }

    private func finishTask(state: DropState, message: String) {
        capture.stopLiveFeed()
        elapsedTimer?.invalidate()
        elapsedTimer = nil
        isRunning = false
        dropState = state
        dropCallout = message
        statusMessage = message

        if state == .done {
            if continuousVoiceSessionActive && settings.liveVoiceMode && !isMicMuted && !voice.isSpeaking {
                scheduleContinuousListeningResume(delaySeconds: 0.45)
            } else {
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 2_800_000_000)
                    if !self.isRunning && self.dropState == .done {
                        self.dropState = .idle
                        self.dropCallout = ""
                    }
                }
            }
        }
    }

    // MARK: - Global Safety Monitors (Esc × 2 Emergency Stop + Drive Mode Human Takeover)

    private func setupGlobalSafetyMonitors() {
        globalKeyMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            Task { @MainActor in
                guard let self = self else { return }
                if event.keyCode == 53 { // Escape x 2 emergency stop (1.0s window)
                    let now = Date()
                    if now.timeIntervalSince(self.lastEscPressTime) <= 1.0 {
                        if self.isRunning || self.voice.isListening || self.voice.isSpeaking {
                            self.voice.stopListening(submit: false)
                            self.stopTask(reason: "Emergency stop (Esc × 2)")
                        }
                    }
                    self.lastEscPressTime = now
                    return
                }
                // Physical keyboard input priority: typing pauses Drive mode immediately
                if self.isRunning && self.settings.mode == .drive {
                    if self.isAgentSendingKeystrokes || Date() < self.agentKeystrokeGraceUntil || self.showHUDTextInput {
                        return
                    }
                    self.stopTask(reason: "Paused — you typed on the keyboard")
                }
            }
        }

        globalMouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved, .leftMouseDown]) { [weak self] event in
            Task { @MainActor in
                guard let self = self, self.isRunning, self.settings.mode == .drive else { return }
                // Ignore Direct's own synthetic CGEvent cursor moves & clicks
                if self.isAgentDrivingPointer || Date() < self.agentPointerGraceUntil { return }
                let mouseLoc = NSEvent.mouseLocation
                let screenH = NSScreen.main?.frame.height ?? 982
                let topLeftPt = CGPoint(x: mouseLoc.x, y: screenH - mouseLoc.y)
                if let agentPt = self.lastAgentMousePosition {
                    let dist = hypot(topLeftPt.x - agentPt.x, topLeftPt.y - agentPt.y)
                    if dist > self.settings.pointerTolerance.movementThresholdPx {
                        self.stopTask(reason: "Paused — you moved the pointer")
                    }
                }
            }
        }
    }

    // MARK: - Local HTTP API Wiring

    private func configureLocalAPIServer() {
        apiServer.onStatusRequest = { [weak self] in
            await MainActor.run {
                guard let self = self else { return [:] }
                return [
                    "running": self.isRunning,
                    "mode": self.settings.mode.rawValue,
                    "mouse_speed": self.settings.mouseSpeed.rawValue,
                    "provider": self.settings.provider.rawValue,
                    "model": self.settings.modelName,
                    "drop_state": self.dropState.rawValue,
                    "active_goal": self.activeGoal,
                    "annotations_count": self.annotations.count,
                    "step_count": self.steps.count,
                    "has_accessibility": self.permissions.hasAccessibility,
                    "has_screen_recording": self.permissions.hasScreenRecording
                ]
            }
        }

        apiServer.onElementsRequest = { [weak self] in
            guard let self = self else { return [] }
            let (targetBID, excluded) = await MainActor.run { (self.settings.privateTargetAppBundleID, self.settings.excludedBundleIDs) }
            let snap = await self.capture.capture(targetBundleID: targetBID, excludedBundleIDs: excluded, includeScreenshot: false)
            return snap.elements.map {
                ["id": $0.id, "role": $0.role, "title": $0.title, "x": Int($0.center.x), "y": Int($0.center.y)]
            }
        }

        apiServer.onObserveRequest = { [weak self] in
            guard let self = self else { return [:] }
            let (targetBID, excluded, maxOCR) = await MainActor.run {
                (self.settings.privateTargetAppBundleID, self.settings.excludedBundleIDs, self.settings.inferenceSpeed.maxOCRLines)
            }
            let snap = await self.capture.capture(targetBundleID: targetBID, excludedBundleIDs: excluded, includeScreenshot: false, maxOCRLines: maxOCR)
            return [
                "frontmost_app": snap.frontmostAppName,
                "bundle_id": snap.frontmostBundleID,
                "screen": ["width": Int(snap.screenSize.width), "height": Int(snap.screenSize.height)],
                "windows": snap.visibleWindows.map { ["owner": $0.ownerName, "title": $0.title, "x": Int($0.x), "y": Int($0.y), "w": Int($0.width), "h": Int($0.height)] },
                "ocr_lines": snap.ocrLines.prefix(80).map { ["text": $0.text, "x": Int($0.x), "y": Int($0.y)] },
                "elements": snap.elements.map { ["id": $0.id, "role": $0.role, "title": $0.title, "x": Int($0.center.x), "y": Int($0.center.y)] }
            ]
        }

        apiServer.onActRequest = { [weak self] command in
            await MainActor.run {
                self?.steerOrStartTask(command, overrideMode: nil)
                return ["accepted": true, "command": command]
            }
        }

        apiServer.onTelemetryRequest = { [weak self] in
            await MainActor.run {
                guard let self = self else { return [] }
                return self.recentClocks.map {
                    [
                        "timestamp": $0.timestamp, "goal": $0.goal, "action": $0.action, "mode": $0.mode,
                        "observation_ms": $0.observationMs, "transport_ms": $0.transportMs,
                        "inference_ms": $0.inferenceMs, "dispatch_ms": $0.dispatchMs,
                        "app_response_ms": $0.appResponseMs, "feedback_ms": $0.feedbackMs, "total_ms": $0.totalMs
                    ]
                }
            }
        }

        apiServer.onStartTaskRequest = { [weak self] text, mode in
            await MainActor.run {
                self?.steerOrStartTask(text, overrideMode: mode)
                return ["accepted": true, "goal": text, "mode": (mode ?? self?.settings.mode ?? .dryRun).rawValue]
            }
        }

        apiServer.onStopRequest = { [weak self] in
            await MainActor.run {
                self?.stopTask(reason: "Stopped via local API")
                return ["stopped": true]
            }
        }
    }

    private func syncLocalServerState() {
        if settings.enableLocalAPIServer {
            apiServer.start(port: settings.localAPIPort)
        } else {
            apiServer.stop()
        }
    }
}
