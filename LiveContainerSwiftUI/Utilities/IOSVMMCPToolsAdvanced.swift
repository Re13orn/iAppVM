import Foundation
import SQLite3
import UIKit

@MainActor
extension IOSVMMCPTools {
    static let advancedDefinitions: [[String: Any]] = [
        advTool("iappvm_update_app_settings", "修改测试 App 的运行与兼容设置（需先关闭 App）。",
                properties: [
                    "app": ["type": "string"],
                    "jit": ["type": "boolean"],
                    "classic_mode": ["type": "boolean"],
                    "hidden": ["type": "boolean"],
                    "locked": ["type": "boolean"],
                    "multitask_mode": ["type": "string", "description": "default、no 或 yes"],
                    "container": ["type": "string", "description": "设置默认数据容器 folderName"],
                    "language": ["type": "string"],
                    "spoof_sdk_version": ["type": "boolean"],
                    "fix_file_picker": ["type": "boolean"],
                    "fix_local_notification": ["type": "boolean"],
                    "use_lc_bundle_id": ["type": "boolean"],
                    "hide_live_container": ["type": "boolean"],
                    "do_symlink_inbox": ["type": "boolean"],
                    "dont_inject_tweakloader": ["type": "boolean"],
                    "dont_load_tweakloader": ["type": "boolean"],
                    "dont_sign": ["type": "boolean"],
                    "orientation_lock": ["type": "string", "description": "disabled、portrait 或 landscape"],
                    "remark": ["type": "string"],
                    "jit_launch_script": ["type": "string"]
                ], required: ["app"]),
        advTool("iappvm_preflight", "对测试 App 做启动前自检，返回全部检查项与阻断项。",
                properties: ["app": ["type": "string"], "multitask": ["type": "boolean"]], required: ["app"]),
        advTool("iappvm_sqlite_tables", "列出测试 App 沙盒中某个 SQLite 数据库的数据表（只读）。",
                properties: ["app": ["type": "string"], "container": ["type": "string"], "path": ["type": "string"]],
                required: ["app", "path"]),
        advTool("iappvm_sqlite_query", "对测试 App 沙盒中的 SQLite 数据库执行只读查询，最多返回 500 行。",
                properties: ["app": ["type": "string"], "container": ["type": "string"], "path": ["type": "string"],
                             "sql": ["type": "string"], "limit": ["type": "integer"]],
                required: ["app", "path", "sql"]),
        advTool("iappvm_list_backups", "列出当前数据容器的沙盒备份。",
                properties: ["app": ["type": "string"], "container": ["type": "string"]], required: ["app"]),
        advTool("iappvm_create_backup", "为当前数据容器创建沙盒备份（需要关闭 App）。",
                properties: ["app": ["type": "string"], "container": ["type": "string"],
                             "name": ["type": "string"], "reason": ["type": "string"]], required: ["app", "name"]),
        advTool("iappvm_compare_backup", "比较一份沙盒备份与当前数据容器的新增/修改/删除。",
                properties: ["app": ["type": "string"], "container": ["type": "string"], "backup_id": ["type": "string"]],
                required: ["app", "backup_id"]),
        advTool("iappvm_restore_backup", "恢复一份沙盒备份（只恢复普通文件，不回退 Keychain）。",
                properties: ["app": ["type": "string"], "container": ["type": "string"], "backup_id": ["type": "string"]],
                required: ["app", "backup_id"]),
        advTool("iappvm_delete_backup", "删除一份沙盒备份。",
                properties: ["app": ["type": "string"], "container": ["type": "string"], "backup_id": ["type": "string"]],
                required: ["app", "backup_id"]),
        advTool("iappvm_export_guest_keychain", "导出当前 Guest Keychain 的全部条目和可读取值（JSON 下载链接）。",
                properties: ["app": ["type": "string"], "container": ["type": "string"]], required: ["app"]),
        advTool("iappvm_enable_frida_keychain_inspector", "为测试 App 下次启动加入内置 Keychain Inspector 脚本。",
                properties: ["app": ["type": "string"]], required: ["app"]),
        advTool("iappvm_list_frida_versions", "列出内置和已导入的 Frida Gadget 版本。",
                properties: [:], required: []),
        advTool("iappvm_download_frida_version", "从官方 GitHub Release 下载并校验一个 Frida Gadget 版本。",
                properties: ["version": ["type": "string"]], required: ["version"]),
        advTool("iappvm_enable_frida", "为测试 App 启用 Frida Gadget 并准备手机签名。",
                properties: ["app": ["type": "string"]], required: ["app"]),
        advTool("iappvm_switch_frida_version", "为测试 App 切换 Gadget 版本并重新签名。",
                properties: ["app": ["type": "string"], "version_id": ["type": "string", "description": "版本库 id 或版本号"]],
                required: ["app", "version_id"]),
        advTool("iappvm_set_frida_scripts", "设置测试 App 的手机自动脚本/电脑脚本、自动模式和通用 Hook 开关。",
                properties: ["app": ["type": "string"], "script_ids": ["type": "array", "items": ["type": "string"]],
                             "computer_script_ids": ["type": "array", "items": ["type": "string"]],
                             "automatic": ["type": "boolean"], "capture_console": ["type": "boolean"],
                             "allow_generic_hooks": ["type": "boolean"]],
                required: ["app"]),
        advTool("iappvm_send_frida_command", "在测试 App 当前运行的手机自动脚本上下文中执行 JS 表达式并返回结果。",
                properties: ["app": ["type": "string"], "container": ["type": "string"],
                             "script_id": ["type": "string"], "expression": ["type": "string"],
                             "timeout_ms": ["type": "integer"]],
                required: ["app", "script_id", "expression"]),
        advTool("iappvm_delete_frida_script", "删除 Frida 脚本库中的一个脚本。",
                properties: ["script_id": ["type": "string"]], required: ["script_id"]),
        advTool("iappvm_list_test_presets", "列出某个测试 App 的测试配置预设。",
                properties: ["app": ["type": "string"]], required: ["app"]),
        advTool("iappvm_capture_test_preset", "把当前测试配置保存为命名预设。",
                properties: ["app": ["type": "string"], "name": ["type": "string"]], required: ["app", "name"]),
        advTool("iappvm_apply_test_preset", "应用一个测试配置预设（需关闭 App）。",
                properties: ["app": ["type": "string"], "preset_id": ["type": "string"]], required: ["app", "preset_id"]),
        advTool("iappvm_delete_test_preset", "删除一个测试配置预设。",
                properties: ["app": ["type": "string"], "preset_id": ["type": "string"]], required: ["app", "preset_id"]),
        advTool("iappvm_analyze_tls", "扫描测试 App bundle 中的公共证书、TLS 配置与 PKCS#12 候选。",
                properties: ["app": ["type": "string"]], required: ["app"]),
        advTool("iappvm_test_proxy", "对当前测试 App 配置的 HTTP/SOCKS5 代理做握手测试。",
                properties: ["app": ["type": "string"], "kind": ["type": "string"],
                             "host": ["type": "string"], "port": ["type": "integer"]],
                required: ["app"]),
        advTool("iappvm_clear_network_events", "清除测试 App 当前容器的网络捕获记录（需要关闭 App）。",
                properties: ["app": ["type": "string"], "container": ["type": "string"]], required: ["app"]),
        advTool("iappvm_export_network_session", "导出测试 App 的网络捕获 JSONL 会话文件。",
                properties: ["app": ["type": "string"], "container": ["type": "string"],
                             "session": ["type": "string"]], required: ["app"]),
        advTool("iappvm_sign_app", "使用手机内配置的签名证书给测试 App 重新签名。",
                properties: ["app": ["type": "string"]], required: ["app"]),
        advTool("iappvm_get_host_status", "读取 iAppVM 宿主描述文件有效期、自续签计划、登录状态、pairing 状态与待安装包。",
                properties: [:], required: []),
        advTool("iappvm_renew_host", "使用已登录的 Apple ID 在设备内申请新的宿主描述文件并重签宿主（只准备待安装包，不自动挂起安装）。",
                properties: ["install": ["type": "boolean", "description": "可选，是否立即通过配对隧道安装，默认 false；安装时 App 会挂起"]],
                required: [])
    ]

