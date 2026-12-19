import Foundation

enum LLMClientError: LocalizedError {
    case missingEndpoint
    case invalidURL(String)
    case httpError(Int, String)
    case unparseableResponse(String)

    var errorDescription: String? {
        switch self {
        case .missingEndpoint:
            return "No API endpoint configured. Set one in Settings → Models or choose Demo / oMLX."
        case .invalidURL(let url):
            return "Invalid endpoint URL: \(url)"
        case .httpError(let code, let body):
            return "Model returned HTTP \(code): \(String(body.prefix(180)))"
        case .unparseableResponse(let raw):
            return "Could not parse action JSON from model: \(String(raw.prefix(140)))"
        }
    }
}

final class LLMClient {
    private let session: URLSession

    init() {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 90
        self.session = URLSession(configuration: config)
    }

    private static func normalizedToken(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.lowercased().hasPrefix("bearer ") {
            return String(trimmed.dropFirst(7)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return trimmed
    }

    // MARK: - Auto-Discover Models (oMLX, Ollama, LM Studio, OpenAI-Compatible)

    func fetchAvailableModels(baseURL: String, apiKey: String) async throws -> [String] {
        let trimmed = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw LLMClientError.missingEndpoint }
        let normalized = trimmed.hasSuffix("/") ? String(trimmed.dropLast()) : trimmed
        let modelsURLString = normalized.hasSuffix("/models") ? normalized : "\(normalized)/models"
        guard let url = URL(string: modelsURLString) else { throw LLMClientError.invalidURL(modelsURLString) }

        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        let token = Self.normalizedToken(apiKey)
        if !token.isEmpty {
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }

        let (data, resp) = try await session.data(for: req)
        if let http = resp as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw LLMClientError.httpError(http.statusCode, String(data: data, encoding: .utf8) ?? "")
        }

        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let list = json["data"] as? [[String: Any]] {
                return list.compactMap { $0["id"] as? String }
            }
            if let list = json["models"] as? [[String: Any]] {
                return list.compactMap { ($0["name"] as? String) ?? ($0["id"] as? String) }
            }
        }
        return []
    }

    // MARK: - Next Step Planning

    func planNextAction(
        goal: String,
        intentHint: String = "",
        mode: AgentMode,
        snapshot: ScreenSnapshot,
        history: [String],
        recentTurns: [ConversationTurn] = [],
        steeringNotes: [String],
        stepIndex: Int,
        settings: AppSettings
    ) async throws -> AgentAction {
        if settings.provider == .demo {
            return scriptedDemoAction(goal: goal, mode: mode, snapshot: snapshot, stepIndex: stepIndex)
        }

        let systemPrompt = buildSystemPrompt(mode: mode, customInstructions: settings.customInstructions)
        let userPrompt = buildUserPrompt(goal: goal, intentHint: intentHint, snapshot: snapshot, history: history, recentTurns: recentTurns, steeringNotes: steeringNotes, stepIndex: stepIndex)

        let rawText: String
        switch settings.provider {
        case .demo:
            return scriptedDemoAction(goal: goal, mode: mode, snapshot: snapshot, stepIndex: stepIndex)
        case .omlx, .ollama, .lmStudio, .openaiCompatible:
            rawText = try await callOpenAICompatible(
                systemPrompt: systemPrompt,
                userPrompt: userPrompt,
                jpegBase64: settings.sendScreenshots ? snapshot.jpegBase64 : nil,
                useJSONResponseFormat: true,
                settings: settings
            )
        case .anthropic:
            rawText = try await callAnthropic(
                systemPrompt: systemPrompt,
                userPrompt: userPrompt,
                jpegBase64: settings.sendScreenshots ? snapshot.jpegBase64 : nil,
                settings: settings
            )
        case .gemini:
            rawText = try await callGemini(
                systemPrompt: systemPrompt,
                userPrompt: userPrompt,
                jpegBase64: settings.sendScreenshots ? snapshot.jpegBase64 : nil,
                settings: settings
            )
        }

        return try parseActionJSON(from: rawText)
    }

    // MARK: - Offline Scripted Demo Provider

    private func scriptedDemoAction(
        goal: String,
        mode: AgentMode,
        snapshot: ScreenSnapshot,
        stepIndex: Int
    ) -> AgentAction {
        let firstElement = snapshot.elements.first
        let cx = firstElement?.center.x ?? (snapshot.screenSize.width * 0.5)
        let cy = firstElement?.center.y ?? (snapshot.screenSize.height * 0.45)

        switch stepIndex {
        case 0:
            if mode == .guide {
                return AgentAction(
                    action: .annotate,
                    elementId: firstElement?.id,
                    x: cx,
                    y: cy,
                    width: max(80, firstElement?.width ?? 120),
                    height: max(44, firstElement?.height ?? 50),
                    annotationKind: .circle,
                    color: "#38BDF8",
                    reason: "Highlight target in \(snapshot.frontmostAppName)",
                    say: "Look here in \(snapshot.frontmostAppName) for: \(goal)."
                )
            }
            return AgentAction(
                action: .click,
                elementId: firstElement?.id,
                x: cx,
                y: cy,
                reason: "Focus primary area in \(snapshot.frontmostAppName)",
                say: "Inspecting \(snapshot.frontmostAppName)."
            )
        case 1:
            if goal.lowercased().contains("send") || goal.lowercased().contains("delete") || goal.lowercased().contains("pay") {
                return AgentAction(
                    action: .click,
                    elementId: firstElement?.id,
                    x: cx + 40,
                    y: cy + 30,
                    reason: "Press Send (Demo safety check)",
                    risky: true,
                    say: "Waiting for your confirmation before sending."
                )
            }
            return AgentAction(
                action: .type,
                elementId: firstElement?.id,
                x: cx,
                y: cy,
                text: "Demo rehearsal for: \(goal)",
                reason: "Draft response text"
            )
        default:
            return AgentAction(
                action: .done,
                reason: "Demo rehearsal complete",
                say: "Demo complete. Switch to oMLX, Ollama, or a cloud model in Settings for real tasks."
            )
        }
    }

    // MARK: - Compact, Low-Token Prompts

    private func buildSystemPrompt(mode: AgentMode, customInstructions: String) -> String {
        let modeNote: String
        switch mode {
        case .guide:
            modeNote = "Mode: GUIDE. Use \"annotate\" (circle/box/arrow/note) or \"guide\" to visually highlight where to click and explain briefly in \"say\"."
        case .dryRun:
            modeNote = "Mode: DRY-RUN. Plan steps without repeating previous steps; return \"done\" once planned."
        case .background:
            modeNote = "Mode: BACKGROUND. Prefer element_id from the Accessibility list."
        case .drive:
            modeNote = "Mode: DRIVE. Use element_id, coordinates (x,y), drag (x,y,end_x,end_y), open_app, type, key_combo, or annotate."
        }

        let customBlock = customInstructions.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? ""
            : "\nUser custom instructions: \(customInstructions.trimmingCharacters(in: .whitespacesAndNewlines))"

        return """
        You are Direct, a real-time macOS desktop agent. \(modeNote)\(customBlock)
        Output ONLY one compact JSON object. Omit null/unused fields! Keep "reason" under 6 words.
        Allowed actions: "click", "double_click", "right_click", "drag", "type", "key_combo", "scroll", "open_app", "quit_app", "wait", "guide", "annotate", "clear_annotations", "ask", "done".
        Fields (include only what's needed):
        {"action":"...","element_id":1,"x":100,"y":200,"end_x":300,"end_y":200,"width":120,"height":44,"annotation_kind":"circle|box|arrow|note","color":"#38BDF8","text":"...","keys":["cmd","f"],"delta_y":-6,"app_name":"Safari","reason":"short label","risky":false,"say":"optional reply"}
        Rules:
        - One atomic step per reply. Never repeat a previous step.
        - Never claim in "done" that you performed an action unless you actually executed it in a previous step.
        - To close or quit an app (like Terminal or Safari), use {"action":"quit_app","app_name":"Terminal","reason":"Quit Terminal"}.
        - If the user's request is genuinely ambiguous (e.g., multiple matching windows, buttons, or recipients and you cannot tell which one), ask a brief clarifying question via {"action":"ask","reason":"Clarify target","say":"Which one did you mean?"} instead of guessing.
        - If the user is asking a question about what is on screen (e.g. counting windows, reading text/errors, summarizing, or reading Three.js / WebGL 3D scenes and canvas labels), answer directly right away with {"action":"done","reason":"Answered","say":"clear answer"} using Visible Windows, Canvas-Enhanced OCR, and the screenshot (remember WebGL/3D canvases have no Accessibility elements, so rely on the screenshot and OCR coordinates).
        - Resolve pronouns like "it", "that", or "the second one" using Recent Conversation History and current screen context.
        - User input may come from live voice dictation and contain minor speech-to-text homophones or split words (e.g. "back end" = "backend", "tap" = "tab", "comb" = "Chrome"). Infer the user's clear intent from Visible Windows, OCR text, and the screenshot rather than taking misheard words literally.
        - Respect any live mid-task user steering notes immediately.
        - Set "risky":true before sending messages/emails, deleting, paying, or entering passwords.
        - When finished, return {"action":"done","reason":"Done","say":"brief summary"}.
        """
    }

    private func buildUserPrompt(
        goal: String,
        intentHint: String,
        snapshot: ScreenSnapshot,
        history: [String],
        recentTurns: [ConversationTurn],
        steeringNotes: [String],
        stepIndex: Int
    ) -> String {
        let windowsBlock = snapshot.visibleWindows.isEmpty
            ? "(No visible windows detected)"
            : snapshot.visibleWindows.enumerated().map { "\($0.offset + 1). \($0.element.compactDescription)" }.joined(separator: "\n")

        let ocrBlock = snapshot.ocrLines.isEmpty
            ? (snapshot.captureNote ?? "(No OCR text detected)")
            : snapshot.ocrLines.map { $0.compactDescription }.joined(separator: "\n")

        let elementsBlock = snapshot.elements.isEmpty
            ? "(No AX elements — use Visible Windows, OCR coordinates (x,y), open_app, or key_combo.)"
            : snapshot.elements.map { $0.compactDescription }.joined(separator: "\n")

        let historyBlock = history.isEmpty
            ? "(None)"
            : history.enumerated().map { "\($0.offset + 1). \($0.element)" }.joined(separator: "\n")

        let convoBlock = recentTurns.isEmpty
            ? ""
            : "\nRecent Conversation History:\n" + recentTurns.suffix(6).map { "- User: \($0.user) -> Direct: \($0.assistant)" }.joined(separator: "\n")

        let intentBlock = intentHint.isEmpty ? "" : "\nIntent Analysis: \(intentHint)"

        let steeringBlock = steeringNotes.isEmpty
            ? ""
            : "\nLive user steering updates (highest priority):\n" + steeringNotes.map { "- \($0)" }.joined(separator: "\n")

        return """
        Goal: \(goal)\(intentBlock)\(convoBlock)\(steeringBlock)
        Step: \(stepIndex + 1) | Front App: \(snapshot.frontmostAppName) (\(snapshot.frontmostBundleID)) | Screen: \(Int(snapshot.screenSize.width))x\(Int(snapshot.screenSize.height))
        History:
        \(historyBlock)
        Visible Windows (front to back, total \(snapshot.visibleWindows.count)):
        \(windowsBlock)
        On-Screen Text (Apple Vision OCR with x,y centers):
        \(ocrBlock)
        UI Elements (Accessibility):
        \(elementsBlock)
        Next JSON action:
        """
    }

    // MARK: - OpenAI-Compatible Provider (oMLX, Ollama, LM Studio, DeepSeek, OpenAI, OpenRouter, vLLM)

    private func callOpenAICompatible(
        systemPrompt: String,
        userPrompt: String,
        jpegBase64: String?,
        useJSONResponseFormat: Bool,
        settings: AppSettings
    ) async throws -> String {
        let base = settings.baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !base.isEmpty else { throw LLMClientError.missingEndpoint }
        let normalized = base.hasSuffix("/") ? String(base.dropLast()) : base
        let endpoint = normalized.hasSuffix("/chat/completions") ? normalized : "\(normalized)/chat/completions"
        guard let url = URL(string: endpoint) else { throw LLMClientError.invalidURL(endpoint) }

        var userContent: Any = userPrompt
        if let b64 = jpegBase64 {
            userContent = [
                ["type": "text", "text": userPrompt],
                ["type": "image_url", "image_url": ["url": "data:image/jpeg;base64,\(b64)"]]
            ]
        }

        var payload: [String: Any] = [
            "model": settings.modelName,
            "temperature": 0.1,
            "max_tokens": settings.inferenceSpeed.maxTokens,
            "messages": [
                ["role": "system", "content": systemPrompt],
                ["role": "user", "content": userContent]
            ]
        ]
        if useJSONResponseFormat {
            payload["response_format"] = ["type": "json_object"]
        }

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let token = Self.normalizedToken(settings.apiKey)
        if !token.isEmpty {
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        req.httpBody = try JSONSerialization.data(withJSONObject: payload)

        let (data, resp) = try await session.data(for: req)
        let httpCode = (resp as? HTTPURLResponse)?.statusCode ?? 0
        if settings.enableDebugLogging {
            logDebug("HTTP \(httpCode) [\(settings.modelName)]: \(String((String(data: data, encoding: .utf8) ?? "").prefix(600)))")
        }

        if let http = resp as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            if (http.statusCode == 400 || http.statusCode == 422) && jpegBase64 != nil {
                return try await callOpenAICompatible(
                    systemPrompt: systemPrompt,
                    userPrompt: userPrompt,
                    jpegBase64: nil,
                    useJSONResponseFormat: useJSONResponseFormat,
                    settings: settings
                )
            }
            if (http.statusCode == 400 || http.statusCode == 422) && useJSONResponseFormat {
                return try await callOpenAICompatible(
                    systemPrompt: systemPrompt,
                    userPrompt: userPrompt,
                    jpegBase64: nil,
                    useJSONResponseFormat: false,
                    settings: settings
                )
            }
            throw LLMClientError.httpError(http.statusCode, String(data: data, encoding: .utf8) ?? "")
        }

        let extracted = try extractTextFromOpenAIResponse(data)
        if extracted.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw LLMClientError.unparseableResponse("Empty content from \(settings.modelName) (model may have exhausted max_tokens in reasoning)")
        }
        return extracted
    }

    private func logDebug(_ line: String) {
        let entry = "[\(ISO8601DateFormatter().string(from: Date()))] \(line)\n"
        let path = "/tmp/direct-llm.log"
        if let fh = FileHandle(forWritingAtPath: path) {
            fh.seekToEndOfFile()
            if let d = entry.data(using: .utf8) { fh.write(d) }
            try? fh.close()
        } else {
            try? entry.write(toFile: path, atomically: true, encoding: .utf8)
        }
    }

    private func extractTextFromOpenAIResponse(_ data: Data) throws -> String {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            if let raw = String(data: data, encoding: .utf8), !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return raw
            }
            throw LLMClientError.unparseableResponse("Empty response body")
        }

        // Standard OpenAI / DeepSeek / oMLX / OpenRouter choices[]
        if let choices = json["choices"] as? [[String: Any]], let first = choices.first {
            if let message = first["message"] as? [String: Any] {
                // 1) String content
                if let content = message["content"] as? String, !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    return content
                }
                // 2) Array-of-parts content (Responses / multimodal gateways)
                if let parts = message["content"] as? [[String: Any]] {
                    let joined = parts.compactMap { $0["text"] as? String }.joined(separator: "\n")
                    if !joined.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        return joined
                    }
                }
                // 3) Tool call arguments fallback
                if let toolCalls = message["tool_calls"] as? [[String: Any]],
                   let fn = toolCalls.first?["function"] as? [String: Any],
                   let args = fn["arguments"] as? String, !args.isEmpty {
                    return args
                }
                // 4) Reasoning content fallback (DeepSeek / Qwen thinking models)
                if let reasoning = (message["reasoning_content"] as? String) ?? (message["reasoning"] as? String),
                   !reasoning.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    return reasoning
                }
            }
            // Legacy text completion format
            if let text = first["text"] as? String, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return text
            }
        }

        // Native Ollama /api/chat or /api/generate fallback
        if let msg = json["message"] as? [String: Any], let content = msg["content"] as? String, !content.isEmpty {
            return content
        }
        if let responseStr = json["response"] as? String, !responseStr.isEmpty {
            return responseStr
        }

        throw LLMClientError.unparseableResponse(String(data: data, encoding: .utf8) ?? "")
    }

    // MARK: - Anthropic Messages Provider

    private func callAnthropic(
        systemPrompt: String,
        userPrompt: String,
        jpegBase64: String?,
        settings: AppSettings
    ) async throws -> String {
        let base = settings.baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !base.isEmpty else { throw LLMClientError.missingEndpoint }
        let normalized = base.hasSuffix("/") ? String(base.dropLast()) : base
        let endpoint = normalized.hasSuffix("/messages") ? normalized : "\(normalized)/messages"
        guard let url = URL(string: endpoint) else { throw LLMClientError.invalidURL(endpoint) }

        var blocks: [[String: Any]] = [["type": "text", "text": userPrompt]]
        if let b64 = jpegBase64 {
            blocks.append([
                "type": "image",
                "source": ["type": "base64", "media_type": "image/jpeg", "data": b64]
            ])
        }

        let payload: [String: Any] = [
            "model": settings.modelName,
            "max_tokens": settings.inferenceSpeed.maxTokens,
            "system": systemPrompt,
            "messages": [["role": "user", "content": blocks]]
        ]

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        let token = Self.normalizedToken(settings.apiKey)
        if !token.isEmpty {
            req.setValue(token, forHTTPHeaderField: "x-api-key")
        }
        req.httpBody = try JSONSerialization.data(withJSONObject: payload)

        let (data, resp) = try await session.data(for: req)
        if let http = resp as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw LLMClientError.httpError(http.statusCode, String(data: data, encoding: .utf8) ?? "")
        }

        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let content = json["content"] as? [[String: Any]] else {
            throw LLMClientError.unparseableResponse(String(data: data, encoding: .utf8) ?? "")
        }
        let textBlocks = content.compactMap { block -> String? in
            if (block["type"] as? String) == "thinking" { return nil }
            return block["text"] as? String
        }
        let joined = textBlocks.joined(separator: "\n")
        if !joined.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return joined
        }
        throw LLMClientError.unparseableResponse(String(data: data, encoding: .utf8) ?? "")
    }

    // MARK: - Google Gemini Provider

    private func callGemini(
        systemPrompt: String,
        userPrompt: String,
        jpegBase64: String?,
        settings: AppSettings
    ) async throws -> String {
        let base = settings.baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !base.isEmpty else { throw LLMClientError.missingEndpoint }
        let normalized = base.hasSuffix("/") ? String(base.dropLast()) : base
        let token = Self.normalizedToken(settings.apiKey)
        let endpoint = "\(normalized)/models/\(settings.modelName):generateContent?key=\(token)"
        guard let url = URL(string: endpoint) else { throw LLMClientError.invalidURL(endpoint) }

        var parts: [[String: Any]] = [["text": "\(systemPrompt)\n\n\(userPrompt)"]]
        if let b64 = jpegBase64 {
            parts.append(["inline_data": ["mime_type": "image/jpeg", "data": b64]])
        }

        let payload: [String: Any] = [
            "contents": [["parts": parts]],
            "generationConfig": [
                "temperature": 0.1,
                "maxOutputTokens": settings.inferenceSpeed.maxTokens,
                "responseMimeType": "application/json"
            ]
        ]

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: payload)

        let (data, resp) = try await session.data(for: req)
        if let http = resp as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw LLMClientError.httpError(http.statusCode, String(data: data, encoding: .utf8) ?? "")
        }

        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let candidates = json["candidates"] as? [[String: Any]],
              let content = candidates.first?["content"] as? [String: Any],
              let respParts = content["parts"] as? [[String: Any]] else {
            throw LLMClientError.unparseableResponse(String(data: data, encoding: .utf8) ?? "")
        }
        let nonThoughtTexts = respParts.compactMap { part -> String? in
            if (part["thought"] as? Bool) == true { return nil }
            return part["text"] as? String
        }
        let joined = nonThoughtTexts.joined(separator: "\n")
        if !joined.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return joined
        }
        throw LLMClientError.unparseableResponse(String(data: data, encoding: .utf8) ?? "")
    }

    // MARK: - 5-Stage Hardened JSON Action Parser

    func parseActionJSON(from raw: String) throws -> AgentAction {
        // Stage 1: Clean reasoning tags, markdown fences, smart quotes, trailing commas
        var cleaned = raw
        while let start = cleaned.range(of: "<think>"), let end = cleaned.range(of: "</think>", range: start.upperBound..<cleaned.endIndex) {
            cleaned.removeSubrange(start.lowerBound..<end.upperBound)
        }
        // If there's an unclosed <think> tag followed by a JSON object, keep from the first `{`
        if cleaned.contains("<think>"), let braceIdx = cleaned.firstIndex(of: "{") {
            cleaned = String(cleaned[braceIdx...])
        }

        cleaned = cleaned
            .replacingOccurrences(of: "```json", with: "")
            .replacingOccurrences(of: "```JSON", with: "")
            .replacingOccurrences(of: "```", with: "")
            .replacingOccurrences(of: "\u{201C}", with: "\"")
            .replacingOccurrences(of: "\u{201D}", with: "\"")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        // Handle double-encoded JSON string: "{\"action\": ...}"
        if cleaned.hasPrefix("\"{") && cleaned.hasSuffix("}\"") {
            if let data = cleaned.data(using: .utf8),
               let unwrapped = try? JSONDecoder().decode(String.self, from: data) {
                cleaned = unwrapped
            }
        }

        // Remove trailing commas before } or ]
        cleaned = cleaned.replacingOccurrences(of: ",\\s*([}\\]])", with: "$1", options: .regularExpression)

        // Stage 2: Balanced JSON object extraction (supports single object or array of objects)
        let candidates = extractBalancedJSONObjects(from: cleaned)
        for candidate in candidates.reversed() {
            if let decoded = decodeAction(candidate) {
                return decoded
            }
        }

        // Stage 3: Truncated JSON auto-repair (handles mid-string / mid-object cutoffs from thinking models)
        if let firstBrace = cleaned.firstIndex(of: "{") {
            let fragment = String(cleaned[firstBrace...])
            if let repaired = repairTruncatedJSON(fragment),
               let decoded = decodeAction(repaired) {
                return decoded
            }
        }

        // Stage 4: Regex field-by-field salvage for malformed JSON with an "action" field
        if let salvaged = salvageActionByRegex(from: cleaned) {
            return salvaged
        }

        // Stage 5: Graceful plain-text fallback (never crash if a model replies in prose or truncated reasoning)
        let plain = cleaned
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !plain.isEmpty {
            let preview = plain.replacingOccurrences(of: "\\{.*$", with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !preview.isEmpty {
                return AgentAction(
                    action: .done,
                    reason: "Model reply",
                    say: String(preview.prefix(240))
                )
            }
        }

        let oneLine = (cleaned.isEmpty ? raw : cleaned)
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        throw LLMClientError.unparseableResponse(oneLine.isEmpty ? "(empty model response)" : oneLine)
    }

    private func decodeAction(_ jsonString: String) -> AgentAction? {
        guard let data = jsonString.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(AgentAction.self, from: data)
    }

    /// Repairs a JSON object truncated mid-string, mid-key, or mid-array by closing open quotes, brackets, and braces.
    private func repairTruncatedJSON(_ fragment: String) -> String? {
        var result = fragment.trimmingCharacters(in: .whitespacesAndNewlines)
        guard result.hasPrefix("{") else { return nil }

        var inString = false
        var escaped = false
        var stack: [Character] = []

        for ch in result {
            if inString {
                if escaped {
                    escaped = false
                } else if ch == "\\" {
                    escaped = true
                } else if ch == "\"" {
                    inString = false
                }
            } else {
                if ch == "\"" {
                    inString = true
                } else if ch == "{" {
                    stack.append("}")
                } else if ch == "[" {
                    stack.append("]")
                } else if ch == "}" || ch == "]" {
                    if stack.last == ch { _ = stack.popLast() }
                }
            }
        }

        if escaped {
            result.removeLast()
        }
        if inString {
            result.append("\"")
        }

        // Strip dangling comma or colon at the end (e.g. `,"reason":` or `,"x":`)
        result = result.replacingOccurrences(of: ",\\s*\"[^\"]*\"\\s*:\\s*$", with: "", options: .regularExpression)
        result = result.replacingOccurrences(of: "[,:]\\s*$", with: "", options: .regularExpression)

        // Close any open arrays/objects in LIFO order
        for closer in stack.reversed() {
            result.append(closer)
        }
        // Final trailing-comma cleanup
        result = result.replacingOccurrences(of: ",\\s*([}\\]])", with: "$1", options: .regularExpression)
        return result
    }

    /// Last-resort regex extractor when JSON syntax is broken but key fields are readable.
    private func salvageActionByRegex(from text: String) -> AgentAction? {
        func matchString(_ key: String) -> String? {
            let pattern = "\"\(key)\"\\s*:\\s*\"([^\"]*)\""
            guard let regex = try? NSRegularExpression(pattern: pattern),
                  let m = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
                  let r = Range(m.range(at: 1), in: text) else { return nil }
            return String(text[r])
        }

        func matchNumber(_ key: String) -> Double? {
            let pattern = "\"\(key)\"\\s*:\\s*(-?[0-9]+(?:\\.[0-9]+)?)"
            guard let regex = try? NSRegularExpression(pattern: pattern),
                  let m = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
                  let r = Range(m.range(at: 1), in: text) else { return nil }
            return Double(text[r])
        }

        func matchKeysArray() -> [String]? {
            let pattern = "\"keys\"\\s*:\\s*\\[([^\\]]*)\\]"
            guard let regex = try? NSRegularExpression(pattern: pattern),
                  let m = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
                  let r = Range(m.range(at: 1), in: text) else { return nil }
            let inner = String(text[r])
            let items = inner.split(separator: ",").map {
                $0.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\"'")))
            }.filter { !$0.isEmpty }
            return items.isEmpty ? nil : items
        }

        guard let rawAction = matchString("action")?.lowercased(),
              let actionType = ActionType(rawValue: rawAction) else {
            return nil
        }

        return AgentAction(
            action: actionType,
            elementId: matchNumber("element_id").map { Int($0) },
            x: matchNumber("x"),
            y: matchNumber("y"),
            text: matchString("text"),
            keys: matchKeysArray(),
            deltaY: matchNumber("delta_y").map { Int($0) },
            appName: matchString("app_name"),
            reason: matchString("reason") ?? rawAction,
            risky: text.contains("\"risky\":true") || text.contains("\"risky\": true"),
            say: matchString("say")
        )
    }

    private func extractBalancedJSONObjects(from text: String) -> [String] {
        var results: [String] = []
        var depth = 0
        var inString = false
        var escaped = false
        var startIdx: String.Index? = nil

        var idx = text.startIndex
        while idx < text.endIndex {
            let ch = text[idx]
            if inString {
                if escaped {
                    escaped = false
                } else if ch == "\\" {
                    escaped = true
                } else if ch == "\"" {
                    inString = false
                }
            } else {
                if ch == "\"" {
                    inString = true
                } else if ch == "{" {
                    if depth == 0 { startIdx = idx }
                    depth += 1
                } else if ch == "}" {
                    if depth > 0 {
                        depth -= 1
                        if depth == 0, let s = startIdx {
                            results.append(String(text[s...idx]))
                            startIdx = nil
                        }
                    }
                }
            }
            idx = text.index(after: idx)
        }
        return results
    }

    // MARK: - Freefall-Style Line-by-Line Streaming Commands (SSE)

    func streamActions(
        goal: String,
        intentHint: String = "",
        mode: AgentMode,
        snapshot: ScreenSnapshot,
        history: [String],
        recentTurns: [ConversationTurn] = [],
        steeringNotes: [String],
        stepIndex: Int,
        settings: AppSettings,
        onAction: @escaping (AgentAction) async -> Bool
    ) async throws {
        guard settings.provider == .omlx || settings.provider == .ollama || settings.provider == .lmStudio || settings.provider == .openaiCompatible else {
            let single = try await planNextAction(
                goal: goal, intentHint: intentHint, mode: mode, snapshot: snapshot,
                history: history, recentTurns: recentTurns, steeringNotes: steeringNotes,
                stepIndex: stepIndex, settings: settings
            )
            _ = await onAction(single)
            return
        }

        let base = settings.baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !base.isEmpty else { throw LLMClientError.missingEndpoint }
        let normalized = base.hasSuffix("/") ? String(base.dropLast()) : base
        let endpoint = normalized.hasSuffix("/chat/completions") ? normalized : "\(normalized)/chat/completions"
        guard let url = URL(string: endpoint) else { throw LLMClientError.invalidURL(endpoint) }

        let systemPrompt = """
        You are Direct, a real-time macOS desktop agent in STREAMING COMMAND mode.
        Emit one atomic command per line so each executes as soon as its line finishes.
        Supported line formats:
        - click <x> <y>
        - double_click <x> <y>
        - type <text>
        - press <cmd+t>
        - scroll <-6 or 6>
        - open <AppName>
        - quit <AppName>
        - done <brief summary>
        Or emit one compact JSON action object per line. No markdown fences or commentary.
        """
        let userPrompt = buildUserPrompt(
            goal: goal, intentHint: intentHint, snapshot: snapshot, history: history,
            recentTurns: recentTurns, steeringNotes: steeringNotes, stepIndex: stepIndex
        )

        var userContent: Any = userPrompt
        if settings.sendScreenshots, let b64 = snapshot.jpegBase64 {
            userContent = [
                ["type": "text", "text": userPrompt],
                ["type": "image_url", "image_url": ["url": "data:image/jpeg;base64,\(b64)"]]
            ]
        }

        let payload: [String: Any] = [
            "model": settings.modelName,
            "temperature": 0.1,
            "max_tokens": settings.inferenceSpeed.maxTokens,
            "stream": true,
            "messages": [
                ["role": "system", "content": systemPrompt],
                ["role": "user", "content": userContent]
            ]
        ]

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let token = Self.normalizedToken(settings.apiKey)
        if !token.isEmpty {
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        req.httpBody = try JSONSerialization.data(withJSONObject: payload)

        let (bytes, resp) = try await session.bytes(for: req)
        if let http = resp as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw LLMClientError.httpError(http.statusCode, "Streaming endpoint error")
        }

        var lineBuffer = ""
        var emittedAny = false

        for try await sseLine in bytes.lines {
            if Task.isCancelled { return }
            let trimmed = sseLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.hasPrefix("data:") else { continue }
            let jsonPart = String(trimmed.dropFirst(5)).trimmingCharacters(in: .whitespaces)
            if jsonPart == "[DONE]" { break }
            guard let data = jsonPart.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let choices = obj["choices"] as? [[String: Any]],
                  let delta = choices.first?["delta"] as? [String: Any],
                  let content = delta["content"] as? String else { continue }

            lineBuffer.append(content)
            while let nl = lineBuffer.firstIndex(of: "\n") {
                let completedLine = String(lineBuffer[..<nl]).trimmingCharacters(in: .whitespacesAndNewlines)
                lineBuffer = String(lineBuffer[lineBuffer.index(after: nl)...])
                if let action = parseStreamedCommandLine(completedLine) {
                    emittedAny = true
                    let shouldContinue = await onAction(action)
                    if !shouldContinue { return }
                }
            }
        }

        let remainder = lineBuffer.trimmingCharacters(in: .whitespacesAndNewlines)
        if !remainder.isEmpty, let action = parseStreamedCommandLine(remainder) {
            emittedAny = true
            _ = await onAction(action)
        }

        if !emittedAny {
            let fallback = try await planNextAction(
                goal: goal, intentHint: intentHint, mode: mode, snapshot: snapshot,
                history: history, recentTurns: recentTurns, steeringNotes: steeringNotes,
                stepIndex: stepIndex, settings: settings
            )
            _ = await onAction(fallback)
        }
    }

    func parseStreamedCommandLine(_ rawLine: String) -> AgentAction? {
        let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !line.isEmpty, !line.hasPrefix("```"), !line.hasPrefix("<think>") else { return nil }
        if line.hasPrefix("{") {
            return decodeAction(line)
        }
        let parts = line.split(separator: " ", maxSplits: 2).map(String.init)
        guard let verb = parts.first?.lowercased() else { return nil }
        switch verb {
        case "click", "double_click", "right_click":
            let coords = line.split(separator: " ").compactMap { Double($0) }
            guard coords.count >= 2 else { return nil }
            let act: ActionType = verb == "double_click" ? .doubleClick : (verb == "right_click" ? .rightClick : .click)
            return AgentAction(action: act, x: coords[0], y: coords[1], reason: "Streamed \(verb)")
        case "press":
            guard parts.count >= 2 else { return nil }
            let keys = parts[1].split(separator: "+").map { String($0).lowercased() }
            return AgentAction(action: .keyCombo, keys: keys, reason: "Streamed press \(parts[1])")
        case "type":
            let rest = String(line.dropFirst(4)).trimmingCharacters(in: .whitespaces)
            guard !rest.isEmpty else { return nil }
            let unquoted = (rest.hasPrefix("\"") && rest.hasSuffix("\"") && rest.count >= 2) ? String(rest.dropFirst().dropLast()) : rest
            return AgentAction(action: .type, text: unquoted, reason: "Streamed type")
        case "scroll":
            let delta = parts.count >= 2 ? (Int(parts[1]) ?? -6) : -6
            return AgentAction(action: .scroll, deltaY: delta, reason: "Streamed scroll")
        case "open":
            let app = String(line.dropFirst(4)).trimmingCharacters(in: .whitespaces)
            guard !app.isEmpty else { return nil }
            return AgentAction(action: .openApp, appName: app, reason: "Streamed open \(app)")
        case "quit":
            let app = String(line.dropFirst(4)).trimmingCharacters(in: .whitespaces)
            guard !app.isEmpty else { return nil }
            return AgentAction(action: .quitApp, appName: app, reason: "Streamed quit \(app)")
        case "done":
            let summary = String(line.dropFirst(4)).trimmingCharacters(in: .whitespaces)
            return AgentAction(action: .done, reason: "Done", say: summary.isEmpty ? "Completed." : summary)
        default:
            return nil
        }
    }
}
