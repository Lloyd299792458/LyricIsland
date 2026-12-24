# LyricIsland — iPhone 灵动岛歌词、小组件与桌面悬浮窗应用

**LyricIsland** 是一个基于 **SwiftUI + ActivityKit + WidgetKit + AVKit (画中画)** 构建的原生 iOS 17+ 音乐歌词应用，提供三大核心能力：

1. **灵动岛实时歌词 (Dynamic Island & Lock Screen Live Activity)**：播放音乐时，在灵动岛紧凑态、展开态以及锁屏实时活动卡片中同步滚动显示当前歌词与下一句预告。
2. **桌面与锁屏小组件 (WidgetKit)**：支持桌面小号 (`systemSmall`)、中号 (`systemMedium`，含交互式播放/暂停/切句按钮) 及锁屏矩形小组件 (`accessoryRectangular`)。
3. **桌面悬浮窗歌词 (Picture-in-Picture 画中画)**：采用 iOS 原生 `AVSampleBufferDisplayLayer` + `AVPictureInPictureController` 将双行歌词实时渲染为横向宽屏视频帧，在任意 App 上方自由悬浮、拖拽与缩放。

---

## 环境要求

- **macOS** + **Xcode 15.2 或更高版本**
- **iPhone 真机**（iOS 17.0+，体验灵动岛需 iPhone 14 Pro / 15 / 16 系列及以上；模拟器同样可预览灵动岛与小组件，但画中画悬浮窗与 Apple Music 监听建议在真机测试）
- Apple ID（免费个人账号即可真机签名运行 7 天；付费开发者账号可长期签名）

---

## 快速构建项目（两种方式任选其一）

### 方式 A：使用 XcodeGen 一键生成 `.xcodeproj`（推荐）

如果你已安装 Homebrew，在终端进入本项目目录运行：

```bash
brew install xcodegen
xcodegen generate
open LyricIsland.xcodeproj
```

### 方式 B：在 Xcode 中手动创建工程

1. 打开 Xcode → **File → New → Project...** → 选择 **iOS → App**，命名为 `LyricIsland`，Interface 选择 **SwiftUI**，Language 选择 **Swift**，Minimum Deployments 设为 **iOS 17.0**。
2. 添加小组件扩展：**File → New → Target...** → 选择 **Widget Extension**，命名为 `LyricIslandWidget`，勾选 **Include Live Activity**。
3. 将本项目中的目录分别拖入 Xcode：
   - `Shared/` 下的全部 `.swift` 文件：在右侧 **Target Membership** 中同时勾选 `LyricIsland` 和 `LyricIslandWidget`。
   - `LyricIslandApp/` 下的全部 `.swift` 文件：仅勾选 `LyricIsland`。
   - `LyricIslandWidget/` 下的全部 `.swift` 文件：仅勾选 `LyricIslandWidget`。
4. 配置 **Signing & Capabilities**（两个 Target 都要配）：
   - 选择你的 **Team**（Apple ID）并修改唯一的 **Bundle Identifier**（例如 `com.yourname.LyricIsland` 与 `com.yourname.LyricIsland.Widget`）。
   - 两个 Target 均点击 **+ Capability** 添加 **App Groups**，并勾选同一个 Group ID（例如 `group.com.yourname.lyricisland`）。
   - **重要**：同步修改 `Shared/SharedLyricStore.swift` 中的 `appGroupID` 常量，使其与你的 App Group ID 一致。
   - 在主 App Target (`LyricIsland`) 中点击 **+ Capability** 添加 **Background Modes**，勾选 **Audio, AirPlay, and Picture in Picture**。
5. 检查 `Info.plist`：
   - 主 App 需包含 `NSSupportsLiveActivities = YES`（Supports Live Activities）、`NSAppleMusicUsageDescription`（读取 Apple Music 当前播放曲目）。

---

## 使用说明与 iOS 系统限制说明

### 1. 两种音乐歌词模式
- **内置演示 / 本地 LRC 模式**：无需任何外部音乐软件即可直接点击播放，支持点击右上角「导入 LRC」从「文件」App 导入任意 `.lrc` 歌词文件，立即测试灵动岛、小组件与悬浮窗效果。
- **Apple Music 系统联动模式**：切换至「Apple Music」模式并授予媒体库权限后，App 会通过 `MPMusicPlayerController.systemMusicPlayer` 实时读取 Apple Music 当前播放的曲目、歌手与精确播放时间戳，并自动通过公开歌词库（LRCLIB）或本地已导入的 LRC 匹配歌词。
- *说明*：受 iOS 沙盒隐私限制，第三方 App 无法直接读取 Spotify / 网易云 / QQ 音乐的私有播放进度；若需配合这些播放器使用，可使用本 App 的「手动/自动时间轴」或导入 LRC 后同步播放。

### 2. 后台持续刷新灵动岛与悬浮窗
- App 内置 `BackgroundAudioKeeper`（纯内存生成的极低音量静音循环音频，无需额外音频文件）并配置了 `.mixWithOthers`，切回桌面或其他 App 时不会打断你的音乐播放，同时让歌词计时器保持活跃以实时更新灵动岛和画中画悬浮窗。

### 3. 开启悬浮窗（画中画）
- 点击主界面的 **「开启悬浮窗」** 按钮，即可弹出横向宽屏歌词悬浮窗；返回桌面后会自动保持在所有 App 顶层，可双指缩放或拖动到屏幕边缘隐藏。
