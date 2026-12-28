import CryptoKit
import Foundation
import UIKit

enum IOSVMMCPError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        switch self { case .message(let text): return text }
    }
}

/// Tool definitions and handlers exposed by the in-app MCP server.
@MainActor
enum IOSVMMCPTools {
    static let definitions: [[String: Any]] = [
        tool("iappvm_list_apps", "列出 iAppVM 中已导入的测试 App、容器、运行状态与调试状态。",
             properties: ["include_hidden": ["type": "boolean", "description": "是否包含已隐藏的 App，默认 true"]], required: []),
        tool("iappvm_get_app", "读取单个测试 App 的详细信息、数据容器、进程与 Frida/网络状态。",
             properties: ["app": ["type": "string", "description": "App 文件夹名、Bundle ID 或显示名"]], required: ["app"]),
        tool("iappvm_list_containers", "列出一个测试 App 的全部数据容器。",
             properties: ["app": ["type": "string"]], required: ["app"]),
        tool("iappvm_launch_app", "启动测试 App。默认使用 App 的测试窗口设置，也可指定容器与首次打开 URL。",
             properties: [
                "app": ["type": "string"],
                "container": ["type": "string", "description": "可选，数据容器 folderName"],
                "multitask": ["type": "boolean", "description": "可选，是否使用独立测试窗口"],
                "open_url": ["type": "string", "description": "可选，传给 Guest 的 URL"],
                "force_jit": ["type": "boolean", "description": "可选，强制使用 JIT 启动"]
             ], required: ["app"]),
        tool("iappvm_stop_app", "关闭指定测试 App 当前所有活动的测试窗口进程。",
             properties: ["app": ["type": "string"]], required: ["app"]),
        tool("iappvm_list_files", "列出测试 App 数据容器中的文件与目录。",
             properties: [
                "app": ["type": "string"],
                "container": ["type": "string", "description": "可选，默认选中容器"],
                "path": ["type": "string", "description": "容器内相对路径，默认根目录"],
                "recursive": ["type": "boolean", "description": "是否递归，默认 false"],
                "limit": ["type": "integer", "description": "最多返回条目数，默认 500"]
             ], required: ["app"]),
        tool("iappvm_read_file", "读取测试 App 沙盒中的文件内容；文本自动按 UTF-8 返回，否则返回 base64。",
             properties: [
                "app": ["type": "string"],
                "container": ["type": "string"],
                "path": ["type": "string"],
                "encoding": ["type": "string", "description": "auto、utf8 或 base64，默认 auto"],
                "max_bytes": ["type": "integer", "description": "最多读取字节数，默认 1048576"]
             ], required: ["app", "path"]),
        tool("iappvm_write_file", "写入或覆盖测试 App 沙盒中的文件，自动创建父目录。",
             properties: [
                "app": ["type": "string"],
                "container": ["type": "string"],
                "path": ["type": "string"],
                "content": ["type": "string"],
                "encoding": ["type": "string", "description": "utf8 或 base64，默认 utf8"]
             ], required: ["app", "path", "content"]),
        tool("iappvm_delete_path", "删除测试 App 沙盒中的文件或目录。",
             properties: [
                "app": ["type": "string"],
                "container": ["type": "string"],
                "path": ["type": "string"],
                "recursive": ["type": "boolean", "description": "删除目录时必须为 true"]
             ], required: ["app", "path"]),
        tool("iappvm_export_sandbox", "将测试 App 的一个数据容器目录打包为 ZIP，并返回下载地址。",
             properties: [
                "app": ["type": "string"],
                "container": ["type": "string"],
                "path": ["type": "string", "description": "可选，容器内要导出的子目录，默认根目录"]
             ], required: ["app"]),
        tool("iappvm_export_ipa", "将测试 App 当前导入的 bundle 导出为 IPA，并返回下载地址。",
             properties: ["app": ["type": "string"]], required: ["app"]),
        tool("iappvm_import_ipa", "导入 IPA 到 iAppVM。支持 http(s) URL 或 iAppVM 文档目录内的 IPA 路径。",
             properties: [
                "url": ["type": "string", "description": "http(s) IPA 下载地址"],
                "path": ["type": "string", "description": "或者 Documents 下的相对/绝对路径，如 iOSVM/MCP/Uploads/Demo.ipa"],
                "overwrite": ["type": "boolean", "description": "同名或同 Bundle ID 是否覆盖，默认 true"],
                "enable_frida": ["type": "boolean", "description": "导入时是否配置 Frida Gadget，默认 false"],
                "name": ["type": "string", "description": "可选，目标文件夹名（需以 .app 结尾）"]
             ], required: []),
        tool("iappvm_screenshot", "截取当前 iAppVM 窗口或指定测试 App 的独立测试窗口，并返回 PNG 下载地址。",
             properties: [
                "app": ["type": "string", "description": "可选，截取指定测试 App 正在运行的独立测试窗口"],
                "container": ["type": "string", "description": "可选，目标测试 App 的数据容器 folderName"]
             ], required: []),
        tool("iappvm_list_guest_keychain", "列出测试 App 当前数据容器所属 Guest Keychain 的条目元数据。",
             properties: ["app": ["type": "string"], "container": ["type": "string"]], required: ["app"]),
        tool("iappvm_read_guest_keychain", "读取指定 Guest Keychain 条目的内容（测试数据，直接返回导出文本）。",
             properties: [
                "app": ["type": "string"],
                "container": ["type": "string"],
                "item_id": ["type": "string", "description": "来自 list_guest_keychain 的 id"]
             ], required: ["app", "item_id"]),
        tool("iappvm_get_network_settings", "读取某个测试 App 的网络捕获与代理配置。",
             properties: ["app": ["type": "string"]], required: ["app"]),
        tool("iappvm_set_network_settings", "设置测试 App 的网络捕获、代理、TLS 绕过与身份捕获配置（下次启动生效）。",
             properties: [
                "app": ["type": "string"],
                "capture": ["type": "boolean"],
                "bodies": ["type": "boolean"],
                "proxy_type": ["type": "string", "description": "off、http 或 socks5"],
                "host": ["type": "string"],
                "port": ["type": "integer"],
                "tls_bypass": ["type": "boolean"],
                "tls_identities": ["type": "boolean"]
             ], required: ["app"]),
        tool("iappvm_list_network_events", "读取测试 App 网络捕获会话与最近的流量事件（JSONL 中的请求/响应元数据）。",
             properties: [
                "app": ["type": "string"],
                "container": ["type": "string"],
                "session": ["type": "string", "description": "可选，traffic-*.jsonl 文件名"],
                "limit": ["type": "integer", "description": "最多事件条数，默认 200"]
             ], required: ["app"]),
        tool("iappvm_list_tls_identities", "列出测试 App 捕获到的 TLS 客户端身份与 PKCS#12 文件。",
             properties: ["app": ["type": "string"], "container": ["type": "string"]], required: ["app"]),
        tool("iappvm_export_tls_identity", "下载测试 App 捕获到的客户端身份 .p12 文件（含测试私钥）。",
             properties: [
                "app": ["type": "string"],
                "container": ["type": "string"],
                "identity_id": ["type": "string"]
             ], required: ["app", "identity_id"]),
        tool("iappvm_get_frida_status", "读取测试 App 的 Frida Gadget、脚本选择、配置与最近调试会话状态。",
             properties: ["app": ["type": "string"], "container": ["type": "string"]], required: ["app"]),
        tool("iappvm_list_frida_scripts", "列出 iAppVM 全局 Frida 脚本库。",
             properties: [:], required: []),
        tool("iappvm_read_frida_script", "读取 Frida 脚本库中某个脚本的源码。",
             properties: ["script_id": ["type": "string"]], required: ["script_id"]),
        tool("iappvm_save_frida_script", "新建或更新 Frida 脚本库中的脚本。",
             properties: [
                "script_id": ["type": "string", "description": "可选，更新已有脚本时传入 UUID"],
                "name": ["type": "string"],
                "source": ["type": "string", "description": "JS 源码"]
             ], required: ["name", "source"]),
        tool("iappvm_get_logs", "读取测试 App 最近一次调试会话的控制台或手机脚本日志。",
             properties: [
                "app": ["type": "string"],
                "container": ["type": "string"],
                "session": ["type": "string", "description": "可选 session-* 目录名"],
                "source": ["type": "string", "description": "console、phone 或 all，默认 all"],
                "limit": ["type": "integer", "description": "最多字节/条数，默认 65536"]
             ], required: ["app"])
    ]

