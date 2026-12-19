import Foundation
import AppKit
import ApplicationServices
import CoreGraphics

enum ActionExecutionError: LocalizedError {
    case accessibilityRequired

    var errorDescription: String? {
        switch self {
        case .accessibilityRequired:
            return "Device Control / Accessibility permission is not enabled for this Direct build — toggle Direct ON in System Settings → Privacy & Security → Device Control and Data Access (or Accessibility)."
        }
    }
}

final class ActionExecutor {
    private let riskyKeywords = [
        "send", "delete", "remove", "trash", "erase", "wipe", "format",
        "pay", "purchase", "buy", "checkout", "confirm order", "place order",
        "transfer", "wire", "submit payment", "password", "passcode", "sign out"
    ]

    // MARK: - Instant Offline Voice/Text Commands (No Model Needed)

    func tryParseInstantCommand(_ rawInput: String) -> AgentAction? {
        let lower = rawInput.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch lower {
        case "clear marks", "clear annotations", "clear drawings", "clear screen":
            return AgentAction(action: .clearAnnotations, reason: "Clear on-screen marks (instant)", say: "Cleared annotations.")
        case "scroll down", "page down":
            return AgentAction(action: .scroll, deltaY: -8, reason: "Scroll down (instant)", say: "Scrolled down.")
        case "scroll up", "page up":
            return AgentAction(action: .scroll, deltaY: 8, reason: "Scroll up (instant)", say: "Scrolled up.")
        case "next tab":
            return AgentAction(action: .keyCombo, keys: ["cmd", "shift", "]"], reason: "Next tab (instant)", say: "Switched to next tab.")
        case "previous tab", "prev tab", "last tab":
            return AgentAction(action: .keyCombo, keys: ["cmd", "shift", "["], reason: "Previous tab (instant)", say: "Switched to previous tab.")
        case "new tab":
            return AgentAction(action: .keyCombo, keys: ["cmd", "t"], reason: "New tab (instant)", say: "Opened a new tab.")
        case "close tab":
            return AgentAction(action: .keyCombo, keys: ["cmd", "w"], reason: "Close tab (instant)", say: "Closed the tab.")
        case "go back", "back":
            return AgentAction(action: .keyCombo, keys: ["cmd", "["], reason: "Go back (instant)", say: "Went back.")
        case "go forward", "forward":
            return AgentAction(action: .keyCombo, keys: ["cmd", "]"], reason: "Go forward (instant)", say: "Went forward.")
        case "copy":
            return AgentAction(action: .keyCombo, keys: ["cmd", "c"], reason: "Copy (instant)", say: "Copied.")
        case "paste":
            return AgentAction(action: .keyCombo, keys: ["cmd", "v"], reason: "Paste (instant)", say: "Pasted.")
        case "undo":
            return AgentAction(action: .keyCombo, keys: ["cmd", "z"], reason: "Undo (instant)", say: "Undid last action.")
        case "reload", "refresh":
            return AgentAction(action: .keyCombo, keys: ["cmd", "r"], reason: "Refresh (instant)", say: "Refreshed.")
        default:
            if lower.hasPrefix("open ") {
                let appName = String(rawInput.trimmingCharacters(in: .whitespacesAndNewlines).dropFirst(5))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !appName.isEmpty && appName.split(separator: " ").count <= 3 {
                    return AgentAction(action: .openApp, appName: appName, reason: "Open \(appName) (instant)", say: "Opening \(appName).")
                }
            }
            if lower.hasPrefix("quit ") || lower.hasPrefix("close ") {
                let dropLen = lower.hasPrefix("quit ") ? 5 : 6
                let appName = String(rawInput.trimmingCharacters(in: .whitespacesAndNewlines).dropFirst(dropLen))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !appName.isEmpty && appName.lowercased() != "tab" && appName.split(separator: " ").count <= 2,
                   hasRunningApp(named: appName) {
                    return AgentAction(action: .quitApp, appName: appName, reason: "Quit \(appName) (instant)", say: "Closing \(appName).")
                }
            }
            return nil
        }
    }

