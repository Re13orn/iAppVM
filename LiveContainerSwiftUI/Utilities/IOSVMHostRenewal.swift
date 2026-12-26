import CryptoKit
import Foundation
import Security
#if canImport(UIKit)
import UIKit
#endif

/// Self-renewal rules and durable state for the iAppVM host bundle.
///
/// The host is not a normal Guest: it owns `com.testsec.iosvm` and its
/// `LiveProcess` extension has a second explicit App ID and provisioning
/// profile. Both profiles must be validated together before any signature is
/// replaced, and the 128 shared keychain groups used by Guest windows must be
/// restored verbatim.
enum IOSVMHostRenewal {
    static let maximumProfileBytes = 4 * 1024 * 1024
    static let maximumP12Bytes = 16 * 1024 * 1024
    static let warningWindow: TimeInterval = 3 * 86_400
    // Leave three days for the background task to run, retry after a
    // transient failure, and let the user unlock the phone for the final
    // system install prompt before the current profile expires.
    static let renewalWindow: TimeInterval = 3 * 86_400
    static let keychainGroupCount = 128

    enum Failure: LocalizedError {
        case invalid(String)

        var errorDescription: String? {
            switch self {
            case .invalid(let message): return message
            }
        }
    }

    struct Profile: Equatable {
        let name: String
        let identifier: String
        let teamIdentifier: String
        let applicationIdentifier: String
        let bundleIdentifier: String
        let expiration: Date
        let provisionedDevices: Set<String>
        let allDevices: Bool
        let developerCertificates: [Data]
        let getTaskAllow: Bool
        let keychainAccessGroups: [String]
        let hasNetworkExtension: Bool

        var isExpired: Bool { expiration <= Date() }
        var isWildcard: Bool { bundleIdentifier.hasSuffix(".*") }
        var appIdentifierPrefix: String {
            guard let dot = applicationIdentifier.firstIndex(of: ".") else { return teamIdentifier }
            return String(applicationIdentifier[..<dot])
        }
        var expiresWithinWarningWindow: Bool {
            let interval = expiration.timeIntervalSinceNow
            return interval > 0 && interval <= IOSVMHostRenewal.warningWindow
        }
    }

    enum MaterialState: String, Codable {
        case absent
        case present
        case invalid
    }

    struct StoredMaterial: Codable, Equatable {
        var state: MaterialState
        var hostProfileSHA256: String?
        var liveProcessProfileSHA256: String?
        var certificateSHA256: String?
        var updatedAt: Date
        var message: String?
    }

    struct HostSnapshot: Equatable {
        let bundleIdentifier: String
        let version: String
        let build: String
        let executable: String
        let embeddedProfile: Profile?
        let hasLiveProcessExtension: Bool
        let liveProcessIdentifier: String?
        let liveProcessProfile: Profile?
        let signedByAppleDevelopment: Bool
        let signedWithGetTaskAllow: Bool
    }

    struct RenewalPlan: Equatable {
        let bundleIdentifier: String
        let version: String
        let profileExpiration: Date
        let liveProcessExpiration: Date?
        let earliestExpiration: Date
        let shouldRenew: Bool
        let reason: String
        let canContinueWithoutNewProfile: Bool
    }

    /// For the Apple ID path, `keyTag` points at a non-exportable Keychain
    /// SecKey and only the public certificate/profile material is stored.
    /// Manual P12 import stores the encrypted P12 and its password in the
    /// Keychain so the fallback also survives a relaunch.
    struct HostMaterial {
        let p12: Data?
        let password: String?
        let inMemoryKey: SecKey?
        let keyTag: String?
        let certificateDER: Data
        let hostProfile: Data
        let liveProcessProfile: Data?
    }

    struct PreparedMaterial {
        let hostEntitlements: Data
        let hostProfile: Profile
        let liveProcessProfile: Profile?
    }

    // MARK: - Profile and bundle inspection

    private static func cmsContent(_ data: Data) throws -> Data {
        guard !data.isEmpty, data.count <= maximumProfileBytes else {
            throw Failure.invalid("描述文件为空或超过 4 MiB 限制。")
        }
        // The public iOS Security headers do not expose CMSDecoder on every
        // SDK. A provisioning profile's encapsulated content is bounded XML;
        // installd verifies the CMS signature again when the signed app is
        // installed.
        guard let start = data.range(of: Data("<?xml".utf8)),
              let end = data.range(of: Data("</plist>".utf8), options: [], in: start.lowerBound..<data.endIndex),
              end.upperBound > start.lowerBound,
              end.upperBound - start.lowerBound <= maximumProfileBytes else {
            throw Failure.invalid("描述文件不包含可读取的 XML plist。")
        }
        let xml = data.subdata(in: start.lowerBound..<end.upperBound)
        _ = try plistDictionary(xml)
        return xml
    }

