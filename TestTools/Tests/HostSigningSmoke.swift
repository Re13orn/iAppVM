import Foundation
import Security

@main
struct HostSigningSmoke {
    static func main() async throws {
        guard CommandLine.arguments.count >= 4 else {
            throw NSError(domain: "HostSigningSmoke", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "usage: HostSigningSmoke app p12 cert.der [host-profile extension-profile]"])
        }
        let app = URL(fileURLWithPath: CommandLine.arguments[1])
        let p12 = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[2]))
        let certificate = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[3]))
        let identity = try IOSVMHostIdentity.loadP12(p12, password: "smoke")
        let identifier = Bundle(url: app)?.bundleIdentifier ?? "com.testsec.iosvm"
        let extensionURL = app.appendingPathComponent("PlugIns/LiveProcess.appex", isDirectory: true)
        let extensionIdentifier = Bundle(url: extensionURL)?.bundleIdentifier
        let team = "TESTTEAM01"
        let udid = CommandLine.arguments.count == 7 ? CommandLine.arguments[6] : "00008110-001234567890001E"
        let expiration = Date().addingTimeInterval(2 * 86_400)
        func profile(_ bundleID: String) throws -> Data {
            let plist: [String: Any] = [
                "Name": bundleID + " smoke",
                "TeamIdentifier": [team],
                "UUID": UUID().uuidString,
                "ExpirationDate": expiration,
                "CreationDate": Date(),
                "Platform": ["iOS"],
                "Entitlements": [
                    "application-identifier": "\(team).\(bundleID)",
                    "com.apple.developer.team-identifier": team,
                    "get-task-allow": true,
                    "keychain-access-groups": ["\(team).*"]
                ],
                "DeveloperCertificates": [certificate],
                "ProvisionedDevices": [udid]
            ]
            return try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        }
        let suppliedHostProfile = CommandLine.arguments.count >= 6
            ? try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[4])) : nil
        let suppliedExtensionProfile = CommandLine.arguments.count >= 6
            ? try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[5])) : nil
        let hostProfile = try suppliedHostProfile ?? profile(identifier)
        let extensionProfile = try extensionIdentifier.map { try suppliedExtensionProfile ?? profile($0) }
        let snapshot = IOSVMHostRenewal.HostSnapshot(
            bundleIdentifier: identifier,
            version: Bundle(url: app)?.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?",
            build: Bundle(url: app)?.infoDictionary?["CFBundleVersion"] as? String ?? "?",
            executable: Bundle(url: app)?.infoDictionary?["CFBundleExecutable"] as? String ?? "",
            embeddedProfile: try IOSVMHostRenewal.parseProfile(hostProfile),
            hasLiveProcessExtension: extensionIdentifier != nil,
            liveProcessIdentifier: extensionIdentifier,
            liveProcessProfile: try extensionProfile.map { try IOSVMHostRenewal.parseProfile($0) },
            signedByAppleDevelopment: true,
            signedWithGetTaskAllow: true
        )
        let material = IOSVMHostRenewal.HostMaterial(
            p12: p12, password: "smoke", inMemoryKey: identity.key, keyTag: nil,
            certificateDER: certificate, hostProfile: hostProfile,
            liveProcessProfile: extensionProfile
        )
        let output = try await IOSVMHostBundleSigner.sign(
            material: material,
            snapshot: snapshot,
            udid: udid,
            sourceApp: app,
            progress: { _ in }
        )
        print(output.ipaPath)
    }
}
