import Foundation
import Security
#if os(iOS)
import UIKit
#endif

struct IOSVMAppleError: LocalizedError {
    let message: String
    let code: Int?

    init(_ message: String, code: Int? = nil) {
        self.message = message
        self.code = code
    }

    var errorDescription: String? {
        guard let code else { return message }
        return "\(message)（\(code)）"
    }

    static func last(_ fallback: String = "未知错误") -> IOSVMAppleError {
        let value = String(cString: sayo_last_error())
        return IOSVMAppleError(value.isEmpty ? fallback : value)
    }
}

enum IOSVMAppleCrypto {
    static func sha256(_ data: Data) -> Data {
        var output = [UInt8](repeating: 0, count: 32)
        data.withUnsafeBytes { sayo_sha256($0.baseAddress, data.count, &output) }
        return Data(output)
    }

    static func hmac(_ key: Data, _ message: Data) -> Data {
        var output = [UInt8](repeating: 0, count: 32)
        key.withUnsafeBytes { keyBytes in
            message.withUnsafeBytes { messageBytes in
                sayo_hmac_sha256(keyBytes.bindMemory(to: UInt8.self).baseAddress, key.count,
                                 messageBytes.bindMemory(to: UInt8.self).baseAddress, message.count, &output)
            }
        }
        return Data(output)
    }

    static func pbkdf2(_ password: Data, salt: Data, iterations: Int) -> Data {
        var output = [UInt8](repeating: 0, count: 32)
        password.withUnsafeBytes { passwordBytes in
            salt.withUnsafeBytes { saltBytes in
                sayo_pbkdf2_sha256(passwordBytes.bindMemory(to: UInt8.self).baseAddress, password.count,
                                   saltBytes.bindMemory(to: UInt8.self).baseAddress, salt.count,
                                   UInt32(iterations), &output, 32)
            }
        }
        return Data(output)
    }

    static func cbcDecrypt(key: Data, iv: Data, _ data: Data) throws -> Data {
        var output = sayo_buf()
        let ivBytes = [UInt8](iv.prefix(16))
        let rc = key.withUnsafeBytes { keyBytes in
            data.withUnsafeBytes { dataBytes in
                sayo_aes_cbc_decrypt(keyBytes.bindMemory(to: UInt8.self).baseAddress, key.count, ivBytes,
                                     dataBytes.bindMemory(to: UInt8.self).baseAddress, data.count, &output)
            }
        }
        defer { sayo_buf_free(&output) }
        guard rc == 0, let pointer = output.data else { throw IOSVMAppleError.last("解密 Apple 会话失败。") }
        return Data(bytes: pointer, count: output.len)
    }

    static func gcmDecrypt(key: Data, _ blob: Data) throws -> Data {
        guard blob.count > 3 + 16 + 16 else { throw IOSVMAppleError("Apple 返回的令牌过短。") }
        let bytes = [UInt8](blob)
        let aad = Array(bytes[0..<3])
        let iv = Array(bytes[3..<19])
        let tag = Array(bytes[(bytes.count - 16)...])
        let ciphertext = Array(bytes[19..<(bytes.count - 16)])
        var output = sayo_buf()
        let rc = key.withUnsafeBytes { keyBytes in
            sayo_aes_gcm_decrypt(keyBytes.bindMemory(to: UInt8.self).baseAddress, key.count, iv, 16,
                                 aad, 3, ciphertext, ciphertext.count, tag, &output)
        }
        defer { sayo_buf_free(&output) }
        guard rc == 0, let pointer = output.data else { throw IOSVMAppleError.last("解密 Xcode 令牌失败。") }
        return Data(bytes: pointer, count: output.len)
    }

    static func random(_ count: Int) -> Data {
        var data = Data(count: count)
        _ = data.withUnsafeMutableBytes { bytes in
            SecRandomCopyBytes(kSecRandomDefault, count, bytes.baseAddress!)
        }
        return data
    }
}

enum IOSVMAppleKeychain {
    private static let service = "com.kapp.iOSVMHostRenewal.apple"

    static func set(_ value: String, for key: String) {
        if let data = value.data(using: .utf8) {
            try? IOSVMHostRenewal.saveKeychain(data, account: key, service: service)
        }
    }

    static func get(_ key: String) -> String? {
        guard let data = IOSVMHostRenewal.readKeychain(account: key, service: service) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func delete(_ key: String) {
        IOSVMHostRenewal.deleteKeychain(account: key, service: service)
    }
}

/// Anisette v3 client copied from SayoSign 1.3.1. Apple rejects anisette data
/// that does not match the client info and user agent reported by the server.
final class IOSVMAppleAnisette {
    static let defaultServer = "https://ani.iloader.app"
    static let presets: [(name: String, url: String)] = [
        ("iLoader", "https://ani.iloader.app"),
        ("Mac Anisette", "https://mac-ani.jkcoxson.com"),
        ("StikStore", "https://ani.stikstore.app"),
    ]
    /// Public Anisette servers often still report macOS 10.12.6. Apple treats
    /// that old OS as unable to complete trusted-device 2FA. Keep the server's
    /// own hardware model and user agent, but use a current OS on Apple
    /// authentication requests. Provisioning retains the server's original
    /// client info because `adi_pb` is bound to it.
    static let modernClientOS = "26.6;25F84"
    static let xcodeVersion = "27.0 (27A5218g)"
    static let lookupURL = URL(string: "https://gsa.apple.com/grandslam/GsService2/lookup")!

    let server: String
    private(set) var version = "v3"
    private(set) var sourceClientInfo = ""
    private(set) var sourceUserAgent = ""
    private(set) var clientInfo = ""
    private(set) var userAgent = ""
    private(set) var headers: [String: String] = [:]
    private(set) var bag: [String: String] = [:]
    private var fetchedAt = Date.distantPast
    private var identifier: Data
    private var adiPB: Data?

    init(server raw: String) {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while value.hasSuffix("/") { value.removeLast() }
        if !value.isEmpty && !value.contains("://") { value = "https://" + value }
        server = value
        identifier = IOSVMAppleCrypto.random(16)
        loadState()
    }

    static func fetch(_ server: String) async throws -> IOSVMAppleAnisette {
        let selected = server.isEmpty ? defaultServer : server
        guard URL(string: selected) != nil else { throw IOSVMAppleError("Anisette 服务器地址无效。") }
        let anisette = IOSVMAppleAnisette(server: selected)
        try await anisette.detect()
        try await anisette.loadBag()
        try await anisette.refresh()
        return anisette
    }

