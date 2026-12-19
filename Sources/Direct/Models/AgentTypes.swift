import Foundation
import CoreGraphics

// MARK: - Operating Modes

enum AgentMode: String, CaseIterable, Identifiable, Codable {
    case dryRun = "Dry-run"
    case background = "Background"
    case drive = "Drive"
    case guide = "Guide"

    var id: String { rawValue }

    var subtitle: String {
        switch self {
        case .dryRun:
            return "Shows every planned step without clicking or typing."
        case .background:
            return "Acts inside the target app via Accessibility. Your cursor stays put."
        case .drive:
            return "Controls mouse & keyboard directly. Touching input pauses it."
        case .guide:
            return "Points, circles, and annotates on screen while explaining aloud."
        }
    }

    var systemImage: String {
        switch self {
        case .dryRun: return "eye"
        case .background: return "square.stack.3d.up"
        case .drive: return "cursorarrow.motionlines"
        case .guide: return "hand.point.up.left"
        }
    }
}

// MARK: - Companion ("The Drop") Visual State

enum DropState: String, Equatable {
    case idle = "Idle"
    case listening = "Listening"
    case thinking = "Thinking"
    case working = "Working"
    case guiding = "Guiding"
    case confirming = "Waiting for OK"
    case paused = "Paused"
    case error = "Error"
    case done = "Done"
}

// MARK: - Pointer Tolerance & Mouse Speed (Skydive-style)

enum PointerTolerance: String, CaseIterable, Identifiable, Codable {
    case normal = "Normal"
    case assistive = "Assistive (Head Pointer)"

    var id: String { rawValue }

    var movementThresholdPx: CGFloat {
        switch self {
        case .normal: return 28
        case .assistive: return 95
        }
    }
}

enum MouseSpeed: String, CaseIterable, Identifiable, Codable {
    case slow = "Slow (Easy to Watch)"
    case normal = "Default"
    case fastest = "Fastest"

    var id: String { rawValue }

    var cursorMoveDuration: TimeInterval {
        switch self {
        case .slow: return 0.36
        case .normal: return 0.16
        case .fastest: return 0.03
        }
    }

    var cursorSteps: Int {
        switch self {
        case .slow: return 24
        case .normal: return 12
        case .fastest: return 3
        }
    }

    var stepSettleNanoseconds: UInt64 {
        switch self {
        case .slow: return 1_100_000_000
        case .normal: return 600_000_000
        case .fastest: return 220_000_000
        }
    }
}

enum InferenceSpeed: String, CaseIterable, Identifiable, Codable {
    case defaultSpeed = "Default"
    case fastest = "Fastest"

    var id: String { rawValue }

    var maxTokens: Int {
        switch self {
        case .defaultSpeed: return 4096
        case .fastest: return 1024
        }
    }

    var liveFeedIntervalNs: UInt64 {
        switch self {
        case .defaultSpeed: return 450_000_000
        case .fastest: return 220_000_000
        }
    }

    var maxOCRLines: Int {
        switch self {
        case .defaultSpeed: return 140
        case .fastest: return 80
        }
    }
}

// MARK: - On-Screen Visual Annotations (Skydive-style Overlay)

enum AnnotationKind: String, Codable {
    case circle
    case box
    case arrow
    case note
}

struct ScreenAnnotation: Identifiable, Equatable {
    let id = UUID()
    let kind: AnnotationKind
    let x: Double
    let y: Double
    let width: Double
    let height: Double
    let endX: Double?
    let endY: Double?
    let label: String
    let colorHex: String
}

// MARK: - AI Providers

enum ProviderKind: String, CaseIterable, Identifiable, Codable {
    case demo = "Demo (Offline)"
    case omlx = "oMLX (Local)"
    case ollama = "Ollama (Local)"
    case lmStudio = "LM Studio (Local)"
    case openaiCompatible = "OpenAI-Compatible API"
    case anthropic = "Anthropic Messages API"
    case gemini = "Google Gemini API"

