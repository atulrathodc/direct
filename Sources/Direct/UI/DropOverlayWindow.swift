import SwiftUI
import AppKit

/// The Drop + Skydive-style Visual Annotations Overlay (click-through transparent NSPanel).
@MainActor
final class DropOverlayController {
    private let panel: NSPanel
    private let hostingView: NSHostingView<DropCompanionView>

    init(controller: AgentController) {
        let contentView = DropCompanionView(controller: controller)
        self.hostingView = NSHostingView(rootView: contentView)

        let screenFrame = NSScreen.main?.frame ?? NSRect(x: 0, y: 0, width: 1512, height: 982)
        self.panel = NSPanel(
            contentRect: screenFrame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.contentView = hostingView
        panel.orderFrontRegardless()
    }

    func updateFrame() {
        if let screenFrame = NSScreen.main?.frame {
            panel.setFrame(screenFrame, display: true)
        }
    }
}

/// Skydive-style Floating Mini Session HUD (clickable Stop / Voice / Clear Marks bar).
@MainActor
final class SessionHUDController {
    private let panel: NSPanel

    init(controller: AgentController) {
        let screenFrame = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1512, height: 940)
        let hudW: CGFloat = 380
        let hudH: CGFloat = 120
        let rect = NSRect(
            x: screenFrame.midX - hudW / 2,
            y: screenFrame.minY + 26,
            width: hudW,
            height: hudH
        )

        self.panel = NSPanel(
            contentRect: rect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isMovableByWindowBackground = true
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.contentView = NSHostingView(rootView: FloatingSessionHUDView(controller: controller, voice: controller.voice))
        panel.orderFrontRegardless()
    }
}

struct FloatingSessionHUDView: View {
    @ObservedObject var controller: AgentController
    @ObservedObject var voice: VoiceController

    private var shouldShow: Bool {
        controller.isRunning || voice.isListening || !controller.annotations.isEmpty || !controller.onScreenReplyText.isEmpty
    }

    var body: some View {
        VStack(spacing: 6) {
            if !controller.onScreenReplyText.isEmpty {
                HStack(alignment: .top, spacing: 8) {
                    Text(controller.onScreenReplyText)
                        .font(.system(size: 12.5, weight: .medium, design: .rounded))
                        .foregroundStyle(Color(hex: controller.settings.replyTextColorHex) ?? .white)
                        .lineLimit(3)
                        .frame(maxWidth: 270, alignment: .leading)
                    Button(action: { controller.dismissOnScreenReply() }) {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 13))
                            .foregroundStyle(.white.opacity(0.65))
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(
                    RoundedRectangle(cornerRadius: 12)
                        .fill((Color(hex: controller.settings.replyBgColorHex) ?? Color.black).opacity(0.9))
                        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.white.opacity(0.22), lineWidth: 1))
                )
            }

            if shouldShow {
                HStack(spacing: 8) {
                    Circle()
                        .fill(voice.isListening ? Color.blue : (controller.isRunning ? Color.mint : Color.teal))
                        .frame(width: 8, height: 8)

                    Text(voice.isListening ? "Listening…" : (controller.isRunning ? controller.activeGoal : "\(controller.annotations.count) mark(s)"))
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .frame(maxWidth: 120, alignment: .leading)

                    Spacer(minLength: 4)

                    Button(action: { controller.toggleMicMute() }) {
                        Image(systemName: controller.isMicMuted ? "mic.slash.fill" : "mic.fill")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(controller.isMicMuted ? .red : (voice.isListening ? .blue : .white))
                            .padding(6)
                            .background(Color.white.opacity(0.14), in: Circle())
                    }
                    .buttonStyle(.plain)
                    .help(controller.isMicMuted ? "Unmute Mic" : "Mute Mic")

                    Button(action: { controller.toggleListening() }) {
                        Image(systemName: voice.isListening ? "waveform" : "bubble.left.and.text.bubble.right")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(voice.isListening ? .blue : .white)
                            .padding(6)
                            .background(Color.white.opacity(0.14), in: Circle())
                    }
                    .buttonStyle(.plain)
                    .help("Switch Voice / Text (⌃Space / ⌘D)")

                    if !controller.annotations.isEmpty {
                        Button("Clear") {
                            controller.clearAnnotations()
                        }
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Color.white.opacity(0.16), in: Capsule())
                        .buttonStyle(.plain)
                    }

                    if controller.isRunning || voice.isListening {
                        Button("Stop") {
                            voice.stopListening(submit: false)
                            controller.stopTask(reason: "Stopped from HUD")
                        }
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(Color.red, in: Capsule())
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(
                    Capsule()
                        .fill(Color.black.opacity(0.84))
                        .overlay(Capsule().stroke(Color.white.opacity(0.18), lineWidth: 1))
                )
            }
        }
        .animation(.easeInOut(duration: 0.2), value: shouldShow)
    }
}