    private var stateKey: String {
        "anisette.v3." + IOSVMAppleCrypto.sha256(Data(server.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    private func loadState() {
        guard let value = IOSVMAppleKeychain.get(stateKey),
              let data = value.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: String],
              let encoded = object["identifier"], let saved = Data(base64Encoded: encoded), saved.count == 16 else { return }
        identifier = saved
        adiPB = object["adi_pb"].flatMap { Data(base64Encoded: $0) }
    }

    private func saveState() {
        var object = ["identifier": identifier.base64EncodedString()]
        if let adiPB { object["adi_pb"] = adiPB.base64EncodedString() }
        if let data = try? JSONSerialization.data(withJSONObject: object),
           let string = String(data: data, encoding: .utf8) {
            IOSVMAppleKeychain.set(string, for: stateKey)
        }
    }

    func reset() {
        identifier = IOSVMAppleCrypto.random(16)
        adiPB = nil
        fetchedAt = .distantPast
        headers = [:]
        saveState()
    }

    /// Apple returns -29004 for some freshly provisioned identities. The
    /// decision is tied to the identity, so replacing only adi_pb is not
    /// enough: both identifier and adi_pb must be regenerated.
    func resetIdentityAndRefresh() async throws {
        reset()
        try await refresh()
    }

    var deviceID: String {
        let bytes = [UInt8](identifier)
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                           bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15])).uuidString.lowercased()
    }

    var localUserID: String {
        IOSVMAppleCrypto.sha256(identifier).map { String(format: "%02x", $0) }.joined()
    }

    private func getJSON(_ path: String, body: [String: Any]? = nil, timeout: TimeInterval = 20) async throws -> [String: Any] {
        guard let url = URL(string: server + path) else { throw IOSVMAppleError("Anisette 服务器地址无效。") }
        var request = URLRequest(url: url)
        request.timeoutInterval = timeout
        if let body {
            request.httpMethod = "POST"
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (data, _) = try await URLSession.shared.data(for: request)
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw IOSVMAppleError("Anisette 服务器不可用，或返回的不是有效数据。")
        }
        return object
    }

    func detect() async throws {
        if let object = try? await getJSON("/v3/client_info", timeout: 12),
           let info = object["client_info"] as? String,
           let agent = object["user_agent"] as? String {
            version = "v3"
            sourceClientInfo = info
            sourceUserAgent = agent
            clientInfo = Self.modernizeClientInfo(info)
            userAgent = agent
            return
        }
        let object = try await getJSON("/")
        guard object["X-Apple-I-MD"] != nil, object["X-Apple-I-MD-M"] != nil else {
            throw IOSVMAppleError("Anisette 响应缺少设备机器码。")
        }
        version = "v1"
        sourceClientInfo = (object["X-MMe-Client-Info"] as? String) ?? "<MacBookPro13,3> <Mac OS X;10.12.6;16G29> <com.apple.AuthKit/1 (com.apple.akd/1.0)>"
        sourceUserAgent = "akd/1.0 CFNetwork/811.5.4 Darwin/16.7.0"
        clientInfo = Self.modernizeClientInfo(sourceClientInfo)
        userAgent = sourceUserAgent
    }

    static func modernizeClientInfo(_ info: String) -> String {
        let pattern = #"<(?:Mac OS X|macOS);[^>]*>"#
        return info.replacingOccurrences(
            of: pattern,
            with: "<Mac OS X;\(modernClientOS)>",
            options: .regularExpression
        )
    }

    private func applyBase(_ request: inout URLRequest, json: Bool = false, provisioning: Bool = false) {
        let contentType = json ? "application/json" : "text/x-xml-plist"
        request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        request.setValue(contentType, forHTTPHeaderField: "Accept")
        request.setValue(provisioning ? sourceClientInfo : clientInfo, forHTTPHeaderField: "X-Mme-Client-Info")
        request.setValue(provisioning ? sourceUserAgent : userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(IOSVMAppleAnisette.xcodeVersion, forHTTPHeaderField: "X-Xcode-Version")
        request.setValue("com.apple.gs.xcode.auth", forHTTPHeaderField: "X-Apple-App-Info")
    }

    func applyBase(_ request: inout URLRequest, json: Bool = false) {
        applyBase(&request, json: json, provisioning: false)
    }

    func loadBag() async throws {
        var request = URLRequest(url: IOSVMAppleAnisette.lookupURL)
        applyBase(&request)
        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse, http.statusCode == 401 {
            throw IOSVMAppleError("Apple 拒绝了当前 Anisette 服务器，请换用 Mac 类型的服务器。")
        }
        guard let plist = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let urls = plist["urls"] as? [String: Any] else {
            throw IOSVMAppleError("Apple 返回了无法识别的认证服务信息。")
        }
        bag = urls.compactMapValues { $0 as? String }
    }

    func url(_ key: String) throws -> URL {
        guard let value = bag[key], let url = URL(string: value) else {
            throw IOSVMAppleError("Apple 认证服务缺少 \(key)。")
        }
        return url
    }

    private func applePlist(_ url: URL, _ payload: [String: Any]) async throws -> [String: Any] {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        applyBase(&request, provisioning: true)
        request.setValue(localUserID, forHTTPHeaderField: "X-Apple-I-MD-LU")
        request.setValue(deviceID, forHTTPHeaderField: "X-Mme-Device-Id")
        request.setValue(IOSVMAppleAnisette.clientTime(), forHTTPHeaderField: "X-Apple-I-Client-Time")
        request.setValue("UTC", forHTTPHeaderField: "X-Apple-I-TimeZone")
        request.setValue("en_US", forHTTPHeaderField: "X-Apple-Locale")
        request.httpBody = try PropertyListSerialization.data(fromPropertyList: ["Header": [String: Any](), "Request": payload],
                                                              format: .xml, options: 0)
        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse, http.statusCode == 401 {
            throw IOSVMAppleError("Apple 拒绝了当前 Anisette 服务器。")
        }
        guard let plist = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let output = plist["Response"] as? [String: Any] else {
            throw IOSVMAppleError("Apple 返回了无法识别的认证数据。")
        }
        return output
    }

    private func provision() async throws {
        let start = try url("midStartProvisioning")
        let finish = try url("midFinishProvisioning")
        let websocketString = server
            .replacingOccurrences(of: "https://", with: "wss://")
            .replacingOccurrences(of: "http://", with: "ws://")
        guard let websocketURL = URL(string: websocketString + "/v3/provisioning_session") else {
            throw IOSVMAppleError("Anisette 服务器地址无效。")
        }
        let task = URLSession.shared.webSocketTask(with: websocketURL)
        task.resume()
        defer { task.cancel(with: .normalClosure, reason: nil) }

        func send(_ object: [String: String]) async throws {
            let data = try JSONSerialization.data(withJSONObject: object)
            try await task.send(.string(String(data: data, encoding: .utf8) ?? "{}"))
        }

        for _ in 0..<12 {
            let message = try await task.receive()
            let text: String
            switch message {
            case .string(let value): text = value
            case .data(let data): text = String(data: data, encoding: .utf8) ?? ""
            @unknown default: text = ""
            }
            guard let object = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] else { continue }
            switch object["result"] as? String ?? "" {
            case "GiveIdentifier":
                try await send(["identifier": identifier.base64EncodedString()])
            case "GiveStartProvisioningData":
                let response = try await applePlist(start, [:])
                guard let spim = response["spim"] as? String else { throw IOSVMAppleError("Apple 未返回 spim。") }
                try await send(["spim": spim])
            case "GiveEndProvisioningData":
                let response = try await applePlist(finish, ["cpim": object["cpim"] as? String ?? ""])
                guard let ptm = response["ptm"] as? String, let tk = response["tk"] as? String else {
                    throw IOSVMAppleError("Apple 未返回完整的 Anisette 配置。")
                }
                try await send(["ptm": ptm, "tk": tk])
            case "ProvisioningSuccess":
                guard let encoded = object["adi_pb"] as? String, let data = Data(base64Encoded: encoded) else {
                    throw IOSVMAppleError("Anisette 配置失败。")
                }
                adiPB = data
                saveState()
                return
            case let other:
                let detail = (object["message"] as? String).map { ": " + $0 } ?? ""
                throw IOSVMAppleError("Anisette 配置失败（\(other)\(detail)）。")
            }
        }
        throw IOSVMAppleError("Anisette 配置超时。")
    }

