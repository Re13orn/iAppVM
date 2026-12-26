import CryptoKit
import Foundation
import Security

/// `as? SecIdentity` is diagnosed as an always-succeeding CF downcast, so
/// verify the CoreFoundation type ID explicitly before unwrapping.
func iosvmSecIdentity(from value: Any) -> SecIdentity? {
    let object = value as AnyObject
    guard CFGetTypeID(object) == SecIdentityGetTypeID() else { return nil }
    return unsafeBitCast(object, to: SecIdentity.self)
}

/// A host signing identity is deliberately never serialized as an exportable
/// P12 for Apple ID renewal. The RSA key stays in the device Keychain; only the
/// public certificate is carried with renewal metadata.
struct IOSVMHostIdentity {
    let key: SecKey
    let certificateDER: Data

    static func certificateDER(fromP12 data: Data, password: String) -> Data? {
        var items: CFArray?
        let status = SecPKCS12Import(data as CFData, [kSecImportExportPassphrase as String: password] as CFDictionary, &items)
        if status == errSecSuccess,
           let first = (items as? [[String: Any]])?.first,
           let identityRef = first[kSecImportItemIdentity as String],
           let identity = iosvmSecIdentity(from: identityRef) {
            var certificate: SecCertificate?
            SecIdentityCopyCertificate(identity, &certificate)
            if let certificate { return SecCertificateCopyData(certificate) as Data }
        }
        var cert = sayo_buf()
        var key = sayo_buf()
        defer {
            sayo_buf_free(&cert)
            if let pointer = key.data { memset(pointer, 0, key.len) }
            sayo_buf_free(&key)
        }
        let rc = data.withUnsafeBytes { raw in
            sayo_p12_parse(raw.bindMemory(to: UInt8.self).baseAddress, data.count, password, &cert, &key)
        }
        guard rc == 0, let pointer = cert.data else { return nil }
        return Data(bytes: pointer, count: cert.len)
    }

    static func load(material: IOSVMHostRenewal.HostMaterial) throws -> IOSVMHostIdentity {
        if let key = material.inMemoryKey {
            return IOSVMHostIdentity(key: key, certificateDER: material.certificateDER)
        }
        if let p12 = material.p12, let password = material.password {
            return try loadP12(p12, password: password)
        }
        guard let keyTag = material.keyTag else {
            throw IOSVMHostRenewal.Failure.invalid("续签材料缺少 Apple ID 密钥引用。")
        }
        guard let key = appleKey(tag: keyTag, createIfMissing: false) else {
            throw IOSVMHostRenewal.Failure.invalid("Keychain 中的 Apple ID 签名密钥已丢失，请重新登录 Apple ID。")
        }
        return IOSVMHostIdentity(key: key, certificateDER: material.certificateDER)
    }