    static func callAdvanced(name: String, arguments: [String: Any],
                             context: IOSVMMCPToolContext) async throws -> Any {
        switch name {
        case "iappvm_update_app_settings": return try updateSettings(arguments)
        case "iappvm_preflight": return try preflight(arguments)
        case "iappvm_sqlite_tables": return try sqliteTables(arguments)
        case "iappvm_sqlite_query": return try sqliteQueryTool(arguments)
        case "iappvm_list_backups": return try listBackups(arguments)
        case "iappvm_create_backup": return try await createBackup(arguments)
        case "iappvm_compare_backup": return try await compareBackup(arguments)
        case "iappvm_restore_backup": return try await restoreBackup(arguments)
        case "iappvm_delete_backup": return try await deleteBackup(arguments)
        case "iappvm_export_guest_keychain": return try exportGuestKeychain(arguments, context: context)
        case "iappvm_enable_frida_keychain_inspector": return try enableKeychainInspector(arguments)
        case "iappvm_list_frida_versions": return ["versions": try fridaVersions()]
        case "iappvm_download_frida_version": return try await downloadFridaVersion(arguments)
        case "iappvm_enable_frida": return try await enableFrida(arguments)
        case "iappvm_switch_frida_version": return try await switchFridaVersion(arguments)
        case "iappvm_set_frida_scripts": return try setFridaScripts(arguments)
        case "iappvm_send_frida_command": return try await sendFridaCommand(arguments)
        case "iappvm_delete_frida_script": return try deleteFridaScript(arguments)
        case "iappvm_list_test_presets": return try listPresets(arguments)
        case "iappvm_capture_test_preset": return try capturePreset(arguments)
        case "iappvm_apply_test_preset": return try await applyPreset(arguments)
        case "iappvm_delete_test_preset": return try deletePreset(arguments)
        case "iappvm_analyze_tls": return try analyzeTLS(arguments)
        case "iappvm_test_proxy": return try await testProxy(arguments)
        case "iappvm_clear_network_events": return try clearNetworkEvents(arguments)
        case "iappvm_export_network_session": return try exportNetworkSession(arguments, context: context)
        case "iappvm_sign_app": return try await signApp(arguments)
        case "iappvm_get_host_status": return hostStatus()
        case "iappvm_renew_host": return try await renewHost(arguments)
        default: throw IOSVMMCPError.message("未知工具：\(name)")
        }
    }

    // MARK: - Shared helpers

    private static func advTool(_ name: String, _ description: String, properties: [String: Any],
                                required: [String]) -> [String: Any] {
        ["name": name, "description": description,
         "inputSchema": ["type": "object", "properties": properties, "required": required, "additionalProperties": false]]
    }

    private static func advApp(_ arguments: [String: Any]) throws -> LCAppModel {
        guard let selector = arguments["app"] as? String, !selector.isEmpty else {
            throw IOSVMMCPError.message("缺少参数：app")
        }
        let shared = DataManager.shared.model
        let all = shared.apps + shared.hiddenApps
        if let exact = all.first(where: { $0.appInfo.relativeBundlePath == selector }) { return exact }
        if let match = all.first(where: { $0.bundleIdentifier == selector || $0.displayName == selector }) { return match }
        throw IOSVMMCPError.message("找不到 App：\(selector)")
    }

