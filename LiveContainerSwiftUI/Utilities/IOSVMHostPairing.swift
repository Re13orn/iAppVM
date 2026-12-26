import Foundation
import Network

/// On-device pairing-tunnel installation (LocalDevVPN + RPPairing + installation_proxy).
///
/// iOS refuses to let the system OTA installer replace the same app that is
/// serving the manifest/IPA, so self-renewal uses the pairing tunnel instead.
/// This is the same transport SideStore and SayoSign use for free Apple ID
/// profiles. The tunnel only accepts loopback traffic created by LocalDevVPN.
enum IOSVMHostPairing {
    static let tunnelAddress = "10.7.0.1"
    static let tunnelPort: UInt16 = 49_152
    static let fileName = "rp_pairing_file.plist"
    private static let maximumPairingBytes = 1 * 1024 * 1024

    enum PairingError: LocalizedError {
        case missingFile
        case invalidFile
        case failed(String)

        var errorDescription: String? {
            switch self {
            case .missingFile: return "尚未导入 pairing 文件。"
            case .invalidFile: return "这不是有效的 RPPairing 文件（需要 public_key、private_key 和 identifier）。"
            case .failed(let message): return message
            }
        }
    }

    static var fileURL: URL? {
        guard let directory = try? IOSVMHostBundleSigner.outputDirectory() else { return nil }
        return directory.appendingPathComponent(fileName)
    }

    static var isPaired: Bool {
        guard let url = fileURL else { return false }
        return FileManager.default.fileExists(atPath: url.path)
    }

    static func importPairing(from source: URL) throws {
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }
        let data = try Data(contentsOf: source)
        guard data.count <= maximumPairingBytes else { throw PairingError.invalidFile }
        guard let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let publicKey = plist["public_key"] as? Data, publicKey.count == 32,
              let privateKey = plist["private_key"] as? Data, privateKey.count == 32,
              let identifier = plist["identifier"] as? String, !identifier.isEmpty else {
            throw PairingError.invalidFile
        }
        guard let destination = fileURL else { throw PairingError.missingFile }
        try data.write(to: destination, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        // The file contains the device pairing private key. Keep it owner-only
        // and out of iCloud/Finder backups.
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
        var resourceValues = URLResourceValues()
        resourceValues.isExcludedFromBackup = true
        var mutableDestination = destination
        try? mutableDestination.setResourceValues(resourceValues)
    }

    static func remove() {
        guard let url = fileURL else { return }
        try? FileManager.default.removeItem(at: url)
    }

    /// `remotepairingdeviced` listens on a random port each boot. It publishes
    /// `_remotepairing._tcp` over Bonjour; 49152 is only a last-resort fallback.
    /// Discovery is asynchronous so callers on the main actor never block.
    static func resolveTunnelPort(timeout: TimeInterval = 4) async -> UInt16 {
        await withCheckedContinuation { (continuation: CheckedContinuation<UInt16, Never>) in
            let discovery = TunnelPortDiscovery(timeout: timeout, continuation: continuation)
            discovery.start()
        }
    }

    /// All Network.framework callbacks and the timeout run on the same serial
    /// queue, so the mutable fields below need no additional locking.
    private final class TunnelPortDiscovery {
        private let queue = DispatchQueue(label: "com.kapp.iosvm.pairing-discovery")
        private let timeout: TimeInterval
        private let continuation: CheckedContinuation<UInt16, Never>
        private var finished = false
        private var browser: NWBrowser?
        private var probe: NWConnection?
        private var results: [NWBrowser.Result] = []
        private var attempted = Set<String>()

        init(timeout: TimeInterval, continuation: CheckedContinuation<UInt16, Never>) {
            self.timeout = timeout
            self.continuation = continuation
        }

        func start() {
            let parameters = NWParameters.tcp
            parameters.includePeerToPeer = true
            let browser = NWBrowser(for: .bonjour(type: "_remotepairing._tcp", domain: "local."), using: parameters)
            self.browser = browser
            // Keep `self` alive from the browser/probe callbacks; `finish`
            // drops both references, which breaks the retain cycle.
            browser.browseResultsChangedHandler = { [self] results, _ in
                update(results: Array(results))
            }
            browser.stateUpdateHandler = { [self] state in
                if case .failed = state { finish(nil) }
            }
            browser.start(queue: queue)
            queue.asyncAfter(deadline: .now() + timeout) { [weak self] in self?.finish(nil) }
        }

        private func update(results: [NWBrowser.Result]) {
            guard !finished else { return }
            self.results = results
            if probe == nil { tryNextProbe() }
        }