    static func clientTime() -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        formatter.timeZone = TimeZone(identifier: "UTC")
        return formatter.string(from: Date())
    }

    func refresh() async throws {
        var result: [String: String] = [:]
        if version == "v1" {
            let object = try await getJSON("/")
            for (key, value) in object {
                if let string = value as? String { result[key] = string }
                else if let number = value as? NSNumber { result[key] = number.stringValue }
            }
            result["X-Apple-I-MD-LU"] = result["X-Apple-I-MD-LU"] ?? localUserID
            result["X-Mme-Device-Id"] = result["X-Mme-Device-Id"] ?? deviceID
        } else {
            var headersResponse: [String: Any]?
            for attempt in 0..<2 {
                if adiPB == nil { try await provision() }
                let object = try await getJSON("/v3/get_headers", body: [
                    "identifier": identifier.base64EncodedString(),
                    "adi_pb": adiPB?.base64EncodedString() ?? ""
                ])
                if object["result"] as? String == "Headers" {
                    headersResponse = object
                    break
                }
                if attempt == 0 {
                    reset()
                    continue
                }
                throw IOSVMAppleError("Anisette 服务器错误：" + (object["message"] as? String ?? "未知错误"))
            }
            guard let object = headersResponse else { throw IOSVMAppleError("Anisette 服务器错误。") }
            result["X-Apple-I-MD"] = object["X-Apple-I-MD"] as? String
            result["X-Apple-I-MD-M"] = object["X-Apple-I-MD-M"] as? String
            result["X-Apple-I-MD-RINFO"] = (object["X-Apple-I-MD-RINFO"] as? String)
                ?? (object["X-Apple-I-MD-RINFO"] as? NSNumber)?.stringValue ?? "17106176"
            result["X-Apple-I-MD-LU"] = localUserID
            result["X-Mme-Device-Id"] = deviceID
        }
        guard result["X-Apple-I-MD"] != nil, result["X-Apple-I-MD-M"] != nil else {
            throw IOSVMAppleError("Anisette 响应缺少设备机器码。")
        }
        result["X-Apple-I-SRL-NO"] = "0"
        result["X-Apple-I-Client-Time"] = IOSVMAppleAnisette.clientTime()
        result["X-Apple-I-TimeZone"] = "UTC"
        result["X-Apple-Locale"] = "en_US"
        headers = result
        fetchedAt = Date()
    }

    func fresh() async throws {
        if Date().timeIntervalSince(fetchedAt) > 40 { try await refresh() }
    }

    private static let anisetteKeys = [
        "X-Apple-I-Client-Time", "X-Apple-I-MD", "X-Apple-I-MD-M", "X-Apple-I-MD-LU",
        "X-Apple-I-MD-RINFO", "X-Apple-I-SRL-NO", "X-Apple-I-TimeZone", "X-Apple-Locale", "X-Mme-Device-Id"
    ]

    var cpd: [String: Any] {
        var result: [String: Any] = [
            "bootstrap": true, "icscrec": true, "pbe": false, "prkgen": true, "svct": "iCloud", "loc": "en_US"
        ]
        for key in IOSVMAppleAnisette.anisetteKeys {
            if let value = headers[key] { result[key] = value }
        }
        return result
    }

    func apply(_ request: inout URLRequest, json: Bool = false) {
        applyBase(&request, json: json)
        for key in IOSVMAppleAnisette.anisetteKeys {
            if let value = headers[key] { request.setValue(value, forHTTPHeaderField: key) }
        }
        request.setValue("en_US", forHTTPHeaderField: "Loc")
    }
}

enum IOSVMAppleHTTP {
    static func send(_ request: URLRequest) async throws -> (Int, Data) {
        let (data, response) = try await URLSession.shared.data(for: request)
        return ((response as? HTTPURLResponse)?.statusCode ?? 0, gunzipIfNeeded(data))
    }

    static func parse(_ data: Data, status: Int, where place: String) throws -> [String: Any] {
        let body = gunzipIfNeeded(data)
        if body.allSatisfy({ $0 == 0x20 || $0 == 0x0a || $0 == 0x0d || $0 == 0x09 }) { return [:] }
        if let plist = try? PropertyListSerialization.propertyList(from: IOSVMAppleGSAuth.plistBody(body), format: nil) {
            return (plist as? [String: Any]) ?? ["value": plist]
        }
        if let json = try? JSONSerialization.jsonObject(with: body) {
            return (json as? [String: Any]) ?? ["value": json]
        }
        let snippet = String(decoding: body.prefix(160), as: UTF8.self)
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespaces)
        throw IOSVMAppleError("Apple 返回了无法解析的响应（\(place)，HTTP \(status)）：\(snippet)")
    }

    static func gunzipIfNeeded(_ data: Data) -> Data {
        let prefix = [UInt8](data.prefix(10))
        guard prefix.count == 10, prefix[0] == 0x1f, prefix[1] == 0x8b, prefix[2] == 8 else { return data }
        let flags = prefix[3]
        var index = 10
        let all = [UInt8](data)
        if flags & 4 != 0, all.count > index + 1 {
            index += 2 + (Int(all[index]) | (Int(all[index + 1]) << 8))
        }
        if flags & 8 != 0 { while index < all.count && all[index] != 0 { index += 1 }; index += 1 }
        if flags & 16 != 0 { while index < all.count && all[index] != 0 { index += 1 }; index += 1 }
        if flags & 2 != 0 { index += 2 }
        guard index < all.count - 8 else { return data }
        let deflated = Data(all[index..<(all.count - 8)])
        return (try? (deflated as NSData).decompressed(using: .zlib) as Data) ?? data
    }
}