struct DropCompanionView: View {
    @ObservedObject var controller: AgentController

    private var shouldShow: Bool {
        if controller.dropState == .idle && !controller.settings.showDropWhenIdle && controller.annotations.isEmpty {
            return false
        }
        return true
    }

    private var orbColor: Color {
        switch controller.dropState {
        case .idle: return Color.cyan.opacity(0.65)
        case .listening: return Color.blue
        case .thinking: return Color.purple
        case .working: return Color.mint
        case .guiding: return Color.teal
        case .confirming: return Color.orange
        case .paused: return Color.amberCustom
        case .error: return Color.red
        case .done: return Color.green
        }
    }

    private var iconName: String {
        switch controller.dropState {
        case .idle: return "drop.fill"
        case .listening: return "waveform"
        case .thinking: return "sparkles"
        case .working: return "cursorarrow.click.2"
        case .guiding: return "hand.point.up.left.fill"
        case .confirming: return "exclamationmark.shield.fill"
        case .paused: return "pause.fill"
        case .error: return "xmark"
        case .done: return "checkmark"
        }
    }

    var body: some View {
        GeometryReader { geo in
            ZStack {
                // 1. Skydive-style On-Screen Visual Annotations (circle, box, arrow, note)
                ForEach(controller.annotations) { ann in
                    annotationView(ann)
                }

                // 2. The Drop companion orb
                if shouldShow && (controller.dropState != .idle || controller.settings.showDropWhenIdle) {
                    let targetX = controller.dropState == .idle ? (geo.size.width - 54) : min(max(44, controller.dropPosition.x), geo.size.width - 44)
                    let targetY = controller.dropState == .idle ? 56 : min(max(44, controller.dropPosition.y), geo.size.height - 44)

                    ZStack(alignment: .leading) {
                        if controller.dropState == .listening || controller.dropState == .working || controller.dropState == .guiding || controller.dropState == .confirming {
                            Circle()
                                .stroke(orbColor.opacity(0.45), lineWidth: 2.5)
                                .frame(
                                    width: controller.dropState == .listening ? 34 + CGFloat(controller.voice.audioLevel * 34) : (controller.dropPulsePhase ? 56 : 30),
                                    height: controller.dropState == .listening ? 34 + CGFloat(controller.voice.audioLevel * 34) : (controller.dropPulsePhase ? 56 : 30)
                                )
                                .opacity(controller.dropPulsePhase ? 0.15 : 0.75)
                                .animation(.easeOut(duration: 0.9).repeatForever(autoreverses: false), value: controller.dropPulsePhase)
                        }

                        ZStack {
                            Circle()
                                .fill(
                                    RadialGradient(
                                        colors: [orbColor.opacity(0.95), orbColor.opacity(0.55)],
                                        center: .topLeading,
                                        startRadius: 2,
                                        endRadius: 20
                                    )
                                )
                                .frame(width: controller.dropState == .idle ? 22 : 30, height: controller.dropState == .idle ? 22 : 30)
                                .shadow(color: orbColor.opacity(0.55), radius: 8, x: 0, y: 2)
                                .overlay(
                                    Circle()
                                        .stroke(Color.white.opacity(0.55), lineWidth: 1.2)
                                )

                            Image(systemName: iconName)
                                .font(.system(size: controller.dropState == .idle ? 10 : 13, weight: .bold))
                                .foregroundStyle(.white)
                        }

                        if !controller.dropCallout.isEmpty && controller.dropState != .idle {
                            let flipLeft = targetX > (geo.size.width - 300)
                            Text(controller.dropCallout)
                                .font(.system(size: 12, weight: .semibold, design: .rounded))
                                .foregroundStyle(.white)
                                .lineLimit(2)
                                .truncationMode(.tail)
                                .frame(maxWidth: 250, alignment: .leading)
                                .fixedSize(horizontal: false, vertical: true)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(
                                    RoundedRectangle(cornerRadius: 12)
                                        .fill(Color.black.opacity(0.82))
                                        .overlay(RoundedRectangle(cornerRadius: 12).stroke(orbColor.opacity(0.65), lineWidth: 1))
                                )
                                .offset(x: flipLeft ? -265 : 36)
                                .transition(.opacity.combined(with: .scale(scale: 0.92)))
                        }
                    }
                    .position(x: targetX, y: targetY)
                    .animation(.spring(response: 0.42, dampingFraction: 0.78), value: targetX)
                    .animation(.spring(response: 0.42, dampingFraction: 0.78), value: targetY)
                    .animation(.easeInOut(duration: 0.2), value: controller.dropState)
                }
            }
        }
        .ignoresSafeArea()
        .onAppear { controller.dropPulsePhase = true }
    }