    private static func advContainer(_ app: LCAppModel, _ arguments: [String: Any]) throws -> LCContainer {
        if let requested = arguments["container"] as? String, !requested.isEmpty {
            guard let container = app.uiContainers.first(where: { $0.folderName == requested || $0.name == requested }) else {
                throw IOSVMMCPError.message("找不到数据容器：\(requested)")
            }
            return container
        }
        if let selected = app.uiSelectedContainer ?? app.uiContainers.first { return selected }
        throw IOSVMMCPError.message("该 App 尚无数据容器。请先启动一次 App 创建容器。")
    }

    private static func advSandbox(_ arguments: [String: Any]) throws -> (LCAppModel, LCContainer, URL) {
        let app = try advApp(arguments)
        let container = try advContainer(app, arguments)
        return (app, container, container.containerURL.standardizedFileURL)
    }

    private static func advSafeURL(root: URL, relative: String) throws -> URL {
        let trimmed = relative.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != ".", !trimmed.hasPrefix("/") else {
            throw IOSVMMCPError.message("路径必须是容器内相对路径。")
        }
        let rootResolved = root.standardizedFileURL.resolvingSymlinksInPath()
        let candidate = root.appendingPathComponent(trimmed).standardizedFileURL
        let prefix = rootResolved.path + "/"
        guard candidate.path.hasPrefix(prefix) else {
            throw IOSVMMCPError.message("路径超出当前 Guest 数据容器。")
        }
        if FileManager.default.fileExists(atPath: candidate.path) {
            let resolved = candidate.resolvingSymlinksInPath().standardizedFileURL
            guard resolved.path.hasPrefix(prefix) else {
                throw IOSVMMCPError.message("路径包含指向容器外部的符号链接。")
            }
            return resolved
        }
        return candidate
    }

    private static func downloadResult(_ published: [String: Any], context: IOSVMMCPToolContext) -> [String: Any] {
        var result = published
        let host = context.hostHeader ?? "127.0.0.1:\(IOSVMMCPServer.shared.port)"
        if let path = published["downloadPath"] as? String {
            result["downloadUrl"] = "http://\(host)\(path)"
        }
        return result
    }

    // MARK: - App settings / preflight

    private static func updateSettings(_ arguments: [String: Any]) throws -> [String: Any] {
        let app = try advApp(arguments)
        guard !app.isAppRunning else { throw IOSVMMCPError.message("请先关闭测试 App 再修改设置。") }
        if let value = arguments["jit"] as? Bool { app.uiIsJITNeeded = value }
        if let value = arguments["classic_mode"] as? Bool { app.uiClassicMode = value }
        if let value = arguments["hidden"] as? Bool {
            let shared = DataManager.shared.model
            if value != app.appInfo.isHidden {
                if value {
                    shared.apps.removeAll { $0 == app }
                    if !shared.hiddenApps.contains(app) { shared.hiddenApps.append(app) }
                } else {
                    shared.hiddenApps.removeAll { $0 == app }
                    if !shared.apps.contains(app) { shared.apps.append(app) }
                }
            }
            app.appInfo.isHidden = value
            app.uiIsHidden = value
        }
        if let value = arguments["locked"] as? Bool {
            app.appInfo.isLocked = value
            app.uiIsLocked = value
        }
        if let value = arguments["multitask_mode"] as? String {
            switch value.lowercased() {
            case "yes": app.uiIsMultitaskModeSpecificed = .yes
            case "no": app.uiIsMultitaskModeSpecificed = .no
            default: app.uiIsMultitaskModeSpecificed = .default
            }
        }
        if let value = arguments["container"] as? String {
            let container = try advContainer(app, ["container": value])
            app.uiSelectedContainer = container
            app.uiDefaultDataFolder = container.folderName
            app.appInfo.dataUUID = container.folderName
        }
        if let value = arguments["language"] as? String { app.uiSelectedLanguage = value }
        if let value = arguments["spoof_sdk_version"] as? Bool { app.uiSpoofSDKVersion = value }
        if let value = arguments["fix_file_picker"] as? Bool { app.uiFixFilePickerNew = value }
        if let value = arguments["fix_local_notification"] as? Bool { app.uiFixLocalNotification = value }
        if let value = arguments["use_lc_bundle_id"] as? Bool { app.uiUseLCBundleId = value }
        if let value = arguments["hide_live_container"] as? Bool { app.uiHideLiveContainer = value }
        if let value = arguments["do_symlink_inbox"] as? Bool { app.uiDoSymlinkInbox = value }
        if let value = arguments["dont_inject_tweakloader"] as? Bool { app.uiDontInjectTweakLoader = value }
        if let value = arguments["dont_load_tweakloader"] as? Bool { app.uiDontLoadTweakLoader = value }
        if let value = arguments["dont_sign"] as? Bool { app.uiDontSign = value }
        if let value = arguments["orientation_lock"] as? String {
            switch value.lowercased() {
            case "portrait": app.uiOrientationLock = .Portrait
            case "landscape": app.uiOrientationLock = .Landscape
            default: app.uiOrientationLock = .Disabled
            }
        }
        if let value = arguments["remark"] as? String { app.uiRemark = value }
        if let value = arguments["jit_launch_script"] as? String { app.jitLaunchScriptJs = value }
        app.appInfo.save()
        return ["app": app.appInfo.relativeBundlePath ?? "", "saved": true,
                "settings": [
                    "jit": app.uiIsJITNeeded, "classicMode": app.uiClassicMode,
                    "hidden": app.uiIsHidden, "locked": app.uiIsLocked,
                    "multitaskMode": String(describing: app.uiIsMultitaskModeSpecificed),
                    "container": app.uiSelectedContainer?.folderName ?? "",
                    "language": app.uiSelectedLanguage, "spoofSDKVersion": app.uiSpoofSDKVersion,
                    "fixFilePicker": app.uiFixFilePickerNew, "fixLocalNotification": app.uiFixLocalNotification,
                    "useLCBundleId": app.uiUseLCBundleId, "hideLiveContainer": app.uiHideLiveContainer,
                    "dontInjectTweakLoader": app.uiDontInjectTweakLoader,
                    "dontLoadTweakLoader": app.uiDontLoadTweakLoader,
                    "orientationLock": String(describing: app.uiOrientationLock),
                    "remark": app.uiRemark
                ]]
    }