struct IOSVMAppleSession: Codable, Equatable {
    var adsid: String
    var idmsToken: String
    var xcodeToken: String
    var expiry: Date
    var email: String
    var anisette: String
    var keyTag: String
    var authKey: Data?
    var continuation: Data?
    var certificateDER: Data?
    var teamID: String?

    var canRefreshXcodeToken: Bool { authKey != nil && continuation != nil }
    var needsXcodeRefresh: Bool { expiry < Date().addingTimeInterval(3_600) }
}

enum IOSVMAppleAccountStore {
    private static let sessionKey = "account-session-v1"

    static func save(_ session: IOSVMAppleSession) {
        if let data = try? JSONEncoder().encode(session),
           let string = String(data: data, encoding: .utf8) {
            IOSVMAppleKeychain.set(string, for: sessionKey)
        }
    }

    static func load() -> IOSVMAppleSession? {
        guard let string = IOSVMAppleKeychain.get(sessionKey),
              let data = string.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(IOSVMAppleSession.self, from: data)
    }

    static func clear() {
        IOSVMAppleKeychain.delete(sessionKey)
    }
}

enum IOSVMSecondFactor {
    case trustedDevice
    case sms
}

final class IOSVMAppleGSAuth {
    struct LoginResult {
        var adsid: String
        var idmsToken: String
        var authKey: Data
        var continuation: Data
        var needsSecondFactor: IOSVMSecondFactor?
    }

    let anisette: IOSVMAppleAnisette
    let email: String
    let password: String

    init(anisette: IOSVMAppleAnisette, email: String, password: String) {
        self.anisette = anisette
        self.email = email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        self.password = password
    }