    static func loadP12(_ data: Data, password: String) throws -> IOSVMHostIdentity {
        var items: CFArray?
        let status = SecPKCS12Import(data as CFData, [kSecImportExportPassphrase as String: password] as CFDictionary, &items)
        if status == errSecSuccess,
           let first = (items as? [[String: Any]])?.first,
           let identityRef = first[kSecImportItemIdentity as String],
           let identity = iosvmSecIdentity(from: identityRef) {
            var key: SecKey?
            var certificate: SecCertificate?
            SecIdentityCopyPrivateKey(identity, &key)
            SecIdentityCopyCertificate(identity, &certificate)
            guard let key, let certificate else {
                throw IOSVMHostRenewal.Failure.invalid("P12 中没有完整的证书与私钥。")
            }
            return IOSVMHostIdentity(key: key, certificateDER: SecCertificateCopyData(certificate) as Data)
        }
        if status == errSecAuthFailed {
            throw IOSVMHostRenewal.Failure.invalid("P12 密码错误。")
        }
        // OpenSSL 3 P12 files often use PBES2/AES and are rejected by
        // SecPKCS12Import on older iOS versions. The vendored engine reads
        // those bags directly.
        var cert = sayo_buf()
        var keyDer = sayo_buf()
        defer {
            sayo_buf_free(&cert)
            if let pointer = keyDer.data { memset(pointer, 0, keyDer.len) }
            sayo_buf_free(&keyDer)
        }
        let rc = data.withUnsafeBytes { raw in
            sayo_p12_parse(raw.bindMemory(to: UInt8.self).baseAddress, data.count, password, &cert, &keyDer)
        }
        if rc == -2 { throw IOSVMHostRenewal.Failure.invalid("P12 密码错误。") }
        guard rc == 0, let certPointer = cert.data, let keyPointer = keyDer.data else {
            throw IOSVMHostRenewal.Failure.invalid("无法读取 P12：" + String(cString: sayo_last_error()))
        }
        let certificate = Data(bytes: certPointer, count: cert.len)
        let privateKeyDER = Data(bytes: keyPointer, count: keyDer.len)
        let attributes: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
            kSecAttrKeyClass as String: kSecAttrKeyClassPrivate
        ]
        var error: Unmanaged<CFError>?
        guard let key = SecKeyCreateWithData(privateKeyDER as CFData, attributes as CFDictionary, &error) else {
            throw IOSVMHostRenewal.Failure.invalid("P12 中没有可用的 RSA 私钥。")
        }
        return IOSVMHostIdentity(key: key, certificateDER: certificate)
    }

    // MARK: - Long-lived Apple ID key

    private static let keyTagPrefix = "com.kapp.iOSVMHostRenewal.apple-key."

    static func appleKeyTag(email: String) -> String {
        let digest = SHA256.hash(data: Data(email.lowercased().utf8))
            .map { String(format: "%02x", $0) }.joined()
        return keyTagPrefix + digest
    }

    static func appleKey(tag: String, createIfMissing: Bool) -> SecKey? {
        let tagData = Data(tag.utf8)
        let query: [String: Any] = [
            kSecClass as String: kSecClassKey,
            kSecAttrApplicationTag as String: tagData,
            kSecAttrKeyClass as String: kSecAttrKeyClassPrivate,
            kSecReturnRef as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: CFTypeRef?
        if SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
           let result, CFGetTypeID(result) == SecKeyGetTypeID() {
            return unsafeBitCast(result, to: SecKey.self)
        }
        guard createIfMissing else { return nil }
        let privateAttributes: [String: Any] = [
            kSecAttrIsPermanent as String: true,
            kSecAttrApplicationTag as String: tagData,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            kSecAttrLabel as String: "iOSVM Host Renewal"
        ]
        let attributes: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
            kSecAttrKeySizeInBits as String: 2048,
            kSecPrivateKeyAttrs as String: privateAttributes
        ]
        var error: Unmanaged<CFError>?
        guard let key = SecKeyCreateRandomKey(attributes as CFDictionary, &error) else {
            return nil
        }
        return key
    }
}

struct IOSVMHostReadyPackage: Codable, Equatable {
    let id: String
    let ipaPath: String
    let bundleIdentifier: String
    let version: String
    let build: String
    let hostExpiration: Date
    let liveProcessExpiration: Date?
    let createdAt: Date
    let size: Int64
    let sha256: String
    let hasLiveProcess: Bool
    /// Provisioning profile UUIDs (not secrets) identify exactly which profile
    /// was embedded in this package. Optional so older ready.json still decodes.
    let hostProfileIdentifier: String?
    let liveProcessProfileIdentifier: String?

    init(id: String, ipaPath: String, bundleIdentifier: String, version: String, build: String,
         hostExpiration: Date, liveProcessExpiration: Date?, createdAt: Date, size: Int64,
         sha256: String, hasLiveProcess: Bool, hostProfileIdentifier: String? = nil,
         liveProcessProfileIdentifier: String? = nil) {
        self.id = id
        self.ipaPath = ipaPath
        self.bundleIdentifier = bundleIdentifier
        self.version = version
        self.build = build
        self.hostExpiration = hostExpiration
        self.liveProcessExpiration = liveProcessExpiration
        self.createdAt = createdAt
        self.size = size
        self.sha256 = sha256
        self.hasLiveProcess = hasLiveProcess
        self.hostProfileIdentifier = hostProfileIdentifier
        self.liveProcessProfileIdentifier = liveProcessProfileIdentifier
    }
}