    var id: String { rawValue }

    var isLocal: Bool {
        switch self {
        case .demo, .omlx, .ollama, .lmStudio: return true
        default: return false
        }
    }

    private static func localLoopbackEndpoint(port: Int) -> String {
        var comps = URLComponents()
        comps.scheme = "http"
        comps.host = "127.0.0.1"
        comps.port = port
        comps.path = "/v1"
        return comps.string ?? ""
    }

    var defaultBaseURL: String {
        switch self {
        case .demo: return ""
        case .omlx: return Self.localLoopbackEndpoint(port: 8002)
        case .ollama: return Self.localLoopbackEndpoint(port: 11434)
        case .lmStudio: return Self.localLoopbackEndpoint(port: 1234)
        case .openaiCompatible: return ""
        case .anthropic: return ""
        case .gemini: return ""
        }
    }

    var baseURLPlaceholder: String {
        switch self {
        case .demo: return "Offline scripted demo (no endpoint needed)"
        case .omlx: return "Local oMLX server (port 8002, /v1)"
        case .ollama: return "Local Ollama server (port 11434, /v1)"
        case .lmStudio: return "Local LM Studio server (port 1234, /v1)"
        case .openaiCompatible: return "OpenAI / OpenRouter / DeepSeek / vLLM /v1 endpoint"
        case .anthropic: return "Anthropic /v1 messages endpoint"
        case .gemini: return "Gemini /v1beta endpoint"
        }
    }

    var defaultModel: String {
        switch self {
        case .demo: return "demo-scripted"
        case .omlx: return "Qwen4-35B-A3B-oQ4e-mtp"
        case .ollama: return "qwen2.5vl:7b"
        case .lmStudio: return "local-model"
        case .openaiCompatible: return "gpt-4o"
        case .anthropic: return "claude-sonnet-4-20250514"
        case .gemini: return "gemini-2.5-flash"
        }
    }

    var supportsVisionByDefault: Bool {
        switch self {
        case .openaiCompatible, .anthropic, .gemini, .ollama, .omlx, .lmStudio:
            return true
        case .demo:
            return false
        }
    }
}

enum STTBackend: String, CaseIterable, Identifiable, Codable {
    case appleSpeech = "Apple Speech"
    case whisperLocal = "Local Whisper (127.0.0.1)"

    var id: String { rawValue }
}

// MARK: - Persistent App Settings