    // MARK: - Safety Classifier

    func detectRiskReason(for action: AgentAction, snapshot: ScreenSnapshot) -> String? {
        if action.action == .annotate || action.action == .clearAnnotations || action.action == .guide {
            return nil
        }
        if action.risky == true {
            return "Model flagged this step as sensitive (\(action.shortLabel))."
        }

        if let elementId = action.elementId,
           let node = snapshot.elements.first(where: { $0.id == elementId }) {
            if node.role == "AXSecureTextField" {
                return "Targets a password / secure field."
            }
            let combined = (node.title + " " + node.value + " " + action.reason).lowercased()
            for kw in riskyKeywords where combined.contains(kw) {
                return "Action involves \"\(kw)\" on \"\(node.title.isEmpty ? node.role : node.title)\"."
            }
        }

        let reasonLower = (action.reason + " " + (action.text ?? "")).lowercased()
        for kw in riskyKeywords where reasonLower.contains(kw) {
            return "Action matches safety rule for \"\(kw)\"."
        }

        if action.action == .keyCombo, let keys = action.keys {
            let joined = keys.map { $0.lowercased() }.joined(separator: "+")
            if joined.contains("backspace") && joined.contains("cmd") {
                return "Keyboard shortcut deletes an item (⌘Delete)."
            }
        }

        return nil
    }

    // MARK: - Coordinate Resolution

    func resolveTargetPoint(for action: AgentAction, snapshot: ScreenSnapshot) -> CGPoint? {
        if let id = action.elementId, let node = snapshot.elements.first(where: { $0.id == id }) {
            return node.center
        }
        if let x = action.x, let y = action.y {
            return CGPoint(x: x, y: y)
        }
        // Fuzzy fallback: match label/text against Accessibility nodes and Apple Vision OCR lines
        let candidateQuery: String? = {
            if let t = action.text?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty,
               action.action == .click || action.action == .doubleClick || action.action == .rightClick || action.action == .annotate {
                return t
            }
            return nil
        }()
        if let query = candidateQuery {
            var bestPoint: CGPoint? = nil
            var bestScore: Double = 0.68
            for node in snapshot.elements {
                let s = max(
                    InputUnderstandingEngine.fuzzyScore(query: query, candidate: node.title),
                    InputUnderstandingEngine.fuzzyScore(query: query, candidate: node.value)
                )
                if s > bestScore {
                    bestScore = s
                    bestPoint = node.center
                }
            }
            for line in snapshot.ocrLines {
                let s = InputUnderstandingEngine.fuzzyScore(query: query, candidate: line.text)
                if s > bestScore {
                    bestScore = s
                    bestPoint = CGPoint(x: line.x, y: line.y)
                }
            }
            if let pt = bestPoint { return pt }
        }
        return nil
    }

    // MARK: - Execute Action

    func execute(
        _ action: AgentAction,
        mode: AgentMode,
        mouseSpeed: MouseSpeed,
        snapshot: ScreenSnapshot
    ) -> Result<String, Error> {
        if action.action == .annotate || action.action == .clearAnnotations {
            return .success(action.shortLabel)
        }
        switch mode {
        case .dryRun:
            return .success("Dry-run preview: \(action.shortLabel)")
        case .guide:
            return .success("Guide: \(action.say ?? action.reason)")
        case .background:
            return executeBackground(action, snapshot: snapshot)
        case .drive:
            return executeDrive(action, mouseSpeed: mouseSpeed, snapshot: snapshot)
        }
    }

    // MARK: - Background Mode (AXUIElement — cursor stays put)