    // MARK: - Dispatch

    static func call(name: String, arguments: [String: Any],
                     context: IOSVMMCPToolContext) async throws -> Any {
        switch name {
        case "iappvm_list_apps":
            let includeHidden = (arguments["include_hidden"] as? Bool) ?? true
            let shared = DataManager.shared.model
            var apps = shared.apps
            if includeHidden { apps.append(contentsOf: shared.hiddenApps) }
            return ["apps": apps.map(summary)]
        case "iappvm_get_app":
            let app = try resolveApp(requiredString(arguments, "app"))
            return try appDetail(app, arguments: arguments)
        case "iappvm_list_containers":
            let app = try resolveApp(requiredString(arguments, "app"))
            return ["app": app.appInfo.relativeBundlePath ?? "", "containers": containers(app)]
        case "iappvm_launch_app":
            return try await launch(arguments)
        case "iappvm_stop_app":
            return try stop(arguments)
        case "iappvm_list_files":
            return try listFiles(arguments)
        case "iappvm_read_file":
            return try readFile(arguments)
        case "iappvm_write_file":
            return try writeFile(arguments)
        case "iappvm_delete_path":
            return try deletePath(arguments)
        case "iappvm_export_sandbox":
            return try exportSandbox(arguments, context: context)
        case "iappvm_export_ipa":
            let app = try resolveApp(requiredString(arguments, "app"))
            let file = try IOSVMImportService.exportIPA(app: app)
            let published = try IOSVMMCPServer.shared.registerExport(
                fileURL: file,
                filename: "\(app.bundleIdentifier)-\(app.version).ipa"
            )
            return withDownloadURL(published, context: context)
        case "iappvm_import_ipa":
            return try await importIPA(arguments)
        case "iappvm_screenshot":
            return try await screenshot(arguments: arguments, context: context)
        case "iappvm_list_guest_keychain":
            return try listGuestKeychain(arguments)
        case "iappvm_read_guest_keychain":
            return try readGuestKeychain(arguments)
        case "iappvm_get_network_settings":
            return try getNetworkSettings(arguments)
        case "iappvm_set_network_settings":
            return try setNetworkSettings(arguments)
        case "iappvm_list_network_events":
            return try listNetworkEvents(arguments)
        case "iappvm_list_tls_identities":
            return try listTLSIdentities(arguments)
        case "iappvm_export_tls_identity":
            return try exportTLSIdentity(arguments, context: context)
        case "iappvm_get_frida_status":
            return try fridaStatus(arguments)
        case "iappvm_list_frida_scripts":
            return ["scripts": try LCFridaScriptStore.list().map(scriptSummary)]
        case "iappvm_read_frida_script":
            let id = try requiredUUID(arguments, "script_id")
            guard let script = try LCFridaScriptStore.list().first(where: { $0.id == id }) else {
                throw IOSVMMCPError.message("找不到 Frida 脚本。")
            }
            return ["id": script.id.uuidString, "name": script.name,
                    "modifiedAt": ISO8601DateFormatter().string(from: script.modifiedAt),
                    "source": try LCFridaScriptStore.source(script)]
        case "iappvm_save_frida_script":
            let name = try requiredStringChecked(arguments, "name")
            let source = try requiredStringChecked(arguments, "source")
            let id = (arguments["script_id"] as? String).flatMap { UUID(uuidString: $0) }
            let saved = try LCFridaScriptStore.save(id: id, name: name, source: source)
            return ["script": scriptSummary(saved)]
        case "iappvm_get_logs":
            return try logs(arguments)
        default:
            return try await callAdvanced(name: name, arguments: arguments, context: context)
        }
    }

    // MARK: - App lifecycle