struct AppSettings: Codable {
    var provider: ProviderKind = .omlx
    var baseURL: String = ProviderKind.omlx.defaultBaseURL
    var modelName: String = ProviderKind.omlx.defaultModel
    var apiKey: String = ""
    var sendScreenshots: Bool = true
    var mode: AgentMode = .drive
    var inferenceSpeed: InferenceSpeed = .defaultSpeed
    var mouseSpeed: MouseSpeed = .normal
    var pointerTolerance: PointerTolerance = .normal
    var requireConfirmationForRiskyActions: Bool = true
    var confirmationCountdownSeconds: Int = 15
    var speakReplies: Bool = false
    var showDropWhenIdle: Bool = true
    var liveVoiceMode: Bool = true
    var enableLocalAPIServer: Bool = true
    var localAPIPort: UInt16 = 47821
    var maxStepsPerTask: Int = 12
    var privateTargetAppBundleID: String? = nil
    var customInstructions: String = ""
    var annotationColorHex: String = "#38BDF8"
    var replyBgColorHex: String = "#0F172A"
    var replyTextColorHex: String = "#F8FAFC"
    var showOnScreenReplies: Bool = true
    var sessionBudgetMinutes: Int = 15
    var enableDebugLogging: Bool = false
    var speechLocaleIdentifier: String = "auto"
    var enableVoiceIsolation: Bool = true
    var sttBackend: STTBackend = .appleSpeech
    var whisperLocalPort: UInt16 = 8178
    var excludedBundleIDs: [String] = []
    var enableStreamingCommands: Bool = false
    var enableSixClocksLogging: Bool = true

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = AppSettings()
        provider = try c.decodeIfPresent(ProviderKind.self, forKey: .provider) ?? d.provider
        baseURL = try c.decodeIfPresent(String.self, forKey: .baseURL) ?? d.baseURL
        modelName = try c.decodeIfPresent(String.self, forKey: .modelName) ?? d.modelName
        apiKey = try c.decodeIfPresent(String.self, forKey: .apiKey) ?? d.apiKey
        sendScreenshots = try c.decodeIfPresent(Bool.self, forKey: .sendScreenshots) ?? d.sendScreenshots
        mode = try c.decodeIfPresent(AgentMode.self, forKey: .mode) ?? d.mode
        inferenceSpeed = try c.decodeIfPresent(InferenceSpeed.self, forKey: .inferenceSpeed) ?? d.inferenceSpeed
        mouseSpeed = try c.decodeIfPresent(MouseSpeed.self, forKey: .mouseSpeed) ?? d.mouseSpeed
        pointerTolerance = try c.decodeIfPresent(PointerTolerance.self, forKey: .pointerTolerance) ?? d.pointerTolerance
        requireConfirmationForRiskyActions = try c.decodeIfPresent(Bool.self, forKey: .requireConfirmationForRiskyActions) ?? d.requireConfirmationForRiskyActions
        confirmationCountdownSeconds = try c.decodeIfPresent(Int.self, forKey: .confirmationCountdownSeconds) ?? d.confirmationCountdownSeconds
        speakReplies = try c.decodeIfPresent(Bool.self, forKey: .speakReplies) ?? d.speakReplies
        showDropWhenIdle = try c.decodeIfPresent(Bool.self, forKey: .showDropWhenIdle) ?? d.showDropWhenIdle
        liveVoiceMode = try c.decodeIfPresent(Bool.self, forKey: .liveVoiceMode) ?? d.liveVoiceMode
        enableLocalAPIServer = try c.decodeIfPresent(Bool.self, forKey: .enableLocalAPIServer) ?? d.enableLocalAPIServer
        localAPIPort = try c.decodeIfPresent(UInt16.self, forKey: .localAPIPort) ?? d.localAPIPort
        maxStepsPerTask = try c.decodeIfPresent(Int.self, forKey: .maxStepsPerTask) ?? d.maxStepsPerTask
        privateTargetAppBundleID = try c.decodeIfPresent(String.self, forKey: .privateTargetAppBundleID)
        customInstructions = try c.decodeIfPresent(String.self, forKey: .customInstructions) ?? d.customInstructions
        annotationColorHex = try c.decodeIfPresent(String.self, forKey: .annotationColorHex) ?? d.annotationColorHex
        replyBgColorHex = try c.decodeIfPresent(String.self, forKey: .replyBgColorHex) ?? d.replyBgColorHex
        replyTextColorHex = try c.decodeIfPresent(String.self, forKey: .replyTextColorHex) ?? d.replyTextColorHex
        showOnScreenReplies = try c.decodeIfPresent(Bool.self, forKey: .showOnScreenReplies) ?? d.showOnScreenReplies
        sessionBudgetMinutes = try c.decodeIfPresent(Int.self, forKey: .sessionBudgetMinutes) ?? d.sessionBudgetMinutes
        enableDebugLogging = try c.decodeIfPresent(Bool.self, forKey: .enableDebugLogging) ?? d.enableDebugLogging
        speechLocaleIdentifier = try c.decodeIfPresent(String.self, forKey: .speechLocaleIdentifier) ?? d.speechLocaleIdentifier
        enableVoiceIsolation = try c.decodeIfPresent(Bool.self, forKey: .enableVoiceIsolation) ?? d.enableVoiceIsolation
        sttBackend = try c.decodeIfPresent(STTBackend.self, forKey: .sttBackend) ?? d.sttBackend
        whisperLocalPort = try c.decodeIfPresent(UInt16.self, forKey: .whisperLocalPort) ?? d.whisperLocalPort
        excludedBundleIDs = try c.decodeIfPresent([String].self, forKey: .excludedBundleIDs) ?? d.excludedBundleIDs
        enableStreamingCommands = try c.decodeIfPresent(Bool.self, forKey: .enableStreamingCommands) ?? d.enableStreamingCommands
        enableSixClocksLogging = try c.decodeIfPresent(Bool.self, forKey: .enableSixClocksLogging) ?? d.enableSixClocksLogging
    }

    static let defaultsKey = "com.direct.app.settings.v1"

    static func load() -> AppSettings {
        guard let data = UserDefaults.standard.data(forKey: defaultsKey),
              let decoded = try? JSONDecoder().decode(AppSettings.self, from: data) else {
            return AppSettings()
        }
        return decoded
    }

    func save() {
        if let data = try? JSONEncoder().encode(self) {
            UserDefaults.standard.set(data, forKey: Self.defaultsKey)
        }
    }
}

