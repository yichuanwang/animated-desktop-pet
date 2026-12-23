# Animated Desktop Pet (猪咪 / ZhumiPet)

A native macOS floating desktop pet built with Swift, AppKit, AVFoundation, and CoreAnimation — starring **猪咪 (Zhumi)**, a cool silver-grey blue-golden shaded British Shorthair cat.

## Highlights

- **Seamless High-FPS Transparent Video Engine (`HEVC with Alpha`)**:
  - 9 main animated actions (`idle`, `walk`, `run`, `land`, `perch`, `drag`, `belly`, `sleep`, `groom`) + 8 hub-and-spoke posture transition bridges (`idle ↔ walk ↔ run`, `idle ↔ sleep`, `idle ↔ belly`).
  - Dual-deck A/B `AVPlayerLayer` switcher in `PetPanel.swift` pre-decodes incoming clips before solid-first cross-dissolve — zero blank frames or flicker across state transitions.
  - Extensible `O(N)` `PostureHub` state router in `PetEngine.swift` + convention-over-configuration clip discovery in `ClipStore.swift`.
- **Interactive Desktop Companion**:
  - Walks, sprints (zoomies), perches on other app windows (`CGWindowListCopyWindowInfo`), chases the cursor, naps, grooms, rolls belly-up, responds to gentle head scratches, and lands with natural feline shock-absorbing physics after being picked up and dropped.
  - Plays Zhumi's real recorded meow audio (`Sounds/meow.m4a`) on click or menu trigger.
  - Dual-skin support (classic studio cat + pink pig-hat costume across all poses) and selectable body sizes.
- **Zero-Permission Global Show/Hide Hotkey**:
  - Powered by Carbon `RegisterEventHotKey` (works across all apps and fullscreen spaces without Accessibility permissions).
  - Default shortcut **`⌥⌘Z`** with a native floating shortcut recorder panel to customize, reset, or clear the hotkey.
  - Smooth fade-out and full timer/video pause when hidden (~0% CPU/GPU usage).

## Download (Pre-built macOS App)

Pre-built **Universal macOS (`Apple Silicon + Intel`)** packages (`.dmg` and `.zip`) are available on the [GitHub Releases](https://github.com/yichuanwang/animated-desktop-pet/releases) page:

1. Download `ZhumiPet-vX.Y.Z-macOS-universal.dmg` (drag `ZhumiPet.app` into **Applications**) or `ZhumiPet-vX.Y.Z-macOS-universal.zip`.
2. **First launch on a new Mac**: Because the app uses ad-hoc signing (without paid Apple notarization), right-click `ZhumiPet.app` → **Open** (or allow it in **System Settings → Privacy & Security → Open Anyway**).
3. Press **`⌥⌘Z`** anytime to show/hide Zhumi, or click the cat icon in the menu bar to customize the shortcut.

## Requirements

- macOS 14.0+ (Universal: Apple Silicon & Intel)
- Swift 5.9+ / Xcode Command Line Tools (`swift build`, only needed when building from source)

## Build from Source

```bash
# Fast local build (current host arch)
./Scripts/build_app.sh
open Build/ZhumiPet.app

# Universal release packaging (.dmg + .zip + SHA256SUMS.txt)
./Scripts/package_release.sh 1.0.0
```

## Project Layout

```text
├── Package.swift                 # SwiftPM package manifest
├── Scripts/
│   ├── build_app.sh              # Builds release binary, AppIcon.icns, and Build/ZhumiPet.app
│   ├── video_to_alpha.swift      # Zero-judder AVAssetReader white-matte -> HEVC-with-Alpha encoder
│   ├── process_sprites.swift     # Sprite alignment & normalization pipeline
│   └── process_action_loops.swift
├── Sources/ZhumiPet/
│   ├── main.swift                # App entrypoint
│   ├── AppDelegate.swift         # Status bar menu, preferences & hotkey wiring
│   ├── HotKeyManager.swift       # Carbon global hotkey manager + native shortcut recorder window
│   ├── PetEngine.swift           # Physics, AI behaviors, hub-and-spoke transition router
│   ├── PetPanel.swift            # Borderless floating NSPanel + A/B dual-deck video renderer
│   ├── ClipStore.swift           # Auto-discovery & alpha hit-testing for transparent .mov clips
│   ├── SpriteStore.swift         # Multi-skin PNG sprite cache & hit-testing
│   ├── SurfaceTracker.swift      # Desktop & active app window ledge detection
│   ├── SoundPlayer.swift         # Real meow audio playback
│   └── Resources/                # Bundled transparent .mov clips, sprites & meow.m4a
├── VideoUploadRefs/              # 16:9 studio keyframes for generating additional Flow clips
└── VIDEO_GUIDE.md                # Guide & prompts for adding new transparent video animations
```
