# iAppVM 内置 MCP 服务

iAppVM 在 App 内提供 Streamable HTTP MCP 服务，安装后不需要电脑端再运行单独的 MCP Server。开启服务后，Codex、Claude Desktop 或手机上的其他 MCP 客户端可以直接连接并调用测试容器能力。

## 开启

打开 **设置 → iOSVM 自身 → 内置 MCP 服务**：

1. 打开“启用 MCP 服务”。
2. 确认端口（默认 `8765`，可在页面修改）。
3. 复制“访问令牌”或“客户端配置示例”。
4. 查看页面列出的连接地址：
   - 同一 Wi-Fi 的电脑：`http://<手机局域网 IP>:8765/mcp`
   - 同一设备或 USB 转发的客户端：`http://127.0.0.1:8765/mcp`

服务只在 iAppVM 运行期间提供；如果切到后台或屏幕锁定，iOS 可能暂停服务。进行自动化操作时请保持 iAppVM 在前台。

USB 端口转发示例：

```sh
iproxy 8765 8765
```

之后客户端连接 `http://127.0.0.1:8765/mcp`。

## 客户端配置

MCP 客户端需要发送：

```http
Authorization: Bearer <访问令牌>
Content-Type: application/json
Accept: application/json, text/event-stream
```

### 推荐：USB 固定地址（不随 Wi-Fi IP 变化）

在设置页直接点击“复制 USB MCP 配置（IP 不变）”。USB 配置固定使用 `http://127.0.0.1:8765/mcp`，切换 Wi-Fi 或手机局域网 IP 改变都不影响。电脑端先运行：

```sh
iproxy 8765 8765
```

### Wi-Fi：一键复制当前 IP 配置

设置页提供“复制当前 Wi-Fi MCP 配置”，会自动使用手机当前局域网 IP；切换 Wi-Fi 后地址会自动刷新，页面也会同步显示新的连接地址。也可以让同网段的客户端通过 Bonjour 服务 `_iappvm-mcp._tcp` 发现设备。

Codex / MCP 客户端配置示例：

```json
{
  "mcpServers": {
    "iappvm": {
      "url": "http://127.0.0.1:8765/mcp",
      "headers": {
        "Authorization": "Bearer <访问令牌>"
      }
    }
  }
}
```

从局域网电脑连接时使用 Wi-Fi 配置；长期桌面使用建议使用 USB 配置，避免路由器或 Wi-Fi 切换导致 IP 改变。

## 协议

- `POST /mcp`：JSON-RPC 2.0 请求，支持单条和批量消息。
- 支持 MCP 方法：`initialize`、`notifications/initialized`、`ping`、`tools/list`、`tools/call`。
- `POST /upload?name=app.ipa`：流式上传本地文件到 `Documents/iOSVM/MCP/Uploads`，请求体为原始二进制，需要 Bearer Token；上传后再调用 `iappvm_import_ipa`，`path` 传 `iOSVM/MCP/Uploads/文件名`。
- `GET /health`：服务健康检查。
- `GET /files/<token>`：下载工具生成的导出文件；下载 token 有效期为 1 小时。
- `DELETE /mcp`：接受会话结束请求。

## 工具

### App 与生命周期

- `iappvm_list_apps`：列出已导入 App、Bundle ID、容器、运行状态、Frida 状态。
- `iappvm_get_app`：读取单个 App 的容器、进程、Frida 与网络配置。
- `iappvm_list_containers`：列出数据容器。
- `iappvm_launch_app`：启动测试 App，可指定容器、独立测试窗口、URL 和 JIT。
- `iappvm_stop_app`：关闭当前 App 的测试窗口进程。
- `iappvm_import_ipa`：从 `http(s)` URL 或 Documents 路径导入 IPA，支持覆盖与 Frida 配置。
- `iappvm_export_ipa`：导出当前 App bundle 为 IPA 并返回下载地址。
- `iappvm_update_app_settings`：JIT、兼容模式、隐藏、多任务、容器、语言、SDK 伪装、文件选择器、通知、Bundle ID、TweakLoader、方向锁定、备注、JIT 脚本等设置。
- `iappvm_preflight`：返回启动前自检全部检查项和阻断项。
- `iappvm_sign_app`：使用手机已配置证书重新签名测试 App。
- `iappvm_get_host_status`：读取宿主描述文件有效期、自续签计划、Apple ID 登录状态、pairing 状态与待安装包。
- `iappvm_renew_host`：使用已登录 Apple ID 在设备内申请新宿主描述文件并重签（默认只准备待安装包；`install=true` 会通过配对隧道安装并挂起 App）。

