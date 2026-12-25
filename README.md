# PlayBox+ 解析版 — iOS 磁力 / ed2k / torrent 解析与下载

PlayBox+ v1：一个 SwiftUI iOS 工程，解析用户自己粘贴的 `magnet:` /
`ed2k://` 链接与本地 `.torrent` 文件，管理下载任务，边下边播与播放
本地媒体文件。深色界面，底部四标签：**首页 / 解析 / 任务 / 我的**。

- 应用名：PlayBox+，Bundle ID：`com.blmay.playboxplus`（与原版共存）
- **最低系统：iOS 16.0**（按 iPhone 13 Pro Max / iOS 16.4.1 适配）
- v1 范围说明：本版只做解析、下载、边下边播与任务/本地文件管理；
  **原 PlayBox 的视频源未在本版复刻**，后续版本再逐步补。首页没有
  假的视频源占位。
- 本应用不内置、不推荐任何资源站、磁力站或片源，只处理你自己提供
  的链接和文件。请只下载你有权获取的内容。

**重要说明（先读）**

- 本仓库交付的是**可构建的工程源码**，不是现成的可安装 IPA。
  IPA 必须在 macOS + Xcode（或 GitHub Actions macOS runner）上编译，
  并用你的 Apple ID / 证书签名后才能装到 iPhone；Linux 上无法完成。
- **下载引擎已链接**：BitTorrent 走 libtorrent-rasterbar 2.1.3
  （`scripts/build-libtorrent-ios.sh` 在 CI 里交叉编译为 XCFramework，
  含 OpenSSL，支持 HTTPS tracker，部署目标 iOS 16.0）；ed2k 走自研
  Swift 协议层（服务器找源 + peer 直连下载，暂无 Kad/LowID 回调）。
  磁力/torrent/ed2k 均支持边下边播（本地 HTTP Range 服务 +
  优先下载头尾/播放位置）。细节见 `docs/ENGINE_INTEGRATION.md`。

## 功能现状

| 功能 | 状态 |
|---|---|
| 首页：快速解析入口、最近任务、本地视频入口 | ✅ |
| 解析：粘贴 magnet/ed2k 自动识别、剪贴板粘贴、清空、错误提示 | ✅ |
| 解析预览：名称、大小、哈希、文件列表、tracker 数 | ✅ |
| 导入 .torrent 文件并预览、勾选文件（未选不下载，含磁力元数据到达后在任务详情勾选） | ✅ |
| 磁力链接解析（v1 hex/base32、v2 btmh、dn/tr/xl/kt） | ✅ 已实现 + 单元测试 |
| ed2k 链接解析（file/server、p= 分块哈希、h= AICH、s= 源） | ✅ 已实现 + 单元测试 |
| .torrent bencode 解析（文件列表、tracker、infohash） | ✅ 已实现 + 单元测试 |
| MD4 / ed2k 分块哈希校验 | ✅ 已实现（RFC 1320 向量） |
| 任务：列表、进度、速度/状态、暂停/继续、删除、详情 | ✅ |
| 我的：存储占用、引擎状态、清理入口、关于（v1 范围） | ✅ |
| magnet:/ed2k:// URL scheme 与 .torrent 文档类型（外部打开进解析页预览） | ✅ |
| 本地媒体播放（AVPlayer：MP4/MOV/HLS 等） | ✅ |
| 在线播放（边下边播）：磁力/torrent/ed2k | ✅ 本地 HTTP Range 服务喂 AVPlayer |
| BitTorrent 实际下载 | ✅ libtorrent 2.1.3 XCFramework（CI 构建） |
| ed2k 实际下载 | ✅ 自研协议层：服务器找源 + peer 下载 + MD4 校验 + 断点续传（无 Kad/LowID/AICH） |
| MKV/AVI 播放 | ⚠️ 需集成 VLCKit（project.yml 已留声明） |
| 原 PlayBox 视频源 | ❌ v1 未复刻，后续逐步补 |

## 工程结构

