import AppKit
import AVFoundation

enum PetSizePreset: String, CaseIterable {
    case small = "小巧 (135pt)"
    case medium = "标准 (175pt)"
    case large = "大团子 (225pt)"

    var displayTitle: String {
        switch self {
        case .small: return "小巧"
        case .medium: return "标准"
        case .large: return "大团子"
        }
    }

    var points: CGFloat {
        switch self {
        case .small: return 135
        case .medium: return 175
        case .large: return 225
        }
    }
}

final class PetEngine: PetInteractionDelegate {
    /// Canonical posture hubs so transitions scale in O(N) as new modes are added in the future.
    /// Any new mode only declares its `postureHub` and `clipKey` — bridge clips named `<from>_to_<to>.mov`
    /// are discovered automatically by `ClipStore` without hardcoding pairwise combinations.
    private enum PostureHub: Equatable {
        case seated      // idle, groom, meow, happy + future seated modes (eat, yawn, wave...)
        case locomotion  // walk, run + future stalk/sneak/pounce
        case lying       // sleep, belly + future loaf/stretch
        case perched     // perch on window titlebar
        case airborne    // drag, fall, landing
    }

    private indirect enum State {
        case idle(remaining: TimeInterval)
        case walk(direction: CGFloat, remaining: TimeInterval, phase: TimeInterval, thenRunDuration: TimeInterval = 0)
        case run(direction: CGFloat, remaining: TimeInterval, phase: TimeInterval, dustTimer: TimeInterval)
        case perch(remaining: TimeInterval, phase: TimeInterval)
        case happy(remaining: TimeInterval)
        case meow(remaining: TimeInterval)
        case groom(remaining: TimeInterval, phase: TimeInterval)
        case belly(remaining: TimeInterval, phase: TimeInterval)
        case sleep(remaining: TimeInterval, zTimer: TimeInterval)
        case drag(phase: TimeInterval)
        case fall
        case landing(elapsed: TimeInterval, duration: TimeInterval, slideVx: CGFloat)
        /// Universal one-shot posture bridge state (plays any `<from>_to_<to>.mov`, then enters `nextState`).
        /// Locomotion bridges (`run_to_walk`, `walk_to_run`, etc.) smoothly ease horizontal velocity `startSpeed -> endSpeed`!
        case transition(
            clipName: String,
            elapsed: TimeInterval,
            duration: TimeInterval,
            nextState: State,
            moveDirection: CGFloat = 0,
            startSpeed: CGFloat = 0,
            endSpeed: CGFloat = 0
        )

        func updatingLocomotionDirection(_ newDir: CGFloat) -> State {
            switch self {
            case .walk(_, let rem, let phase, let thenRun):
                return .walk(direction: newDir, remaining: rem, phase: phase, thenRunDuration: thenRun)
            case .run(_, let rem, let phase, let dust):
                return .run(direction: newDir, remaining: rem, phase: phase, dustTimer: dust)
            default:
                return self
            }
        }

        var clipKey: String? {
            switch self {
            case .idle: return ClipSlot.idle.rawValue
            case .walk: return ClipSlot.walk.rawValue
            case .run: return ClipSlot.run.rawValue
            case .perch: return ClipSlot.perch.rawValue
            case .groom: return ClipSlot.groom.rawValue
            case .belly: return ClipSlot.belly.rawValue
            case .sleep: return ClipSlot.sleep.rawValue
            case .drag: return ClipSlot.drag.rawValue
            case .fall: return ClipSlot.fall.rawValue
            case .landing: return ClipSlot.land.rawValue
            case .meow: return ClipSlot.meow.rawValue
            case .happy: return nil
            case .transition(let clipName, _, _, _, _, _, _): return clipName
            }
        }

        var postureHub: PostureHub {
            switch self {
            case .idle, .groom, .meow, .happy: return .seated
            case .walk, .run: return .locomotion
            case .sleep, .belly: return .lying
            case .perch: return .perched
            case .drag, .fall, .landing: return .airborne
            case .transition(_, _, _, let next, _, _, _): return next.postureHub
            }
        }
    }

    let panel: PetPanel
    let canvasView: PetCanvasView
    let tracker = SurfaceTracker()

    var allowWindowPerching: Bool = true {
        didSet {
            tracker.refresh(includeAppWindows: allowWindowPerching)
            if !allowWindowPerching && attachedSurface?.kind == .appWindow {
                detachAndFall()
            }
        }
    }

    var chaseCursorEnabled: Bool = false

    var soundEnabled: Bool {
        get { SoundPlayer.shared.isEnabled }
        set { SoundPlayer.shared.isEnabled = newValue }
    }

    /// Global skin toggle — applies seamlessly to EVERY scene (walk, run, perch, sleep, drag, groom, belly)!
    var currentSkin: PetSkin = .default {
        didSet {
            guard currentSkin != oldValue else { return }
            triggerBounce(intensity: 0.11)
            canvasView.spawnHeartParticles(count: 3)
            renderCurrentFrame(dt: 0)
        }
    }

    var isWearingPigHat: Bool {
        currentSkin == .pigHat
    }

    var sizePreset: PetSizePreset = .medium {
        didSet {
            updatePanelSize(sizePreset.points)
        }
    }

    weak var menuProvider: AppDelegate?

    private var footCenter: NSPoint = .zero
    private var velocity: CGVector = .zero
    private var facingRight: Bool = true
    private var attachedSurface: Surface?
    private var attachedWindowLastRect: NSRect?
    private var state: State = .idle(remaining: 2.5)

    private var timer: Timer?
    private var lastTickTime: TimeInterval = 0
    private var elapsed: TimeInterval = 0
    private var surfaceScanAccum: TimeInterval = 0
    private var blinkTimer: TimeInterval = 3.2
    private var blinkDurationLeft: TimeInterval = 0
    private var idleStreak: TimeInterval = 0

    // Landing / tap squash & stretch spring
    private var squashTime: TimeInterval = 10.0
    private var squashIntensity: CGFloat = 0.0

    // Smooth horizontal velocity for natural start/stop momentum
    private var currentSpeedX: CGFloat = 0

    // Smooth vertical hang-ratio & crossfade duration for zero-jump mode transitions
    private var currentHangRatio: CGFloat = 0.032
    private var nextCrossfadeDuration: CFTimeInterval = 0.18

    // Drag pendulum physics
    private var dragOffsetFromCursor: NSPoint = .zero
    private var lastDragX: CGFloat = 0
    private var pendulumAngle: CGFloat = 0
    private var pendulumVel: CGFloat = 0

    private var isPausedForSleep = false
    private(set) var isHidden: Bool = false

    // Real-Zhumi head/chin scratch hover detector (gentle cursor petting)
    private var lastHoverMouse: NSPoint = .zero
    private var headRubAccum: TimeInterval = 0
    private var headRubCooldown: TimeInterval = 0

    private let gravity: CGFloat = 1750
    private let baseWalkSpeed: CGFloat = 84
    private let baseRunSpeed: CGFloat = 275
    private var windowHeight: CGFloat = PetSizePreset.medium.points
    private var windowWidth: CGFloat { round(windowHeight * PetPanel.canvasAspect) }
    /// Scale factor relative to standard 175pt preset — adapts walk/run speed, leap arc, margins & cursor chase!
    private var sizeScale: CGFloat { windowHeight / PetSizePreset.medium.points }
    private var walkSpeed: CGFloat { baseWalkSpeed * sizeScale }
    private var runSpeed: CGFloat { baseRunSpeed * sizeScale }