    static func plistBody(_ data: Data) -> Data {
        let prefix = String(decoding: data.prefix(64), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard prefix.hasPrefix("<dict") || prefix.hasPrefix("<array") else { return data }
        return Data("<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<plist version=\"1.0\">".utf8)
            + data + Data("</plist>".utf8)
    }

    private func post(_ body: [String: Any]) async throws -> [String: Any] {
        try await anisette.fresh()
        var requestBody = body
        requestBody["cpd"] = anisette.cpd
        let wrapped: [String: Any] = ["Header": ["Version": "1.0.1"], "Request": requestBody]
        var request = URLRequest(url: try anisette.url("gsService"))
        request.httpMethod = "POST"
        request.httpBody = try PropertyListSerialization.data(fromPropertyList: wrapped, format: .xml, options: 0)
        anisette.applyBase(&request)
        request.setValue("close", forHTTPHeaderField: "Connection")
        let (status, data) = try await IOSVMAppleHTTP.send(request)
        if [500, 503].contains(status) {
            throw IOSVMAppleError("Apple 拒绝了 Anisette 数据，请更换服务器后重试（HTTP \(status)）。")
        }
        let plist = try IOSVMAppleHTTP.parse(data, status: status, where: "登录")
        let response = (plist["Response"] as? [String: Any]) ?? plist
        if let state = response["Status"] as? [String: Any], let error = Self.grandSlamError(state) {
            throw error
        }
        return response
    }

    func login() async throws -> LoginResult {
        var srp = sayo_srp()
        var clientPublic = Data()
        repeat {
            let random = [UInt8](IOSVMAppleCrypto.random(32))
            sayo_srp_init(&srp, random)
            clientPublic = withUnsafeBytes(of: srp.A) { Data($0) }
        } while clientPublic.first == 0

        let initial = try await post(["A2k": clientPublic, "o": "init", "ps": ["s2k", "s2k_fo"], "u": email])
        guard let protocolName = initial["sp"] as? String,
              let iterations = initial["i"] as? Int,
              let salt = initial["s"] as? Data,
              let serverPublic = initial["B"] as? Data,
              let continuation = initial["c"] as? String else {
            throw IOSVMAppleError("Apple 未接受登录请求。")
        }
        let hashed = IOSVMAppleCrypto.sha256(Data(password.utf8))
        let passwordInput = protocolName == "s2k_fo"
            ? Data(hashed.map { String(format: "%02x", $0) }.joined().utf8)
            : hashed
        let passKey = IOSVMAppleCrypto.pbkdf2(passwordInput, salt: salt, iterations: iterations)
        let rc = passKey.withUnsafeBytes { passBytes in
            salt.withUnsafeBytes { saltBytes in
                serverPublic.withUnsafeBytes { serverBytes in
                    sayo_srp_process(&srp, email, passBytes.bindMemory(to: UInt8.self).baseAddress, passKey.count,
                                     saltBytes.bindMemory(to: UInt8.self).baseAddress, salt.count,
                                     serverBytes.bindMemory(to: UInt8.self).baseAddress, serverPublic.count)
                }
            }
        }
        if rc != 0 { throw IOSVMAppleError.last("SRP 计算失败。") }
        let m1 = withUnsafeBytes(of: srp.M1) { Data($0) }
        let expectedM2 = withUnsafeBytes(of: srp.M2) { Data($0) }
        let sessionKey = withUnsafeBytes(of: srp.K) { Data($0) }
        let complete = try await post(["M1": m1, "c": continuation, "o": "complete", "u": email])
        if let serverM2 = complete["M2"] as? Data, serverM2 != expectedM2 {
            throw IOSVMAppleError("Apple 服务器校验值不匹配。")
        }
        guard let encryptedSession = complete["spd"] as? Data else {
            throw IOSVMAppleError("Apple 未返回会话数据。")
        }
        let key = IOSVMAppleCrypto.hmac(sessionKey, Data("extra data key:".utf8))
        let iv = IOSVMAppleCrypto.hmac(sessionKey, Data("extra data iv:".utf8)).prefix(16)
        let decrypted = try IOSVMAppleCrypto.cbcDecrypt(key: key, iv: Data(iv), encryptedSession)
        guard let session = try PropertyListSerialization.propertyList(from: Self.plistBody(decrypted), format: nil) as? [String: Any],
              let adsid = session["adsid"] as? String,
              let idmsToken = session["GsIdmsToken"] as? String,
              let authKey = session["sk"] as? Data,
              let serverContinuation = session["c"] as? Data else {
            throw IOSVMAppleError("无法读取 Apple 登录会话。")
        }
        var secondFactor: IOSVMSecondFactor?
        if let status = complete["Status"] as? [String: Any], let auth = status["au"] as? String {
            if auth == "trustedDeviceSecondaryAuth" { secondFactor = .trustedDevice }
            else if auth == "secondaryAuth" { secondFactor = .sms }
            else if auth != "repair" {
                throw IOSVMAppleError("Apple 要求完成额外验证（\(auth)），请先在 appleid.apple.com 完成验证。")
            }
        }
        return LoginResult(adsid: adsid, idmsToken: idmsToken, authKey: authKey,
                           continuation: serverContinuation, needsSecondFactor: secondFactor)
    }

    private func authRequest(_ url: URL, method: String, result: LoginResult, json: Bool = false) async throws -> URLRequest {
        try await anisette.fresh()
        var request = URLRequest(url: url)
        request.httpMethod = method
        anisette.apply(&request, json: json)
        let identity = Data("\(result.adsid):\(result.idmsToken)".utf8).base64EncodedString()
        request.setValue(identity, forHTTPHeaderField: "X-Apple-Identity-Token")
        return request
    }

    func requestCode(_ result: LoginResult, kind: IOSVMSecondFactor) async throws {
        switch kind {
        case .trustedDevice:
            let (status, _) = try await IOSVMAppleHTTP.send(
                authRequest(try anisette.url("trustedDeviceSecondaryAuth"), method: "GET", result: result))
            if status >= 400 { throw IOSVMAppleError("Apple 无法向受信任设备发送验证码（HTTP \(status)）。") }
        case .sms:
            _ = try await IOSVMAppleHTTP.send(authRequest(URL(string: "https://gsa.apple.com/auth")!,
                                                          method: "GET", result: result, json: true))
            var request = try await authRequest(URL(string: "https://gsa.apple.com/auth/verify/phone")!,
                                                method: "PUT", result: result, json: true)
            request.httpBody = try JSONSerialization.data(withJSONObject: ["phoneNumber": ["id": 1], "mode": "sms"])
            let (status, _) = try await IOSVMAppleHTTP.send(request)
            if status >= 400 { throw IOSVMAppleError("Apple 无法发送短信验证码（HTTP \(status)）。") }
        }
    }

    func submitCode(_ code: String, result: LoginResult, kind: IOSVMSecondFactor) async throws {
        switch kind {
        case .trustedDevice:
            var request = try await authRequest(try anisette.url("validateCode"), method: "GET", result: result)
            request.setValue(code, forHTTPHeaderField: "security-code")
            let (status, data) = try await IOSVMAppleHTTP.send(request)
            if let parsed = try? IOSVMAppleHTTP.parse(data, status: status, where: "两步验证"),
               let error = Self.grandSlamError((parsed["Status"] as? [String: Any]) ?? parsed) {
                throw error
            }
            if status >= 400 { throw IOSVMAppleError("验证码错误（HTTP \(status)）。") }
        case .sms:
            var request = try await authRequest(URL(string: "https://gsa.apple.com/auth/verify/phone/securitycode")!,
                                                method: "POST", result: result, json: true)
            request.httpBody = try JSONSerialization.data(withJSONObject: [
                "phoneNumber": ["id": 1],
                "securityCode": ["code": code],
                "mode": "sms"
            ])
            let (status, _) = try await IOSVMAppleHTTP.send(request)
            if status >= 400 { throw IOSVMAppleError("验证码错误（HTTP \(status)）。") }
        }
    }

    func xcodeToken(_ result: LoginResult) async throws -> IOSVMAppleSession {
        let app = "com.apple.gs.xcode.auth"
        let checksum = IOSVMAppleCrypto.hmac(result.authKey, Data(("apptokens" + result.adsid + app).utf8))
        let response = try await post([
            "app": [app], "c": result.continuation, "checksum": checksum,
            "o": "apptokens", "t": result.idmsToken, "u": result.adsid
        ])
        guard let encrypted = response["et"] as? Data else { throw IOSVMAppleError("Apple 未返回 Xcode 令牌。") }
        let decrypted = try IOSVMAppleCrypto.gcmDecrypt(key: result.authKey, encrypted)
        guard let plist = try PropertyListSerialization.propertyList(from: Self.plistBody(decrypted), format: nil) as? [String: Any],
              let tokens = plist["t"] as? [String: Any],
              let entry = tokens[app] as? [String: Any],
              let token = entry["token"] as? String else {
            throw IOSVMAppleError("无法读取 Apple 返回的 Xcode 令牌。")
        }
        var expiry = Date().addingTimeInterval(7 * 86_400)
        if let milliseconds = entry["expiry"] as? Int {
            expiry = Date(timeIntervalSince1970: TimeInterval(milliseconds) / 1_000)
        }
        return IOSVMAppleSession(
            adsid: result.adsid,
            idmsToken: result.idmsToken,
            xcodeToken: token,
            expiry: expiry,
            email: email,
            anisette: anisette.server,
            keyTag: IOSVMHostIdentity.appleKeyTag(email: email),
            authKey: result.authKey,
            continuation: result.continuation,
            certificateDER: nil,
            teamID: nil
        )
    }

    static func refreshXcodeToken(for session: IOSVMAppleSession) async throws -> IOSVMAppleSession {
        guard let authKey = session.authKey, let continuation = session.continuation else {
            throw IOSVMAppleError("Apple ID 会话已失效，请重新登录。")
        }
        let anisette = try await IOSVMAppleAnisette.fetch(session.anisette)
        let auth = IOSVMAppleGSAuth(anisette: anisette, email: session.email, password: "")
        let material = LoginResult(adsid: session.adsid, idmsToken: session.idmsToken,
                                   authKey: authKey, continuation: continuation, needsSecondFactor: nil)
        var refreshed = try await auth.xcodeToken(material)
        refreshed.keyTag = session.keyTag
        refreshed.certificateDER = session.certificateDER
        refreshed.teamID = session.teamID
        return refreshed
    }

    static func grandSlamError(_ status: [String: Any]) -> IOSVMAppleError? {
        let code = (status["ec"] as? Int) ?? 0
        if code == 0 { return nil }
        let known: [Int: String] = [
            -20101: "Apple ID 或密码错误", -22406: "Apple ID 或密码错误",
            -20209: "Apple ID 已被锁定，请先在 iforgot.apple.com 解锁",
            -20751: "Apple ID 已被锁定，请先在 iforgot.apple.com 解锁",
            -80045: "Apple 拒绝了 Anisette 数据，请换用 Mac 类型的服务器",
            -80046: "Apple 拒绝了 Anisette 数据，请换用 Mac 类型的服务器",
            -45061: "当前 Anisette 服务器尚未完成配置，请稍后重试",
            -29004: "Apple 拒绝了当前 Anisette 身份，请刷新 Anisette 身份或更换服务器后重试",
            -22410: "尝试次数过多，请等待几分钟再试",
            -22411: "Apple 暂时限制了登录，请稍后再试",
            -21669: "验证码错误", -22421: "验证码错误",
        ]
        let message = known[code] ?? (status["em"] as? String) ?? "Apple 返回了未知错误"
        return IOSVMAppleError(message, code: code)
    }
}

struct IOSVMAppleDevServicesError: LocalizedError {
    let code: Int
    let message: String
    var errorDescription: String? { "\(message)（\(code)）" }
}

final class IOSVMAppleDeveloperAPI {
    let session: IOSVMAppleSession
    let anisette: IOSVMAppleAnisette
    static let clientID = "XABBG36SBA"
    static let machineName = "iOSVM Host Renewal"

