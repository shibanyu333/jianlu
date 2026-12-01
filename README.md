<p align="center">
  <img src="docs/images/hero.jpg" alt="简录 JianLu" width="820">
</p>

<h1 align="center">简录 JianLu</h1>

<p align="center">
  适用于 macOS 和 Windows 的录屏与截图工具 · A screen recorder and screenshot tool for macOS and Windows
</p>

<p align="center">
  <img src="https://img.shields.io/badge/macOS-15%2B-000000?logo=apple&logoColor=white" alt="macOS 15+">
  <img src="https://img.shields.io/badge/Swift-6.0-F05138?logo=swift&logoColor=white" alt="Swift 6.0">
  <img src="https://img.shields.io/badge/UI-SwiftUI-0071e3" alt="SwiftUI">
  <img src="https://img.shields.io/badge/中文%20%2F%20English-双语-34c759" alt="Bilingual">
</p>

---

## 这是什么 · What it is

简录把「录屏 → 标注 → 缩放重点 → 剪辑 → 导出」串成一条流程，核心约束只有一条：**录制时看到的画面，就是导出成片里的画面**。

JianLu turns *record → annotate → zoom → trim → export* into one flow, built around a single rule:
**what you see while recording is exactly what the exported video shows.**

## Windows 便携版 · Windows portable

在 Windows 10/11 x64 上双击 `JianLu-Windows-x64.exe`。便携版使用已安装的新版 Microsoft Edge 打开独立窗口。界面资源内嵌在程序中，视频和截图在本机处理。关闭全部简录窗口后，本机服务会在约一分钟后退出。

- **录屏**：选择「屏幕或窗口」，按需勾选麦克风、共享音频或摄像头，再点「打开录制预览」。在 Edge 选择器中指定采集来源。共享音频取决于来源及选择器中的授权。也可以选「仅摄像头」录制出镜视频。
- **取景与标注**：在预览中框选录制区域，或使用画笔、高亮、箭头、图形、文字和马赛克。点击放大工具可切换局部 2× 放大。标注和缩放在简录的预览窗口操作，预览合成的画面即为录制画面。捕获整屏时可将简录移到另一显示器，避免录入自身。
- **截图**：点击「截取静止画面」，确认来源后首帧即定格。可框选、标注并保存 PNG。
- **导出**：结束录制后可回放、保存原片，或输入起点和终点导出连续选段。选段按播放速度生成。视频优先使用 MP4，编码器不支持时使用 WebM。录制结果暂存在内存中，请在关闭窗口或录下一段前保存。
- **开机自启动**：解压到固定文件夹后，在「启动设置」中勾选「开机时自动启动简录」。登录当前 Windows 账户后就会打开简录；取消勾选即可移除启动项。移动程序后请在新位置重新勾选。
- **平台范围**：Windows 版目前提供中文界面、可调位置和大小的摄像头叠加框，以及连续选段导出。下文功能表和快捷键表描述 macOS 版；全局快捷键、虚拟背景、美颜和多段时间线当前仅在 macOS 版提供。

开发者可安装 Go 1.22 或以上版本，在项目根目录运行 `powershell -NoProfile -File .\windows\build.ps1`。输出为 `dist\JianLu-Windows-x64.exe`。也可从 Linux 或 macOS 交叉构建：

```sh
mkdir -p dist
(cd windows && CGO_ENABLED=0 GOOS=windows GOARCH=amd64 go build -trimpath -ldflags="-s -w -H=windowsgui" -o ../dist/JianLu-Windows-x64.exe .)
```

## macOS 主要功能 · macOS features

| | 中文 | English |
|---|---|---|
| 🎥 | 区域/全屏录制，Retina 分辨率 | Region or full-screen capture at native Retina resolution |
| 🙋 | 摄像头模式：不录屏，只录真人出镜和声音；摄像头、麦克风当场可选，电平实时可见 | Camera mode: no screen, just you and your voice — pick the camera and microphone right there, with a live level meter |
| 🔍 | 单击鼠标中键放大光标区域，按键可配置 | Middle-click to magnify the cursor area; button is configurable |
| 🎚️ | 自选摄像头与麦克风，选录屏区域时可查看麦克风输入电平 | Choose your camera and microphone and check the input level in the screen area picker |
| 👤 | 录屏默认关闭人像，可手动开启摄像头头像框：圆形/椭圆/方形/圆角，可拖动缩放 | Screen recording starts with the camera off by default. Optional camera bubble: circle, oval, square or rounded — drag and resize |
| 🖼️ | 虚拟背景：内置场景 + 自定义图片 | Virtual backgrounds: built-in scenes plus your own image |
| ✨ | 美颜分三档：磨皮 / 美白 / 瘦脸 | Retouch split into smoothing, whitening and face slimming |
| ✏️ | 录制中实时标注：画笔、高亮、直线、箭头、方框、圆框 | Live annotation while recording |
| 📸 | 截图**按下即定格**，在静止画面上从容框选 | Screenshots freeze the screen on keypress, then you select at leisure |
| 🎨 | 截图编辑器：标注、文字、马赛克 | Screenshot editor with annotation, text and mosaic |
| ✂️ | 按播放头分割，点片段跳到起点，⌘Z 撤销、⇧⌘Z 重做，直接预览成片 | Split at the playhead, jump to a clip, undo (⌘Z) or redo (⇧⌘Z), and preview before export |
| 🌏 | 中英双语，即时切换 | Chinese and English, switchable instantly |
| 🚀 | 可选开机自启动 | Optional launch at login |

