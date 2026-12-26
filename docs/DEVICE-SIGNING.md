# 设备签名

下载的宿主 IPA 需要用包含目标 iPhone 的开发签名重新签名。已有签名工具时，确认工具能签名 IPA 内的框架和 dylib，并为要保留的扩展提供匹配的描述文件。需要独立测试窗口时，宿主 App ID 和宿主 App ID 加 `.LiveProcess` 各需要一个显式开发描述文件，使用同一 App ID 前缀，包含同一开发证书和目标设备。没有扩展描述文件时，仓库脚本也能生成单进程宿主。[Apple 开发描述文件说明](https://developer.apple.com/help/account/provisioning-profiles/create-a-development-provisioning-profile/)

## 使用仓库脚本签名

这个脚本读取源码编译产物。先按 [源码构建步骤](../README.md#从源码构建) 执行 `bash scripts/build-prototype.sh`。确认描述文件有效，目标 UDID 已登记，且钥匙串中有匹配开发证书的私钥。用 `security find-identity -v -p codesigning` 查看证书 SHA-1 指纹。将下面的路径、指纹和 UDID 替换为自己的值。

```sh
python3 scripts/sign-device-host.py \
  --profile /path/to/host.mobileprovision \
  --identity '<开发证书的 SHA-1 指纹>' \
  --udid '<设备 UDID>' \
  --test-windows \
  --liveprocess-profile /path/to/extension.mobileprovision
```

只需要单进程宿主时，省略 `--test-windows` 和 `--liveprocess-profile`。

签名后的宿主位于 `build/device/iOSVM.app`。使用 Xcode 的 Devices and Simulators 或 `xcrun devicectl device install app` 安装。首次打开时按设备提示配置开发者模式和开发者信任。

<a id="phone-signing"></a>

## 配置手机端签名

宿主首次能打开后，在 iAppVM 设置中选择「导入手机签名证书（.p12）」，导入与宿主签名匹配、包含私钥的 PKCS#12，并输入该文件的密码。换电脑时，如果原签名的私钥只在旧电脑上，需要从旧电脑导出原签名身份，或用新的身份和匹配的描述文件重新签名宿主。安装助手可在安装时尝试配置这一步。

用仓库脚本签名的用户也可在同一个构建目录执行 `python3 scripts/configure-device-signing.py`。脚本读取上次签名保存的设备和证书信息，通过 USB 配置手机签名。完成后，可在 iAppVM 中导入自有 Demo 验证。

开发描述文件到期后，更新签名并覆盖安装同一 App ID。覆盖安装保留原 App 的数据。不同的 App ID 对应不同的安装实例。

`devicectl device copy to --remove-existing-content true` 可能清除目标应用数据域内超出目标路径的内容。更新安装或传入单个文件时，省略此选项。

## 在 iAppVM 内自动续签宿主

宿主签名有效时，打开 **设置 → iOSVM 自身 → 宿主自续签**。这条路径不需要安装 SideStore、SayoSign 等第二个签名管理 App，也不依赖共享企业证书或防掉签 DNS；自安装仍然需要手机上已安装并连接 LocalDevVPN。

1. 先读取或填写当前设备的 UDID，并登录用于签名宿主和 `LiveProcess` 的 Apple ID。登录只用于换取会话，密码不保存到磁盘；两步验证完成后，可续期会话凭据和 RSA 私钥保存在本机 Keychain。
2. 点“申请新描述文件并重签”。iAppVM 会复用同一台设备上的签名密钥和已有开发证书，分别申请宿主与 `LiveProcess` 的显式 App ID 描述文件，然后重签宿主的框架、扩展和主程序。共享的 128 个 Guest 钥匙串组会按原值保留。
3. 在 **设置 → iOSVM 自身 → 宿主自续签 → 配对隧道安装（推荐）** 导入一次 RPPairing 文件，并确认手机上安装了 LocalDevVPN 且处于已连接状态。RPPairing 文件可用 StikDebug、SayoSign、iloader，或电脑上 `idevice-tools rppairing pair` 生成后导入（文件包含设备配对凭据，不要上传到公开位置；文件权限应保持仅本人可读，并避免进入备份）。
4. 点“用配对隧道安装（覆盖当前 iOSVM）”。iAppVM 会通过 `10.7.0.1` 的本地回环 VPN 将已签名 IPA 上传到本机 staging，并调用系统 `installation_proxy` 更新自身；系统接受安装后 App 会自动退到后台，由 iOS 完成覆盖，重新打开 iOSVM 即进入新版本。覆盖安装沿用同一 Bundle ID 和 Team，应用数据容器、Apple ID 会话和 pairing 文件都保留。
5. `itms-services` / 本地回环下载路径仍保留作诊断用途（菜单里的 HTTPS 清单服务），但 iOS 18 不允许系统 OTA 安装器替换正在提供安装服务的同一个 App，因此不要依赖它完成宿主自更新。

开启“到期前自动续签”后，系统会在免费开发描述文件到期前尝试唤醒后台任务，重新申请描述文件并生成待安装 IPA。由于 iOS 不允许后台任务自行弹出系统安装界面，后台成功后会在下次打开 iOSVM 时显示“安装更新”；前台也可以直接点“立即续签并安装更新（配对隧道）”。

限制和失败处理：

- 免费 Apple ID 的描述文件通常约 7 天内到期。iOS 后台任务不保证在某个精确时间运行，因此到期前也应至少打开一次 iOSVM；到期后无法再用旧描述文件自动恢复。
- Apple 可能要求重新登录、重新做两步验证、限制证书数量，或暂时不可达。自动续签失败会保留现有 App 和待安装包，可点重试，或用“手动兜底”导入 P12、宿主描述文件和 `LiveProcess` 描述文件后在本机重签。
- 免费账号可登记的 App ID、设备与开发证书都有 Apple 配额。宿主和 `LiveProcess` 会占用两个 App ID；不要反复更换 Team 或删除正在使用的签名密钥。
- 当前实现依赖 Anisette（默认 `https://ani.iloader.app`）和 Apple 的开发服务接口；若 Apple 改变接口或 Anisette 服务不可用，自动申请会失败，但已保存的手动材料和签名流程不受影响。