### 沙盒

- `iappvm_list_files`：列出 Guest 数据容器目录。
- `iappvm_read_file`：读取文件（UTF-8 或 base64）。
- `iappvm_write_file`：写入/覆盖文件并自动创建父目录（UTF-8 或 base64）。
- `iappvm_delete_path`：删除文件或目录。
- `iappvm_export_sandbox`：打包目录为 ZIP 并返回下载地址。
- `iappvm_sqlite_tables` / `iappvm_sqlite_query`：只读查看 SQLite 数据表和查询数据。
- `iappvm_list_backups` / `iappvm_create_backup` / `iappvm_compare_backup` / `iappvm_restore_backup` / `iappvm_delete_backup`：沙盒备份、变化比较、恢复和删除。

路径限制在当前选中的 Guest 数据容器内；`..`、符号链接逃逸和容器外路径会被拒绝。

### Guest Keychain

- `iappvm_list_guest_keychain`：列出当前容器的 Guest Keychain 条目元数据。
- `iappvm_read_guest_keychain`：读取指定条目内容。
- `iappvm_export_guest_keychain`：导出全部 Guest Keychain 条目和可读取值为 JSON 下载链接。
- `iappvm_enable_frida_keychain_inspector`：下次启动时加入内置 Keychain Inspector 脚本。

Guest Keychain 是测试容器的虚拟数据，Agent 可直接读取；宿主 Apple ID 会话和配对私钥不在这些工具范围内。

### 网络与 TLS

- `iappvm_get_network_settings`：读取捕获/代理/TLS 配置。
- `iappvm_set_network_settings`：修改配置，重启目标后生效。
- `iappvm_list_network_events`：读取 `traffic-*.jsonl` 捕获事件。
- `iappvm_list_tls_identities`：列出捕获的客户端身份。
- `iappvm_export_tls_identity`：下载测试用 `.p12` 客户端身份。
- `iappvm_analyze_tls`：扫描测试 App bundle 的公共证书、TLS 配置和 PKCS#12 候选。
- `iappvm_test_proxy`：测试当前/指定的 HTTP 或 SOCKS5 代理握手。
- `iappvm_clear_network_events`：清除当前容器的网络捕获记录。
- `iappvm_export_network_session`：导出网络捕获 JSONL 会话。

### Frida / 日志 / 截图

- `iappvm_get_frida_status`：Gadget、脚本选择、配置和最近调试会话。
- `iappvm_list_frida_scripts`、`iappvm_read_frida_script`、`iappvm_save_frida_script`、`iappvm_delete_frida_script`：脚本库读写和删除。
- `iappvm_list_frida_versions`、`iappvm_download_frida_version`：查看/下载官方 Gadget 版本。
- `iappvm_enable_frida`、`iappvm_switch_frida_version`：启用 Gadget、切换版本并重新签名。
- `iappvm_set_frida_scripts`：配置手机自动脚本、电脑脚本、自动模式、控制台记录和通用 Hook。
- `iappvm_send_frida_command`：在当前手机自动脚本上下文执行 JS 表达式并等待结果。
- `iappvm_get_logs`：读取控制台和手机自动脚本日志。
- `iappvm_screenshot`：捕获当前 iAppVM 窗口或指定测试 App 的独立测试窗口并返回 PNG 下载地址；可选 `app`、`container`，不传时优先当前运行中的测试窗口。
- `iappvm_list_test_presets`、`iappvm_capture_test_preset`、`iappvm_apply_test_preset`、`iappvm_delete_test_preset`：测试配置预设管理。

## 鉴权与范围

访问令牌随机生成并保存在设备 Keychain，可在设置页重新生成。服务面向 Guest 测试环境和测试数据：沙盒、Guest Keychain、网络捕获、TLS 身份、Frida 脚本与 App 生命周期都会暴露给已认证客户端。

不暴露宿主 Apple ID 会话、宿主自签 P12、RPPairing 文件等宿主凭证。导出的文件下载 token 一小时过期，服务停止后可重新生成。
