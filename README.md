<div align="center">

# 🐱 猪咪桌宠 · Animated Desktop Pet

**一款基于 Swift / AppKit / AVFoundation 打造的原生 macOS 自由悬浮动画桌宠**

主演：**猪咪（Zhumi）**——一只冷银灰蓝金渐层英短小猫 ✨

[![macOS](https://img.shields.io/badge/macOS-14.0%2B-000000?logo=apple&logoColor=white)](https://github.com/yichuanwang/animated-desktop-pet/releases)
[![Architecture](https://img.shields.io/badge/Arch-Apple%20Silicon%20%26%20Intel-blue)](#安装与下载)
[![Swift](https://img.shields.io/badge/Swift-AppKit%20%7C%20AVFoundation-F05138?logo=swift&logoColor=white)](#从源码构建与打包)
[![Release](https://img.shields.io/badge/Release-v1.2.0-brightgreen)](https://github.com/yichuanwang/animated-desktop-pet/releases/tag/v1.2.0)

<br />

<table>
  <tr>
    <td align="center" width="25%">
      <img src="Sources/ZhumiPet/Resources/Sprites/default/idle.png" width="160" alt="歪头待机" />
      <br /><sub>歪头待机</sub>
    </td>
    <td align="center" width="25%">
      <img src="Sources/ZhumiPet/Resources/Sprites/default/walk2.png" width="160" alt="优雅猫步" />
      <br /><sub>优雅猫步</sub>
    </td>
    <td align="center" width="25%">
      <img src="Sources/ZhumiPet/Resources/Sprites/default/perch.png" width="160" alt="趴窗顶栏" />
      <br /><sub>趴窗顶栏</sub>
    </td>
    <td align="center" width="25%">
      <img src="Sources/ZhumiPet/Resources/Sprites/pigHat/idle.png" width="160" alt="粉色小猪头套" />
      <br /><sub>粉色小猪头套</sub>
    </td>
  </tr>
</table>

</div>

---

## ✨ 核心亮点

- **🎬 电影级透明背景视频引擎（HEVC with Alpha · 全量 34 段零白边零出画）**
  - 内置 **34 条透明背景 `.mov` 动画**：涵盖 **17 个主动作**（待机、走猫步、狂奔跑酷、撞墙 180° 转身、高墙头朝下抓爬、三档高度感知猫科落地 `land_soft/land/land_high` + 高墙陡俯冲前爪着地 `land_dive`、趴窗顶栏、拎起扑腾、翻肚皮踩奶、蜷团睡 + 侧躺横睡、抬爪洗脸 + 佛系大爷坐舔后脚 + 抬腿清理屁股、刷平板看金鱼）与 **17 条无缝姿态过渡桥**。
  - **Apple Neural Engine 补帧与 120Hz 整除帧率**：全部 34 段动画统一采用精确 `60.00fps`（运动/跃落）或 `30.00fps`（静息），零 VFR 抖动；内置**纯白背景色去污染解混（de-halo）**与底部阴影剥离，暗色窗口下无白边、无影棚灰影粘连；扩大透明渲染画布并全量校准头身尺寸，任何模式与过渡均无出画裁切与体型缩放。
  - **真实牛顿抛物线与猫科下墙生物力学**：移除空中水平黏滞阻力，采用 Velocity-Verlet 抛物线物理；甩向屏幕左右边缘时猪咪会抓壁头朝下快速攀爬，在离地高处后爪锚墙、脊柱与双前腿陡峭拉长下探并俯冲跃下（`wall_climb → wall_climb_to_fall → fall_dive → land_dive`），实现前爪先着地屈肘缓冲、后腿顺势摆落的真实猫科落地动作。
  - **Root-Motion 物理贴地防漂移**：提取真实爪垫触地速度曲线内嵌至 `.mov` 元数据，与 `AVPlayer` 实时帧时钟锁相，配合 `120Hz CADisplayLink` 硬件垂直同步与双轨 A/B 预解码切换，走路奔跑绝不滑冰漂移。

- **🐾 符合真实猫科生物学的轻量陪伴**
  - **自然猫科生物节律**：内置精力稳态与晨昏性（Crepuscular）节律，全天约 **68%** 时间安静打盹（单次 1.5–3.5 分钟，早晚略精神、午后与深夜更嗜睡），醒来后自然串联发呆、多种理毛、翻肚皮、刷平板、巡逻与偶发跑酷（且清理屁股后有概率直接一歪身倒头侧睡）。
  - **清爽交互与可选鼠标穿透**：默认关闭鼠标穿透，随时可直接左键拎起、单击喵叫、摸头与右键精简菜单；需要办公防遮挡时可在菜单勾选「鼠标穿透」（靠近自动半透明穿透，按住 `⌥ Option` 仍可随时拎起与右键），睡觉前也会自动溜达到屏幕角落猫窝。
  - **窗口顶栏漫步与真实互动**：通过 `CGWindowListCopyWindowInfo` 后台感知前台应用窗口顶栏；支持真实猪咪喵叫（`meow.m4a`）、摸头挠下巴、拎起扑腾、经典原毛/粉色小猪头套双皮肤以及三档体型适配。

- **⌨️ 零权限全局唤出 / 隐藏快捷键**
  - 基于 macOS 原生 Carbon `RegisterEventHotKey`，**无需开启辅助功能或输入监控权限**，在任意应用和全屏窗口下均可一键触发。
  - 默认快捷键 **`⌥⌘Z`**，内置原生浮动快捷键录制面板，支持自定义任意组合键（或 `F1–F12`）、一键恢复默认或清除。
  - **隐藏时近乎零占用**：藏起猪咪后自动淡出并彻底停止 60fps 驱动定时器与视频解码，菜单栏小猫图标同步微暗提示状态。

---

## 📦 安装与下载

前往本仓库的 [**GitHub Releases**](https://github.com/yichuanwang/animated-desktop-pet/releases) 页面下载最新预编译安装包（**Universal 通用架构，同时原生支持 Apple Silicon 与 Intel Mac**，需 macOS 14.0+）：

- **推荐安装方式（`.dmg`）**：下载 `ZhumiPet-v1.2.0-macOS-universal.dmg`，双击挂载后将 **`ZhumiPet.app`** 拖入 **`Applications`** 文件夹即可。
- **免安装方式（`.zip`）**：下载 `ZhumiPet-v1.2.0-macOS-universal.zip`，解压后双击运行 **`ZhumiPet.app`**。

> **首次在新 Mac 上打开提示**  
> 本应用目前使用本地 ad-hoc 签名（未经过 Apple Developer 付费公证）。首次双击若被 macOS 拦截，请**右键点击 `ZhumiPet.app` → 选择「打开」**，或在 **系统设置 → 隐私与安全性** 底部点击 **「仍要打开」** 即可正常使用。

---

## 🎮 操作与快捷键

### 鼠标互动

| 操作 | 效果 |
| --- | --- |
| **单击猪咪** | 播放真实猪咪猫叫、冒出小爱心与「喵~」气泡（打盹时会优雅伸懒腰醒来） |
| **鼠标轻滑头部 / 下巴** | 触发摸头 / 挠下巴陪伴互动 |
| **左键按住拖拽** | 拎起猪咪悬空扑腾，带钟摆惯性；松手后按真实牛顿抛物线落地，甩向屏幕边缘还会抓墙攀爬并在高处拉长身体陡峭俯冲跃下 |
| **右键猪咪 / 点击顶部菜单栏小猫图标** | 打开精简动作与设置菜单 |
| **开启「鼠标穿透」后按住 `⌥ Option`** | 默认关闭穿透（直接点击/拖拽/右键）；开启「鼠标穿透」后鼠标靠近即半透明穿透，按住 `⌥ Option` 可临时解锁拎起与右键 |

### 全局与菜单快捷键

| 快捷键 | 功能 | 说明 |
| --- | --- | --- |
| **`⌥⌘Z`**（可自定义） | 唤出 / 隐藏猪咪 | **系统级全局生效**，在菜单中点击「⌨️ 设置唤出/隐藏快捷键…」即可随时改键 |
| `⌘T` | 喵一声 | 播放真实猪咪猫叫 |
| `⌘P` | 趴窗口 | 自动寻找并跳上前台窗口边缘 |
| `⌘W` / `⌘R` | 散步 / 跑酷 | 含起步、变速、刹停平滑过渡 |
| `⌘S` / `⌘G` / `⌘B` / `⌘I` | 打盹 / 理毛 / 翻肚皮 / 刷平板 | 触发对应动作（打盹含蜷团/侧睡，理毛含洗脸/舔脚/清理屁股） |
| `⌘H` | 戴上 / 摘下粉色小猪头套 | 实时切换双皮肤 |
| `⌘C` | 呼唤到屏幕中央 | 猪咪从屏幕上方落回视野中央 |
| `⌘Q` | 退出猪咪 | 干净停止并退出应用 |

---

## 🏗️ 架构与动画扩展

### 姿态中枢路由（`O(N)` 可扩展过渡）

为了在后续继续增加新动作时不需要两两补齐 `O(N²)` 条过渡动画，`PetEngine` 将动作归纳到 5 个核心 `PostureHub`（`seated`、`locomotion`、`lying`、`perched`、`airborne`），由 `idle` 作为中心枢纽自动串联多段过渡：

```mermaid
flowchart LR
    sleep["😴 sleep"] <-->|"sleep_to_idle / idle_to_sleep"| idle(("🐱 idle 中枢"))
    belly["🐾 belly"] <-->|"belly_to_idle / idle_to_belly"| idle
    idle <-->|"idle_to_walk / walk_to_idle"| walk["🐾 walk"]
    walk <-->|"walk_to_run / run_to_walk"| run["💨 run"]
    idle -.->|"同姿态直切"| groom["🛁 groom"]
    air["🖐️ drag / fall"] -->|"land.mov"| idle
```

### 添加新的透明视频动作

`ClipStore` 采用**约定优于配置（Convention over Configuration）**自动扫描 `Sources/ZhumiPet/Resources/Clips/<skin>/` 以及运行期覆盖目录 `~/Library/Application Support/ZhumiPet/Clips/<skin>/` 下的所有 `.mov` 文件：

- 主动作命名：`<mode>.mov`（如 `idle.mov`、`walk.mov`、`run.mov`）
- 过渡桥命名：`<from>_to_<to>.mov`（如 `idle_to_walk.mov`、`run_to_walk.mov`）

使用内置脚本即可将任意纯白底视频（例如 Google Flow / Veo / Omni 生成的视频）转为零抖动透明 `.mov`：

```bash
swift Scripts/video_to_alpha.swift \
  ~/Downloads/input.mp4 \
  Sources/ZhumiPet/Resources/Clips/default/idle.mov \
  0 8.0 24 --exact-canvas
```

详细的棚拍参考图使用方式与英文 Prompt 模板请参阅 [VIDEO_GUIDE.md](VIDEO_GUIDE.md)。

---

## 🛠️ 从源码构建与打包

### 环境要求
- macOS 14.0+
- Swift 5.9+ / Xcode Command Line Tools（无需完整 Xcode IDE，终端可执行 `swift build` 即可）

### 构建命令

```bash
# 1. 本地快速构建并启动（仅编译当前本机架构，约 4 秒）
./Scripts/build_app.sh
open Build/ZhumiPet.app

# 2. 构建 Universal 通用架构包（arm64 + x86_64）
./Scripts/build_app.sh --universal --version 1.2.0

# 3. 一键打包可发布的 DMG、ZIP 及 SHA256 校验文件（输出至 Build/Release/）
./Scripts/package_release.sh 1.2.0
```

---

## 📁 项目结构

```text
├── Package.swift                      # SwiftPM 包清单（链接 Carbon 等原生框架）
├── Scripts/
│   ├── build_app.sh                   # 编译二进制、生成 AppIcon.icns 并组装 Build/ZhumiPet.app
│   ├── package_release.sh             # 一键打包 Universal .dmg / .zip 与 SHA256SUMS.txt
│   ├── ane_repair_60fps.swift         # Apple Neural Engine 补帧、躯干稳像与 60fps Root-Motion 管线
│   ├── video_to_alpha.swift           # 白底视频 -> 零抖动 HEVC-with-Alpha 透明 .mov 转码器
│   ├── process_sprites.swift          # 多帧 PNG 精灵图去底与锚点对齐管线
│   └── process_action_loops.swift     # 动作循环帧处理工具
├── Sources/ZhumiPet/
│   ├── main.swift                     # 应用入口
│   ├── AppDelegate.swift              # 顶部菜单栏图标、右键/状态栏菜单与偏好持久化
│   ├── HotKeyManager.swift            # Carbon 全局快捷键管理与原生浮动录制面板
│   ├── PetEngine.swift                # 物理运动、AI 行为调度与 PostureHub 过渡状态机
│   ├── PetPanel.swift                 # 透明无边框悬浮 NSPanel 与双轨 A/B 视频渲染层
│   ├── ClipStore.swift                # 透明视频自动发现、时长缓存与 Alpha 像素点击检测
│   ├── SpriteStore.swift              # 多皮肤精灵图缓存与像素命中检测
│   ├── SurfaceTracker.swift           # 屏幕底部与前台应用窗口顶栏边界追踪
│   ├── SoundPlayer.swift              # 真实猫叫音频播放与防抖冷却控制
│   └── Resources/
│       ├── Clips/default/             # 34 条内置透明背景 .mov 动画（零白边/零出画 + 60fps/30fps + Root-Motion）
│       ├── Sprites/{default,pigHat}/  # 双皮肤共 75 张对齐透明 PNG 精灵图（含 fall_dive.png）
│       └── Sounds/meow.m4a            # 猪咪真实猫叫音频
├── VideoUploadRefs/                   # 16:9 纯白棚拍关键帧参考图（用于扩展新动画）
└── VIDEO_GUIDE.md                     # 透明视频生成与转码接入指南
```