/// Signs a disposable copy of the currently installed host. The installed
/// bundle is never modified in place; the result is an IPA handed to the local
/// HTTPS installer or exported as a manual fallback.
final class IOSVMHostBundleSigner {
    struct Progress: Equatable, Sendable {
        let stage: String
        let fraction: Double
    }

    fileprivate final class KeyBox: @unchecked Sendable {
        let key: SecKey
        init(_ key: SecKey) { self.key = key }
    }

    fileprivate final class ProgressBox: @unchecked Sendable {
        let handler: (Double, String) -> Void
        init(_ handler: @escaping (Double, String) -> Void) { self.handler = handler }
    }

    static func outputDirectory() throws -> URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let directory = support.appendingPathComponent("iOSVM/HostRenewal", isDirectory: true)
        if !FileManager.default.fileExists(atPath: directory.path) {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try? FileManager.default.setAttributes(
                [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                ofItemAtPath: directory.path
            )
        }
        return directory
    }

    private static func removeTemporaryArtifacts(at output: URL) {
        try? FileManager.default.removeItem(at: output.appendingPathComponent("Work"))
    }

    static func readyPackageURL() throws -> URL {
        try outputDirectory().appendingPathComponent("ready.json")
    }

    static func loadReadyPackage() -> IOSVMHostReadyPackage? {
        guard let url = try? readyPackageURL(),
              let data = try? Data(contentsOf: url),
              let package = try? JSONDecoder().decode(IOSVMHostReadyPackage.self, from: data) else { return nil }
        // Updates and devicectl installs may move the app to a new data
        // container while preserving its Library contents. The IPA lives next
        // to ready.json, so never depend on the old container UUID.
        let recorded = URL(fileURLWithPath: package.ipaPath)
        let resolved: URL
        if FileManager.default.fileExists(atPath: recorded.path) {
            resolved = recorded
        } else if let directory = try? outputDirectory() {
            let candidate = directory.appendingPathComponent(recorded.lastPathComponent)
            guard FileManager.default.fileExists(atPath: candidate.path) else { return nil }
            resolved = candidate
        } else {
            return nil
        }
        return IOSVMHostReadyPackage(
            id: package.id,
            ipaPath: resolved.path,
            bundleIdentifier: package.bundleIdentifier,
            version: package.version,
            build: package.build,
            hostExpiration: package.hostExpiration,
            liveProcessExpiration: package.liveProcessExpiration,
            createdAt: package.createdAt,
            size: package.size,
            sha256: package.sha256,
            hasLiveProcess: package.hasLiveProcess,
            hostProfileIdentifier: package.hostProfileIdentifier,
            liveProcessProfileIdentifier: package.liveProcessProfileIdentifier
        )
    }

