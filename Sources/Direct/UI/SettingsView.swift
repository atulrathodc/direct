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
        .frame(width: 520, height: 420)
        .onAppear { permissions.refresh() }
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
            }

            Section("Safety & Confirmations") {
                Toggle("Ask before risky steps (send, delete, pay, passwords)", isOn: $controller.settings.requireConfirmationForRiskyActions)

                Stepper("Confirmation countdown: \(controller.settings.confirmationCountdownSeconds)s",
                        value: $controller.settings.confirmationCountdownSeconds, in: 3...60)
            }

            Section("Custom Instructions") {
                TextField("e.g., Always leave emails as drafts; prefer Chrome over Safari", text: $controller.settings.customInstructions, axis: .vertical)
                    .lineLimit(2...4)
            }

            Section("Voice, Annotations & Companion") {
                Toggle("Show customizable on-screen text reply card", isOn: $controller.settings.showOnScreenReplies)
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
                title: "Accessibility",
                subtitle: "Required for Background mode, Drive clicks, and reading UI elements.",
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
                LabeledContent("Emergency Stop", value: "Esc × 2 (within 0.8s)")
                LabeledContent("Pause Drive Mode", value: "Move mouse or click")
            }

            Section("Local Developer API (Loopback Only)") {
                Toggle("Enable local HTTP JSON server", isOn: $controller.settings.enableLocalAPIServer)
                LabeledContent("Bind Address", value: "127.0.0.1:\(controller.settings.localAPIPort)")
                Text("Endpoints: GET /health, GET /status, GET /screen/elements, POST /tasks, POST /stop")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}