    private static func summary(_ app: LCAppModel) -> [String: Any] {
        [
            "app": app.appInfo.relativeBundlePath ?? "",
            "bundleId": app.bundleIdentifier,
            "displayName": app.displayName,
            "version": app.version,
            "hidden": app.uiIsHidden,
            "running": app.isAppRunning,
            "is32bit": app.uiIs32bit,
            "jitNeeded": app.uiIsJITNeeded,
            "selectedContainer": app.uiSelectedContainer?.folderName ?? app.uiDefaultDataFolder ?? "",
            "containerCount": app.uiContainers.count,
            "tweakFolder": app.uiTweakFolder ?? "",
            "fridaEnabled": LCFridaSetup.enabled(app.appInfo),
            "fridaVersion": fridaVersion(app.appInfo)
        ]
    }

    private static func fridaVersion(_ info: LCAppInfo) -> String {
        guard let folder = LCFridaSetup.folder(for: info),
              let selection = try? LCFridaScriptStore.selection(folder: folder) else { return "" }
        return selection.gadgetVersion ?? ""
    }

    private static func containers(_ app: LCAppModel) -> [[String: Any]] {
        app.uiContainers.map { container in
            [
                "folderName": container.folderName,
                "name": container.name,
                "path": container.containerURL.path,
                "keychainGroupId": container.keychainGroupId,
                "selected": app.uiSelectedContainer?.folderName == container.folderName
            ]
        }
    }

    private static func resolveApp(_ selector: String) throws -> LCAppModel {
        let shared = DataManager.shared.model
        let all = shared.apps + shared.hiddenApps
        let matches = all.filter {
            $0.appInfo.relativeBundlePath == selector ||
            $0.bundleIdentifier == selector ||
            $0.displayName == selector
        }
        if let exact = matches.first(where: { $0.appInfo.relativeBundlePath == selector }) { return exact }
        if let first = matches.first { return first }
        throw IOSVMMCPError.message("找不到 App：\(selector)。先用 iappvm_list_apps 查看可用 app 标识。")
    }

    private static func resolveContainer(_ app: LCAppModel, _ requested: String?) throws -> LCContainer {
        if let requested, !requested.isEmpty {
            guard let container = app.uiContainers.first(where: { $0.folderName == requested || $0.name == requested }) else {
                throw IOSVMMCPError.message("找不到数据容器：\(requested)。可用容器：\(app.uiContainers.map(\.folderName).joined(separator: ", "))")
            }
            return container
        }
        if let selected = app.uiSelectedContainer ?? app.uiContainers.first { return selected }
        if let defaultName = app.uiDefaultDataFolder,
           let fallback = app.uiContainers.first(where: { $0.folderName == defaultName }) { return fallback }
        throw IOSVMMCPError.message("该 App 尚无数据容器。请先启动一次 App 创建容器。")
    }

    private static func appDetail(_ app: LCAppModel, arguments: [String: Any]) throws -> [String: Any] {
        var result = summary(app)
        result["containers"] = containers(app)
        let processes = IOSVMProcessRegistry.shared.records(forBundle: app.appInfo.relativeBundlePath ?? "")
            .compactMap { $0 as? [String: Any] }
        result["processes"] = processes
        if let container = try? resolveContainer(app, arguments["container"] as? String) {
            result["selectedContainer"] = container.folderName
            let relative = app.appInfo.relativeBundlePath ?? ""
            let url = IOSVMGuestAccess.networkSettings(bundle: relative, documents: LCPath.docPath)
            if let data = try? Data(contentsOf: url),
               let settings = try? JSONDecoder().decode(LCNetworkSettings.self, from: data) {
                result["networkSettings"] = settingsDictionary(settings)
            }
        }
        let folder = LCFridaSetup.folder(for: app.appInfo)
        result["fridaEnabled"] = LCFridaSetup.enabled(app.appInfo)
        result["fridaFolder"] = folder?.path ?? ""
        if let folder, let selection = try? LCFridaScriptStore.selection(folder: folder) {
            result["fridaSelection"] = selectionSummary(selection)
        }
        return result
    }

    private static func launch(_ arguments: [String: Any]) async throws -> [String: Any] {
        let app = try resolveApp(requiredString(arguments, "app"))
        if let requested = arguments["container"] as? String, !requested.isEmpty {
            let container = try resolveContainer(app, requested)
            app.uiSelectedContainer = container
        }
        let multitask = arguments["multitask"] as? Bool
        let openURL = arguments["open_url"] as? String
        let forceJIT = arguments["force_jit"] as? Bool
        try await app.runApp(multitask: multitask,
                             containerFolderName: app.uiSelectedContainer?.folderName,
                             urlStr: openURL, forceJIT: forceJIT)
        try? await Task.sleep(nanoseconds: 500_000_000)
        return ["app": app.appInfo.relativeBundlePath ?? "", "running": app.isAppRunning,
                "processes": IOSVMProcessRegistry.shared.records(forBundle: app.appInfo.relativeBundlePath ?? "")
                    .compactMap { $0 as? [String: Any] }]
    }

    private static func stop(_ arguments: [String: Any]) throws -> [String: Any] {
        let app = try resolveApp(requiredString(arguments, "app"))
        let records = IOSVMProcessRegistry.shared.records(forBundle: app.appInfo.relativeBundlePath ?? "")
            .compactMap { $0 as? [String: Any] }
        let active = records.filter { ["preparing", "spawned", "running", "stopping"].contains($0["state"] as? String ?? "") }
        for record in active {
            if let id = record["id"] as? String {
                NotificationCenter.default.post(name: Notification.Name("IOSVMStopGuest"), object: nil, userInfo: ["id": id])
            }
        }
        return ["app": app.appInfo.relativeBundlePath ?? "", "stoppedRecords": active.count, "processes": records]
    }

    // MARK: - Sandbox

    private static func sandboxRoot(_ arguments: [String: Any]) throws -> (LCAppModel, LCContainer, URL) {
        let app = try resolveApp(requiredString(arguments, "app"))
        let container = try resolveContainer(app, arguments["container"] as? String)
        return (app, container, container.containerURL.standardizedFileURL)
    }

