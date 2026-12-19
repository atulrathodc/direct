import Foundation
import ApplicationServices
import CoreGraphics

/// Handles Freefall-style CLI subcommands (`Direct mcp`, `Direct doctor`, `Direct replay`, `Direct bench`)
/// when the Direct binary is invoked from Terminal or an AI coding agent (Claude Code, Codex, Cursor).
enum DirectCLIAndMCP {
    static func handleIfCLI(arguments: [String]) -> Bool {
        guard arguments.count >= 2 else { return false }
        let cmd = arguments[1].lowercased()
        switch cmd {
        case "mcp", "--mcp":
            runMCPServer()
            return true
        case "doctor", "--doctor":
            runDoctor()
            return true
        case "replay", "--replay":
            runReplay()
            return true
        case "bench", "--bench":
            runBench()
            return true
        case "help", "--help", "-h":
            print("""
            Direct — Native macOS Voice & Screen Agent
            Usage:
              Direct              Launch menu-bar macOS app
              Direct mcp          Run MCP JSON-RPC 2.0 stdio server (for Claude Code, Codex, Cursor)
              Direct doctor       Check macOS permissions & local Direct API health
              Direct replay       Print Six Clocks latency table from ~/.direct/telemetry.jsonl
              Direct bench        Measure live screen capture & local API latency
            """)
            return true
        default:
            return false
        }
    }

    // MARK: - Loopback Helper

    private static func loopbackURL(port: UInt16, path: String) -> URL? {
        var comps = URLComponents()
        comps.scheme = "http"
        comps.host = "127.0.0.1"
        comps.port = Int(port)
        comps.path = path
        return comps.url
    }

