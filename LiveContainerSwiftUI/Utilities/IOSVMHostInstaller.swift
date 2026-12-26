import AVFoundation
import Foundation
import Network
import Security
import UIKit

enum IOSVMHostLocalCA {
    static let caTag = Data("com.kapp.iosvm.host-renewal.localca".utf8)
    static let leafTag = Data("com.kapp.iosvm.host-renewal.localhost".utf8)
    static let leafLabel = "iOSVM local installer"
    static let certificateVersion = "v4"

    static var supportDirectory: URL {
        get throws {
            try IOSVMHostBundleSigner.outputDirectory()
        }
    }
    static var caFile: URL {
        ((try? supportDirectory) ?? FileManager.default.temporaryDirectory).appendingPathComponent("LocalCA.cer")
    }
    static var leafFile: URL {
        ((try? supportDirectory) ?? FileManager.default.temporaryDirectory).appendingPathComponent("localhost.cer")
    }

    static func key(tag: Data) -> SecKey? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassKey,
            kSecAttrApplicationTag as String: tag,
            kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
            kSecReturnRef as String: true
        ]
        var output: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &output) == errSecSuccess,
              let output, CFGetTypeID(output) == SecKeyGetTypeID() else { return nil }
        return unsafeBitCast(output, to: SecKey.self)
    }

    static func makeKey(tag: Data) throws -> SecKey {
        SecItemDelete([kSecClass as String: kSecClassKey, kSecAttrApplicationTag as String: tag] as CFDictionary)
        let attributes: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
            kSecAttrKeySizeInBits as String: 2048,
            kSecPrivateKeyAttrs as String: [
                kSecAttrIsPermanent as String: true,
                kSecAttrApplicationTag as String: tag,
                kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            ]
        ]
        var error: Unmanaged<CFError>?
        guard let key = SecKeyCreateRandomKey(attributes as CFDictionary, &error) else {
            throw IOSVMAppleError("无法创建本地安装证书私钥。")
        }
        return key
    }

    static func publicDER(_ key: SecKey) -> Data? {
        guard let publicKey = SecKeyCopyPublicKey(key) else { return nil }
        return SecKeyCopyExternalRepresentation(publicKey, nil) as Data?
    }

    static func sign(_ key: SecKey, _ data: Data) -> Data? {
        SecKeyCreateSignature(key, .rsaSignatureMessagePKCS1v15SHA256, data as CFData, nil) as Data?
    }

    static func buildCertificate(serial: UInt64, issuer: String, subject: String, days: Int,
                                 publicKey: Data, issuerPublicKey: Data, isCA: Bool,
                                 dns: String?, ip: String?, signer: SecKey) -> Data? {
        let now = Int64(Date().timeIntervalSince1970)
        var info = sayo_buf()
        let rc = publicKey.withUnsafeBytes { publicBytes in
            issuerPublicKey.withUnsafeBytes { issuerBytes in
                sayo_x509_tbs(serial, issuer, subject, "iOSVM", now - 86_400, now + Int64(days) * 86_400,
                              publicBytes.bindMemory(to: UInt8.self).baseAddress, publicKey.count,
                              issuerBytes.bindMemory(to: UInt8.self).baseAddress, issuerPublicKey.count,
                              isCA ? 1 : 0, dns, ip, &info)
            }
        }
        guard rc == 0, let infoPointer = info.data else {
            sayo_buf_free(&info)
            return nil
        }
        let infoData = Data(bytes: infoPointer, count: info.len)
        sayo_buf_free(&info)
        guard let signature = sign(signer, infoData) else { return nil }
        var certificate = sayo_buf()
        let finish = infoData.withUnsafeBytes { infoBytes in
            signature.withUnsafeBytes { signatureBytes in
                sayo_x509_finish(infoBytes.bindMemory(to: UInt8.self).baseAddress, infoData.count,
                                 signatureBytes.bindMemory(to: UInt8.self).baseAddress, signature.count, &certificate)
            }
        }
        defer { sayo_buf_free(&certificate) }
        guard finish == 0, let pointer = certificate.data else { return nil }
        return Data(bytes: pointer, count: certificate.len)
    }

    static func ensure() throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: caFile.path), fm.fileExists(atPath: leafFile.path),
           key(tag: caTag) != nil, key(tag: leafTag) != nil,
           let leaf = try? Data(contentsOf: leafFile),
           let details = certificateDetails(leaf),
           details.notAfter > Date().addingTimeInterval(7 * 86_400),
           (try? Data(contentsOf: leafFile.appendingPathExtension("version"))) == Data(certificateVersion.utf8) {
            return
        }
        let caKey: SecKey
        if let existing = key(tag: caTag), fm.fileExists(atPath: caFile.path) {
            caKey = existing
        } else {
            caKey = try makeKey(tag: caTag)
            guard let publicKey = publicDER(caKey),
                  let certificate = buildCertificate(
                    serial: UInt64(Date().timeIntervalSince1970),
                    issuer: "iOSVM Local Installer CA",
                    subject: "iOSVM Local Installer CA",
                    days: 3650, publicKey: publicKey, issuerPublicKey: publicKey,
                    isCA: true, dns: nil, ip: nil, signer: caKey) else {
                throw IOSVMAppleError("无法创建本地安装 CA。")
            }
            try certificate.write(to: caFile, options: .atomic)
        }
        let caCertificate = try Data(contentsOf: caFile)
        guard let caPublicKey = publicDER(caKey),
              let issuerName = certificateDetails(caCertificate)?.subject else {
            throw IOSVMAppleError("无法读取本地安装 CA。")
        }
        let leafKey = try makeKey(tag: leafTag)
        guard let leafPublicKey = publicDER(leafKey),
              let leaf = buildCertificate(
                serial: UInt64(Date().timeIntervalSince1970) + 1,
                issuer: issuerName, subject: "localhost", days: 365,
                publicKey: leafPublicKey, issuerPublicKey: caPublicKey, isCA: false,
                dns: "localhost", ip: "127.0.0.1", signer: caKey) else {
            throw IOSVMAppleError("无法创建本地 localhost 证书。")
        }
        try leaf.write(to: leafFile, options: .atomic)
        try Data(certificateVersion.utf8).write(to: leafFile.appendingPathExtension("version"), options: .atomic)
        SecItemDelete([kSecClass as String: kSecClassCertificate, kSecAttrLabel as String: leafLabel] as CFDictionary)
        guard let secCertificate = SecCertificateCreateWithData(nil, leaf as CFData) else {
            throw IOSVMAppleError("localhost 证书无效。")
        }
        let status = SecItemAdd([
            kSecClass as String: kSecClassCertificate,
            kSecValueRef as String: secCertificate,
            kSecAttrLabel as String: leafLabel
        ] as CFDictionary, nil)
        if status != errSecSuccess && status != errSecDuplicateItem {
            throw IOSVMAppleError("无法把 localhost 证书写入 Keychain（\(status)）。")
        }
    }

    static func identity() -> SecIdentity? {
        guard let leaf = try? Data(contentsOf: leafFile) else { return nil }
        let query: [String: Any] = [
            kSecClass as String: kSecClassIdentity,
            kSecReturnRef as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll
        ]
        var output: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &output) == errSecSuccess,
              let identities = output as? [Any] else { return nil }
        for item in identities {
            guard let identity = iosvmSecIdentity(from: item) else { continue }
            var certificate: SecCertificate?
            SecIdentityCopyCertificate(identity, &certificate)
            if let certificate, SecCertificateCopyData(certificate) as Data == leaf {
                return identity
            }
        }
        return nil
    }

    static func mobileConfig() -> Data? {
        guard let ca = try? Data(contentsOf: caFile) else { return nil }
        let inner: [String: Any] = [
            "PayloadType": "com.apple.security.root",
            "PayloadVersion": 1,
            "PayloadIdentifier": "com.testsec.iosvm.host-renewal.localca.cert",
            "PayloadUUID": UUID().uuidString,
            "PayloadDisplayName": "iOSVM 本地安装 CA",
            "PayloadDescription": "用于登录本地安装服务器的根证书。私钥不会离开此设备。",
            "PayloadCertificateFileName": "iOSVMLocalCA.cer",
            "PayloadContent": ca
        ]
        let outer: [String: Any] = [
            "PayloadType": "Configuration",
            "PayloadVersion": 1,
            "PayloadIdentifier": "com.testsec.iosvm.host-renewal.localca",
            "PayloadUUID": UUID().uuidString,
            "PayloadDisplayName": "iOSVM 本地安装证书",
            "PayloadOrganization": "iOSVM",
            "PayloadDescription": "让 iOSVM 从本机安装自己重新签名后的更新包。",
            "PayloadRemovalDisallowed": false,
            "PayloadContent": [inner]
        ]
        return try? PropertyListSerialization.data(fromPropertyList: outer, format: .xml, options: 0)
    }

    private static func certificateDetails(_ der: Data) -> (subject: String, notAfter: Date)? {
        var info = sayo_cert_info()
        let rc = der.withUnsafeBytes {
            sayo_cert_parse($0.bindMemory(to: UInt8.self).baseAddress, der.count, &info)
        }
        guard rc == 0 else { return nil }
        let subject = withUnsafeBytes(of: info.subject_cn) { bytes in
            String(cString: bytes.bindMemory(to: CChar.self).baseAddress!)
        }
        return (subject, Date(timeIntervalSince1970: TimeInterval(info.not_after)))
    }
}

