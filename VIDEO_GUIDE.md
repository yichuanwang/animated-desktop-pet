# PawMate 透明视频制作指南（Google Flow / Omni）

`PawMate`（萌爪桌宠）内置 **macOS 原生硬件解码 HEVC-with-Alpha（透明背景视频）引擎**。  
推荐使用自动化流水线 [`Scripts/generate_petpack/README.md`](Scripts/generate_petpack/README.md) 制作任意猫/狗宠物包；本文档保留猪咪（英短小猫）的参考生成模板。

---

## 一、如何用 `VideoUploadRefs/` 在 Google Flow 生成最像本猫的视频

`VideoUploadRefs/` 里的每一张图都是 **1280×720（16:9）纯白 `#FFFFFF` 无阴影棚拍定妆照**，且按照 `IMG_4204.MOV` / `sd1705118103_2.MP4` / `IMG_6435.MOV` 实拍视频统一成了真猪咪的 **冷银灰/丁香蓝金渐层丝绒背毛 + 纯奶油白肚皮与无条纹腿 + 黑炭小肉垫 + 玻璃珠大圆眼**。

### 通用生成规则
- **循环动作**（`idle`、`groom`、`walk`、`run`、`perch`、`drag`、`belly`、`sleep`）：在 Flow 中将 **Start Frame（首帧）和 End Frame（尾帧）设为同一张参考图**，即可天然首尾闭环！
- **单次落地动作（`land`）**：将 **Start Frame 设为 `09a_land_start_空中落爪.jpg`**，**End Frame 设为 `09b_land_end_落地站稳.jpg`**（不要首尾同图！）。

---

## 二、各槽位直接可用的 Flow 英文 Prompt（可直接复制）

### 1. `05_idle_歪头待机.jpg` → `idle.mov`（首尾同图，停留最久核心动作）
> Static locked studio camera on pure solid #FFFFFF white background, zero camera movement, zero floor shadow. This plush cool silver-grey blue-golden shaded British Shorthair cat with pure cream chest and huge round dark-ringed eyes sits calmly in place, gently breathes, slowly blinks once, tilts her round chubby head slightly with curious charm, and softly sways her fluffy smoky-grey tail tip before returning smoothly to the exact starting pose. Soft even daylight, realistic fine fur texture, 24fps seamless loop.

### 2. `02_walk_优雅猫步.jpg` → `walk.mov`（首尾同图，冷银灰无虎斑升级版）
> Static locked orthographic side-profile camera facing right on pure solid #FFFFFF white background, zero camera movement, zero floor shadow. This plush velvety cool silver-grey blue-golden shaded British Shorthair cat with clean stripe-free creamy-white legs and a cheerfully raised smoky-grey fluffy tail walks smoothly in place (treadmill walk cycle) with a graceful 4-beat feline alternating gait, steady round head, naturally swaying raised tail, realistic silky fur movement, 24fps seamless loop.

### 3. `03_run_狂奔跑酷.jpg` → `run.mov`（首尾同图，冷银灰猫猫跑酷）
> Static locked orthographic side-profile camera facing right on pure solid #FFFFFF white background, zero camera movement, zero floor shadow. This plush velvety cool silver-grey blue-golden shaded British Shorthair cat with clean creamy-white legs performs an energetic playful feline rotary gallop cycle in place: soaring extended stretch, front paw touchdown, coiled arched spine, explosive hind-leg push-off, streaming fluffy smoky-grey tail, focused wide round eyes, 24fps seamless loop.

### 4. `09a_land_start_空中落爪.jpg` + `09b_land_end_落地站稳.jpg` → `land.mov`（首尾不同图，猫科经典落地！）
> Static locked three-quarter studio camera on pure solid #FFFFFF white background, zero camera movement, zero floor shadow. Starting from the mid-air paws-down brace, this plush cool silver-grey blue-golden shaded British Shorthair cat drops smoothly downward onto the invisible horizontal floor line: all four creamy-white paws touch down together and bend deeply into a classic low feline shock-absorbing crouch with chest near the ground and fluffy tail raised for balance, then smoothly springs back up to the exact poised seated end frame. Crisp natural feline landing physics, realistic fur motion, 24fps.