        private func isLoopback(_ result: NWBrowser.Result) -> Bool {
            result.interfaces.contains { $0.name.hasPrefix("lo") }
        }

        private func tryNextProbe() {
            guard !finished else { return }
            let ordered = results.filter { self.isLoopback($0) } + results.filter { !self.isLoopback($0) }
            for result in ordered {
                let key = String(describing: result.endpoint)
                guard !attempted.contains(key) else { continue }
                attempted.insert(key)
                startProbe(result)
                return
            }
        }

        private func startProbe(_ result: NWBrowser.Result) {
            let parameters = NWParameters.tcp
            parameters.includePeerToPeer = true
            let candidate = NWConnection(to: result.endpoint, using: parameters)
            probe = candidate
            candidate.stateUpdateHandler = { [self, weak candidate] state in
                guard let candidate, !finished, probe === candidate else { return }
                switch state {
                case .ready, .waiting:
                    // Only a concrete remote host/port is the RSD listener port.
                    // Never take the local endpoint: that is our ephemeral source port.
                    if let remote = candidate.currentPath?.remoteEndpoint,
                       case .hostPort(_, let port) = remote {
                        finish(port.rawValue)
                    }
                case .failed, .cancelled:
                    probeFailed(candidate)
                default:
                    break
                }
            }
            candidate.start(queue: queue)
            // A `.waiting` candidate may never resolve; give it a short window
            // before trying the next Bonjour result.
            queue.asyncAfter(deadline: .now() + 1.5) { [weak self, weak candidate] in
                guard let self, let candidate, !self.finished, self.probe === candidate else { return }
                self.probeFailed(candidate)
            }
        }

        private func probeFailed(_ candidate: NWConnection) {
            guard !finished, probe === candidate else { return }
            candidate.cancel()
            probe = nil
            tryNextProbe()
        }

        private func finish(_ port: UInt16?) {
            guard !finished else { return }
            finished = true
            browser?.cancel()
            probe?.cancel()
            browser = nil
            probe = nil
            let resolved = port.flatMap { $0 == 0 ? nil : $0 } ?? IOSVMHostPairing.tunnelPort
            continuation.resume(returning: resolved)
        }
    }

    static func check(address: String = tunnelAddress, port: UInt16? = nil) async throws -> String {
        guard let url = fileURL, FileManager.default.fileExists(atPath: url.path) else {
            throw PairingError.missingFile
        }
        let resolvedPort: UInt16
        if let port { resolvedPort = port } else { resolvedPort = await resolveTunnelPort() }
        return try await Task.detached(priority: .userInitiated) {
            var out = [CChar](repeating: 0, count: 256)
            var err = [CChar](repeating: 0, count: 512)
            let rc = sayo_idev_check(url.path, address, resolvedPort, &out, out.count, &err, err.count)
            if rc != 0 {
                throw PairingError.failed(String(cString: err))
            }
            return "port \(resolvedPort): " + String(cString: out)
        }.value
    }

    private final class ProgressBox: @unchecked Sendable {
        let handler: (Int, String) -> Void
        init(_ handler: @escaping (Int, String) -> Void) { self.handler = handler }
    }

    static func install(ipa: URL, address: String = tunnelAddress, port: UInt16? = nil,
                        progress: @escaping (Int, String) -> Void) async throws {
        guard let url = fileURL, FileManager.default.fileExists(atPath: url.path) else {
            throw PairingError.missingFile
        }
        let resolvedPort: UInt16
        if let port { resolvedPort = port } else { resolvedPort = await resolveTunnelPort() }
        let box = ProgressBox(progress)
        try await Task.detached(priority: .userInitiated) {
            let context = Unmanaged.passRetained(box).toOpaque()
            defer { Unmanaged<ProgressBox>.fromOpaque(context).release() }
            var err = [CChar](repeating: 0, count: 512)
            let callback: sayo_idev_progress_cb = { percent, stage, context in
                guard let context else { return }
                let box = Unmanaged<ProgressBox>.fromOpaque(context).takeUnretainedValue()
                let stageText = stage.map { String(cString: $0) } ?? ""
                DispatchQueue.main.async {
                    box.handler(Int(min(percent, 100)), stageText)
                }
            }
            let rc = sayo_idev_install(
                url.path, address, resolvedPort, ipa.path, callback, context, &err, err.count
            )
            if rc != 0 {
                throw PairingError.failed(String(cString: err))
            }
        }.value
    }
}