struct IOSVMHostServedIPA {
    let ipa: URL
    let bundleIdentifier: String
    let version: String
    let title: String
    let icon: Data?
    let token: String
    let routePath: String
}

/// Builds and checks the stateless HTTPS manifest endpoint.
///
/// iOS's OTA installer on current releases is unreliable when the manifest
/// itself is served by the app over self-signed loopback HTTPS. The manifest
/// is tiny (~1 KB), so it is fetched from a public HTTPS endpoint instead,
/// while the signed IPA stays on the device and is downloaded from
/// `http://127.0.0.1`. No IPA bytes or Apple credentials leave the phone.
enum IOSVMOTAManifest {
    static let defaultServiceURL = "https://signa-ota.udidsign.com"
    static let serviceDefaultsKey = "IOSVMHostOTAManifestServiceURL"
    static let pathPrefix = "/install/"
    private static let queryAllowed = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"
    )

    static var configuredServiceURL: URL? {
        let raw = (UserDefaults.standard.string(forKey: serviceDefaultsKey) ?? defaultServiceURL)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let candidate = raw.isEmpty ? defaultServiceURL : raw
        guard let url = URL(string: candidate),
              url.scheme?.lowercased() == "https",
              let host = url.host, !host.isEmpty else { return nil }
        return url
    }

    static func setServiceURL(_ raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let candidate = trimmed.isEmpty ? defaultServiceURL : trimmed
        guard let url = URL(string: candidate),
              url.scheme?.lowercased() == "https",
              let host = url.host, !host.isEmpty else { return nil }
        UserDefaults.standard.set(candidate, forKey: serviceDefaultsKey)
        return url
    }

    static func buildManifestURL(service: URL, packageURL: URL, bundleIdentifier: String,
                                 version: String, title: String) -> URL? {
        let base = service.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let items: [(String, String)] = [
            ("url", packageURL.absoluteString),
            ("bundleId", bundleIdentifier),
            ("version", version),
            ("title", title)
        ]
        let query = items.compactMap { name, value -> String? in
            guard let encodedName = name.addingPercentEncoding(withAllowedCharacters: queryAllowed),
                  let encodedValue = value.addingPercentEncoding(withAllowedCharacters: queryAllowed) else {
                return nil
            }
            return "\(encodedName)=\(encodedValue)"
        }.joined(separator: "&")
        guard !query.isEmpty, let url = URL(string: "\(base)/manifest.plist?\(query)") else { return nil }
        return url
    }

    static func buildInstallURL(manifestURL: URL) -> URL? {
        guard let encoded = manifestURL.absoluteString.addingPercentEncoding(withAllowedCharacters: queryAllowed) else {
            return nil
        }
        return URL(string: "itms-services://?action=download-manifest&url=\(encoded)")
    }

    static func checkHealth(service: URL) async -> Bool {
        let base = service.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let url = URL(string: "\(base)/health") else { return false }
        var request = URLRequest(url: url)
        request.timeoutInterval = 8
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        guard let (data, response) = try? await session.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return false
        }
        return object["ok"] as? Bool == true
    }
}

