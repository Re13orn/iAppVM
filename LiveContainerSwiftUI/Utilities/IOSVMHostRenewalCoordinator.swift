import BackgroundTasks
import Foundation
import UIKit
import UserNotifications

/// Drives renewal, background preparation and the local install handoff.
///
/// Apple's free provisioning profiles last about seven days. A `BGProcessingTask`
/// cannot present the `itms-services` prompt itself, so it obtains new profiles,
/// signs the host and persists a ready IPA; reopening iOSVM presents the final
/// one-tap system install. When the app is foregrounded, the same action can
/// sign and open the installer immediately.
@MainActor
final class IOSVMHostRenewalCoordinator: ObservableObject {
    static let shared = IOSVMHostRenewalCoordinator()
    static let backgroundTaskIdentifier = "com.testsec.iosvm.host-renewal"
    private static let autoRenewDefaultsKey = "IOSVMAutoHostRenewalEnabled"
    private static let lastAttemptDefaultsKey = "IOSVMHostRenewalLastAttempt"
    private var handledForcedRenewal = false
    private var handledForcedInstall = false
    private var handledInstallRequestFile = false
    private var handledPairingCheck = false
    private var handledPairingInstall = false
    private var selfInstallSuspendTask: Task<Void, Never>?
    private var pairingInstallInProgress = false
    private var handledForcedResign = false

    @Published private(set) var snapshot: IOSVMHostRenewal.HostSnapshot
    @Published private(set) var plan: IOSVMHostRenewal.RenewalPlan
    @Published private(set) var materialStatus: IOSVMHostRenewal.StoredMaterial
    @Published private(set) var session: IOSVMAppleSession?
    @Published private(set) var readyPackage: IOSVMHostReadyPackage?
    @Published private(set) var busy = false
    @Published private(set) var phase = ""
    @Published private(set) var progress = 0.0
    @Published private(set) var localInstallerReady = false
    @Published private(set) var manifestServiceReachable: Bool?
    @Published private(set) var pairingAvailable = IOSVMHostPairing.isPaired
    @Published private(set) var pairingCheckResult: String?
    @Published var lastError: String?

    @Published var autoRenewEnabled: Bool {
        didSet {
            UserDefaults.standard.set(autoRenewEnabled, forKey: Self.autoRenewDefaultsKey)
            if autoRenewEnabled {
                Task { await Self.requestNotificationPermission() }
            }
        }
    }

    private init() {
        let snapshot = IOSVMHostRenewal.snapshot()
        self.snapshot = snapshot
        self.plan = IOSVMHostRenewal.plan(for: snapshot)
        self.materialStatus = IOSVMHostRenewal.status()
        self.session = IOSVMAppleAccountStore.load()
        self.readyPackage = IOSVMHostBundleSigner.loadReadyPackage()
        self.autoRenewEnabled = UserDefaults.standard.bool(forKey: Self.autoRenewDefaultsKey)
        self.pairingAvailable = IOSVMHostPairing.isPaired
    }

    // MARK: - App and background lifecycle

