import Foundation
import Network

/// Lightweight local HTTP/JSON server on 127.0.0.1 so external tools or coding agents
/// can inspect Direct status, read redacted UI elements, or dispatch tasks through the same safety checks.
final class LocalAPIServer {
    private var listener: NWListener?
    private let queue = DispatchQueue(label: "com.direct.localapi")

    var onStatusRequest: (() async -> [String: Any])?
    var onElementsRequest: (() async -> [[String: Any]])?
    var onObserveRequest: (() async -> [String: Any])?
    var onActRequest: ((String) async -> [String: Any])?
    var onTelemetryRequest: (() async -> [[String: Any]])?
    var onStartTaskRequest: ((String, AgentMode?) async -> [String: Any])?
    var onStopRequest: (() async -> [String: Any])?

    func start(port: UInt16) {
        stop()
        guard let nwPort = NWEndpoint.Port(rawValue: port) else { return }
        do {
            let params = NWParameters.tcp
            params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: nwPort)
            let listener = try NWListener(using: params)
            listener.newConnectionHandler = { [weak self] connection in
                self?.handleConnection(connection)
            }
            listener.start(queue: queue)
            self.listener = listener
        } catch {
            // Port may be in use; ignore silently
        }
    }

    func stop() {
        listener?.cancel()
        listener = nil
    }

    private func handleConnection(_ connection: NWConnection) {
        connection.start(queue: queue)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, _, _ in
            guard let self = self, let data = data, let raw = String(data: data, encoding: .utf8) else {
                connection.cancel()
                return
            }
            Task {
                let response = await self.route(rawHTTP: raw)
                connection.send(content: response.data(using: .utf8), completion: .contentProcessed { _ in
                    connection.cancel()
                })
            }
        }
    }

    private func route(rawHTTP: String) async -> String {
        let lines = rawHTTP.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else {
            return jsonResponse(status: 400, body: ["error": "Malformed HTTP request"])
        }
        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2 else {
            return jsonResponse(status: 400, body: ["error": "Invalid request line"])
        }
        let method = String(parts[0])
        let path = String(parts[1])

        let bodyString = rawHTTP.components(separatedBy: "\r\n\r\n").dropFirst().joined(separator: "\r\n\r\n")

        switch (method, path) {
        case ("GET", "/health"):
            return jsonResponse(status: 200, body: ["ok": true, "service": "direct"])

        case ("GET", "/status"):
            let payload = await onStatusRequest?() ?? ["state": "unknown"]
            return jsonResponse(status: 200, body: payload)

        case ("GET", "/screen/elements"):
            let elements = await onElementsRequest?() ?? []
            return jsonResponse(status: 200, body: ["elements": elements])

        case ("GET", "/observe"):
            let payload = await onObserveRequest?() ?? ["error": "Observe unavailable"]
            return jsonResponse(status: 200, body: payload)

        case ("GET", "/telemetry"):
            let records = await onTelemetryRequest?() ?? []
            return jsonResponse(status: 200, body: ["records": records])

        case ("POST", "/act"):
            guard let data = bodyString.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let command = obj["command"] as? String, !command.trimmingCharacters(in: .whitespaces).isEmpty else {
                return jsonResponse(status: 400, body: ["error": "Expected JSON body with non-empty 'command' field"])
            }
            let payload = await onActRequest?(command) ?? ["accepted": false]
            return jsonResponse(status: 200, body: payload)

        case ("POST", "/stop"):
            let payload = await onStopRequest?() ?? ["stopped": true]
            return jsonResponse(status: 200, body: payload)

        case ("POST", "/tasks"):
            guard let data = bodyString.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let text = obj["text"] as? String, !text.trimmingCharacters(in: .whitespaces).isEmpty else {
                return jsonResponse(status: 400, body: ["error": "Expected JSON body with non-empty 'text' field"])
            }
            var mode: AgentMode? = nil
            if let modeStr = obj["mode"] as? String {
                mode = AgentMode.allCases.first { $0.rawValue.lowercased() == modeStr.lowercased() }
            }
            let payload = await onStartTaskRequest?(text, mode) ?? ["accepted": true]
            return jsonResponse(status: 202, body: payload)

        default:
            return jsonResponse(status: 404, body: [
                "error": "Not found",
                "endpoints": ["GET /health", "GET /status", "GET /observe", "GET /screen/elements", "GET /telemetry", "POST /act", "POST /tasks", "POST /stop"]
            ])
        }
    }

    private func jsonResponse(status: Int, body: [String: Any]) -> String {
        let statusText: String
        switch status {
        case 200: statusText = "OK"
        case 202: statusText = "Accepted"
        case 400: statusText = "Bad Request"
        default: statusText = "Not Found"
        }
        let jsonData = (try? JSONSerialization.data(withJSONObject: body, options: [.prettyPrinted])) ?? Data("{}".utf8)
        let jsonStr = String(data: jsonData, encoding: .utf8) ?? "{}"
        return "HTTP/1.1 \(status) \(statusText)\r\nContent-Type: application/json\r\nContent-Length: \(jsonStr.utf8.count)\r\nConnection: close\r\n\r\n\(jsonStr)"
    }
}