    private static func safeURL(root: URL, relative: String, forWriting: Bool = false) throws -> URL {
        let trimmed = relative.trimmingCharacters(in: .whitespacesAndNewlines)
        let candidate: URL
        if trimmed.isEmpty || trimmed == "." {
            candidate = root
        } else {
            guard !trimmed.hasPrefix("/") else { throw IOSVMMCPError.message("路径必须是容器内相对路径。") }
            candidate = root.appendingPathComponent(trimmed).standardizedFileURL
        }
        let rootResolved = root.standardizedFileURL.resolvingSymlinksInPath()
        let prefix = rootResolved.path + "/"
        guard candidate.path == rootResolved.path || candidate.path.hasPrefix(prefix) else {
            throw IOSVMMCPError.message("路径超出当前 Guest 数据容器。")
        }
        if FileManager.default.fileExists(atPath: candidate.path) {
            let resolved = candidate.resolvingSymlinksInPath().standardizedFileURL
            guard resolved.path == rootResolved.path || resolved.path.hasPrefix(prefix) else {
                throw IOSVMMCPError.message("路径包含指向容器外部的符号链接。")
            }
            return resolved
        }
        let parent = candidate.deletingLastPathComponent()
        var existing = parent
        while !FileManager.default.fileExists(atPath: existing.path), existing.path != "/" {
            existing = existing.deletingLastPathComponent()
        }
        let resolvedExisting = existing.resolvingSymlinksInPath().standardizedFileURL
        guard resolvedExisting.path == rootResolved.path || resolvedExisting.path.hasPrefix(prefix) else {
            throw IOSVMMCPError.message("父目录包含指向容器外部的符号链接。")
        }
        return candidate
    }