/// Minimal loopback installer:
///
/// - plain HTTP serves the UDID profile and the signed IPA to installd;
/// - the OTA manifest is fetched from an external HTTPS service and points
///   back to a random loopback IPA path.
final class IOSVMHostInstallServer {
    static let shared = IOSVMHostInstallServer()
    static let httpsPort: UInt16 = 48_616
    static let httpPort: UInt16 = 48_617
    static let udidReceived = Notification.Name("IOSVMHostUDIDReceived")

    private let queue = DispatchQueue(label: "com.kapp.iosvm.host-installer")
    private let stateLock = NSRecursiveLock()
    private var plain: NWListener?
    private var served: IOSVMHostServedIPA?
    private var lastDownloadCompletedAt: Date?
    private var lastInstallOpenedAt: Date?
    private var player: AVAudioPlayer?
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    private var bytesSent: Int64 = 0
    private var keepAliveDeadline = Date.distantPast
    private var hasServedManifest = false
    private var eventLog: [String] = []
    /// System `installd` commonly probes with HEAD and Range before issuing the
    /// real GET. Keep a short-lived record so retries are visible in diagnostics.
    private var rangeRequests: [String] = []

    // Use the numeric loopback address so OTA never depends on resolver order
    // (localhost resolving to ::1 first while the listener accepts IPv4 only).
    var httpsBase: String { "https://127.0.0.1:\(Self.httpsPort)" }
    var httpBase: String { "http://127.0.0.1:\(Self.httpPort)" }

