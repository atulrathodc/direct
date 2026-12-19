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

    func refresh() {
        hasAccessibility = AXIsProcessTrusted()
        hasScreenRecording = CGPreflightScreenCaptureAccess()

        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: hasMicrophone = true
        default: hasMicrophone = false
        }

        hasSpeechRecognition = (SFSpeechRecognizer.authorizationStatus() == .authorized)
    }

    func requestAccessibility() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
        openSystemSettings("Privacy_Accessibility")
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { self.refresh() }
    }

    func requestScreenRecording() {
        _ = CGRequestScreenCaptureAccess()
        openSystemSettings("Privacy_ScreenCapture")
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
