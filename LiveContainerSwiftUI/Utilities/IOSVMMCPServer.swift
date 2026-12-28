import Combine
import Foundation
import Network
import Security
import UIKit

private let iosvmMCPUploadDirectory = "iOSVM/MCP/Uploads"

/// In-app Streamable HTTP MCP endpoint.
///
/// The server is intentionally self-contained: iAppVM keeps running in the
/// foreground, exposes a loopback / LAN JSON-RPC endpoint and reuses the app's
/// existing services through `IOSVMMCPTools`.
@MainActor
final class IOSVMMCPServer: ObservableObject {
    static let shared = IOSVMMCPServer()

    static let defaultPort: UInt16 = 8765
    static let enabledDefaultsKey = "IOSVMMCPServerEnabled"
    static let portDefaultsKey = "IOSVMMCPServerPort"
    static let tokenService = "com.kapp.iOSVMHostRenewal.mcp"
    static let tokenAccount = "mcp-server-token-v1"
    static let maximumJSONBody = 16 * 1024 * 1024
    static let maximumBufferedRequest = maximumJSONBody + 128 * 1024

    @Published private(set) var isRunning = false
    @Published private(set) var port: UInt16 = IOSVMMCPServer.defaultPort
    @Published private(set) var status = "未启动"
    @Published private(set) var requestCount = 0
    @Published private(set) var lastRequest = ""
    @Published private(set) var token: String
    @Published private(set) var lastError: String?
    @Published private(set) var lanAddresses: [String] = []

    @Published var enabled: Bool {
        didSet {
            guard oldValue != enabled else { return }
            UserDefaults.standard.set(enabled, forKey: Self.enabledDefaultsKey)
            if enabled { start() } else { stop() }
        }
    }

    private struct ExportEntry {
        let url: URL
        let filename: String
        let expiresAt: Date
    }

    nonisolated private let queue = DispatchQueue(label: "com.kapp.iosvm.mcp.server")
    private var listener: NWListener?
    private var exports: [String: ExportEntry] = [:]
    private let exportDirectory: URL
    private let pathMonitor = NWPathMonitor()

