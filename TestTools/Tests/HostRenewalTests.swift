import Foundation

@main
struct HostRenewalTests {
    private static let team = "TESTTEAM01"
    private static let certificate = Data((0..<64).map { UInt8($0) })
    private static let udid = "00008110-001234567890001E"
    private static let now = Date(timeIntervalSince1970: 1_800_000_000)

    static func require(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
        if try !condition() {
            throw NSError(domain: "HostRenewalTests", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: message])
        }
    }

    static func profile(bundleID: String, expiration: Date, team: String = team,
                        certificate: Data = certificate, includesDevice: Bool = true,
                        keychainGroups: [String]? = nil, uuid: String = UUID().uuidString) throws -> Data {
        let entitlements: [String: Any] = [
            "application-identifier": "\(team).\(bundleID)",
            "com.apple.developer.team-identifier": team,
            "get-task-allow": true,
            "keychain-access-groups": keychainGroups ?? ["\(team).*"]
        ]
        let plist: [String: Any] = [
            "Name": "Host Renewal Test",
            "TeamIdentifier": [team],
            "UUID": uuid,
            "ExpirationDate": expiration,
            "CreationDate": now,
            "Platform": ["iOS"],
            "Entitlements": entitlements,
            "DeveloperCertificates": [certificate],
            "ProvisionedDevices": includesDevice ? [udid] : []
        ]
        let xml = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        // Real profiles are CMS-wrapped. A byte prefix and suffix ensures the
        // parser extracts only the bounded XML payload.
        var wrapped = Data("CMS-PREFIX".utf8)
        wrapped.append(xml)
        wrapped.append(Data("CMS-TRAILER".utf8))
        return wrapped
    }

    static func snapshot(hostProfile: Data?, extensionProfile: Data?) throws -> IOSVMHostRenewal.HostSnapshot {
        let host = try hostProfile.map { try IOSVMHostRenewal.parseProfile($0, now: now) }
        let ext = try extensionProfile.map { try IOSVMHostRenewal.parseProfile($0, now: now) }
        return IOSVMHostRenewal.HostSnapshot(
            bundleIdentifier: "com.testsec.iosvm",
            version: "3.8.46",
            build: "3.8.46",
            executable: "LiveContainer",
            embeddedProfile: host,
            hasLiveProcessExtension: extensionProfile != nil,
            liveProcessIdentifier: extensionProfile == nil ? nil : "com.testsec.iosvm.LiveProcess",
            liveProcessProfile: ext,
            signedByAppleDevelopment: true,
            signedWithGetTaskAllow: true
        )
    }

    static func main() throws {
        setbuf(stdout, nil)

        // CMS extraction and basic profile matching.
        let future = now.addingTimeInterval(5 * 86_400)
        let hostData = try profile(bundleID: "com.testsec.iosvm", expiration: future)
        let extensionData = try profile(bundleID: "com.testsec.iosvm.LiveProcess", expiration: future)
        let parsed = try IOSVMHostRenewal.parseProfile(hostData, now: now)
        try require(parsed.bundleIdentifier == "com.testsec.iosvm", "profile parsed the wrong bundle ID")
        try require(IOSVMHostRenewal.profileMatchesBundle(parsed, bundleIdentifier: "com.testsec.iosvm"), "exact bundle match failed")
        try require(!IOSVMHostRenewal.profileMatchesBundle(parsed, bundleIdentifier: "com.testsec.iosvm.LiveProcess"), "host profile matched its extension")
        let wildcard = try IOSVMHostRenewal.parseProfile(
            profile(bundleID: "com.testsec.*", expiration: future), now: now)
        try require(IOSVMHostRenewal.profileMatchesBundle(wildcard, bundleIdentifier: "com.testsec.iosvm.LiveProcess"),
                    "wildcard bundle match failed")
        try require(IOSVMHostRenewal.normalizedUDID(udid) == udid.replacingOccurrences(of: "-", with: ""),
                    "UDID normalization failed")
        try require(IOSVMHostRenewal.normalizedUDID("not-a-udid") == nil, "invalid UDID accepted")
        try require(IOSVMHostRenewal.profileAllowsDevice(parsed, udid: udid), "registered device rejected")
        try require(!IOSVMHostRenewal.profileAllowsDevice(parsed, udid: "00008110-0012345678900099"),
                    "unregistered device accepted")
        let legacyClient = "<MacBookPro13,3> <Mac OS X;10.12.6;16G29> <com.apple.AuthKit/1 (com.apple.akd/1.0)>"
        let modernClient = IOSVMAppleAnisette.modernizeClientInfo(legacyClient)
        try require(modernClient == "<MacBookPro13,3> <Mac OS X;26.6;25F84> <com.apple.AuthKit/1 (com.apple.akd/1.0)>",
                    "modern Anisette client info did not preserve the model")
        try require(IOSVMAppleAnisette.modernizeClientInfo("<Mac15,7> <macOS;27.0;26A5378j> <com.apple.AuthKit/1>")
                    == "<Mac15,7> <Mac OS X;26.6;25F84> <com.apple.AuthKit/1>",
                    "macOS label was not normalized")
        let authError = IOSVMAppleGSAuth.grandSlamError(["ec": -29004, "em": "mismatch"])
        try require(authError?.code == -29004 && authError?.localizedDescription.contains("-29004") == true,
                    "GrandSlam error code was lost")

        // Expiration states.
        let expiredSnapshot = try snapshot(
            hostProfile: profile(bundleID: "com.testsec.iosvm", expiration: now.addingTimeInterval(-60)),
            extensionProfile: nil)
        try require(IOSVMHostRenewal.plan(for: expiredSnapshot, now: now).shouldRenew, "expired profile did not request renewal")
        let soonSnapshot = try snapshot(
            hostProfile: profile(bundleID: "com.testsec.iosvm", expiration: now.addingTimeInterval(36_000)),
            extensionProfile: nil)
        try require(IOSVMHostRenewal.plan(for: soonSnapshot, now: now).shouldRenew, "profile inside renewal window did not request renewal")
        let healthySnapshot = try snapshot(hostProfile: hostData, extensionProfile: nil)
        try require(!IOSVMHostRenewal.plan(for: healthySnapshot, now: now).shouldRenew, "healthy profile requested renewal")

        // A freshly prepared package must not be treated as installed just
        // because Apple reissued a profile with the same expiration date.
        let identifiedHost = try profile(bundleID: "com.testsec.iosvm", expiration: future, uuid: "PROFILE-HOST-A")
        let identifiedExtension = try profile(bundleID: "com.testsec.iosvm.LiveProcess", expiration: future,
                                             uuid: "PROFILE-EXT-A")
        let identifiedSnapshot = try snapshot(hostProfile: identifiedHost, extensionProfile: identifiedExtension)
        func ready(hostID: String?, extensionID: String?, hostExpiration: Date = future,
                   version: String = "3.8.46") -> IOSVMHostReadyPackage {
            IOSVMHostReadyPackage(
                id: "test", ipaPath: "/tmp/test.ipa", bundleIdentifier: "com.testsec.iosvm",
                version: version, build: "3.8.46", hostExpiration: hostExpiration,
                liveProcessExpiration: future, createdAt: now, size: 1, sha256: "x",
                hasLiveProcess: true, hostProfileIdentifier: hostID,
                liveProcessProfileIdentifier: extensionID)
        }
        try require(IOSVMHostRenewal.readyPackageAlreadyInstalled(
            ready(hostID: "PROFILE-HOST-A", extensionID: "PROFILE-EXT-A"), snapshot: identifiedSnapshot),
                    "installed ready package was not recognized by profile UUID")
        try require(!IOSVMHostRenewal.readyPackageAlreadyInstalled(
            ready(hostID: "PROFILE-HOST-B", extensionID: "PROFILE-EXT-A"), snapshot: identifiedSnapshot),
                    "reissued profile with the same expiration was discarded as already installed")
        try require(!IOSVMHostRenewal.readyPackageAlreadyInstalled(
            ready(hostID: "PROFILE-HOST-A", extensionID: "PROFILE-EXT-B"), snapshot: identifiedSnapshot),
                    "extension profile UUID mismatch was ignored")
        try require(!IOSVMHostRenewal.readyPackageAlreadyInstalled(
            ready(hostID: "PROFILE-HOST-A", extensionID: "PROFILE-EXT-A", version: "3.8.45"), snapshot: identifiedSnapshot),
                    "different bundle version was treated as installed")
        try require(IOSVMHostRenewal.readyPackageAlreadyInstalled(
            ready(hostID: nil, extensionID: nil), snapshot: identifiedSnapshot),
                    "legacy ready package expiration fallback failed")
        try require(!IOSVMHostRenewal.readyPackageAlreadyInstalled(
            ready(hostID: nil, extensionID: nil, hostExpiration: future.addingTimeInterval(60)), snapshot: identifiedSnapshot),
                    "legacy ready package newer than installed was treated as installed")

        // Host and extension require independent profiles, but one team and
        // certificate. Prepare the 128 exact keychain groups from the wildcard.
        let prepared = try IOSVMHostRenewal.prepareEntitlements(
            material: IOSVMHostRenewal.HostMaterial(
                p12: nil, password: nil, inMemoryKey: nil, keyTag: nil, certificateDER: certificate,
                hostProfile: hostData, liveProcessProfile: extensionData),
            snapshot: try snapshot(hostProfile: hostData, extensionProfile: extensionData),
            udid: udid)
        try require(prepared.hostProfile.teamIdentifier == team, "wrong host team")
        try require(prepared.liveProcessProfile?.bundleIdentifier == "com.testsec.iosvm.LiveProcess",
                    "extension profile was not selected independently")
        let entitlements = try PropertyListSerialization.propertyList(from: prepared.hostEntitlements, format: nil) as? [String: Any]
        let groups = entitlements?["keychain-access-groups"] as? [String] ?? []
        try require(groups.count == 128, "keychain groups were not expanded to 128")
        try require(groups.first == "\(team).com.kdt.livecontainer.shared" &&
                    groups.last == "\(team).com.kdt.livecontainer.shared.127",
                    "keychain group naming changed")
        try require(entitlements?["application-identifier"] == nil,
                    "extra host entitlements must not override LiveProcess App ID")

        let wrongTeamExtension = try profile(bundleID: "com.testsec.iosvm.LiveProcess", expiration: future, team: "OTHERTEAM1")
        let wrongTeamHost = try profile(bundleID: "com.testsec.iosvm", expiration: future, team: "OTHERTEAM1")
        do {
            _ = try IOSVMHostRenewal.prepareEntitlements(
                material: IOSVMHostRenewal.HostMaterial(
                    p12: nil, password: nil, inMemoryKey: nil, keyTag: nil, certificateDER: certificate,
                    hostProfile: wrongTeamHost, liveProcessProfile: extensionData),
                snapshot: try snapshot(hostProfile: hostData, extensionProfile: extensionData),
                udid: udid)
            throw NSError(domain: "HostRenewalTests", code: 5)
        } catch let error as IOSVMHostRenewal.Failure {
            try require(error.localizedDescription.contains("钥匙串"), "wrong host Team produced the wrong error")
        }
        do {
            _ = try IOSVMHostRenewal.prepareEntitlements(
                material: IOSVMHostRenewal.HostMaterial(
                    p12: nil, password: nil, inMemoryKey: nil, keyTag: nil, certificateDER: certificate,
                    hostProfile: hostData, liveProcessProfile: wrongTeamExtension),
                snapshot: try snapshot(hostProfile: hostData, extensionProfile: wrongTeamExtension),
                udid: udid)
            throw NSError(domain: "HostRenewalTests", code: 2)
        } catch let error as IOSVMHostRenewal.Failure {
            try require(error.localizedDescription.contains("Team"), "wrong Team produced the wrong error")
        }
        do {
            _ = try IOSVMHostRenewal.prepareEntitlements(
                material: IOSVMHostRenewal.HostMaterial(
                    p12: nil, password: nil, inMemoryKey: nil, keyTag: nil, certificateDER: Data(repeating: 9, count: 64),
                    hostProfile: hostData, liveProcessProfile: extensionData),
                snapshot: try snapshot(hostProfile: hostData, extensionProfile: extensionData),
                udid: udid)
            throw NSError(domain: "HostRenewalTests", code: 3)
        } catch let error as IOSVMHostRenewal.Failure {
            try require(error.localizedDescription.contains("证书"), "wrong certificate produced the wrong error")
        }
        do {
            _ = try IOSVMHostRenewal.prepareEntitlements(
                material: IOSVMHostRenewal.HostMaterial(
                    p12: nil, password: nil, inMemoryKey: nil, keyTag: nil, certificateDER: certificate,
                    hostProfile: hostData, liveProcessProfile: extensionData),
                snapshot: try snapshot(hostProfile: hostData, extensionProfile: extensionData),
                udid: "00008110-0012345678900099")
            throw NSError(domain: "HostRenewalTests", code: 4)
        } catch let error as IOSVMHostRenewal.Failure {
            try require(error.localizedDescription.contains("设备"), "wrong device produced the wrong error")
        }

        print("PASS: CMS plist extraction, exact/wildcard bundle matching, UDID normalization, renewal windows, dual-profile validation, certificate/team/device rejection, 128 keychain groups, Anisette client-info modernization and -29004 classification")
    }
}
