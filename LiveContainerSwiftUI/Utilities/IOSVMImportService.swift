import Foundation

/// No-op delegate for models created by headless automation.
///
/// UI-initiated actions keep the normal `LCAppListView` delegate. MCP-created
/// models only need the delegate to satisfy the launch flow's optional prompts.
final class IOSVMAutomationAppDelegate: LCAppModelDelegate {
    static let shared = IOSVMAutomationAppDelegate()
    private init() {}
    func closeNavigationView() {}
    func changeAppVisibility(app: LCAppModel) {}
    func jitLaunch(appName: String, classicMode: UInt) async {}
    func jitLaunch(withScript script: String, appName: String, classicMode: UInt) async {}
    func jitLaunch(withPID pid: Int, withScript script: String?, appName: String) async {}
    func showRunWhenMultitaskAlert() async -> Bool? { false }
}

/// Headless IPA import and export used by the in-app MCP service.
@MainActor
enum IOSVMImportService {
    static func install(ipa: URL, overwrite: Bool, enableFrida: Bool,
                        requestedName: String? = nil) async throws -> [String: Any] {
        let fm = FileManager.default
        guard fm.fileExists(atPath: ipa.path) else {
            throw IOSVMAppleError("IPA 不存在：\(ipa.path)")
        }
        let fileValues = try? ipa.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard fileValues?.isRegularFile == true, fileValues?.isSymbolicLink != true else {
            throw IOSVMAppleError("IPA 不是普通文件。")
        }
        guard (fileValues?.fileSize ?? 0) > 0, (fileValues?.fileSize ?? 0) <= 4 * 1024 * 1024 * 1024 else {
            throw IOSVMAppleError("IPA 大小无效。")
        }

        let workspace = try LCManagedDirectory.temporaryWorkspace()
        defer { LCManagedDirectory.cleanup(workspace) }
        let payloadPath = workspace.appendingPathComponent("Payload", isDirectory: true)
        let extractProgress = Progress.discreteProgress(totalUnitCount: 100)
        let extractResult: Int32 = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: extract(ipa.path, workspace.path, extractProgress))
            }
        }
        guard extractResult == 0 else {
            throw IOSVMAppleError("IPA 解压失败（\(extractResult)）。请确认文件是有效 IPA。")
        }
        let payloadContents = try fm.contentsOfDirectory(atPath: payloadPath.path)
        guard let appBundleName = payloadContents.first(where: { $0.hasSuffix(".app") }) else {
            throw IOSVMAppleError("IPA 的 Payload 中没有 .app。")
        }
        let appFolderPath = payloadPath.appendingPathComponent(appBundleName, isDirectory: true)
        guard let newAppInfo = LCAppInfo(bundlePath: appFolderPath.path),
              let bundleIdentifier = newAppInfo.bundleIdentifier(), !bundleIdentifier.isEmpty else {
            throw IOSVMAppleError("无法读取 IPA 中的 Info.plist。")
        }

        let sharedModel = DataManager.shared.model
        let existingApps = (sharedModel.apps + sharedModel.hiddenApps)
        let sameBundleApps = existingApps.filter { $0.appInfo.bundleIdentifier() == bundleIdentifier }
        let defaultFolderName = "\(bundleIdentifier.sanitizeNonACSII()).app"
        let chosenName = requestedName?.trimmingCharacters(in: .whitespacesAndNewlines)
        var folderName = (chosenName?.isEmpty == false ? chosenName! : defaultFolderName)
        guard folderName == URL(fileURLWithPath: folderName).lastPathComponent,
              folderName.hasSuffix(".app"), !folderName.contains("/"), !folderName.contains("\0") else {
            throw IOSVMAppleError("安装目录名无效。")
        }
        var outputFolder = LCPath.bundlePath.appendingPathComponent(folderName, isDirectory: true)
        var appToReplace: LCAppModel?
        if let existing = sameBundleApps.first(where: { $0.appInfo.relativeBundlePath == folderName }) ?? sameBundleApps.first {
            appToReplace = existing
            folderName = existing.appInfo.relativeBundlePath
            outputFolder = URL(fileURLWithPath: existing.appInfo.bundlePath(), isDirectory: true)
        }
        let needsReplacement = appToReplace != nil || fm.fileExists(atPath: outputFolder.path)
        if needsReplacement {
            guard overwrite else {
                throw IOSVMAppleError("同名或同 Bundle ID 的 App 已存在（\(folderName)）。传入 overwrite=true 可覆盖。")
            }
            if appToReplace?.isAppRunning == true {
                throw IOSVMAppleError("目标 App 正在运行，请先关闭后再覆盖安装。")
            }
            if fm.fileExists(atPath: outputFolder.path) {
                try? fm.removeItem(at: outputFolder)
            }
        }
        do {
            try fm.moveItem(at: appFolderPath, to: outputFolder)
        } catch {
            throw IOSVMAppleError("无法写入应用目录：\(error.localizedDescription)")
        }
        func abandon() { try? fm.removeItem(at: outputFolder) }
        guard let finalNewApp = LCAppInfo(bundlePath: outputFolder.path) else {
            abandon()
            throw IOSVMAppleError("无法初始化导入的 App。")
        }
        finalNewApp.relativeBundlePath = folderName
        if enableFrida { finalNewApp.dontInjectTweakLoader = false }

        var warnings: [String] = []
        var signSuccess = false
        var signError: String?
        await withCheckedContinuation { continuation in
            finalNewApp.patchExecAndSignIfNeed(completionHandler: { success, error in
                signSuccess = success
                signError = error
                continuation.resume()
            }, progressHandler: { _ in }, forceSign: false)
        }
        if let signError {
            warnings.append(signSuccess ? "签名完成但有提示：\(signError)" : "签名失败：\(signError)")
        }
        if let appToReplace {
            finalNewApp.autoSaveDisabled = true
            let previous = appToReplace.appInfo
            finalNewApp.isLocked = previous.isLocked
            finalNewApp.isHidden = previous.isHidden
            finalNewApp.isJITNeeded = previous.isJITNeeded
            finalNewApp.isShared = previous.isShared
            finalNewApp.spoofSDKVersion = previous.spoofSDKVersion
            finalNewApp.doSymlinkInbox = previous.doSymlinkInbox
            finalNewApp.containerInfo = previous.containerInfo
            finalNewApp.tweakFolder = previous.tweakFolder
            finalNewApp.selectedLanguage = previous.selectedLanguage
            finalNewApp.dataUUID = previous.dataUUID
            finalNewApp.orientationLock = previous.orientationLock
            finalNewApp.dontInjectTweakLoader = enableFrida ? false : previous.dontInjectTweakLoader
            finalNewApp.hideLiveContainer = previous.hideLiveContainer
            finalNewApp.dontLoadTweakLoader = previous.dontLoadTweakLoader
            finalNewApp.doUseLCBundleId = previous.doUseLCBundleId
            finalNewApp.fixFilePickerNew = previous.fixFilePickerNew
            finalNewApp.fixLocalNotification = previous.fixLocalNotification
            finalNewApp.lastLaunched = previous.lastLaunched
            finalNewApp.jitLaunchScriptJs = previous.jitLaunchScriptJs
            finalNewApp.multitaskSpecified = previous.multitaskSpecified
            finalNewApp.classicMode = previous.classicMode
            finalNewApp.autoSaveDisabled = false
            finalNewApp.save()
        } else {
            finalNewApp.spoofSDKVersion = true
        }
        if enableFrida {
            do {
                try await LCFridaSetup.prepare(finalNewApp)
                if let name = finalNewApp.tweakFolder, !sharedModel.tweakFolderNames.contains(name) {
                    sharedModel.tweakFolderNames.append(name)
                }
            } catch {
                warnings.append("Frida Gadget 配置失败：\(error.localizedDescription)")
            }
        }
        var needsSigning = false
        if !finalNewApp.is32bit {
            if IOSVMDeviceSigning.configured && !finalNewApp.isShared {
                do { try await IOSVMDeviceSigning.sign(finalNewApp) }
                catch { warnings.append("手机签名失败：\(error.localizedDescription)") }
            } else if !IOSVMDeviceSigning.configured {
                do {
                    try LCFridaSetup.requestSigning(finalNewApp)
                    needsSigning = true
                } catch { warnings.append("创建签名请求失败：\(error.localizedDescription)") }
            }
        }
        finalNewApp.installationDate = Date()
        finalNewApp.save()

        let delegate: LCAppModelDelegate = appToReplace?.delegate ?? IOSVMAutomationAppDelegate.shared
        let newModel = LCAppModel(appInfo: finalNewApp, delegate: delegate)
        if let appToReplace {
            if appToReplace.uiIsHidden {
                sharedModel.hiddenApps.removeAll { $0 == appToReplace }
                sharedModel.hiddenApps.append(newModel)
            } else {
                sharedModel.apps.removeAll { $0 == appToReplace }
                sharedModel.apps.append(newModel)
            }
        } else {
            sharedModel.apps.append(newModel)
        }
        if let schemes = finalNewApp.urlSchemes() as? [String], !schemes.isEmpty {
            UserDefaults.lcShared().mutableArrayValue(forKey: "LCGuestURLSchemes").addObjects(from: schemes)
        }
        return [
            "app": folderName,
            "bundleId": bundleIdentifier,
            "displayName": finalNewApp.displayName() ?? bundleIdentifier,
            "replaced": appToReplace != nil,
            "needsSigning": needsSigning,
            "warnings": warnings
        ]
    }

    static func exportIPA(app: LCAppModel) throws -> URL {
        let fm = FileManager.default
        guard let bundlePath = app.appInfo.bundlePath() else {
            throw IOSVMAppleError("无法读取 App 路径。")
        }
        let source = URL(fileURLWithPath: bundlePath, isDirectory: true)
        guard fm.fileExists(atPath: source.path) else {
            throw IOSVMAppleError("App bundle 不存在。")
        }
        let workspace = try LCManagedDirectory.temporaryWorkspace()
        defer { LCManagedDirectory.cleanup(workspace) }
        let payload = workspace.appendingPathComponent("Payload", isDirectory: true)
        try fm.createDirectory(at: payload, withIntermediateDirectories: true)
        let originalName = source.lastPathComponent
        let exportedName = originalName.hasSuffix(".app") ? originalName : originalName + ".app"
        let destination = payload.appendingPathComponent(exportedName, isDirectory: true)
        try fm.copyItem(at: source, to: destination)
        for name in ["LCAppInfo.plist", "LCAppIconLight.png", "LCAppIconDark.png", "LCAppExtension.plist"] {
            try? fm.removeItem(at: destination.appendingPathComponent(name))
        }
        let output = fm.temporaryDirectory.appendingPathComponent("iOSVM-export-\(UUID().uuidString).ipa")
        let rc = sayo_zip_dir(payload.path, output.path, 6, nil, nil)
        guard rc == 0 else {
            try? fm.removeItem(at: output)
            throw IOSVMAppleError("生成 IPA 失败：" + String(cString: sayo_last_error()))
        }
        return output
    }
}