    init() {
        self.panel = PetPanel(height: windowHeight)
        self.canvasView = PetCanvasView(frame: NSRect(x: 0, y: 0, width: round(windowHeight * PetPanel.canvasAspect), height: windowHeight))
        self.panel.contentView = canvasView
        self.canvasView.interactionDelegate = self

        tracker.refresh(includeAppWindows: allowWindowPerching)
        spawnAtComfortableSpot()
        registerSleepNotifications()
    }

    func start() {
        panel.orderFrontRegardless()
        startTickTimer()
    }

    func stop() {
        stopTickTimer()
    }

    private func startTickTimer() {
        lastTickTime = ProcessInfo.processInfo.systemUptime
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            self?.tick()
        }
        RunLoop.main.add(timer!, forMode: .common)
    }

    private func stopTickTimer() {
        timer?.invalidate()
        timer = nil
    }

    // MARK: - Public Commands

    func toggleVisibility() {
        if isHidden {
            showPet()
        } else {
            hidePet()
        }
    }

    func hidePet() {
        guard !isHidden else { return }
        if case .drag = state {
            enterState(.fall, urgent: true)
        }
        isHidden = true
        stopTickTimer()
        canvasView.setPlaybackPaused(true)
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.16
            panel.animator().alphaValue = 0.0
        }, completionHandler: { [weak self] in
            guard let self, self.isHidden else { return }
            self.panel.orderOut(nil)
        })
    }

    func showPet(playGreeting: Bool = true) {
        guard isHidden else {
            panel.orderFrontRegardless()
            return
        }
        isHidden = false
        tracker.refresh(includeAppWindows: allowWindowPerching)
        validateAttachedSurfaceAfterFullScan()
        panel.alphaValue = 0.0
        panel.orderFrontRegardless()
        canvasView.setPlaybackPaused(false)
        renderCurrentFrame(dt: 0)
        startTickTimer()
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.18
            panel.animator().alphaValue = 1.0
        }
        if playGreeting {
            triggerBounce(intensity: 0.10)
            canvasView.spawnHeartParticles(count: 2)
        }
    }

    private func ensureVisibleBeforeAction() {
        if isHidden {
            showPet(playGreeting: false)
        }
    }

    func summonToScreenCenter() {
        ensureVisibleBeforeAction()
        tracker.refresh(includeAppWindows: allowWindowPerching)
        let screen = NSScreen.main ?? NSScreen.screens[0]
        attachedSurface = nil
        attachedWindowLastRect = nil
        footCenter = NSPoint(x: screen.visibleFrame.midX, y: screen.visibleFrame.midY + 60)
        velocity = CGVector(dx: 0, dy: 80)
        enterState(.fall, urgent: true)
        currentHangRatio = PetPose.fall.surfaceHangRatio(for: currentSkin)
        SoundPlayer.shared.playMeow(volume: 0.52, minCooldown: 2.0)
        syncPanelPosition()
    }

    /// Plays Zhumi's real recorded meow voice with cute bounce, hearts & bubble —
    /// staying seamlessly in her current studio pose unless a custom `meow.mov` is provided.
    func speakMeowNow(volume: Float = 0.72) {
        ensureVisibleBeforeAction()
        if case .drag = state { return }
        if case .fall = state { return }
        idleStreak = 0

        triggerBounce(intensity: 0.11)
        canvasView.spawnMeowBubble()
        canvasView.spawnHeartParticles(count: 3)

        if ClipStore.shared.url(for: .meow, skin: currentSkin) != nil {
            currentSpeedX = 0
            let alreadyMeowing: Bool
            if case .meow = state { alreadyMeowing = true } else { alreadyMeowing = false }
            enterState(.meow(remaining: 1.48), urgent: true)
            if alreadyMeowing {
                canvasView.restartActiveVideo()
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
                SoundPlayer.shared.playMeow(volume: volume, minCooldown: 0.85)
            }
        } else {
            if case .sleep = state {
                enterState(.idle(remaining: 3.5))
            }
            SoundPlayer.shared.playMeow(volume: volume, minCooldown: 0.75)
        }
    }

    func perchOnFrontmostWindow() {
        ensureVisibleBeforeAction()
        allowWindowPerching = true
        tracker.refresh(includeAppWindows: true)
        guard let target = tracker.frontmostAppWindowSurface() else {
            summonToScreenCenter()
            return
        }
        attachedSurface = target
        attachedWindowLastRect = target.windowID.flatMap { tracker.liveWindowFrame(windowID: $0) }
        footCenter = NSPoint(x: target.midX, y: target.topY)
        velocity = .zero
        currentSpeedX = 0
        enterState(.perch(remaining: TimeInterval.random(in: 12...24), phase: 0), urgent: true)
        currentHangRatio = PetPose.perch.surfaceHangRatio(for: currentSkin)
        triggerBounce(intensity: 0.14)
        canvasView.spawnHeartParticles(count: 2)
        syncPanelPosition()
    }

    func groomNow() {
        ensureVisibleBeforeAction()
        if case .drag = state { return }
        if case .fall = state { return }
        currentSpeedX = 0
        enterState(.groom(remaining: TimeInterval.random(in: 7.5...11.0), phase: 0))
    }

    func bellyKneadNow() {
        ensureVisibleBeforeAction()
        if case .drag = state { return }
        if case .fall = state { return }
        currentSpeedX = 0
        enterState(.belly(remaining: TimeInterval.random(in: 7.5...11.0), phase: 0))
    }

    func reloadCustomClips() {
        ClipStore.shared.reload()
        canvasView.resetVideoCache()
        renderCurrentFrame(dt: 0)
    }

    func napNow() {
        ensureVisibleBeforeAction()
        if case .drag = state { return }
        if case .fall = state { return }
        currentSpeedX = 0
        enterState(.sleep(remaining: TimeInterval.random(in: 25...50), zTimer: 1.0))
        canvasView.spawnSleepZ()
    }

    func togglePigHat() {
        currentSkin = (currentSkin == .pigHat) ? .default : .pigHat
    }

    func triggerPlayfulWalk() {
        ensureVisibleBeforeAction()
        if case .drag = state { return }
        if case .fall = state { return }
        let dir = preferredDirectionForCurrentSurface()
        facingRight = dir > 0
        enterState(.walk(direction: dir, remaining: TimeInterval.random(in: 4.0...7.0), phase: 0))
    }

    func triggerZoomiesRun() {
        ensureVisibleBeforeAction()
        if case .drag = state { return }
        if case .fall = state { return }
        let dir = preferredDirectionForCurrentSurface()
        facingRight = dir > 0
        enterState(.run(direction: dir, remaining: TimeInterval.random(in: 3.0...5.2), phase: 0, dustTimer: 0.08))
        canvasView.spawnDustPuff(movingRight: dir > 0)
    }

    private func preferredDirectionForCurrentSurface() -> CGFloat {
        if let surf = attachedSurface {
            let spaceLeft = footCenter.x - surf.minX
            let spaceRight = surf.maxX - footCenter.x
            if spaceLeft < 90 && spaceRight > 90 { return 1 }
            if spaceRight < 90 && spaceLeft > 90 { return -1 }
        }
        return Bool.random() ? 1 : -1
    }

    // MARK: - Spawn & Sizing

    private func spawnAtComfortableSpot() {
        let screen = NSScreen.main ?? NSScreen.screens[0]
        if let dock = tracker.surfaces.first(where: { $0.kind == .dock && screen.frame.contains(NSPoint(x: $0.midX, y: $0.topY)) }) {
            attachedSurface = dock
            footCenter = NSPoint(x: dock.midX + min(120, dock.width * 0.2), y: dock.topY)
        } else {
            let floor = tracker.surfaces.first(where: { $0.kind == .screenFloor })
            attachedSurface = floor
            footCenter = NSPoint(x: screen.visibleFrame.maxX - 180, y: screen.visibleFrame.minY)
        }
        state = .idle(remaining: 2.2)
        currentHangRatio = PetPose.idle.surfaceHangRatio(for: currentSkin)
        syncPanelPosition()
    }

    private func updatePanelSize(_ newHeight: CGFloat) {
        windowHeight = newHeight
        let newWidth = windowWidth
        let pose = currentPoseForRender()
        let bottomMargin = windowHeight * 0.04
        let hangOffset = windowHeight * pose.surfaceHangRatio(for: currentSkin)
        let newFrame = NSRect(
            x: round(footCenter.x - newWidth * 0.5),
            y: round(footCenter.y - bottomMargin - hangOffset),
            width: newWidth,
            height: windowHeight
        )
        panel.setFrame(newFrame, display: true)
        canvasView.frame = NSRect(x: 0, y: 0, width: newWidth, height: windowHeight)
        canvasView.layoutSubtreeIfNeeded()
        renderCurrentFrame(dt: 0)
    }

    // MARK: - Main 60fps Loop

    private func tick() {
        guard !isPausedForSleep && !isHidden else { return }

        let now = ProcessInfo.processInfo.systemUptime
        let dt = min(0.05, max(0.001, now - lastTickTime))
        lastTickTime = now
        elapsed += dt
        squashTime += dt

        let scanInterval: TimeInterval
        switch state {
        case .fall, .drag, .run: scanInterval = 0.22
        case .walk: scanInterval = 0.45
        default: scanInterval = 1.2
        }
        surfaceScanAccum += dt
        if surfaceScanAccum >= scanInterval {
            surfaceScanAccum = 0
            tracker.refresh(includeAppWindows: allowWindowPerching)
            validateAttachedSurfaceAfterFullScan()
        }

        followAttachedWindowIfNeeded()

        if blinkDurationLeft > 0 {
            blinkDurationLeft = max(0, blinkDurationLeft - dt)
        } else {
            blinkTimer -= dt
            if blinkTimer <= 0 {
                blinkDurationLeft = 0.14
                blinkTimer = TimeInterval.random(in: 2.8...6.2)
            }
        }

        if chaseCursorEnabled {
            evaluateCursorChase(dt: dt)
        }
        evaluateHeadScratchHover(dt: dt)

        stepState(dt: dt)
        renderCurrentFrame(dt: dt)
    }

    /// Inspired by real Zhumi's favorite head/chin scratches: gently rubbing cursor over her head makes her squint happily!
    private func evaluateHeadScratchHover(dt: TimeInterval) {
        let mouse = NSEvent.mouseLocation
        defer { lastHoverMouse = mouse }

        if headRubCooldown > 0 {
            headRubCooldown = max(0, headRubCooldown - dt)
            headRubAccum = 0
            return
        }

        switch state {
        case .idle, .perch, .belly:
            break
        default:
            headRubAccum = 0
            return
        }

        let dx = mouse.x - footCenter.x
        let dy = mouse.y - footCenter.y
        let inHeadZone = abs(dx) < windowHeight * 0.30 && dy > windowHeight * 0.22 && dy < windowHeight * 0.82
        guard inHeadZone else {
            headRubAccum = max(0, headRubAccum - dt * 2.0)
            return
        }

        let speed = hypot(mouse.x - lastHoverMouse.x, mouse.y - lastHoverMouse.y) / max(0.001, CGFloat(dt))
        if speed > 30 && speed < 560 {
            headRubAccum += dt
            if headRubAccum >= 0.58 {
                headRubAccum = 0
                headRubCooldown = 3.2
                idleStreak = 0
                triggerBounce(intensity: 0.09)
                canvasView.spawnHeartParticles(count: 3)
                enterState(.happy(remaining: 1.8), urgent: true)
                if Double.random(in: 0...1) < 0.45 {
                    SoundPlayer.shared.playMeow(volume: 0.42, minCooldown: 4.5)
                }
            }
        } else {
            headRubAccum = max(0, headRubAccum - dt * 0.8)
        }
    }

    private func evaluateCursorChase(dt: TimeInterval) {
        switch state {
        case .drag, .fall, .landing, .happy, .meow, .transition: return
        default: break
        }

        let mouse = NSEvent.mouseLocation
        let dx = mouse.x - footCenter.x
        let dy = mouse.y - (footCenter.y + windowHeight * 0.35)
        let absDx = abs(dx)
        let absDy = abs(dy)

        guard absDy < 260 * sizeScale else { return }

        let dir: CGFloat = dx >= 0 ? 1 : -1
        if let surf = attachedSurface {
            let pad = windowWidth * 0.22
            if dir < 0 && footCenter.x <= surf.minX + pad + 12 { return }
            if dir > 0 && footCenter.x >= surf.maxX - pad - 12 { return }
        }

        let sprintThreshold: CGFloat = 185 * sizeScale
        let walkThreshold: CGFloat = 68 * sizeScale
        let keepRunThreshold: CGFloat = 110 * sizeScale

        if absDx > sprintThreshold && absDx < 950 * max(1.0, sizeScale) {
            facingRight = dir > 0
            if case .run(_, _, let phase, let dust) = state {
                state = .run(direction: dir, remaining: 0.8, phase: phase, dustTimer: dust)
            } else {
                enterState(.run(direction: dir, remaining: 0.9, phase: 0, dustTimer: 0.08), urgent: true)
                canvasView.spawnDustPuff(movingRight: dir > 0)
            }
        } else if absDx > walkThreshold && absDx <= sprintThreshold {
            facingRight = dir > 0
            if case .walk(_, _, let phase, _) = state {
                state = .walk(direction: dir, remaining: 0.6, phase: phase)
            } else if case .run(_, _, let phase, let dust) = state, absDx > keepRunThreshold {
                state = .run(direction: dir, remaining: 0.4, phase: phase, dustTimer: dust)
            } else if case .run = state {
                enterState(.walk(direction: dir, remaining: 0.8, phase: 0))
            } else {
                enterState(.walk(direction: dir, remaining: 0.8, phase: 0), urgent: true)
            }
        } else if absDx <= walkThreshold {
            // Caught up to cursor -> sit and gaze up adorably
            if case .walk = state {
                enterState(.idle(remaining: 2.0))
            } else if case .run = state {
                triggerBounce(intensity: 0.08)
                enterState(.idle(remaining: 2.2))
            }
        }
    }

    private func followAttachedWindowIfNeeded() {
        guard let surf = attachedSurface, surf.kind == .appWindow, let winID = surf.windowID else { return }
        if case .drag = state { return }
        if case .fall = state { return }

        guard let liveRect = tracker.liveWindowFrame(windowID: winID) else {
            detachAndFall()
            return
        }

        if let prev = attachedWindowLastRect {
            let dx = liveRect.origin.x - prev.origin.x
            let dy = liveRect.maxY - prev.maxY
            if abs(dx) > 0.1 || abs(dy) > 0.1 {
                footCenter.x += dx
                footCenter.y = liveRect.maxY
                let minX = liveRect.minX + 16
                let maxX = liveRect.maxX - 16
                if maxX > minX {
                    footCenter.x = min(maxX, max(minX, footCenter.x))
                }
                attachedSurface = Surface(
                    id: surf.id,
                    windowID: winID,
                    ownerPID: surf.ownerPID,
                    ownerName: surf.ownerName,
                    topY: liveRect.maxY,
                    minX: minX,
                    maxX: maxX,
                    kind: .appWindow
                )
            }
        }
        attachedWindowLastRect = liveRect
    }

    private func validateAttachedSurfaceAfterFullScan() {
        guard let surf = attachedSurface else { return }
        if case .drag = state { return }
        if case .fall = state { return }

        switch surf.kind {
        case .appWindow:
            guard let winID = surf.windowID else { return }
            if let updated = tracker.surfaces.first(where: {
                $0.windowID == winID && footCenter.x >= $0.minX - 18 && footCenter.x <= $0.maxX + 18
            }) {
                attachedSurface = updated
                footCenter.y = updated.topY
            } else {
                detachAndFall()
            }
        case .dock:
            if let updatedDock = tracker.surfaces.first(where: {
                $0.kind == .dock && footCenter.x >= $0.minX - 24 && footCenter.x <= $0.maxX + 24
            }) {
                attachedSurface = updatedDock
                footCenter.y = updatedDock.topY
            } else {
                detachAndFall()
            }
        case .screenFloor:
            break
        }
    }

    private func detachAndFall() {
        attachedSurface = nil
        attachedWindowLastRect = nil
        velocity = CGVector(dx: currentSpeedX * 0.45, dy: -20)
        currentSpeedX = 0
        enterState(.fall, urgent: true)
    }

    // MARK: - Extensible Hub-and-Spoke Transition Router

    /// Routes transitions between ANY current or future modes in O(N) via the central `.seated` (`idle`) hub:
    /// 1. Urgent physics/user actions cut in fast (`0.08s` pre-decoded dissolve).
    /// 2. Seated/perched -> run ramps briefly through a brisk `walk` first.
    /// 3. Bridge clip resolution (completely convention-driven, zero mode-specific hardcoding):
    ///    a) Direct `<from>_to_<to>.mov` if present;
    ///    b) Else `<from>_to_idle.mov` (which upon finishing automatically chains `idle_to_<to>.mov` if present!);
    ///    c) Else if already on `.seated` hub (`groom`, `meow`, future seated modes), play `idle_to_<to>.mov`;
    ///    d) Else silky zero-flicker A/B cross-dissolve fallback.
    private func locomotionMetrics(for s: State) -> (direction: CGFloat, speed: CGFloat)? {
        switch s {
        case .walk(let dir, _, _, _): return (dir, walkSpeed)
        case .run(let dir, _, _, _): return (dir, runSpeed)
        default: return nil
        }
    }

    private func enterState(_ desired: State, urgent: Bool = false) {
        if urgent {
            nextCrossfadeDuration = 0.08
            state = desired
            return
        }

        let fromHub = state.postureHub
        let fromKey = state.clipKey

        // Natural feline acceleration when launching `run` from a non-locomotion hub:
        // - If BOTH `idle_to_walk` and `walk_to_run` exist, chain them directly (zero mid-stride `walk` detour!):
        //   idle -> idle_to_walk -> walk_to_run -> run!
        // - Otherwise fall back to a brief walk warm-up before `run`.
        var resolvedTarget = desired
        if fromHub != .locomotion,
           case .run(let dir, let runRem, _, _) = desired {
            facingRight = dir > 0
            let hasWalkToRun = ClipStore.shared.transitionClipName(from: ClipSlot.walk.rawValue, to: ClipSlot.run.rawValue, skin: currentSkin) != nil
            let hasIdleToWalk = ClipStore.shared.transitionClipName(from: ClipSlot.idle.rawValue, to: ClipSlot.walk.rawValue, skin: currentSkin) != nil
            if !(hasIdleToWalk && hasWalkToRun) {
                resolvedTarget = .walk(direction: dir, remaining: 0.85, phase: 0, thenRunDuration: runRem)
            }
        }
        if case .walk(let dir, _, _, _) = resolvedTarget {
            facingRight = dir > 0
        } else if case .run(let dir, _, _, _) = resolvedTarget {
            facingRight = dir > 0
        }

        let toKey = resolvedTarget.clipKey

        // 3a) Direct convention bridge `<from>_to_<to>.mov` (with smooth horizontal speed easing for locomotion bridges!)
        if let fk = fromKey, let tk = toKey,
           let bridgeName = ClipStore.shared.transitionClipName(from: fk, to: tk, skin: currentSkin),
           let dur = ClipStore.shared.duration(named: bridgeName, skin: currentSkin) {
            var moveDir: CGFloat = 0
            var v0: CGFloat = 0
            var v1: CGFloat = 0
            if let fromLoco = locomotionMetrics(for: state),
               let toLoco = locomotionMetrics(for: resolvedTarget) {
                moveDir = toLoco.direction
                v0 = abs(currentSpeedX) > 10 ? abs(currentSpeedX) : fromLoco.speed
                v1 = toLoco.speed
            }
            nextCrossfadeDuration = 0.06
            state = .transition(
                clipName: bridgeName,
                elapsed: 0,
                duration: min(2.8, max(0.35, dur)),
                nextState: resolvedTarget,
                moveDirection: moveDir,
                startSpeed: v0,
                endSpeed: v1
            )
            return
        }

        // 3b) Exit-to-hub bridge `<from>_to_idle.mov` (chains onward via `idle_to_*` upon completion!)
        if let fk = fromKey, let tk = toKey, fk != tk, fk != ClipSlot.idle.rawValue, tk != ClipSlot.idle.rawValue,
           let exitBridge = ClipStore.shared.transitionClipName(from: fk, to: ClipSlot.idle.rawValue, skin: currentSkin),
           let dur = ClipStore.shared.duration(named: exitBridge, skin: currentSkin) {
            nextCrossfadeDuration = 0.06
            state = .transition(
                clipName: exitBridge,
                elapsed: 0,
                duration: min(2.8, max(0.35, dur)),
                nextState: resolvedTarget
            )
            return
        }

        // 3c) Already on `.seated` hub (e.g. `idle`, `groom`, `meow`, or future seated modes):
        //     - If target has direct `idle_to_<to>.mov`, play it;
        //     - If target is `run` and `idle_to_walk` + `walk_to_run` exist, start `idle_to_walk` (which chains straight into `walk_to_run`!).
        if fromHub == .seated, let tk = toKey, tk != ClipSlot.idle.rawValue {
            let firstHopTarget: String?
            if ClipStore.shared.transitionClipName(from: ClipSlot.idle.rawValue, to: tk, skin: currentSkin) != nil {
                firstHopTarget = tk
            } else if tk == ClipSlot.run.rawValue,
                      ClipStore.shared.transitionClipName(from: ClipSlot.idle.rawValue, to: ClipSlot.walk.rawValue, skin: currentSkin) != nil {
                firstHopTarget = ClipSlot.walk.rawValue
            } else {
                firstHopTarget = nil
            }
            if let hop = firstHopTarget,
               let enterBridge = ClipStore.shared.transitionClipName(from: ClipSlot.idle.rawValue, to: hop, skin: currentSkin),
               let dur = ClipStore.shared.duration(named: enterBridge, skin: currentSkin) {
                nextCrossfadeDuration = 0.06
                state = .transition(
                    clipName: enterBridge,
                    elapsed: 0,
                    duration: min(2.8, max(0.35, dur)),
                    nextState: resolvedTarget
                )
                return
            }
        }

        nextCrossfadeDuration = (fromHub == resolvedTarget.postureHub) ? 0.14 : 0.22
        state = resolvedTarget
    }

    /// On autonomous endings, waits cleanly until the current looping video returns right to its canonical
    /// Start/End neutral pose — using tight seam tolerances for fast locomotion and a dynamic ceiling
    /// scaled to the active clip's actual loop duration so long loops (like 5.5s walk) never cut early!
    private func readyForAutonomousExit(remaining nextRem: TimeInterval, seamTolerance: TimeInterval = 0.20) -> Bool {
        if nextRem > 0 { return false }
        let maxGrace = (canvasView.activeVideoLoopDuration() ?? 3.0) + 0.45
        if nextRem <= -maxGrace { return true }
        return canvasView.isActiveLoopNearSeam(tolerance: seamTolerance)
    }

    private func stepState(dt: TimeInterval) {
        switch state {
        case .idle(let remaining):
            currentSpeedX = 0
            idleStreak += dt
            faceMouseGentlyIfClose()
            let nextRem = remaining - dt
            if readyForAutonomousExit(remaining: nextRem) {
                chooseNextAutonomousBehavior()
            } else {
                state = .idle(remaining: nextRem)
            }

        case .walk(var dir, let remaining, let phase, let thenRunDur):
            idleStreak = 0
            facingRight = dir > 0
            let targetVx = dir * walkSpeed
            currentSpeedX += (targetVx - currentSpeedX) * min(1.0, CGFloat(dt) * 10.0)
            let nextX = footCenter.x + currentSpeedX * CGFloat(dt)

            if handleHorizontalSurfaceMotion(nextX: nextX, dir: &dir, isRunning: false) {
                return // Jumped off edge
            }

            let nextRem = remaining - dt
            if thenRunDur > 0 && readyForAutonomousExit(remaining: nextRem, seamTolerance: 0.14) {
                enterState(.run(direction: dir, remaining: thenRunDur, phase: 0, dustTimer: 0.08))
                canvasView.spawnDustPuff(movingRight: dir > 0)
            } else if thenRunDur == 0 && readyForAutonomousExit(remaining: nextRem, seamTolerance: 0.14) {
                if attachedSurface?.kind == .appWindow && Double.random(in: 0...1) < 0.50 {
                    enterState(.perch(remaining: TimeInterval.random(in: 7...16), phase: 0))
                } else {
                    enterState(.idle(remaining: TimeInterval.random(in: 2.5...5.5)))
                }
            } else {
                // Advance phase proportionally to actual speed so feet never skate!
                let speedFactor = Double(abs(currentSpeedX) / walkSpeed)
                state = .walk(
                    direction: dir,
                    remaining: nextRem,
                    phase: phase + dt * max(0.4, speedFactor),
                    thenRunDuration: thenRunDur
                )
            }

        case .run(var dir, let remaining, let phase, var dustTimer):
            idleStreak = 0
            facingRight = dir > 0
            let targetVx = dir * runSpeed
            currentSpeedX += (targetVx - currentSpeedX) * min(1.0, CGFloat(dt) * 9.0)
            let nextX = footCenter.x + currentSpeedX * CGFloat(dt)

            if handleHorizontalSurfaceMotion(nextX: nextX, dir: &dir, isRunning: true) {
                return // Leapt off ledge!
            }

            dustTimer -= dt
            if dustTimer <= 0 {
                canvasView.spawnDustPuff(movingRight: dir > 0)
                dustTimer = TimeInterval.random(in: 0.16...0.26)
            }

            let nextRem = remaining - dt
            if readyForAutonomousExit(remaining: nextRem, seamTolerance: 0.08) {
                // Smoothly cool down from a run into a walk (automatically chains `run_to_walk.mov` at exact seam!)
                enterState(.walk(direction: dir, remaining: TimeInterval.random(in: 2.0...3.8), phase: 0))
            } else {
                let speedFactor = Double(abs(currentSpeedX) / runSpeed)
                state = .run(
                    direction: dir,
                    remaining: nextRem,
                    phase: phase + dt * max(0.5, speedFactor),
                    dustTimer: dustTimer
                )
            }

        case .perch(let remaining, let phase):
            currentSpeedX = 0
            idleStreak += dt * 0.5
            let nextRem = remaining - dt
            if readyForAutonomousExit(remaining: nextRem) {
                chooseNextAutonomousBehavior()
            } else {
                state = .perch(remaining: nextRem, phase: phase + dt)
            }

        case .happy(let remaining):
            currentSpeedX = 0
            let nextRem = remaining - dt
            if nextRem <= 0 {
                enterState(.idle(remaining: 2.5))
            } else {
                state = .happy(remaining: nextRem)
            }

        case .meow(let remaining):
            currentSpeedX = 0
            let nextRem = remaining - dt
            if nextRem <= 0 {
                enterState(.idle(remaining: TimeInterval.random(in: 2.2...4.5)))
            } else {
                state = .meow(remaining: nextRem)
            }

        case .groom(let remaining, let phase):
            currentSpeedX = 0
            let nextRem = remaining - dt
            if readyForAutonomousExit(remaining: nextRem) {
                enterState(.idle(remaining: TimeInterval.random(in: 2.5...5.0)))
            } else {
                state = .groom(remaining: nextRem, phase: phase + dt)
            }

        case .belly(let remaining, let phase):
            currentSpeedX = 0
            let nextRem = remaining - dt
            if readyForAutonomousExit(remaining: nextRem) {
                enterState(.idle(remaining: TimeInterval.random(in: 2.5...5.0)))
            } else {
                state = .belly(remaining: nextRem, phase: phase + dt)
            }

        case .sleep(let remaining, var zTimer):
            currentSpeedX = 0
            zTimer -= dt
            if zTimer <= 0 {
                canvasView.spawnSleepZ()
                zTimer = TimeInterval.random(in: 2.2...3.4)
            }
            let nextRem = remaining - dt
            if readyForAutonomousExit(remaining: nextRem) {
                idleStreak = 0
                enterState(.idle(remaining: 3.0))
            } else {
                state = .sleep(remaining: nextRem, zTimer: zTimer)
            }

        case .transition(let clipName, let transElapsed, let transDuration, var nextState, var moveDir, let startSpeed, let endSpeed):
            if moveDir != 0 {
                facingRight = moveDir > 0
                let p = CGFloat(min(1.0, transElapsed / max(0.01, transDuration)))
                let smooth = p * p * (3.0 - 2.0 * p)
                let speed = startSpeed + (endSpeed - startSpeed) * smooth
                currentSpeedX = moveDir * speed
                let nextX = footCenter.x + currentSpeedX * CGFloat(dt)
                let prevDir = moveDir
                if handleHorizontalSurfaceMotion(nextX: nextX, dir: &moveDir, isRunning: speed > (walkSpeed + runSpeed) * 0.5) {
                    return // Leapt off ledge cleanly into `.fall`
                }
                if moveDir != prevDir {
                    nextState = nextState.updatingLocomotionDirection(moveDir)
                }
            } else {
                currentSpeedX = 0
            }

            let nextElapsed = transElapsed + dt
            if nextElapsed >= transDuration {
                // Generic multi-hop chaining: extract the pose we just arrived at (`<from>_to_<arrived>`),
                // and if `nextState` needs one more bridge hop (e.g. `sleep_to_idle -> idle_to_walk -> walk_to_run`),
                // chain it directly at the exact matching frame with zero mid-stride detours!
                let arrivedKey = clipName.components(separatedBy: "_to_").last
                if let arrived = arrivedKey,
                   let tk = nextState.clipKey,
                   arrived != tk {
                    let nextBridgeName: String?
                    if let direct = ClipStore.shared.transitionClipName(from: arrived, to: tk, skin: currentSkin) {
                        nextBridgeName = direct
                    } else if arrived == ClipSlot.idle.rawValue && tk == ClipSlot.run.rawValue {
                        nextBridgeName = ClipStore.shared.transitionClipName(from: ClipSlot.idle.rawValue, to: ClipSlot.walk.rawValue, skin: currentSkin)
                    } else {
                        nextBridgeName = nil
                    }
                    if let bridge = nextBridgeName,
                       let bridgeDur = ClipStore.shared.duration(named: bridge, skin: currentSkin) {
                        var nextMoveDir: CGFloat = 0
                        var nextV0: CGFloat = 0
                        var nextV1: CGFloat = 0
                        if arrived == ClipSlot.walk.rawValue, let toLoco = locomotionMetrics(for: nextState) {
                            facingRight = toLoco.direction > 0
                            nextMoveDir = toLoco.direction
                            nextV0 = walkSpeed
                            nextV1 = toLoco.speed
                        } else if let toLoco = locomotionMetrics(for: nextState) {
                            facingRight = toLoco.direction > 0
                        }
                        nextCrossfadeDuration = 0.05
                        state = .transition(
                            clipName: bridge,
                            elapsed: 0,
                            duration: min(2.8, max(0.35, bridgeDur)),
                            nextState: nextState,
                            moveDirection: nextMoveDir,
                            startSpeed: nextV0,
                            endSpeed: nextV1
                        )
                        return
                    }
                }
                nextCrossfadeDuration = 0.05
                state = nextState
            } else {
                state = .transition(
                    clipName: clipName,
                    elapsed: nextElapsed,
                    duration: transDuration,
                    nextState: nextState,
                    moveDirection: moveDir,
                    startSpeed: startSpeed,
                    endSpeed: endSpeed
                )
            }

        case .drag(let phase):
            currentSpeedX = 0
            let springK: CGFloat = 55.0
            let damping: CGFloat = 7.5
            let acc = -springK * pendulumAngle - damping * pendulumVel
            pendulumVel += acc * CGFloat(dt)
            pendulumAngle += pendulumVel * CGFloat(dt)
            pendulumAngle = max(-0.42, min(0.42, pendulumAngle))
            state = .drag(phase: phase + dt)

        case .fall:
            let prevY = footCenter.y
            velocity.dy -= gravity * CGFloat(dt)
            velocity.dx *= pow(0.45, CGFloat(dt))

            footCenter.x += velocity.dx * CGFloat(dt)
            footCenter.y += velocity.dy * CGFloat(dt)

            let screen = tracker.screen(containing: footCenter)
            let bounds = tracker.allScreensBounds()
            let wallMargin = windowWidth * 0.22
            if footCenter.x < bounds.minX + wallMargin {
                footCenter.x = bounds.minX + wallMargin
                velocity.dx = abs(velocity.dx) * 0.55
            } else if footCenter.x > bounds.maxX - wallMargin {
                footCenter.x = bounds.maxX - wallMargin
                velocity.dx = -abs(velocity.dx) * 0.55
            }
            if velocity.dx > 20 { facingRight = true }
            if velocity.dx < -20 { facingRight = false }

            if velocity.dy <= 0,
               let landed = tracker.landingSurface(
                    atX: footCenter.x,
                    previousY: prevY,
                    currentY: footCenter.y,
                    halfFootWidth: windowHeight * 0.28
               ) {
                land(on: landed)
                return
            }

            if footCenter.y < screen.frame.minY {
                let fallbackFloor = Surface(
                    id: "safety-floor",
                    windowID: nil,
                    ownerPID: nil,
                    ownerName: "Desktop",
                    topY: screen.frame.minY,
                    minX: screen.frame.minX,
                    maxX: screen.frame.maxX,
                    kind: .screenFloor
                )
                land(on: fallbackFloor)
            }

        case .landing(let landElapsed, let landDuration, var slideVx):
            // Feline touchdown skid brake — stays strictly inside the landed surface!
            if abs(slideVx) > 2 {
                let nextX = footCenter.x + slideVx * CGFloat(dt)
                if let surf = attachedSurface {
                    let pad = windowWidth * 0.16
                    footCenter.x = min(max(nextX, surf.minX + pad), surf.maxX - pad)
                } else {
                    footCenter.x = nextX
                }
                slideVx *= pow(0.015, CGFloat(dt))
            } else {
                slideVx = 0
            }

            let nextElapsed = landElapsed + dt
            if nextElapsed >= landDuration {
                if attachedSurface?.kind == .appWindow && Double.random(in: 0...1) < 0.65 {
                    enterState(.perch(remaining: TimeInterval.random(in: 8...18), phase: 0))
                } else {
                    enterState(.idle(remaining: TimeInterval.random(in: 2.0...4.5)))
                }
            } else {
                state = .landing(elapsed: nextElapsed, duration: landDuration, slideVx: slideVx)
            }
        }
    }

    /// Returns true if Zhumi leaped off the edge into `.fall`.
    private func handleHorizontalSurfaceMotion(nextX: CGFloat, dir: inout CGFloat, isRunning: Bool) -> Bool {
        if let surf = attachedSurface {
            let edgePadding: CGFloat = windowWidth * 0.16
            let leftBound = surf.minX + edgePadding
            let rightBound = surf.maxX - edgePadding

            if nextX < leftBound || nextX > rightBound {
                let hopChance = isRunning ? 0.36 : 0.22
                if surf.kind != .screenFloor && !chaseCursorEnabled && Double.random(in: 0...1) < hopChance {
                    let scaleSqrt = sqrt(sizeScale)
                    footCenter.x = nextX
                    attachedSurface = nil
                    attachedWindowLastRect = nil
                    velocity = CGVector(
                        dx: dir * (isRunning ? 225 : 130) * scaleSqrt,
                        dy: (isRunning ? 275 : 200) * scaleSqrt
                    )
                    currentSpeedX = 0
                    state = .fall
                    return true
                } else {
                    dir = -dir
                    facingRight = dir > 0
                    currentSpeedX = dir * (isRunning ? runSpeed * 0.55 : walkSpeed * 0.6)
                    footCenter.x = min(max(nextX, leftBound), rightBound)
                    if isRunning {
                        canvasView.spawnDustPuff(movingRight: dir > 0)
                    }
                }
            } else {
                footCenter.x = nextX
            }
        } else {
            let bounds = tracker.allScreensBounds()
            let wallPad = windowWidth * 0.22
            if nextX < bounds.minX + wallPad || nextX > bounds.maxX - wallPad {
                dir = -dir
                facingRight = dir > 0
                currentSpeedX = -currentSpeedX * 0.5
            } else {
                footCenter.x = nextX
            }
        }
        return false
    }

    private func land(on surface: Surface) {
        let impactSpeed = abs(velocity.dy)
        let slideVx = velocity.dx * 0.38
        footCenter.y = surface.topY
        velocity = .zero
        currentSpeedX = 0
        attachedSurface = surface
        attachedWindowLastRect = surface.windowID.flatMap { tracker.liveWindowFrame(windowID: $0) }

        // Stronger impact -> deeper crouch & slightly longer shock-absorption recovery!
        let crouchIntensity = min(0.18, max(0.06, impactSpeed / 4800.0))
        let landDuration: TimeInterval
        if let clipDur = ClipStore.shared.duration(for: .land, skin: currentSkin) {
            landDuration = min(2.4, max(0.55, clipDur))
        } else {
            landDuration = min(0.68, max(0.38, 0.34 + Double(impactSpeed) / 3600.0))
        }
        triggerBounce(intensity: crouchIntensity)

        // Puff subtle soft dust at paws when landing from a toss or higher drop
        if impactSpeed > 320 || abs(slideVx) > 65 {
            canvasView.spawnDustPuff(movingRight: facingRight)
            canvasView.spawnDustPuff(movingRight: !facingRight)
        }
        // Soft surprised meow if tossed from high up
        if impactSpeed > 640 {
            SoundPlayer.shared.playMeow(volume: 0.48, minCooldown: 3.0)
        }

        enterState(.landing(elapsed: 0, duration: landDuration, slideVx: slideVx), urgent: true)
    }

    private func chooseNextAutonomousBehavior() {
        if idleStreak > 24 && Double.random(in: 0...1) < 0.55 {
            idleStreak = 0
            enterState(.sleep(remaining: TimeInterval.random(in: 20...45), zTimer: 1.4))
            return
        }

        let roll = Double.random(in: 0...1)
        let onWindow = attachedSurface?.kind == .appWindow
        let wideRunway = (attachedSurface?.width ?? 600) >= 340 * sizeScale

        if onWindow && roll < 0.28 {
            enterState(.perch(remaining: TimeInterval.random(in: 7...15), phase: 0))
        } else if wideRunway && roll < 0.46 {
            let dir = preferredDirectionForCurrentSurface()
            facingRight = dir > 0
            enterState(.run(direction: dir, remaining: TimeInterval.random(in: 2.2...4.2), phase: 0, dustTimer: 0.1))
        } else if roll < 0.72 {
            let dir = preferredDirectionForCurrentSurface()
            facingRight = dir > 0
            enterState(.walk(direction: dir, remaining: TimeInterval.random(in: 3.0...6.5), phase: 0))
        } else if roll < 0.85 {
            enterState(.groom(remaining: TimeInterval.random(in: 6.0...10.0), phase: 0))
        } else if roll < 0.94 {
            enterState(.belly(remaining: TimeInterval.random(in: 5.5...9.5), phase: 0))
        } else {
            enterState(.idle(remaining: TimeInterval.random(in: 3.0...6.0)))
        }
    }

    private func faceMouseGentlyIfClose() {
        let mouse = NSEvent.mouseLocation
        let dx = mouse.x - footCenter.x
        let dy = mouse.y - (footCenter.y + windowHeight * 0.45)
        let dist = hypot(dx, dy)
        if dist < 240 * sizeScale && abs(dx) > 28 * sizeScale {
            facingRight = dx > 0
        }
    }

    // MARK: - Rendering & Procedural Life Juice

    private func currentPoseForRender() -> PetPose {
        switch state {
        case .idle:
            return blinkDurationLeft > 0 ? .blink : .idle
        case .walk(_, _, let phase, _):
            let frames = SpriteStore.shared.availableFrames(from: PetPose.walkCycle, fallback: .walk1, for: currentSkin)
            return frames[Int(phase * 6.8) % frames.count]
        case .run(_, _, let phase, _):
            let frames = SpriteStore.shared.availableFrames(from: PetPose.runCycle, fallback: .run1, for: currentSkin)
            return frames[Int(phase * 12.0) % frames.count]
        case .perch(_, let phase):
            let frames = SpriteStore.shared.availableFrames(from: PetPose.perchCycle, fallback: .perch, for: currentSkin)
            return frames[Int(phase * 1.15) % frames.count]
        case .happy, .meow:
            return .happy
        case .groom(_, let phase):
            let frames = SpriteStore.shared.availableFrames(from: PetPose.groomCycle, fallback: .groom, for: currentSkin)
            return frames[Int(phase * 2.4) % frames.count]
        case .belly(_, let phase):
            let frames = SpriteStore.shared.availableFrames(from: PetPose.bellyCycle, fallback: .belly, for: currentSkin)
            return frames[Int(phase * 2.1) % frames.count]
        case .sleep:
            return .sleep
        case .drag(let phase):
            let frames = SpriteStore.shared.availableFrames(from: PetPose.dragCycle, fallback: .drag, for: currentSkin)
            return frames[Int(phase * 6.2) % frames.count]
        case .fall:
            return .fall
        case .landing(let landElapsed, let landDuration, _):
            let progress = landElapsed / max(0.01, landDuration)
            // First 58% holds the authentic deep feline crouch absorbing impact; final 42% rises cleanly!
            let desired: PetPose = progress < 0.58 ? .land1 : .land2
            let available = SpriteStore.shared.availableFrames(from: [desired], fallback: .idle, for: currentSkin)
            return available.first ?? .idle
        case .transition:
            return .idle
        }
    }

    private func renderCurrentFrame(dt: TimeInterval) {
        let pose = currentPoseForRender()
        let videoClipName = state.clipKey
        let usingVideo = videoClipName.flatMap { ClipStore.shared.url(named: $0, skin: currentSkin) } != nil
        var scaleX: CGFloat = 1.0
        var scaleY: CGFloat = 1.0
        var rot: CGFloat = 0.0
        var offsetY: CGFloat = 0.0
        var anchorTop = false
        var shadowAlpha: Float = 1.0

        switch state {
        case .idle:
            if !usingVideo {
                let breath = sin(elapsed * 2.4) * 0.013
                scaleY += CGFloat(breath)
                scaleX -= CGFloat(breath * 0.45)
            }
        case .perch:
            if !usingVideo {
                let breath = sin(elapsed * 2.1) * 0.010
                scaleY += CGFloat(breath)
            }
        case .walk(_, _, let phase, _):
            if !usingVideo {
                let glide = sin(phase * 6.8 * .pi / 2.5)
                offsetY = CGFloat(max(0, glide)) * 0.9 * sizeScale
            }
            rot = 0
        case .run(_, _, let phase, _):
            if !usingVideo {
                let cyclePos = (phase * 12.0).truncatingRemainder(dividingBy: 6.0)
                let rawLift: CGFloat
                if cyclePos < 1.0 {
                    rawLift = 7.5 * (1.0 - CGFloat(cyclePos) * 0.7)
                } else if cyclePos < 2.0 {
                    rawLift = 0.0
                } else if cyclePos < 3.0 {
                    rawLift = 2.2 * sin(CGFloat(cyclePos - 2.0) * .pi)
                } else if cyclePos < 4.0 {
                    rawLift = 0.0
                } else if cyclePos < 5.0 {
                    rawLift = CGFloat(cyclePos - 4.0) * 9.0
                } else {
                    rawLift = 9.0 - CGFloat(cyclePos - 5.0) * 1.5
                }
                offsetY = rawLift * sizeScale
                shadowAlpha = Float(max(0.45, 1.0 - rawLift / 22.0))
            }
        case .happy:
            let joy = abs(sin(elapsed * 9.0))
            offsetY = CGFloat(joy) * 6.5 * sizeScale
            scaleY += CGFloat(joy) * 0.04
            scaleX -= CGFloat(joy) * 0.025
        case .meow:
            if !usingVideo {
                let purr = abs(sin(elapsed * 8.0))
                offsetY = CGFloat(purr) * 4.5 * sizeScale
                scaleY += CGFloat(purr) * 0.035
                scaleX -= CGFloat(purr) * 0.02
            }
        case .groom:
            // Multi-frame paw-licking & face-washing animates natively — only gentle subtle breath!
            if !usingVideo {
                let breath = sin(elapsed * 2.6) * 0.010
                scaleY += CGFloat(breath)
            }
        case .belly:
            if !usingVideo {
                let breath = sin(elapsed * 1.8) * 0.014
                scaleY += CGFloat(breath)
                scaleX += CGFloat(breath * 0.3)
            }
        case .sleep:
            if !usingVideo {
                let slowBreath = sin(elapsed * 1.35) * 0.024
                scaleY += CGFloat(slowBreath)
                scaleX -= CGFloat(slowBreath * 0.4)
            }
        case .drag:
            anchorTop = true
            rot = pendulumAngle
        case .fall:
            let stretch = min(0.08, abs(velocity.dy) / 14000.0)
            scaleY += stretch
            scaleX -= stretch * 0.6
            // Gentle feline mid-air pitch: slight nose-up when tossed upward, paws-down brace when descending
            let pitch = max(-0.14, min(0.12, velocity.dy / 6500.0))
            rot = facingRight ? pitch : -pitch
        case .landing(let landElapsed, let landDuration, _):
            if !usingVideo {
                // Subtle shock-absorb dip at initial touchdown, smoothly springing back upright
                let p = CGFloat(min(1.0, landElapsed / max(0.01, landDuration)))
                let compress = sin(min(1.0, p * 2.2) * .pi) * 0.06
                scaleX += compress * 0.7
                scaleY -= compress
            }
        case .transition:
            break
        }

        if squashTime < 0.42 {
            let t = CGFloat(squashTime)
            let wave = exp(-t * 11.5) * cos(t * 26.0) * squashIntensity
            scaleX += wave
            scaleY -= wave * 1.15
        }

        // Smoothly glide vertical surface hang offset (e.g. walk <-> window-ledge perch) instead of 1-frame snap!
        let targetHang = pose.surfaceHangRatio(for: currentSkin)
        if dt > 0 {
            currentHangRatio += (targetHang - currentHangRatio) * min(1.0, CGFloat(dt) * 14.0)
        } else {
            currentHangRatio = targetHang
        }
        syncPanelPosition()

        let keepUnflipped: Bool
        switch state {
        case .perch: keepUnflipped = true
        default: keepUnflipped = false
        }
        let videoLoops: Bool
        switch state {
        case .meow, .landing, .transition: videoLoops = false
        default: videoLoops = true
        }
        canvasView.render(
            pose: pose,
            skin: currentSkin,
            videoClipName: videoClipName,
            videoLoop: videoLoops,
            crossfadeDuration: nextCrossfadeDuration,
            facingRight: keepUnflipped ? true : facingRight,
            scaleX: scaleX,
            scaleY: scaleY,
            rotation: rot,
            offsetY: offsetY,
            anchorTop: anchorTop,
            shadowAlpha: shadowAlpha
        )
    }

    private func syncPanelPosition() {
        let bottomMargin = windowHeight * 0.04
        let hangOffset = windowHeight * currentHangRatio
        let originX = footCenter.x - windowWidth * 0.5
        let originY = footCenter.y - bottomMargin - hangOffset
        panel.setFrameOrigin(NSPoint(x: round(originX), y: round(originY)))
    }

    private func triggerBounce(intensity: CGFloat) {
        squashTime = 0
        squashIntensity = intensity
    }

    // MARK: - PetInteractionDelegate

    func petDidTap() {
        idleStreak = 0
        if case .sleep = state {
            currentSpeedX = 0
            enterState(.idle(remaining: 3.5))
            triggerBounce(intensity: 0.12)
            canvasView.spawnHeartParticles(count: 3)
            canvasView.spawnMeowBubble()
            SoundPlayer.shared.playMeow(volume: 0.48, minCooldown: 1.2)
            return
        }
        speakMeowNow(volume: 0.72)
    }

    func petDidDoubleTap() {
        idleStreak = 0
        togglePigHat()
        menuProvider?.syncSkinPreference()
    }

    func petDidBeginDrag(atScreenPoint point: NSPoint) {
        idleStreak = 0
        currentSpeedX = 0
        attachedSurface = nil
        attachedWindowLastRect = nil
        velocity = .zero
        dragOffsetFromCursor = NSPoint(x: footCenter.x - point.x, y: footCenter.y - point.y)
        lastDragX = point.x
        pendulumAngle = 0
        pendulumVel = 0
        enterState(.drag(phase: 0), urgent: true)
        tracker.refresh(includeAppWindows: allowWindowPerching)
    }

    func petDidDrag(toScreenPoint point: NSPoint) {
        let dx = point.x - lastDragX
        lastDragX = point.x
        pendulumVel -= dx * 0.24
        footCenter = NSPoint(
            x: point.x + dragOffsetFromCursor.x,
            y: point.y + dragOffsetFromCursor.y
        )
    }

    func petDidEndDrag(velocity releaseVelocity: CGVector) {
        tracker.refresh(includeAppWindows: allowWindowPerching)
        velocity = releaseVelocity
        enterState(.fall, urgent: true)
    }

    func petContextMenu() -> NSMenu {
        menuProvider?.buildActionMenu() ?? NSMenu()
    }

    private func registerSleepNotifications() {
        let nc = NSWorkspace.shared.notificationCenter
        nc.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main) { [weak self] _ in
            self?.isPausedForSleep = true
        }
        nc.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.isPausedForSleep = false
            self?.lastTickTime = ProcessInfo.processInfo.systemUptime
            self?.tracker.refresh(includeAppWindows: self?.allowWindowPerching ?? true)
        }
    }
}