    private func executeBackground(_ action: AgentAction, snapshot: ScreenSnapshot) -> Result<String, Error> {
        switch action.action {
        case .openApp:
            return openApplication(named: action.appName ?? "")
        case .quitApp:
            return quitApplication(named: action.appName ?? snapshot.frontmostAppName)
        case .wait, .guide, .annotate, .clearAnnotations, .ask, .done:
            break
        default:
            if !AXIsProcessTrusted() {
                return .failure(ActionExecutionError.accessibilityRequired)
            }
        }

        switch action.action {
        case .openApp:
            return openApplication(named: action.appName ?? "")
        case .quitApp:
            return quitApplication(named: action.appName ?? snapshot.frontmostAppName)

        case .click, .doubleClick:
            if let id = action.elementId, let axElement = snapshot.elementRefs[id] {
                let err = AXUIElementPerformAction(axElement, kAXPressAction as CFString)
                if err == .success {
                    return .success("Pressed element [\(id)] in background.")
                }
                _ = AXUIElementSetAttributeValue(axElement, kAXFocusedAttribute as CFString, kCFBooleanTrue)
                let confirmErr = AXUIElementPerformAction(axElement, kAXConfirmAction as CFString)
                if confirmErr == .success {
                    return .success("Confirmed element [\(id)] in background.")
                }
            }
            return .success("Background AX press unavailable for target; switch to Drive mode for coordinate clicks.")

        case .drag:
            return .success("Drag requires Drive mode to move the pointer.")

        case .type:
            guard let text = action.text else { return .success("Nothing to type.") }
            if let id = action.elementId, let axElement = snapshot.elementRefs[id] {
                _ = AXUIElementSetAttributeValue(axElement, kAXFocusedAttribute as CFString, kCFBooleanTrue)
                let err = AXUIElementSetAttributeValue(axElement, kAXValueAttribute as CFString, text as CFTypeRef)
                if err == .success {
                    return .success("Set text on element [\(id)] in background.")
                }
            }
            postTextToPID(text, pid: snapshot.frontmostPID)
            return .success("Sent text to \(snapshot.frontmostAppName).")

        case .keyCombo:
            postKeyCombo(action.keys ?? [], pid: snapshot.frontmostPID)
            return .success("Sent shortcut \((action.keys ?? []).joined(separator: "+")).")

        case .scroll:
            postScroll(deltaY: Int32(action.deltaY ?? -5))
            return .success("Scrolled.")

        case .rightClick:
            if let id = action.elementId, let axElement = snapshot.elementRefs[id] {
                _ = AXUIElementPerformAction(axElement, kAXShowMenuAction as CFString)
                return .success("Opened context menu on [\(id)].")
            }
            return .success("Context menu not exposed via Accessibility.")

        case .wait:
            Thread.sleep(forTimeInterval: 0.6)
            return .success("Waited.")

        case .guide, .annotate, .clearAnnotations, .ask, .done:
            return .success(action.shortLabel)
        }
    }

    // MARK: - Drive Mode (CGEvent — direct mouse & keyboard with customizable speed)

