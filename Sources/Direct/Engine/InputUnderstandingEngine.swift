import Foundation
import AppKit

/// Structured understanding of a raw voice or text utterance before hitting the LLM.
enum DirectControlCommand: Equatable {
    case stop
    case clearAnnotations
    case resetConversation
    case repeatLastAction
    case setMode(AgentMode)
    case setMouseSpeed(MouseSpeed)
    case setInferenceSpeed(InferenceSpeed)
    case setSpeakReplies(Bool)
    case setColor(target: String, name: String, hex: String)
}

enum UnderstoodIntent: Equatable {
    case ignoreNoise
    case control(DirectControlCommand)
    case instantAction(AgentAction, cleanedInput: String)
    case agentTask(normalizedGoal: String, intentHint: String, suggestedMode: AgentMode?)
}

final class InputUnderstandingEngine {
    // Common macOS & developer app aliases (handles voice ASR splits & shorthand)
    private let appAliases: [String: String] = [
        "chrome": "Google Chrome",
        "google chrome": "Google Chrome",
        "vscode": "Visual Studio Code",
        "vs code": "Visual Studio Code",
        "v s code": "Visual Studio Code",
        "visual studio code": "Visual Studio Code",
        "code": "Visual Studio Code",
        "iterm": "iTerm",
        "i term": "iTerm",
        "terminal": "Terminal",
        "safari": "Safari",
        "finder": "Finder",
        "notes": "Notes",
        "apple notes": "Notes",
        "mail": "Mail",
        "messages": "Messages",
        "imessage": "Messages",
        "slack": "Slack",
        "discord": "Discord",
        "spotify": "Spotify",
        "music": "Music",
        "calendar": "Calendar",
        "reminders": "Reminders",
        "settings": "System Settings",
        "system settings": "System Settings",
        "preferences": "System Settings",
        "system preferences": "System Settings",
        "calculator": "Calculator",
        "preview": "Preview",
        "xcode": "Xcode",
        "x code": "Xcode",
        "cursor": "Cursor",
        "chatgpt": "ChatGPT",
        "chat gpt": "ChatGPT",
        "claude": "Claude",
        "whatsapp": "WhatsApp",
        "whats app": "WhatsApp",
        "zoom": "zoom.us",
        "figma": "Figma",
        "notion": "Notion",
        "arc": "Arc",
        "brave": "Brave Browser",
        "firefox": "Firefox",
        "activity monitor": "Activity Monitor"
    ]

    private let noiseOnlyWords: Set<String> = [
        "uh", "um", "umm", "hmm", "hm", "ah", "er", "erm", "huh", "mm", "mhm"
    ]

    // MARK: - Normalization & ASR Error Correction

    func normalize(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return "" }

