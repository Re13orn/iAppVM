# 内置 MCP 与 Codex/Agent 接入

## 何时使用

外部 Codex/Agent 需要直接操作测试容器时，优先使用 App 内置的 Streamable HTTP MCP。工具覆盖 App 导入/导出/启动、沙盒文件与 SQLite、备份恢复、Guest Keychain、网络捕获与 TLS、Frida、测试预设和宿主状态。MCP 暴露的是虚拟测试环境数据，不是宿主 Apple ID 会话或 RPPairing 私钥。

## 前置与连接选择

- 以 App 实际版本和界面为准；3.8.48 起的 MCP 目录有 54 个工具。先确认 **设置 → iOSVM 自身 → 内置 MCP 服务** 已开启。
- App 需要保持前台且设备解锁；切后台或锁屏后 iOS 可能暂停网络监听。
- 默认端口是 `8765`，可在设置页修改。设备端口、本机转发端口和客户端 URL 三者必须对应。
- **USB 固定地址优先**：不随 Wi-Fi 切换。用 `iproxy` 把电脑本地端口转发到设备端口，并限制本机监听为回环地址：

```sh
iproxy <LOCAL_PORT>:<DEVICE_PORT> --udid <UDID> --source 127.0.0.1
```

若只需一次转发，命令可放在交互终端；需要长期稳定时用 LaunchAgent 等方式自动保活。电脑本地端口被占用时，可以改本地端口或在 App 中改设备端口；App 的“复制 USB MCP 配置”默认假设两端端口相同。

- **Wi-Fi**：用设置页“复制当前 Wi-Fi MCP 配置”取得当前局域网 IP。切换 Wi-Fi 后 IP 会变化，必须更新客户端 URL；Bonjour `_iappvm-mcp._tcp` 用于发现设备，不能替代 MCP 客户端需要的 URL。

## 鉴权与密钥

`POST /mcp` 和 `POST /upload` 需要 `Authorization: Bearer <访问令牌>`。Token 随机生成并保存在设备 Keychain，可在设置页查看或轮换；不要写入仓库、日志、聊天或命令行历史。

Codex 的 Streamable HTTP 配置优先使用 `http_headers_helper`（helper 输出 `{"Authorization":"Bearer ..."}`），或使用 `bearer_token_env_var`。示例：

```toml
[mcp_servers.iappvm]
url = "http://127.0.0.1:8765/mcp"
http_headers_helper = "/path/to/private/mcp-headers"
enabled = true
tool_timeout_sec = 120
```

`GET /health` 不需要鉴权，可用于确认版本、端口和可达性；`401` 表示 Token 不匹配或转发目标不对。轮换 Token 后同步更新本地私有凭据。配置改动通常需要新建 Codex 会话或重启客户端后才加载 MCP 工具。

## 协议与常见工作流

- `POST /mcp` 接受 JSON-RPC 2.0；先 `initialize`，再 `tools/list` 或 `tools/call`。请求头包含 `Content-Type: application/json` 与 `Accept: application/json, text/event-stream`。
- `GET /mcp` 返回 405 是正常行为；服务通过 POST 处理 MCP 请求。
- 大 IPA 使用 `POST /upload?name=<文件名>` 流式写入 App 的 `Documents/iOSVM/MCP/Uploads`，请求体为原始二进制；随后调用 `iappvm_import_ipa`，把 `path` 设为 `iOSVM/MCP/Uploads/<文件名>`（或直接使用上传响应里的 `path`）。不要写入 `Documents/Inbox`，iOS 可能拒绝 App 自行创建该系统保留目录。
- 导出类工具返回 `downloadPath`（如 `/files/<token>`）；下载 token 约一小时过期，过期后重新调用对应导出工具。
- `iappvm_screenshot` 可传 `app`（以及可选 `container`）截指定运行中测试窗口；返回 `source: "guest-window"`、实际像素尺寸与 PID。不传时优先当前运行中的测试窗口，没有测试窗口才截 iAppVM 自身窗口。
- 先调用 `iappvm_list_apps`、`iappvm_list_containers`、`iappvm_get_app` 或 `iappvm_preflight` 确认真实 App/容器/状态，再执行写入、恢复、签名、安装或启动。不要根据显示名猜测 Bundle ID 或容器。

## 工具分组

完整名称和参数以 `tools/list` 返回为准。核心入口包括：

- App：`iappvm_list_apps`、`iappvm_get_app`、`iappvm_import_ipa`、`iappvm_export_ipa`、`iappvm_launch_app`、`iappvm_stop_app`、`iappvm_update_app_settings`、`iappvm_preflight`、`iappvm_sign_app`。
- 沙盒与数据库：`iappvm_list_files`、`iappvm_read_file`、`iappvm_write_file`、`iappvm_delete_path`、`iappvm_export_sandbox`、`iappvm_sqlite_tables`、`iappvm_sqlite_query`。
- 备份：`iappvm_list_backups`、`iappvm_create_backup`、`iappvm_compare_backup`、`iappvm_restore_backup`、`iappvm_delete_backup`。恢复和删除前确认目标备份与容器。
- Guest Keychain：`iappvm_list_guest_keychain`、`iappvm_read_guest_keychain`、`iappvm_export_guest_keychain`、`iappvm_enable_frida_keychain_inspector`。
- 网络/TLS：`iappvm_get_network_settings`、`iappvm_set_network_settings`、`iappvm_list_network_events`、`iappvm_export_network_session`、`iappvm_list_tls_identities`、`iappvm_export_tls_identity`、`iappvm_analyze_tls`、`iappvm_test_proxy`、`iappvm_clear_network_events`。
- Frida/日志：`iappvm_get_frida_status`、脚本的列举/读取/保存/删除、Gadget 版本列举/下载/启用/切换、`iappvm_set_frida_scripts`、`iappvm_send_frida_command`、`iappvm_get_logs`。
- 预设与截图：`iappvm_list_test_presets`、`iappvm_capture_test_preset`、`iappvm_apply_test_preset`、`iappvm_delete_test_preset`、`iappvm_screenshot`。
- 宿主续签：`iappvm_get_host_status` 只读；`iappvm_renew_host` 会申请描述文件并重签，`install=true` 还可能触发覆盖安装，只在用户明确要求时调用。

## 排错顺序

1. App 是否在前台、设备是否解锁、MCP 开关是否启用。
2. 配置 URL 的端口是否等于设备实际端口（USB 则先确认本机转发端口）。
3. `GET /health` 是否返回 `iappvm-mcp` 与期望版本。
4. 带 Token 的 `initialize` 是否成功；`401` 检查 Token，连接拒绝检查转发/局域网/本地网络权限。
5. `tools/list` 是否返回工具；若 App 版本较旧，以实际工具列表为准，不假定存在新版工具。

不要通过公开 Token、关闭鉴权或把 USB 转发暴露到 `0.0.0.0` 来绕过问题。