    private static func plistDictionary(_ data: Data) throws -> [String: Any] {
        let value: Any
        do {
            value = try PropertyListSerialization.propertyList(from: data, format: nil)
        } catch {
            throw Failure.invalid("描述文件不是有效的 plist。")
        }
        guard let dictionary = value as? [String: Any] else {
            throw Failure.invalid("描述文件根节点不是字典。")
        }
        return dictionary
    }

    static func profileDictionary(_ profileData: Data) throws -> [String: Any] {
        try plistDictionary(cmsContent(profileData))
    }

    static func parseProfile(_ profileData: Data, now: Date = Date()) throws -> Profile {
        let dictionary = try profileDictionary(profileData)
        guard let entitlements = dictionary["Entitlements"] as? [String: Any],
              let team = (dictionary["TeamIdentifier"] as? [Any])?.first as? String,
              let applicationIdentifier = entitlements["application-identifier"] as? String,
              let expiration = dictionary["ExpirationDate"] as? Date,
              let certificates = dictionary["DeveloperCertificates"] as? [Data] else {
            throw Failure.invalid("描述文件缺少 TeamIdentifier、Entitlements、ExpirationDate 或 DeveloperCertificates。")
        }
        let bundleIdentifier: String
        if let dot = applicationIdentifier.firstIndex(of: ".") {
            bundleIdentifier = String(applicationIdentifier[applicationIdentifier.index(after: dot)...])
        } else {
            bundleIdentifier = applicationIdentifier
        }
        let devices = Set((dictionary["ProvisionedDevices"] as? [String])?.map { $0.uppercased() } ?? [])
        let allDevices = devices.isEmpty && (dictionary["ProvisionsAllDevices"] as? Bool == true)
        let keychainGroups = (entitlements["keychain-access-groups"] as? [String]) ?? []
        let networkTypes = (entitlements["com.apple.developer.networking.networkextension"] as? [String]) ?? []
        return Profile(
            name: (dictionary["Name"] as? String) ?? "未命名描述文件",
            identifier: (dictionary["UUID"] as? String) ?? (dictionary["Name"] as? String) ?? "",
            teamIdentifier: team,
            applicationIdentifier: applicationIdentifier,
            bundleIdentifier: bundleIdentifier,
            expiration: expiration,
            provisionedDevices: devices,
            allDevices: allDevices,
            developerCertificates: certificates,
            getTaskAllow: (entitlements["get-task-allow"] as? Bool) == true,
            keychainAccessGroups: keychainGroups,
            hasNetworkExtension: networkTypes.contains("packet-tunnel-provider")
        )
    }