    static func removeReadyPackage() {
        guard let url = try? readyPackageURL(),
              let package = try? JSONDecoder().decode(IOSVMHostReadyPackage.self, from: Data(contentsOf: url)) else { return }
        let recorded = URL(fileURLWithPath: package.ipaPath)
        try? FileManager.default.removeItem(at: recorded)
        if let directory = try? outputDirectory() {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(recorded.lastPathComponent))
        }
        try? FileManager.default.removeItem(at: url)
    }

    static func sign(
        material: IOSVMHostRenewal.HostMaterial,
        snapshot: IOSVMHostRenewal.HostSnapshot,
        udid: String,
        sourceApp: URL = Bundle.main.bundleURL,
        progress: @escaping (Progress) -> Void
    ) async throws -> IOSVMHostReadyPackage {
        guard let normalizedUDID = IOSVMHostRenewal.normalizedUDID(udid) else {
            throw IOSVMHostRenewal.Failure.invalid("设备 UDID 格式无效。")
        }
        let prepared = try IOSVMHostRenewal.validate(material: material, snapshot: snapshot, udid: normalizedUDID)
        let identity = try IOSVMHostIdentity.load(material: material)
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    let package = try signSynchronously(material: material, prepared: prepared,
                                                        identity: identity, snapshot: snapshot,
                                                        sourceApp: sourceApp, progress: progress)
                    continuation.resume(returning: package)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private static func signSynchronously(
        material: IOSVMHostRenewal.HostMaterial,
        prepared: IOSVMHostRenewal.PreparedMaterial,
        identity: IOSVMHostIdentity,
        snapshot: IOSVMHostRenewal.HostSnapshot,
        sourceApp: URL,
        progress: @escaping (Progress) -> Void
    ) throws -> IOSVMHostReadyPackage {
        let fm = FileManager.default
        let output = try outputDirectory()
        let work = output.appendingPathComponent("Work", isDirectory: true)
        let stage = work.appendingPathComponent("Stage", isDirectory: true)
        let payload = stage.appendingPathComponent("Payload", isDirectory: true)
        try? fm.removeItem(at: work)
        try fm.createDirectory(at: payload, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: work) }

        let stagedApp = payload.appendingPathComponent("iAppVM.app", isDirectory: true)
        progress(Progress(stage: "复制当前宿主", fraction: 0.02))
        try fm.copyItem(at: sourceApp, to: stagedApp)
        try makeWritable(stagedApp)

        if snapshot.hasLiveProcessExtension, let extensionProfile = material.liveProcessProfile {
            guard let identifier = snapshot.liveProcessIdentifier else {
                throw IOSVMHostRenewal.Failure.invalid("无法确定 LiveProcess 的 Bundle ID。")
            }
            let extensionURL = stagedApp.appendingPathComponent("PlugIns/LiveProcess.appex", isDirectory: true)
            guard fm.fileExists(atPath: extensionURL.path) else {
                throw IOSVMHostRenewal.Failure.invalid("当前宿主包中缺少 LiveProcess.appex。")
            }
            try extensionProfile.write(to: extensionURL.appendingPathComponent("embedded.mobileprovision"), options: .atomic)
            let extInfoURL = extensionURL.appendingPathComponent("Info.plist")
            guard let info = NSDictionary(contentsOf: extInfoURL),
                  info["CFBundleIdentifier"] as? String == identifier else {
                throw IOSVMHostRenewal.Failure.invalid("LiveProcess 的 Info.plist 与当前快照不一致。")
            }
        }

        let entitlementsURL = work.appendingPathComponent("host-entitlements.plist")
        try prepared.hostEntitlements.write(to: entitlementsURL, options: .atomic)

        progress(Progress(stage: "准备签名身份", fraction: 0.08))
        let chain = appleChain(identity.certificateDER)
        let keyBox = KeyBox(identity.key)
        let keyContext = Unmanaged.passRetained(keyBox).toOpaque()
        defer { Unmanaged<KeyBox>.fromOpaque(keyContext).release() }
        let progressBox = ProgressBox { fraction, stage in
            progress(Progress(stage: stageName(stage), fraction: 0.12 + max(0, min(1, fraction)) * 0.72))
        }
        let progressContext = Unmanaged.passRetained(progressBox).toOpaque()
        defer { Unmanaged<ProgressBox>.fromOpaque(progressContext).release() }

        let certificatePointer = UnsafeMutablePointer<UInt8>.allocate(capacity: max(identity.certificateDER.count, 1))
        identity.certificateDER.copyBytes(to: certificatePointer, count: identity.certificateDER.count)
        defer { certificatePointer.deallocate() }
        let chainPointers = UnsafeMutablePointer<UnsafePointer<UInt8>?>.allocate(capacity: max(chain.count, 1))
        let chainLengths = UnsafeMutablePointer<Int>.allocate(capacity: max(chain.count, 1))
        var chainBuffers: [UnsafeMutablePointer<UInt8>] = []
        for (index, certificate) in chain.enumerated() {
            let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: certificate.count)
            certificate.copyBytes(to: buffer, count: certificate.count)
            chainBuffers.append(buffer)
            chainPointers[index] = UnsafePointer(buffer)
            chainLengths[index] = certificate.count
        }
        defer {
            chainBuffers.forEach { $0.deallocate() }
            chainPointers.deallocate()
            chainLengths.deallocate()
        }
        var cIdentity = sayo_identity(
            cert_der: UnsafePointer(certificatePointer),
            cert_len: identity.certificateDER.count,
            chain_der: chainPointers,
            chain_len: UnsafePointer(chainLengths),
            chain_count: chain.count,
            sign: iosvmSayoSignThunk,
            sign_ctx: keyContext
        )

        guard let bundleID = strdup(snapshot.bundleIdentifier) else {
            throw IOSVMHostRenewal.Failure.invalid("无法准备签名参数。")
        }
        guard let entitlementsPath = strdup(entitlementsURL.path) else {
            free(bundleID)
            throw IOSVMHostRenewal.Failure.invalid("无法准备签名参数。")
        }
        defer {
            free(bundleID)
            free(entitlementsPath)
        }
        var options = sayo_sign_options()
        options.bundle_id = UnsafePointer(bundleID)
        options.entitlements_xml_path = UnsafePointer(entitlementsPath)
        options.keep_plugins = 1
        options.compression_level = 6

        progress(Progress(stage: "重新签名宿主与扩展", fraction: 0.12))
        let rc = stagedApp.path.withCString { appPath in
            material.hostProfile.withUnsafeBytes { raw in
                sayo_sign_app(appPath, raw.bindMemory(to: UInt8.self).baseAddress, material.hostProfile.count,
                              &cIdentity, &options, iosvmSayoProgressThunk, progressContext)
            }
        }
        guard rc == 0 else {
            throw IOSVMHostRenewal.Failure.invalid("宿主签名失败：" + String(cString: sayo_last_error()))
        }

        progress(Progress(stage: "验证签名结果", fraction: 0.86))
        try verifySignedBundle(stagedApp, expectedHost: snapshot, prepared: prepared)

        let id = UUID().uuidString
        let ipa = output.appendingPathComponent("iOSVM-\(id).ipa")
        var committedPackage = false
        defer {
            if !committedPackage { try? fm.removeItem(at: ipa) }
        }
        progress(Progress(stage: "生成可安装 IPA", fraction: 0.9))
        let zipRC = sayo_zip_dir(stage.path, ipa.path, 6, nil, nil)
        guard zipRC == 0 else {
            throw IOSVMHostRenewal.Failure.invalid("生成 IPA 失败：" + String(cString: sayo_last_error()))
        }
        let attributes = try fm.attributesOfItem(atPath: ipa.path)
        let size = (attributes[.size] as? NSNumber)?.int64Value ?? 0
        let data = try Data(contentsOf: ipa, options: .mappedIfSafe)
        let oldReady = loadReadyPackage()
        let package = IOSVMHostReadyPackage(
            id: id,
            ipaPath: ipa.path,
            bundleIdentifier: snapshot.bundleIdentifier,
            version: snapshot.version,
            build: snapshot.build,
            hostExpiration: prepared.hostProfile.expiration,
            liveProcessExpiration: prepared.liveProcessProfile?.expiration,
            createdAt: Date(),
            size: size,
            sha256: IOSVMHostRenewal.sha256(data),
            hasLiveProcess: snapshot.hasLiveProcessExtension,
            hostProfileIdentifier: prepared.hostProfile.identifier,
            liveProcessProfileIdentifier: prepared.liveProcessProfile?.identifier
        )
        try JSONEncoder().encode(package).write(to: try readyPackageURL(),
                                               options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        committedPackage = true
        if let oldReady, oldReady.ipaPath != ipa.path {
            try? fm.removeItem(atPath: oldReady.ipaPath)
        }
        // Clean IPAs orphaned by an earlier crash between zip creation and
        // ready.json commit. Only the package referenced by ready.json stays.
        if let leftovers = try? fm.contentsOfDirectory(at: output, includingPropertiesForKeys: nil) {
            for url in leftovers
            where url.lastPathComponent.hasPrefix("iOSVM-") && url.pathExtension == "ipa"
                && url.lastPathComponent != ipa.lastPathComponent {
                try? fm.removeItem(at: url)
            }
        }
        removeTemporaryArtifacts(at: output)
        progress(Progress(stage: "已生成待安装包", fraction: 1))
        return package
    }

    private static func verifySignedBundle(_ app: URL, expectedHost: IOSVMHostRenewal.HostSnapshot,
                                           prepared: IOSVMHostRenewal.PreparedMaterial) throws {
        let hostProfileData = try Data(contentsOf: app.appendingPathComponent("embedded.mobileprovision"))
        let host = try IOSVMHostRenewal.parseProfile(hostProfileData)
        guard host.teamIdentifier == prepared.hostProfile.teamIdentifier,
              host.identifier == prepared.hostProfile.identifier,
              host.getTaskAllow,
              IOSVMHostRenewal.profileMatchesBundle(host, bundleIdentifier: expectedHost.bundleIdentifier) else {
            throw IOSVMHostRenewal.Failure.invalid("签名后的宿主描述文件校验失败。")
        }
        guard let info = NSDictionary(contentsOf: app.appendingPathComponent("Info.plist")),
              info["CFBundleIdentifier"] as? String == expectedHost.bundleIdentifier,
              info["CFBundleVersion"] as? String == expectedHost.build else {
            throw IOSVMHostRenewal.Failure.invalid("签名后的宿主 Info.plist 被意外修改。")
        }
        guard FileManager.default.fileExists(atPath: app.appendingPathComponent("_CodeSignature/CodeResources").path) else {
            throw IOSVMHostRenewal.Failure.invalid("签名结果缺少 CodeResources。")
        }
        if expectedHost.hasLiveProcessExtension {
            let extensionURL = app.appendingPathComponent("PlugIns/LiveProcess.appex", isDirectory: true)
            guard FileManager.default.fileExists(atPath: extensionURL.appendingPathComponent("_CodeSignature/CodeResources").path),
                  FileManager.default.fileExists(atPath: extensionURL.appendingPathComponent("embedded.mobileprovision").path) else {
                throw IOSVMHostRenewal.Failure.invalid("签名后的 LiveProcess 缺少独立签名或描述文件。")
            }
        }
    }

    private static func makeWritable(_ root: URL) throws {
        let fm = FileManager.default
        var isDirectory: ObjCBool = false
        if fm.fileExists(atPath: root.path, isDirectory: &isDirectory), !isDirectory.boolValue {
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
            return
        }
        let enumerator = fm.enumerator(at: root, includingPropertiesForKeys: [.isDirectoryKey], options: [])
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
        while let url = enumerator?.nextObject() as? URL {
            let values = try url.resourceValues(forKeys: [.isDirectoryKey])
            try fm.setAttributes([.posixPermissions: values.isDirectory == true ? 0o700 : 0o755],
                                 ofItemAtPath: url.path)
        }
    }

    private static func appleChain(_ leaf: Data) -> [Data] {
        var pointers = [UnsafePointer<UInt8>?](repeating: nil, count: 8)
        var lengths = [Int](repeating: 0, count: 8)
        let count = leaf.withUnsafeBytes { raw in
            sayo_apple_chain(raw.bindMemory(to: UInt8.self).baseAddress, leaf.count, &pointers, &lengths, 8)
        }
        return (0..<count).compactMap { index in
            guard let pointer = pointers[index] else { return nil }
            return Data(bytes: pointer, count: lengths[index])
        }
    }

    private static func stageName(_ stage: String) -> String {
        switch stage {
        case "prepare": return "解析描述文件"
        case "inject": return "准备扩展"
        case "sign": return "写入代码签名"
        default: return stage.isEmpty ? "签名" : stage
        }
    }
}

private let iosvmSayoSignThunk: sayo_rsa_sign_fn = { context, message, length, output in
    guard let context, let message, let output else { return -1 }
    let box = Unmanaged<IOSVMHostBundleSigner.KeyBox>.fromOpaque(context).takeUnretainedValue()
    let data = Data(bytes: message, count: length)
    var error: Unmanaged<CFError>?
    guard let signature = SecKeyCreateSignature(box.key, .rsaSignatureMessagePKCS1v15SHA256, data as CFData, &error) as Data? else {
        return -1
    }
    sayo_buf_init(output)
    return signature.withUnsafeBytes { raw in
        sayo_buf_append(output, raw.baseAddress, signature.count)
    }
}

private let iosvmSayoProgressThunk: sayo_progress_fn = { context, fraction, stage in
    guard let context else { return }
    let box = Unmanaged<IOSVMHostBundleSigner.ProgressBox>.fromOpaque(context).takeUnretainedValue()
    box.handler(fraction, stage.map { String(cString: $0) } ?? "")
}
