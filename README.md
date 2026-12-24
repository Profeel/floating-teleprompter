# FloatingTeleprompter（macOS 原生语音跟随悬浮提词器）

一个极轻量、零第三方依赖、纯原生 macOS Swift（AppKit + WKWebView + Speech）编写的**置顶悬浮提词器**，专为短视频口播、课程录制、直播与视频会议打造。

默认停靠在屏幕顶部正中（摄像头正下方），让你的眼神自然直视镜头；支持**本地实时语音识别自动跟随滚动**与**录屏隐身**。

---

## 核心特性

- **🎙 本地实时语音跟随（说哪滚哪）**
  - 调用 macOS 原生 `Speech.framework`（Apple Silicon 自动启用端侧离线识别，零 API Key、零云端延迟）。
  - 专为中英混读口播优化的**纯汉字模糊匹配通道 + 双层防掉队追回 + 3.5 秒自动恢复看门狗**，即使稿件夹杂英文品牌/技术词也不会卡死。
  - 已念文字自动柔灰、当前句亮黄高亮并平滑吸附至视线引导带；**单击任意文字即可秒跳重录**。
- **👁 录屏 / 会议隐身模式**
  - 一键切换原生 `NSWindow.sharingType = .none`：你肉眼清晰可见，但系统录屏、OBS、Zoom / 腾讯会议共享画面里自动隐身。
- **🎛 1 格精细调速 + 双行回看留白**
  - 黄色视线带位于视口居中偏上（`44%`），上方稳定保留约 2 行清晰可回看文字，语速快也不会“翻过去就看不见”。
  - 速度支持 `10–120` 单格精确步进（`− / +` 按钮、`↑ / ↓` 每次 ±1、`Shift + ↑/↓` ±5），并自动记忆你的字号与速度。
- **✨ 粘贴即自动短句断行**
  - 内置编辑器原生支持 `⌘V / ⌘C / ⌘A / ⌘Z` 与一键「📋 粘贴剪贴板」，长段落自动按标点与 ~15 字舒适行宽断行（不截断英文单词、不留孤字尾巴）。
- **📹 多设备录音 / 录像与 4K 摄像头设置**
  - 内置纯录音（48kHz WAV）与摄像头录像（H.264 MOV），支持一键导出 MP4 / MOV / M4A / WAV / MP3，默认保存至 `~/Downloads`。
  - 支持勾选切换不同摄像头（内置、USB 外接如 Osmo Pocket 3、iPhone 连续互通相机）与音频输入设备，支持热插拔自动刷新；音频设备同时作用于纯录音、录像与语音跟随。
  - 支持按摄像头动态读取分辨率与帧率（横屏最高支持 4K `3840×2160`、支持横竖屏一键切换与预览镜像），并支持一键打开苹果原生视频效果面板（背景替换、人像、摄影室灯光）。
- **📄 SRT 时间轨提词与录制**
  - 支持导入 `.srt` 字幕文件按时间轨高亮提词与同步录制，并支持一键去除时间戳转为普通提词稿。
- **🪟 真正置顶悬浮、极简零负担**
  - 跨所有桌面（Spaces）与全屏窗口置顶悬浮；可拖动顶部条自由移动、拖动四边/四角自由缩放；支持透明度调节与物理提词器水平镜像；单文件编译，体积不到 200 KB。

---

## 快速安装

### 方式一：直接下载 Release（推荐，macOS 13+ Apple Silicon）
1. 前往 [Releases](https://github.com/Profeel/floating-teleprompter/releases) 下载最新的 `FloatingTeleprompter-v1.0.0-macOS-arm64.zip`。
2. 解压后将 `FloatingTeleprompter.app` 拖入「应用程序」文件夹双击打开。
3. *首次打开提示未签名应用时*：在终端执行一次 `xattr -cr /Applications/FloatingTeleprompter.app`，或右键 →「打开」。

### 方式二：源码 3 秒本地编译（支持 Apple Silicon & Intel）
只需安装 macOS 自带 Xcode Command Line Tools（`xcode-select --install`），无需任何 Node / Python / Homebrew 依赖：

```bash
git clone https://github.com/Profeel/floating-teleprompter.git
cd floating-teleprompter
bash build.sh
open dist/FloatingTeleprompter.app
```

打包 Release 压缩包：
```bash
bash build.sh --release
```

---

## 快捷键一览

| 操作 | 快捷键 / 交互 | 说明 |
|---|---|---|
| 开始 / 停止录制 | **`T`** | 开始 / 停止录音或录像（带 3-2-1 倒计时） |
| 开启 / 停止语音跟随 | **`V`** | 实时语音识别自动滚词（首次会请求麦克风与语音识别权限） |
| 匀速滚动 / 暂停 | **`Space`** | 在顶部启动时自动 3-2-1 倒计时 |
| 速度 ±1 格微调 | **`↑` / `↓`** 或 `− / +` 按钮 | `Shift + ↑/↓` 每次 ±5 格 |
| 字号调整 | **`+` / `-`** | 20px – 64px，自动记忆 |
| 回到顶部 | **`R`** | 重置滚动位置与语音进度光标 |
| 指定位置重录 | **单击提词区任意文字** | 立即跳转定位到该句 |
| 移动 / 缩放窗口 | 拖动顶部空白条 / 拖动窗口边缘 | 跨桌面与全屏常驻置顶 |

---

## 隐私与数据存储

- 口播稿件仅保存在本机：`~/Library/Application Support/FloatingTeleprompter/script.txt`。
- 语音识别优先调用 macOS 端侧本地识别（`requiresOnDeviceRecognition`），无任何第三方服务器上传或埋点。

## License

[MIT](./LICENSE)
