import SwiftUI
import UIKit

struct IOSVMMCPView: View {
    @StateObject private var server = IOSVMMCPServer.shared
    @State private var portText = ""
    @State private var errorMessage = ""
    @State private var copiedField = ""

    private func configSnippet(endpoint: String) -> String {
        return """
        {
          "mcpServers": {
            "iappvm": {
              "url": "\(endpoint)",
              "headers": {
                "Authorization": "Bearer \(server.token)"
              }
            }
          }
        }
        """
    }

    var body: some View {
        Form {
            Section {
                Toggle("启用 MCP 服务", isOn: $server.enabled)
                HStack {
                    Text("状态")
                    Spacer()
                    Text(server.status)
                        .foregroundStyle(server.isRunning ? .green : (server.lastError == nil ? .secondary : .red))
                }
                if server.isRunning {
                    HStack {
                        Text("监听端口")
                        Spacer()
                        Text(String(server.port))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                    HStack {
                        Text("已处理请求")
                        Spacer()
                        Text(String(server.requestCount))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                    if !server.lastRequest.isEmpty {
                        HStack {
                            Text("最近请求")
                            Spacer()
                            Text(server.lastRequest)
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                if let lastError = server.lastError, !lastError.isEmpty {
                    Text(lastError).font(.footnote).foregroundStyle(.red)
                }
            } header: {
                Text("MCP 内置服务")
            } footer: {
                Text("开启后 iAppVM 在前台提供 Streamable HTTP MCP 服务。Guest 沙盒、Guest Keychain、网络捕获、TLS 身份、Frida 脚本和 App 生命周期都属于测试场景能力，会直接暴露给已认证的 MCP 客户端；宿主 Apple ID 会话、RPPairing 私钥等宿主凭证不会暴露。")
            }

            Section {
                HStack {
                    Text("访问令牌")
                    Spacer()
                    Text(server.token)
                        .font(.caption.monospaced())
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .foregroundStyle(.secondary)
                }
                Button("复制访问令牌") { copy(server.token, field: "token") }
                Button("重新生成访问令牌", role: .destructive) {
                    server.rotateToken()
                    copiedField = ""
                }
            } header: {
                Text("鉴权")
            } footer: {
                Text("MCP 客户端需要发送 Authorization: Bearer <token>。更换令牌后旧客户端需要重新配置。")
            }

            Section {
                ForEach(server.copyableEndpoints(), id: \.self) { endpoint in
                    HStack {
                        Text(endpoint)
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                        Spacer()
                        Button("复制") { copy(endpoint, field: endpoint) }
                            .buttonStyle(.borderless)
                    }
                }
                HStack {
                    TextField("端口", text: $portText)
                        .keyboardType(.numberPad)
                    Button("应用端口") {
                        do {
                            try server.applyPort(portText)
                            errorMessage = ""
                        } catch {
                            errorMessage = error.localizedDescription
                        }
                    }
                }
                if !errorMessage.isEmpty { Text(errorMessage).font(.footnote).foregroundStyle(.red) }
            } header: {
                Text("连接地址")
            } footer: {
                Text("局域网客户端使用 Wi-Fi 地址；同一台设备或 USB 端口转发的客户端使用 127.0.0.1 地址。可用 iproxy \(server.port) \(server.port) 将手机端口映射到 Mac 本机。")
            }

            Section {
                Text(configSnippet(endpoint: server.usbEndpoint))
                    .font(.system(size: 11, design: .monospaced))
                    .textSelection(.enabled)
                Button(copiedField == "usb-config" ? "已复制 USB 配置" : "复制 USB MCP 配置（IP 不变）") {
                    copy(configSnippet(endpoint: server.usbEndpoint), field: "usb-config")
                }
                Button("复制 USB 转发命令") {
                    copy("iproxy \(server.port) \(server.port)", field: "iproxy")
                }
            } header: {
                Text("USB 客户端配置（推荐，最稳定）")
            } footer: {
                Text("USB 配置固定使用 127.0.0.1，切换 Wi-Fi 或手机 IP 变化都不受影响。先在电脑运行 iproxy \(server.port) \(server.port)，再使用上面的配置。")
            }

            Section {
                if let endpoint = server.lanEndpoints.first {
                    Text(configSnippet(endpoint: endpoint))
                        .font(.system(size: 11, design: .monospaced))
                        .textSelection(.enabled)
                    Button(copiedField == "wifi-config" ? "已复制 Wi-Fi 配置" : "复制当前 Wi-Fi MCP 配置") {
                        copy(configSnippet(endpoint: endpoint), field: "wifi-config")
                    }
                } else {
                    Text("当前未检测到局域网 IPv4 地址。请连接 Wi-Fi 后重试，或使用上方 USB 配置。")
                        .font(.footnote)
                        .foregroundStyle(.orange)
                }
            } header: {
                Text("Wi-Fi 客户端配置（随当前 IP 更新）")
            } footer: {
                Text("Wi-Fi 地址会在切换网络后自动刷新；复制前请确认手机与电脑在同一局域网。Codex 电脑端建议优先使用 USB 配置。")
            }

            Section {
                Text("curl -H \"Authorization: Bearer <token>\" --data-binary @app.ipa \"http://<地址>:\(server.port)/upload?name=app.ipa\"")
                    .font(.system(size: 11, design: .monospaced))
                    .textSelection(.enabled)
                Button("复制上传命令") {
                    let endpoint = server.lanEndpoints.first ?? server.usbEndpoint
                    let base = endpoint.replacingOccurrences(of: "/mcp", with: "")
                    copy("curl -H \"Authorization: Bearer \(server.token)\" --data-binary @app.ipa \"\(base)/upload?name=app.ipa\"", field: "upload")
                }
            } header: {
                Text("上传本地 IPA")
            } footer: {
                Text("把本地 IPA 上传到 iAppVM 的 iOSVM/MCP/Uploads，然后调用 iappvm_import_ipa，path 传 iOSVM/MCP/Uploads/文件名。大文件走流式上传，不会进入 JSON 请求体。")
            }

            Section {
                Text("已暴露工具：App 列表/设置/预检/安装/导出/启动/停止、沙盒浏览/读写/删除/导出/ZIP、SQLite 只读查询、沙盒备份/比较/恢复、Guest Keychain 列表/读取/整包导出、网络配置/捕获/TLS 分析/代理测试/身份导出、Frida 启用/版本切换/脚本选择/实时命令/日志、测试预设、签名与窗口截图。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } header: {
                Text("工具范围")
            }
        }
        .navigationTitle("内置 MCP 服务")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            portText = String(server.port)
            server.startIfEnabled()
        }
    }

    private func copy(_ value: String, field: String) {
        UIPasteboard.general.string = value
        copiedField = field
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            if copiedField == field { copiedField = "" }
        }
    }
}
