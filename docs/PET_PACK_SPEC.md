# Pet Pack Specification (v2)

PawMate uses a convention-driven **Pet Pack** architecture so any animal or character (cat, dog, corgi, bunny, bird, etc.) can be added with **zero Swift code edits**.

## 1. Directory Structure

Drop any `<pack-id>/` folder into either:
- **User drop-in folder (highest priority, no recompile needed)**:
  `~/Library/Application Support/PawMate/Pets/<pack-id>/`
- **Bundled packs**:
  `Sources/PawMate/Resources/Pets/<pack-id>/`
- **Auto-synced visiting pets cache (managed automatically by `VisitPackSync`)**:
  `~/Library/Application Support/PawMate/VisitorCache/<pack-id>/`

```text
<pack-id>/
├── manifest.json          # Identity, UI labels, capabilities, behavior weights & rendering curves
├── Clips/                 # Optional transparent HEVC-with-Alpha `.mov` clips (30fps or 60fps)
│   ├── idle.mov           # Core loops: idle, walk, run, turn, sleep, sleep_side, groom, belly, perch, drag, wall_climb, ipad, pant_wag
│   ├── step_up.mov        # One-shots: step_up, step_down, jump_up, jump_down, land_soft, land, land_high, land_dive, run_turn, zoomie_spin, petted, eat_*
│   └── <from>_to_<to>.mov # Auto-discovered transition bridges (e.g. idle_to_walk.mov, walk_to_run.mov, sleep_to_idle.mov)
├── Sprites/               # Transparent `.png` fallback & airborne keyframes (`idle.png`, `fall.png`, `jump_up.png`, ...)
└── Sounds/                # Optional pet voice audio (`voice.m4a` / `voice.wav` / `meow.m4a`)
```

> Missing optional clips or bridges gracefully fall back to smooth cross-dissolves or sprites. Even a minimal sprite-only pack (`manifest.json` + `Sprites/idle.png`) works immediately.

## 2. `manifest.json` Schema

All fields except `id` have sane defaults:

- **`id` / `displayName` / `shortName` / `order`**: Unique pack ID, menu display title, short name, and sort priority.
- **`ui`**: `statusBarSymbol` (SF Symbol), `statusBarEmoji`, `voiceBubbles` (floating speech badges), and `actions` (menu item titles for `speak`, `perch`, `walk`, `run`, `nap`, `groom`, `belly`, `tablet`).
- **`sound`**: `voiceFile` (filename inside `Sounds/`), `defaultVolume`, `pitchRange` (`[min, max]`).
- **`capabilities`**: Feature toggles (`windowPerch`, `wallClimb`, `groom`, `belly`, `tablet`, `sleepZzzVariants`). Disabled capabilities automatically hide from both menus and autonomous behavior (e.g. set `windowPerch: false, wallClimb: false` for a dog).
- **`behavior`**: `baseWalkSpeed`, `baseRunSpeed`, `sleepPressureBias`, `crepuscularHours`, `sleepDurations`, and autonomous `weights`.
- **`rendering`**:
  - `defaultGroundHang`, `fullHeightClips`, `fullHeightOffsetY`, `fullHeightRootMotionMult`
  - `poseScales`, `poseHangs`, `clipScales`, `clipOffsetsY`
  - `clipScaleCurves`, `clipOffsetYCurves`, `clipHangCurves` (piecewise cubic Hermite `[[u, value], ...]` curves to counter-scale camera breathing)
  - `walkSecondarySeamTime`, `lightingSubjectMaxX` (optional per-clip subject ROI for `normalize_lighting.swift`)

## 3. Onboarding a New Animal Pack

1. **Cut out raw videos to transparent HEVC-with-Alpha `.mov` + Root-Motion** (auto-tagged `IEC_sRGB`):
   ```bash
   swiftc -O Scripts/ane_repair_60fps.swift -o /tmp/ane_repair
   /tmp/ane_repair <raw.mp4> <packDir>/Clips/walk.mov --loop --root-motion
   ```
2. **Unify lighting & sRGB color temperature across all clips & sprites** (auto-calibrated to the animal's own `idle` coat — works for any fur/feather color!):
   ```bash
   swiftc -O Scripts/normalize_lighting.swift -o /tmp/normalize_lighting
   /tmp/normalize_lighting --pack <packDir>
   ```
3. **Auto-generate initial `manifest.json` calibration**:
   ```bash
   swift Scripts/calibrate_pack.swift <packDir> --write --name "🐶 柴犬" --short "柴犬"
   ```
4. **Load live**: Click `🐾 切换宠物 → 📂 打开宠物包目录…`, drop `<pack-id>/` in, then click `🔄 重新加载宠物包`.