### 5. `04_perch_趴窗拍爪.jpg` → `perch.mov`（首尾同图，保持底边平切线不动）
> Static locked front studio camera on pure solid #FFFFFF white background, strictly preserving the crisp straight horizontal bottom cutoff beneath the cat's chest and dangling paws as if resting on an invisible window ledge. This chubby cool silver-grey British Shorthair cat blinks slowly with huge glossy eyes, tilts her round head curiously left and right, and playfully lifts one fluffy cream paw to gently bat downward once before returning smoothly to the exact starting pose. Zero camera drift, 24fps seamless loop.

### 6. `06_drag_拎起扑腾.jpg` → `drag.mov`（首尾同图，纯白肚皮 + 黑肉垫）
> Static locked front studio camera on pure solid #FFFFFF white background, zero camera movement, zero shadow. This chubby cool silver-grey British Shorthair cat with a bright pure creamy-white fluffy belly and cute dark charcoal paw pads is gently suspended mid-air by the scruff, wiggling her chunky hind paws alternately in mild bewildered protest and swaying her plush smoky-grey tail side to side, wide round glossy eyes blinking softly, 24fps seamless loop.

### 7. `07_belly_翻肚皮踩奶.jpg` → `belly.mov`（首尾同图，水平雪白大肚皮）
> Static locked studio camera on pure solid #FFFFFF white background, zero camera movement, zero floor shadow. Lying horizontally on her back showing her huge pure ivory-cream fluffy belly and cute dark charcoal paw pads, this cool silver-grey British Shorthair cat gently kneads the air alternately with her front paws, curls her fluffy smoky-grey tail playfully, blinks contentedly with half-closed happy eyes, and returns smoothly to the exact starting pose. 24fps seamless loop.

### 8. `08_sleep_蜷团睡觉.jpg` → `sleep.mov`（首尾同图，呼吸打盹）
> Static locked studio camera on pure solid #FFFFFF white background, zero camera movement, zero floor shadow. Curled peacefully into a cozy plush ball, this cool silver-grey British Shorthair cat sleeps deeply with slow gentle breathing rising and falling across her velvety back and flanks, one tiny ear twitching softly once in a sweet dream before returning seamlessly to the exact starting pose. 24fps seamless loop.

### 9. `01_groom_洗脸舔毛.jpg` → `groom.mov`（已制作完成 ✨）
> Static locked studio camera on pure solid #FFFFFF white background, zero camera movement, zero floor shadow. This chubby blue-golden British Shorthair cat gently lifts her fluffy cream right front paw, licks the paw with her tiny pink tongue twice, smoothly rubs her cheek to wash her face, and lowers the paw cleanly back to the exact starting pose. 24fps seamless loop.

---

## 三、一键转码为 24fps 透明 `.mov` 并热加载进桌宠

生成下载后，在终端运行（`--exact-canvas` 会与桌宠画布 1:1 像素对齐，绝不缩放跳变）：

```bash
# 例：把走路 / 奔跑 / 翻肚皮 / 待机等循环视频转入桌宠
swift Scripts/video_to_alpha.swift \
  ~/Downloads/你的视频.mp4 \
  "$HOME/Library/Application Support/PawMate/Pets/<pack-id>/Clips/walk.mov" \
  0 8.0 24 --exact-canvas

# 例：把落地单次视频转入桌宠
swift Scripts/video_to_alpha.swift \
  ~/Downloads/你的落地视频.mp4 \
  "$HOME/Library/Application Support/PawMate/Pets/<pack-id>/Clips/land.mov" \
  0 1.5 24 --exact-canvas
```

转码完成后，将 `.mov` 放入 `Sources/PawMate/Resources/Pets/<pack-id>/Clips/`（或用户目录 `~/Library/Application Support/PawMate/Pets/<pack-id>/Clips/`），重新打包或热加载即可生效。

### 支持的动作与过渡桥接文件名
- **9 个主动作**：`idle.mov`、`walk.mov`、`run.mov`、`land.mov`、`perch.mov`、`drag.mov`、`belly.mov`、`sleep.mov`、`groom.mov`
- **8 个无缝过渡桥**：`idle_to_walk.mov`、`walk_to_idle.mov`、`walk_to_run.mov`、`run_to_walk.mov`、`idle_to_sleep.mov`、`sleep_to_idle.mov`、`idle_to_belly.mov`、`belly_to_idle.mov`
- **命名约定扩展**：新增 `<from>_to_<to>.mov` 过渡视频后，`ClipStore` 会自动发现并由 `PetEngine` 的姿态中枢自动编排衔接，无需修改加载代码。