<p align="center">
  <img src="docs/images/feature-zoom.jpg" alt="Zoom" width="720">
</p>

## 所见即所得是怎么做到的 · How WYSIWYG is enforced

实时预览和导出成片是两套渲染实现（SwiftUI overlay vs. `AVVideoCompositing`），最容易分叉。项目用三条约束把它们钉死：

The live overlay and the export compositor are two independent renderers, which is exactly where drift creeps in. Three rules keep them in sync:

- **共享几何** — 头像框走 `NormalizedRect.cameraBubbleRect(in:shape:)`，缩放走 `ExportZoomTimeline.transform`，实时端由同一份变换推导。
- **共享样式** — 颜色、笔宽、箭头长度、圆角统一在 `AnnotationStyle`；导出按 `strokeScale` 把「点」换算成像素。
- **可执行的断言** — `JianLuBundleChecks` 用源码约定断言锁死图层顺序和布局写法，`JianLuCoreChecks` 端到端跑导出管线并逐像素校验。

## 快速开始 · Getting started

```bash
git clone <this repo>
cd 简录
./script/build_and_run.sh run     # 构建 .app 并启动 / build the .app and launch it
```

首次启动需要在「系统设置 › 隐私与安全性」授予**屏幕录制**（必需）、**摄像头/麦克风**（可选）、**辅助功能与输入监控**（快捷键需要）。macOS 授权后通常要重启 App 才生效。

On first launch, grant **Screen Recording** (required), **Camera / Microphone** (optional) and
**Accessibility / Input Monitoring** (for the shortcuts) in System Settings › Privacy & Security.
macOS usually applies these only after relaunching the app.

## 快捷键 · Shortcuts

| 操作 · Action | 默认 · Default |
|---|---|
| 区域截图 · Region screenshot | `⌃⌥⌘4`（或接管 `⇧⌘4`） |
| 录屏入口 / 停止 · Start / stop recording | `⌃⌥⌘R`（或接管 `⇧⌘5`） |
| 鼠标放大 · Mouse zoom | 单击鼠标中键 · Middle click |
| 按住缩放 · Hold to zoom | `⌃⌥⌘Z` |
| 缩放倍率 · Zoom level | `⌃⌥⌘ = / -` |
| 画笔/高亮/直线/箭头 · Pen / highlight / line / arrow | `⌃⌥⌘ P/H/L/A` |
| 方框/圆框 · Rectangle / ellipse | `⌃⌥⌘ B/O` |
| 撤销/清除 · Undo / clear | `⌃⌥⌘ U/X` |
| 摄像头开关/切换形状 · Toggle camera / shape | `⌃⌥⌘ C/S` |

「替代系统快捷键」模式会接管 `⇧⌘3/4/5` 并阻止 macOS 原生截图，需要辅助功能权限。

## 项目结构 · Project layout

```
Sources/
  JianLuCore/        # 与 UI 无关的模型、导出管线、几何与本地化
    Models/          #   RecordingProject, Timeline, ZoomLensGeometry …
    Export/          #   CameraShapeVideoCompositor, ExportZoomTimeline, CameraFrameProcessor …
    Support/         #   Localization
  JianLu/            # SwiftUI 应用
    App/             #   AppState — 所有意图的汇合点
    Services/        #   屏幕/摄像头/麦克风采集、热键、叠层窗口
    Views/           #   主界面、设置、录制叠层、截图编辑器
Tests/
  JianLuCoreChecks/  # 端到端：真的跑导出管线并逐像素断言
  JianLuBundleChecks/# 源码约定断言（图层顺序、布局写法、Info.plist）
script/build_and_run.sh
```

## 开发 · Development

```bash
swift build                     # 编译 / build
swift run JianLuCoreChecks      # 核心与导出管线检查 / core + export pipeline checks
swift run JianLuBundleChecks    # 约定与打包检查 / convention + bundle checks
./script/build_and_run.sh run   # 打包成 .app 并运行 / stage the .app and run
```

改动渲染相关代码时，**必须同时改实时端和导出端**，或收敛到已抽出的单一事实来源；两套检查会在约定被破坏时失败。

When touching anything that renders, change both the live and the export path — or route it
through the shared source of truth. The two check suites fail loudly when a convention breaks.

## 许可 · License

MIT