    init(session: IOSVMAppleSession, anisette: IOSVMAppleAnisette) {
        self.session = session
        self.anisette = anisette
    }

    func call(_ action: String, ios: Bool = true, _ parameters: [String: Any] = [:]) async throws -> [String: Any] {
        try await anisette.fresh()
        let path = ios ? "ios/\(action).action" : "\(action).action"
        guard let url = URL(string: "https://developerservices2.apple.com/services/QH65B2/\(path)?clientId=\(Self.clientID)") else {
            throw IOSVMAppleError("Apple Developer 服务地址无效。")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        var body = parameters
        body["clientId"] = Self.clientID
        body["protocolVersion"] = "QH65B2"
        body["requestId"] = UUID().uuidString.uppercased()
        body["userLocale"] = ["en_US"]
        request.httpBody = try PropertyListSerialization.data(fromPropertyList: body, format: .xml, options: 0)
        anisette.apply(&request)
        request.setValue("en-us", forHTTPHeaderField: "Accept-Language")
        request.setValue(session.adsid, forHTTPHeaderField: "X-Apple-I-Identity-Id")
        request.setValue(session.xcodeToken, forHTTPHeaderField: "X-Apple-GS-Token")
        let (status, data) = try await IOSVMAppleHTTP.send(request)
        let parsed = try? IOSVMAppleHTTP.parse(data, status: status, where: "Apple Developer \(action)")
        if (status == 401 || status == 403), parsed?["resultCode"] == nil {
            throw IOSVMAppleError("Apple Developer 服务拒绝了会话，请重新登录 Apple ID（HTTP \(status)）。")
        }
        let response = try parsed ?? IOSVMAppleHTTP.parse(data, status: status, where: "Apple Developer \(action)")
        let code = (response["resultCode"] as? Int) ?? 0
        if code != 0 {
            let message = (response["userString"] as? String) ?? (response["resultString"] as? String) ?? "错误 \(code)"
            throw IOSVMAppleDevServicesError(code: code, message: message)
        }
        return response
    }

    func teams() async throws -> [[String: Any]] {
        try await call("listTeams", ios: false)["teams"] as? [[String: Any]] ?? []
    }

    func ensureDevice(team: String, udid: String) async throws {
        guard let normalized = IOSVMHostRenewal.normalizedUDID(udid) else {
            throw IOSVMAppleError("设备 UDID 格式无效。")
        }
        let devices = try await call("listDevices", ["teamId": team])["devices"] as? [[String: Any]] ?? []
        if devices.contains(where: {
            guard let value = $0["deviceNumber"] as? String else { return false }
            return IOSVMHostRenewal.normalizedUDID(value) == normalized
        }) { return }
        #if os(iOS)
        let deviceName = await UIDevice.current.name
        #else
        let deviceName = "iOSVM"
        #endif
        _ = try await call("addDevice", ["teamId": team, "deviceNumber": normalized, "name": deviceName])
    }

    enum CertificateOutcome {
        case ready(Data)
        case limitReached([[String: Any]])
    }

    func obtainCertificate(team: String, key: SecKey) async throws -> CertificateOutcome {
        guard let publicKey = Self.publicKeyDER(key) else {
            throw IOSVMAppleError("无法读取 Apple ID 签名密钥。")
        }
        let existing = try await call("listAllDevelopmentCerts", ["teamId": team])["certificates"] as? [[String: Any]] ?? []
        for certificate in existing {
            if let content = certificate["certContent"] as? Data,
               Self.publicKey(ofCertificate: content) == publicKey {
                return .ready(content)
            }
        }
        var certificationRequestInfo = sayo_buf()
        let rc = publicKey.withUnsafeBytes {
            sayo_csr_info($0.bindMemory(to: UInt8.self).baseAddress, publicKey.count, Self.machineName, &certificationRequestInfo)
        }
        guard rc == 0, let pointer = certificationRequestInfo.data else {
            sayo_buf_free(&certificationRequestInfo)
            throw IOSVMAppleError("无法生成证书请求。")
        }
        let infoData = Data(bytes: pointer, count: certificationRequestInfo.len)
        sayo_buf_free(&certificationRequestInfo)
        var error: Unmanaged<CFError>?
        guard let signature = SecKeyCreateSignature(key, .rsaSignatureMessagePKCS1v15SHA256, infoData as CFData, &error) as Data? else {
            throw IOSVMAppleError("无法签署证书请求。")
        }
        var csr = sayo_buf()
        _ = infoData.withUnsafeBytes { infoBytes in
            signature.withUnsafeBytes { signatureBytes in
                sayo_csr_finish(infoBytes.bindMemory(to: UInt8.self).baseAddress, infoData.count,
                                signatureBytes.bindMemory(to: UInt8.self).baseAddress, signature.count, &csr)
            }
        }
        guard let csrPointer = csr.data else {
            sayo_buf_free(&csr)
            throw IOSVMAppleError("无法生成证书请求。")
        }
        let csrData = Data(bytes: csrPointer, count: csr.len)
        sayo_buf_free(&csr)
        let base64 = csrData.base64EncodedString(options: [.lineLength64Characters, .endLineWithLineFeed])
        let pem = "-----BEGIN CERTIFICATE REQUEST-----\n\(base64)\n-----END CERTIFICATE REQUEST-----\n"
        let submission: [String: Any]
        do {
            submission = try await call("submitDevelopmentCSR", [
                "teamId": team,
                "csrContent": pem,
                "machineId": UUID().uuidString.uppercased(),
                "machineName": Self.machineName
            ])
        } catch let error as IOSVMAppleDevServicesError where error.code == 7460 {
            return .limitReached(existing.filter { ($0["serialNumber"] as? String)?.isEmpty == false })
        }
        let request = submission["certRequest"] as? [String: Any] ?? [:]
        let requestID = request["certRequestId"] as? String ?? request["certificateId"] as? String
        let serial = request["serialNumber"] as? String
        if let content = request["certContent"] as? Data { return .ready(content) }
        for _ in 0..<5 {
            let all = try await call("listAllDevelopmentCerts", ["teamId": team])["certificates"] as? [[String: Any]] ?? []
            if let match = all.first(where: { certificate in
                let matchesID = requestID != nil && (certificate["certificateId"] as? String) == requestID
                let matchesSerial = serial != nil && (certificate["serialNumber"] as? String) == serial
                let matchesKey = (certificate["certContent"] as? Data).flatMap(Self.publicKey(ofCertificate:)) == publicKey
                return matchesID || matchesSerial || matchesKey
            }), let content = match["certContent"] as? Data {
                return .ready(content)
            }
            try await Task.sleep(nanoseconds: 1_500_000_000)
        }
        throw IOSVMAppleError("Apple 没有返回新证书。")
    }

    static func publicKey(ofCertificate certificate: Data) -> Data? {
        guard let secCertificate = SecCertificateCreateWithData(nil, certificate as CFData),
              let key = SecCertificateCopyKey(secCertificate) else { return nil }
        return SecKeyCopyExternalRepresentation(key, nil) as Data?
    }

    static func publicKeyDER(_ key: SecKey) -> Data? {
        guard let publicKey = SecKeyCopyPublicKey(key) else { return nil }
        return SecKeyCopyExternalRepresentation(publicKey, nil) as Data?
    }

    func profile(team: String, bundleID: String, name: String) async throws -> Data {
        let identifiers = try await call("listAppIds", ["teamId": team])["appIds"] as? [[String: Any]] ?? []
        var appID = identifiers.first(where: { ($0["identifier"] as? String) == bundleID })?["appIdId"] as? String
        if appID == nil {
            let clean = name.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) || $0 == " " }
            let display = String(String.UnicodeScalarView(clean)).trimmingCharacters(in: .whitespaces)
            let response = try await call("addAppId", [
                "teamId": team,
                "identifier": bundleID,
                "name": display.isEmpty ? "iOSVM Host" : display
            ])
            appID = (response["appId"] as? [String: Any])?["appIdId"] as? String
        }
        guard let appID else { throw IOSVMAppleError("无法在 Team 中注册 App ID：\(bundleID)") }
        let response = try await call("downloadTeamProvisioningProfile", ["teamId": team, "appIdId": appID])
        guard let profile = response["provisioningProfile"] as? [String: Any],
              let encoded = profile["encodedProfile"] as? Data else {
            throw IOSVMAppleError("Apple 没有返回描述文件：\(bundleID)")
        }
        return encoded
    }
}

