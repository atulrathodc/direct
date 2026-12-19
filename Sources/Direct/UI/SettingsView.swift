import SwiftUI

struct SettingsView: View {
    @ObservedObject var controller: AgentController
    @ObservedObject var permissions: PermissionsManager

    var body: some View {
        TabView {
            modelsTab
                .tabItem { Label("Models", systemImage: "cpu") }

            generalTab
                .tabItem { Label("General", systemImage: "slider.horizontal.3") }

            permissionsTab
                .tabItem { Label("Permissions", systemImage: "hand.raised") }

            developerTab
                .tabItem { Label("Shortcuts & API", systemImage: "terminal") }
        }
        .padding(16)
        .frame(width: 520, height: 460)
        .onAppear {
            permissions.refresh()
            controller.refreshRunningApps()
        }
    }

    // MARK: - Models Tab

    private var modelsTab: some View {
        Form {
            Section("AI Provider") {
                Picker("Provider", selection: Binding(
                    get: { controller.settings.provider },
                    set: { newProvider in
                        controller.settings.provider = newProvider
                        controller.settings.baseURL = newProvider.defaultBaseURL
                        controller.settings.modelName = newProvider.defaultModel
                        controller.settings.sendScreenshots = newProvider.supportsVisionByDefault
                    }
                )) {
                    ForEach(ProviderKind.allCases) { provider in
                        Text(provider.rawValue).tag(provider)
                    }
                }

                if controller.settings.provider != .demo {
                    TextField("Base URL", text: $controller.settings.baseURL, prompt: Text(controller.settings.provider.baseURLPlaceholder))
                    TextField("Model Name", text: $controller.settings.modelName)

                    SecureField(
                        controller.settings.provider.isLocal ? "API Token (optional)" : "API Key",
                        text: $controller.settings.apiKey,
                        prompt: Text(controller.settings.provider.isLocal ? "Optional bearer token for oMLX / local server" : "Enter API key")
                    )

                    HStack {
                        Button(controller.isFetchingModels ? "Checking…" : "Auto-Detect Models") {
                            controller.isFetchingModels = true
                            Task {
                                await controller.fetchModels()
                                controller.isFetchingModels = false
                            }
                        }
                        .disabled(controller.isFetchingModels || controller.settings.baseURL.isEmpty)

                        if !controller.availableModels.isEmpty {
                            Picker("Detected", selection: $controller.settings.modelName) {
                                ForEach(controller.availableModels, id: \.self) { m in
                                    Text(m).tag(m)
                                }
                            }
                            .labelsHidden()
                        }
                    }

                    Toggle("Send compressed screenshots (for vision models)", isOn: $controller.settings.sendScreenshots)
                } else {
                    Text("Demo mode runs a safe offline rehearsal without any API key or network traffic.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            if !controller.statusMessage.isEmpty {
                Section("Status") {
                    Text(controller.statusMessage)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
    }

    // MARK: - General & Safety Tab

    private var generalTab: some View {
        Form {
            Section("Speed & Control (Skydive-Style)") {
                Picker("Response Speed", selection: $controller.settings.inferenceSpeed) {
                    ForEach(InferenceSpeed.allCases) { speed in
                        Text(speed.rawValue).tag(speed)
                    }
                }

                Picker("Mouse & Step Speed", selection: $controller.settings.mouseSpeed) {
                    ForEach(MouseSpeed.allCases) { speed in
                        Text(speed.rawValue).tag(speed)
                    }
                }

                Picker("Pointer Tolerance (Drive Mode)", selection: $controller.settings.pointerTolerance) {
                    ForEach(PointerTolerance.allCases) { tol in
                        Text(tol.rawValue).tag(tol)
                    }
                }

                Stepper("Max steps per task: \(controller.settings.maxStepsPerTask)",
                        value: $controller.settings.maxStepsPerTask, in: 1...30)

                Toggle("Streaming line-by-line commands (execute as lines arrive)", isOn: $controller.settings.enableStreamingCommands)
                Toggle("Log Six Clocks latency telemetry (~/.direct/telemetry.jsonl)", isOn: $controller.settings.enableSixClocksLogging)
                if let last = controller.recentClocks.last {
                    Text("Last step: obs \(last.observationMs)ms · infer \(last.inferenceMs)ms · dispatch \(last.dispatchMs)ms · total \(last.totalMs)ms")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }

            Section("Safety, Privacy & Excluded Apps") {
                Toggle("Ask before risky steps (send, delete, pay, passwords)", isOn: $controller.settings.requireConfirmationForRiskyActions)

                Stepper("Confirmation countdown: \(controller.settings.confirmationCountdownSeconds)s",
                        value: $controller.settings.confirmationCountdownSeconds, in: 3...60)

                Toggle("Zero-retention off: write local LLM debug log (/tmp)", isOn: $controller.settings.enableDebugLogging)

                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("Exclude apps from screen capture (hidden from ScreenCaptureKit & AI):")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("Refresh") { controller.refreshRunningApps() }
                            .font(.caption2)
                    }
                    ForEach(controller.runningApps.prefix(8)) { app in
                        Toggle(app.name, isOn: Binding(
                            get: { controller.settings.excludedBundleIDs.contains(app.id) },
                            set: { hide in
                                if hide {
                                    if !controller.settings.excludedBundleIDs.contains(app.id) {
                                        controller.settings.excludedBundleIDs.append(app.id)
                                    }
                                } else {
                                    controller.settings.excludedBundleIDs.removeAll { $0 == app.id }
                                }
                            }
                        ))
                        .font(.caption)
                    }
                }
            }

            Section("Custom Instructions") {
                TextField("e.g., Always leave emails as drafts; prefer Chrome over Safari", text: $controller.settings.customInstructions, axis: .vertical)
                    .lineLimit(2...4)
            }

            Section("Voice, Annotations & Companion") {
                Toggle("Show customizable on-screen text reply card", isOn: $controller.settings.showOnScreenReplies)
                Picker("Reply Background", selection: $controller.settings.replyBgColorHex) {
                    Text("Midnight").tag("#0F172A")
                    Text("Ocean Blue").tag("#2563EB")
                    Text("Teal").tag("#0D9488")
                    Text("Purple").tag("#7C3AED")
                    Text("Forest").tag("#16A34A")
                }
                Picker("Reply Text", selection: $controller.settings.replyTextColorHex) {
                    Text("White").tag("#F8FAFC")
                    Text("Yellow").tag("#FACC15")
                    Text("Cyan").tag("#38BDF8")
                }
                Picker("Speech-to-Text Engine", selection: $controller.settings.sttBackend) {
                    ForEach(STTBackend.allCases) { backend in
                        Text(backend.rawValue).tag(backend)
                    }
                }
                if controller.settings.sttBackend == .whisperLocal {
                    HStack {
                        Text("Local Whisper Port (127.0.0.1 only)")
                        Spacer()
                        TextField("8178", value: $controller.settings.whisperLocalPort, format: .number)
                            .frame(width: 80)
                            .multilineTextAlignment(.trailing)
                    }
                    Text("Voice stays on this Mac — refuses non-loopback hosts, proxies, and redirects.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Picker("Speech Language / Accent", selection: $controller.settings.speechLocaleIdentifier) {
                    Text("Auto (System)").tag("auto")
                    Text("English (India)").tag("en-IN")
                    Text("English (US)").tag("en-US")
                    Text("English (UK)").tag("en-GB")
                    Text("Hindi (India)").tag("hi-IN")
                }
                Toggle("Voice Isolation (DSP noise suppression)", isOn: $controller.settings.enableVoiceIsolation)
                Toggle("Speak replies and Guide explanations aloud", isOn: $controller.settings.speakReplies)
                Toggle("Live Voice Mode (auto-submit after pause)", isOn: $controller.settings.liveVoiceMode)
                Toggle("Show The Drop orb when idle", isOn: $controller.settings.showDropWhenIdle)
                Stepper("Session time budget: \(controller.settings.sessionBudgetMinutes) min",
                        value: $controller.settings.sessionBudgetMinutes, in: 1...120)
            }
        }
        .formStyle(.grouped)
    }

    // MARK: - Permissions Tab

    private var permissionsTab: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Direct needs macOS permissions to see your screen, interact via Accessibility, and listen to your voice. Password fields are always redacted.")
                .font(.caption)
                .foregroundStyle(.secondary)

            permissionRow(
                title: "Device Control / Accessibility",
                subtitle: "macOS 27: Privacy & Security → Device Control and Data Access (auto-refreshes).",
                granted: permissions.hasAccessibility,
                action: { permissions.requestAccessibility() }
            )

            permissionRow(
                title: "Screen Recording",
                subtitle: "Required to send screen frames to vision models.",
                granted: permissions.hasScreenRecording,
                action: { permissions.requestScreenRecording() }
            )

            permissionRow(
                title: "Microphone",
                subtitle: "Required for push-to-talk (⌃Space) and Live Voice mode.",
                granted: permissions.hasMicrophone,
                action: { permissions.requestMicrophone() }
            )

            permissionRow(
                title: "Speech Recognition",
                subtitle: "On-device / Apple speech transcription for voice commands.",
                granted: permissions.hasSpeechRecognition,
                action: { permissions.requestSpeechRecognition() }
            )

            Spacer()

            HStack {
                Spacer()
                Button("Refresh Status") { permissions.refresh() }
            }
        }
        .padding(.top, 4)
    }

    private func permissionRow(title: String, subtitle: String, granted: Bool, action: @escaping () -> Void) -> some View {
        HStack {
            Image(systemName: granted ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .foregroundStyle(granted ? .green : .orange)
                .font(.system(size: 16))
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 13, weight: .semibold))
                Text(subtitle).font(.system(size: 11)).foregroundStyle(.secondary)
            }
            Spacer()
            Button(granted ? "Granted" : "Grant") { action() }
                .disabled(granted)
        }
        .padding(8)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
    }

    // MARK: - Shortcuts & Local API Tab

    private var developerTab: some View {
        Form {
            Section("Global Shortcuts") {
                LabeledContent("Talk / Toggle Voice", value: "⌃ Space (Control + Space)")
                LabeledContent("Switch Voice ↔ HUD Text", value: "⌘ D (Command + D)")
                LabeledContent("Emergency Stop", value: "Esc × 2 (within 1.0s)")
                LabeledContent("Pause Drive Mode", value: "Move mouse, click, or type")
            }

            Section("Local Developer API & MCP Server (Loopback Only)") {
                Toggle("Enable local HTTP JSON server", isOn: $controller.settings.enableLocalAPIServer)
                LabeledContent("Bind Address", value: "127.0.0.1:\(controller.settings.localAPIPort)")
                Text("Endpoints: GET /health, /status, /observe, /screen/elements, /telemetry · POST /act, /tasks, /stop")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text("MCP stdio (Claude Code / Codex / Cursor): Direct.app/Contents/MacOS/Direct mcp")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text("CLI tools: Direct doctor · Direct replay · Direct bench")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}
