import SwiftUI
import UniformTypeIdentifiers

struct IOSVMHostRenewalView: View {
    @StateObject private var coordinator = IOSVMHostRenewalCoordinator.shared
    @StateObject private var signIn = IOSVMAppleSignInController()

    @State private var email = ""
    @State private var password = ""
    @State private var secondFactorCode = ""
    @State private var manualUDID = ""
    @AppStorage("IOSVMAppleAnisetteServer") private var anisetteServer = IOSVMAppleAnisette.defaultServer
    @AppStorage(IOSVMOTAManifest.serviceDefaultsKey) private var manifestServiceURL = IOSVMOTAManifest.defaultServiceURL

    @State private var showPicker = false
    @State private var showPairingPicker = false
    @State private var importKind: ImportKind = .p12
    @State private var p12Data: Data?
    @State private var p12Password = ""
    @State private var hostProfileData: Data?
    @State private var liveProcessProfileData: Data?
    @State private var p12Name = ""
    @State private var hostProfileName = ""
    @State private var liveProcessProfileName = ""

    private enum ImportKind {
        case p12
        case hostProfile
        case liveProcessProfile
    }

    var body: some View {
        Form {
            currentStatusSection
            appleIDSection
            deviceSection
            pairingSection
            installSection
            manualSection
            diagnosticsSection
        }
        .navigationTitle("宿主自续签")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            coordinator.refresh()
            manualUDID = coordinator.currentUDID ?? ""
            await coordinator.refreshInstallerState()
        }
        .onReceive(NotificationCenter.default.publisher(for: IOSVMHostInstallServer.udidReceived)) { notification in
            if let udid = notification.userInfo?["udid"] as? String {
                manualUDID = udid
                coordinator.refresh()
                coordinator.lastError = nil
            }
        }
        .fileImporter(isPresented: $showPicker, allowedContentTypes: [.data], allowsMultipleSelection: false) { result in
            handleImport(result)
        }
        .fileImporter(isPresented: $showPairingPicker,
                      allowedContentTypes: [UTType(filenameExtension: "mobiledevicepairing", conformingTo: .data) ?? .data,
                                            UTType(filenameExtension: "mobiledevicepair", conformingTo: .data) ?? .data,
                                            .propertyList],
                      allowsMultipleSelection: false) { result in
            if case .success(let urls) = result, let url = urls.first {
                coordinator.importPairingFile(url)
            } else if case .failure(let error) = result {
                coordinator.lastError = error.localizedDescription
            }
        }
        .alert("续签提示", isPresented: Binding(
            get: { coordinator.lastError != nil },
            set: { if !$0 { coordinator.lastError = nil } }
        )) {
            Button("好", role: .cancel) {}
        } message: {
            Text(coordinator.lastError ?? "")
        }
    }

    // MARK: - Sections

    private var currentStatusSection: some View {
        Section {
            row("Bundle ID", coordinator.snapshot.bundleIdentifier)
            row("主描述文件", dateText(coordinator.snapshot.embeddedProfile?.expiration))
            if coordinator.snapshot.hasLiveProcessExtension {
                row("LiveProcess", dateText(coordinator.snapshot.liveProcessProfile?.expiration))
            }
            row("续签判断", coordinator.plan.shouldRenew ? "需要续签" : "仍然有效")
            if coordinator.plan.shouldRenew {
                Text(coordinator.plan.reason)
                    .font(.footnote)
                    .foregroundColor(.orange)
            }
            if let ready = coordinator.readyPackage {
                row("待安装版本", dateText(ready.createdAt))
                row("新描述文件到期", dateText(ready.hostExpiration))
            }
        } header: {
            Text("当前宿主")
        } footer: {
            Text("宿主和 LiveProcess 使用各自的 App ID 与开发描述文件。重新签名会保留 128 个共享钥匙串组，避免 Guest 数据失效。")
        }
    }

    private var appleIDSection: some View {
        Section {
            if let session = coordinator.session {
                row("Apple ID", session.email)
                row("Xcode 会话", dateText(session.expiry))
                row("Team", session.teamID ?? "待确认")
                Toggle("到期前自动续签", isOn: $coordinator.autoRenewEnabled)
                Button(coordinator.busy ? "正在处理…" : "申请新描述文件并重签") {
                    Task {
                        if coordinator.currentUDID == nil { coordinator.lastError = "请先在“当前设备”读取或填写 UDID。" }
                        else { _ = await coordinator.renew(installWhenReady: false) }
                    }
                }
                .disabled(coordinator.busy)
                Button(coordinator.pairingAvailable ? "立即续签并安装更新（配对隧道）" : "立即续签并打开系统安装器") {
                    Task {
                        if coordinator.currentUDID == nil { coordinator.lastError = "请先在“当前设备”读取或填写 UDID。" }
                        else { _ = await coordinator.renew(installWhenReady: true) }
                    }
                }
                .disabled(coordinator.busy)
                Button("退出 Apple ID", role: .destructive) {
                    coordinator.signOut()
                }
                .disabled(coordinator.busy)
            } else if signIn.awaitingSecondFactor {
                Text(signIn.secondFactor == .trustedDevice ? "验证码已发送到受信任的 Apple 设备。" : "验证码已通过短信发送。")
                    .font(.footnote)
                SecureField("六位验证码", text: $secondFactorCode)
                    .textContentType(.oneTimeCode)
                    .keyboardType(.numberPad)
                Button(signIn.busy ? "正在验证…" : "验证并登录") {
                    Task {
                        if let session = await signIn.submitSecondFactor(secondFactorCode, anisetteServer: "") {
                            coordinator.adopt(session: session)
                            secondFactorCode = ""
                            password = ""
                            await coordinator.refreshInstallerState()
                        }
                    }
                }
                .disabled(signIn.busy || secondFactorCode.isEmpty)
                Button("重新发送验证码") {
                    Task { await signIn.resendSecondFactor() }
                }
                .disabled(signIn.busy)
                Button("取消登录", role: .cancel) {
                    signIn.reset()
                    password = ""
                }
            } else {
                Picker("Anisette 服务器", selection: $anisetteServer) {
                    ForEach(IOSVMAppleAnisette.presets, id: \.url) { preset in
                        Text(preset.name).tag(preset.url)
                    }
                }
                TextField("自定义 Anisette 服务器", text: $anisetteServer)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                TextField("Apple ID 邮箱", text: $email)
                    .textContentType(.username)
                    .keyboardType(.emailAddress)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                SecureField("Apple ID 密码", text: $password)
                    .textContentType(.password)
                Button(signIn.busy ? "正在连接 Apple…" : "登录 Apple ID") {
                    Task {
                        if let session = await signIn.signIn(email: email, password: password, anisetteServer: anisetteServer) {
                            coordinator.adopt(session: session)
                            password = ""
                        }
                    }
                }
                .disabled(signIn.busy || email.isEmpty || password.isEmpty)
            }
            if signIn.busy && !signIn.statusText.isEmpty {
                Text(signIn.statusText)
                    .font(.footnote)
                    .foregroundColor(.secondary)
            }
            if let message = signIn.errorMessage {
                Text(message)
                    .font(.footnote)
                    .foregroundColor(.red)
            }
        } header: {
            Text("Apple ID 自动续签")
        } footer: {
            Text("密码只在本次登录时使用，不保存到磁盘。登录后的可续期会话凭据和 RSA 私钥保存在设备 Keychain。若 Apple 返回 -29004（Anisette 身份被拒），应用会自动更换身份重试最多 3 次；仍失败时可切换 Anisette 服务器。Apple 的免费描述文件通常约 7 天到期。")
        }
    }

    private var deviceSection: some View {
        Section {
            row("当前设备 UDID", coordinator.maskedUDID)
            TextField("粘贴设备 UDID", text: $manualUDID)
                .textInputAutocapitalization(.characters)
                .autocorrectionDisabled()
            HStack {
                Button("保存手动 UDID") {
                    do {
                        try coordinator.updateManualUDID(manualUDID)
                        awaitTrustRefresh()
                    } catch { coordinator.lastError = error.localizedDescription }
                }
                Spacer()
                Button("用配置描述文件读取") {
                    do { try coordinator.openUDIDProfile() }
                    catch { coordinator.lastError = error.localizedDescription }
                }
            }
        } header: {
            Text("当前设备")
        } footer: {
            Text("Apple Developer 登记设备需要硬件 UDID。读取时会下载一个临时 Profile Service 配置；它只把 UDID 发回本机 iOSVM。也可以在 JIT 页面已有 UDID 时直接保存。")
        }
    }

    private var installSection: some View {
        Section {
            row("本机下载服务", coordinator.localInstallerReady ? "http://127.0.0.1 已就绪" : "未就绪")
            row("HTTPS 清单服务", manifestStatusText)
            TextField("HTTPS 清单服务地址", text: $manifestServiceURL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
            HStack {
                Button("测试并保存") {
                    do {
                        try coordinator.setManifestServiceURL(manifestServiceURL)
                        Task { await coordinator.refreshInstallerState() }
                    } catch {
                        manifestServiceURL = IOSVMOTAManifest.configuredServiceURL?.absoluteString
                            ?? IOSVMOTAManifest.defaultServiceURL
                        coordinator.lastError = error.localizedDescription
                    }
                }
                Spacer()
                Button("恢复默认") {
                    manifestServiceURL = IOSVMOTAManifest.defaultServiceURL
                    try? coordinator.setManifestServiceURL(manifestServiceURL)
                    Task { await coordinator.refreshInstallerState() }
                }
            }
            if let ready = coordinator.readyPackage {
                row("安装包大小", ByteCountFormatter.string(fromByteCount: ready.size, countStyle: .file))
                Button("安装更新（覆盖当前 iOSVM）") {
                    Task {
                        do { try await coordinator.installReady() }
                        catch { coordinator.lastError = error.localizedDescription }
                    }
                }
                .disabled(coordinator.busy)
            }
            if IOSVMHostRenewal.storedMaterial() != nil {
                Button(coordinator.busy ? "正在重签…" : "仅用已保存材料重签宿主") {
                    Task { _ = await coordinator.signWithStoredMaterial() }
                }
                .disabled(coordinator.busy)
            }
        } header: {
            Text("安装更新")
        } footer: {
            Text("已导入 pairing 文件时，“安装更新”会自动通过配对隧道完成设备内覆盖安装，并在系统接收后自动退到后台。未配对时才会尝试 OTA 清单 + 本机 127.0.0.1 下载；iOS 18 上 OTA 无法替换正在提供安装服务的同一个 App，因此推荐使用上方的配对隧道安装。")
        }
    }

    private var pairingSection: some View {
        Section {
            row("Pairing 文件", coordinator.pairingAvailable ? "已保存" : "未导入")
            if let result = coordinator.pairingCheckResult {
                row("本地隧道", result)
            }
            Button(coordinator.pairingAvailable ? "重新导入 pairing 文件" : "导入 pairing 文件") {
                showPairingPicker = true
            }
            if coordinator.pairingAvailable {
                Button("测试连接") {
                    Task { await coordinator.checkPairingTunnel() }
                }
                .disabled(coordinator.busy)
            }
            if coordinator.pairingAvailable, coordinator.readyPackage != nil {
                Button("用配对隧道安装（覆盖当前 iOSVM）") {
                    Task { await coordinator.installReadyViaPairing() }
                }
                .disabled(coordinator.busy)
            }
            if coordinator.pairingAvailable {
                Button("移除 pairing 文件", role: .destructive) {
                    coordinator.removePairingFile()
                }
                .disabled(coordinator.busy)
            }
        } header: {
            Text("配对隧道安装（推荐）")
        } footer: {
            Text("iOS 不允许系统 OTA 安装器替换正在运行的同 Bundle ID App；免费 Apple ID 签出的应用应通过配对隧道安装。请先安装并连接 LocalDevVPN，再导入 RPPairing 文件（可由 StikDebug、SayoSign、iloader 或电脑端 USB 配对生成）。点击安装后 iOSVM 会把已签名 IPA 交给系统 installation_proxy，并自动退到后台让 iOS 完成覆盖；完成后重新打开 iOSVM 即可。")
        }
    }

    private var manualSection: some View {
        Section {
            importButton("导入 P12 证书", name: p12Name) {
                importKind = .p12
                showPicker = true
            }
            SecureField("P12 密码", text: $p12Password)
            importButton("导入宿主 .mobileprovision", name: hostProfileName) {
                importKind = .hostProfile
                showPicker = true
            }
            if coordinator.snapshot.hasLiveProcessExtension {
                importButton("导入 LiveProcess .mobileprovision", name: liveProcessProfileName) {
                    importKind = .liveProcessProfile
                    showPicker = true
                }
            }
            Button("校验并保存手动材料") {
                guard let p12Data, let hostProfileData else {
                    coordinator.lastError = "需要选择 P12 和宿主描述文件。"
                    return
                }
                do {
                    try coordinator.importManualMaterial(
                        p12: p12Data,
                        password: p12Password,
                        hostProfile: hostProfileData,
                        liveProcessProfile: coordinator.snapshot.hasLiveProcessExtension ? liveProcessProfileData : nil
                    )
                    self.p12Data = nil
                    p12Password = ""
                    p12Name = ""
                } catch {
                    coordinator.lastError = error.localizedDescription
                }
            }
            .disabled(p12Data == nil || hostProfileData == nil || p12Password.isEmpty ||
                      (coordinator.snapshot.hasLiveProcessExtension && liveProcessProfileData == nil))
            if coordinator.materialStatus.state != .absent {
                Button("移除本机保存的续签材料", role: .destructive) {
                    IOSVMHostRenewal.removeMaterial()
                    coordinator.refresh()
                    p12Data = nil
                    p12Password = ""
                    p12Name = ""
                    hostProfileData = nil
                    hostProfileName = ""
                    liveProcessProfileData = nil
                    liveProcessProfileName = ""
                }
            }
        } header: {
            Text("手动兜底")
        } footer: {
            Text("没有 Apple ID 会话或自动申请失败时，可以导入已有开发证书和两份描述文件。材料保存在本机 Keychain。")
        }
    }

    private var diagnosticsSection: some View {
        Section {
            if !coordinator.phase.isEmpty {
                row("阶段", coordinator.phase)
            }
            if coordinator.busy || coordinator.progress > 0 {
                ProgressView(value: max(0, min(1, coordinator.progress)))
            }
            row("自动续签", coordinator.autoRenewEnabled ? "已开启" : "未开启")
            row("已保存材料", materialStateText(coordinator.materialStatus.state))
        } header: {
            Text("状态")
        } footer: {
            Text("后台处理任务由系统调度，不保证在某一分钟准时运行。到期前打开 iOSVM 会立即补做检查；必要时可点“立即续签”。")
        }
    }

    // MARK: - Helpers

    private func row(_ title: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title)
            Spacer(minLength: 12)
            Text(value)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.trailing)
        }
    }

    private func importButton(_ title: String, name: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                Text(title)
                Spacer()
                if !name.isEmpty {
                    Text(name)
                        .font(.footnote)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
            }
        }
    }

    private func dateText(_ date: Date?) -> String {
        guard let date else { return "不可读取" }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "MM-dd HH:mm"
        let interval = date.timeIntervalSinceNow
        if interval <= 0 { return formatter.string(from: date) + "（已过期）" }
        return formatter.string(from: date) + "（\(max(1, Int(interval / 86_400))) 天后）"
    }

    private func materialStateText(_ state: IOSVMHostRenewal.MaterialState) -> String {
        switch state {
        case .absent: return "无"
        case .present: return "已保存"
        case .invalid: return "需要重试"
        }
    }

    private var manifestStatusText: String {
        switch coordinator.manifestServiceReachable {
        case true?: return "可用"
        case false?: return "不可用"
        case nil: return "检测中"
        }
    }

    private func awaitTrustRefresh() {
        Task { await coordinator.refreshInstallerState() }
    }

    private func handleImport(_ result: Result<[URL], Error>) {
        do {
            guard let url = try result.get().first else { return }
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            let limit = importKind == .p12 ? IOSVMHostRenewal.maximumP12Bytes : IOSVMHostRenewal.maximumProfileBytes
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            if let size = attributes[.size] as? NSNumber, size.intValue > limit {
                throw IOSVMAppleError("文件超过大小限制。")
            }
            let data = try Data(contentsOf: url)
            guard !data.isEmpty else { throw IOSVMAppleError("所选文件为空。") }
            switch importKind {
            case .p12:
                p12Data = data
                p12Name = url.lastPathComponent
            case .hostProfile:
                hostProfileData = data
                hostProfileName = url.lastPathComponent
            case .liveProcessProfile:
                liveProcessProfileData = data
                liveProcessProfileName = url.lastPathComponent
            }
        } catch {
            coordinator.lastError = error.localizedDescription
        }
    }
}