// MARK: - Accessibility Tree Node (Redacted)

struct UIElementNode: Identifiable, Codable {
    let id: Int
    let role: String
    let title: String
    let value: String
    let x: Double
    let y: Double
    let width: Double
    let height: Double
    let isEnabled: Bool

    var center: CGPoint {
        CGPoint(x: x + width / 2.0, y: y + height / 2.0)
    }

    var compactDescription: String {
        let label = [title, value].filter { !$0.isEmpty }.joined(separator: " | ")
        return "[\(id)] \(role) \"\(label)\" @(\(Int(center.x)),\(Int(center.y))) \(Int(width))x\(Int(height))"
    }
}

// MARK: - Structured Agent Action

struct ConversationTurn: Identifiable, Equatable {
    let id = UUID()
    let user: String
    let assistant: String
    let timestamp = Date()
}

enum ActionType: String, Codable {
    case click
    case doubleClick = "double_click"
    case rightClick = "right_click"
    case drag
    case type
    case keyCombo = "key_combo"
    case scroll
    case openApp = "open_app"
    case quitApp = "quit_app"
    case wait
    case guide
    case annotate
    case clearAnnotations = "clear_annotations"
    case ask
    case done
}

struct AgentAction: Codable, Equatable {
    let action: ActionType
    let elementId: Int?
    let x: Double?
    let y: Double?
    let endX: Double?
    let endY: Double?
    let width: Double?
    let height: Double?
    let text: String?
    let keys: [String]?
    let deltaY: Int?
    let appName: String?
    let annotationKind: AnnotationKind?
    let color: String?
    let reason: String
    let risky: Bool?
    let say: String?

    init(
        action: ActionType,
        elementId: Int? = nil,
        x: Double? = nil,
        y: Double? = nil,
        endX: Double? = nil,
        endY: Double? = nil,
        width: Double? = nil,
        height: Double? = nil,
        text: String? = nil,
        keys: [String]? = nil,
        deltaY: Int? = nil,
        appName: String? = nil,
        annotationKind: AnnotationKind? = nil,
        color: String? = nil,
        reason: String = "",
        risky: Bool? = false,
        say: String? = nil
    ) {
        self.action = action
        self.elementId = elementId
        self.x = x
        self.y = y
        self.endX = endX
        self.endY = endY
        self.width = width
        self.height = height
        self.text = text
        self.keys = keys
        self.deltaY = deltaY
        self.appName = appName
        self.annotationKind = annotationKind
        self.color = color
        self.reason = reason
        self.risky = risky
        self.say = say
    }