enum IOSVMAppleProvisioning {
    struct Result {
        let session: IOSVMAppleSession
        let material: IOSVMHostRenewal.HostMaterial
        let teamName: String
    }

    static func provision(session input: IOSVMAppleSession, udid: String,
                          snapshot: IOSVMHostRenewal.HostSnapshot,
                          preferredTeamID: String? = nil,
                          progress: @escaping (String) -> Void) async throws -> Result {
        guard let normalizedUDID = IOSVMHostRenewal.normalizedUDID(udid) else {
            throw IOSVMAppleError("需要当前设备的硬件 UDID 才能注册开发设备。")
        }
        var session = input
        if session.needsXcodeRefresh {
            progress("刷新 Apple ID 会话")
            guard session.canRefreshXcodeToken else {
                throw IOSVMAppleError("Apple ID 会话已失效，请重新登录。")
            }
            session = try await IOSVMAppleGSAuth.refreshXcodeToken(for: session)
            IOSVMAppleAccountStore.save(session)
        }
        progress("连接 Apple 认证服务")
        let anisette = try await IOSVMAppleAnisette.fetch(session.anisette)
        let api = IOSVMAppleDeveloperAPI(session: session, anisette: anisette)
        let teams = try await api.teams()
        guard !teams.isEmpty else { throw IOSVMAppleError("这个 Apple ID 没有可用的免费开发 Team。") }
        let selectedTeam: [String: Any]
        if let preferred = preferredTeamID ?? session.teamID,
           let match = teams.first(where: { ($0["teamId"] as? String) == preferred }) {
            selectedTeam = match
        } else if let current = snapshot.embeddedProfile?.teamIdentifier,
                  let match = teams.first(where: { ($0["teamId"] as? String) == current }) {
            selectedTeam = match
        } else if teams.count == 1 {
            selectedTeam = teams[0]
        } else {
            throw IOSVMAppleError("该 Apple ID 有多个开发 Team，请在 Apple Developer 中先确定要用于 iOSVM 的 Team。")
        }
        guard let teamID = selectedTeam["teamId"] as? String else {
            throw IOSVMAppleError("Apple 没有返回 Team ID。")
        }
        session.teamID = teamID
        progress("登记当前设备")
        try await api.ensureDevice(team: teamID, udid: normalizedUDID)
        guard let key = IOSVMHostIdentity.appleKey(tag: session.keyTag, createIfMissing: true) else {
            throw IOSVMAppleError("无法创建或读取设备内的 RSA 签名密钥。")
        }
        progress("复用或申请 Apple 开发证书")
        let certificate: Data
        var reusedP12: Data?
        var reusedPassword: String?
        switch try await api.obtainCertificate(team: teamID, key: key) {
        case .ready(let data):
            certificate = data
        case .limitReached(let existing):
            // A free account can reach Apple's certificate limit even while
            // the identity that already signs the installed host is valid.
            // Reuse that existing P12 identity for profile renewal instead of
            // requiring the user to revoke a certificate.
            let activeCertificates = existing.compactMap { $0["certContent"] as? Data }
            guard let stored = IOSVMHostRenewal.storedMaterial(),
                  let p12 = stored.p12, let password = stored.password,
                  let identity = try? IOSVMHostIdentity.loadP12(p12, password: password),
                  activeCertificates.contains(identity.certificateDER) else {
                throw IOSVMAppleError("免费 Apple ID 的开发证书数量已达 Apple 上限，且没有可复用的本机签名证书。请先导入当前宿主使用的 P12 证书，或到 Apple Developer 撤销一张旧证书后重试。")
            }
            certificate = identity.certificateDER
            reusedP12 = p12
            reusedPassword = password
            progress("证书配额已满，复用本机现有签名证书")
        }
        session.certificateDER = certificate
        progress("申请宿主描述文件")
        let hostProfile = try await api.profile(team: teamID, bundleID: snapshot.bundleIdentifier, name: "iOSVM Host")
        var extensionProfile: Data?
        if snapshot.hasLiveProcessExtension {
            progress("申请 LiveProcess 描述文件")
            guard let liveIdentifier = snapshot.liveProcessIdentifier else {
                throw IOSVMAppleError("无法确定 LiveProcess 的 Bundle ID。")
            }
            extensionProfile = try await api.profile(team: teamID, bundleID: liveIdentifier, name: "iOSVM LiveProcess")
        }
        let material = IOSVMHostRenewal.HostMaterial(
            p12: reusedP12,
            password: reusedPassword,
            inMemoryKey: reusedP12 == nil ? key : nil,
            keyTag: reusedP12 == nil ? session.keyTag : nil,
            certificateDER: certificate,
            hostProfile: hostProfile,
            liveProcessProfile: extensionProfile
        )
        _ = try IOSVMHostRenewal.validate(material: material, snapshot: snapshot, udid: normalizedUDID)
        IOSVMAppleAccountStore.save(session)
        return Result(session: session, material: material, teamName: selectedTeam["name"] as? String ?? teamID)
    }
}

