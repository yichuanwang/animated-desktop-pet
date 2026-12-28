# PetPack v2 生成管线（默认 Google Flow，零 API Key，支持猫 & 狗）

只需提供 **1~4 张宠物照片** 或 **一段宠物短视频（`.mp4` / `.mov`）**，全程使用 **Google Flow (`flow.google.com`) 个人额度** + **本机 macOS 自动抠图/校准/打包**，即可生成一套完整可用的 `PawMate` 桌宠资源包（`PetPack v2`），无需配置任何 Gemini API Key，也无需修改任何 Swift 代码。

## 猫 vs 狗专属动作库对比

| 维度 | 🐱 猫 (`--species cat`) | 🐶 狗 (`--species dog`) |
|---|---|---|
| 核心骨架 (`mvp`) | `idle` / `walk` / `run` / `sleep` / `petted` | `idle` / `walk` / `run` / `sleep` / `petted` |
| Hub-and-Spoke 过渡桥（默认标配！） | `idle↔walk`、`walk↔run`、`idle↔sleep`、`idle↔belly` + 3D `run_turn` / `zoomie_spin` | `idle↔walk`、`walk↔run`、`idle↔sleep` + 3D `run_turn` / `zoomie_spin` |
| 专属零食 (`treat`) | 🐟 喂条小鱼干 (`eat_fish`) | 🦴 喂根肉骨头 (`eat_bone`) |
| 物种专属动作 (`mvp`) | `🛁 理毛` (`groom`)、`💗 翻肚皮` (`belly`) | `🐶 吐舌摇尾` (`pant_wag`)、`🐾 坐下握手` (`shake_paw`)、`🤸 邀请玩耍` (`play_bow`) |
| 进阶扩展 (`full`) | `📱 刷平板`、`🪟 趴窗口`、`turn` | `🐺 仰天嗷呜`、`💦 甩甩毛`、`🎾 玩网球`、`💗 躺地露肚皮`、`turn` |
| 生物节律与物理 | 晨昏活跃 (`7-10, 19-23`)、支持跳窗口 (`windowPerch`) | 日间活跃 (`8-12, 16-21`)、更快跑速、不爬墙不跳窗口 |

## 标准流程（Google Flow 个人额度，零 API Key）

### 第 1 步：准备参考素材 + 生成 Flow 任务单

```zsh
cd /path/to/animated-desktop-pet

# 狗狗（支持传照片或短视频，视频自动抽取最清晰的 3 帧）
python3 Scripts/generate_petpack/generate_petpack.py \
  --species dog --id corgi-doudou --name 豆豆 \
  --input ~/Desktop/doudou.jpg \
  --tier mvp

# 猫咪（同样支持照片或短视频）
python3 Scripts/generate_petpack/generate_petpack.py \
  --species cat --id ragdoll-mimi --name 咪咪 \
  --input ~/Desktop/mimi.mp4 \
  --tier mvp
```

执行后会在 `PetPackWork/<id>/` 自动生成：
- `refs/`：归一化参考图（上传到 Google Flow 的素材）
- `FLOW_JOB_SHEET.md`：按顺序编排好的 Phase 1 关键帧 + Phase 2 首尾帧视频完整 Prompt 任务单
- `flow_jobs.json`：机器可读任务清单（可直接交给浏览器自动操作 `flow.google.com`）

### 第 2 步：用 Google Flow 生成并下载白底视频

在 `flow.google.com`（手动操作或直接让 Agent 用浏览器帮你操作你的 Flow 额度）：
1. 按 `FLOW_JOB_SHEET.md` 的 Phase 1 生成 16:9 纯白底关键帧（先生成 `idle.jpg`，再以 `idle.jpg` 为锚生成其余关键帧）。
2. 按 Phase 2 用 **Frames to Video**（首尾帧）生成各动作白底 MP4，下载保存到 `PetPackWork/<id>/raw_videos/<clip>.mp4`。

随时检查进度：
```zsh
python3 Scripts/generate_petpack/generate_petpack.py \
  --species dog --id corgi-doudou --name 豆豆 --stage status
```

### 第 3 步：一键本机 ANE 抠图、自动校准并安装进 PawMate

```zsh
python3 Scripts/generate_petpack/generate_petpack.py \
  --species dog --id corgi-doudou --name 豆豆 \
  --stage package --install
```

全自动完成（100% 本地，无网络请求）：
1. 使用 `-O` 编译的 `ane_repair_60fps.swift` 逐条执行 ANE 掉帧修复 + Vision 透明抠图 + Root-Motion；
2. 自动提取透明 `Sprites/*.png` 回退静帧；
3. 自动对比 `idle.mov` 校准 `clipScales` / `clipOffsetsY` 并生成 `schemaVersion: 2` 的 `manifest.json`；
4. 用真实的 Swift `PetPackManifest` 编译校验器验证解码与质检（穿帮像素 / 循环 IoU）；
5. 安装到 `~/Library/Application Support/PawMate/Pets/<id>/`，打开 PawMate（萌爪桌宠）即可切换使用。

### 校验任意现成 PetPack

```zsh
python3 Scripts/generate_petpack/generate_petpack.py \
  --stage validate \
  --out-dir Sources/PawMate/Resources/Pets/zhumi
```
