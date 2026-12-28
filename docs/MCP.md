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

从局域网电脑连接时把地址替换为手机 Wi-Fi 地址。

## 协议

- `POST /mcp`：JSON-RPC 2.0 请求，支持单条和批量消息。
- 支持 MCP 方法：`initialize`、`notifications/initialized`、`ping`、`tools/list`、`tools/call`。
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

### 沙盒

- `iappvm_list_files`：列出 Guest 数据容器目录。
- `iappvm_read_file`：读取文件（UTF-8 或 base64）。
- `iappvm_write_file`：写入/覆盖文件并自动创建父目录（UTF-8 或 base64）。
- `iappvm_delete_path`：删除文件或目录。
- `iappvm_export_sandbox`：打包目录为 ZIP 并返回下载地址。

路径限制在当前选中的 Guest 数据容器内；`..`、符号链接逃逸和容器外路径会被拒绝。

### Guest Keychain

- `iappvm_list_guest_keychain`：列出当前容器的 Guest Keychain 条目元数据。
- `iappvm_read_guest_keychain`：读取指定条目内容。

Guest Keychain 是测试容器的虚拟数据，Agent 可直接读取；宿主 Apple ID 会话和配对私钥不在这些工具范围内。

### 网络与 TLS

- `iappvm_get_network_settings`：读取捕获/代理/TLS 配置。
- `iappvm_set_network_settings`：修改配置，重启目标后生效。
- `iappvm_list_network_events`：读取 `traffic-*.jsonl` 捕获事件。
- `iappvm_list_tls_identities`：列出捕获的客户端身份。
- `iappvm_export_tls_identity`：下载测试用 `.p12` 客户端身份。

### Frida / 日志 / 截图

- `iappvm_get_frida_status`：Gadget、脚本选择、配置和最近调试会话。
- `iappvm_list_frida_scripts`、`iappvm_read_frida_script`、`iappvm_save_frida_script`：脚本库读写。
- `iappvm_get_logs`：读取控制台和手机自动脚本日志。
- `iappvm_screenshot`：捕获当前 iAppVM 窗口并返回 PNG 下载地址。

## 鉴权与范围

访问令牌随机生成并保存在设备 Keychain，可在设置页重新生成。服务面向 Guest 测试环境和测试数据：沙盒、Guest Keychain、网络捕获、TLS 身份、Frida 脚本与 App 生命周期都会暴露给已认证客户端。

不暴露宿主 Apple ID 会话、宿主自签 P12、RPPairing 文件等宿主凭证。导出的文件下载 token 一小时过期，服务停止后可重新生成。