    private func executeDrive(_ action: AgentAction, mouseSpeed: MouseSpeed, snapshot: ScreenSnapshot) -> Result<String, Error> {
        switch action.action {
        case .openApp:
            return openApplication(named: action.appName ?? "")
        case .quitApp:
            return quitApplication(named: action.appName ?? snapshot.frontmostAppName)
        case .wait, .guide, .annotate, .clearAnnotations, .ask, .done:
            break
        default:
            if !AXIsProcessTrusted() {
                return .failure(ActionExecutionError.accessibilityRequired)
            }
        }

        switch action.action {
        case .openApp:
            return openApplication(named: action.appName ?? "")
        case .quitApp:
            return quitApplication(named: action.appName ?? snapshot.frontmostAppName)

        case .click:
            guard let pt = resolveTargetPoint(for: action, snapshot: snapshot) else {
                return .success("No coordinates for click.")
            }
            postMouseClick(at: pt, button: .left, clickCount: 1, speed: mouseSpeed)
            return .success("Clicked at (\(Int(pt.x)), \(Int(pt.y))).")

        case .doubleClick:
            guard let pt = resolveTargetPoint(for: action, snapshot: snapshot) else {
                return .success("No coordinates for double-click.")
            }
            postMouseClick(at: pt, button: .left, clickCount: 2, speed: mouseSpeed)
            return .success("Double-clicked at (\(Int(pt.x)), \(Int(pt.y))).")

        case .rightClick:
            guard let pt = resolveTargetPoint(for: action, snapshot: snapshot) else {
                return .success("No coordinates for right-click.")
            }
            postMouseClick(at: pt, button: .right, clickCount: 1, speed: mouseSpeed)
            return .success("Right-clicked at (\(Int(pt.x)), \(Int(pt.y))).")

        case .drag:
            guard let start = resolveTargetPoint(for: action, snapshot: snapshot),
                  let ex = action.endX, let ey = action.endY else {
                return .success("Drag requires start and end coordinates.")
            }
            let end = CGPoint(x: ex, y: ey)
            postMouseDrag(from: start, to: end, speed: mouseSpeed)
            return .success("Dragged from (\(Int(start.x)), \(Int(start.y))) to (\(Int(end.x)), \(Int(end.y))).")

        case .type:
            if let pt = resolveTargetPoint(for: action, snapshot: snapshot) {
                postMouseClick(at: pt, button: .left, clickCount: 1, speed: mouseSpeed)
                Thread.sleep(forTimeInterval: 0.1)
            } else {
                activateTargetApp(pid: snapshot.frontmostPID)
            }
            postText(action.text ?? "")
            return .success("Typed text.")

        case .keyCombo:
            activateTargetApp(pid: snapshot.frontmostPID)
            postKeyCombo(action.keys ?? [], pid: nil)
            return .success("Pressed \((action.keys ?? []).joined(separator: "+")) in \(snapshot.frontmostAppName).")

        case .scroll:
            activateTargetApp(pid: snapshot.frontmostPID)
            postScroll(deltaY: Int32(action.deltaY ?? -6))
            return .success("Scrolled.")

        case .wait:
            Thread.sleep(forTimeInterval: 0.6)
            return .success("Waited.")

        case .guide, .annotate, .clearAnnotations, .ask, .done:
            return .success(action.shortLabel)
        }
    }

    // MARK: - Release Held Modifiers (Emergency Stop)