    enum CodingKeys: String, CodingKey {
        case action
        case elementId = "element_id"
        case id, targetId = "target_id"
        case x, y
        case endX = "end_x", endY = "end_y"
        case toX = "to_x", toY = "to_y"
        case width, height
        case text, keys, key, shortcut
        case deltaY = "delta_y"
        case scrollY = "scroll_y"
        case appName = "app_name"
        case app, application
        case annotationKind = "annotation_kind"
        case shape, color
        case reason, description, thought
        case risky, say, message, speech
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(action, forKey: .action)
        try c.encodeIfPresent(elementId, forKey: .elementId)
        try c.encodeIfPresent(x, forKey: .x)
        try c.encodeIfPresent(y, forKey: .y)
        try c.encodeIfPresent(endX, forKey: .endX)
        try c.encodeIfPresent(endY, forKey: .endY)
        try c.encodeIfPresent(width, forKey: .width)
        try c.encodeIfPresent(height, forKey: .height)
        try c.encodeIfPresent(text, forKey: .text)
        try c.encodeIfPresent(keys, forKey: .keys)
        try c.encodeIfPresent(deltaY, forKey: .deltaY)
        try c.encodeIfPresent(appName, forKey: .appName)
        try c.encodeIfPresent(annotationKind, forKey: .annotationKind)
        try c.encodeIfPresent(color, forKey: .color)
        try c.encode(reason, forKey: .reason)
        try c.encodeIfPresent(risky, forKey: .risky)
        try c.encodeIfPresent(say, forKey: .say)
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)

        let rawAction = (try? c.decode(String.self, forKey: .action))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() ?? "done"
        switch rawAction {
        case "click", "click_element", "left_click", "tap", "press_button": self.action = .click
        case "double_click", "doubleclick", "dblclick": self.action = .doubleClick
        case "right_click", "rightclick", "context_click": self.action = .rightClick
        case "drag", "drag_and_drop", "slide": self.action = .drag
        case "type", "type_text", "input", "write", "enter_text": self.action = .type
        case "key_combo", "key", "press", "press_key", "hotkey", "shortcut": self.action = .keyCombo
        case "scroll", "scroll_down", "scroll_up": self.action = .scroll
        case "open_app", "open", "launch", "launch_app", "switch_app": self.action = .openApp
        case "quit_app", "close_app", "kill_app", "terminate_app": self.action = .quitApp
        case "wait", "sleep", "pause": self.action = .wait
        case "guide", "point", "explain": self.action = .guide
        case "annotate", "draw", "circle", "box", "arrow", "highlight", "note": self.action = .annotate
        case "clear_annotations", "clear_marks", "clear": self.action = .clearAnnotations
        case "ask", "clarify", "question", "ask_user": self.action = .ask
        case "done", "finish", "finished", "complete", "completed", "stop", "none": self.action = .done
        default:
            if let parsed = ActionType(rawValue: rawAction) {
                self.action = parsed
            } else {
                throw DecodingError.dataCorruptedError(forKey: .action, in: c, debugDescription: "Unknown action '\(rawAction)'")
            }
        }

        func decodeInt(_ keys: [CodingKeys]) -> Int? {
            for k in keys {
                if let v = try? c.decodeIfPresent(Int.self, forKey: k) { return v }
                if let d = try? c.decodeIfPresent(Double.self, forKey: k) { return Int(d) }
                if let s = try? c.decodeIfPresent(String.self, forKey: k), let v = Int(s.trimmingCharacters(in: .whitespaces)) { return v }
            }
            return nil
        }

        func decodeDouble(_ keys: [CodingKeys]) -> Double? {
            for k in keys {
                if let v = try? c.decodeIfPresent(Double.self, forKey: k) { return v }
                if let i = try? c.decodeIfPresent(Int.self, forKey: k) { return Double(i) }
                if let s = try? c.decodeIfPresent(String.self, forKey: k), let v = Double(s.trimmingCharacters(in: .whitespaces)) { return v }
            }
            return nil
        }

        func decodeFirstString(_ keys: [CodingKeys]) -> String? {
            for k in keys {
                if let s = try? c.decodeIfPresent(String.self, forKey: k), !s.isEmpty { return s }
            }
            return nil
        }

