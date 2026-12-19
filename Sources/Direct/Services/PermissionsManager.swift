import Foundation
import AppKit
import ApplicationServices
import AVFoundation
import Speech

@MainActor
final class PermissionsManager: ObservableObject {
    @Published var hasAccessibility: Bool = false
    @Published var hasScreenRecording: Bool = false
    @Published var hasMicrophone: Bool = false
    @Published var hasSpeechRecognition: Bool = false

    private var pollTimer: Timer?

    deinit {
        pollTimer?.invalidate()
    }

    func refresh() {
        hasAccessibility = AXIsProcessTrusted()
        hasScreenRecording = CGPreflightScreenCaptureAccess()

        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: hasMicrophone = true
        default: hasMicrophone = false
        }

        hasSpeechRecognition = (SFSpeechRecognizer.authorizationStatus() == .authorized)
        syncPolling()
    }

    /// Auto-polls every 2s while core desktop permissions are missing so macOS 27
    /// Device Control & Data Access toggles clear UI warnings immediately.
    private func syncPolling() {
        let needsPoll = !hasAccessibility || !hasScreenRecording
        if needsPoll && pollTimer == nil {
            pollTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
                Task { @MainActor in
                    self?.refresh()
                }
            }
        } else if !needsPoll, let timer = pollTimer {
            timer.invalidate()
            pollTimer = nil
        }
    }

    func requestAccessibility() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
        openSystemSettings("Privacy_Accessibility")
        syncPolling()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { self.refresh() }
    }

    func requestScreenRecording() {
        _ = CGRequestScreenCaptureAccess()
        openSystemSettings("Privacy_ScreenCapture")
        syncPolling()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { self.refresh() }
    }

    func requestMicrophone() {
        AVCaptureDevice.requestAccess(for: .audio) { _ in
            Task { @MainActor in self.refresh() }
        }
    }

    func requestSpeechRecognition() {
        SFSpeechRecognizer.requestAuthorization { _ in
            Task { @MainActor in self.refresh() }
        }
    }

    func openSystemSettings(_ anchor: String) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)") {
            NSWorkspace.shared.open(url)
        }
    }
}