        // Collapse repeated whitespace
        s = s.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)

        // Common ASR phonetic/homophone/split-word fixes
        let asrFixes: [(String, String)] = [
            ("\\bscroll town\\b", "scroll down"),
            ("\\bscroll app\\b", "scroll up"),
            ("\\bnew tap\\b", "new tab"),
            ("\\bclose tap\\b", "close tab"),
            ("\\bnext tap\\b", "next tab"),
            ("\\bprevious tap\\b", "previous tab"),
            ("\\bclear max\\b", "clear marks"),
            ("\\bclear marx\\b", "clear marks"),
            ("\\bscreen shot\\b", "screenshot"),
            ("\\bback end\\b", "backend"),
            ("\\bfront end\\b", "frontend"),
            ("\\bfull stack\\b", "fullstack"),
            ("\\bclothes (window|tab|terminal|safari|chrome)\\b", "close $1"),
            ("\\bquick (terminal|safari|chrome|slack|finder)\\b", "quit $1"),
            ("\\bopen comb\\b", "open Chrome"),
            ("\\bopen safary\\b", "open Safari"),
            ("\\bchat g p t\\b", "ChatGPT"),
            ("\\bchat gpt\\b", "ChatGPT"),
            ("\\bv s code\\b", "VS Code"),
            ("\\byou tube\\b", "YouTube"),
            ("\\bgit hub\\b", "GitHub"),
            ("\\bwhats app\\b", "WhatsApp"),
            ("\\bwi fi\\b", "Wi-Fi")
        ]
        for (pattern, replacement) in asrFixes {
            s = s.replacingOccurrences(of: pattern, with: replacement, options: [.regularExpression, .caseInsensitive])
        }

        // Iteratively strip hesitation words, wake-word prefixes, and polite fillers in any order
        let leadingPatterns = [
            "^(?:uh+|um+|hmm+|well|so|actually|basically)[,\\s]+",
            "^(?:hey|ok|okay|hi|yo)\\s+direct[,:\\s]+",
            "^direct[,:\\s]+",
            "^(?:can you|could you|would you|will you|please|pls|kindly|go ahead and|just)[,\\s]+"
        ]
        for _ in 0..<5 {
            let before = s
            for pat in leadingPatterns {
                s = s.replacingOccurrences(of: pat, with: "", options: [.regularExpression, .caseInsensitive])
            }
            if s == before { break }
        }

        // Strip trailing polite filler ("please", "thanks", "thank you")
        s = s.replacingOccurrences(
            of: "[,\\s]+(?:please|pls|thanks|thank you)[.!?]*$",
            with: "",
            options: [.regularExpression, .caseInsensitive]
        )

        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Main Understanding Entry Point

    /// Repairs misheard ASR words and split compounds using live on-screen window titles & OCR terms.
    func repairWordsUsingContext(_ input: String, contextTerms: [String]) -> String {
        guard !input.isEmpty, !contextTerms.isEmpty else { return input }
        var repaired = input
        let cleanTerms = Array(Set(contextTerms.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { $0.count >= 4 }))

        // 1. Merge split 2-word ASR tokens if they match a visible compound term (e.g. "build urgent" -> "buildurgent")
        let words = repaired.split(separator: " ").map(String.init)
        if words.count >= 2 {
            var merged: [String] = []
            var i = 0
            while i < words.count {
                if i + 1 < words.count {
                    let joined = (words[i] + words[i + 1]).lowercased()
                    if let match = cleanTerms.first(where: { $0.lowercased() == joined }) {
                        merged.append(match)
                        i += 2
                        continue
                    }
                }
                merged.append(words[i])
                i += 1
            }
            repaired = merged.joined(separator: " ")
        }

        // 2. Repair individual misheard words (length >= 5) within Levenshtein distance 1-2 of a live screen term
        let commonStopWords: Set<String> = [
            "please", "click", "close", "open", "scroll", "switch", "change", "color", "colour",
            "window", "button", "screen", "second", "first", "third", "about", "there", "where",
            "which", "their", "would", "could", "should", "write", "search", "press", "select",
            "delete", "remove", "create", "build", "check", "start", "guide", "drive", "background"
        ]
        let tokens = repaired.split(separator: " ").map(String.init)
        let fixedTokens: [String] = tokens.map { tok in
            let bare = tok.trimmingCharacters(in: .punctuationCharacters)
            let low = bare.lowercased()
            guard bare.count >= 5, !commonStopWords.contains(low) else { return tok }
            if cleanTerms.contains(where: { $0.lowercased() == low }) { return tok }
            var best: (term: String, dist: Int)? = nil
            let maxAllowedDist = bare.count >= 8 ? 2 : 1
            for term in cleanTerms {
                let tLow = term.lowercased()
                guard abs(tLow.count - low.count) <= maxAllowedDist else { continue }
                let d = Self.levenshtein(low, tLow)
                if d > 0 && d <= maxAllowedDist && (best == nil || d < best!.dist) {
                    best = (term, d)
                }
            }
            return best?.term ?? tok
        }
        return fixedTokens.joined(separator: " ")
    }

    func understand(
        _ rawInput: String,
        runningAppNames: [String] = [],
        screenContextTerms: [String] = [],
        hasRunningApp: ((String) -> Bool)? = nil
    ) -> UnderstoodIntent {
        let normalized = normalize(rawInput)
        let cleaned = screenContextTerms.isEmpty ? normalized : repairWordsUsingContext(normalized, contextTerms: screenContextTerms)
        let strippedPunct = cleaned.trimmingCharacters(in: .punctuationCharacters).trimmingCharacters(in: .whitespaces)
        if strippedPunct.isEmpty { return .ignoreNoise }

        let lower = strippedPunct.lowercased()
        let words = lower.split(separator: " ").map(String.init)
        if words.allSatisfy({ noiseOnlyWords.contains($0) }) {
            return .ignoreNoise
        }

        // 1. Direct control & self-configuration commands
        if let ctrl = parseControlCommand(lower) {
            return .control(ctrl)
        }

        // 2. Instant zero-latency desktop & browser commands
        if let action = parseInstantDesktopAction(cleaned: strippedPunct, lower: lower, runningAppNames: runningAppNames, hasRunningApp: hasRunningApp) {
            return .instantAction(action, cleanedInput: strippedPunct)
        }

        // 3. Classify rich intent & mode hint for the LLM
        let (hint, suggestedMode) = classifyAgentIntent(lower: lower)
        return .agentTask(normalizedGoal: cleaned, intentHint: hint, suggestedMode: suggestedMode)
    }

    // MARK: - Control Commands (Voice/Text Parity with Skydive)

    func parseControlCommand(_ lower: String) -> DirectControlCommand? {
        if lower == "stop" || lower == "cancel" || lower == "abort" || lower == "stop everything" || lower == "pause" {
            return .stop
        }
        if lower == "clear marks" || lower == "clear annotations" || lower == "clear drawings" || lower == "clear screen" || lower == "hide marks" || lower == "remove marks" {
            return .clearAnnotations
        }
        if lower == "new session" || lower == "reset context" || lower == "clear memory" || lower == "forget previous" || lower == "start over" {
            return .resetConversation
        }
        if lower == "again" || lower == "a little more" || lower == "more" || lower == "repeat" || lower == "repeat that" || lower == "one more time" || lower == "do that again" {
            return .repeatLastAction
        }

        // Mode switching via voice/text
        if lower.contains("dry run") || lower.contains("dry-run") {
            if lower.contains("mode") || lower.hasPrefix("switch to") || lower.hasPrefix("use ") || lower.hasPrefix("turn on") || lower == "dry run" {
                return .setMode(.dryRun)
            }
        }
        if (lower.contains("guide mode") || lower == "switch to guide" || lower == "use guide") {
            return .setMode(.guide)
        }
        if (lower.contains("drive mode") || lower == "switch to drive" || lower == "use drive") {
            return .setMode(.drive)
        }
        if (lower.contains("background mode") || lower == "switch to background" || lower == "use background") {
            return .setMode(.background)
        }

        // Speed controls (Mouse speed vs Response speed)
        if lower.contains("mouse") || lower.contains("cursor") || lower.contains("pointer") {
            if lower.contains("slow") || lower.contains("easy to watch") { return .setMouseSpeed(.slow) }
            if lower.contains("fast") || lower.contains("quick") { return .setMouseSpeed(.fastest) }
            if lower.contains("default") || lower.contains("normal") { return .setMouseSpeed(.normal) }
        }
        if lower.contains("response speed") || lower.contains("model speed") || lower == "go faster" || lower == "fastest mode" {
            if lower.contains("fast") || lower == "go faster" { return .setInferenceSpeed(.fastest) }
            if lower.contains("default") || lower.contains("normal") { return .setInferenceSpeed(.defaultSpeed) }
        }

        // Voice reply toggle
        if lower == "speak replies on" || lower == "enable voice replies" || lower == "read replies aloud" {
            return .setSpeakReplies(true)
        }
        if lower == "speak replies off" || lower == "disable voice replies" || lower == "mute replies" || lower == "be quiet" {
            return .setSpeakReplies(false)
        }

        // Overlay / reply color commands
        if let color = parseColorCommand(lower) {
            return .setColor(target: color.target, name: color.name, hex: color.hex)
        }

        return nil
    }

    func parseColorCommand(_ lower: String) -> (target: String, name: String, hex: String)? {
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

    // MARK: - Instant Desktop & Browser Actions (Zero-Latency)

    private func parseInstantDesktopAction(
        cleaned: String,
        lower: String,
        runningAppNames: [String],
        hasRunningApp: ((String) -> Bool)?
    ) -> AgentAction? {
        // Exact & natural-language shortcut commands
        switch lower {
        case "scroll down", "scroll down a bit", "scroll down more", "page down", "move down":
            return AgentAction(action: .scroll, deltaY: -8, reason: "Scroll down (instant)", say: "Scrolled down.")
        case "scroll up", "scroll up a bit", "scroll up more", "page up", "move up":
            return AgentAction(action: .scroll, deltaY: 8, reason: "Scroll up (instant)", say: "Scrolled up.")
        case "scroll to top", "go to top", "top of page":
            return AgentAction(action: .keyCombo, keys: ["cmd", "up"], reason: "Scroll to top (instant)", say: "Jumped to top.")
        case "scroll to bottom", "go to bottom", "bottom of page":
            return AgentAction(action: .keyCombo, keys: ["cmd", "down"], reason: "Scroll to bottom (instant)", say: "Jumped to bottom.")
        case "next tab", "switch to next tab", "tab right":
            return AgentAction(action: .keyCombo, keys: ["cmd", "shift", "]"], reason: "Next tab (instant)", say: "Switched to next tab.")
        case "previous tab", "prev tab", "last tab", "tab left":
            return AgentAction(action: .keyCombo, keys: ["cmd", "shift", "["], reason: "Previous tab (instant)", say: "Switched to previous tab.")
        case "new tab", "open new tab", "open a new tab":
            return AgentAction(action: .keyCombo, keys: ["cmd", "t"], reason: "New tab (instant)", say: "Opened a new tab.")
        case "reopen tab", "reopen closed tab", "restore tab":
            return AgentAction(action: .keyCombo, keys: ["cmd", "shift", "t"], reason: "Reopen closed tab (instant)", say: "Reopened last closed tab.")
        case "close tab", "close this tab":
            return AgentAction(action: .keyCombo, keys: ["cmd", "w"], reason: "Close tab (instant)", say: "Closed the tab.")
        case "close window", "close this window":
            return AgentAction(action: .keyCombo, keys: ["cmd", "w"], reason: "Close window (instant)", say: "Closed the window.")
        case "minimize", "minimize window", "minimize this window":
            return AgentAction(action: .keyCombo, keys: ["cmd", "m"], reason: "Minimize window (instant)", say: "Minimized window.")
        case "hide app", "hide this app", "hide window":
            return AgentAction(action: .keyCombo, keys: ["cmd", "h"], reason: "Hide app (instant)", say: "Hidden.")
        case "full screen", "fullscreen", "toggle full screen", "enter full screen", "exit full screen":
            return AgentAction(action: .keyCombo, keys: ["ctrl", "cmd", "f"], reason: "Toggle full screen (instant)", say: "Toggled full screen.")
        case "switch app", "previous app", "last app":
            return AgentAction(action: .keyCombo, keys: ["cmd", "tab"], reason: "Switch app (instant)", say: "Switched app.")
        case "go back", "back", "navigate back":
            return AgentAction(action: .keyCombo, keys: ["cmd", "["], reason: "Go back (instant)", say: "Went back.")
        case "go forward", "forward", "navigate forward":
            return AgentAction(action: .keyCombo, keys: ["cmd", "]"], reason: "Go forward (instant)", say: "Went forward.")
        case "copy", "copy that", "copy this":
            return AgentAction(action: .keyCombo, keys: ["cmd", "c"], reason: "Copy (instant)", say: "Copied.")
        case "cut", "cut that", "cut this":
            return AgentAction(action: .keyCombo, keys: ["cmd", "x"], reason: "Cut (instant)", say: "Cut.")
        case "paste", "paste here", "paste it":
            return AgentAction(action: .keyCombo, keys: ["cmd", "v"], reason: "Paste (instant)", say: "Pasted.")
        case "select all", "highlight all":
            return AgentAction(action: .keyCombo, keys: ["cmd", "a"], reason: "Select all (instant)", say: "Selected all.")
        case "undo", "undo that", "undo last":
            return AgentAction(action: .keyCombo, keys: ["cmd", "z"], reason: "Undo (instant)", say: "Undid last action.")
        case "redo", "redo that":
            return AgentAction(action: .keyCombo, keys: ["cmd", "shift", "z"], reason: "Redo (instant)", say: "Redid action.")
        case "save", "save file", "save this":
            return AgentAction(action: .keyCombo, keys: ["cmd", "s"], reason: "Save (instant)", say: "Saved.")
        case "reload", "refresh", "refresh page", "reload page":
            return AgentAction(action: .keyCombo, keys: ["cmd", "r"], reason: "Refresh (instant)", say: "Refreshed.")
        case "zoom in", "make it bigger":
            return AgentAction(action: .keyCombo, keys: ["cmd", "="], reason: "Zoom in (instant)", say: "Zoomed in.")
        case "zoom out", "make it smaller":
            return AgentAction(action: .keyCombo, keys: ["cmd", "-"], reason: "Zoom out (instant)", say: "Zoomed out.")
        case "reset zoom", "actual size":
            return AgentAction(action: .keyCombo, keys: ["cmd", "0"], reason: "Reset zoom (instant)", say: "Reset zoom.")
        case "find", "find on page", "search page":
            return AgentAction(action: .keyCombo, keys: ["cmd", "f"], reason: "Find (instant)", say: "Opened Find.")
        case "spotlight", "open spotlight":
            return AgentAction(action: .keyCombo, keys: ["cmd", "space"], reason: "Spotlight (instant)", say: "Opened Spotlight.")
        case "take screenshot", "take a screenshot", "screenshot":
            return AgentAction(action: .keyCombo, keys: ["cmd", "shift", "3"], reason: "Take screenshot (instant)", say: "Captured screenshot.")
        case "click":
            let pt = CGEvent(source: nil)?.location
            return AgentAction(action: .click, x: pt.map { Double($0.x) }, y: pt.map { Double($0.y) }, reason: "Click at cursor (instant)", say: "Clicked.")
        default:
            break
        }

        // Freefall-style instant grammar: "press cmd+t", "press shift+cmd+p", "press enter", "type hello"
        if lower.hasPrefix("press ") {
            let rawCombo = String(cleaned.dropFirst(6)).trimmingCharacters(in: .whitespacesAndNewlines)
            if !rawCombo.isEmpty && rawCombo.split(separator: " ").count <= 4 {
                let keys = rawCombo
                    .replacingOccurrences(of: " + ", with: "+")
                    .replacingOccurrences(of: " ", with: "+")
                    .split(separator: "+")
                    .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                    .filter { !$0.isEmpty }
                if !keys.isEmpty {
                    return AgentAction(action: .keyCombo, keys: keys, reason: "Press \(keys.joined(separator: "+")) (instant)", say: "Pressed \(keys.joined(separator: "+")).")
                }
            }
        }

        if lower.hasPrefix("type ") {
            let textToType = String(cleaned.dropFirst(5)).trimmingCharacters(in: .whitespacesAndNewlines)
            if !textToType.isEmpty {
                let unquoted = (textToType.hasPrefix("\"") && textToType.hasSuffix("\"") && textToType.count >= 2)
                    ? String(textToType.dropFirst().dropLast())
                    : textToType
                return AgentAction(action: .type, text: unquoted, reason: "Type text (instant)", say: "Typed.")
            }
        }

        // Open / Launch / Switch to app (with alias + fuzzy matching)
        let openPrefixes = ["open ", "launch ", "start ", "switch to ", "go to ", "bring up ", "focus "]
        for prefix in openPrefixes where lower.hasPrefix(prefix) {
            let targetRaw = String(cleaned.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            let targetLower = targetRaw.lowercased()
            // Avoid intercepting compound multi-step goals ("open safari and search for...") or URLs
            if targetLower.contains(" and ") || targetLower.contains(" then ") || targetLower.contains(".") || targetLower.split(separator: " ").count > 3 {
                return nil
            }
            if let resolved = resolveAppName(targetRaw, runningAppNames: runningAppNames) {
                return AgentAction(action: .openApp, appName: resolved, reason: "Open \(resolved) (instant)", say: "Opening \(resolved).")
            }
            if prefix == "open " || prefix == "launch " {
                if !targetRaw.isEmpty && targetRaw.split(separator: " ").count <= 2 {
                    return AgentAction(action: .openApp, appName: targetRaw, reason: "Open \(targetRaw) (instant)", say: "Opening \(targetRaw).")
                }
            }
        }

        // Quit / Close running app (ONLY when it matches an actual running app, never hijacking window titles like "close backend")
        let quitPrefixes = ["quit ", "close ", "exit ", "kill "]
        for prefix in quitPrefixes where lower.hasPrefix(prefix) {
            let targetRaw = String(cleaned.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            let targetLower = targetRaw.lowercased()
            if targetLower.isEmpty || targetLower == "tab" || targetLower == "window" || targetLower == "this" || targetLower.contains(" and ") || targetLower.split(separator: " ").count > 3 {
                return nil
            }
            let candidate = resolveAppName(targetRaw, runningAppNames: runningAppNames) ?? targetRaw
            let isRunning = hasRunningApp?(candidate) ?? runningAppNames.contains { $0.lowercased() == candidate.lowercased() }
            if isRunning {
                return AgentAction(action: .quitApp, appName: candidate, reason: "Quit \(candidate) (instant)", say: "Closing \(candidate).")
            }
        }

        return nil
    }

    func resolveAppName(_ raw: String, runningAppNames: [String]) -> String? {
        let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lower.isEmpty else { return nil }
        if let alias = appAliases[lower] { return alias }
        if let exact = runningAppNames.first(where: { $0.lowercased() == lower }) { return exact }
        // Fuzzy match against running apps & known aliases (distance <= 2 for words >= 5 chars)
        if lower.count >= 5 {
            var bestMatch: (name: String, dist: Int)? = nil
            let candidates = runningAppNames + Array(appAliases.keys)
            for cand in candidates {
                let d = Self.levenshtein(lower, cand.lowercased())
                if d <= 2 && (bestMatch == nil || d < bestMatch!.dist) {
                    let canonical = appAliases[cand.lowercased()] ?? cand
                    bestMatch = (canonical, d)
                }
            }
            if let best = bestMatch { return best.name }
        }
        return nil
    }

    // MARK: - Intent Classification for LLM Grounding

    private func classifyAgentIntent(lower: String) -> (hint: String, suggestedMode: AgentMode?) {
        let screenQuestionStarters = [
            "what is", "what's", "whats", "how many", "count ", "read ", "summarize",
            "explain ", "describe ", "tell me what", "is there", "are there", "can you see",
            "who sent", "which window", "what error", "why is"
        ]
        if screenQuestionStarters.contains(where: { lower.hasPrefix($0) || lower.contains(" \($0)") }) {
            return ("screen_question: Answer directly in one step using Visible Windows, OCR text, and screenshot via action=\"done\" unless scrolling/clicking is strictly needed.", nil)
        }

        let guideKeywords = ["show me where", "point to", "circle ", "highlight ", "annotate ", "guide me", "draw a box", "draw an arrow", "where is the "]
        if guideKeywords.contains(where: { lower.contains($0) }) {
            return ("visual_guide: Use action=\"annotate\" (circle/box/arrow/note) at the exact OCR or AX coordinates and explain briefly in \"say\".", .guide)
        }

        let followUpMarkers = ["that", "it", "this one", "second one", "first one", "again", "same thing", "now ", "also ", "instead"]
        if lower.split(separator: " ").count <= 6 && followUpMarkers.contains(where: { lower.contains($0) }) {
            return ("follow_up_reference: Resolve pronouns/references using Recent Conversation History and current screen context. If still genuinely ambiguous, use action=\"ask\" to clarify.", nil)
        }

        return ("desktop_action: Execute one atomic step at a time using element_id, OCR coordinates, open_app, quit_app, type, or key_combo. If target is ambiguous, use action=\"ask\".", nil)
    }

    // MARK: - Fuzzy String Matching (Shared by App & OCR Target Resolution)

    static func levenshtein(_ a: String, _ b: String) -> Int {
        let aChars = Array(a)
        let bChars = Array(b)
        if aChars.isEmpty { return bChars.count }
        if bChars.isEmpty { return aChars.count }
        var prev = Array(0...bChars.count)
        var curr = Array(repeating: 0, count: bChars.count + 1)
        for i in 1...aChars.count {
            curr[0] = i
            for j in 1...bChars.count {
                let cost = aChars[i - 1] == bChars[j - 1] ? 0 : 1
                curr[j] = min(prev[j] + 1, curr[j - 1] + 1, prev[j - 1] + cost)
            }
            swap(&prev, &curr)
        }
        return prev[bChars.count]
    }

    static func fuzzyScore(query: String, candidate: String) -> Double {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let c = candidate.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty, !c.isEmpty else { return 0.0 }
        if q == c { return 1.0 }
        if c.contains(q) { return 0.90 }
        if q.contains(c) && c.count >= 3 { return 0.80 }

        let qTokens = Set(q.split { !$0.isLetter && !$0.isNumber }.map(String.init))
        let cTokens = Set(c.split { !$0.isLetter && !$0.isNumber }.map(String.init))
        if !qTokens.isEmpty && !cTokens.isEmpty {
            let overlap = Double(qTokens.intersection(cTokens).count) / Double(max(qTokens.count, cTokens.count))
            if overlap >= 0.5 { return 0.72 + (overlap * 0.15) }
        }

        let maxLen = max(q.count, c.count)
        if maxLen >= 4 {
            let dist = levenshtein(q, c)
            let sim = 1.0 - (Double(dist) / Double(maxLen))
            if sim >= 0.72 { return sim * 0.85 }
        }
        return 0.0
    }
}

/// Freefall-style Fast Decision Gate for bounded sub-millisecond yes/no agent decisions.
struct FastDecisionGate {
    private static let fillerOnly: Set<String> = [
        "uh", "um", "umm", "hmm", "hm", "ah", "er", "erm", "huh", "mm", "mhm", "okay", "ok", "yeah", "yep"
    ]

    /// Determines in <1ms whether a spoken transcript is directed at Direct vs. ambient noise/filler.
    static func isSpeechForAgent(_ transcript: String) -> Bool {
        let cleaned = transcript
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: .punctuationCharacters)
            .lowercased()
        guard cleaned.count >= 2 else { return false }
        let words = cleaned.split(separator: " ").map(String.init)
        if words.allSatisfy({ fillerOnly.contains($0) }) { return false }
        return true
    }

    /// Determines whether the current plan is stale because the screen changed unexpectedly.
    static func isPlanStale(frameChanged: Bool, secondsSinceLastChange: Double, expectedChange: Bool) -> Bool {
        if !expectedChange && frameChanged && secondsSinceLastChange < 1.5 {
            return true
        }
        return false
    }

    /// Detects repeated identical action signatures to break loops immediately.
    static func isActionRepeated(signature: String, lastSignature: String?) -> Bool {
        guard let last = lastSignature, !last.isEmpty else { return false }
        return signature == last
    }
}