    private init() {
        let savedPort = UInt16(UserDefaults.standard.integer(forKey: Self.portDefaultsKey))
        self.port = savedPort >= 1024 ? savedPort : Self.defaultPort
        self.enabled = UserDefaults.standard.bool(forKey: Self.enabledDefaultsKey)
        self.token = Self.loadOrCreateToken()
        self.exportDirectory = LCPath.docPath.appendingPathComponent("iOSVM/MCP/Exports", isDirectory: true)
        try? FileManager.default.createDirectory(at: exportDirectory, withIntermediateDirectories: true)
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: exportDirectory.path)
        self.lanAddresses = Self.localIPv4Addresses()
        pathMonitor.pathUpdateHandler = { [weak self] _ in
            Task { @MainActor [weak self] in self?.refreshAddresses() }
        }
        pathMonitor.start(queue: queue)
    }

    // MARK: - Lifecycle

    func startIfEnabled() {
        guard enabled, !isRunning else { return }
        start()
    }

    func start() {
        guard listener == nil else { return }
        guard let endpointPort = NWEndpoint.Port(rawValue: port) else {
            lastError = "端口无效：\(port)"
            status = "启动失败"
            return
        }
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        do {
            let created = try NWListener(using: parameters, on: endpointPort)
            listener = created
            let serviceName = "iAppVM-" + String(UIDevice.current.name.prefix(40))
            created.service = NWListener.Service(name: serviceName, type: "_iappvm-mcp._tcp")
            created.newConnectionHandler = { [weak self] connection in
                self?.accept(connection)
            }
            created.stateUpdateHandler = { [weak self] state in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    switch state {
                    case .ready:
                        self.isRunning = true
                        self.lastError = nil
                        self.status = "运行中"
                    case .failed(let error):
                        self.isRunning = false
                        self.lastError = error.localizedDescription
                        self.status = "启动失败：\(error.localizedDescription)"
                        self.listener = nil
                    case .cancelled:
                        self.isRunning = false
                        if self.lastError == nil { self.status = "已停止" }
                    default:
                        break
                    }
                }
            }
            created.start(queue: queue)
            status = "正在启动…"
            #if IOSVM_TESTING
            NSLog("[iOSVM MCP] starting on port %u token=%@", port, token)
            #endif
        } catch {
            listener = nil
            isRunning = false
            lastError = error.localizedDescription
            status = "启动失败：\(error.localizedDescription)"
        }
    }

    func stop() {
        listener?.cancel()
        listener = nil
        isRunning = false
        status = "已停止"
    }

    func applyPort(_ raw: String) throws {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let value = UInt16(trimmed), value >= 1024 else {
            throw IOSVMAppleError("端口需要是 1024–65535 之间的数字。")
        }
        let wasEnabled = enabled
        if isRunning { stop() }
        port = value
        UserDefaults.standard.set(Int(value), forKey: Self.portDefaultsKey)
        if wasEnabled { start() }
    }

    func rotateToken() {
        let fresh = Self.makeToken()
        try? IOSVMHostRenewal.saveKeychain(Data(fresh.utf8), account: Self.tokenAccount, service: Self.tokenService)
        token = fresh
    }

    func copyableEndpoints() -> [String] {
        var result = ["http://127.0.0.1:\(port)/mcp"]
        for address in lanAddresses where !result.contains("http://\(address):\(port)/mcp") {
            result.append("http://\(address):\(port)/mcp")
        }
        return result
    }

    var usbEndpoint: String { "http://127.0.0.1:\(port)/mcp" }

    var lanEndpoints: [String] {
        lanAddresses.map { "http://\($0):\(port)/mcp" }
    }

    func refreshAddresses() {
        let current = Self.localIPv4Addresses()
        if current != lanAddresses { lanAddresses = current }
    }

    // MARK: - Token and addresses

    private static func loadOrCreateToken() -> String {
        if let data = IOSVMHostRenewal.readKeychain(account: tokenAccount, service: tokenService),
           let value = String(data: data, encoding: .utf8), !value.isEmpty {
            return value
        }
        let fresh = makeToken()
        try? IOSVMHostRenewal.saveKeychain(Data(fresh.utf8), account: tokenAccount, service: tokenService)
        return fresh
    }

    private static func makeToken() -> String {
        var bytes = [UInt8](repeating: 0, count: 24)
        if SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) != errSecSuccess {
            return UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    private static func localIPv4Addresses() -> [String] {
        var addresses: [String] = []
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return addresses }
        defer { freeifaddrs(ifaddr) }
        var pointer: UnsafeMutablePointer<ifaddrs>? = first
        while let current = pointer {
            defer { pointer = current.pointee.ifa_next }
            let flags = Int32(current.pointee.ifa_flags)
            guard (flags & IFF_UP) != 0, (flags & IFF_LOOPBACK) == 0,
                  let addr = current.pointee.ifa_addr,
                  addr.pointee.sa_family == UInt8(AF_INET) else { continue }
            var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let length = socklen_t(addr.pointee.sa_len)
            if getnameinfo(addr, length, &hostname, socklen_t(hostname.count), nil, 0, NI_NUMERICHOST) == 0 {
                let value = String(cString: hostname)
                if !value.isEmpty, !addresses.contains(value) { addresses.append(value) }
            }
        }
        return addresses
    }

    // MARK: - Export files

    func registerExport(fileURL: URL, filename: String) throws -> [String: Any] {
        let safeName = filename.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: ":", with: "_")
        let token = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let directory = exportDirectory.appendingPathComponent(token, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let destination = directory.appendingPathComponent(safeName)
        do {
            try FileManager.default.moveItem(at: fileURL, to: destination)
        } catch {
            // Some callers produce the export directly inside the export tree.
            if fileURL.standardizedFileURL != destination.standardizedFileURL {
                try FileManager.default.copyItem(at: fileURL, to: destination)
                try? FileManager.default.removeItem(at: fileURL)
            }
        }
        let size = (try? FileManager.default.attributesOfItem(atPath: destination.path)[.size] as? NSNumber)?.int64Value ?? 0
        let digest = (try? Data(contentsOf: destination, options: .mappedIfSafe)).map { IOSVMHostRenewal.sha256($0) } ?? ""
        exports[token] = ExportEntry(url: destination, filename: safeName, expiresAt: Date().addingTimeInterval(3600))
        pruneExports()
        return ["token": token, "filename": safeName, "size": size, "sha256": digest, "downloadPath": "/files/\(token)"]
    }

    private func pruneExports() {
        let now = Date()
        for (token, entry) in exports where entry.expiresAt < now {
            exports.removeValue(forKey: token)
            try? FileManager.default.removeItem(at: entry.url.deletingLastPathComponent())
        }
    }

    // MARK: - Connection / HTTP

    nonisolated private func accept(_ connection: NWConnection) {
        connection.start(queue: queue)
        receive(connection, buffer: Data())
    }

    nonisolated private func receive(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, complete, error in
            guard let self else { return }
            var next = buffer
            if let data { next.append(data) }
            if let headerEnd = next.range(of: Data("\r\n\r\n".utf8)) {
                let headerData = next[..<headerEnd.lowerBound]
                let headerText = String(decoding: headerData, as: UTF8.self)
                let lines = headerText.components(separatedBy: "\r\n")
                guard let requestLine = lines.first else {
                    self.send(.badRequest(), over: connection)
                    return
                }
                let parts = requestLine.split(separator: " ")
                guard parts.count >= 2 else {
                    self.send(.badRequest(), over: connection)
                    return
                }
                var headers: [String: String] = [:]
                for line in lines.dropFirst() {
                    guard let colon = line.firstIndex(of: ":") else { continue }
                    let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                    let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                    headers[name] = value
                }
                let rawTarget = String(parts[1])
                let requestMethod = String(parts[0]).uppercased()
                let targetComponents = URLComponents(string: "http://localhost" + rawTarget)
                let targetPath = targetComponents?.path ?? rawTarget
                if requestMethod == "POST", targetPath == "/upload" {
                    guard Self.authorizedHeaders(headers) else {
                        self.send(IOSVMHTTPResponse(status: 401, reason: "Unauthorized",
                                                    headers: ["Content-Type": "application/json", "WWW-Authenticate": "Bearer"],
                                                    body: Data("{\"error\":\"unauthorized\"}".utf8)), over: connection)
                        return
                    }
                    guard let rawLength = headers["content-length"], let length = Int(rawLength),
                          length > 0, length <= 2 * 1024 * 1024 * 1024 else {
                        self.send(.badRequest("upload requires Content-Length between 1 byte and 2 GiB"), over: connection)
                        return
                    }
                    let requestedName = targetComponents?.queryItems?.first(where: { $0.name == "name" })?.value ?? "upload.ipa"
                    let baseName = URL(fileURLWithPath: requestedName).lastPathComponent
                    var safeName = baseName.replacingOccurrences(of: ":", with: "_")
                        .replacingOccurrences(of: "\0", with: "_")
                    if safeName.isEmpty || safeName == "." || safeName == ".." ||
                        safeName.contains("/") || safeName.contains("\\") { safeName = "upload.ipa" }
                    let filename = String(safeName.prefix(180))
                    let uploads = LCPath.docPath.appendingPathComponent(iosvmMCPUploadDirectory, isDirectory: true)
                    do {
                        try FileManager.default.createDirectory(at: uploads, withIntermediateDirectories: true,
                                                                attributes: [.posixPermissions: 0o700])
                    } catch {
                        self.send(.badRequest("unable to create upload directory"), over: connection)
                        return
                    }
                    let destination = uploads.appendingPathComponent(filename)
                    FileManager.default.createFile(atPath: destination.path, contents: nil,
                                                   attributes: [.posixPermissions: 0o600])
                    guard let handle = try? FileHandle(forWritingTo: destination) else {
                        self.send(.badRequest("unable to open upload destination"), over: connection)
                        return
                    }
                    try? handle.truncate(atOffset: 0)
                    let available = Data(next.subdata(in: headerEnd.upperBound..<next.count).prefix(length))
                    if !available.isEmpty { try? handle.write(contentsOf: available) }
                    let remaining = length - available.count
                    if remaining == 0 {
                        try? handle.close()
                        self.uploadFinished(destination: destination, filename: filename, size: length, connection: connection)
                    } else {
                        self.receiveUpload(connection: connection, handle: handle, remaining: remaining,
                                           received: available.count, destination: destination, filename: filename, size: length)
                    }
                    return
                }
                if headers["transfer-encoding"]?.lowercased().contains("chunked") == true {
                    self.send(.badRequest("chunked request bodies are not supported"), over: connection)
                    return
                }
                let contentLength = Int(headers["content-length"] ?? "0") ?? 0
                guard contentLength >= 0, contentLength <= 16 * 1024 * 1024 else {
                    self.send(.payloadTooLarge(), over: connection)
                    return
                }
                let total = headerEnd.upperBound + contentLength
                if next.count >= total {
                    let body = next.subdata(in: headerEnd.lowerBound..<total)
                    let request = IOSVMHTTPRequest(
                        method: String(parts[0]).uppercased(),
                        path: targetPath,
                        query: targetComponents?.queryItems ?? [],
                        headers: headers,
                        body: body
                    )
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        let response = await self.route(request)
                        self.send(response, over: connection)
                    }
                    return
                }
                if complete || error != nil { connection.cancel(); return }
                self.receive(connection, buffer: next)
                return
            }
            if complete || error != nil || next.count > 128 * 1024 {
                connection.cancel()
                return
            }
            self.receive(connection, buffer: next)
        }
    }

    private static func authorizedHeaders(_ headers: [String: String]) -> Bool {
        let expected: String
        if let data = IOSVMHostRenewal.readKeychain(account: tokenAccount, service: tokenService),
           let value = String(data: data, encoding: .utf8), !value.isEmpty {
            expected = value
        } else {
            return false
        }
        if let auth = headers["authorization"], auth.lowercased().hasPrefix("bearer ") {
            let candidate = String(auth.dropFirst(7)).trimmingCharacters(in: .whitespaces)
            if candidate == expected { return true }
        }
        return headers["x-iappvm-token"] == expected
    }

    nonisolated private func receiveUpload(connection: NWConnection, handle: FileHandle, remaining: Int,
                                            received: Int, destination: URL, filename: String, size: Int) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 262_144) { [weak self] data, _, complete, error in
            guard let self else { return }
            var left = remaining
            var total = received
            if let data, !data.isEmpty {
                let chunk = Data(data.prefix(left))
                do { try handle.write(contentsOf: chunk) } catch {
                    try? handle.close()
                    try? FileManager.default.removeItem(at: destination)
                    self.send(.badRequest("upload write failed"), over: connection)
                    return
                }
                left -= chunk.count
                total += chunk.count
            }
            if left <= 0 {
                try? handle.close()
                self.uploadFinished(destination: destination, filename: filename, size: size, connection: connection)
            } else if complete || error != nil {
                try? handle.close()
                try? FileManager.default.removeItem(at: destination)
                self.send(.badRequest("upload interrupted"), over: connection)
            } else {
                self.receiveUpload(connection: connection, handle: handle, remaining: left,
                                   received: total, destination: destination, filename: filename, size: size)
            }
        }
    }

    nonisolated private func uploadFinished(destination: URL, filename: String, size: Int, connection: NWConnection) {
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
        let payload: [String: Any] = [
            "ok": true,
            "path": iosvmMCPUploadDirectory + "/" + filename,
            "absolutePath": destination.path,
            "size": size
        ]
        let body = (try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])) ?? Data("{}".utf8)
        self.send(IOSVMHTTPResponse(status: 200, reason: "OK",
                                    headers: ["Content-Type": "application/json"], body: body), over: connection)
    }

    nonisolated private func send(_ response: IOSVMHTTPResponse, over connection: NWConnection) {
        var head = "HTTP/1.1 \(response.status) \(response.reason)\r\n"
        var headers = response.headers
        headers["Content-Length"] = "\(response.body.count)"
        headers["Connection"] = "close"
        for (key, value) in headers.sorted(by: { $0.key < $1.key }) {
            head += "\(key): \(value)\r\n"
        }
        head += "\r\n"
        var output = Data(head.utf8)
        output.append(response.body)
        connection.send(content: output, completion: .contentProcessed { _ in connection.cancel() })
    }

    private func route(_ request: IOSVMHTTPRequest) async -> IOSVMHTTPResponse {
        if request.method == "OPTIONS" {
            return IOSVMHTTPResponse(status: 204, reason: "No Content", headers: [
                "Access-Control-Allow-Origin": "*",
                "Access-Control-Allow-Headers": "Authorization, Content-Type, Mcp-Session-Id",
                "Access-Control-Allow-Methods": "POST, GET, DELETE, OPTIONS"
            ], body: Data())
        }
        if request.method == "GET", request.path == "/health" {
            let body = try? JSONSerialization.data(withJSONObject: [
                "ok": true,
                "service": "iappvm-mcp",
                "version": Self.versionString,
                "port": Int(port)
            ], options: [.sortedKeys])
            return IOSVMHTTPResponse(status: 200, reason: "OK", headers: ["Content-Type": "application/json"], body: body ?? Data())
        }
        if request.method == "GET", request.path.hasPrefix("/files/") {
            let key = String(request.path.dropFirst("/files/".count))
            guard let entry = exports[key], entry.expiresAt > Date(),
                  FileManager.default.fileExists(atPath: entry.url.path) else {
                return .notFound()
            }
            let readURL = entry.url
            let data = await Task.detached(priority: .userInitiated) {
                try? Data(contentsOf: readURL, options: .mappedIfSafe)
            }.value
            guard let data else {
                return IOSVMHTTPResponse(status: 500, reason: "Internal Server Error", headers: ["Content-Type": "text/plain"], body: Data("Unable to read export\n".utf8))
            }
            return IOSVMHTTPResponse(status: 200, reason: "OK", headers: [
                "Content-Type": Self.mimeType(entry.url.pathExtension),
                "Content-Disposition": "attachment; filename=\"\(entry.filename)\""
            ], body: data)
        }
        if request.path == "/mcp" {
            if request.method == "DELETE" {
                return IOSVMHTTPResponse(status: 204, reason: "No Content", headers: [:], body: Data())
            }
            if request.method == "GET" {
                return IOSVMHTTPResponse(status: 405, reason: "Method Not Allowed", headers: [
                    "Allow": "POST, DELETE, OPTIONS"
                ], body: Data())
            }
            guard request.method == "POST" else { return .notFound() }
            return await handleMCP(request)
        }
        return .notFound()
    }

    // MARK: - MCP protocol

    private func authorized(_ request: IOSVMHTTPRequest) -> Bool {
        if let auth = request.headers["authorization"], auth.lowercased().hasPrefix("bearer ") {
            let candidate = String(auth.dropFirst(7)).trimmingCharacters(in: .whitespaces)
            if candidate == token { return true }
        }
        return request.headers["x-iappvm-token"] == token
    }

    private func handleMCP(_ request: IOSVMHTTPRequest) async -> IOSVMHTTPResponse {
        guard authorized(request) else {
            return IOSVMHTTPResponse(status: 401, reason: "Unauthorized", headers: [
                "Content-Type": "application/json",
                "WWW-Authenticate": "Bearer"
            ], body: Data("{\"error\":\"unauthorized\"}".utf8))
        }
        guard let payload = try? JSONSerialization.jsonObject(with: request.body) else {
            return rpcResponse(["jsonrpc": "2.0", "id": NSNull(), "error": ["code": -32700, "message": "Parse error"]])
        }
        let messages: [Any]
        if let array = payload as? [Any] {
            messages = array
        } else {
            messages = [payload]
        }
        var responses: [Any] = []
        var sessionId: String?
        let context = IOSVMMCPToolContext(hostHeader: request.headers["host"])
        for message in messages {
            guard let dictionary = message as? [String: Any] else {
                responses.append(["jsonrpc": "2.0", "id": NSNull(), "error": ["code": -32600, "message": "Invalid Request"]])
                continue
            }
            if let response = await handleMCPMessage(dictionary, context: context, sessionId: &sessionId) {
                responses.append(response)
            }
        }
        if responses.isEmpty {
            return IOSVMHTTPResponse(status: 202, reason: "Accepted", headers: sessionId.map { ["Mcp-Session-Id": $0] } ?? [:], body: Data())
        }
        var headers = ["Content-Type": "application/json"]
        if let sessionId { headers["Mcp-Session-Id"] = sessionId }
        let body: Data
        if payload is [Any] {
            body = (try? JSONSerialization.data(withJSONObject: responses, options: [.sortedKeys])) ?? Data("[]".utf8)
        } else {
            body = (try? JSONSerialization.data(withJSONObject: responses[0], options: [.sortedKeys])) ?? Data()
        }
        return IOSVMHTTPResponse(status: 200, reason: "OK", headers: headers, body: body)
    }

    private func handleMCPMessage(_ message: [String: Any], context: IOSVMMCPToolContext,
                                  sessionId: inout String?) async -> [String: Any]? {
        let method = message["method"] as? String ?? ""
        let hasID = message.keys.contains("id")
        let id = message["id"] ?? NSNull()
        if !hasID && (method == "notifications/initialized" || method.hasPrefix("notifications/")) {
            return nil
        }
        requestCount += 1
        lastRequest = method
        var result: Any
        switch method {
        case "initialize":
            let requested = message["params"] as? [String: Any]
            let requestedVersion = requested?["protocolVersion"] as? String ?? "2025-03-26"
            if sessionId == nil { sessionId = UUID().uuidString }
            result = [
                "protocolVersion": requestedVersion,
                "capabilities": [
                    "tools": ["listChanged": false],
                    "resources": ["subscribe": false, "listChanged": false]
                ],
                "serverInfo": ["name": "iappvm", "version": Self.versionString],
                "instructions": "Connect to the running iAppVM test container. Guest sandbox, Guest Keychain, network captures, TLS identities, Frida scripts and app lifecycle are test data and exposed directly. Host Apple ID credentials and pairing keys are intentionally not exposed."
            ]
        case "notifications/initialized":
            return nil
        case "ping":
            result = [:]
        case "tools/list":
            result = ["tools": IOSVMMCPTools.definitions + IOSVMMCPTools.advancedDefinitions]
        case "tools/call":
            let params = message["params"] as? [String: Any] ?? [:]
            let name = params["name"] as? String ?? ""
            let arguments = params["arguments"] as? [String: Any] ?? [:]
            do {
                let value = try await IOSVMMCPTools.call(name: name, arguments: arguments, context: context)
                let safe = Self.jsonSafe(value)
                let text = Self.stringify(safe)
                var toolResult: [String: Any] = [
                    "content": [["type": "text", "text": text]],
                    "isError": false
                ]
                if safe is [String: Any] { toolResult["structuredContent"] = safe }
                result = toolResult
            } catch {
                result = [
                    "content": [["type": "text", "text": error.localizedDescription]],
                    "isError": true
                ]
            }
        case "resources/list":
            result = ["resources": []]
        case "prompts/list":
            result = ["prompts": []]
        default:
            if !hasID { return nil }
            return ["jsonrpc": "2.0", "id": id, "error": ["code": -32601, "message": "Method not found: \(method)"]]
        }
        if !hasID { return nil }
        return ["jsonrpc": "2.0", "id": id, "result": result]
    }

    private func rpcResponse(_ object: [String: Any]) -> IOSVMHTTPResponse {
        let body = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data()
        return IOSVMHTTPResponse(status: 200, reason: "OK", headers: ["Content-Type": "application/json"], body: body)
    }

    // MARK: - JSON helpers

    private static var versionString: String {
        let short = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "3"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? ""
        return build.isEmpty ? short : "\(short) (\(build))"
    }

    private static func stringify(_ value: Any) -> String {
        if let string = value as? String { return string }
        guard JSONSerialization.isValidJSONObject(value),
              let data = try? JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys]),
              let text = String(data: data, encoding: .utf8) else {
            return String(describing: value)
        }
        return text
    }

    private static func jsonSafe(_ value: Any) -> Any {
        if let string = value as? String { return string }
        if let number = value as? NSNumber { return number }
        if let bool = value as? Bool { return bool }
        if let data = value as? Data { return data.base64EncodedString() }
        if let date = value as? Date { return ISO8601DateFormatter().string(from: date) }
        if let url = value as? URL { return url.path }
        if let array = value as? [Any] { return array.map { jsonSafe($0) } }
        if let dictionary = value as? [String: Any] {
            var output: [String: Any] = [:]
            for (key, item) in dictionary { output[key] = jsonSafe(item) }
            return output
        }
        return String(describing: value)
    }

    private static func mimeType(_ extensionName: String) -> String {
        switch extensionName.lowercased() {
        case "zip", "ipa": return "application/zip"
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "json": return "application/json"
        case "txt", "log": return "text/plain; charset=utf-8"
        case "p12": return "application/x-pkcs12"
        default: return "application/octet-stream"
        }
    }
}

struct IOSVMHTTPRequest {
    let method: String
    let path: String
    let query: [URLQueryItem]
    let headers: [String: String]
    let body: Data
}

struct IOSVMHTTPResponse {
    let status: Int
    let reason: String
    let headers: [String: String]
    let body: Data

    static func badRequest(_ message: String = "Bad Request") -> IOSVMHTTPResponse {
        IOSVMHTTPResponse(status: 400, reason: "Bad Request", headers: ["Content-Type": "text/plain"], body: Data((message + "\n").utf8))
    }
    static func notFound() -> IOSVMHTTPResponse {
        IOSVMHTTPResponse(status: 404, reason: "Not Found", headers: ["Content-Type": "text/plain"], body: Data("Not Found\n".utf8))
    }
    static func payloadTooLarge() -> IOSVMHTTPResponse {
        IOSVMHTTPResponse(status: 413, reason: "Payload Too Large", headers: ["Content-Type": "text/plain"], body: Data("Payload Too Large\n".utf8))
    }
}

struct IOSVMMCPToolContext {
    let hostHeader: String?
}