    private static func preflight(_ arguments: [String: Any]) throws -> [String: Any] {
        let app = try advApp(arguments)
        let issues = LCLaunchPreflight.check(app, multitask: arguments["multitask"] as? Bool)
        return ["app": app.appInfo.relativeBundlePath ?? "",
                "blockingCount": issues.filter(\.blocking).count,
                "issues": issues.map { issue in
                    ["id": issue.id, "title": issue.title, "detail": issue.detail,
                     "blocking": issue.blocking, "action": issue.action?.rawValue ?? ""]
                }]
    }

    // MARK: - SQLite

    private static func sqliteTables(_ arguments: [String: Any]) throws -> [String: Any] {
        let (_, container, root) = try advSandbox(arguments)
        let path = try requiredStringArg(arguments, "path")
        let url = try advSafeURL(root: root, relative: path)
        let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard values?.isRegularFile == true, values?.isSymbolicLink != true else {
            throw IOSVMMCPError.message("不是普通文件：\(path)")
        }
        let (rows, _) = try sqliteQuery(url, sql: "SELECT name FROM sqlite_master WHERE type='table' ORDER BY name LIMIT 500", maxRows: 500)
        let tables = rows.dropFirst().compactMap { $0.first }
        return ["container": container.folderName, "path": path, "tables": tables]
    }

    private static func sqliteQueryTool(_ arguments: [String: Any]) throws -> [String: Any] {
        let (_, container, root) = try advSandbox(arguments)
        let path = try requiredStringArg(arguments, "path")
        let sql = try requiredStringArg(arguments, "sql")
        guard sql.utf8.count <= 32 * 1024 else { throw IOSVMMCPError.message("SQL 超过 32 KiB。") }
        let url = try advSafeURL(root: root, relative: path)
        let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard values?.isRegularFile == true, values?.isSymbolicLink != true else {
            throw IOSVMMCPError.message("不是普通文件：\(path)")
        }
        let maxRows = min(max((arguments["limit"] as? Int) ?? 500, 1), 500)
        let (rows, truncated) = try sqliteQuery(url, sql: sql, maxRows: maxRows)
        let columns = rows.first ?? []
        let dataRows = Array(rows.dropFirst())
        let objects: [[String: Any]] = dataRows.map { row in
            var item: [String: Any] = [:]
            for (index, column) in columns.enumerated() where index < row.count { item[column] = row[index] }
            return item
        }
        return ["container": container.folderName, "path": path, "columns": columns,
                "rows": objects, "rowCount": objects.count, "truncated": truncated]
    }