    @ViewBuilder
    private func annotationView(_ ann: ScreenAnnotation) -> some View {
        let color = Color(hex: ann.colorHex) ?? .cyan
        switch ann.kind {
        case .circle:
            ZStack {
                Ellipse()
                    .stroke(color, lineWidth: 3.5)
                    .shadow(color: color.opacity(0.6), radius: 8)
                    .frame(width: max(56, ann.width), height: max(44, ann.height))
                if !ann.label.isEmpty {
                    annotationBadge(ann.label, color: color)
                        .offset(y: -(max(44, ann.height) / 2 + 22))
                }
            }
            .position(x: ann.x, y: ann.y)

        case .box:
            ZStack {
                RoundedRectangle(cornerRadius: 10)
                    .fill(color.opacity(0.12))
                    .overlay(RoundedRectangle(cornerRadius: 10).stroke(color, lineWidth: 3))
                    .shadow(color: color.opacity(0.5), radius: 6)
                    .frame(width: max(70, ann.width), height: max(36, ann.height))
                if !ann.label.isEmpty {
                    annotationBadge(ann.label, color: color)
                        .offset(y: -(max(36, ann.height) / 2 + 22))
                }
            }
            .position(x: ann.x, y: ann.y)

        case .arrow:
            let endX = ann.endX ?? (ann.x + 80)
            let endY = ann.endY ?? (ann.y + 40)
            ZStack {
                Path { path in
                    path.move(to: CGPoint(x: ann.x, y: ann.y))
                    path.addLine(to: CGPoint(x: endX, y: endY))
                }
                .stroke(color, style: StrokeStyle(lineWidth: 3.5, lineCap: .round))
                .shadow(color: color.opacity(0.6), radius: 6)

                Circle()
                    .fill(color)
                    .frame(width: 12, height: 12)
                    .position(x: endX, y: endY)

                if !ann.label.isEmpty {
                    annotationBadge(ann.label, color: color)
                        .position(x: ann.x, y: ann.y - 20)
                }
            }

        case .note:
            annotationBadge(ann.label.isEmpty ? "Note" : ann.label, color: color)
                .position(x: ann.x, y: ann.y)
        }
    }

    private func annotationBadge(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.system(size: 12, weight: .semibold, design: .rounded))
            .foregroundStyle(.white)
            .lineLimit(3)
            .frame(maxWidth: 260, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 10)
                    .fill(Color.black.opacity(0.84))
                    .overlay(RoundedRectangle(cornerRadius: 10).stroke(color, lineWidth: 1.5))
            )
            .shadow(color: .black.opacity(0.35), radius: 6, y: 2)
    }
}

private extension Color {
    static let amberCustom = Color(red: 0.96, green: 0.65, blue: 0.14)

    init?(hex: String) {
        let cleaned = hex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        guard cleaned.count == 6, let val = UInt64(cleaned, radix: 16) else { return nil }
        let r = Double((val >> 16) & 0xFF) / 255.0
        let g = Double((val >> 8) & 0xFF) / 255.0
        let b = Double(val & 0xFF) / 255.0
        self.init(red: r, green: g, blue: b)
    }
}
