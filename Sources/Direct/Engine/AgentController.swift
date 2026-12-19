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
    @Published var activeGoal: String = ""
    @Published var steeringNotes: [String] = []
    @Published var isRunning: Bool = false
    @Published var isMicMuted: Bool = false
    @Published var onScreenReplyText: String = ""
    @Published var liveFramesCaptured: Int = 0
    @Published var elapsedSeconds: Int = 0
    @Published var steps: [StepLogEntry] = []
    @Published var pendingConfirmation: PendingConfirmation? = nil
    @Published var frameStatus: FrameStatusInfo = FrameStatusInfo()
    @Published var statusMessage: String = "Ready"
    @Published var availableModels: [String] = []
    @Published var runningApps: [RunningAppOption] = []
    @Published var isFetchingModels: Bool = false
    @Published var dropPulsePhase: Bool = false

    let permissions = PermissionsManager()
    let voice = VoiceController()
    var onBeforeDriveAction: (() -> Void)?

    private var continuousVoiceSessionActive: Bool = false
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
            isMicMuted = false
            continuousVoiceSessionActive = settings.liveVoiceMode
            dropState = .listening
            dropCallout = isRunning ? "Listening to steer…" : "Listening… speak now"
            voice.startListening(autoSubmitOnSilence: true)
        }
    }

    private func scheduleContinuousListeningResume(delaySeconds: Double) {
        guard continuousVoiceSessionActive, settings.liveVoiceMode, !isMicMuted else { return }
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(delaySeconds * 1_000_000_000))
            guard self.continuousVoiceSessionActive,
                  self.settings.liveVoiceMode,
                  !self.isMicMuted,
                  !self.voice.isListening,
                  !self.voice.isSpeaking else { return }
            self.dropState = .listening
            self.dropCallout = self.isRunning ? "Listening to steer…" : "Live listening…"
            self.voice.startListening(autoSubmitOnSilence: true)
        }
    }

    // MARK: - Mid-Task Steering OR New Task (Skydive-style Live Collaboration)

    func steerOrStartTask(_ rawInput: String, overrideMode: AgentMode? = nil) {
        let text = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }

        let lower = text.lowercased()
        if lower == "stop" || lower == "cancel" {
            stopTask(reason: "Stopped by voice/text command")
            promptText = ""
            return
        }
        if lower == "clear marks" || lower == "clear annotations" || lower == "clear drawings" {
            clearAnnotations()
            promptText = ""
            return
        }
        if let hex = parseColorChangeCommand(lower) {
            settings.annotationColorHex = hex
            settings.replyBgColorHex = hex
            onScreenReplyText = "Updated overlay color."
            promptText = ""
            return
        }

        // If already running a task, steer it live instead of restarting!
        if isRunning && overrideMode == nil {
            steeringNotes.append(text)
            promptText = ""
            steps.append(StepLogEntry(title: "Steered: “\(text)”", detail: "Injected live into next step", status: .completed))
            dropCallout = "Steering: \(text)"
            return
        }

        startTask(text, overrideMode: overrideMode)
    }

    private func parseColorChangeCommand(_ lower: String) -> String? {
        guard lower.contains("color") || lower.contains("colour") else { return nil }
        let palette: [String: String] = [
            "blue": "#2563EB", "cyan": "#0891B2", "teal": "#0D9488",
            "green": "#16A34A", "purple": "#7C3AED", "violet": "#7C3AED",
            "orange": "#EA580C", "red": "#DC2626", "yellow": "#CA8A04",
            "pink": "#DB2777", "black": "#0F172A", "dark": "#0F172A"
        ]
        for (name, hex) in palette where lower.contains(name) {
            return hex
        }
        return nil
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
        liveFramesCaptured = 0
        isRunning = true
        statusMessage = "Working on \"\(goal)\""
        capture.resetDiffCache()

        // Start continuous ScreenCaptureKit live feed if screenshots are enabled
        if settings.sendScreenshots {
            let bundleID = settings.privateTargetAppBundleID
            capture.startLiveFeed(targetBundleIDProvider: { bundleID }) { [weak self] changed, count in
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
                let snapshot = await self.capture.capture(targetBundleID: self.settings.privateTargetAppBundleID, includeScreenshot: false)
                self.dropState = .working
                self.dropCallout = instantAction.shortLabel
                let result = self.executor.execute(instantAction, mode: self.settings.mode == .dryRun ? .dryRun : .drive, mouseSpeed: self.settings.mouseSpeed, snapshot: snapshot)
                switch result {
                case .success(let detail):
                    self.steps.append(StepLogEntry(title: instantAction.shortLabel, detail: detail, status: .completed, isDryRun: self.settings.mode == .dryRun))
                    if self.settings.speakReplies, let say = instantAction.say { self.voice.speak(say) }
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
            let snapshot = await capture.capture(
                targetBundleID: settings.privateTargetAppBundleID,
                includeScreenshot: settings.sendScreenshots
            )
            frameStatus = FrameStatusInfo(
                lastChanged: snapshot.frameChanged,
                timestamp: Date(),
                summary: "\(snapshot.frontmostAppName) · \(snapshot.visibleWindows.count) win · \(snapshot.ocrLines.count) OCR · \(snapshot.elements.count) AX"
            )

            let planned: AgentAction
            do {
                planned = try await llm.planNextAction(
                    goal: goal,
                    mode: settings.mode,
                    snapshot: snapshot,
                    history: history,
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

            if Task.isCancelled { return }

            if planned.action == .done {
                let summary = planned.say ?? planned.reason
                steps.append(StepLogEntry(title: "Done", detail: summary, status: .completed, isDryRun: settings.mode == .dryRun))
                if settings.showOnScreenReplies && !summary.isEmpty {
                    onScreenReplyText = summary
                }
                if settings.speakReplies { voice.speak(summary) }
                finishTask(state: .done, message: summary)
                return
            }

            // Duplicate-action loop breaker
            let sig = "\(planned.action.rawValue)|\(planned.elementId ?? -1)|\(planned.reason)|\(planned.say ?? "")"
            if sig == lastActionSignature {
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
            let execResult = executor.execute(planned, mode: settings.mode, mouseSpeed: settings.mouseSpeed, snapshot: snapshot)
            isAgentDrivingPointer = false
            agentPointerGraceUntil = Date().addingTimeInterval(0.25)
            if let cur = CGEvent(source: nil)?.location {
                lastAgentMousePosition = cur
            }
            switch execResult {
            case .success(let detail):
                steps[entryIndex].status = .completed
                steps[entryIndex].detail = detail
                history.append("\(planned.shortLabel) -> \(detail)")
                if settings.speakReplies || settings.mode == .guide, let say = planned.say {
                    voice.speak(say)
                }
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
            if event.keyCode == 53 { // Escape
                Task { @MainActor in
                    guard let self = self else { return }
                    let now = Date()
                    if now.timeIntervalSince(self.lastEscPressTime) <= 0.8 {
                        if self.isRunning || self.voice.isListening || self.voice.isSpeaking {
                            self.voice.stopListening(submit: false)
                            self.stopTask(reason: "Emergency stop (Esc × 2)")
                        }
                    }
                    self.lastEscPressTime = now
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
                    "step_count": self.steps.count
                ]
            }
        }

        apiServer.onElementsRequest = { [weak self] in
            guard let self = self else { return [] }
            let targetBID = await MainActor.run { self.settings.privateTargetAppBundleID }
            let snap = await self.capture.capture(targetBundleID: targetBID, includeScreenshot: false)
            return snap.elements.map {
                ["id": $0.id, "role": $0.role, "title": $0.title, "x": Int($0.center.x), "y": Int($0.center.y)]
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