        self.elementId = decodeInt([.elementId, .id, .targetId])
        self.x = decodeDouble([.x])
        self.y = decodeDouble([.y])
        self.endX = decodeDouble([.endX, .toX])
        self.endY = decodeDouble([.endY, .toY])
        self.width = decodeDouble([.width])
        self.height = decodeDouble([.height])
        self.text = try? c.decodeIfPresent(String.self, forKey: .text)

        if let arr = try? c.decodeIfPresent([String].self, forKey: .keys) {
            self.keys = arr
        } else if let single = decodeFirstString([.keys, .key, .shortcut]) {
            self.keys = single.split(separator: "+").map { String($0).trimmingCharacters(in: .whitespaces) }
        } else {
            self.keys = nil
        }

        var parsedDeltaY = decodeInt([.deltaY, .scrollY])
        if parsedDeltaY == nil {
            if rawAction == "scroll_down" { parsedDeltaY = -6 }
            else if rawAction == "scroll_up" { parsedDeltaY = 6 }
        }
        self.deltaY = parsedDeltaY

        self.appName = decodeFirstString([.appName, .app, .application])

        let rawShape = decodeFirstString([.annotationKind, .shape])?.lowercased() ?? rawAction
        switch rawShape {
        case "circle": self.annotationKind = .circle
        case "box", "rect", "rectangle", "highlight": self.annotationKind = .box
        case "arrow": self.annotationKind = .arrow
        case "note", "label", "text": self.annotationKind = .note
        default: self.annotationKind = (self.action == .annotate) ? .circle : nil
        }

        self.color = decodeFirstString([.color])
        self.reason = decodeFirstString([.reason, .description, .thought]) ?? ""

        if let b = try? c.decodeIfPresent(Bool.self, forKey: .risky) {
            self.risky = b
        } else if let s = try? c.decodeIfPresent(String.self, forKey: .risky) {
            self.risky = (s.lowercased() == "true" || s == "1")
        } else {
            self.risky = false
        }

        self.say = decodeFirstString([.say, .message, .speech])
    }

    var shortLabel: String {
        switch action {
        case .click: return reason.isEmpty ? "Click" : reason
        case .doubleClick: return reason.isEmpty ? "Double-click" : reason
        case .rightClick: return reason.isEmpty ? "Right-click" : reason
        case .drag: return reason.isEmpty ? "Drag" : reason
        case .type: return "Type \"\(text ?? "")\""
        case .keyCombo: return "Press \((keys ?? []).joined(separator: "+"))"
        case .scroll: return (deltaY ?? 0) < 0 ? "Scroll down" : "Scroll up"
        case .openApp: return "Open \(appName ?? "app")"
        case .quitApp: return "Quit \(appName ?? "app")"
        case .wait: return "Wait"
        case .guide: return reason.isEmpty ? "Point & explain" : reason
        case .annotate: return reason.isEmpty ? "Annotate screen" : reason
        case .clearAnnotations: return "Clear on-screen marks"
        case .ask: return say ?? (reason.isEmpty ? "Need clarification" : reason)
        case .done: return say ?? (reason.isEmpty ? "Task finished" : reason)
        }
    }
}

// MARK: - Step Log & Safety Confirmation

enum StepStatus: String {
    case pending
    case active
    case completed
    case skipped
    case cancelled
    case failed
}

struct StepLogEntry: Identifiable {
    let id = UUID()
    let timestamp = Date()
    var title: String
    var detail: String
    var status: StepStatus
    var isDryRun: Bool = false
}

struct PendingConfirmation: Identifiable {
    let id = UUID()
    let action: AgentAction
    let riskReason: String
    var remainingSeconds: Int
}

struct FrameStatusInfo {
    var lastChanged: Bool = true
    var timestamp: Date = Date()
    var summary: String = "Idle"
}

struct RunningAppOption: Identifiable, Hashable {
    let id: String
    let name: String
    let pid: pid_t
}