    /// All shared installer state is read and written through this helper.
    /// HTTP callbacks run on `queue` while `serve()`/`install()` are called
    /// from the main actor; touching the fields directly from either side is a
    /// data race. `stateLock` is recursive so nested helpers stay safe, but
    /// never perform network sends or file I/O inside the closure.
    private func withState<T>(_ body: () -> T) -> T {
        stateLock.lock()
        defer { stateLock.unlock() }
        return body()
    }

    private func currentBytesSent() -> Int64 {
        withState { bytesSent }
    }

    func start() throws {
        if withState({ plain != nil }) { return }
        stop()
        let plainParameters = NWParameters.tcp
        plainParameters.allowLocalEndpointReuse = true
        plainParameters.acceptLocalOnly = true
        guard let httpPort = NWEndpoint.Port(rawValue: Self.httpPort) else {
            throw IOSVMAppleError("本地 HTTP 端口无效。")
        }
        let plainListener = try NWListener(using: plainParameters, on: httpPort)
        plainListener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
        plainListener.stateUpdateHandler = { [weak self] state in
            self?.recordLocked("http listener \(state)")
        }
        plainListener.start(queue: queue)
        withState { plain = plainListener }
    }

    func stop() {
        let listener = withState { () -> NWListener? in
            let current = plain
            plain = nil
            return current
        }
        listener?.cancel()
        DispatchQueue.main.async { [weak self] in self?.keepAlive(false) }
    }

    func serve(_ value: IOSVMHostServedIPA) {
        stateLock.lock()
        served = value
        bytesSent = 0
        lastDownloadCompletedAt = nil
        lastInstallOpenedAt = nil
        hasServedManifest = false
        rangeRequests.removeAll()
        stateLock.unlock()
        recordLocked("served \(value.bundleIdentifier) \(value.version)")
    }