    func releaseAllModifiers() {
        let src = CGEventSource(stateID: .hidSystemState)
        let modifierKeyCodes: [CGKeyCode] = [55, 56, 58, 59, 54, 60, 61, 62]
        for code in modifierKeyCodes {
            if let up = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: false) {
                up.post(tap: .cghidEventTap)
            }
        }
    }

    // MARK: - Low-Level Helpers

    private func activateTargetApp(pid: pid_t) {
        guard pid > 0 else { return }
        if let app = NSRunningApplication(processIdentifier: pid) {
            app.activate(options: [.activateAllWindows])
            Thread.sleep(forTimeInterval: 0.14)
        }
    }

    private func openApplication(named name: String) -> Result<String, Error> {
        guard !name.isEmpty else { return .success("No app name provided.") }
        let ws = NSWorkspace.shared
        if let appURL = ws.urlForApplication(withBundleIdentifier: name) {
            ws.openApplication(at: appURL, configuration: NSWorkspace.OpenConfiguration())
            return .success("Opened \(name).")
        }
        let candidates = [
            "/Applications/\(name).app",
            "/System/Applications/\(name).app",
            "/System/Applications/Utilities/\(name).app"
        ]
        for path in candidates where FileManager.default.fileExists(atPath: path) {
            ws.openApplication(at: URL(fileURLWithPath: path), configuration: NSWorkspace.OpenConfiguration())
            return .success("Opened \(name).")
        }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        proc.arguments = ["-a", name]
        try? proc.run()
        return .success("Launched \(name).")
    }

    func hasRunningApp(named name: String) -> Bool {
        let needle = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !needle.isEmpty else { return false }
        let myBundleID = Bundle.main.bundleIdentifier ?? "com.direct.macos"
        return NSWorkspace.shared.runningApplications.contains { app in
            guard app.bundleIdentifier != myBundleID, app.activationPolicy == .regular else { return false }
            let loc = (app.localizedName ?? "").lowercased()
            return loc == needle
        }
    }

    private func quitApplication(named name: String) -> Result<String, Error> {
        let needle = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !needle.isEmpty else { return .success("No app name provided.") }
        let myBundleID = Bundle.main.bundleIdentifier ?? "com.direct.macos"
        let matches = NSWorkspace.shared.runningApplications.filter { app in
            guard app.bundleIdentifier != myBundleID else { return false }
            let loc = (app.localizedName ?? "").lowercased()
            let bid = (app.bundleIdentifier ?? "").lowercased()
            return loc == needle || loc.contains(needle) || bid.contains(needle)
        }
        guard !matches.isEmpty else {
            return .success("No running app matched \"\(name)\".")
        }
        for app in matches {
            _ = app.terminate()
        }
        // Wait briefly for graceful quit; force-terminate if the app stayed open (e.g., Terminal running-process sheet)
        let deadline = Date().addingTimeInterval(0.6)
        while Date() < deadline && matches.contains(where: { !$0.isTerminated }) {
            Thread.sleep(forTimeInterval: 0.05)
        }
        for app in matches where !app.isTerminated {
            _ = app.forceTerminate()
        }
        return .success("Closed \(matches.compactMap { $0.localizedName }.joined(separator: ", ")).")
    }

    private func moveCursorSmoothly(to target: CGPoint, speed: MouseSpeed) {
        let src = CGEventSource(stateID: .hidSystemState)
        let current = CGEvent(source: nil)?.location ?? target
        let steps = max(1, speed.cursorSteps)
        let dt = speed.cursorMoveDuration / Double(steps)

        for i in 1...steps {
            let t = CGFloat(i) / CGFloat(steps)
            let eased = t * t * (3 - 2 * t) // smoothstep
            let pt = CGPoint(
                x: current.x + (target.x - current.x) * eased,
                y: current.y + (target.y - current.y) * eased
            )
            if let move = CGEvent(mouseEventSource: src, mouseType: .mouseMoved, mouseCursorPosition: pt, mouseButton: .left) {
                move.post(tap: .cghidEventTap)
            }
            if dt > 0.002 { Thread.sleep(forTimeInterval: dt) }
        }
    }

    private func postMouseClick(at point: CGPoint, button: CGMouseButton, clickCount: Int64, speed: MouseSpeed) {
        moveCursorSmoothly(to: point, speed: speed)
        let src = CGEventSource(stateID: .hidSystemState)
        let downType: CGEventType = (button == .right) ? .rightMouseDown : .leftMouseDown
        let upType: CGEventType = (button == .right) ? .rightMouseUp : .leftMouseUp

        for count in 1...clickCount {
            if let down = CGEvent(mouseEventSource: src, mouseType: downType, mouseCursorPosition: point, mouseButton: button),
               let up = CGEvent(mouseEventSource: src, mouseType: upType, mouseCursorPosition: point, mouseButton: button) {
                down.setIntegerValueField(.mouseEventClickState, value: count)
                up.setIntegerValueField(.mouseEventClickState, value: count)
                down.post(tap: .cghidEventTap)
                Thread.sleep(forTimeInterval: 0.03)
                up.post(tap: .cghidEventTap)
            }
        }
    }

    private func postMouseDrag(from start: CGPoint, to end: CGPoint, speed: MouseSpeed) {
        moveCursorSmoothly(to: start, speed: speed)
        let src = CGEventSource(stateID: .hidSystemState)
        if let down = CGEvent(mouseEventSource: src, mouseType: .leftMouseDown, mouseCursorPosition: start, mouseButton: .left) {
            down.post(tap: .cghidEventTap)
        }
        Thread.sleep(forTimeInterval: 0.04)

        let steps = max(8, speed.cursorSteps * 2)
        let dt = max(0.008, (speed.cursorMoveDuration * 1.4) / Double(steps))
        for i in 1...steps {
            let t = CGFloat(i) / CGFloat(steps)
            let pt = CGPoint(
                x: start.x + (end.x - start.x) * t,
                y: start.y + (end.y - start.y) * t
            )
            if let drag = CGEvent(mouseEventSource: src, mouseType: .leftMouseDragged, mouseCursorPosition: pt, mouseButton: .left) {
                drag.post(tap: .cghidEventTap)
            }
            Thread.sleep(forTimeInterval: dt)
        }
        if let up = CGEvent(mouseEventSource: src, mouseType: .leftMouseUp, mouseCursorPosition: end, mouseButton: .left) {
            up.post(tap: .cghidEventTap)
        }
    }

    private func postText(_ text: String) {
        let src = CGEventSource(stateID: .hidSystemState)
        for scalar in text.utf16 {
            if scalar == 10 || scalar == 13 {
                if let down = CGEvent(keyboardEventSource: src, virtualKey: 36, keyDown: true),
                   let up = CGEvent(keyboardEventSource: src, virtualKey: 36, keyDown: false) {
                    down.post(tap: .cghidEventTap)
                    up.post(tap: .cghidEventTap)
                    Thread.sleep(forTimeInterval: 0.02)
                }
                continue
            }
            var ch = scalar
            if let down = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: true),
               let up = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: false) {
                down.keyboardSetUnicodeString(stringLength: 1, unicodeString: &ch)
                up.keyboardSetUnicodeString(stringLength: 1, unicodeString: &ch)
                down.post(tap: .cghidEventTap)
                up.post(tap: .cghidEventTap)
                Thread.sleep(forTimeInterval: 0.008)
            }
        }
    }

    private func postTextToPID(_ text: String, pid: pid_t) {
        guard pid > 0 else { postText(text); return }
        let src = CGEventSource(stateID: .hidSystemState)
        for scalar in text.utf16 {
            var ch = scalar
            if let down = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: true),
               let up = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: false) {
                down.keyboardSetUnicodeString(stringLength: 1, unicodeString: &ch)
                up.keyboardSetUnicodeString(stringLength: 1, unicodeString: &ch)
                down.postToPid(pid)
                up.postToPid(pid)
                Thread.sleep(forTimeInterval: 0.006)
            }
        }
    }

    private func postKeyCombo(_ keys: [String], pid: pid_t?) {
        var flags: CGEventFlags = []
        var mainKeyCode: CGKeyCode? = nil

        for raw in keys {
            switch raw.lowercased() {
            case "cmd", "command", "meta", "super": flags.insert(.maskCommand)
            case "shift": flags.insert(.maskShift)
            case "alt", "opt", "option": flags.insert(.maskAlternate)
            case "ctrl", "control": flags.insert(.maskControl)
            default:
                mainKeyCode = keyCode(for: raw.lowercased())
            }
        }

        guard let code = mainKeyCode else { return }
        let src = CGEventSource(stateID: .hidSystemState)
        if let down = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: true),
           let up = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: false) {
            down.flags = flags
            up.flags = flags
            if let pid = pid, pid > 0 {
                down.postToPid(pid)
                up.postToPid(pid)
            } else {
                down.post(tap: .cghidEventTap)
                up.post(tap: .cghidEventTap)
            }
        }
    }

    private func postScroll(deltaY: Int32) {
        let src = CGEventSource(stateID: .hidSystemState)
        if let scroll = CGEvent(scrollWheelEvent2Source: src, units: .line, wheelCount: 1, wheel1: deltaY, wheel2: 0, wheel3: 0) {
            scroll.post(tap: .cghidEventTap)
        }
    }

    private func keyCode(for key: String) -> CGKeyCode? {
        let map: [String: CGKeyCode] = [
            "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9,
            "b": 11, "q": 12, "w": 13, "e": 14, "r": 15, "y": 16, "t": 17, "1": 18, "2": 19,
            "3": 20, "4": 21, "6": 22, "5": 23, "=": 24, "9": 25, "7": 26, "-": 27, "8": 28,
            "0": 29, "]": 30, "o": 31, "u": 32, "[": 33, "i": 34, "p": 35, "return": 36, "enter": 36,
            "l": 37, "j": 38, "'": 39, "k": 40, ";": 41, "\\": 42, ",": 43, "/": 44, "n": 45,
            "m": 46, ".": 47, "tab": 48, "space": 49, "`": 50, "delete": 51, "backspace": 51,
            "escape": 53, "esc": 53, "left": 123, "right": 124, "down": 125, "up": 126
        ]
        return map[key]
    }
}
