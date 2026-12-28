# iAppVM

[![构建](https://github.com/Re13orn/iAppVM/actions/workflows/build.yml/badge.svg?branch=main)](https://github.com/Re13orn/iAppVM/actions/workflows/build.yml)
[![公开预览版](https://img.shields.io/badge/preview-v3.8.47--preview.1-blue)](https://github.com/Re13orn/iAppVM/releases/tag/v3.8.47-preview.1)
[![许可证 AGPL-3.0](https://img.shields.io/badge/license-AGPL--3.0-blue)](LICENSE)

**面向非越狱 iPhone 和 iPad 的 iOS 应用测试容器与诊断工作台。**

iAppVM 把 IPA 导入、独立运行、Hook 调试、网络分析、沙箱检查和自签续签放进同一个 App。导入自己的测试 App 后，它会运行在独立测试窗口和数据容器中；你可以直接在工作台查看它的网络请求、日志、文件、SQLite 数据库和 Guest Keychain，并用自己的 Apple ID 完成设备内签名与自动续签。

不依赖越狱，不需要共享企业证书或防掉签 DNS。免费个人 Apple ID 即可在手机内申请描述文件、重新签名并覆盖安装宿主；也可以用 Apple Silicon Mac 安装助手完成首次安装和手机签名配置。

<table>
  <tr>
    <td align="center"><img src="https://cdn.jsdelivr.net/gh/Re13orn/iAppVM@main/docs/images/iappvm-workbench.png" width="220" alt="应用工作台"><br><sub>应用工作台</sub></td>
    <td align="center"><img src="https://cdn.jsdelivr.net/gh/Re13orn/iAppVM@main/docs/images/iappvm-hook.png" width="220" alt="Hook 调试"><br><sub>Hook 调试</sub></td>
    <td align="center"><img src="https://cdn.jsdelivr.net/gh/Re13orn/iAppVM@main/docs/images/iappvm-sandbox.png" width="220" alt="浏览沙盒"><br><sub>浏览沙盒</sub></td>
    <td align="center"><img src="https://cdn.jsdelivr.net/gh/Re13orn/iAppVM@main/docs/images/iappvm-self-renewal.png" width="220" alt="宿主自续签"><br><sub>宿主自续签</sub></td>
  </tr>
</table>

<sub>截图来自 iOS 26 模拟器中的合成演示数据（iOSVM Demo），不包含真实账号、设备或应用信息。</sub>

## 为什么选择 iAppVM

- **一个 App 就是完整测试工作台** · IPA 导入、独立运行、Hook、网络、沙箱、日志和签名都在一个界面完成，不再拼凑多套工具。
- **Hook 调试开箱即用** · 内置 Frida Gadget 17.7.3，支持多版本切换、手机自动脚本、电脑连接包、共用脚本库和按来源查看日志。
- **网络与 TLS 分析** · 按 App 捕获请求、配置 HTTP / SOCKS5 代理，分析 TLS 证书与认证，按需启用测试用 Pinning 绕过和客户端身份导出。
- **沙盒和 Keychain 直接看** · 文件浏览与导出、只读 SQLite 数据表、沙盒备份/比较/恢复，以及独立的 Guest Keychain 查看能力。
- **自签与自续签** · 用自己的 Apple ID 在手机内给 Guest 签名，并可在宿主内申请新的开发描述文件、重签宿主与 `LiveProcess`、通过配对隧道覆盖安装自身，不再每到 7 天就手动连电脑重签。
- **独立测试窗口与多容器** · 每个测试 App 拥有独立数据容器和独立测试窗口，可切换不同沙盒、查看文件变化并保留已有数据。
- **Mac 安装助手** · 一路完成 USB 设备选择、Apple 账号认证、证书复用、宿主安装和手机签名配置，使用者无需安装 Xcode。
- **内置 MCP 服务** · 安装后的 iAppVM 自身可开启 Streamable HTTP MCP 服务，让 Codex 或其他 Agent 直接调用安装/导出 IPA、启动/停止、沙盒读写、Guest Keychain、网络/TLS、Frida 脚本与命令、SQLite、备份恢复等 50+ 测试工具，不需要额外 Mac 端 MCP Server。
- **开源、可审计、可自建** · 源码、构建脚本与第三方声明全部公开；可自行编译 IPA 和 Demo，也可使用随仓库提供的 iAppVM Skill 驱动自动化排查。

## 功能亮点

### 应用测试工作台

每个导入的 App 都有一页工作台：顶部显示运行状态、签名、Gadget、脚本和代理的健康状态，下方直接进入网络分析、Hook 调试、文件与 Keychain、日志、启动诊断、运行记录与授权、兼容性与高级设置。独立测试窗口让目标 App 在分开的进程中运行，互不影响，也方便反复做启动、Hook 和网络测试。

### Hook 调试（Frida）

- 内置 Frida Gadget 17.7.3，也可导入其他版本并按 App 切换。
- **手机自动脚本**：把 JS 脚本库中的脚本绑定到目标 App，下次启动自动在设备内运行，不需要电脑。
- **电脑连接**：生成含匹配 Gadget 版本和脚本的连接包，支持 USB 端口转发、等待启动和实时日志。
- 按来源记录手机脚本、电脑回传、进程控制台和网络日志；每次运行都会回到实际加载回执，避免把“脚本已加载”误认为“Hook 已命中”。

### 网络与 TLS 分析

按 App 查看可捕获的 HTTP / HTTPS 请求，配置 HTTP 或 SOCKS5 代理，分析 TLS 证书链、客户端认证和单 App 流量路径；对自有测试目标可按需启用 Pinning 绕过、TLS 拦截与客户端身份导出。捕获与分析均围绕单个 Guest 进行，不改变其他 App 的连接。

### 文件沙箱、SQLite 与 Guest Keychain

- 浏览和导出当前数据容器，支持目录切换、搜索、排序与多容器管理。
- 直接打开 SQLite 数据库并查看数据表（只读）。
- 为沙盒创建备份、与当前文件逐项比较、按需恢复，恢复前自动保存恢复前备份。
- 单独查看当前 Guest 的 Keychain 条目，并与普通沙盒文件分开管理。

### 自签、自续签与安装

- **手机签名**：在 iAppVM 中导入与宿主匹配的 `.p12` 证书，即可在设备内给 Guest App 或 Gadget 重新签名。
- **宿主自续签**：在 **设置 → iOSVM 自身 → 宿主自续签** 登录 Apple ID，免费个人账号会在设备内申请宿主和 `LiveProcess` 的新描述文件，重新签名并生成待安装包；到期前自动准备，回来点一次即可安装。配对隧道安装需要手机上安装并连接 LocalDevVPN，并导入一次 RPPairing 文件。
- **Mac 安装助手**：Apple Silicon Mac 上解压即用，自动完成设备选择、账号认证、证书复用、宿主安装和手机签名配置。详见 [Mac 安装助手说明](MacInstaller/README.md) 与 [设备签名 / 宿主自续签步骤](docs/DEVICE-SIGNING.md)。

### iAppVM Skill

[iAppVM Skill](skills/iappvm/SKILL.md) 提供 IPA 导入、Frida Gadget 与脚本、USB 调试、沙盒、网络代理和宿主自续签的操作与排查指南，附带诊断 JS 和 Frida CLI 参数生成工具。将整个 `skills/iappvm` 目录复制到 `~/.codex/skills/`，在新会话中用 `$iappvm` 调用即可。

### 内置 MCP 服务

在 **设置 → iOSVM 自身 → 内置 MCP 服务** 开启后，iAppVM 自身就是一台可被 Agent 调用的测试工作台服务器：支持局域网地址和 USB `iproxy` 端口转发，提供 Bearer Token 鉴权、App 安装/导出/启动/停止、沙盒文件读写与 ZIP 导出、SQLite 只读查询、沙盒备份/比较/恢复、Guest Keychain 与 TLS 身份导出、网络配置/捕获/TLS 分析、Frida Gadget/版本/脚本/实时命令、测试预设和窗口截图等 50+ 工具。完整协议、客户端配置与上传方式见 [内置 MCP 服务](docs/MCP.md)。

## 下载与首次运行

打开 [GitHub Release](https://github.com/Re13orn/iAppVM/releases/tag/v3.8.47-preview.1)，在 **Assets** 选择适合你的安装方式。

| 你的情况 | 下载与操作 |
| --- | --- |
| 有 Apple Silicon Mac（macOS 14 或更新）和 USB 线 | 下载 `iAppVM-Installer-0.1.0-arm64.zip`。解压后打开安装助手，用自己的 Apple 账号登录并按提示完成设备安装和手机签名配置。安装助手自带 iOS 宿主。[详细步骤和常见错误](MacInstaller/README.md) |
| 已有自己的 iOS 签名流程 | 下载 `iAppVM-3.8.47-unsigned.ipa`，用包含目标设备的开发签名和描述文件重签后再安装。独立测试窗口还需要正确签名的 `LiveProcess` 扩展。[签名要求和仓库脚本](docs/DEVICE-SIGNING.md) |

首次打开 iAppVM 时按设备提示完成开发者模式或信任。**宿主能打开和宿主能为导入的 App 签名是两个检查点。** 如果目标 App 显示「尚未完成签名」，在 iAppVM 设置中配置与宿主匹配的签名身份，再回到目标 App 的签名入口。安装助手用户以最后一步的手机签名自检回执为准。[手机签名说明](docs/DEVICE-SIGNING.md#phone-signing)

初次验证可下载 [iOSVMDemo.ipa](https://github.com/Re13orn/iAppVM/releases/download/v3.8.47-preview.1/iOSVMDemo.ipa)。把它存到 iPhone 的「文件」，在 **iAppVM 内**导入并启动，点击「写入测试文件」，再进入该 App 的「浏览沙盒」查看 `Documents/iosvm-demo.json`。看到文件即完成导入、运行和沙盒读取的检查。

请仅使用自有或已获授权的测试 App。导入的 IPA 须已解密，运行需要有效签名；网络分析覆盖受支持的路径。流量和身份导出可能包含认证头、会话数据和私钥，分享前请检查内容。遇到问题时，在报告里注明 iAppVM 版本、设备和系统版本、卡住的步骤及错误文本，并移除账号、设备标识、认证头和密钥。[报告问题](https://github.com/Re13orn/iAppVM/issues/new?template=bug_report.yml)

## 从源码构建

需要 Apple Silicon Mac、Xcode 26.2 和对应的 iOS SDK，以及 Python 3 和 `xz`。在仓库根目录执行：

```sh
bash scripts/build-prototype.sh
```

脚本会初始化 OpenSSL 和 litehook 子模块，准备固定版本的 Frida 资源，编译宿主和自有 Demo，并校验 IPA 结构与签名元数据。输出为 `build/iOSVM-unsigned.ipa` 和 `build/iOSVMDemo.ipa`；前者需要使用与你的设备匹配的开发者身份重新签名。

如需运行完整本地回归，还需安装 Node.js。构建完成后执行：

```sh
bash scripts/run-regression.sh build/iOSVM-unsigned.ipa
```

[设备签名与宿主自续签说明](docs/DEVICE-SIGNING.md) · [Mac 安装助手](MacInstaller/README.md) · [iAppVM Skill](skills/iappvm/SKILL.md)

## 许可证

iAppVM 采用 GNU AGPL-3.0 许可证。第三方组件保留各自许可，详见 [项目许可证](LICENSE) 和 [第三方组件声明](docs/THIRD-PARTY.md)。