    private static func listFiles(_ arguments: [String: Any]) throws -> [String: Any] {
        let (_, container, root) = try sandboxRoot(arguments)
        let relative = (arguments["path"] as? String) ?? ""
        let base = try safeURL(root: root, relative: relative)
        let recursive = (arguments["recursive"] as? Bool) ?? false
        let limit = min(max((arguments["limit"] as? Int) ?? 500, 1), 5000)
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey, .isRegularFileKey]
        var entries: [[String: Any]] = []
        func add(_ url: URL) {
            guard entries.count < limit,
                  let values = try? url.resourceValues(forKeys: Set(keys)) else { return }
            let relativePath = url.standardizedFileURL.path
            let basePath = root.resolvingSymlinksInPath().path + "/"
            let short = relativePath.hasPrefix(basePath) ? String(relativePath.dropFirst(basePath.count)) : relativePath
            var item: [String: Any] = [
                "name": url.lastPathComponent,
                "path": short,
                "directory": values.isDirectory == true,
                "symlink": values.isSymbolicLink == true,
                "size": values.fileSize ?? 0
            ]
            if let modified = values.contentModificationDate { item["modifiedAt"] = ISO8601DateFormatter().string(from: modified) }
            entries.append(item)
        }
        if recursive {
            guard let enumerator = fm.enumerator(at: base, includingPropertiesForKeys: keys,
                                                  options: [], errorHandler: { _, _ in true }) else {
                throw IOSVMMCPError.message("无法读取目录。")
            }
            for case let url as URL in enumerator {
                if entries.count >= limit { break }
                add(url)
            }
        } else {
            let names = try fm.contentsOfDirectory(at: base, includingPropertiesForKeys: keys, options: [])
                .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
            for url in names {
                if entries.count >= limit { break }
                add(url)
            }
        }
        return ["app": container.name == container.folderName ? container.folderName : container.name,
                "container": container.folderName, "root": container.containerURL.path,
                "path": relative, "entries": entries, "truncated": entries.count >= limit, "limit": limit]
    }

    private static func readFile(_ arguments: [String: Any]) throws -> [String: Any] {
        let (_, container, root) = try sandboxRoot(arguments)
        let relative = try requiredStringChecked(arguments, "path")
        let url = try safeURL(root: root, relative: relative)
        let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard values?.isRegularFile == true, values?.isSymbolicLink != true else {
            throw IOSVMMCPError.message("不是普通文件：\(relative)")
        }
        let maxBytes = min(max((arguments["max_bytes"] as? Int) ?? 1_048_576, 1), 16 * 1024 * 1024)
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let raw = try handle.read(upToCount: maxBytes + 1) ?? Data()
        let slice = Data(raw.prefix(maxBytes))
        let totalSize = values?.fileSize ?? raw.count
        let encoding = (arguments["encoding"] as? String ?? "auto").lowercased()
        var result: [String: Any] = [
            "container": container.folderName, "path": relative,
            "size": totalSize, "returnedBytes": slice.count,
            "truncated": raw.count > slice.count || totalSize > slice.count
        ]
        if encoding == "base64" {
            result["encoding"] = "base64"
            result["content"] = Data(slice).base64EncodedString()
        } else if encoding == "utf8" {
            guard let text = String(data: slice, encoding: .utf8) else {
                throw IOSVMMCPError.message("文件不是有效 UTF-8；可使用 encoding=base64。")
            }
            result["encoding"] = "utf8"
            result["content"] = text
        } else {
            if let text = String(data: slice, encoding: .utf8) {
                result["encoding"] = "utf8"
                result["content"] = text
            } else {
                result["encoding"] = "base64"
                result["content"] = Data(slice).base64EncodedString()
            }
        }
        return result
    }

    private static func writeFile(_ arguments: [String: Any]) throws -> [String: Any] {
        let (_, container, root) = try sandboxRoot(arguments)
        let relative = try requiredStringChecked(arguments, "path")
        guard relative != ".", !relative.isEmpty else { throw IOSVMMCPError.message("不能写入容器根目录。") }
        let url = try safeURL(root: root, relative: relative, forWriting: true)
        guard url.path != root.path else { throw IOSVMMCPError.message("路径不能是容器根目录。") }
        let encoding = (arguments["encoding"] as? String ?? "utf8").lowercased()
        let content = try requiredStringChecked(arguments, "content")
        let data: Data
        if encoding == "base64" {
            guard let decoded = Data(base64Encoded: content) else {
                throw IOSVMMCPError.message("content 不是有效 base64。")
            }
            data = decoded
        } else {
            data = Data(content.utf8)
        }
        guard data.count <= 16 * 1024 * 1024 else {
            throw IOSVMMCPError.message("单次写入超过 16 MiB；大文件请使用文件导出/导入流程。")
        }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if FileManager.default.fileExists(atPath: url.path) {
            let values = try? url.resourceValues(forKeys: [.isDirectoryKey])
            if values?.isDirectory == true { throw IOSVMMCPError.message("目标路径是目录。") }
        }
        try data.write(to: url, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        return ["container": container.folderName, "path": relative, "bytesWritten": data.count]
    }

    private static func deletePath(_ arguments: [String: Any]) throws -> [String: Any] {
        let (_, container, root) = try sandboxRoot(arguments)
        let relative = try requiredStringChecked(arguments, "path")
        let url = try safeURL(root: root, relative: relative)
        guard url.path != root.resolvingSymlinksInPath().path else {
            throw IOSVMMCPError.message("不能删除数据容器根目录。")
        }
        let recursive = (arguments["recursive"] as? Bool) ?? false
        let isDir = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
        if isDir && !recursive {
            throw IOSVMMCPError.message("路径是目录；如需删除请传 recursive=true。")
        }
        try FileManager.default.removeItem(at: url)
        return ["container": container.folderName, "path": relative, "deleted": true, "directory": isDir]
    }

    private static func exportSandbox(_ arguments: [String: Any], context: IOSVMMCPToolContext) throws -> [String: Any] {
        let (app, container, root) = try sandboxRoot(arguments)
        let relative = (arguments["path"] as? String) ?? ""
        let source = try safeURL(root: root, relative: relative)
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: source.path, isDirectory: &isDir), isDir.boolValue else {
            throw IOSVMMCPError.message("导出路径不是目录：\(relative)")
        }
        let archive = try LCContainerExport.archive(source: source)
        let suffix = relative.isEmpty ? container.folderName : URL(fileURLWithPath: relative).lastPathComponent
        let published = try IOSVMMCPServer.shared.registerExport(fileURL: archive, filename: "\(app.displayName)-\(suffix).zip")
        var result = withDownloadURL(published, context: context)
        result["app"] = app.appInfo.relativeBundlePath ?? ""
        result["container"] = container.folderName
        result["path"] = relative
        return result
    }

    private static func withDownloadURL(_ published: [String: Any], context: IOSVMMCPToolContext) -> [String: Any] {
        var result = published
        let host = context.hostHeader ?? "127.0.0.1:\(IOSVMMCPServer.shared.port)"
        if let path = published["downloadPath"] as? String {
            result["downloadUrl"] = "http://\(host)\(path)"
        }
        return result
    }

    // MARK: - Import / IPA

    private static func importIPA(_ arguments: [String: Any]) async throws -> [String: Any] {
        let overwrite = (arguments["overwrite"] as? Bool) ?? true
        let enableFrida = (arguments["enable_frida"] as? Bool) ?? false
        let name = arguments["name"] as? String
        var sourceURL: URL?
        var downloaded = false
        if let rawURL = arguments["url"] as? String, !rawURL.isEmpty {
            guard let url = URL(string: rawURL) else { throw IOSVMMCPError.message("url 无效。") }
            if url.isFileURL {
                guard FileManager.default.fileExists(atPath: url.path) else { throw IOSVMMCPError.message("文件不存在。") }
                sourceURL = url
            } else {
                let (temporary, response) = try await URLSession.shared.download(from: url)
                if let http = response as? HTTPURLResponse, !(200...399).contains(http.statusCode) {
                    throw IOSVMMCPError.message("下载 IPA 失败：HTTP \(http.statusCode)")
                }
                let destination = FileManager.default.temporaryDirectory
                    .appendingPathComponent("iOSVM-mcp-\(UUID().uuidString).ipa")
                try? FileManager.default.removeItem(at: destination)
                try FileManager.default.moveItem(at: temporary, to: destination)
                sourceURL = destination
                downloaded = true
            }
        } else if let path = arguments["path"] as? String, !path.isEmpty {
            let doc = LCPath.docPath.standardizedFileURL
            let candidate: URL
            if path.hasPrefix("/") {
                candidate = URL(fileURLWithPath: path).standardizedFileURL
            } else {
                candidate = doc.appendingPathComponent(path).standardizedFileURL
            }
            let prefix = doc.path + "/"
            guard candidate.path.hasPrefix(prefix) else {
                throw IOSVMMCPError.message("path 必须位于 iAppVM Documents 目录内。")
            }
            guard FileManager.default.fileExists(atPath: candidate.path) else {
                throw IOSVMMCPError.message("找不到 IPA：\(path)")
            }
            sourceURL = candidate
        }
        guard let sourceURL else {
            throw IOSVMMCPError.message("需要提供 url 或 path。")
        }
        if downloaded {
            defer { try? FileManager.default.removeItem(at: sourceURL) }
            let result = try await IOSVMImportService.install(ipa: sourceURL, overwrite: overwrite,
                                                              enableFrida: enableFrida, requestedName: name)
            return result
        }
        return try await IOSVMImportService.install(ipa: sourceURL, overwrite: overwrite,
                                                    enableFrida: enableFrida, requestedName: name)
    }

    // MARK: - Screenshot

    private struct IOSVMScreenshotTarget {
        let app: LCAppModel
        let container: LCContainer
        let record: [String: Any]
    }

    private static func screenshot(arguments: [String: Any],
                                   context: IOSVMMCPToolContext) async throws -> [String: Any] {
        if let target = try screenshotTarget(arguments) {
            do {
                return try await captureGuestScreenshot(target, context: context)
            } catch {
                if let explicitApp = arguments["app"] as? String,
                   !explicitApp.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    throw error
                }
                var result = try captureHostWindow(context: context)
                result["warning"] = error.localizedDescription
                return result
            }
        }
        return try captureHostWindow(context: context)
    }

    private static func screenshotTarget(_ arguments: [String: Any]) throws -> IOSVMScreenshotTarget? {
        let shared = DataManager.shared.model
        let apps = shared.apps + shared.hiddenApps
        let explicitApp = (arguments["app"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let requestedContainer = (arguments["container"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let selectedApps: [LCAppModel]
        if let explicitApp, !explicitApp.isEmpty {
            let app = try resolveApp(explicitApp)
            if let requestedContainer, !requestedContainer.isEmpty {
                _ = try resolveContainer(app, requestedContainer)
            }
            selectedApps = [app]
        } else {
            selectedApps = apps
        }
        var candidates: [(LCAppModel, [String: Any])] = []
        for app in selectedApps {
            let records = IOSVMProcessRegistry.shared.records(forBundle: app.appInfo.relativeBundlePath ?? "")
                .compactMap { $0 as? [String: Any] }
                .filter { ($0["state"] as? String) == "running" }
                .filter {
                    requestedContainer?.isEmpty != false || ($0["container"] as? String) == requestedContainer
                }
            candidates.append(contentsOf: records.map { (app, $0) })
        }
        guard let selected = candidates.sorted(by: {
            (($0.1["startedAt"] as? Double) ?? 0) > (($1.1["startedAt"] as? Double) ?? 0)
        }).first else {
            if let explicitApp, !explicitApp.isEmpty {
                throw IOSVMMCPError.message("指定 App 当前没有运行中的独立测试窗口；请先用 iappvm_launch_app 并设置 multitask=true 启动。")
            }
            return nil
        }
        let folderName = selected.1["container"] as? String ?? ""
        guard let container = selected.0.uiContainers.first(where: { $0.folderName == folderName }) else {
            throw IOSVMMCPError.message("找不到测试窗口对应的数据容器：\(folderName)。")
        }
        return IOSVMScreenshotTarget(app: selected.0, container: container, record: selected.1)
    }

    private static func captureGuestScreenshot(_ target: IOSVMScreenshotTarget,
                                               context: IOSVMMCPToolContext) async throws -> [String: Any] {
        // The host cannot render the extension's remote SwiftUI/UIKit hierarchy.
        // Ask LiveProcess to capture its own window through a request/result file
        // pair inside the guest data container, which both processes can access.
        let fm = FileManager.default
        let root = target.container.containerURL.appendingPathComponent("Library/iOSVM/MCP/Screenshots", isDirectory: true)
        let requests = root.appendingPathComponent("requests", isDirectory: true)
        let results = root.appendingPathComponent("results", isDirectory: true)
        for directory in [root, requests, results] {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true,
                                   attributes: [.posixPermissions: 0o700])
            try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        }
        let requestID = UUID().uuidString
        let requestURL = requests.appendingPathComponent(requestID + ".json")
        let processingURL = requests.appendingPathComponent(requestID + ".processing")
        let resultURL = results.appendingPathComponent(requestID + ".json")
        let imageURL = results.appendingPathComponent(requestID + ".png")
        defer {
            for url in [requestURL, processingURL, resultURL, imageURL] {
                try? fm.removeItem(at: url)
            }
        }
        let relative = target.app.appInfo.relativeBundlePath ?? ""
        let now = Date()
        let request: [String: Any] = [
            "id": requestID,
            "app": relative,
            "container": target.container.folderName,
            "createdAt": now.timeIntervalSince1970,
            "deadline": now.addingTimeInterval(3.0).timeIntervalSince1970
        ]
        try JSONSerialization.data(withJSONObject: request, options: [.sortedKeys])
            .write(to: requestURL, options: .atomic)
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: requestURL.path)

        let deadline = now.addingTimeInterval(3.0)
        while Date() < deadline {
            if let data = try? Data(contentsOf: resultURL),
               let result = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                if result["status"] as? String == "ok",
                   let png = try? Data(contentsOf: imageURL),
                   png.count <= 64 * 1024 * 1024,
                   let dimensions = pngDimensions(png) {
                    let temporary = fm.temporaryDirectory
                        .appendingPathComponent("iOSVM-screenshot-\(requestID).png")
                    try png.write(to: temporary, options: .atomic)
                    let published = try IOSVMMCPServer.shared.registerExport(
                        fileURL: temporary, filename: "iappvm-screenshot.png"
                    )
                    var response = withDownloadURL(published, context: context)
                    response["source"] = "guest-window"
                    response["app"] = relative
                    response["container"] = target.container.folderName
                    response["pid"] = target.record["pid"] ?? 0
                    response["width"] = dimensions.width
                    response["height"] = dimensions.height
                    return response
                }
                let message = result["error"] as? String ?? "测试窗口截图失败。"
                throw IOSVMMCPError.message(message)
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        throw IOSVMMCPError.message("测试窗口没有响应截图请求；请确认 App 仍在运行且处于前台。")
    }

    private static func pngDimensions(_ data: Data) -> (width: Int, height: Int)? {
        let signature: [UInt8] = [137, 80, 78, 71, 13, 10, 26, 10]
        guard data.count >= 24, Array(data.prefix(8)) == signature else { return nil }
        let width = data[16..<20].reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        let height = data[20..<24].reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        guard width > 0, height > 0 else { return nil }
        return (Int(width), Int(height))
    }

    private static func captureHostWindow(context: IOSVMMCPToolContext) throws -> [String: Any] {
        guard let window = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .flatMap({ $0.windows })
            .first(where: { $0.isKeyWindow }) else {
            throw IOSVMMCPError.message("找不到当前窗口。")
        }
        let renderer = UIGraphicsImageRenderer(bounds: window.bounds)
        let image = renderer.image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        guard let data = image.pngData() else { throw IOSVMMCPError.message("截图失败。") }
        let temporary = FileManager.default.temporaryDirectory
            .appendingPathComponent("iOSVM-screenshot-\(UUID().uuidString).png")
        try data.write(to: temporary, options: .atomic)
        let published = try IOSVMMCPServer.shared.registerExport(fileURL: temporary, filename: "iappvm-screenshot.png")
        var result = withDownloadURL(published, context: context)
        result["source"] = "iAppVM-window"
        return result
    }

    // MARK: - Guest Keychain

    private static func listGuestKeychain(_ arguments: [String: Any]) throws -> [String: Any] {
        let (_, container, _) = try sandboxRoot(arguments)
        let snapshot = try LCGuestKeychainBrowser.snapshot(for: container, authenticationContext: nil)
        let items: [[String: Any]] = snapshot.items.map { item in
            var value = LCGuestKeychainBrowser.metadataDictionary(item)
            value["id"] = item.id
            return value
        }
        return ["container": container.folderName, "accessGroup": snapshot.accessGroup,
                "group": snapshot.groupTitle, "items": items, "warnings": snapshot.warnings]
    }

    private static func readGuestKeychain(_ arguments: [String: Any]) throws -> [String: Any] {
        let (_, container, _) = try sandboxRoot(arguments)
        let itemID = try requiredStringChecked(arguments, "item_id")
        let snapshot = try LCGuestKeychainBrowser.snapshot(for: container, authenticationContext: nil)
        guard let item = snapshot.items.first(where: { $0.id == itemID }) else {
            throw IOSVMMCPError.message("当前 Guest Keychain 中找不到条目：\(itemID)")
        }
        let value = try LCGuestKeychainBrowser.reveal(item, in: container, authenticationContext: nil)
        var result = LCGuestKeychainBrowser.metadataDictionary(item)
        result["id"] = item.id
        result["value"] = value.exportText
        result["note"] = value.note ?? ""
        return result
    }

    // MARK: - Network / TLS

    private static func networkRoot(_ container: LCContainer) -> URL {
        container.containerURL.appendingPathComponent("Library/iOSVM/Network", isDirectory: true)
    }

    private static func settingsDictionary(_ settings: LCNetworkSettings) -> [String: Any] {
        ["capture": settings.capture, "bodies": settings.bodies, "proxyType": settings.proxyType,
         "host": settings.host, "port": settings.port, "tlsBypass": settings.tlsBypass,
         "tlsIdentities": settings.tlsIdentities]
    }

    private static func getNetworkSettings(_ arguments: [String: Any]) throws -> [String: Any] {
        let app = try resolveApp(requiredString(arguments, "app"))
        let relative = app.appInfo.relativeBundlePath ?? ""
        let url = IOSVMGuestAccess.networkSettingsDirectory(documents: LCPath.docPath)
            .appendingPathComponent(relative + ".json")
        var settings = LCNetworkSettings()
        if let data = try? Data(contentsOf: url),
           let decoded = try? JSONDecoder().decode(LCNetworkSettings.self, from: data) {
            settings = decoded
        }
        return ["app": relative, "settings": settingsDictionary(settings), "path": url.path]
    }

    private static func setNetworkSettings(_ arguments: [String: Any]) throws -> [String: Any] {
        let app = try resolveApp(requiredString(arguments, "app"))
        let relative = app.appInfo.relativeBundlePath ?? ""
        let url = IOSVMGuestAccess.networkSettings(bundle: relative, documents: LCPath.docPath)
        var settings = LCNetworkSettings()
        if let data = try? Data(contentsOf: url),
           let decoded = try? JSONDecoder().decode(LCNetworkSettings.self, from: data) {
            settings = decoded
        }
        if let value = arguments["capture"] as? Bool { settings.capture = value }
        if let value = arguments["bodies"] as? Bool { settings.bodies = value }
        if let value = arguments["proxy_type"] as? String { settings.proxyType = value }
        if let value = arguments["host"] as? String { settings.host = value }
        if let value = arguments["port"] as? Int { settings.port = value }
        if let value = arguments["tls_bypass"] as? Bool { settings.tlsBypass = value }
        if let value = arguments["tls_identities"] as? Bool { settings.tlsIdentities = value }
        try settings.validate()
        let data = try JSONEncoder().encode(settings)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        return ["app": relative, "settings": settingsDictionary(settings), "path": url.path,
                "restartRequired": app.isAppRunning]
    }

    private static func listNetworkEvents(_ arguments: [String: Any]) throws -> [String: Any] {
        let (_, container, root) = try sandboxRoot(arguments)
        let directory = networkRoot(container)
        guard (try? LCFridaLogBoundary.directory(directory, inside: root)) != nil else {
            return ["container": container.folderName, "sessions": [], "events": [], "message": "尚无网络捕获目录。"]
        }
        let files = ((try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.lastPathComponent.hasPrefix("traffic-") && $0.pathExtension == "jsonl" }
            .sorted { $0.lastPathComponent > $1.lastPathComponent }
        let requested = arguments["session"] as? String
        let selected = requested.flatMap { name in files.first(where: { $0.lastPathComponent == name }) }
            ?? files.first
        var events: [[String: Any]] = []
        if let selected {
            let limitBytes = 2 * 1024 * 1024
            if let data = try? LCFridaLogBoundary.readTail(selected, inside: root, limit: limitBytes) {
                let text = String(decoding: data, as: UTF8.self)
                let lines = text.split(separator: "\n")
                let maxEvents = min(max((arguments["limit"] as? Int) ?? 200, 1), 2000)
                let parsed = lines.compactMap { line -> [String: Any]? in
                    guard let object = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                          object["layer"] as? String != "session",
                          object["layer"] as? String != "tls" else { return nil }
                    return object
                }
                events = Array(parsed.suffix(maxEvents))
            }
        }
        return ["container": container.folderName,
                "sessions": files.map(\.lastPathComponent),
                "selected": selected?.lastPathComponent ?? "",
                "events": events]
    }

    private static func tlsIdentityRoot(_ container: LCContainer) -> URL {
        networkRoot(container).appendingPathComponent("TLSIdentities", isDirectory: true)
    }

    private static func listTLSIdentities(_ arguments: [String: Any]) throws -> [String: Any] {
        let (_, container, root) = try sandboxRoot(arguments)
        let directory = tlsIdentityRoot(container)
        guard FileManager.default.fileExists(atPath: directory.path) else {
            return ["container": container.folderName, "entries": [], "message": "尚无 TLS 身份捕获记录。"]
        }
        let report = try LCTLSIdentityStore.load(root: directory, inside: root)
        let entries: [[String: Any]] = report.entries.map { entry in
            var value = entry.value
            value["id"] = entry.id
            value["available"] = entry.available
            return value
        }
        return ["container": container.folderName, "entries": entries, "message": report.message ?? ""]
    }

    private static func exportTLSIdentity(_ arguments: [String: Any], context: IOSVMMCPToolContext) throws -> [String: Any] {
        let (_, container, root) = try sandboxRoot(arguments)
        let identityID = try requiredStringChecked(arguments, "identity_id")
        let directory = tlsIdentityRoot(container)
        let report = try LCTLSIdentityStore.load(root: directory, inside: root)
        guard let entry = report.entries.first(where: { $0.id == identityID }), let file = entry.file else {
            throw IOSVMMCPError.message("找不到可导出的身份文件：\(identityID)")
        }
        let copy = FileManager.default.temporaryDirectory.appendingPathComponent("iOSVM-identity-\(UUID().uuidString).p12")
        try FileManager.default.copyItem(at: file, to: copy)
        let published = try IOSVMMCPServer.shared.registerExport(fileURL: copy, filename: identityID + ".p12")
        var result = withDownloadURL(published, context: context)
        result["id"] = identityID
        result["metadata"] = entry.value
        result["container"] = container.folderName
        return result
    }

    // MARK: - Frida / Logs

    private static func selectionSummary(_ selection: LCFridaScriptStore.Selection) -> [String: Any] {
        ["owner": selection.owner ?? "", "automatic": selection.automatic,
         "scripts": selection.scripts.map(\.uuidString),
         "computerScripts": (selection.computerScripts ?? []).map(\.uuidString),
         "captureConsole": selection.captureConsole,
         "gadgetVersion": selection.gadgetVersion ?? "",
         "gadgetID": selection.gadgetID ?? "",
         "allowGenericHooks": selection.allowGenericHooks == true,
         "listen": selection.listen]
    }

    private static func scriptSummary(_ script: LCFridaScriptStore.Script) -> [String: Any] {
        ["id": script.id.uuidString, "name": script.name,
         "modifiedAt": ISO8601DateFormatter().string(from: script.modifiedAt),
         "bridgeMode": script.bridgeMode.map { String(describing: $0) } ?? "automatic"]
    }

    private static func fridaStatus(_ arguments: [String: Any]) throws -> [String: Any] {
        let app = try resolveApp(requiredString(arguments, "app"))
        let folder = LCFridaSetup.folder(for: app.appInfo)
        var result: [String: Any] = [
            "app": app.appInfo.relativeBundlePath ?? "",
            "enabled": LCFridaSetup.enabled(app.appInfo),
            "folder": folder?.path ?? ""
        ]
        if let folder, let selection = try? LCFridaScriptStore.selection(folder: folder) {
            result["selection"] = selectionSummary(selection)
        }
        if let config = try? LCFridaSetup.config(app.appInfo) {
            result["config"] = config
        }
        let container = try? resolveContainer(app, arguments["container"] as? String)
        if let container {
            let sessions = LCDebugSession.list(root: container.containerURL)
            result["recentSessions"] = sessions.prefix(5).map { session in
                ["id": session.id, "pid": session.pid,
                 "startedAt": session.value["startedAt"] ?? "",
                 "state": session.value["state"] as? String ?? "",
                 "consoleAvailable": FileManager.default.fileExists(atPath: session.console.path)]
            }
        }
        return result
    }

    private static func logs(_ arguments: [String: Any]) throws -> [String: Any] {
        let (_, container, root) = try sandboxRoot(arguments)
        let sessions = LCDebugSession.list(root: container.containerURL)
        guard !sessions.isEmpty else {
            return ["container": container.folderName, "sessions": [], "text": "", "message": "尚无调试会话。"]
        }
        let requested = arguments["session"] as? String
        let session = requested.flatMap { id in sessions.first(where: { $0.id == id }) } ?? sessions[0]
        let source = (arguments["source"] as? String ?? "all").lowercased()
        let limit = min(max((arguments["limit"] as? Int) ?? 65_536, 256), 4 * 1024 * 1024)
        var text = ""
        var phoneEntries: [[String: Any]] = []
        if source == "phone" || source == "all" {
            phoneEntries = try LCPhoneScriptLog.entries(folder: session.folder, session: session.value, limit: limit)
            let phoneText = LCPhoneScriptLog.text(phoneEntries, multiple: true)
            if source == "phone" { text = phoneText }
            else if !phoneText.isEmpty { text += "[phone]\n\(phoneText)\n" }
        }
        if source == "console" || source == "all" {
            if let data = try? LCFridaLogBoundary.readTail(session.console, inside: root, limit: limit) {
                text += String(decoding: data, as: UTF8.self)
            }
        }
        return ["container": container.folderName,
                "sessions": sessions.prefix(10).map { ["id": $0.id, "pid": $0.pid, "state": $0.value["state"] as? String ?? ""] },
                "selected": session.id,
                "phoneEntries": phoneEntries.count,
                "text": text]
    }

    // MARK: - Argument helpers

    private static func requiredString(_ arguments: [String: Any], _ key: String) throws -> String {
        let value = try requiredStringChecked(arguments, key)
        return value
    }

    private static func requiredStringChecked(_ arguments: [String: Any], _ key: String) throws -> String {
        guard let value = arguments[key] as? String, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw IOSVMMCPError.message("缺少参数：\(key)")
        }
        return value
    }

    private static func requiredUUID(_ arguments: [String: Any], _ key: String) throws -> UUID {
        let raw = try requiredStringChecked(arguments, key)
        guard let value = UUID(uuidString: raw) else {
            throw IOSVMMCPError.message("\(key) 不是有效 UUID。")
        }
        return value
    }

    private static func tool(_ name: String, _ description: String, properties: [String: Any],
                             required: [String]) -> [String: Any] {
        [
            "name": name,
            "description": description,
            "inputSchema": [
                "type": "object",
                "properties": properties,
                "required": required,
                "additionalProperties": false
            ]
        ]
    }
}
