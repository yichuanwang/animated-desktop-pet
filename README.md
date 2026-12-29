<div align="center">

# 🐾 PawMate · 萌爪桌宠

**一只陪你办公的原生 macOS 动画桌宠**

内置 **🐱 猪咪**、**🐶 贝果**、**🐶 松鼠**，支持在桌面自由走动、趴窗口、自动踩上 Dock 栏，还能串门去朋友电脑上玩。

[![macOS 14+](https://img.shields.io/badge/macOS-14.0%2B-000000?logo=apple&logoColor=white)](https://github.com/yichuanwang/animated-desktop-pet/releases)
[![Release](https://img.shields.io/badge/Download-v1.5.0-brightgreen)](https://github.com/yichuanwang/animated-desktop-pet/releases/latest)

<table>
  <tr>
    <td align="center" width="33%">
      <img src="Sources/PawMate/Resources/Pets/zhumi/Sprites/idle.png" width="140" alt="猪咪" />
      <br /><sub>🐱 猪咪</sub>
    </td>
    <td align="center" width="33%">
      <img src="Sources/PawMate/Resources/Pets/bagel/Sprites/idle.png" width="140" alt="贝果" />
      <br /><sub>🐶 贝果</sub>
    </td>
    <td align="center" width="33%">
      <img src="Sources/PawMate/Resources/Pets/songshu/Sprites/idle.png" width="140" alt="松鼠" />
      <br /><sub>🐶 松鼠</sub>
    </td>
  </tr>
</table>

</div>

## 📦 下载与安装

前往 [**Releases**](https://github.com/yichuanwang/animated-desktop-pet/releases/latest) 下载（同时支持 Apple Silicon 与 Intel Mac，需 macOS 14.0+）：

- **完整版 `PawMate.dmg`**（自己用）：拖进 `Applications` 打开即可。
- **串门版 `PawMateGuest.dmg`**（发给朋友）：不在朋友电脑上常驻宠物，只用来接待你的宠物上门做客。

> 首次打开如提示「无法验证开发者」，右键应用选择 **「打开」**，或在终端执行：`xattr -dr com.apple.quarantine /Applications/PawMate.app`

## 🎮 怎么用

- **单击宠物**：叫一声（打盹时会醒来）
- **双击宠物**：快速切换宠物
- **鼠标轻滑头部 / 下巴**：摸头互动
- **按住拖拽**：拎起来放到任意位置或其他显示器
- **右键宠物 / 点击顶部菜单栏爪印图标**：切换宠物、喂零食、触发专属动作、调整大小、开关鼠标穿透
- **全局隐藏 / 唤出**：按 **`⌥⌘Z`**（可在菜单中自定义快捷键；开启鼠标穿透后按住 **`⌥ Option`** 可临时互动）
- **应用内更新**：点击菜单 **检查更新…** 即可直接从 GitHub Releases 自动下载、校验并重启更新，无需手动下载 DMG

## 🏠 和朋友串门

1. 双方都打开 `PawMate`（或朋友打开 `PawMateGuest`）。
2. **同一 Wi-Fi**：顶部菜单 → **去串门**，会自动发现附近好友，点一下即可送宠物走出屏幕去对方电脑做客。
3. **跨网络（Tailscale）**：让对方点击菜单里的 **复制串门地址**，你在 **去串门 → 添加朋友地址** 粘贴对方 Tailscale IP 即可。
4. 对方摸头或喂零食时，你的电脑会收到实时提示；即使对方没装你自制的宠物包也会自动同步。

## 🎨 制作自己的猫 / 狗桌宠

只需 1~4 张宠物照片或一段短视频即可生成新宠物包，具体步骤见 [自定义宠物制作指南](Scripts/generate_petpack/README.md)。
