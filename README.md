<div align="center">

# 🐾 PawMate · 萌爪桌宠

**一款基于 Swift / AppKit / AVFoundation 打造的原生 macOS 多物种悬浮动画桌宠**

内置 **🐱 猪咪（英短小猫）**、**🐷 猪咪小猪帽** 与 **🐶 贝果（刚毛猎狐梗）**，支持零代码热加载任意新猫/狗桌宠、局域网/Tailscale 跨机串门与 Dock 栏迈上/跳下动画 ✨

[![macOS](https://img.shields.io/badge/macOS-14.0%2B-000000?logo=apple&logoColor=white)](https://github.com/yichuanwang/animated-desktop-pet/releases)
[![Architecture](https://img.shields.io/badge/Arch-Apple%20Silicon%20%26%20Intel-blue)](#安装与下载)
[![Swift](https://img.shields.io/badge/Swift-AppKit%20%7C%20AVFoundation-F05138?logo=swift&logoColor=white)](#从源码构建与打包)
[![Release](https://img.shields.io/badge/Release-v1.4.0-brightgreen)](https://github.com/yichuanwang/animated-desktop-pet/releases/tag/v1.4.0)

<br />

<table>
  <tr>
    <td align="center" width="25%">
      <img src="Sources/PawMate/Resources/Pets/bagel/Sprites/idle.png" width="160" alt="贝果 · 刚毛猎狐梗" />
      <br /><sub>🐶 贝果（刚毛猎狐梗）</sub>
    </td>
    <td align="center" width="25%">
      <img src="Sources/PawMate/Resources/Pets/bagel/Sprites/run.png" width="160" alt="贝果撒欢跑" />
      <br /><sub>💨 双悬空疾跑撒欢</sub>
    </td>
    <td align="center" width="25%">
      <img src="Sources/PawMate/Resources/Pets/zhumi/Sprites/idle.png" width="160" alt="猪咪 · 英短小猫" />
      <br /><sub>🐱 猪咪（英短小猫）</sub>
    </td>
    <td align="center" width="25%">
      <img src="Sources/PawMate/Resources/Pets/zhumi-pighat/Sprites/idle.png" width="160" alt="猪咪小猪帽" />
      <br /><sub>🐷 猪咪小猪帽</sub>
    </td>
  </tr>
</table>

</div>

---

## ✨ 核心亮点

- **🎬 电影级透明背景视频引擎（HEVC with Alpha · 内置 3 套宠物共 65 段透明动画）**
  - **多物种差异化动作库**：
    - **🐶 贝果（刚毛猎狐梗，20 段动画 + 真实「嗷呜~」原声）**：待机、3 步连续轻快小跑、双悬空疾跑撒欢 + 真实 3D 180° 急停折返（`run_turn`）与 360° 原地打转假动作（`zoomie_spin`）、全套 Hub-and-Spoke 姿态过渡桥（`idle↔walk`、`walk↔run`、`idle↔sleep`）、吐舌摇尾、坐下握手、邀请玩耍、仰天嗷呜、被摸头、啃大肉骨头，以及 Dock 栏迈上/跳下（`step_up` / `step_down`）。
    - **🐱 猪咪（英短小猫，42 段动画 + 真实猫叫）**：待机、优雅猫步、狂奔跑酷、撞墙转身、高墙抓爬与俯冲落地、自主上/下任意可见应用窗口顶栏、趴窗顶栏、拎起扑腾、翻肚皮踩奶、蜷团睡/侧躺睡、多种理毛、刷平板扑屏幕小老鼠、摸头蹭蹭、吃小鱼干、Dock 栏迈上/跳下（`step_up` / `step_down`）及全套无缝过渡桥。
    - **🐷 猪咪小猪帽**：经典粉色小猪头套造型。
  - **ANE 60fps 补帧与首尾帧对齐**：基于 Apple Neural Engine 掉帧修复、恒定节拍速度均衡、姿势锁定首尾静止帧裁切与 Root-Motion 物理贴地曲线，消除突然慢放/快放与滑冰漂移，配合 `120Hz CADisplayLink` 垂直同步与双轨 A/B 预解码无缝切换。

- **🏠 局域网 / Tailscale 跨机串门 + 自动同步宠物包（v2 协议）**
  - **完整版（`PawMate.app`）**：天然支持双向串门，既可手动或自主走出屏幕边缘去好友电脑做客，也能同时接待最多 2 只来访宠物，摸头/喂零食/送回家实时回传互动提示。
  - **串门版（`PawMateGuest.app`）**：纯接待模式，不在对方桌面常驻本机桌宠，仅等待朋友宠物来做客。
  - **局域网零配置 + Tailscale 三层直连**：同一 Wi-Fi 通过 Bonjour 自动发现；跨网段支持直接填写 Tailscale IP（`100.x.y.z`）或 MagicDNS（`*.ts.net`，默认端口 `24865`）。
  - **首次来访自动同步宠物包**：以后自己用照片/视频生成的新宠物跨机串门时，若对方尚未安装该宠物包，自动复用串门 TCP 连接以 32 KB 分片流式同步并隔离缓存至 `~/Library/Application Support/PawMate/VisitorCache/`（不污染对方自己的「切换宠物」列表），再次来访指纹命中 0 字节秒进。

- **🖥️ macOS Dock 栏显隐自适应 + 多显示器单屏锁定**
  - **Dock 栏真实 `step_up` / `step_down` 联动**：Dock 栏显示时自动稳稳站在 Dock 上方不遮挡图标，按 `⌥⌘D` 切换 Dock 显隐或调整高度时，宠物会播放真实 60fps 蹲身跃上/探爪跳下动画，垂直位移与抬爪落爪严格同步。
  - **多显示器单屏锁定**：严格绑定 `activeDisplayID`，自主活动不乱跨屏；支持手动拎起拖拽跨屏或拖拽所趴窗口跟随换屏。
  - **零权限全局快捷键 & 像素级鼠标穿透**：默认关闭穿透（直接点击/拖拽/右键），像素级透明区天然穿透底层窗口；菜单可按需开启「鼠标穿透」（按住 `⌥ Option` 临时解锁互动）；默认全局快捷键 **`⌥⌘Z`**（支持自定义录制，无需辅助功能权限），隐藏后近乎零资源占用。

- **🧬 标准 PetPack v2 架构 & Google Flow 一键自制新宠物**
  - 提供完整的照片/视频转宠物包生成流水线 [`Scripts/generate_petpack/`](Scripts/generate_petpack/README.md)，默认使用 Google Flow 个人额度（零 API Key 门槛）+ 本机 ANE 抠图/校准/Schema 校验，内置 `cat` 与 `dog` 物种模板，详见 [docs/PET_PACK_SPEC.md](docs/PET_PACK_SPEC.md)。

---

## 📦 安装与下载

前往本仓库的 [**GitHub Releases**](https://github.com/yichuanwang/animated-desktop-pet/releases) 页面下载预编译安装包（**Universal 通用架构，原生支持 Apple Silicon 与 Intel Mac**，需 macOS 14.0+）：

- **完整版（推荐）**：下载 `PawMate-v1.4.0-macOS-universal.dmg`（或 `.zip`），将 **`PawMate.app`** 拖入 **`Applications`** 文件夹即可。
- **串门版（给只想接待你宠物串门的朋友）**：下载 `PawMateGuest-v1.4.0-macOS-universal.dmg`，拖入 **`Applications`** 后打开，点击右上角爪印图标复制地址即可接待。

> **首次在新 Mac 上打开提示**  
> 本应用使用本地 ad-hoc 签名（未经过 Apple Developer 付费公证）。首次双击若被 macOS 拦截，请**右键点击 `PawMate.app` → 选择「打开」**，或在 **系统设置 → 隐私与安全性** 底部点击 **「仍要打开」** 即可正常使用。

---

## 🎮 操作与快捷键

### 鼠标互动

| 操作 | 效果 |
| --- | --- |
| **单击宠物** | 播放该宠物的真实原声（喵叫 / 嗷呜）与语音气泡（打盹时会醒来） |
| **双击宠物** | 快速切换到下一只宠物 |
| **鼠标轻滑头部 / 下巴** | 触发摸头互动动画 |
| **左键按住拖拽** | 拎起宠物悬空扑腾，支持拖拽到其他显示器；松手后按牛顿抛物线落地 |
| **右键宠物 / 点击顶部菜单栏图标** | 打开当前物种专属动作、喂零食、联机串门与设置菜单 |
| **开启「鼠标穿透」后按住 `⌥ Option`** | 开启穿透后鼠标靠近自动半透明穿透，按住 `⌥ Option` 临时解锁拖拽与右键 |

### 全局与菜单快捷键

| 快捷键 | 功能 | 说明 |
| --- | --- | --- |
| **`⌥⌘Z`**（可自定义） | 唤出 / 隐藏桌宠 | **系统级全局生效**，无需辅助功能权限，菜单内支持自定义改键 |
| `⌥⌘D`（系统快捷键） | 切换 macOS Dock 显隐 | 宠物自动触发 `step_up` / `step_down` 迈上或跳下 Dock |
| `⌘W` / `⌘R` | 散步 / 撒欢跑 | 含起步、3D 折返/打转与减速过渡 |
| `⌘S` | 打盹 | 含躺下与醒来过渡桥 |
| `⌘T` / `⌘H` / `⌘C` / `⌘Q` | 叫一声 / 切换下一只宠物 / 呼唤回屏中 / 退出 | 通用控制快捷键（各物种自定义动作按 `manifest.json` 动态注册） |

---

## 🏗️ 架构与自定义新宠物（PetPack v2）

### 姿态中枢路由（`O(N)` 可扩展过渡）

`PetEngine` 通过 `idle` 中枢自动编排全套 `<from>_to_<to>.mov` 过渡桥，无需两两硬编码：

```mermaid
flowchart LR
    sleep["😴 sleep"] <-->|"sleep_to_idle / idle_to_sleep"| idle(("🐾 idle 中枢"))
    idle <-->|"idle_to_walk / walk_to_idle"| walk["🐾 walk"]
    walk <-->|"walk_to_run / run_to_walk"| run["💨 run"]
    run <-->|"run_turn / zoomie_spin"| run
    idle -.->|"step_up / step_down"| dock["🖥️ Dock 栏"]
    idle -.->|"petted / treat / customActions"| idle
```

### 添加新的猫 / 狗桌宠（无需改 Swift 代码）

- 用户宠物包目录：`~/Library/Application Support/PawMate/Pets/<pack-id>/`
- 内置宠物包目录：`Sources/PawMate/Resources/Pets/<pack-id>/`
- 详细规范与自动化生成流程请参阅：
  - [docs/PET_PACK_SPEC.md](docs/PET_PACK_SPEC.md)
  - [Scripts/generate_petpack/README.md](Scripts/generate_petpack/README.md)

---

## 🛠️ 从源码构建与打包

### 环境要求
- macOS 14.0+（运行 ANE 60fps 补帧脚本需 macOS 15.4+）
- Swift 5.9+ / Xcode Command Line Tools

### 构建命令

```bash
# 1. 本地快速构建并启动（仅编译当前本机架构）
./Scripts/build_app.sh
open Build/PawMate.app

# 2. 构建串门版（Universal）
./Scripts/build_app.sh --universal --guest-only --dmg --version 1.4.0

# 3. 一键打包可发布的完整版 DMG/ZIP、串门版 DMG 及 SHA256（含独立二进制审计与洁净环境冒烟测试，输出至 Build/Release/）
./Scripts/package_release.sh 1.4.0
```

---

## 📁 目录结构

```text
.
├── Package.swift                      # SwiftPM 工程配置（PawMate，无 Bundle.module 依赖）
├── Scripts/
│   ├── build_app.sh                   # 编译二进制、生成爪印图标并组装 PawMate.app / PawMateGuest.app
│   ├── package_release.sh             # 构建 Universal 发布包、二进制审计与洁净 HOME 冒烟测试
│   ├── ane_repair_60fps.swift         # ANE 掉帧修复、60fps 重采样、透明抠图与 Root-Motion 嵌入
│   └── generate_petpack/              # 通用照片/视频 -> PetPack v2 生成流水线（猫/狗模板）
├── Sources/PawMate/
│   ├── main.swift & AppDelegate.swift # 应用入口、菜单栏与偏好管理
│   ├── PetEngine.swift                # 状态机、姿态中枢、生物节律、Dock 迈步与抛物线物理
│   ├── PetPanel.swift                 # 透明悬浮窗、双轨 A/B 视频播放器与像素级鼠标穿透
│   ├── PetPack.swift                  # PetPack v2 规范解析、热重载与 VisitorCache 隔离缓存
│   ├── ClipStore.swift                # 透明视频与 Root-Motion 曲线动态发现
│   ├── SpriteStore.swift              # 静帧回退与透明点击蒙版
│   ├── SoundPlayer.swift              # 原声语音播放
│   ├── SurfaceTracker.swift           # Dock 显隐高度与多显示器窗口边缘追踪
│   ├── VisitProtocol.swift            # 串门 v2 NDJSON 协议定义
│   ├── VisitNetwork.swift             # Bonjour 局域网发现 + 双栈内核 TCP（支持 Tailscale）
│   ├── VisitPackSync.swift            # 32 KB 分片背压流式宠物包同步与安全校验
│   ├── VisitCoordinator.swift         # 串门状态机、来访接待与互动回执
│   ├── HotKeyManager.swift            # Carbon 全局快捷键与录制面板
│   └── Resources/Pets/                # 内置宠物包（zhumi / zhumi-pighat / bagel）
└── docs/
    └── PET_PACK_SPEC.md               # PetPack 规范文档
```
