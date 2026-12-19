import SwiftUI

struct MenuBarPopoverView: View {
    @ObservedObject var controller: AgentController
    @ObservedObject var voice: VoiceController
    @ObservedObject var permissions: PermissionsManager
    let onOpenSettings: () -> Void
    let onQuit: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider().opacity(0.4)

            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    promptInputCard
                    modePickerCard
                    scopeAndModelRow

                    if let pending = controller.pendingConfirmation {
                        safetyConfirmationBanner(pending)
                    }

                    if !controller.steps.isEmpty || controller.isRunning {
                        liveStepLogCard
                    } else {
                        quickTryChips
                    }

                    if !permissions.hasAccessibility || !permissions.hasScreenRecording {
                        permissionsNoticeBanner
                    }
                }
                .padding(14)
            }
            .frame(maxHeight: 440)

            Divider().opacity(0.4)
            footerBar
        }
        .frame(width: 390)
        .background(.ultraThinMaterial)
        .onAppear {
            permissions.refresh()
            controller.refreshRunningApps()
        }
    }

    // MARK: - Header

    private var headerBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "drop.fill")
                .font(.system(size: 15, weight: .bold))
                .foregroundStyle(statusColor)

            Text("Direct")
                .font(.system(size: 14, weight: .bold, design: .rounded))

            Text(controller.dropState.rawValue)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(statusColor)
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(statusColor.opacity(0.14), in: Capsule())

            Spacer()

            Button(action: onOpenSettings) {
                Image(systemName: "gearshape")
                    .font(.system(size: 13))
            }
            .buttonStyle(.plain)
            .help("Settings & Permissions")

            Button(action: onQuit) {
                Image(systemName: "power")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help("Quit Direct")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    // MARK: - Prompt Input

    private var promptInputCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Button(action: { controller.toggleListening() }) {
                    Image(systemName: voice.isListening ? "waveform.circle.fill" : "mic.circle.fill")
                        .font(.system(size: 22))
                        .foregroundStyle(voice.isListening ? .blue : .secondary)
                        .symbolEffect(.pulse, isActive: voice.isListening)
                }
                .buttonStyle(.plain)
                .help("Talk (⌃Space)")

                TextField(
                    controller.isRunning ? "Steer Direct mid-task… (or press ⌃Space)" : "Ask Direct to do something… (⌃Space)",
                    text: $controller.promptText
                )
                .textFieldStyle(.plain)
                .font(.system(size: 13))
                .onSubmit {
                    controller.steerOrStartTask(controller.promptText)
                }

                if !controller.annotations.isEmpty {
                    Button("Clear") {
                        controller.clearAnnotations()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }

                if controller.isRunning && controller.promptText.trimmingCharacters(in: .whitespaces).isEmpty {
                    Button("Stop") {
                        controller.stopTask(reason: "Stopped by user")
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                    .controlSize(.small)
                } else {
                    Button {
                        controller.steerOrStartTask(controller.promptText)
                    } label: {
                        Image(systemName: controller.isRunning ? "arrow.triangle.turn.up.right.circle.fill" : "arrow.up.circle.fill")
                            .font(.system(size: 20))
                            .foregroundStyle(controller.promptText.trimmingCharacters(in: .whitespaces).isEmpty ? Color.secondary.opacity(0.4) : Color.accentColor)
                    }
                    .buttonStyle(.plain)
                    .disabled(controller.promptText.trimmingCharacters(in: .whitespaces).isEmpty)
                    .help(controller.isRunning ? "Steer running task" : "Run")
                }
            }
            .padding(9)
            .background(Color(nsColor: .controlBackgroundColor).opacity(0.85), in: RoundedRectangle(cornerRadius: 10))
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .stroke(voice.isListening ? Color.blue.opacity(0.7) : Color.primary.opacity(0.08), lineWidth: 1)
            )

            if voice.isListening {
                HStack(spacing: 6) {
                    ProgressView(value: voice.audioLevel, total: 1.0)
                        .progressViewStyle(.linear)
                        .tint(.blue)
                        .frame(width: 60)
                    Text(voice.liveTranscript.isEmpty ? "Listening… speak now (auto-sends on pause)" : "“\(voice.liveTranscript)”")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.blue)
                        .lineLimit(2)
                }
            }
            if let err = voice.voiceError {
                Text(err)
                    .font(.system(size: 11))
                    .foregroundStyle(.red)
            }
        }
    }

    // MARK: - 4-Mode Selector

    private var modePickerCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            Picker("Mode", selection: $controller.settings.mode) {
                ForEach(AgentMode.allCases) { mode in
                    Text(mode.rawValue).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            HStack(spacing: 5) {
                Image(systemName: controller.settings.mode.systemImage)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                Text(controller.settings.mode.subtitle)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
        }
    }

    // MARK: - Private Scope + Model Chip

    private var scopeAndModelRow: some View {
        HStack(spacing: 8) {
            Menu {
                Button("Whole Screen") {
                    controller.settings.privateTargetAppBundleID = nil
                }
                Divider()
                ForEach(controller.runningApps) { app in
                    Button(app.name) {
                        controller.settings.privateTargetAppBundleID = app.id
                    }
                }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: controller.settings.privateTargetAppBundleID == nil ? "macwindow.on.rectangle" : "lock.app.dashed")
                        .font(.system(size: 10.5))
                    Text(selectedScopeLabel)
                        .font(.system(size: 11, weight: .medium))
                        .lineLimit(1)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(Color.primary.opacity(0.06), in: Capsule())
            }
            .menuStyle(.borderlessButton)
            .fixedSize()

            Spacer()

            Button(action: onOpenSettings) {
                HStack(spacing: 4) {
                    Circle()
                        .fill(controller.settings.provider.isLocal ? Color.green : Color.blue)
                        .frame(width: 6, height: 6)
                    Text("\(controller.settings.provider.rawValue) · \(controller.settings.modelName)")
                        .font(.system(size: 10.5, weight: .medium))
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(Color.primary.opacity(0.06), in: Capsule())
            }
            .buttonStyle(.plain)
        }
    }

    private var selectedScopeLabel: String {
        guard let bid = controller.settings.privateTargetAppBundleID else {
            return "Whole Screen"
        }
        let name = controller.runningApps.first(where: { $0.id == bid })?.name ?? bid
        return "Private: \(name)"
    }

    // MARK: - Safety Confirmation Countdown Banner

    private func safetyConfirmationBanner(_ pending: PendingConfirmation) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Image(systemName: "exclamationmark.shield.fill")
                    .foregroundStyle(.orange)
                Text("Confirm sensitive step")
                    .font(.system(size: 12.5, weight: .bold))
                Spacer()
                Text("\(pending.remainingSeconds)s")
                    .font(.system(size: 12, weight: .bold, design: .monospaced))
                    .foregroundStyle(.orange)
            }

            Text(pending.action.shortLabel)
                .font(.system(size: 12, weight: .semibold))
            Text(pending.riskReason)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)

            HStack(spacing: 8) {
                Button("Cancel") {
                    controller.cancelPendingAction()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Button("Run Now") {
                    controller.confirmPendingActionNow()
                }
                .buttonStyle(.borderedProminent)
                .tint(.orange)
                .controlSize(.small)
            }
        }
        .padding(10)
        .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(Color.orange.opacity(0.45), lineWidth: 1)
        )
    }

    // MARK: - Live Step Log ("Now")

    private var liveStepLogCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("NOW")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.secondary)
                Text(controller.activeGoal)
                    .font(.system(size: 12, weight: .semibold))
                    .lineLimit(1)
                Spacer()
                Text(formatElapsed(controller.elapsedSeconds))
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
            }

            VStack(alignment: .leading, spacing: 6) {
                ForEach(controller.steps) { step in
                    HStack(alignment: .top, spacing: 8) {
                        stepIcon(step.status)
                            .frame(width: 14, height: 14)
                            .padding(.top, 1)

                        VStack(alignment: .leading, spacing: 1) {
                            HStack(spacing: 4) {
                                Text(step.title)
                                    .font(.system(size: 12, weight: .medium))
                                if step.isDryRun {
                                    Text("DRY-RUN")
                                        .font(.system(size: 8.5, weight: .bold))
                                        .padding(.horizontal, 4)
                                        .padding(.vertical, 1)
                                        .background(Color.purple.opacity(0.16), in: Capsule())
                                }
                            }
                            if !step.detail.isEmpty {
                                Text(step.detail)
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                            }
                        }
                    }
                }
            }
        }
        .padding(10)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.65), in: RoundedRectangle(cornerRadius: 10))
    }

    // MARK: - Quick Try Chips

    private var quickTryChips: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("TRY AN INSTANT OR AGENT COMMAND")
                .font(.system(size: 9.5, weight: .bold))
                .foregroundStyle(.secondary)

            let samples = [
                "Open Safari",
                "Scroll down",
                "Next tab",
                "Guide me on this screen",
                "Draft and send a reply (tests safety check)"
            ]

            FlowChipsView(items: samples) { sample in
                controller.startTask(sample)
            }
        }
    }

    // MARK: - Permissions Notice

    private var permissionsNoticeBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "hand.raised.fill")
                .foregroundStyle(.yellow)
            Text("Grant Accessibility & Screen Recording for full control.")
                .font(.system(size: 11))
            Spacer()
            Button("Setup") { onOpenSettings() }
                .buttonStyle(.bordered)
                .controlSize(.mini)
        }
        .padding(8)
        .background(Color.yellow.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
    }

    // MARK: - Footer

    private var footerBar: some View {
        HStack {
            Image(systemName: controller.frameStatus.lastChanged ? "rectangle.inset.filled.on.rectangle" : "pause.rectangle")
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
            Text(controller.frameStatus.summary)
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Spacer()
            Text("Esc × 2 stops")
                .font(.system(size: 10, weight: .medium, design: .monospaced))
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }

    // MARK: - Helpers

    private var statusColor: Color {
        switch controller.dropState {
        case .idle: return .secondary
        case .listening: return .blue
        case .thinking: return .purple
        case .working: return .mint
        case .guiding: return .teal
        case .confirming: return .orange
        case .paused: return .yellow
        case .error: return .red
        case .done: return .green
        }
    }

    @ViewBuilder
    private func stepIcon(_ status: StepStatus) -> some View {
        switch status {
        case .completed:
            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        case .active:
            ProgressView().controlSize(.mini)
        case .cancelled:
            Image(systemName: "minus.circle.fill").foregroundStyle(.orange)
        case .failed:
            Image(systemName: "xmark.circle.fill").foregroundStyle(.red)
        case .pending, .skipped:
            Image(systemName: "circle").foregroundStyle(.secondary)
        }
    }

    private func formatElapsed(_ sec: Int) -> String {
        String(format: "%d:%02d", sec / 60, sec % 60)
    }
}

/// Simple wrapping horizontal layout for quick-try command chips.
struct FlowChipsView: View {
    let items: [String]
    let onTap: (String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            ForEach(items, id: \.self) { item in
                Button(action: { onTap(item) }) {
                    HStack(spacing: 5) {
                        Image(systemName: "sparkle")
                            .font(.system(size: 9.5))
                            .foregroundStyle(.secondary)
                        Text(item)
                            .font(.system(size: 11.5))
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(Color.primary.opacity(0.06), in: Capsule())
                }
                .buttonStyle(.plain)
            }
        }
    }
}