    private func recordLocked(_ message: String) {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let now = Date()
        let payload: [String: Any] = withState {
            eventLog.append("\(formatter.string(from: now)) \(message)")
            if eventLog.count > 160 { eventLog.removeFirst(eventLog.count - 160) }
            return [
                "updatedAt": formatter.string(from: now),
                "events": eventLog,
                "bytesSent": bytesSent,
                "hasServedManifest": hasServedManifest,
                "downloadCompleted": lastDownloadCompletedAt != nil,
                "pendingRanges": rangeRequests
            ]
        }
        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys]),
              let directory = try? IOSVMHostBundleSigner.outputDirectory() else { return }
        try? data.write(to: directory.appendingPathComponent("installer-diagnostics.json"),
                        options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    /// Multiple stages share the background task (CA profile, UDID profile,
    /// OTA download). A later stage extends the deadline instead of letting an
    /// earlier timer disable audio/background execution while IPA is in flight.
    private func extendKeepAlive(_ seconds: TimeInterval) {
        let deadline = Date().addingTimeInterval(seconds)
        keepAliveDeadline = max(keepAliveDeadline, deadline)
        keepAlive(true)
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in
            guard let self else { return }
            if Date() >= self.keepAliveDeadline { self.keepAlive(false) }
        }
    }

    func keepAlive(_ enabled: Bool) {
        DispatchQueue.main.async {
            if enabled {
                self.keepAliveDeadline = Date().addingTimeInterval(600)
                UIApplication.shared.isIdleTimerDisabled = true
                if self.backgroundTask == .invalid {
                    self.backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "iOSVM host install") { [weak self] in
                        self?.recordLocked("background task expiring")
                        if let task = self?.backgroundTask, task != .invalid {
                            UIApplication.shared.endBackgroundTask(task)
                        }
                        self?.backgroundTask = .invalid
                    }
                }
                if self.player == nil {
                    try? AVAudioSession.sharedInstance().setCategory(.playback, options: [.mixWithOthers])
                    try? AVAudioSession.sharedInstance().setActive(true)
                    if let player = try? AVAudioPlayer(data: Self.silentWAV()) {
                        player.numberOfLoops = -1
                        player.volume = 0
                        player.play()
                        self.player = player
                    }
                }
            } else {
                self.keepAliveDeadline = .distantPast
                UIApplication.shared.isIdleTimerDisabled = false
                self.player?.stop()
                self.player = nil
                try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
                if self.backgroundTask != .invalid {
                    UIApplication.shared.endBackgroundTask(self.backgroundTask)
                    self.backgroundTask = .invalid
                }
            }
        }
    }

    func serviceReady() async -> Bool {
        guard let url = URL(string: "\(httpBase)/ping") else { return false }
        var request = URLRequest(url: url)
        request.timeoutInterval = 4
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        guard let (data, response) = try? await session.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return false }
        return String(decoding: data, as: UTF8.self) == "ok"
    }

    func openCAPProfile() throws {
        try start()
        try IOSVMHostLocalCA.ensure()
        guard let url = URL(string: "\(httpBase)/ca.mobileconfig") else {
            throw IOSVMAppleError("无法打开本地证书配置。")
        }
        extendKeepAlive(240)
        UIApplication.shared.open(url)
    }

    func openUDIDProfile() throws {
        try start()
        guard let url = URL(string: "\(httpBase)/udid.mobileconfig") else {
            throw IOSVMAppleError("无法打开设备标识配置。")
        }
        extendKeepAlive(300)
        UIApplication.shared.open(url)
    }

    @MainActor
    func install(ipa: URL, bundleIdentifier: String, version: String, title: String) async throws {
        recordLocked("install requested for \(bundleIdentifier) \(version)")
        let (lastCompleted, servedBefore, completedBefore, openedBefore) = withState {
            (lastDownloadCompletedAt, hasServedManifest, lastDownloadCompletedAt == nil, lastInstallOpenedAt)
        }
        if let lastCompleted, Date().timeIntervalSince(lastCompleted) < 120 {
            throw IOSVMAppleError("iOS 已经下载了这个更新包。请直接点“安装更新”；如果系统安装器已关闭，请稍等片刻再试。")
        }
        if servedBefore, completedBefore, let openedBefore,
           Date().timeIntervalSince(openedBefore) < 45 {
            throw IOSVMAppleError("iOS 正在下载这个更新包，请等待系统安装提示。若已取消安装，可在两分钟后重试。")
        }
        try start()
        let ready = await serviceReady()
        recordLocked("local http probe \(ready)")
        guard ready else {
            throw IOSVMAppleError("本机下载服务未就绪，请关闭设置页面后重试。")
        }
        let useLocalManifest = CommandLine.arguments.contains("--iosvm-host-local-manifest")
        let token = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let routePath = "\(IOSVMOTAManifest.pathPrefix)\(token).ipa"
        let iconURL = Bundle.main.bundleURL.appendingPathComponent("AppIcon60x60@3x.png")
        let icon = try? Data(contentsOf: iconURL)
        serve(IOSVMHostServedIPA(
            ipa: ipa,
            bundleIdentifier: bundleIdentifier,
            version: version,
            title: title,
            icon: icon,
            token: token,
            routePath: routePath
        ))
        extendKeepAlive(600)
        guard let packageURL = URL(string: "\(httpBase)\(routePath)") else {
            throw IOSVMAppleError("无法生成安装链接。")
        }
        let manifestURL: URL
        if useLocalManifest {
            guard let local = URL(string: "\(httpBase)/manifest.plist?t=\(token)") else {
                throw IOSVMAppleError("无法生成安装链接。")
            }
            manifestURL = local
        } else {
            guard let manifestService = IOSVMOTAManifest.configuredServiceURL else {
                throw IOSVMAppleError("HTTPS 清单服务地址无效，请填写以 https:// 开头的地址。")
            }
            guard let built = IOSVMOTAManifest.buildManifestURL(
                service: manifestService,
                packageURL: packageURL,
                bundleIdentifier: bundleIdentifier,
                version: version,
                title: title
            ) else {
                throw IOSVMAppleError("无法生成安装链接。")
            }
            manifestURL = built
        }
        guard let installURL = IOSVMOTAManifest.buildInstallURL(manifestURL: manifestURL) else {
            throw IOSVMAppleError("无法生成安装链接。")
        }
        let packageProbe = await probePackage(packageURL)
        recordLocked("local package probe \(packageProbe)")
        guard packageProbe.hasPrefix("200 ") else {
            throw IOSVMAppleError("本机安装包地址无法访问（\(packageProbe)），请重试。")
        }
        if !useLocalManifest {
            let probe = await probeManifest(manifestURL, bundleIdentifier: bundleIdentifier)
            recordLocked("manifest probe \(probe)")
            guard probe.hasPrefix("200 "), probe.contains("bundle=true") else {
                throw IOSVMAppleError("无法从 HTTPS 清单服务读取安装清单（\(probe)）。请检查手机网络，或在设置中更换为可访问的兼容清单服务。")
            }
        }
        recordLocked("remote manifest \(manifestURL.absoluteString)")
        recordLocked("local package \(packageURL.absoluteString)")
        withState { lastInstallOpenedAt = Date() }
        await UIApplication.shared.open(installURL)
        recordLocked("itms-services opened; waiting for iOS manifest request")
    }

    private func probePackage(_ url: URL) async -> String {
        var request = URLRequest(url: url)
        request.httpMethod = "HEAD"
        request.timeoutInterval = 5
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        do {
            let (_, response) = try await session.data(for: request)
            let http = response as? HTTPURLResponse
            let length = http?.value(forHTTPHeaderField: "Content-Length") ?? "?"
            return "\(http?.statusCode ?? -1) content-length=\(length)"
        } catch {
            return "error=\(error.localizedDescription)"
        }
    }

    private func probeManifest(_ url: URL, bundleIdentifier: String) async -> String {
        var request = URLRequest(url: url)
        request.timeoutInterval = 10
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        do {
            let (data, response) = try await session.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? -1
            let bundleMatch = String(decoding: data, as: UTF8.self).contains(bundleIdentifier)
            return "\(status) bytes=\(data.count) bundle=\(bundleMatch)"
        } catch {
            return "error=\(error.localizedDescription)"
        }
    }

    // MARK: - HTTP

    private func accept(_ connection: NWConnection) {
        recordLocked("accepted connection")
        connection.start(queue: queue)
        receive(connection, buffer: Data())
    }

    private func receive(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, complete, error in
            guard let self else { return }
            var next = buffer
            if let data { next.append(data) }
            if let end = next.range(of: Data("\r\n\r\n".utf8)) {
                let head = String(decoding: next[..<end.lowerBound], as: UTF8.self)
                let body = next[end.upperBound...]
                let length = head.components(separatedBy: "\r\n")
                    .first { $0.lowercased().hasPrefix("content-length:") }
                    .flatMap { Int($0.split(separator: ":", maxSplits: 1).last?.trimmingCharacters(in: .whitespaces) ?? "") } ?? 0
                let boundedLength = min(max(length, 0), 2 * 1024 * 1024)
                if body.count >= boundedLength || complete || error != nil {
                    self.handle(connection, head: head, body: Data(body))
                    return
                }
            }
            if complete || error != nil || next.count > 2 * 1024 * 1024 { connection.cancel(); return }
            self.receive(connection, buffer: next)
        }
    }

    private func respond(_ connection: NWConnection, status: String, type: String, body: Data) {
        let header = "HTTP/1.1 \(status)\r\nContent-Type: \(type)\r\nContent-Length: \(body.count)\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n"
        var output = Data(header.utf8)
        output.append(body)
        connection.send(content: output, completion: .contentProcessed { _ in connection.cancel() })
    }

    private func handle(_ connection: NWConnection, head: String, body: Data) {
        let lines = head.components(separatedBy: "\r\n")
        let first = lines.first ?? ""
        let parts = first.split(separator: " ")
        guard parts.count >= 2 else { connection.cancel(); return }
        let method = String(parts[0]).uppercased()
        var requestHeaders: [String: String] = [:]
        for line in lines.dropFirst() {
            if let colon = line.firstIndex(of: ":") {
                let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                requestHeaders[name] = value
            }
        }
        let rangeHeader = requestHeaders["range"]
        let rawTarget = String(parts[1])
        let components = URLComponents(string: "http://localhost" + rawTarget)
        let path = components?.path ?? rawTarget
        let token = components?.queryItems?.first(where: { $0.name == "t" })?.value
        switch path {
        case "/ping":
            recordLocked("GET /ping")
            respond(connection, status: "200 OK", type: "text/plain", body: Data("ok".utf8))
        case "/ca.mobileconfig":
            if let data = IOSVMHostLocalCA.mobileConfig() {
                respond(connection, status: "200 OK", type: "application/x-apple-aspen-config", body: data)
            } else {
                respond(connection, status: "404 Not Found", type: "text/plain", body: Data())
            }
        case "/udid.mobileconfig":
            respond(connection, status: "200 OK", type: "application/x-apple-aspen-config", body: Self.udidProfile(base: httpBase))
        case "/udid/receive":
            receiveUDID(body)
            respond(connection, status: "200 OK", type: "text/html; charset=utf-8",
                    body: Data("<!doctype html><meta name='viewport' content='width=device-width,initial-scale=1'><p style='font:17px -apple-system;padding:32px'>设备标识已发送到 iOSVM，请返回 App。</p>".utf8))
        case "/manifest.plist":
            let current = withState { served }
            guard let current, token == current.token else {
                recordLocked("GET /manifest.plist token mismatch")
                respond(connection, status: "403 Forbidden", type: "text/plain", body: Data())
                return
            }
            withState { hasServedManifest = true }
            recordLocked("GET /manifest.plist")
            respond(connection, status: "200 OK", type: "text/xml", body: manifest(current))
        case "/icon.png":
            let current = withState { served }
            guard let current, token == current.token, let icon = current.icon else {
                respond(connection, status: "404 Not Found", type: "text/plain", body: Data())
                return
            }
            respond(connection, status: "200 OK", type: "image/png", body: icon)
        case "/app.ipa":
            let current = withState { served }
            guard let current, token == current.token else {
                recordLocked("GET /app.ipa token mismatch")
                respond(connection, status: "403 Forbidden", type: "text/plain", body: Data())
                return
            }
            recordLocked("GET /app.ipa")
            stream(current.ipa, over: connection, method: method, rangeHeader: rangeHeader)
        default:
            if let current = withState({ served }), path == current.routePath {
                if method != "HEAD" { withState { hasServedManifest = true } }
                recordLocked("\(method) \(path)\(rangeHeader.map { " range=\($0)" } ?? "")")
                stream(current.ipa, over: connection, method: method, rangeHeader: rangeHeader)
            } else {
                respond(connection, status: "404 Not Found", type: "text/plain", body: Data())
            }
        }
    }

    private func manifest(_ served: IOSVMHostServedIPA) -> Data {
        let object: [String: Any] = [
            "items": [[
                "assets": [
                    ["kind": "software-package", "url": "\(httpBase)\(served.routePath)"],
                    ["kind": "display-image", "url": "\(httpBase)/icon.png?t=\(served.token)"],
                    ["kind": "full-size-image", "url": "\(httpBase)/icon.png?t=\(served.token)"]
                ],
                "metadata": [
                    "bundle-identifier": served.bundleIdentifier,
                    "bundle-version": served.version,
                    "kind": "software",
                    "title": served.title
                ]
            ]]
        ]
        return (try? PropertyListSerialization.data(fromPropertyList: object, format: .xml, options: 0)) ?? Data()
    }

    private static func parseRange(_ raw: String, total: Int64) -> (start: Int64, end: Int64)? {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        guard trimmed.lowercased().hasPrefix("bytes="), total > 0 else { return nil }
        let spec = trimmed.dropFirst(6)
        guard !spec.contains(",") else { return nil }
        let parts = spec.split(separator: "-", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 2 else { return nil }
        let startText = parts[0].trimmingCharacters(in: .whitespaces)
        let endText = parts[1].trimmingCharacters(in: .whitespaces)
        if startText.isEmpty {
            guard let suffix = Int64(endText), suffix > 0 else { return nil }
            return (max(total - suffix, 0), total - 1)
        }
        guard let start = Int64(startText), start >= 0, start < total else { return nil }
        if endText.isEmpty { return (start, total - 1) }
        guard let requestedEnd = Int64(endText), requestedEnd >= start else { return nil }
        return (start, min(requestedEnd, total - 1))
    }

    private func stream(_ file: URL, over connection: NWConnection, method: String, rangeHeader: String?) {
        if method != "GET" && method != "HEAD" {
            respond(connection, status: "405 Method Not Allowed", type: "text/plain", body: Data())
            return
        }
        guard let handle = try? FileHandle(forReadingFrom: file) else {
            respond(connection, status: "404 Not Found", type: "text/plain", body: Data())
            return
        }
        let size = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.int64Value ?? 0
        var start: Int64 = 0
        var end: Int64 = max(size - 1, 0)
        var status = "200 OK"
        var contentRange: String?
        if let rangeHeader {
            guard let parsed = Self.parseRange(rangeHeader, total: size) else {
                try? handle.close()
                let response = "HTTP/1.1 416 Range Not Satisfiable\r\nAccept-Ranges: bytes\r\nContent-Range: bytes */\(size)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in connection.cancel() })
                return
            }
            start = parsed.start
            end = parsed.end
            status = "206 Partial Content"
            contentRange = "bytes \(start)-\(end)/\(size)"
        }
        let length = size == 0 ? 0 : (end - start + 1)
        var header = "HTTP/1.1 \(status)\r\nContent-Type: application/octet-stream\r\nAccept-Ranges: bytes\r\nContent-Length: \(length)\r\nCache-Control: no-store\r\nConnection: close\r\n"
        if let contentRange { header += "Content-Range: \(contentRange)\r\n" }
        header += "\r\n"
        try? handle.seek(toOffset: UInt64(start))
        if method == "GET", start == 0 { withState { bytesSent = 0 } }
        if method == "HEAD" || length == 0 {
            try? handle.close()
            // Cancel only after the header has been handed to the transport;
            // cancelling immediately can reset the socket before HEAD flushes.
            connection.send(content: Data(header.utf8), completion: .contentProcessed { _ in connection.cancel() })
            return
        }
        connection.send(content: Data(header.utf8), completion: .contentProcessed { _ in })
        var remaining = length
        func pump() {
            if remaining <= 0 {
                try? handle.close()
                connection.send(content: nil, contentContext: .finalMessage, isComplete: true,
                                completion: .contentProcessed { [weak self] _ in
                    connection.cancel()
                    guard let self else { return }
                    let completedAt = Date()
                    self.withState {
                        if end == size - 1 { self.lastDownloadCompletedAt = completedAt }
                    }
                    self.recordLocked("IPA stream completed \(self.currentBytesSent())")
                    DispatchQueue.main.async { self.extendKeepAlive(45) }
                })
                return
            }
            let chunk = (try? handle.read(upToCount: Int(min(Int64(1 << 18), remaining)))) ?? Data()
            if chunk.isEmpty {
                try? handle.close()
                connection.send(content: nil, contentContext: .finalMessage, isComplete: true,
                                completion: .contentProcessed { [weak self] _ in
                    connection.cancel()
                    self?.recordLocked("IPA stream ended early")
                    DispatchQueue.main.async { self?.extendKeepAlive(45) }
                })
                return
            }
            connection.send(content: chunk, completion: .contentProcessed { [weak self] error in
                if error != nil {
                    try? handle.close()
                    connection.cancel()
                    return
                }
                if let self {
                    self.withState { self.bytesSent += Int64(chunk.count) }
                }
                remaining -= Int64(chunk.count)
                pump()
            })
        }
        pump()
    }

    private func receiveUDID(_ body: Data) {
        let text = String(decoding: body, as: UTF8.self)
        guard let range = text.range(of: "<key>UDID</key>\\s*<string>[0-9A-Fa-f-]{20,50}</string>", options: .regularExpression) else { return }
        let piece = String(text[range])
        guard let valueRange = piece.range(of: "[0-9A-Fa-f-]{20,50}(?=</string>)", options: .regularExpression) else { return }
        guard let udid = IOSVMHostRenewal.normalizedUDID(String(piece[valueRange])) else { return }
        DispatchQueue.main.async {
            LCUtils.appGroupUserDefault.set(udid, forKey: "LCDeviceUDID")
            NotificationCenter.default.post(name: Self.udidReceived, object: nil, userInfo: ["udid": udid])
        }
    }

    private static func udidProfile(base: String) -> Data {
        let payload: [String: Any] = [
            "PayloadContent": ["URL": "\(base)/udid/receive", "DeviceAttributes": ["UDID"]],
            "PayloadOrganization": "iOSVM",
            "PayloadDisplayName": "iOSVM 设备标识",
            "PayloadDescription": "把当前设备的 UDID 发送给本机 iOSVM，用于登记开发设备。不会安装 App。",
            "PayloadIdentifier": "com.testsec.iosvm.host-renewal.udid",
            "PayloadUUID": UUID().uuidString,
            "PayloadType": "Profile Service",
            "PayloadVersion": 1
        ]
        return (try? PropertyListSerialization.data(fromPropertyList: payload, format: .xml, options: 0)) ?? Data()
    }

    private static func silentWAV() -> Data {
        let rate: UInt32 = 8_000
        let samples: UInt32 = rate
        var data = Data()
        func u32(_ value: UInt32) { var value = value.littleEndian; data.append(Data(bytes: &value, count: 4)) }
        func u16(_ value: UInt16) { var value = value.littleEndian; data.append(Data(bytes: &value, count: 2)) }
        data.append(Data("RIFF".utf8)); u32(36 + samples * 2); data.append(Data("WAVE".utf8))
        data.append(Data("fmt ".utf8)); u32(16); u16(1); u16(1); u32(rate); u32(rate * 2); u16(2); u16(16)
        data.append(Data("data".utf8)); u32(samples * 2)
        data.append(Data(count: Int(samples) * 2))
        return data
    }
}
