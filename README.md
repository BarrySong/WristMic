# WristMic · 手腕麦克风

<div align="center">
  <img src="Sources/Mac/Assets.xcassets/AppIcon.appiconset/Icon-512.png" alt="WristMic 图标" width="112">
  <p><strong>将 Apple Watch 变成 Mac 的系统麦克风。</strong></p>

</div>

语音输入软件负责把声音变成文字或 Agent 指令。WristMic 解决的是声音从哪里进入 Mac：戴着 Apple Watch 开始收音，Mac 就会提供一个可供应用选择的虚拟麦克风。

使用 Typeless、OpenLess 或 Agent 语音输入时，不必再添置或摆放一支单独的麦克风。WristMic 把已经戴在手腕上的 Apple Watch 变成 Mac 的音频输入端；识别和 Agent 功能仍由你熟悉的应用完成。

<p align="center">
  <img alt="macOS" src="https://img.shields.io/badge/macOS-14%2B-1f425f?style=flat-square&logo=apple&logoColor=white" />
  <img alt="WatchOS" src="https://img.shields.io/badge/Windows-10%2B-0078d4?style=flat-square&logo=windows&logoColor=white" />
</p>

## 产品演示

<div align="center">
  <img src="docs/media/wristmic-demo.gif" alt="WristMic 产品演示：Apple Watch 连接 Mac 并作为系统麦克风收音" width="800">
</div>

## 架构图

<img src="docs/diagrams/wristmic-user-flow.svg" alt="从 Apple Watch 安装、配对，到 Mac 语音应用选择 WristMic 麦克风的流程图" width="100%">

## 获取与使用

1. 从本仓库的 GitHub Releases 下载并安装 Mac 版。首次安装虚拟音频输入驱动时，macOS 会请求管理员授权。
2. Apple Watch 版从本仓库获取源码，并由用户在自己的 Mac 上通过 Xcode 构建、签名和安装：（可以发给Agent软件帮你安装）
   - 安装 Xcode 后克隆并打开项目：
     ```sh
     git clone https://github.com/BarrySong/WristMic.git
     cd WristMic
     open WristMic.xcodeproj
     ```
   - 在 Xcode 账号设置中登录自己的 Apple 账号；选择 `WristMicWatch` scheme 和已配对的 Apple Watch。
   - 在 Watch target 的 **Signing & Capabilities** 中启用自动签名，并选择自己的 **Personal Team**。如遇到 Bundle Identifier 冲突，将 Watch target 的 Bundle Identifier 改成自己唯一的 ID。
   - 按系统提示在配对的 iPhone 和 Apple Watch 上启用开发者模式，然后点击 **Run** 安装。

   免费 Personal Team 可用于个人设备安装，不需要加入付费开发者计划。开发配置文件有效期为 7 天；到期后，在 Xcode 中重新构建并安装即可。详见 [Apple 个人设备安装说明](https://developer.apple.com/help/account/basics/about-your-developer-account/) 和 [开发者模式说明](https://developer.apple.com/documentation/xcode/enabling-developer-mode-on-a-device)。
3. 将 Apple Watch 和 Mac 接入同一局域网。在手表上选择 Mac，并在 Mac 端确认配对。
4. 在手表上轻点“开始收音”，再在 macOS 或语音应用中选择 WristMic 麦克风。

如果自动发现不可用，可在手表端输入 Mac 的局域网 IPv4 地址，并使用一次性验证码完成手动配对。

**发布渠道**：
- Apple Watch 版源码通过本仓库公开，用户使用自己的 Apple 账号在 Xcode 中构建、签名并安装到自己的手表。（未来我会上架到苹果商店）
- Mac 版安装包通过本仓库的 GitHub Releases 发布。


## 为什么用 WristMic

- **沿用现有语音软件**：把手表麦克风接入 macOS 音频输入，支持系统麦克风选择的应用即可使用，无需为每个 App 单独开发插件。
- **收音由手表控制**：在 Apple Watch 上开始或停止收音，不必在每个 Mac 应用里重新启动一遍。
- **可作为系统默认输入**：在 Mac 上选择 WristMic 输入设备，任何应用都可以把 Apple Watch 当成麦克风。
- **本地连接并加密传输**：Watch 与 Mac 在同一局域网内配对，音频通过 TLS 连接传输。
- **不生成录音文件**：音频只在内存中短暂缓冲，配对密钥保存在两端钥匙串。

## 系统要求

- macOS 14 或更新版本
- watchOS 10 或更新版本的 Apple Watch
- Apple Watch 与 Mac 连接到可互相访问的同一局域网
- 首次安装 Mac 音频驱动需要管理员授权

Typeless、OpenLess 等应用需要支持选择 macOS 麦克风输入。若应用没有“系统默认输入”选项，请在应用自身的音频设置中选择 WristMic 输入设备。

## 常见问题

### WristMic 会负责语音识别或整理 Prompt 吗？

不会。WristMic 只把 Apple Watch 麦克风接入 Mac；语音识别、转写和 Agent 任务整理由 Typeless、OpenLess 或你使用的其他应用完成。

### 需要在每个应用里单独连接手表吗？

不需要。Mac 端提供系统音频输入设备。应用只需支持 macOS 麦克风输入；按应用功能选择 WristMic 设备或系统默认输入源即可。

### 需要 iPhone 参与吗？

日常收音和传输直接在 Apple Watch 与 Mac 之间进行；两端需要在同一局域网内。

### 音频会保存到磁盘吗？

不会生成录音文件。音频只在内存中短暂缓冲并传输；配对后使用 TLS 保护 Watch 与 Mac 之间的连接。