    private static func sqliteQuery(_ url: URL, sql: String, maxRows: Int) throws -> (rows: [[String]], truncated: Bool) {
        var db: OpaquePointer?
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            let message = db.map { String(cString: sqlite3_errmsg($0)) } ?? "打开失败"
            if let db { sqlite3_close(db) }
            throw IOSVMMCPError.message("无法只读打开 SQLite：\(message)")
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 500)
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw IOSVMMCPError.message(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(statement) }
        var rows: [[String]] = []
        var header: [String] = []
        for column in 0..<sqlite3_column_count(statement) {
            header.append(String(cString: sqlite3_column_name(statement, column)))
        }
        rows.append(header)
        var hitLimit = false
        while true {
            let result = sqlite3_step(statement)
            if result == SQLITE_DONE { break }
            guard result == SQLITE_ROW else { throw IOSVMMCPError.message(String(cString: sqlite3_errmsg(db))) }
            if rows.count > maxRows {
                hitLimit = true
                break
            }
            var row: [String] = []
            for column in 0..<sqlite3_column_count(statement) {
                switch sqlite3_column_type(statement, column) {
                case SQLITE_NULL: row.append("NULL")
                case SQLITE_BLOB: row.append("[BLOB \(sqlite3_column_bytes(statement, column)) bytes]")
                default:
                    if let text = sqlite3_column_text(statement, column) {
                        let count = min(Int(sqlite3_column_bytes(statement, column)), 1024)
                        row.append(String(decoding: UnsafeBufferPointer(start: text, count: count), as: UTF8.self))
                    } else { row.append("") }
                }
            }
            rows.append(row)
        }
        return (rows, hitLimit)
    }

    // MARK: - Backups

    private static func backupSummary(_ summary: LCSandboxBackupStore.Summary) -> [String: Any] {
        ["id": summary.id, "name": summary.name,
         "createdAt": ISO8601DateFormatter().string(from: summary.created),
         "reason": summary.reason, "bytes": summary.bytes, "files": summary.files]
    }

    private static func listBackups(_ arguments: [String: Any]) throws -> [String: Any] {
        let app = try advApp(arguments)
        let container = try advContainer(app, arguments)
        let context = try LCSandboxBackupManager.context(app, container)
        let list = try LCSandboxBackupStore.list(context)
        return ["app": app.appInfo.relativeBundlePath ?? "", "container": container.folderName,
                "backups": list.map(backupSummary)]
    }

    private static func createBackup(_ arguments: [String: Any]) async throws -> [String: Any] {
        let app = try advApp(arguments)
        let container = try advContainer(app, arguments)
        let name = try requiredStringArg(arguments, "name")
        let reason = (arguments["reason"] as? String) ?? "mcp"
        let manifest = try await LCSandboxBackupManager.perform(app, container) { context in
            try LCSandboxBackupStore.create(context, name: name, reason: reason)
        }
        return ["backup": backupSummary(.init(manifest))]
    }

    private static func compareBackup(_ arguments: [String: Any]) async throws -> [String: Any] {
        let app = try advApp(arguments)
        let container = try advContainer(app, arguments)
        let id = try requiredStringArg(arguments, "backup_id")
        let comparison = try await LCSandboxBackupManager.perform(app, container) { context in
            try LCSandboxBackupStore.compare(id, context)
        }
        let changes: [[String: Any]] = comparison.changes.map { change in
            ["path": change.path, "status": change.status,
             "before": change.before.map { ["size": $0.size, "hash": $0.hash ?? "", "kind": $0.kind] } ?? [:],
             "after": change.after.map { ["size": $0.size, "hash": $0.hash ?? "", "kind": $0.kind] } ?? [:]]
        }
        return ["backupId": id, "added": comparison.added, "modified": comparison.modified,
                "deleted": comparison.deleted, "changes": changes, "skipped": comparison.skipped]
    }

    private static func restoreBackup(_ arguments: [String: Any]) async throws -> [String: Any] {
        let app = try advApp(arguments)
        let container = try advContainer(app, arguments)
        let id = try requiredStringArg(arguments, "backup_id")
        let manifest = try await LCSandboxBackupManager.perform(app, container) { context in
            let expected = try LCSandboxBackupStore.compare(id, context)
            return try LCSandboxBackupStore.restore(id, context, expected: expected)
        }
        return ["restored": backupSummary(.init(manifest))]
    }

    private static func deleteBackup(_ arguments: [String: Any]) async throws -> [String: Any] {
        let app = try advApp(arguments)
        let container = try advContainer(app, arguments)
        let id = try requiredStringArg(arguments, "backup_id")
        try await LCSandboxBackupManager.perform(app, container) { context in
            try LCSandboxBackupStore.delete(id, context)
        }
        return ["deleted": id]
    }

    // MARK: - Keychain

    private static func exportGuestKeychain(_ arguments: [String: Any], context: IOSVMMCPToolContext) throws -> [String: Any] {
        let (_, container, _) = try advSandbox(arguments)
        let snapshot = try LCGuestKeychainBrowser.snapshot(for: container, authenticationContext: nil)
        var items: [[String: Any]] = []
        var errors = 0
        for item in snapshot.items {
            var entry = LCGuestKeychainBrowser.metadataDictionary(item)
            entry["id"] = item.id
            do {
                let value = try LCGuestKeychainBrowser.reveal(item, in: container, authenticationContext: nil)
                entry["value"] = value.exportText
                entry["note"] = value.note ?? ""
            } catch {
                entry["error"] = error.localizedDescription
                errors += 1
            }
            items.append(entry)
        }
        let payload: [String: Any] = [
            "container": container.folderName, "accessGroup": snapshot.accessGroup,
            "exportedAt": ISO8601DateFormatter().string(from: Date()),
            "items": items, "warnings": snapshot.warnings
        ]
        let data = try JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys])
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("Guest-Keychain-\(UUID().uuidString).json")
        try data.write(to: file, options: .atomic)
        let published = try IOSVMMCPServer.shared.registerExport(fileURL: file, filename: "Guest-Keychain.json")
        var result = downloadResult(published, context: context)
        result["itemCount"] = items.count
        result["readErrors"] = errors
        result["warnings"] = snapshot.warnings
        return result
    }

    private static func enableKeychainInspector(_ arguments: [String: Any]) throws -> [String: Any] {
        let app = try advApp(arguments)
        try LCFridaKeychainInspector.enableForNextLaunch(model: app)
        return ["app": app.appInfo.relativeBundlePath ?? "", "enabled": true,
                "message": "已加入内置 Keychain Inspector，请重新启动目标并重启后查看日志。"]
    }

    // MARK: - Frida

    private static func fridaVersions() throws -> [[String: Any]] {
        try LCFridaVersions.versions().map { version in
            ["id": version.id, "version": version.version, "builtin": version.builtin,
             "sha256": version.sha256,
             "importedAt": ISO8601DateFormatter().string(from: version.importedAt)]
        }
    }

    private static func downloadFridaVersion(_ arguments: [String: Any]) async throws -> [String: Any] {
        let version = try requiredStringArg(arguments, "version")
        try await LCFridaDownload.download(version) { _, _ in }
        return ["version": version, "downloaded": true, "versions": try fridaVersions()]
    }

    private static func enableFrida(_ arguments: [String: Any]) async throws -> [String: Any] {
        let app = try advApp(arguments)
        guard !app.isAppRunning else { throw IOSVMMCPError.message("请先关闭测试 App。") }
        try await LCFridaSetup.prepare(app.appInfo)
        app.uiTweakFolder = app.appInfo.tweakFolder
        let shared = DataManager.shared.model
        if let name = app.appInfo.tweakFolder, !shared.tweakFolderNames.contains(name) {
            shared.tweakFolderNames.append(name)
        }
        if IOSVMDeviceSigning.configured {
            try await IOSVMDeviceSigning.sign(app.appInfo)
        } else {
            try LCFridaSetup.requestSigning(app.appInfo)
        }
        return ["app": app.appInfo.relativeBundlePath ?? "", "fridaEnabled": true,
                "tweakFolder": app.appInfo.tweakFolder ?? ""]
    }

    private static func switchFridaVersion(_ arguments: [String: Any]) async throws -> [String: Any] {
        let app = try advApp(arguments)
        let requested = try requiredStringArg(arguments, "version_id")
        guard let selected = try LCFridaVersions.versions().first(where: { $0.id == requested || $0.version == requested }) else {
            throw IOSVMMCPError.message("找不到 Gadget 版本：\(requested)")
        }
        try await LCFridaSetup.switchVersion(selected, app: app.appInfo)
        app.uiTweakFolder = app.appInfo.tweakFolder
        return ["app": app.appInfo.relativeBundlePath ?? "", "gadgetVersion": selected.version,
                "gadgetID": selected.id, "tweakFolder": app.appInfo.tweakFolder ?? "",
                "needsSigning": true]
    }

    private static func setFridaScripts(_ arguments: [String: Any]) throws -> [String: Any] {
        let app = try advApp(arguments)
        guard let folder = LCFridaSetup.folder(for: app.appInfo) else {
            throw IOSVMMCPError.message("请先启用 Frida Gadget。")
        }
        guard !app.isAppRunning else { throw IOSVMMCPError.message("请先关闭测试 App。") }
        let catalog = Set(try LCFridaScriptStore.list().map(\.id))
        var selection = try LCFridaScriptStore.selection(folder: folder)
        guard selection.owner == app.appInfo.relativeBundlePath else {
            throw IOSVMMCPError.message("当前调试目录不属于此 App。")
        }
        if let ids = arguments["script_ids"] as? [String] {
            let parsed = try ids.map { raw -> UUID in
                guard let id = UUID(uuidString: raw), catalog.contains(id) else {
                    throw IOSVMMCPError.message("脚本不存在：\(raw)")
                }
                return id
            }
            selection.scripts = parsed
        }
        if let ids = arguments["computer_script_ids"] as? [String] {
            selection.computerScripts = try ids.map { raw -> UUID in
                guard let id = UUID(uuidString: raw), catalog.contains(id) else {
                    throw IOSVMMCPError.message("电脑脚本不存在：\(raw)")
                }
                return id
            }
        }
        if let value = arguments["automatic"] as? Bool { selection.automatic = value }
        if let value = arguments["capture_console"] as? Bool { selection.captureConsole = value }
        if let value = arguments["allow_generic_hooks"] as? Bool { selection.allowGenericHooks = value }
        try LCFridaScriptStore.apply(selection, folder: folder)
        app.uiIsJITNeeded = selection.allowGenericHooks == true
        app.appInfo.save()
        return ["app": app.appInfo.relativeBundlePath ?? "", "automatic": selection.automatic,
                "scripts": selection.scripts.map(\.uuidString),
                "computerScripts": (selection.computerScripts ?? []).map(\.uuidString),
                "allowGenericHooks": selection.allowGenericHooks == true]
    }

    private static func sendFridaCommand(_ arguments: [String: Any]) async throws -> [String: Any] {
        let app = try advApp(arguments)
        let container = try advContainer(app, arguments)
        let scriptID = try requiredStringArg(arguments, "script_id")
        let expression = try requiredStringArg(arguments, "expression")
        let sessions = LCDebugSession.list(root: container.containerURL)
        let activePIDs = Set(IOSVMProcessRegistry.shared.records(forBundle: app.appInfo.relativeBundlePath ?? "")
            .compactMap { $0 as? [String: Any] }
            .filter { ($0["state"] as? String) == "running" }
            .compactMap { $0["pid"] as? Int })
        guard let session = sessions.first(where: { activePIDs.contains($0.pid) }) ?? sessions.first else {
            throw IOSVMMCPError.message("尚无调试会话，请先启动目标 App。")
        }
        guard LCPhoneScriptLog.descriptors(session.value).contains(where: { $0["id"] as? String == scriptID }) else {
            throw IOSVMMCPError.message("当前运行会话没有该手机脚本。")
        }
        let request = try LCPhoneScriptLog.sendCommand(folder: session.folder, session: session.value,
                                                        scriptID: scriptID, expression: expression)
        let timeoutMs = min(max((arguments["timeout_ms"] as? Int) ?? 10_000, 500), 30_000)
        let deadline = Date().addingTimeInterval(Double(timeoutMs) / 1000.0)
        var terminal: [String: Any]?
        while Date() < deadline {
            let entries = (try? LCPhoneScriptLog.entries(folder: session.folder, session: session.value, limit: 1024 * 1024)) ?? []
            if let message = entries.compactMap({ $0["message"] as? [String: Any] }).last(where: { message in
                guard let commandID = message["commandID"] as? String,
                      let type = message["type"] as? String else { return false }
                return commandID.lowercased() == request.uuidString.lowercased() && ["command-result", "error"].contains(type)
            }) {
                terminal = message
                break
            }
            try? await Task.sleep(nanoseconds: 150_000_000)
        }
        if let terminal {
            return ["requestId": request.uuidString, "completed": true,
                    "type": terminal["type"] as? String ?? "",
                    "result": terminal["payload"] as? String ?? "",
                    "message": terminal["description"] as? String ?? ""]
        }
        return ["requestId": request.uuidString, "completed": false,
                "message": "等待脚本执行结果超时；可继续用 iappvm_get_logs 查看输出。"]
    }

    private static func deleteFridaScript(_ arguments: [String: Any]) throws -> [String: Any] {
        let id = try requiredUUIDArg(arguments, "script_id")
        guard let script = try LCFridaScriptStore.list().first(where: { $0.id == id }) else {
            throw IOSVMMCPError.message("找不到脚本。")
        }
        try LCFridaScriptStore.remove(script)
        return ["deleted": id.uuidString, "name": script.name]
    }

    // MARK: - Presets

    private static func presetSummary(_ preset: LCTestPresetStore.Preset) -> [String: Any] {
        ["id": preset.id.uuidString, "name": preset.name, "owner": preset.owner,
         "modifiedAt": ISO8601DateFormatter().string(from: preset.modifiedAt),
         "container": preset.container ?? "", "gadgetID": preset.gadgetID ?? "",
         "gadgetVersion": preset.gadgetVersion ?? "", "automatic": preset.automatic,
         "scripts": preset.scripts.map(\.uuidString),
         "captureConsole": preset.captureConsole,
         "network": ["capture": preset.network.capture, "bodies": preset.network.bodies,
                     "proxyType": preset.network.proxyType, "host": preset.network.host,
                     "port": preset.network.port, "tlsBypass": preset.network.tlsBypass,
                     "tlsIdentities": preset.network.tlsIdentities]]
    }

    private static func presetFor(_ app: LCAppModel, _ arguments: [String: Any]) throws -> LCTestPresetStore.Preset {
        let raw = try requiredUUIDArg(arguments, "preset_id")
        guard let preset = try LCTestPresetStore.list(owner: app.appInfo.relativeBundlePath ?? "").first(where: { $0.id == raw }) else {
            throw IOSVMMCPError.message("找不到测试预设：\(raw.uuidString)")
        }
        return preset
    }

    private static func listPresets(_ arguments: [String: Any]) throws -> [String: Any] {
        let app = try advApp(arguments)
        let list = try LCTestPresetStore.list(owner: app.appInfo.relativeBundlePath ?? "")
        return ["app": app.appInfo.relativeBundlePath ?? "", "presets": list.map(presetSummary)]
    }

    private static func capturePreset(_ arguments: [String: Any]) throws -> [String: Any] {
        let app = try advApp(arguments)
        let name = try requiredStringArg(arguments, "name")
        let preset = try LCTestPresetManager.capture(app, name: name)
        try LCTestPresetStore.save(preset)
        return ["preset": presetSummary(preset)]
    }

    private static func applyPreset(_ arguments: [String: Any]) async throws -> [String: Any] {
        let app = try advApp(arguments)
        let preset = try presetFor(app, arguments)
        try await LCTestPresetManager.apply(preset, model: app)
        return ["applied": presetSummary(preset)]
    }

    private static func deletePreset(_ arguments: [String: Any]) throws -> [String: Any] {
        let app = try advApp(arguments)
        let preset = try presetFor(app, arguments)
        try LCTestPresetStore.remove(preset)
        return ["deleted": preset.id.uuidString]
    }

    // MARK: - Network / TLS

    private static func analyzeTLS(_ arguments: [String: Any]) throws -> [String: Any] {
        let app = try advApp(arguments)
        guard let path = app.appInfo.bundlePath() else { throw IOSVMMCPError.message("无法读取 App 路径。") }
        let report = try LCTLSAnalysis.scan(bundle: URL(fileURLWithPath: path))
        let findings: [[String: Any]] = report.findings.map { finding in
            var item: [String: Any] = ["id": finding.id, "kind": finding.kind, "path": finding.path,
                                       "title": finding.title, "detail": finding.detail]
            if let cert = finding.certificate {
                item["certificate"] = [
                    "subject": cert.subject, "issuer": cert.issuer,
                    "sha256": cert.sha256, "spkiSHA256": cert.spkiSHA256 ?? "",
                    "notBefore": cert.notBefore.map { ISO8601DateFormatter().string(from: $0) } ?? "",
                    "notAfter": cert.notAfter.map { ISO8601DateFormatter().string(from: $0) } ?? ""
                ]
            }
            return item
        }
        return ["app": app.appInfo.relativeBundlePath ?? "", "inspected": report.inspected,
                "skipped": report.skipped, "limited": report.limited, "findings": findings]
    }

    private static func testProxy(_ arguments: [String: Any]) async throws -> [String: Any] {
        let app = try advApp(arguments)
        var settings = LCNetworkSettings()
        let url = IOSVMGuestAccess.networkSettings(bundle: app.appInfo.relativeBundlePath ?? "", documents: LCPath.docPath)
        if let data = try? Data(contentsOf: url), let decoded = try? JSONDecoder().decode(LCNetworkSettings.self, from: data) {
            settings = decoded
        }
        let kind = (arguments["kind"] as? String ?? settings.proxyType).lowercased()
        let host = (arguments["host"] as? String ?? settings.host).trimmingCharacters(in: .whitespacesAndNewlines)
        let port = (arguments["port"] as? Int) ?? settings.port
        let diagnostic = LCProxyDiagnostic()
        diagnostic.test(kind: kind, host: host, port: port)
        for _ in 0..<80 where diagnostic.running {
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return ["app": app.appInfo.relativeBundlePath ?? "", "kind": kind, "host": host,
                "port": port, "running": diagnostic.running, "result": diagnostic.result]
    }

    private static func clearNetworkEvents(_ arguments: [String: Any]) throws -> [String: Any] {
        let app = try advApp(arguments)
        guard !app.isAppRunning else { throw IOSVMMCPError.message("请先关闭测试 App。") }
        let (_, container, root) = try advSandbox(arguments)
        let directory = container.containerURL.appendingPathComponent("Library/iOSVM/Network", isDirectory: true)
        guard (try? LCFridaLogBoundary.directory(directory, inside: root)) != nil else {
            return ["container": container.folderName, "removed": 0]
        }
        let files = ((try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.lastPathComponent.hasPrefix("traffic-") && $0.pathExtension == "jsonl" }
        for file in files {
            _ = try? LCFridaLogBoundary.regularFile(file, inside: root)
            try? FileManager.default.removeItem(at: file)
        }
        return ["container": container.folderName, "removed": files.count]
    }

    private static func exportNetworkSession(_ arguments: [String: Any], context: IOSVMMCPToolContext) throws -> [String: Any] {
        let (_, container, root) = try advSandbox(arguments)
        let directory = container.containerURL.appendingPathComponent("Library/iOSVM/Network", isDirectory: true)
        let files = ((try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.lastPathComponent.hasPrefix("traffic-") && $0.pathExtension == "jsonl" }
            .sorted { $0.lastPathComponent > $1.lastPathComponent }
        let requested = arguments["session"] as? String
        guard let selected = requested.flatMap({ name in files.first(where: { $0.lastPathComponent == name }) }) ?? files.first else {
            throw IOSVMMCPError.message("没有可导出的网络捕获会话。")
        }
        let size = (try? selected.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        guard size <= 128 * 1024 * 1024 else { throw IOSVMMCPError.message("捕获会话超过 128 MiB。") }
        let data = try Data(contentsOf: selected)
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent(selected.lastPathComponent)
        try data.write(to: temporary, options: .atomic)
        let published = try IOSVMMCPServer.shared.registerExport(fileURL: temporary, filename: selected.lastPathComponent)
        var result = downloadResult(published, context: context)
        result["container"] = container.folderName
        result["session"] = selected.lastPathComponent
        return result
    }

    private static func signApp(_ arguments: [String: Any]) async throws -> [String: Any] {
        let app = try advApp(arguments)
        guard !app.isAppRunning else { throw IOSVMMCPError.message("请先关闭测试 App。") }
        guard IOSVMDeviceSigning.configured else {
            throw IOSVMMCPError.message("尚未配置手机签名证书；请在 iAppVM 设置中导入与宿主匹配的 .p12。")
        }
        try await IOSVMDeviceSigning.sign(app.appInfo)
        return ["app": app.appInfo.relativeBundlePath ?? "", "signed": true]
    }

    private static func hostStatus() -> [String: Any] {
        let coordinator = IOSVMHostRenewalCoordinator.shared
        var result: [String: Any] = [
            "bundleId": coordinator.snapshot.bundleIdentifier,
            "version": coordinator.snapshot.version,
            "build": coordinator.snapshot.build,
            "hasLiveProcess": coordinator.snapshot.hasLiveProcessExtension,
            "shouldRenew": coordinator.plan.shouldRenew,
            "renewReason": coordinator.plan.reason,
            "autoRenewEnabled": coordinator.autoRenewEnabled,
            "appleIDLoggedIn": coordinator.session != nil,
            "teamID": coordinator.session?.teamID ?? "",
            "pairingAvailable": coordinator.pairingAvailable,
            "busy": coordinator.busy,
            "phase": coordinator.phase,
            "lastError": coordinator.lastError ?? "",
            "materialState": coordinator.materialStatus.state.rawValue
        ]
        if let expiry = coordinator.snapshot.embeddedProfile?.expiration {
            result["hostProfileExpiration"] = ISO8601DateFormatter().string(from: expiry)
        }
        if let expiry = coordinator.snapshot.liveProcessProfile?.expiration {
            result["liveProcessProfileExpiration"] = ISO8601DateFormatter().string(from: expiry)
        }
        if let ready = coordinator.readyPackage {
            result["readyPackage"] = [
                "id": ready.id, "ipaPath": ready.ipaPath,
                "version": ready.version, "build": ready.build,
                "hostExpiration": ISO8601DateFormatter().string(from: ready.hostExpiration),
                "liveProcessExpiration": ready.liveProcessExpiration.map { ISO8601DateFormatter().string(from: $0) } ?? "",
                "size": ready.size, "createdAt": ISO8601DateFormatter().string(from: ready.createdAt)
            ]
        }
        return result
    }

    private static func renewHost(_ arguments: [String: Any]) async throws -> [String: Any] {
        let coordinator = IOSVMHostRenewalCoordinator.shared
        guard !coordinator.busy else { throw IOSVMMCPError.message("宿主续签正在进行中。") }
        guard coordinator.session != nil else {
            throw IOSVMMCPError.message("尚未登录 Apple ID，请先在 iAppVM 设置中登录。")
        }
        let install = (arguments["install"] as? Bool) ?? false
        let success = await coordinator.renew(installWhenReady: install)
        var result = hostStatus()
        result["success"] = success
        if let error = coordinator.lastError, !error.isEmpty { result["error"] = error }
        return result
    }

    // MARK: - Argument helpers

    private static func requiredStringArg(_ arguments: [String: Any], _ key: String) throws -> String {
        guard let value = arguments[key] as? String, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw IOSVMMCPError.message("缺少参数：\(key)")
        }
        return value
    }

    private static func requiredUUIDArg(_ arguments: [String: Any], _ key: String) throws -> UUID {
        let raw = try requiredStringArg(arguments, key)
        guard let value = UUID(uuidString: raw) else { throw IOSVMMCPError.message("\(key) 不是有效 UUID。") }
        return value
    }
}