    static func registerBackgroundTasks() {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: backgroundTaskIdentifier, using: nil) { task in
            guard let processing = task as? BGProcessingTask else {
                task.setTaskCompleted(success: false)
                return
            }
            Task { @MainActor in
                await shared.handle(backgroundTask: processing)
            }
        }
    }

    func refresh() {
        let current = IOSVMHostRenewal.snapshot()
        snapshot = current
        plan = IOSVMHostRenewal.plan(for: current)
        materialStatus = IOSVMHostRenewal.status()
        session = IOSVMAppleAccountStore.load()
        if let ready = readyPackage,
           IOSVMHostRenewal.readyPackageAlreadyInstalled(ready, snapshot: current) {
            let justPrepared = phase == "新版本已准备好，点击安装"
            IOSVMHostBundleSigner.removeReadyPackage()
            readyPackage = nil
            if justPrepared {
                phase = "当前安装的描述文件与续签材料一致，无需重新安装"
            }
        }
        pairingAvailable = IOSVMHostPairing.isPaired
    }

    func checkOnActivation() {
        do { try consumeProvisioning() }
        catch {
            lastError = error.localizedDescription
            return
        }
        refresh()
        if let udid = currentUDID {
            LCUtils.appGroupUserDefault.set(udid, forKey: "LCDeviceUDID")
        }
        scheduleBackgroundCheck()
        Task { await refreshInstallerState() }
        if CommandLine.arguments.contains("--iosvm-host-pair-check"), !handledPairingCheck {
            handledPairingCheck = true
            Task { await checkPairingTunnel() }
        }
        if CommandLine.arguments.contains("--iosvm-host-pair-install"), !handledPairingInstall {
            handledPairingInstall = true
            Task {
                if !pairingAvailable { pairingAvailable = IOSVMHostPairing.isPaired }
                phase = "配对隧道准备中"
                await installReadyViaPairing()
            }
        }
        if CommandLine.arguments.contains("--iosvm-host-resign-now"), !handledForcedResign {
            handledForcedResign = true
            Task { _ = await signWithStoredMaterial() }
        }
        if CommandLine.arguments.contains("--iosvm-host-install-now"), !handledForcedInstall {
            handledForcedInstall = true
            if readyPackage != nil {
                Task {
                    await refreshInstallerState()
                    do { try await installReady() }
                    catch { lastError = error.localizedDescription }
                }
            }
        }
        if !handledInstallRequestFile,
           let triggerDirectory = try? IOSVMHostBundleSigner.outputDirectory(),
           FileManager.default.fileExists(atPath: triggerDirectory.appendingPathComponent("install.request").path),
           readyPackage != nil {
            handledInstallRequestFile = true
            try? FileManager.default.removeItem(at: triggerDirectory.appendingPathComponent("install.request"))
            Task {
                await refreshInstallerState()
                do { try await installReady() }
                catch { lastError = error.localizedDescription }
            }
        }
        guard autoRenewEnabled, let session, currentUDID != nil, !busy else { return }
        let preparedForCurrentProfiles = readyPackage.map {
            $0.bundleIdentifier == snapshot.bundleIdentifier &&
            $0.version == snapshot.version &&
            $0.build == snapshot.build &&
            $0.hostExpiration >= plan.profileExpiration &&
            ($0.liveProcessExpiration ?? .distantPast) >= (plan.liveProcessExpiration ?? .distantPast) &&
            !IOSVMHostRenewal.readyPackageAlreadyInstalled($0, snapshot: snapshot)
        } ?? false
        guard plan.shouldRenew, !preparedForCurrentProfiles else { return }
        let forced = CommandLine.arguments.contains("--iosvm-host-renew-now") && !handledForcedRenewal
        if forced {
            handledForcedRenewal = true
        } else {
            let lastAttempt = UserDefaults.standard.object(forKey: Self.lastAttemptDefaultsKey) as? Date ?? .distantPast
            guard Date().timeIntervalSince(lastAttempt) > 6 * 3_600 else { return }
        }
        Task { _ = await renew(installWhenReady: false) }
        _ = session
    }

    func scheduleBackgroundCheck() {
        BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.backgroundTaskIdentifier)
        let request = BGProcessingTaskRequest(identifier: Self.backgroundTaskIdentifier)
        request.requiresNetworkConnectivity = true
        request.requiresExternalPower = false
        let renewalStart = plan.earliestExpiration.addingTimeInterval(-IOSVMHostRenewal.renewalWindow)
        request.earliestBeginDate = max(Date().addingTimeInterval(15 * 60), renewalStart)
        try? BGTaskScheduler.shared.submit(request)
    }

    private func handle(backgroundTask: BGProcessingTask) async {
        scheduleBackgroundCheck()
        guard autoRenewEnabled, session != nil, currentUDID != nil else {
            backgroundTask.setTaskCompleted(success: true)
            return
        }
        let success = await renew(installWhenReady: false)
        backgroundTask.expirationHandler = nil
        backgroundTask.setTaskCompleted(success: success)
    }

    // MARK: - Account and status

    /// A one-shot provisioning file allows the Mac installer (or a user via
    /// the app's Documents folder) to seed the existing signing identity
    /// without opening the file picker. It is deleted immediately after
    /// validation, including on failure.
    private func consumeProvisioning() throws {
        let url = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("iOSVM-host-renewal-setup.plist")
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        defer { try? FileManager.default.removeItem(at: url) }
        let data = try Data(contentsOf: url)
        guard data.count <= IOSVMHostRenewal.maximumP12Bytes + 2 * IOSVMHostRenewal.maximumProfileBytes + 65_536,
              let setup = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              setup["host"] as? String == snapshot.bundleIdentifier,
              let p12 = setup["p12"] as? Data,
              let password = setup["password"] as? String,
              let hostProfile = setup["hostProfile"] as? Data else {
            throw IOSVMAppleError("宿主续签身份文件格式无效。")
        }
        guard let udid = currentUDID else {
            throw IOSVMAppleError("读取续签身份前需要先保存当前设备 UDID。")
        }
        let identity = try IOSVMHostIdentity.loadP12(p12, password: password)
        let material = IOSVMHostRenewal.HostMaterial(
            p12: p12,
            password: password,
            inMemoryKey: identity.key,
            keyTag: nil,
            certificateDER: identity.certificateDER,
            hostProfile: hostProfile,
            liveProcessProfile: setup["liveProcessProfile"] as? Data
        )
        _ = try IOSVMHostRenewal.validate(material: material, snapshot: snapshot, udid: udid)
        try IOSVMHostRenewal.storeMaterial(material)
        materialStatus = IOSVMHostRenewal.status()
        lastError = nil
    }

    var currentUDID: String? {
        if let stored = LCUtils.appGroupUserDefault.string(forKey: "LCDeviceUDID"),
           let normalized = IOSVMHostRenewal.normalizedUDID(stored) {
            return normalized
        }
        if let stored = UserDefaults.standard.string(forKey: "LCDeviceUDID"),
           let normalized = IOSVMHostRenewal.normalizedUDID(stored) {
            return normalized
        }
        return nil
    }

    var maskedUDID: String {
        guard let currentUDID, currentUDID.count > 8 else { return "未读取" }
        return "…" + currentUDID.suffix(8)
    }

    func adopt(session: IOSVMAppleSession) {
        self.session = session
        IOSVMAppleAccountStore.save(session)
        lastError = nil
    }

    func signOut() {
        IOSVMAppleAccountStore.clear()
        session = nil
        lastError = nil
    }

    func updateManualUDID(_ value: String) throws {
        guard let normalized = IOSVMHostRenewal.normalizedUDID(value) else {
            throw IOSVMAppleError("UDID 应为 24 位或 40 位十六进制字符串。")
        }
        LCUtils.appGroupUserDefault.set(normalized, forKey: "LCDeviceUDID")
        objectWillChange.send()
    }

    // MARK: - Renewal

    @discardableResult
    func renew(installWhenReady: Bool) async -> Bool {
        guard !busy else { return false }
        guard let session else {
            lastError = "请先登录 Apple ID，并完成当前设备的描述文件申请。"
            return false
        }
        guard let udid = currentUDID else {
            lastError = "需要先读取当前设备的 UDID。"
            return false
        }
        busy = true
        lastError = nil
        progress = 0
        UserDefaults.standard.set(Date(), forKey: Self.lastAttemptDefaultsKey)
        writeDiagnostics(message: nil, readyPackage: readyPackage)
        defer {
            busy = false
            refresh()
        }
        do {
            phase = "向 Apple 申请新的开发描述文件"
            let extensionTeam = snapshot.liveProcessProfile?.teamIdentifier
            let preferredTeam = snapshot.embeddedProfile?.teamIdentifier == extensionTeam ? extensionTeam : nil
            let result = try await IOSVMAppleProvisioning.provision(
                session: session,
                udid: udid,
                snapshot: snapshot,
                preferredTeamID: preferredTeam
            ) { [weak self] stage in
                Task { @MainActor in self?.phase = stage }
            }
            adopt(session: result.session)
            try IOSVMHostRenewal.storeMaterial(result.material)
            materialStatus = IOSVMHostRenewal.status()
            phase = "准备重新签名宿主"
            let package = try await IOSVMHostBundleSigner.sign(
                material: result.material,
                snapshot: snapshot,
                udid: udid
            ) { [weak self] update in
                Task { @MainActor in
                    self?.phase = update.stage
                    self?.progress = update.fraction
                }
            }
            readyPackage = package
            phase = installWhenReady ? "打开系统安装器" : "新版本已准备好，返回 iOSVM 后点击安装"
            progress = 1
            writeDiagnostics(message: nil, readyPackage: package)
            await Self.notifyReady(expiration: package.hostExpiration, teamName: result.teamName)
            if installWhenReady {
                try await installReady()
            }
            return true
        } catch {
            lastError = error.localizedDescription
            phase = "续签失败"
            IOSVMHostRenewal.recordStatus(.invalid, message: error.localizedDescription)
            writeDiagnostics(message: error.localizedDescription)
            await Self.notifyFailure(error.localizedDescription)
            return false
        }
    }

    func installReady() async throws {
        guard let package = readyPackage else {
            throw IOSVMAppleError("没有已签名、等待安装的更新包。")
        }
        if IOSVMHostPairing.isPaired {
            let wasBusy = busy
            if !wasBusy { busy = true }
            defer { if !wasBusy { busy = false } }
            await performPairingInstall(package)
            if let error = lastError { throw IOSVMAppleError(error) }
            return
        }
        try await IOSVMHostInstallServer.shared.install(
            ipa: URL(fileURLWithPath: package.ipaPath),
            bundleIdentifier: package.bundleIdentifier,
            version: package.version,
            title: "iOSVM"
        )
        phase = "已打开系统安装器"
    }

    // MARK: - Local installer and UDID

    func refreshInstallerState() async {
        try? IOSVMHostInstallServer.shared.start()
        localInstallerReady = await IOSVMHostInstallServer.shared.serviceReady()
        if let service = IOSVMOTAManifest.configuredServiceURL {
            manifestServiceReachable = await IOSVMOTAManifest.checkHealth(service: service)
        } else {
            manifestServiceReachable = false
        }
    }

    func setManifestServiceURL(_ raw: String) throws {
        guard IOSVMOTAManifest.setServiceURL(raw) != nil else {
            throw IOSVMAppleError("清单服务地址无效，需要以 https:// 开头的完整地址。")
        }
        manifestServiceReachable = nil
    }

    // MARK: - Pairing tunnel install

    func importPairingFile(_ url: URL) {
        do {
            try IOSVMHostPairing.importPairing(from: url)
            pairingAvailable = true
            pairingCheckResult = nil
            lastError = nil
            phase = "已导入 pairing 文件"
        } catch {
            lastError = error.localizedDescription
        }
    }

    func removePairingFile() {
        IOSVMHostPairing.remove()
        pairingAvailable = false
        pairingCheckResult = nil
    }

    func checkPairingTunnel() async {
        busy = true
        defer { busy = false }
        do {
            pairingCheckResult = try await IOSVMHostPairing.check()
            lastError = nil
            writePairingDiagnostics(message: pairingCheckResult ?? "")
        } catch {
            pairingCheckResult = nil
            lastError = error.localizedDescription
            writePairingDiagnostics(message: error.localizedDescription)
        }
    }

    func installReadyViaPairing() async {
        guard let package = readyPackage else {
            lastError = "没有已签名、等待安装的更新包。"
            writePairingDiagnostics(message: "install guard failed: no ready package")
            return
        }
        guard !busy else {
            writePairingDiagnostics(message: "install guard failed: busy")
            return
        }
        busy = true
        defer { busy = false }
        await performPairingInstall(package)
    }

    private func performPairingInstall(_ package: IOSVMHostReadyPackage) async {
        lastError = nil
        phase = "通过配对隧道安装"
        progress = 0
        cancelScheduledSelfInstallSuspend()
        pairingInstallInProgress = true
        do {
            writePairingDiagnostics(message: "install start: \(package.ipaPath) exists=\(FileManager.default.fileExists(atPath: package.ipaPath))")
            try await IOSVMHostPairing.install(ipa: URL(fileURLWithPath: package.ipaPath)) { [weak self] percent, stage in
                Task { @MainActor in
                    guard let self else { return }
                    self.progress = Double(percent) / 100.0
                    // Only the progress callback emitted after
                    // installation_proxy has answered the Install command
                    // means the system accepted the request. The earlier
                    // "installing" stage is sent before the command is written.
                    if stage == "install", self.pairingInstallInProgress, self.selfInstallSuspendTask == nil {
                        self.scheduleSelfInstallSuspend()
                    }
                    if percent == 0 || percent == 100 || percent % 10 == 0 {
                        self.writePairingDiagnostics(message: "install progress \(percent)% \(stage)")
                    }
                    switch stage {
                    case "tunnel": self.phase = "连接本机配对隧道"
                    case "upload": self.phase = "上传已签名安装包"
                    case "installing": self.phase = "系统正在接收安装请求"
                    case "install": self.phase = "系统正在安装"
                    case "done": self.phase = "安装完成"
                    default: self.phase = stage
                    }
                }
            }
            pairingInstallInProgress = false
            cancelScheduledSelfInstallSuspend()
            phase = "配对隧道安装完成"
            progress = 1
            writePairingDiagnostics(message: "install completed")
        } catch {
            // A fast failure after the first progress callback must not leave
            // the delayed suspend armed.
            pairingInstallInProgress = false
            cancelScheduledSelfInstallSuspend()
            phase = "配对隧道安装失败"
            lastError = error.localizedDescription
            writePairingDiagnostics(message: "install failed: \(error.localizedDescription)")
        }
    }

    /// iOS keeps a self-reinstall coordinator pending until the app leaves the
    /// foreground. SideStore works around this by suspending itself right after
    /// installation_proxy accepts the package; the system then completes the
    /// replace while the old process is suspended.
    private func scheduleSelfInstallSuspend() {
        guard pairingInstallInProgress, selfInstallSuspendTask == nil else { return }
        writePairingDiagnostics(message: "installation_proxy accepted package; scheduling self suspend")
        selfInstallSuspendTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 800_000_000)
            guard !Task.isCancelled else { return }
            self?.suspendForSelfInstall()
        }
    }

    private func cancelScheduledSelfInstallSuspend() {
        selfInstallSuspendTask?.cancel()
        selfInstallSuspendTask = nil
    }

    private func suspendForSelfInstall() {
        IOSVMHostInstallServer.shared.stop()
        writePairingDiagnostics(message: "suspending app for system install")
        _ = UIApplication.shared.perform(#selector(NSXPCConnection.suspend))
    }

    private func writePairingDiagnostics(message: String) {
        guard let directory = try? IOSVMHostBundleSigner.outputDirectory() else { return }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let payload: [String: Any] = [
            "updatedAt": formatter.string(from: Date()),
            "message": message,
            "paired": IOSVMHostPairing.isPaired,
            "tunnelAddress": IOSVMHostPairing.tunnelAddress,
            "tunnelPort": Int(IOSVMHostPairing.tunnelPort)
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys]) else { return }
        try? data.write(to: directory.appendingPathComponent("pairing-diagnostics.json"),
                        options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    func openLocalCAProfile() throws {
        try IOSVMHostInstallServer.shared.openCAPProfile()
    }

    func openUDIDProfile() throws {
        try IOSVMHostInstallServer.shared.openUDIDProfile()
    }

    // MARK: - Manual material

    func importManualMaterial(p12: Data, password: String, hostProfile: Data,
                              liveProcessProfile: Data?) throws {
        guard let udid = currentUDID else {
            throw IOSVMAppleError("请先读取或填写当前设备 UDID，再导入材料。")
        }
        let identity: IOSVMHostIdentity
        do { identity = try IOSVMHostIdentity.loadP12(p12, password: password) }
        catch {
            throw IOSVMAppleError("无法读取 P12：" + error.localizedDescription)
        }
        let material = IOSVMHostRenewal.HostMaterial(
            p12: p12,
            password: password,
            inMemoryKey: identity.key,
            keyTag: nil,
            certificateDER: identity.certificateDER,
            hostProfile: hostProfile,
            liveProcessProfile: liveProcessProfile
        )
        _ = try IOSVMHostRenewal.validate(material: material, snapshot: snapshot, udid: udid)
        try IOSVMHostRenewal.storeMaterial(material)
        materialStatus = IOSVMHostRenewal.status()
        phase = "手动材料校验通过"
        lastError = nil
    }

    func signWithStoredMaterial() async -> Bool {
        guard !busy else { return false }
        guard let material = IOSVMHostRenewal.storedMaterial() else {
            lastError = "Keychain 中没有可用的续签材料。"
            return false
        }
        guard let udid = currentUDID else {
            lastError = "需要先读取当前设备的 UDID。"
            return false
        }
        busy = true
        lastError = nil
        defer { busy = false; refresh() }
        do {
            phase = "重新签名宿主"
            let package = try await IOSVMHostBundleSigner.sign(
                material: material,
                snapshot: snapshot,
                udid: udid
            ) { [weak self] update in
                Task { @MainActor in
                    self?.phase = update.stage
                    self?.progress = update.fraction
                }
            }
            readyPackage = package
            progress = 1
            phase = "新版本已准备好，点击安装"
            try? IOSVMHostRenewal.storeMaterial(material)
            writeDiagnostics(message: nil, readyPackage: package)
            await Self.notifyReady(expiration: package.hostExpiration, teamName: "手动证书")
            return true
        } catch {
            lastError = error.localizedDescription
            phase = "签名失败"
            writeDiagnostics(message: error.localizedDescription)
            return false
        }
    }

    // MARK: - Notifications

    private static func requestNotificationPermission() async {
        _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
    }

    private static func notifyReady(expiration: Date, teamName: String) async {
        let center = UNUserNotificationCenter.current()
        let settings = await center.notificationSettings()
        guard settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional else { return }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "MM-dd HH:mm"
        let content = UNMutableNotificationContent()
        content.title = "iOSVM 续签已准备好"
        content.body = "新描述文件有效期至 \(formatter.string(from: expiration))。打开 iOSVM 点“安装更新”完成覆盖安装。"
        content.sound = .default
        try? await center.add(UNNotificationRequest(identifier: "iosvm-host-renewal-ready", content: content, trigger: nil))
    }

    private static func notifyFailure(_ message: String) async {
        let center = UNUserNotificationCenter.current()
        let settings = await center.notificationSettings()
        guard settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional else { return }
        let content = UNMutableNotificationContent()
        content.title = "iOSVM 自动续签失败"
        content.body = message + " 请打开 iOSVM 重试或使用手动证书。"
        content.sound = .default
        try? await center.add(UNNotificationRequest(identifier: "iosvm-host-renewal-failed", content: content, trigger: nil))
    }

    private func writeDiagnostics(message: String?, readyPackage: IOSVMHostReadyPackage? = nil) {
        let diagnostic: [String: Any] = [
            "updatedAt": ISO8601DateFormatter().string(from: Date()),
            "phase": phase,
            "message": message ?? lastError ?? "",
            "ready": readyPackage != nil,
            "readyCreatedAt": readyPackage.map { ISO8601DateFormatter().string(from: $0.createdAt) } ?? "",
            "bundleIdentifier": snapshot.bundleIdentifier,
            "liveProcessIncluded": snapshot.hasLiveProcessExtension
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: diagnostic, options: [.prettyPrinted, .sortedKeys]),
              let directory = try? IOSVMHostBundleSigner.outputDirectory() else { return }
        try? data.write(to: directory.appendingPathComponent("diagnostics.json"),
                        options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}