    private static func syncHTTP(method: String, path: String, body: [String: Any]? = nil) -> (Int, String) {
        let settings = AppSettings.load()
        guard let url = loopbackURL(port: settings.localAPIPort, path: path) else {
            return (0, "{\"error\":\"Invalid loopback URL\"}")
        }
        var req = URLRequest(url: url, timeoutInterval: 10)
        req.httpMethod = method
        if let body = body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        }
        let sem = DispatchSemaphore(value: 0)
        var status = 0
        var respBody = "{\"error\":\"Direct app is not running or Local API is disabled\"}"
        URLSession.shared.dataTask(with: req) { data, resp, _ in
            status = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if let d = data, let s = String(data: d, encoding: .utf8), !s.isEmpty {
                respBody = s
            }
            sem.signal()
        }.resume()
        _ = sem.wait(timeout: .now() + 10)
        return (status, respBody)
    }

    // MARK: - Direct doctor / replay / bench

    private static func runDoctor() {
        let settings = AppSettings.load()
        let (code, health) = syncHTTP(method: "GET", path: "/health")
        var axStatus = AXIsProcessTrusted() ? "OK (CLI process)" : "MISSING (CLI process — check Direct.app)"
        var screenStatus = CGPreflightScreenCaptureAccess() ? "OK (CLI process)" : "MISSING (CLI process — check Direct.app)"

        if code == 200 {
            let (sCode, sBody) = syncHTTP(method: "GET", path: "/status")
            if sCode == 200,
               let data = sBody.data(using: .utf8),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                if let appAX = obj["has_accessibility"] as? Bool {
                    axStatus = appAX ? "OK (Direct.app)" : "MISSING (Direct.app)"
                }
                if let appScreen = obj["has_screen_recording"] as? Bool {
                    screenStatus = appScreen ? "OK (Direct.app)" : "MISSING (Direct.app)"
                }
            }
        }

        print("Direct Doctor")
        print("  Device Control / Accessibility : \(axStatus)")
        print("  Screen Recording               : \(screenStatus)")
        print("  Provider / Model               : \(settings.provider.rawValue) / \(settings.modelName)")
        print("  Speech Backend / Locale        : \(settings.sttBackend.rawValue) / \(settings.speechLocaleIdentifier)")
        print("  Excluded Apps from Capture     : \(settings.excludedBundleIDs.isEmpty ? "(none)" : settings.excludedBundleIDs.joined(separator: ", "))")
        print("  Local API (127.0.0.1:\(settings.localAPIPort))    : \(code == 200 ? "ONLINE (\(health.trimmingCharacters(in: .whitespacesAndNewlines)))" : "OFFLINE (launch Direct.app)")")
    }

    private static func runReplay() {
        let records = SixClocksTelemetry.loadPersistedRecords(limit: 40)
        print(SixClocksTelemetry.formatReplayTable(records))
    }

    private static func runBench() {
        let t0 = Date()
        let (code, _) = syncHTTP(method: "GET", path: "/health")
        let apiMs = Int(Date().timeIntervalSince(t0) * 1000)

        let t1 = Date()
        let (obsCode, obsBody) = syncHTTP(method: "GET", path: "/observe")
        let obsMs = Int(Date().timeIntervalSince(t1) * 1000)

        print("Direct Bench")
        print("  Loopback API /health : \(code == 200 ? "\(apiMs)ms" : "offline")")
        print("  Screen /observe      : \(obsCode == 200 ? "\(obsMs)ms (\(obsBody.utf8.count) bytes)" : "offline")")
    }

    // MARK: - MCP (Model Context Protocol) JSON-RPC 2.0 Stdio Server

    private static func runMCPServer() {
        while let line = readLine(strippingNewline: true) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty,
                  let data = trimmed.data(using: .utf8),
                  let req = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                continue
            }

            let id = req["id"]
            let method = (req["method"] as? String) ?? ""
            let params = (req["params"] as? [String: Any]) ?? [:]

            switch method {
            case "initialize":
                sendJSONRPC(id: id, result: [
                    "protocolVersion": "2024-11-05",
                    "capabilities": ["tools": [:]],
                    "serverInfo": ["name": "direct-mcp", "version": "1.0.0"]
                ])

            case "notifications/initialized":
                continue

            case "tools/list":
                sendJSONRPC(id: id, result: [
                    "tools": [
                        [
                            "name": "direct_observe",
                            "description": "Observe the current macOS screen: visible windows, Retina OCR text with coordinates, and redacted Accessibility UI elements.",
                            "inputSchema": ["type": "object", "properties": [:]]
                        ],
                        [
                            "name": "direct_run_task",
                            "description": "Start or steer a natural-language desktop task in Direct through the same safety gate and confirmation rules.",
                            "inputSchema": [
                                "type": "object",
                                "properties": [
                                    "text": ["type": "string", "description": "Natural-language task instruction"],
                                    "mode": ["type": "string", "description": "Optional mode: Dry-run, Background, Drive, or Guide"]
                                ],
                                "required": ["text"]
                            ]
                        ],
                        [
                            "name": "direct_act",
                            "description": "Execute a single instant desktop command (e.g. 'open Safari', 'scroll down', 'press cmd+t', 'type hello') through Direct's safety gate.",
                            "inputSchema": [
                                "type": "object",
                                "properties": [
                                    "command": ["type": "string", "description": "Instant command text"]
                                ],
                                "required": ["command"]
                            ]
                        ],
                        [
                            "name": "direct_stop",
                            "description": "Immediately stop any active Direct task and release all held keys.",
                            "inputSchema": ["type": "object", "properties": [:]]
                        ],
                        [
                            "name": "direct_status",
                            "description": "Get Direct's current status, active mode, model, and recent Six Clocks telemetry.",
                            "inputSchema": ["type": "object", "properties": [:]]
                        ]
                    ]
                ])

            case "tools/call":
                let name = (params["name"] as? String) ?? ""
                let args = (params["arguments"] as? [String: Any]) ?? [:]
                let (_, output) = dispatchMCPTool(name: name, args: args)
                sendJSONRPC(id: id, result: [
                    "content": [["type": "text", "text": output]]
                ])

            default:
                if id != nil {
                    sendJSONRPCError(id: id, code: -32601, message: "Method not found: \(method)")
                }
            }
        }
    }

    private static func dispatchMCPTool(name: String, args: [String: Any]) -> (Int, String) {
        switch name {
        case "direct_observe":
            return syncHTTP(method: "GET", path: "/observe")
        case "direct_status":
            return syncHTTP(method: "GET", path: "/status")
        case "direct_stop":
            return syncHTTP(method: "POST", path: "/stop", body: [:])
        case "direct_run_task":
            let text = (args["text"] as? String) ?? ""
            var payload: [String: Any] = ["text": text]
            if let mode = args["mode"] as? String { payload["mode"] = mode }
            return syncHTTP(method: "POST", path: "/tasks", body: payload)
        case "direct_act":
            let command = (args["command"] as? String) ?? ""
            return syncHTTP(method: "POST", path: "/act", body: ["command": command])
        default:
            return (404, "{\"error\":\"Unknown MCP tool: \(name)\"}")
        }
    }

    private static func sendJSONRPC(id: Any?, result: [String: Any]) {
        var payload: [String: Any] = ["jsonrpc": "2.0", "result": result]
        if let id = id { payload["id"] = id }
        if let data = try? JSONSerialization.data(withJSONObject: payload),
           let str = String(data: data, encoding: .utf8) {
            print(str)
            fflush(stdout)
        }
    }

    private static func sendJSONRPCError(id: Any?, code: Int, message: String) {
        var payload: [String: Any] = ["jsonrpc": "2.0", "error": ["code": code, "message": message]]
        if let id = id { payload["id"] = id }
        if let data = try? JSONSerialization.data(withJSONObject: payload),
           let str = String(data: data, encoding: .utf8) {
            print(str)
            fflush(stdout)
        }
    }
}