@MainActor
final class IOSVMAppleSignInController: ObservableObject {
    @Published private(set) var busy = false
    @Published private(set) var awaitingSecondFactor = false
    @Published private(set) var secondFactor: IOSVMSecondFactor = .trustedDevice
    @Published private(set) var statusText = ""
    @Published var errorMessage: String?

    private var anisette: IOSVMAppleAnisette?
    private var auth: IOSVMAppleGSAuth?
    private var pendingLogin: IOSVMAppleGSAuth.LoginResult?

    func signIn(email: String, password: String, anisetteServer: String) async -> IOSVMAppleSession? {
        guard !busy else { return nil }
        busy = true
        errorMessage = nil
        statusText = "正在准备 Anisette 身份"
        defer { busy = false }
        do {
            guard !email.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !password.isEmpty else {
                throw IOSVMAppleError("请输入 Apple ID 和密码。")
            }
            let anisette = try await IOSVMAppleAnisette.fetch(anisetteServer)
            var authentication = IOSVMAppleGSAuth(anisette: anisette, email: email, password: password)
            var login: IOSVMAppleGSAuth.LoginResult?
            var resets = 0
            while login == nil {
                statusText = resets == 0 ? "正在登录 Apple ID" : "Apple 拒绝当前 Anisette 身份，正在更换后重试（\(resets)/3）"
                do {
                    login = try await authentication.login()
                } catch let error as IOSVMAppleError where error.code == -29004 && resets < 3 {
                    resets += 1
                    try await anisette.resetIdentityAndRefresh()
                    authentication = IOSVMAppleGSAuth(anisette: anisette, email: email, password: password)
                }
            }
            guard let result = login else { throw IOSVMAppleError("Apple 登录没有返回结果。") }
            self.anisette = anisette
            self.auth = authentication
            pendingLogin = result
            if let factor = result.needsSecondFactor {
                secondFactor = factor
                awaitingSecondFactor = true
                statusText = factor == .trustedDevice ? "正在向受信任设备发送验证码" : "正在发送短信验证码"
                try await authentication.requestCode(result, kind: factor)
                statusText = ""
                return nil
            }
            statusText = "正在换取 Apple Developer 会话"
            return try await finish(result)
        } catch {
            statusText = ""
            errorMessage = error.localizedDescription
            return nil
        }
    }

    func submitSecondFactor(_ rawCode: String, anisetteServer: String) async -> IOSVMAppleSession? {
        guard !busy, let auth, let pendingLogin else { return nil }
        busy = true
        errorMessage = nil
        statusText = "正在验证两步验证码"
        defer { busy = false }
        do {
            let code = rawCode.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !code.isEmpty else { throw IOSVMAppleError("请输入验证码。") }
            try await auth.submitCode(code, result: pendingLogin, kind: secondFactor)
            let again = try await auth.login()
            if again.needsSecondFactor != nil {
                throw IOSVMAppleError("Apple 仍要求验证，请重新获取验证码后再试。")
            }
            return try await finish(again)
        } catch {
            statusText = ""
            errorMessage = error.localizedDescription
            return nil
        }
    }

    func resendSecondFactor() async {
        guard !busy, let auth, let pendingLogin else { return }
        busy = true
        errorMessage = nil
        statusText = "正在重新发送验证码"
        defer { busy = false }
        do { try await auth.requestCode(pendingLogin, kind: secondFactor) }
        catch { errorMessage = error.localizedDescription }
        statusText = ""
    }

    func reset() {
        awaitingSecondFactor = false
        pendingLogin = nil
        auth = nil
        anisette = nil
        statusText = ""
        errorMessage = nil
    }

    private func finish(_ result: IOSVMAppleGSAuth.LoginResult) async throws -> IOSVMAppleSession {
        guard let auth else { throw IOSVMAppleError("登录状态已失效，请重试。") }
        var session = try await auth.xcodeToken(result)
        session.keyTag = IOSVMHostIdentity.appleKeyTag(email: auth.email)
        guard IOSVMHostIdentity.appleKey(tag: session.keyTag, createIfMissing: true) != nil else {
            throw IOSVMAppleError("无法在设备钥匙串中创建 Apple ID 签名密钥。")
        }
        let anisette = self.anisette ?? auth.anisette
        let api = IOSVMAppleDeveloperAPI(session: session, anisette: anisette)
        let teams = try await api.teams()
        if let currentTeam = IOSVMHostRenewal.snapshot().embeddedProfile?.teamIdentifier,
           teams.contains(where: { ($0["teamId"] as? String) == currentTeam }) {
            session.teamID = currentTeam
        } else if teams.count == 1 {
            session.teamID = teams[0]["teamId"] as? String
        }
        if let previous = IOSVMAppleAccountStore.load(), previous.email.lowercased() == session.email.lowercased() {
            session.certificateDER = previous.certificateDER
        }
        IOSVMAppleAccountStore.save(session)
        awaitingSecondFactor = false
        pendingLogin = nil
        self.auth = nil
        self.anisette = nil
        return session
    }
}