    static func normalizedUDID(_ udid: String?) -> String? {
        guard let udid else { return nil }
        let normalized = udid
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "-", with: "")
            .uppercased()
        guard (normalized.count == 24 || normalized.count == 40),
              normalized.allSatisfy({ $0.isHexDigit }) else { return nil }
        return normalized
    }

    static func profileAllowsDevice(_ profile: Profile, udid: String?) -> Bool {
        if profile.allDevices { return true }
        guard let udid = normalizedUDID(udid) else { return false }
        return profile.provisionedDevices.contains { candidate in
            normalizedUDID(candidate) == udid
        }
    }

    static func profileMatchesCertificate(_ profile: Profile, certificateDER: Data) -> Bool {
        guard !certificateDER.isEmpty else { return false }
        return profile.developerCertificates.contains(certificateDER)
    }

    static func profileMatchesBundle(_ profile: Profile, bundleIdentifier: String) -> Bool {
        guard !bundleIdentifier.isEmpty else { return false }
        if profile.bundleIdentifier == bundleIdentifier { return true }
        if profile.bundleIdentifier.hasSuffix(".*") {
            let prefix = String(profile.bundleIdentifier.dropLast(2))
            return bundleIdentifier == prefix || bundleIdentifier.hasPrefix(prefix + ".")
        }
        return false
    }

    static func profileSupportsRenewal(_ profile: Profile, udid: String?, bundleIdentifier: String) -> Bool {
        !profile.isExpired &&
        profile.getTaskAllow &&
        profileMatchesBundle(profile, bundleIdentifier: bundleIdentifier) &&
        profileAllowsDevice(profile, udid: udid)
    }

    static func snapshot(bundle: Bundle = .main, now: Date = Date()) -> HostSnapshot {
        let info = (bundle.infoDictionary ?? [:]) as [String: Any]
        let bundleIdentifier = info["CFBundleIdentifier"] as? String ?? bundle.bundleIdentifier ?? ""
        let version = info["CFBundleShortVersionString"] as? String ?? "?"
        let build = info["CFBundleVersion"] as? String ?? "?"
        let executable = info["CFBundleExecutable"] as? String ?? ""
        let hostProfile = bundle.url(forResource: "embedded", withExtension: "mobileprovision")
            .flatMap { try? Data(contentsOf: $0) }
            .flatMap { try? parseProfile($0, now: now) }
        let liveProcess = bundle.builtInPlugInsURL?.appendingPathComponent("LiveProcess.appex")
        let liveProcessInfo = liveProcess.flatMap { Bundle(url: $0)?.infoDictionary }
        let liveProcessIdentifier = liveProcessInfo?["CFBundleIdentifier"] as? String
        let liveProcessProfile = liveProcess
            .flatMap { try? Data(contentsOf: $0.appendingPathComponent("embedded.mobileprovision")) }
            .flatMap { try? parseProfile($0, now: now) }
        return HostSnapshot(
            bundleIdentifier: bundleIdentifier,
            version: version,
            build: build,
            executable: executable,
            embeddedProfile: hostProfile,
            hasLiveProcessExtension: liveProcessInfo != nil,
            liveProcessIdentifier: liveProcessIdentifier,
            liveProcessProfile: liveProcessProfile,
            signedByAppleDevelopment: hostProfile != nil && (hostProfile?.getTaskAllow ?? false),
            signedWithGetTaskAllow: SigningProbe.hasGetTaskAllow(expectedBundleIdentifier: bundleIdentifier)
        )
    }

    // MARK: - Renewal state and entitlements

    static func plan(for snapshot: HostSnapshot, now: Date = Date()) -> RenewalPlan {
        guard let profile = snapshot.embeddedProfile else {
            return RenewalPlan(
                bundleIdentifier: snapshot.bundleIdentifier,
                version: snapshot.version,
                profileExpiration: .distantPast,
                liveProcessExpiration: nil,
                earliestExpiration: .distantPast,
                shouldRenew: true,
                reason: "未找到可读取的宿主描述文件，需要重新签名宿主。",
                canContinueWithoutNewProfile: false
            )
        }
        let extensionExpiration = snapshot.liveProcessProfile?.expiration
        let earliest = [profile.expiration, extensionExpiration].compactMap { $0 }.min() ?? profile.expiration
        let seconds = earliest.timeIntervalSince(now)
        let missingExtensionProfile = snapshot.hasLiveProcessExtension && snapshot.liveProcessProfile == nil
        let renew: Bool
        let reason: String
        if missingExtensionProfile {
            renew = true
            reason = "LiveProcess 缺少可读取的独立描述文件。"
        } else if seconds <= 0 {
            renew = true
            reason = "宿主或 LiveProcess 描述文件已过期。"
        } else if seconds <= renewalWindow {
            renew = true
            reason = "宿主或 LiveProcess 描述文件将在 \(max(1, Int(seconds / 86_400))) 天内到期。"
        } else {
            renew = false
            reason = "宿主描述文件仍然有效。"
        }
        return RenewalPlan(
            bundleIdentifier: snapshot.bundleIdentifier,
            version: snapshot.version,
            profileExpiration: profile.expiration,
            liveProcessExpiration: extensionExpiration,
            earliestExpiration: earliest,
            shouldRenew: renew,
            reason: reason,
            canContinueWithoutNewProfile: !renew
        )
    }

    static func sharedKeychainGroups(profile: Profile) -> [String]? {
        let prefix = profile.appIdentifierPrefix
        guard profile.keychainAccessGroups.contains(prefix + ".*") else { return nil }
        return (0..<keychainGroupCount).map { index in
            prefix + ".com.kdt.livecontainer.shared" + (index == 0 ? "" : ".\(index)")
        }
    }

    /// True when the currently running bundle already contains the exact
    /// provisioning profiles embedded in `ready`. Comparing profile UUIDs
    /// avoids discarding a freshly prepared package when Apple reissues a
    /// profile with the same expiration date, and still cleans up a package
    /// after it has been installed.
    static func readyPackageAlreadyInstalled(_ ready: IOSVMHostReadyPackage, snapshot: HostSnapshot) -> Bool {
        guard ready.bundleIdentifier == snapshot.bundleIdentifier,
              ready.version == snapshot.version,
              ready.build == snapshot.build else { return false }
        let hostInstalled: Bool
        if let identifier = ready.hostProfileIdentifier {
            hostInstalled = snapshot.embeddedProfile?.identifier == identifier
        } else {
            hostInstalled = (snapshot.embeddedProfile?.expiration ?? .distantPast) >= ready.hostExpiration
        }
        guard hostInstalled else { return false }
        if let identifier = ready.liveProcessProfileIdentifier {
            return snapshot.liveProcessProfile?.identifier == identifier
        }
        if ready.liveProcessExpiration == nil { return true }
        return (snapshot.liveProcessProfile?.expiration ?? .distantPast) >= (ready.liveProcessExpiration ?? .distantPast)
    }

    /// Builds the only extra entitlement the host needs. It starts from the
    /// profile's authorized entitlement dictionary and expands the wildcard
    /// keychain group into the exact 128 groups used by existing Guest data.
    static func prepareEntitlements(material: HostMaterial, snapshot: HostSnapshot, udid: String?) throws -> PreparedMaterial {
        let hostProfile = try parseProfile(material.hostProfile)
        let normalizedDevice = normalizedUDID(udid)
        if let current = snapshot.embeddedProfile,
           current.teamIdentifier != hostProfile.teamIdentifier ||
           current.appIdentifierPrefix != hostProfile.appIdentifierPrefix {
            throw Failure.invalid("新宿主描述文件的 Team/标识前缀（\(hostProfile.teamIdentifier)）与当前宿主（\(current.teamIdentifier)）不同，会更换钥匙串权限并失去现有 Guest 数据。请使用当前宿主所属 Team 的 Apple ID 或证书。")
        }
        guard profileSupportsRenewal(hostProfile, udid: normalizedDevice, bundleIdentifier: snapshot.bundleIdentifier) else {
            throw Failure.invalid("宿主描述文件已过期、未包含当前设备，或与宿主 Bundle ID 不匹配。")
        }
        guard profileMatchesCertificate(hostProfile, certificateDER: material.certificateDER) else {
            throw Failure.invalid("宿主描述文件不包含当前签名证书。")
        }
        guard let groups = sharedKeychainGroups(profile: hostProfile) else {
            throw Failure.invalid("宿主描述文件未授权 \(hostProfile.appIdentifierPrefix).* 钥匙串组，无法保留 Guest 数据。")
        }
        // Only this key needs to be layered over the profile-derived
        // entitlements. Keeping application-identifier out of the extra
        // dictionary also lets SayoCore derive the correct explicit App ID
        // separately for the host and for LiveProcess.
        let extraEntitlements: [String: Any] = ["keychain-access-groups": groups]

        var extensionProfile: Profile?
        if snapshot.hasLiveProcessExtension {
            guard let identifier = snapshot.liveProcessIdentifier,
                  let raw = material.liveProcessProfile else {
                throw Failure.invalid("宿主包含 LiveProcess，需要同时提供它的独立开发描述文件。")
            }
            let parsed = try parseProfile(raw)
            guard profileSupportsRenewal(parsed, udid: normalizedDevice, bundleIdentifier: identifier) else {
                throw Failure.invalid("LiveProcess 描述文件已过期、未包含当前设备，或 Bundle ID 不匹配。")
            }
            guard parsed.teamIdentifier == hostProfile.teamIdentifier else {
                throw Failure.invalid("宿主与 LiveProcess 描述文件不属于同一 Team。")
            }
            guard profileMatchesCertificate(parsed, certificateDER: material.certificateDER) else {
                throw Failure.invalid("LiveProcess 描述文件不包含当前签名证书。")
            }
            guard sharedKeychainGroups(profile: parsed) != nil else {
                throw Failure.invalid("LiveProcess 描述文件未授权共享钥匙串通配组。")
            }
            extensionProfile = parsed
        }
        let xml = try PropertyListSerialization.data(fromPropertyList: extraEntitlements, format: .xml, options: 0)
        return PreparedMaterial(hostEntitlements: xml, hostProfile: hostProfile, liveProcessProfile: extensionProfile)
    }

    // MARK: - Material store

    private static let service = "com.kapp.iOSVMHostRenewal"
    private static let materialAccount = "host-renewal-material-v2"
    private static let statusAccount = "host-renewal-status-v1"

    private static func query(account: String, service: String = service) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
    }

    static func saveKeychain(_ value: Data, account: String, service: String = service) throws {
        let base = query(account: account, service: service)
        let attributes: [String: Any] = [
            kSecValueData as String: value,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        let status = SecItemUpdate(base as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            var add = base
            add.merge(attributes) { _, new in new }
            guard SecItemAdd(add as CFDictionary, nil) == errSecSuccess else {
                throw Failure.invalid("无法把续签材料写入 Keychain。")
            }
        } else if status != errSecSuccess {
            throw Failure.invalid("无法更新 Keychain 中的续签材料（OSStatus \(status)）。")
        }
    }

    static func readKeychain(account: String, service: String = service) -> Data? {
        var query = query(account: account, service: service)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess else { return nil }
        return result as? Data
    }

    static func deleteKeychain(account: String, service: String = service) {
        SecItemDelete(query(account: account, service: service) as CFDictionary)
    }

    static func storedMaterial() -> HostMaterial? {
        if let data = readKeychain(account: materialAccount),
           let decoded = try? JSONDecoder().decode(MaterialPayload.self, from: data),
           let hostProfile = Data(base64Encoded: decoded.hostProfile),
           let certificate = Data(base64Encoded: decoded.certificateDER) {
            let liveProcess = decoded.liveProcessProfile.flatMap { Data(base64Encoded: $0) }
            return HostMaterial(
                p12: decoded.p12.flatMap { Data(base64Encoded: $0) },
                password: decoded.password,
                inMemoryKey: nil,
                keyTag: decoded.keyTag,
                certificateDER: certificate,
                hostProfile: hostProfile,
                liveProcessProfile: liveProcess
            )
        }
        return nil
    }

    static func removeMaterial() {
        SecItemDelete(query(account: materialAccount) as CFDictionary)
        SecItemDelete(query(account: statusAccount) as CFDictionary)
    }

    static func storeMaterial(_ material: HostMaterial) throws {
        guard material.hostProfile.count <= maximumProfileBytes,
              (material.liveProcessProfile?.count ?? 0) <= maximumProfileBytes else {
            throw Failure.invalid("描述文件超过 4 MiB 限制。")
        }
        let payload = MaterialPayload(
            p12: material.p12?.base64EncodedString(),
            password: material.password,
            keyTag: material.keyTag,
            certificateDER: material.certificateDER.base64EncodedString(),
            hostProfile: material.hostProfile.base64EncodedString(),
            liveProcessProfile: material.liveProcessProfile?.base64EncodedString()
        )
        let encoded = try JSONEncoder().encode(payload)
        try saveKeychain(encoded, account: materialAccount)
        let state = StoredMaterial(
            state: .present,
            hostProfileSHA256: sha256(material.hostProfile),
            liveProcessProfileSHA256: material.liveProcessProfile.map(sha256),
            certificateSHA256: sha256(material.certificateDER),
            updatedAt: Date(),
            message: nil
        )
        try saveKeychain(try JSONEncoder().encode(state), account: statusAccount)
    }

    static func recordStatus(_ state: MaterialState, message: String?) {
        let value = StoredMaterial(state: state, updatedAt: Date(), message: message)
        if let data = try? JSONEncoder().encode(value) {
            try? saveKeychain(data, account: statusAccount)
        }
    }

    static func status() -> StoredMaterial {
        if let data = readKeychain(account: statusAccount),
           let decoded = try? JSONDecoder().decode(StoredMaterial.self, from: data) {
            return decoded
        }
        return StoredMaterial(state: storedMaterial() == nil ? .absent : .present, updatedAt: Date())
    }

    static func validate(material: HostMaterial, snapshot: HostSnapshot, udid: String?) throws -> PreparedMaterial {
        try prepareEntitlements(material: material, snapshot: snapshot, udid: udid)
    }

    static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private struct MaterialPayload: Codable {
        let p12: String?
        let password: String?
        let keyTag: String?
        let certificateDER: String
        let hostProfile: String
        let liveProcessProfile: String?
    }

}

private enum SigningProbe {
    static func hasGetTaskAllow(expectedBundleIdentifier: String) -> Bool {
        #if os(iOS)
        let task = SecTaskCreateFromSelf(nil)
        guard let value = SecTaskCopyValueForEntitlement(task, "get-task-allow" as CFString, nil) else {
            return false
        }
        return (value.takeRetainedValue() as? NSNumber)?.boolValue == true
        #else
        guard let task = SecTaskCreateFromSelf(nil),
              let value = SecTaskCopyValueForEntitlement(task, "get-task-allow" as CFString, nil) else {
            return false
        }
        return (value as? NSNumber)?.boolValue == true
        #endif
    }
}