```
App/
  PlayBoxPlusApp.swift       入口，处理 magnet:/ed2k:// 与 .torrent 打开
  Info.plist                 URL scheme、.torrent 文档类型、文件共享、后台模式、深色
  Parsing/                   磁力 / ed2k / bencode / .torrent / MD4
  Models/                    DownloadTask 等数据模型（含勾选文件）
  Engine/                    下载引擎抽象层 + libtorrent 桥接 + ed2k 协议层
  Streaming/                 本地 HTTP Range 服务（边下边播）
  Store/                     任务持久化与引擎调度
  Views/                     首页 / 解析 / 任务 / 我的、详情、本地文件、主题
Tests/PlayBoxPlusTests/      解析器与 MD4 的 XCTest
scripts/
  validate_parsers.py        无 Swift 工具链时复刻校验解析逻辑
  build-libtorrent-ios.sh    libtorrent XCFramework 构建脚本（iOS 16.0）
docs/ENGINE_INTEGRATION.md   引擎接入指南
.github/workflows/build-ipa.yml  CI：测试 + 构建未签名 IPA
project.yml                  XcodeGen 工程定义（iOS 16.0）
RESEARCH.md                  开源库调研（许可证、维护状态、iOS 可行性）
```

工程用 **XcodeGen**（`project.yml`）生成 `.xcodeproj`，而不是手写工程文件：
文本格式可审查、CI 与本地生成结果一致。

## 本地 Mac 构建

前置：macOS、Xcode 15+、[XcodeGen](https://github.com/yonaskolb/XcodeGen)
（`brew install xcodegen`），以及 cmake（构建 libtorrent 用）。

```bash
bash scripts/build-libtorrent-ios.sh   # 先构建 Vendor/Libtorrent.xcframework
xcodegen generate
open PlayBoxPlus.xcodeproj
```

在 Xcode 里选择你的开发团队（Signing & Capabilities）即可真机运行，
Bundle ID 已是 `com.blmay.playboxplus`。免费 Apple ID 也可以，签名
有效期 7 天。

跑单元测试：

```bash
xcodebuild test -project PlayBoxPlus.xcodeproj -scheme PlayBoxPlus \
  -destination 'platform=iOS Simulator,OS=latest,name=iPhone 16' CODE_SIGNING_ALLOWED=NO
```

## CI 构建未签名 IPA

把仓库推到 GitHub 后，`.github/workflows/build-ipa.yml` 会在
macos-15 runner 上：构建 libtorrent（带缓存）→ 生成工程 → 跑单元测试
→ 以 `CODE_SIGNING_ALLOWED=NO` 构建 Release → 把 `.app` 打包成
`PlayBoxPlus-unsigned.ipa` 并上传为 artifact
（`PlayBoxPlus-unsigned-ipa`）。

**未签名 IPA 不能直接安装**，必须先签名，任选其一：

1. **AltStore / SideStore（免费 Apple ID）**：在电脑上装 AltServer，
   手机装 AltStore，用你的 Apple ID 把未签名 IPA 签名安装。
   限制（Apple 官方口径）：免费账号签名 7 天过期需续签，每台设备
   最多 3 个 App（AltStore/SideStore 本身占 1 个），7 天内最多
   10 个 App ID。过期后刷新即可，不要删除 App 以免丢数据。
2. **自有开发者证书**：用付费 Apple Developer 账号的证书对 IPA
   重签名（`codesign` + 描述文件），或直接在 Xcode 里 Archive 分发。

## 已知限制

- 原 PlayBox 的视频源未在 v1 复刻；本版只有解析/下载/播放能力。
- iOS 后台保活严格，P2P 下载切后台会被系统挂起；这是平台限制。
- 磁力链接的文件列表要等元数据交换完成才显示，冷门资源可能较慢；
  没人做种的链接会一直连不上 peer。
- ed2k 暂无 Kad/LowID 回调，找源能力弱于桌面客户端。
- AVPlayer 不支持 MKV/AVI 容器；需要时集成 VLCKit（LGPL，
  分发时注意其许可证义务）。
- Info.plist 里 `NSAllowsArbitraryLoads` 为开（tracker 多为 HTTP），
  适合侧载；若考虑上架需收紧并准备审核说明。
- 部署目标 iOS 16.0。

## 许可证

本工程自有代码可自由使用。第三方组件许可证见 `RESEARCH.md`：
libtorrent-rasterbar 为 BSD-3-Clause，VLCKit 为 LGPL，
XcodeGen 为 MIT。接入引擎时请遵守各自许可证。
