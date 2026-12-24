import AppKit
import AVFoundation
import QuartzCore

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

final class PetEngine: NSObject, PetInteractionDelegate {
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

    private enum SurfaceMotionResult {
        case moved
        case leapedOff
        case hitWall(newDirection: CGFloat)
    }

    private enum SleepVariant: String, CaseIterable {
        case curled = "sleep"
        case side = "sleep_side"
    }

    private enum GroomVariant: String, CaseIterable {
        case face = "groom"
        case slouch = "groom_slouch"
        case butt = "groom_butt"
    }

    private enum LandingTier: String, CaseIterable {
        case soft = "land_soft"
        case medium = "land"
        case high = "land_high"
        case dive = "land_dive"
    }

    private indirect enum State {
        case idle(remaining: TimeInterval)
        case walk(
            direction: CGFloat,
            remaining: TimeInterval,
            phase: TimeInterval,
            thenRunDuration: TimeInterval = 0,
            thenSleepDuration: TimeInterval = 0,
            pendingJumpSurfaceID: String? = nil,
            pendingJumpThenPerch: Bool = false
        )
        case run(direction: CGFloat, remaining: TimeInterval, phase: TimeInterval, dustTimer: TimeInterval)
        /// Wall-bump recoil & smooth 180° turnaround (plays `turn.mov` if available, else procedural bonk + front-pivot).
        case turn(
            fromDirection: CGFloat,
            toDirection: CGFloat,
            elapsed: TimeInterval,
            duration: TimeInterval,
            recoilVx: CGFloat,
            hardImpact: Bool,
            resumeWalkRemaining: TimeInterval
        )
        case perch(remaining: TimeInterval, phase: TimeInterval)
        case happy(remaining: TimeInterval)
        case meow(remaining: TimeInterval)
        case groom(remaining: TimeInterval, phase: TimeInterval, variant: GroomVariant = .face)
        case ipad(remaining: TimeInterval, phase: TimeInterval)
        case belly(remaining: TimeInterval, phase: TimeInterval)
        case sleep(remaining: TimeInterval, zTimer: TimeInterval, variant: SleepVariant = .curled)
        case drag(phase: TimeInterval)
        case fall
        case jumpUpTakeoff(elapsed: TimeInterval, duration: TimeInterval, target: Surface, targetX: CGFloat, thenPerch: Bool)
        case jumpUpAir(target: Surface, targetX: CGFloat, thenPerch: Bool)
        case jumpDownTakeoff(
            elapsed: TimeInterval,
            duration: TimeInterval,
            departingSurfaceID: String,
            departingWindowID: CGWindowID?,
            horizontalDir: CGFloat,
            thenPerchOnLanding: Bool = false
        )
        case wallClimb(onRightWall: Bool, elapsed: TimeInterval, slideVy: CGFloat)
        case landing(elapsed: TimeInterval, duration: TimeInterval, slideVx: CGFloat, tier: LandingTier = .medium)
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
            case .walk(_, let rem, let phase, let thenRun, let thenSleep, let jumpSurfID, let jumpPerch):
                return .walk(
                    direction: newDir,
                    remaining: rem,
                    phase: phase,
                    thenRunDuration: thenRun,
                    thenSleepDuration: thenSleep,
                    pendingJumpSurfaceID: jumpSurfID,
                    pendingJumpThenPerch: jumpPerch
                )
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
            case .turn: return ClipSlot.turn.rawValue
            case .perch: return ClipSlot.perch.rawValue
            case .groom(_, _, let variant): return variant.rawValue
            case .ipad: return ClipSlot.ipad.rawValue
            case .belly: return ClipSlot.belly.rawValue
            case .sleep(_, _, let variant): return variant.rawValue
            case .drag: return ClipSlot.drag.rawValue
            case .fall: return ClipSlot.fall.rawValue
            case .jumpUpTakeoff: return ClipSlot.jumpUp.rawValue
            case .jumpUpAir: return nil
            case .jumpDownTakeoff: return ClipSlot.jumpDown.rawValue
            case .wallClimb: return ClipSlot.wallClimb.rawValue
            case .landing(_, _, _, let tier): return tier.rawValue
            case .meow: return ClipSlot.meow.rawValue
            case .happy: return nil
            case .transition(let clipName, _, _, _, _, _, _): return clipName
            }
        }

        var postureHub: PostureHub {
            switch self {
            case .idle, .meow, .happy, .ipad: return .seated
            case .groom(_, _, let variant): return variant == .face ? .seated : .lying
            case .walk, .run, .turn: return .locomotion
            case .sleep, .belly: return .lying
            case .perch: return .perched
            case .drag, .fall, .jumpUpTakeoff, .jumpUpAir, .jumpDownTakeoff, .wallClimb, .landing: return .airborne
            case .transition(_, _, _, let next, _, _, _): return next.postureHub
            }
        }
    }

    let panel: PetPanel
    let canvasView: PetCanvasView
    let tracker = SurfaceTracker()

    var allowWindowPerching: Bool = true {
        didSet {
            tracker.refresh(includeAppWindows: effectiveAllowWindowPerching)
            if !effectiveAllowWindowPerching && attachedSurface?.kind == .appWindow {
                if !isBusyAirborne {
                    beginJumpDownFromWindow()
                } else {
                    detachAndFall()
                }
            }
        }
    }

    private var effectiveAllowWindowPerching: Bool {
        allowWindowPerching && currentPack.manifest.capabilities.windowPerch
    }

    var chaseCursorEnabled: Bool = false

    /// Always-On Mouse Click-Through Mode (optional menu toggle, OFF by default):
    /// - When OFF (default): direct left-drag, click, pet, and right-click ALWAYS work normally;
    ///   while you're actively typing (`keyDown` within 3.5s) and Zhumi is over the bottom input zone or near cursor,
    ///   she automatically fades to 24% & clicks through; holding `⌥ Option` over her also temporarily clicks through.
    /// - When ON: hovering near Zhumi always fades & clicks through; hold `⌥ Option` to grab/click/right-click her.
    var alwaysClickThroughEnabled: Bool = false {
        didSet {
            if !alwaysClickThroughEnabled {
                isGhostActive = false
                panel.ignoresMouseEvents = false
            }
        }
    }

    var soundEnabled: Bool {
        get { SoundPlayer.shared.isEnabled }
        set { SoundPlayer.shared.isEnabled = newValue }
    }

    /// Active Pet Pack (controls sprites, clips, sound, capabilities, circadian rhythm, and rendering curves).
    private(set) var currentPack: PetPack = PetPackStore.shared.defaultPack

    var currentPackID: String {
        currentPack.id
    }

    func selectPetPack(id: String, announce: Bool = true) {
        let target = PetPackStore.shared.pack(id: id)
        guard target.id != currentPack.id else { return }
        applyPetPack(target, announce: announce)
    }

    func cycleToNextPetPack() {
        let next = PetPackStore.shared.nextPack(after: currentPack.id)
        guard next.id != currentPack.id else { return }
        applyPetPack(next, announce: true)
    }

    func reloadPetPacks() {
        PetPackStore.shared.reload()
        SpriteStore.shared.reload()
        ClipStore.shared.reload()
        SoundPlayer.shared.reload()
        let refreshed = PetPackStore.shared.pack(id: currentPack.id)
        applyPetPack(refreshed, announce: false)
    }

    private func applyPetPack(_ pack: PetPack, announce: Bool) {
        currentPack = pack
        lastRenderedClipKey = nil
        canvasView.resetVideoCache()
        tracker.refresh(includeAppWindows: effectiveAllowWindowPerching)

        // Gracefully exit states unsupported by the newly selected Pet Pack
        let caps = pack.manifest.capabilities
        if !caps.windowPerch && attachedSurface?.kind == .appWindow {
            detachAndFall()
        } else if !caps.wallClimb, case .wallClimb = state {
            enterState(.fall, urgent: true)
        } else if (!caps.tablet || ClipStore.shared.url(for: .ipad, packID: pack.id) == nil), case .ipad = state {
            enterState(.idle(remaining: 4.0), urgent: true)
        } else if !caps.groom, case .groom = state {
            enterState(.idle(remaining: 4.0), urgent: true)
        } else if !caps.belly, case .belly = state {
            enterState(.idle(remaining: 4.0), urgent: true)
        }

        if announce {
            triggerBounce(intensity: 0.11)
            canvasView.spawnHeartParticles(count: 3)
        }
        renderCurrentFrame(dt: 0)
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
    /// Single source of truth for the display the pet is currently locked to (single-screen lock + manual drag transfer).
    /// Autonomous walks, runs, falls, wall-climbs, and window jumps NEVER cross out of `activeDisplayID`.
    private var activeDisplayID: CGDirectDisplayID = 0
    private var attachedSurface: Surface?
    private var attachedWindowLastRect: NSRect?
    private var state: State = .idle(remaining: 2.5)

    private var activeScreen: NSScreen {
        if let locked = tracker.screen(forDisplayID: activeDisplayID) {
            return locked
        }
        let fallback = (footCenter == .zero)
            ? (NSScreen.main ?? NSScreen.screens[0])
            : tracker.screen(nearestTo: footCenter)
        activeDisplayID = fallback.displayID
        return fallback
    }

    private func lockActiveDisplay(to screen: NSScreen) {
        activeDisplayID = screen.displayID
    }

    private var displayLink: CADisplayLink?
    private var lastTickTime: TimeInterval = 0
    private var elapsed: TimeInterval = 0
    private var surfaceScanAccum: TimeInterval = 0
    private var windowFollowAccum: TimeInterval = 0
    private enum CircadianPhase {
        case crepuscular // Active hours defined by `manifest.behavior.crepuscularHours`
        case midday      // Midday lounging & naps
        case lateNight   // Deep quiet nocturnal companionship

        static func current(for behavior: PetPackManifest.BehaviorConfig, date: Date = Date()) -> CircadianPhase {
            let hour = Calendar.current.component(.hour, from: date)
            if behavior.isActiveHour(hour) {
                return .crepuscular
            } else if (11...18).contains(hour) {
                return .midday
            } else {
                return .lateNight
            }
        }

        var energyDrainMultiplier: Double {
            switch self {
            case .crepuscular: return 0.80
            case .midday: return 1.00
            case .lateNight: return 1.28
            }
        }

        func sleepDurationRange(for behavior: PetPackManifest.BehaviorConfig) -> ClosedRange<TimeInterval> {
            let d = behavior.sleepDurations
            switch self {
            case .crepuscular: return d.range(for: d.active, fallback: 85...165)
            case .midday:      return d.range(for: d.midday, fallback: 105...210)
            case .lateNight:   return d.range(for: d.lateNight, fallback: 135...240)
            }
        }
    }

    private enum AutonomousActivityTag {
        case none
        case slept
        case patrolled
        case groomed
        case bellied
        case perched
        case watchedTablet
    }

    private var blinkTimer: TimeInterval = 3.2
    private var blinkDurationLeft: TimeInterval = 0
    /// Homeostatic feline energy reserve (`0.0` sleepy -> `1.0` rested). Recharges during sleep, drains when awake/active.
    private var energy: Double = 0.62
    private var lastAutonomousActivity: AutonomousActivityTag = .slept
    private var manualGroomCycleIndex: Int = 1
    private var manualSleepCycleIndex: Int = 0

    // Landing / tap squash & stretch spring
    private var squashTime: TimeInterval = 10.0
    private var squashIntensity: CGFloat = 0.0

    // Smooth horizontal velocity for natural start/stop momentum
    private var currentSpeedX: CGFloat = 0

    // Smooth vertical hang-ratio, visual scale normalizer & crossfade duration for zero-jump mode transitions
    private var currentHangRatio: CGFloat = 0.032
    private var currentVisualScale: CGFloat = 1.0
    private var lastRenderedClipKey: String?
    private var nextCrossfadeDuration: CFTimeInterval = 0.18

    // Drag pendulum physics & drop-height tracking for height-aware feline landings
    private var dragOffsetFromCursor: NSPoint = .zero
    private var lastDragX: CGFloat = 0
    private var pendulumAngle: CGFloat = 0
    private var pendulumVel: CGFloat = 0
    private var fallPeakY: CGFloat = 0
    private var fallPitchAngle: CGFloat = 0
    private var wallClimbCooldown: TimeInterval = 0
    private var wallJumpOrigin: NSPoint = .zero
    private var wallJumpLaunchVx: CGFloat = 0
    private var wallJumpLaunchVy: CGFloat = 0
    private var wallJumpOnRightWall: Bool = true
    private var wallJumpAirStarted: Bool = false
    private var isSteepDiving: Bool = false
    private var windowStayElapsed: TimeInterval = 0
    private var windowStayTarget: TimeInterval = 40.0
    private var windowOccludedScanStreak: Int = 0
    private var ignoredLandingSurfaceID: String? = nil
    private var ignoredLandingWindowID: CGWindowID? = nil
    private var ignoredLandingTimer: TimeInterval = 0
    private var pendingPerchAfterLanding: Bool = false
    private var jumpUpTakeoffBaseY: CGFloat = 0
    private var jumpDownTakeoffBase: NSPoint = .zero
    private var jumpDownDustSpawned: Bool = false

    private var isBusyAirborne: Bool {
        switch state {
        case .drag, .fall, .wallClimb, .jumpUpTakeoff, .jumpUpAir, .jumpDownTakeoff:
            return true
        default:
            return false
        }
    }

    private var isPausedForSleep = false
    private(set) var isHidden: Bool = false
    private var isGhostActive: Bool = false
    private var ghostAlpha: CGFloat = 1.0

    // Real-Zhumi head/chin scratch hover detector (gentle cursor petting)
    private var lastHoverMouse: NSPoint = .zero
    private var headRubAccum: TimeInterval = 0
    private var headRubCooldown: TimeInterval = 0

    private let baseGravity: CGFloat = 2400
    private var gravity: CGFloat { baseGravity * sizeScale }
    private var baseWalkSpeed: CGFloat { CGFloat(currentPack.manifest.behavior.baseWalkSpeed) }
    private var baseRunSpeed: CGFloat { CGFloat(currentPack.manifest.behavior.baseRunSpeed) }
    private var windowHeight: CGFloat = PetSizePreset.medium.points
    private var windowWidth: CGFloat { round(windowHeight * PetPanel.canvasAspect) }
    /// Scale factor relative to standard 175pt preset — adapts walk/run speed, leap arc, margins & cursor chase!
    private var sizeScale: CGFloat { windowHeight / PetSizePreset.medium.points }
    private var walkSpeed: CGFloat { baseWalkSpeed * sizeScale }
    private var runSpeed: CGFloat { baseRunSpeed * sizeScale }

    override init() {
        self.panel = PetPanel(height: windowHeight)
        let pSize = PetPanel.panelSize(forCatHeight: windowHeight)
        self.canvasView = PetCanvasView(frame: NSRect(origin: .zero, size: pSize))
        super.init()
        self.panel.contentView = canvasView
        self.canvasView.interactionDelegate = self

        tracker.refresh(includeAppWindows: effectiveAllowWindowPerching)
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
        lastTickTime = 0
        displayLink?.invalidate()
        let link = panel.displayLink(target: self, selector: #selector(displayLinkTick(_:)))
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    private func stopTickTimer() {
        displayLink?.invalidate()
        displayLink = nil
    }

    @objc private func displayLinkTick(_ sender: CADisplayLink) {
        tick(timestamp: sender.targetTimestamp)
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
        } else if case .wallClimb = state {
            enterState(.fall, urgent: true)
        } else if case .jumpUpAir = state {
            enterState(.fall, urgent: true)
        } else if case .jumpUpTakeoff = state {
            enterState(.idle(remaining: 3.0), urgent: true)
        } else if case .jumpDownTakeoff = state {
            enterState(.idle(remaining: 3.0), urgent: true)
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
        isGhostActive = false
        panel.ignoresMouseEvents = false
        tracker.refresh(includeAppWindows: effectiveAllowWindowPerching)
        validateAttachedSurfaceAfterFullScan()
        ghostAlpha = 0.0
        panel.alphaValue = 0.0
        panel.orderFrontRegardless()
        canvasView.setPlaybackPaused(false)
        renderCurrentFrame(dt: 0)
        startTickTimer()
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
        tracker.refresh(includeAppWindows: effectiveAllowWindowPerching)
        let screen = NSScreen.main ?? NSScreen.screens[0]
        lockActiveDisplay(to: screen)
        attachedSurface = nil
        attachedWindowLastRect = nil
        footCenter = NSPoint(x: screen.visibleFrame.midX, y: screen.visibleFrame.midY + 60)
        fallPeakY = footCenter.y
        velocity = CGVector(dx: 0, dy: 80)
        enterState(.fall, urgent: true)
        currentHangRatio = PetPose.fall.surfaceHangRatio(for: currentPack)
        SoundPlayer.shared.playVoice(for: currentPack, volume: 0.52, minCooldown: 2.0)
        syncPanelPosition()
    }

    /// Plays the active Pet Pack's voice recording with cute bounce, hearts & bubble —
    /// staying seamlessly in her current studio pose unless a custom `meow.mov` is provided.
    func speakMeowNow(volume: Float? = nil) {
        ensureVisibleBeforeAction()
        if case .drag = state { return }
        if case .fall = state { return }
        energy = max(energy, 0.54)
        lastAutonomousActivity = .slept

        triggerBounce(intensity: 0.11)
        canvasView.spawnVoiceBubble(texts: currentPack.manifest.ui.voiceBubbles)
        canvasView.spawnHeartParticles(count: 3)

        if ClipStore.shared.url(for: .meow, packID: currentPackID) != nil {
            currentSpeedX = 0
            let alreadyMeowing: Bool
            if case .meow = state { alreadyMeowing = true } else { alreadyMeowing = false }
            enterState(.meow(remaining: 1.48), urgent: true)
            if alreadyMeowing {
                canvasView.restartActiveVideo()
            }
            let pack = currentPack
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
                SoundPlayer.shared.playVoice(for: pack, volume: volume, minCooldown: 0.85)
            }
        } else {
            if case .sleep = state {
                enterState(.idle(remaining: 3.5))
            }
            SoundPlayer.shared.playVoice(for: currentPack, volume: volume, minCooldown: 0.75)
        }
    }

    func perchOnFrontmostWindow() {
        ensureVisibleBeforeAction()
        guard currentPack.manifest.capabilities.windowPerch else {
            summonToScreenCenter()
            return
        }
        allowWindowPerching = true
        tracker.refresh(includeAppWindows: true)
        guard let target = tracker.frontmostAppWindowSurface(preferringDisplayID: activeDisplayID) else {
            summonToScreenCenter()
            return
        }
        // Already on this window? Smoothly play `idle_to_perch.mov -> perch.mov`!
        if attachedSurface?.windowID == target.windowID && target.windowID != nil {
            enterState(.perch(remaining: TimeInterval.random(in: 14...26), phase: 0))
            return
        }
        // Same screen & above current position? Perform a real leap right onto the window!
        let targetOnSameScreen = (target.displayID == activeScreen.displayID)
        if !isBusyAirborne && targetOnSameScreen && target.topY > footCenter.y + 40 {
            beginJumpUpToSurface(target, thenPerch: true)
            return
        }
        // Already perched on a higher window and target window lies below? Jump down gracefully!
        if !isBusyAirborne && targetOnSameScreen && attachedSurface?.kind == .appWindow && target.topY < footCenter.y - 30 {
            let dir: CGFloat = abs(target.midX - footCenter.x) > 20
                ? (target.midX >= footCenter.x ? 1 : -1)
                : (facingRight ? 1 : -1)
            beginJumpDownFromWindow(preferredDir: dir, thenPerchOnLanding: true)
            return
        }
        if target.displayID != 0 {
            activeDisplayID = target.displayID
        }
        attachedSurface = target
        attachedWindowLastRect = target.windowID.flatMap { tracker.liveWindowFrame(windowID: $0) }
        windowStayElapsed = 0
        windowStayTarget = TimeInterval.random(in: 26...50)
        footCenter = NSPoint(x: target.midX, y: target.topY)
        velocity = .zero
        currentSpeedX = 0
        enterState(.perch(remaining: TimeInterval.random(in: 12...24), phase: 0), urgent: true)
        currentHangRatio = PetPose.perch.surfaceHangRatio(for: currentPack)
        triggerBounce(intensity: 0.14)
        canvasView.spawnHeartParticles(count: 2)
        syncPanelPosition()
    }

    private func preferredLandingX(on target: Surface) -> CGFloat {
        let pad = min(target.width * 0.28, windowWidth * 0.34)
        let lo = target.minX + pad
        let hi = target.maxX - pad
        guard lo <= hi else { return target.midX }
        return min(hi, max(lo, footCenter.x))
    }

    /// Autonomous or user-triggered real feline jump UP onto an elevated window ledge (even unfocused!).
    private func beginJumpUpToSurface(_ target: Surface, thenPerch: Bool) {
        guard !isBusyAirborne else { return }
        let landingX = preferredLandingX(on: target)
        let dx = landingX - footCenter.x
        let maxDirectJumpDx = 230 * sizeScale
        if abs(dx) > maxDirectJumpDx {
            let dir: CGFloat = dx > 0 ? 1 : -1
            let walkDist = max(40 * sizeScale, abs(dx) - 115 * sizeScale)
            let estWalk = max(0.8, min(10.0, Double(walkDist / max(36, walkSpeed))))
            enterState(.walk(
                direction: dir,
                remaining: estWalk,
                phase: 0,
                pendingJumpSurfaceID: target.id,
                pendingJumpThenPerch: thenPerch
            ))
            return
        }
        launchJumpUpTakeoff(toward: target, landingX: landingX, thenPerch: thenPerch)
    }

    private func launchJumpUpTakeoff(toward target: Surface, landingX: CGFloat, thenPerch: Bool) {
        let dur = ClipStore.shared.duration(for: .jumpUp, packID: currentPackID) ?? 0.42
        jumpUpTakeoffBaseY = footCenter.y
        if abs(landingX - footCenter.x) > 14 {
            facingRight = landingX >= footCenter.x
        }
        enterState(.jumpUpTakeoff(
            elapsed: 0,
            duration: min(2.2, max(0.32, dur)),
            target: target,
            targetX: landingX,
            thenPerch: thenPerch
        ))
    }

    /// Autonomous real feline jump DOWN from an elevated app window back to the desktop floor (or lower ledge).
    /// Automatically plays `perch_to_idle.mov` first if currently perched, then `jump_down.mov -> fall.png -> land_*.mov`!
    private func beginJumpDownFromWindow(preferredDir: CGFloat? = nil, thenPerchOnLanding: Bool = false) {
        guard !isBusyAirborne, let surf = attachedSurface, surf.kind == .appWindow else { return }
        if case .transition(_, _, _, .jumpDownTakeoff, _, _, _) = state { return }
        let screen = activeScreen
        let vf = screen.visibleFrame
        let spaceLeft = footCenter.x - vf.minX
        let spaceRight = vf.maxX - footCenter.x
        let dir: CGFloat
        if let preferred = preferredDir {
            dir = preferred >= 0 ? 1 : -1
        } else {
            // Preserve Zhumi's current facing direction whenever that side has comfortable horizontal clearance
            // so `perch -> perch_to_idle -> jump_down` NEVER snaps with a 180° horizontal mirror flip!
            let currentDir: CGFloat = facingRight ? 1 : -1
            let clearanceAhead = currentDir > 0 ? spaceRight : spaceLeft
            let minClearance = 135 * sizeScale
            if clearanceAhead >= minClearance {
                dir = currentDir
            } else {
                dir = spaceRight >= spaceLeft ? 1 : -1
            }
        }
        jumpDownTakeoffBase = footCenter
        jumpDownDustSpawned = false
        let dur = ClipStore.shared.duration(for: .jumpDown, packID: currentPackID) ?? 0.42
        enterState(.jumpDownTakeoff(
            elapsed: 0,
            duration: min(2.2, max(0.32, dur)),
            departingSurfaceID: surf.id,
            departingWindowID: surf.windowID,
            horizontalDir: dir,
            thenPerchOnLanding: thenPerchOnLanding
        ))
    }

    private func resolveAvailableGroomVariant(_ desired: GroomVariant) -> GroomVariant {
        guard ClipStore.shared.url(named: desired.rawValue, packID: currentPackID) != nil else {
            return .face
        }
        return desired
    }

    private func resolveAvailableSleepVariant(_ desired: SleepVariant) -> SleepVariant {
        guard ClipStore.shared.url(named: desired.rawValue, packID: currentPackID) != nil else {
            return .curled
        }
        return desired
    }

    private func pickNaturalGroomVariant() -> GroomVariant {
        let r = Double.random(in: 0...1)
        if r < 0.40 {
            return .face
        } else if r < 0.75 {
            return resolveAvailableGroomVariant(.slouch)
        } else {
            return resolveAvailableGroomVariant(.butt)
        }
    }

    private func pickNaturalSleepVariant(phase: CircadianPhase? = nil) -> SleepVariant {
        let p = phase ?? CircadianPhase.current(for: currentPack.manifest.behavior)
        let sideChance: Double
        switch p {
        case .midday:      sideChance = 0.55
        case .crepuscular: sideChance = 0.45
        case .lateNight:   sideChance = 0.28
        }
        return Double.random(in: 0...1) < sideChance ? resolveAvailableSleepVariant(.side) : .curled
    }

    func groomNow() {
        ensureVisibleBeforeAction()
        guard currentPack.manifest.capabilities.groom else { return }
        if isBusyAirborne { return }
        currentSpeedX = 0
        let all: [GroomVariant] = [.face, .slouch, .butt]
        let chosen = resolveAvailableGroomVariant(all[manualGroomCycleIndex % all.count])
        manualGroomCycleIndex += 1
        enterState(.groom(remaining: TimeInterval.random(in: 10.0...15.0), phase: 0, variant: chosen))
    }

    func watchTabletNow() {
        ensureVisibleBeforeAction()
        guard currentPack.manifest.capabilities.tablet else { return }
        if isBusyAirborne { return }
        currentSpeedX = 0
        if ClipStore.shared.url(for: .ipad, packID: currentPackID) != nil {
            enterState(.ipad(remaining: TimeInterval.random(in: 18.0...28.0), phase: 0))
        } else {
            enterState(.idle(remaining: 5.0))
        }
    }

    func bellyKneadNow() {
        ensureVisibleBeforeAction()
        guard currentPack.manifest.capabilities.belly else { return }
        if isBusyAirborne { return }
        currentSpeedX = 0
        enterState(.belly(remaining: TimeInterval.random(in: 7.5...11.0), phase: 0))
    }

    func napNow() {
        ensureVisibleBeforeAction()
        if isBusyAirborne { return }
        currentSpeedX = 0
        energy = min(energy, 0.35)
        let chosen: SleepVariant = (manualSleepCycleIndex % 2 == 0)
            ? resolveAvailableSleepVariant(.side)
            : .curled
        manualSleepCycleIndex += 1
        let behavior = currentPack.manifest.behavior
        let durRange = CircadianPhase.current(for: behavior).sleepDurationRange(for: behavior)
        enterState(.sleep(remaining: TimeInterval.random(in: durRange), zTimer: 1.6, variant: chosen))
    }

    func triggerPlayfulWalk() {
        ensureVisibleBeforeAction()
        if isBusyAirborne { return }
        let dir = preferredDirectionForCurrentSurface()
        enterState(.walk(direction: dir, remaining: TimeInterval.random(in: 4.0...7.0), phase: 0))
    }

    func triggerZoomiesRun() {
        ensureVisibleBeforeAction()
        if isBusyAirborne { return }
        let dir = preferredDirectionForCurrentSurface()
        enterState(.run(direction: dir, remaining: TimeInterval.random(in: 3.0...5.2), phase: 0, dustTimer: 0.08))
        canvasView.spawnDustPuff(movingRight: dir > 0)
    }

    private func preferredDirectionForCurrentSurface() -> CGFloat {
        let b = horizontalMovementBounds(for: attachedSurface)
        let spaceLeft = footCenter.x - b.minX
        let spaceRight = b.maxX - footCenter.x
        let minRunway = 140 * sizeScale
        if spaceLeft < minRunway && spaceRight > spaceLeft { return 1 }
        if spaceRight < minRunway && spaceLeft > spaceRight { return -1 }
        return Bool.random() ? 1 : -1
    }

    // MARK: - Spawn & Sizing

    private func spawnAtComfortableSpot() {
        let screen = NSScreen.main ?? NSScreen.screens[0]
        lockActiveDisplay(to: screen)
        // Prefer the quiet bottom-right corner nest on startup so Zhumi never spawns on top of center app input boxes.
        let floor = tracker.floorSurface(on: screen)
            ?? tracker.surfaces.first(where: { $0.kind == .screenFloor })
        if let dock = tracker.surfaces.first(where: { $0.kind == .dock && $0.displayID == screen.displayID }),
           dock.maxX >= screen.visibleFrame.maxX - 240 {
            attachedSurface = dock
            footCenter = NSPoint(x: dock.maxX - 90, y: dock.topY)
        } else {
            attachedSurface = floor
            footCenter = NSPoint(
                x: screen.visibleFrame.maxX - 180,
                y: floor?.topY ?? (screen.frame.minY + SurfaceTracker.screenFloorBottomPadding)
            )
        }
        state = .idle(remaining: 4.5)
        energy = 0.62
        lastAutonomousActivity = .slept
        let b = horizontalMovementBounds(for: attachedSurface)
        footCenter.x = min(max(footCenter.x, b.minX), b.maxX)
        currentHangRatio = PetPose.idle.surfaceHangRatio(for: currentPack)
        currentVisualScale = PetPose.idle.visualScale(for: currentPack)
        syncPanelPosition()
    }

    private func updatePanelSize(_ newHeight: CGFloat) {
        windowHeight = newHeight
        let b = horizontalMovementBounds(for: attachedSurface)
        footCenter.x = min(max(footCenter.x, b.minX), b.maxX)
        let pSize = PetPanel.panelSize(forCatHeight: windowHeight)
        let pose = currentPoseForRender()
        let bottomMargin = windowHeight * PetPanel.bottomMarginRatio
        let hangOffset = windowHeight * pose.surfaceHangRatio(for: currentPack)
        let newFrame = NSRect(
            x: round(footCenter.x - pSize.width * 0.5),
            y: round(footCenter.y - bottomMargin - hangOffset),
            width: pSize.width,
            height: pSize.height
        )
        panel.setFrame(newFrame, display: true)
        canvasView.frame = NSRect(origin: .zero, size: pSize)
        canvasView.layoutSubtreeIfNeeded()
        renderCurrentFrame(dt: 0)
    }

    // MARK: - Main VSync Loop (120Hz ProMotion / 60Hz DisplayLink)

    private func tick(timestamp: CFTimeInterval) {
        guard !isPausedForSleep && !isHidden else { return }

        let dt: TimeInterval
        if lastTickTime > 0 {
            dt = min(0.05, max(0.001, timestamp - lastTickTime))
        } else {
            dt = 1.0 / 120.0
        }
        lastTickTime = timestamp
        elapsed += dt
        squashTime += dt
        if wallClimbCooldown > 0 {
            wallClimbCooldown = max(0, wallClimbCooldown - dt)
        }
        if ignoredLandingTimer > 0 {
            ignoredLandingTimer = max(0, ignoredLandingTimer - dt)
            if ignoredLandingTimer <= 0 {
                ignoredLandingSurfaceID = nil
                ignoredLandingWindowID = nil
            }
        }
        if attachedSurface?.kind == .appWindow {
            windowStayElapsed += dt
        } else if attachedSurface != nil {
            windowStayElapsed = 0
        }

        let scanInterval: TimeInterval
        switch state {
        case .fall, .drag, .run, .jumpUpAir: scanInterval = 0.22
        case .walk: scanInterval = 0.45
        default: scanInterval = 1.2
        }
        surfaceScanAccum += dt
        if surfaceScanAccum >= scanInterval {
            surfaceScanAccum = 0
            tracker.refreshAsync(includeAppWindows: effectiveAllowWindowPerching) { [weak self] in
                self?.validateAttachedSurfaceAfterFullScan()
            }
        }

        windowFollowAccum += dt
        if windowFollowAccum >= 0.033 {
            windowFollowAccum = 0
            followAttachedWindowIfNeeded()
        }

        if blinkDurationLeft > 0 {
            blinkDurationLeft = max(0, blinkDurationLeft - dt)
        } else {
            blinkTimer -= dt
            if blinkTimer <= 0 {
                blinkDurationLeft = 0.14
                blinkTimer = TimeInterval.random(in: 2.8...6.2)
            }
        }

        updateFocusGhostState(dt: dt)

        if chaseCursorEnabled {
            evaluateCursorChase(dt: dt)
        }
        if !isGhostActive {
            evaluateHeadScratchHover(dt: dt)
        }

        stepState(dt: dt)
        renderCurrentFrame(dt: dt)
    }

    /// Optional mouse click-through mode (strictly OFF by default!):
    /// - Default mode (`alwaysClickThroughEnabled == false`):
    ///   - Zero click-through and zero auto-fading; click, drag, head-scratch, and right-click always work directly.
    /// - Click-through mode (`alwaysClickThroughEnabled == true`, explicitly toggled from menu):
    ///   - Hovering near Zhumi fades to 24% & passes clicks through; holding `⌥ Option` temporarily unlocks drag/right-click.
    private func updateFocusGhostState(dt: TimeInterval) {
        let isDraggingState: Bool
        if case .drag = state { isDraggingState = true } else { isDraggingState = false }
        let isInteracting = isDraggingState || canvasView.isPointerTracking

        if !alwaysClickThroughEnabled || isInteracting || chaseCursorEnabled {
            isGhostActive = false
        } else {
            // Query live WindowServer/HID Option key state directly (reliable even when ZhumiPet is inactive!).
            let optionHeld = CGEventSource.flagsState(.combinedSessionState).contains(.maskAlternate)
                || NSEvent.modifierFlags.contains(.option)

            let mouse = NSEvent.mouseLocation
            let catRect = NSRect(
                x: footCenter.x - windowWidth * 0.42,
                y: footCenter.y - windowHeight * 0.02,
                width: windowWidth * 0.84,
                height: windowHeight * 0.88
            )
            let enterRect = catRect.insetBy(dx: -24, dy: -22)
            let exitRect = catRect.insetBy(dx: -48, dy: -44)
            let cursorNear = isGhostActive ? exitRect.contains(mouse) : enterRect.contains(mouse)
            isGhostActive = !optionHeld && cursorNear
        }

        if panel.ignoresMouseEvents != isGhostActive {
            panel.ignoresMouseEvents = isGhostActive
        }

        let targetAlpha: CGFloat = isGhostActive ? 0.24 : 1.0
        ghostAlpha += (targetAlpha - ghostAlpha) * min(1.0, CGFloat(dt) * 14.0)
        if abs(ghostAlpha - targetAlpha) < 0.004 {
            ghostAlpha = targetAlpha
        }
        if abs(panel.alphaValue - ghostAlpha) > 0.002 {
            panel.alphaValue = ghostAlpha
        }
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
                // Chin/head scratches relax a real cat gently toward drowsiness without forcing immediate sleep
                energy = max(0.25, energy - 0.05)
                triggerBounce(intensity: 0.09)
                canvasView.spawnHeartParticles(count: 3)
                // Keep smooth studio video playing instead of flashing out to a static sprite PNG!
                let activeHasVideo = state.clipKey.flatMap { ClipStore.shared.url(named: $0, packID: currentPackID) } != nil
                if !activeHasVideo {
                    enterState(.happy(remaining: 1.8), urgent: true)
                }
                if Double.random(in: 0...1) < 0.45 {
                    SoundPlayer.shared.playVoice(for: currentPack, volume: 0.42, minCooldown: 4.5)
                }
            }
        } else {
            headRubAccum = max(0, headRubAccum - dt * 0.8)
        }
    }

    private func evaluateCursorChase(dt: TimeInterval) {
        switch state {
        case .drag, .fall, .jumpUpTakeoff, .jumpUpAir, .jumpDownTakeoff, .wallClimb, .landing, .happy, .meow, .transition, .turn: return
        default: break
        }

        let mouse = NSEvent.mouseLocation
        guard activeScreen.frame.contains(mouse) else { return }
        let dx = mouse.x - footCenter.x
        let dy = mouse.y - (footCenter.y + windowHeight * 0.35)
        let absDx = abs(dx)
        let absDy = abs(dy)

        guard absDy < 260 * sizeScale else { return }

        let dir: CGFloat = dx >= 0 ? 1 : -1
        let bounds = horizontalMovementBounds(for: attachedSurface)
        if dir < 0 && footCenter.x <= bounds.minX + 10 { return }
        if dir > 0 && footCenter.x >= bounds.maxX - 10 { return }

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
            if case .walk(_, _, let phase, _, _, _, _) = state {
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
        if isBusyAirborne { return }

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
                // If user drags the window the pet is perched on into another display, follow that window cleanly
                let windowHostScreen = tracker.screen(nearestTo: NSPoint(x: footCenter.x, y: footCenter.y + windowHeight * 0.45))
                if windowHostScreen.displayID != activeDisplayID {
                    lockActiveDisplay(to: windowHostScreen)
                }
                attachedSurface = Surface(
                    id: surf.id,
                    displayID: activeDisplayID,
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
        if isBusyAirborne { return }

        switch surf.kind {
        case .appWindow:
            guard let winID = surf.windowID else { return }
            if let updated = tracker.surfaces.first(where: {
                $0.windowID == winID && footCenter.x >= $0.minX - 18 && footCenter.x <= $0.maxX + 18
            }) {
                windowOccludedScanStreak = 0
                attachedSurface = updated
                footCenter.y = updated.topY
            } else if tracker.liveWindowFrame(windowID: winID) == nil {
                // Window actually closed, minimized, or left the current Space -> fall immediately
                windowOccludedScanStreak = 0
                detachAndFall()
            } else {
                // Window is still on screen, just occluded (or transient menu/sheet over ledge).
                // Never abort an active perch/jump-down bridge clip; wait 2 scans and jump down gracefully!
                if case .transition(let clipName, _, _, _, _, _, _) = state,
                   (clipName == "idle_to_perch" || clipName == "perch_to_idle") {
                    return
                }
                windowOccludedScanStreak += 1
                if windowOccludedScanStreak >= 2 {
                    windowOccludedScanStreak = 0
                    beginJumpDownFromWindow()
                }
            }
        case .dock:
            let curDisplayID = activeScreen.displayID
            if let updatedDock = tracker.surfaces.first(where: {
                $0.kind == .dock && $0.displayID == curDisplayID && footCenter.x >= $0.minX - 24 && footCenter.x <= $0.maxX + 24
            }) {
                attachedSurface = updatedDock
                footCenter.y = updatedDock.topY
            } else {
                detachAndFall()
            }
        case .screenFloor:
            if let floor = tracker.floorSurface(on: activeScreen) {
                attachedSurface = floor
                footCenter.y = floor.topY
            }
        }
    }

    private func detachAndFall() {
        attachedSurface = nil
        attachedWindowLastRect = nil
        windowOccludedScanStreak = 0
        fallPeakY = footCenter.y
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
        case .walk(let dir, _, _, _, _, _, _): return (dir, walkSpeed)
        case .run(let dir, _, _, _): return (dir, runSpeed)
        default: return nil
        }
    }

    /// Resolves physically grounded horizontal speed (`pt/s`) from the active clip's embedded Root-Motion
    /// curve synchronized to AVPlayer's live frame clock, falling back cleanly for sprite skins or custom clips.
    private func rootMotionTargetSpeed(
        clipName: String,
        elapsed: TimeInterval,
        duration: TimeInterval?,
        looping: Bool,
        fallback: CGFloat
    ) -> CGFloat {
        let live = canvasView.activeVideoPlaybackTime(forClip: clipName)
        let t = live?.time ?? elapsed
        let dur = live?.duration ?? duration ?? ClipStore.shared.duration(named: clipName, packID: currentPackID) ?? 0
        if let speed = ClipStore.shared.rootMotionSpeed(
            named: clipName,
            packID: currentPackID,
            atTime: t,
            duration: dur,
            looping: looping,
            windowHeight: windowHeight
        ) {
            let fullHeightMult = CGFloat(currentPack.manifest.rendering.fullHeightRootMotionMult[clipName] ?? 1.0)
            return speed * fullHeightMult
        }
        return fallback
    }

    /// Resolves horizontal motion direction & fallback speed envelope for any transition bridge clip.
    /// When the bridge has an embedded Root-Motion curve, the curve itself strictly governs instantaneous speed.
    private func transitionMotionParams(
        clipName: String,
        from: State,
        to: State
    ) -> (direction: CGFloat, startSpeed: CGFloat, endSpeed: CGFloat) {
        let fromLoco = locomotionMetrics(for: from)
        let toLoco = locomotionMetrics(for: to)
        if let fl = fromLoco, let tl = toLoco {
            let v0 = abs(currentSpeedX) > 10 ? abs(currentSpeedX) : fl.speed
            return (tl.direction, v0, tl.speed)
        }
        if let tl = toLoco {
            let hasRM = ClipStore.shared.rootMotionCurve(named: clipName, packID: currentPackID) != nil
            return (hasRM ? tl.direction : 0, 0, 0)
        }
        if let fl = fromLoco {
            let hasRM = ClipStore.shared.rootMotionCurve(named: clipName, packID: currentPackID) != nil
            return (hasRM ? fl.direction : 0, 0, 0)
        }
        return (0, 0, 0)
    }

    /// Single source of truth for horizontal movement bounds of `footCenter.x`.
    /// Cat nose/tail extend up to ±0.45 * windowWidth from `footCenter.x`, so screen edges enforce
    /// `0.46 * windowWidth + 4pt` padding so Zhumi NEVER walks off-screen before turning back!
    private func horizontalMovementBounds(for surface: Surface?) -> (minX: CGFloat, maxX: CGFloat) {
        let screen = activeScreen
        let vf = screen.visibleFrame
        let screenPad = windowWidth * 0.46 + 4.0
        let screenMinX = vf.minX + screenPad
        let screenMaxX = vf.maxX - screenPad

        guard let surf = surface else {
            return screenMinX <= screenMaxX ? (screenMinX, screenMaxX) : (vf.midX, vf.midX)
        }

        switch surf.kind {
        case .screenFloor:
            let lo = max(surf.minX + screenPad, screenMinX)
            let hi = min(surf.maxX - screenPad, screenMaxX)
            return lo <= hi ? (lo, hi) : (surf.midX, surf.midX)
        case .dock, .appWindow:
            let ledgePad = windowWidth * 0.24
            let lo = max(surf.minX + ledgePad, screenMinX)
            let hi = min(surf.maxX - ledgePad, screenMaxX)
            if lo <= hi {
                return (lo, hi)
            }
            // Very narrow window right at screen edge: clamp safely within the screen
            let fallbackX = min(max(surf.midX, screenMinX), screenMaxX)
            return (fallbackX, fallbackX)
        }
    }

    private func remainingDistanceAhead(direction dir: CGFloat) -> CGFloat {
        let b = horizontalMovementBounds(for: attachedSurface)
        return dir > 0 ? (b.maxX - footCenter.x) : (footCenter.x - b.minX)
    }

    private func desiredFacingRight(for target: State) -> Bool? {
        switch target {
        case .walk(let dir, _, _, _, _, _, _), .run(let dir, _, _, _):
            return dir > 0
        case .jumpUpTakeoff(_, _, _, let targetX, _):
            return abs(targetX - footCenter.x) > 12 ? (targetX >= footCenter.x) : nil
        case .jumpDownTakeoff(_, _, _, _, let dir, _):
            return dir > 0
        case .ipad:
            // Face inward so the mouse-hunting tablet stays cleanly away from screen edges
            let b = horizontalMovementBounds(for: attachedSurface)
            return (b.maxX - footCenter.x) >= (footCenter.x - b.minX)
        default:
            return nil
        }
    }

    private func bridgeEntryCrossfadeDuration() -> CFTimeInterval {
        switch state {
        case .transition, .turn:
            return 0.05
        default:
            return canvasView.isActiveLoopNearSeam(tolerance: 0.24) ? 0.05 : 0.15
        }
    }

    private func enterState(_ desired: State, urgent: Bool = false) {
        if urgent {
            if case .fall = desired {
                fallPeakY = footCenter.y
                fallPitchAngle = pendulumAngle * 0.45
            }
            if let f = desiredFacingRight(for: desired) { facingRight = f }
            // Pixel-locked fall -> landing handoff uses a razor-sharp 0.05s dissolve!
            if case .landing = desired {
                nextCrossfadeDuration = 0.05
            } else {
                nextCrossfadeDuration = 0.08
            }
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
            let hasWalkToRun = ClipStore.shared.transitionClipName(from: ClipSlot.walk.rawValue, to: ClipSlot.run.rawValue, packID: currentPackID) != nil
            let hasIdleToWalk = ClipStore.shared.transitionClipName(from: ClipSlot.idle.rawValue, to: ClipSlot.walk.rawValue, packID: currentPackID) != nil
            if !(hasIdleToWalk && hasWalkToRun) {
                resolvedTarget = .walk(direction: dir, remaining: 0.85, phase: 0, thenRunDuration: runRem)
            }
        }

        let toKey = resolvedTarget.clipKey
        let entryFade = bridgeEntryCrossfadeDuration()

        // 3a) Direct convention bridge `<from>_to_<to>.mov` (driven by embedded Root-Motion curve!)
        if let fk = fromKey, let tk = toKey,
           let bridgeName = ClipStore.shared.transitionClipName(from: fk, to: tk, packID: currentPackID),
           let dur = ClipStore.shared.duration(named: bridgeName, packID: currentPackID) {
            // Only apply new facing direction when departing from the neutral seated `idle` hub (or locomotion-to-locomotion);
            // never mirror-flip an asymmetric resting posture on frame 0 of its exit bridge!
            if fk == ClipSlot.idle.rawValue || fromHub == .locomotion,
               let f = desiredFacingRight(for: resolvedTarget) {
                facingRight = f
            }
            let m = transitionMotionParams(clipName: bridgeName, from: state, to: resolvedTarget)
            nextCrossfadeDuration = entryFade
            state = .transition(
                clipName: bridgeName,
                elapsed: 0,
                duration: min(6.0, max(0.35, dur)),
                nextState: resolvedTarget,
                moveDirection: m.direction,
                startSpeed: m.startSpeed,
                endSpeed: m.endSpeed
            )
            return
        }

        // 3b) Exit-to-hub bridge `<from>_to_idle.mov` (chains onward via `idle_to_*` upon completion!)
        if let fk = fromKey, let tk = toKey, fk != tk, fk != ClipSlot.idle.rawValue, tk != ClipSlot.idle.rawValue,
           let exitBridge = ClipStore.shared.transitionClipName(from: fk, to: ClipSlot.idle.rawValue, packID: currentPackID),
           let dur = ClipStore.shared.duration(named: exitBridge, packID: currentPackID) {
            let m = transitionMotionParams(clipName: exitBridge, from: state, to: .idle(remaining: 0))
            nextCrossfadeDuration = entryFade
            state = .transition(
                clipName: exitBridge,
                elapsed: 0,
                duration: min(6.0, max(0.35, dur)),
                nextState: resolvedTarget,
                moveDirection: m.direction,
                startSpeed: m.startSpeed,
                endSpeed: m.endSpeed
            )
            return
        }

        let fromLanding = (
            fromKey == ClipSlot.land.rawValue
            || fromKey == ClipSlot.landSoft.rawValue
            || fromKey == ClipSlot.landHigh.rawValue
            || fromKey == ClipSlot.landDive.rawValue
        )

        // 3c) Already on `.seated` hub (including `.landing`, whose final frame is pixel-locked on canonical `idle` f0!):
        if (fromHub == .seated || fromLanding), let tk = toKey, tk != ClipSlot.idle.rawValue {
            let firstHopTarget: String?
            if ClipStore.shared.transitionClipName(from: ClipSlot.idle.rawValue, to: tk, packID: currentPackID) != nil {
                firstHopTarget = tk
            } else if tk == ClipSlot.run.rawValue,
                      ClipStore.shared.transitionClipName(from: ClipSlot.idle.rawValue, to: ClipSlot.walk.rawValue, packID: currentPackID) != nil {
                firstHopTarget = ClipSlot.walk.rawValue
            } else {
                firstHopTarget = nil
            }
            if let hop = firstHopTarget,
               let enterBridge = ClipStore.shared.transitionClipName(from: ClipSlot.idle.rawValue, to: hop, packID: currentPackID),
               let dur = ClipStore.shared.duration(named: enterBridge, packID: currentPackID) {
                if let f = desiredFacingRight(for: resolvedTarget) { facingRight = f }
                let m = transitionMotionParams(clipName: enterBridge, from: state, to: resolvedTarget)
                nextCrossfadeDuration = fromLanding ? 0.05 : entryFade
                state = .transition(
                    clipName: enterBridge,
                    elapsed: 0,
                    duration: min(6.0, max(0.35, dur)),
                    nextState: resolvedTarget,
                    moveDirection: m.direction,
                    startSpeed: m.startSpeed,
                    endSpeed: m.endSpeed
                )
                return
            }
        }

        if let f = desiredFacingRight(for: resolvedTarget) { facingRight = f }
        // Pixel-locked landing -> idle uses a crisp 0.05s dissolve (all 4 landing clips end on canonical idle f0!);
        // Direct non-bridged pose shifts (`idle <-> ipad`) use a gentle solid cross-dissolve.
        if fromLanding && toKey == ClipSlot.idle.rawValue {
            nextCrossfadeDuration = 0.05
        } else if toKey == ClipSlot.ipad.rawValue || fromKey == ClipSlot.ipad.rawValue {
            nextCrossfadeDuration = 0.26
        } else {
            nextCrossfadeDuration = (fromHub == resolvedTarget.postureHub) ? 0.16 : 0.24
        }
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
        let behavior = currentPack.manifest.behavior
        let drainMult = CircadianPhase.current(for: behavior).energyDrainMultiplier
        switch state {
        case .idle(let remaining):
            currentSpeedX = 0
            energy = max(0.0, energy - (dt / 240.0) * drainMult)
            faceMouseGentlyIfClose()
            let nextRem = remaining - dt
            if readyForAutonomousExit(remaining: nextRem) {
                chooseNextAutonomousBehavior()
            } else {
                state = .idle(remaining: nextRem)
            }

        case .walk(var dir, let remaining, let phase, let thenRunDur, let thenSleepDur, let jumpSurfID, let jumpThenPerch):
            energy = max(0.0, energy - (dt / 28.0) * drainMult)
            facingRight = dir > 0
            let targetMag = rootMotionTargetSpeed(
                clipName: ClipSlot.walk.rawValue,
                elapsed: phase,
                duration: nil,
                looping: true,
                fallback: walkSpeed
            )
            let targetVx = dir * targetMag
            currentSpeedX += (targetVx - currentSpeedX) * min(1.0, CGFloat(dt) * 18.0)
            let nextX = footCenter.x + currentSpeedX * CGFloat(dt)

            switch handleHorizontalSurfaceMotion(nextX: nextX, dir: &dir, isRunning: false) {
            case .leapedOff:
                return
            case .hitWall(let newDir):
                if thenSleepDur > 0 {
                    // Reached the corner nest wall — curl right up to nap instead of bouncing back to screen center!
                    enterState(.sleep(remaining: thenSleepDur, zTimer: 2.2, variant: pickNaturalSleepVariant()))
                } else if let jid = jumpSurfID,
                          let liveTarget = tracker.surfaces.first(where: { $0.id == jid && $0.kind == .appWindow }) {
                    launchJumpUpTakeoff(toward: liveTarget, landingX: preferredLandingX(on: liveTarget), thenPerch: jumpThenPerch)
                } else {
                    beginWallBumpTurn(fromDirection: -newDir, toDirection: newDir, hardImpact: false, resumeWalkRemaining: max(2.2, remaining))
                }
                return
            case .moved:
                break
            }

            // Predictive seam-locked wall turnaround (skipped when walking to a corner nest or jump-up takeoff!)
            if thenSleepDur == 0 && jumpSurfID == nil, ClipStore.shared.url(for: .turn, packID: currentPackID) != nil {
                let distAhead = remainingDistanceAhead(direction: dir)
                let nearPrimarySeam = distAhead <= 145 * sizeScale && canvasView.isActiveLoopNearSeam(tolerance: 0.14)
                let nearSecondaryStride: Bool = {
                    guard let secondarySeam = currentPack.manifest.rendering.walkSecondarySeamTime,
                          distAhead <= 50 * sizeScale,
                          let live = canvasView.activeVideoPlaybackTime(forClip: ClipSlot.walk.rawValue) else {
                        return false
                    }
                    return abs(live.time - secondarySeam) <= 0.12
                }()
                if nearPrimarySeam || nearSecondaryStride {
                    beginWallBumpTurn(
                        fromDirection: dir,
                        toDirection: -dir,
                        hardImpact: false,
                        resumeWalkRemaining: max(2.2, remaining),
                        seamLocked: nearPrimarySeam
                    )
                    return
                }
            }

            let nextRem = remaining - dt
            if let jid = jumpSurfID {
                let liveTarget = tracker.surfaces.first(where: { $0.id == jid && $0.kind == .appWindow })
                if let liveTarget {
                    let lx = preferredLandingX(on: liveTarget)
                    let closeEnough = abs(lx - footCenter.x) <= 185 * sizeScale
                    if (closeEnough || nextRem <= 0) && readyForAutonomousExit(remaining: min(0, nextRem), seamTolerance: 0.16) {
                        launchJumpUpTakeoff(toward: liveTarget, landingX: lx, thenPerch: jumpThenPerch)
                    } else {
                        let speedFactor = Double(abs(currentSpeedX) / max(1, walkSpeed))
                        state = .walk(
                            direction: dir,
                            remaining: nextRem,
                            phase: phase + dt * max(0.4, speedFactor),
                            thenRunDuration: 0,
                            thenSleepDuration: 0,
                            pendingJumpSurfaceID: jid,
                            pendingJumpThenPerch: jumpThenPerch
                        )
                    }
                } else {
                    enterState(.idle(remaining: 2.5))
                }
            } else if thenSleepDur > 0 {
                let nearCorner = remainingDistanceAhead(direction: dir) <= 88 * sizeScale
                if (nearCorner || nextRem <= 0) && readyForAutonomousExit(remaining: min(0, nextRem), seamTolerance: 0.16) {
                    enterState(.sleep(remaining: thenSleepDur, zTimer: 2.2, variant: pickNaturalSleepVariant()))
                } else {
                    let speedFactor = Double(abs(currentSpeedX) / max(1, walkSpeed))
                    state = .walk(
                        direction: dir,
                        remaining: nextRem,
                        phase: phase + dt * max(0.4, speedFactor),
                        thenRunDuration: 0,
                        thenSleepDuration: thenSleepDur
                    )
                }
            } else if thenRunDur > 0 && readyForAutonomousExit(remaining: nextRem, seamTolerance: 0.14) {
                enterState(.run(direction: dir, remaining: thenRunDur, phase: 0, dustTimer: 0.08))
                canvasView.spawnDustPuff(movingRight: dir > 0)
            } else if thenRunDur == 0 && readyForAutonomousExit(remaining: nextRem, seamTolerance: 0.14) {
                lastAutonomousActivity = .patrolled
                if attachedSurface?.kind == .appWindow && Double.random(in: 0...1) < 0.55 {
                    enterState(.perch(remaining: TimeInterval.random(in: 18...42), phase: 0))
                } else {
                    enterState(.idle(remaining: TimeInterval.random(in: 5.0...9.0)))
                }
            } else {
                // Advance phase proportionally to actual speed so sprite fallback feet never skate!
                let speedFactor = Double(abs(currentSpeedX) / max(1, walkSpeed))
                state = .walk(
                    direction: dir,
                    remaining: nextRem,
                    phase: phase + dt * max(0.4, speedFactor),
                    thenRunDuration: thenRunDur,
                    thenSleepDuration: 0
                )
            }

        case .run(var dir, let remaining, let phase, var dustTimer):
            energy = max(0.0, energy - (dt / 11.0) * drainMult)
            facingRight = dir > 0
            let targetMag = rootMotionTargetSpeed(
                clipName: ClipSlot.run.rawValue,
                elapsed: phase,
                duration: nil,
                looping: true,
                fallback: runSpeed
            )
            let targetVx = dir * targetMag
            currentSpeedX += (targetVx - currentSpeedX) * min(1.0, CGFloat(dt) * 18.0)
            let nextX = footCenter.x + currentSpeedX * CGFloat(dt)

            switch handleHorizontalSurfaceMotion(nextX: nextX, dir: &dir, isRunning: true) {
            case .leapedOff:
                return
            case .hitWall(let newDir):
                beginWallBumpTurn(fromDirection: -newDir, toDirection: newDir, hardImpact: true, resumeWalkRemaining: TimeInterval.random(in: 2.4...4.0))
                return
            case .moved:
                break
            }

            dustTimer -= dt
            if dustTimer <= 0 {
                canvasView.spawnDustPuff(movingRight: dir > 0)
                dustTimer = TimeInterval.random(in: 0.16...0.26)
            }

            // Predictive edge braking: decelerate smoothly via `run_to_walk` BEFORE reaching any wall/ledge edge
            // instead of colliding mid-gallop and instant-flipping like an ice-skating drift!
            let distAhead = remainingDistanceAhead(direction: dir)
            let brakeMargin = 200 * sizeScale
            let mustBrakeForWall = distAhead <= brakeMargin
                && (canvasView.isActiveLoopNearSeam(tolerance: 0.28) || distAhead <= 95 * sizeScale)

            let nextRem = remaining - dt
            if mustBrakeForWall || readyForAutonomousExit(remaining: nextRem, seamTolerance: 0.08) {
                // Smoothly cool down from a run into a walk (automatically chains `run_to_walk.mov`!)
                enterState(.walk(direction: dir, remaining: TimeInterval.random(in: 2.0...3.8), phase: 0))
            } else {
                let speedFactor = Double(abs(currentSpeedX) / max(1, runSpeed))
                state = .run(
                    direction: dir,
                    remaining: nextRem,
                    phase: phase + dt * max(0.5, speedFactor),
                    dustTimer: dustTimer
                )
            }

        case .turn(let fromDir, let toDir, let turnElapsed, let turnDuration, _, let hardImpact, let resumeRem):
            energy = max(0.0, energy - (dt / 45.0) * drainMult)
            currentSpeedX = 0
            let nextElapsed = turnElapsed + dt
            // Dedicated 180° turnaround video (`turn.mov`) starts facing `fromDir` and ends facing `toDir`!
            facingRight = fromDir > 0

            // Wait until AVPlayer actually reaches the locked final frame of `turn.mov` (98.1% IoU seam!)
            // so pre-decode latency at entry never cuts the exit 2-3 frames early.
            let reachedEnd: Bool
            if let live = canvasView.activeVideoPlaybackTime(forClip: ClipSlot.turn.rawValue) {
                reachedEnd = (live.time >= live.duration - 0.025) || (nextElapsed >= turnDuration + 0.35)
            } else {
                reachedEnd = nextElapsed >= turnDuration
            }

            if reachedEnd {
                facingRight = toDir > 0
                nextCrossfadeDuration = 0.05
                state = .walk(direction: toDir, remaining: resumeRem, phase: 0)
            } else {
                state = .turn(
                    fromDirection: fromDir,
                    toDirection: toDir,
                    elapsed: nextElapsed,
                    duration: turnDuration,
                    recoilVx: 0,
                    hardImpact: hardImpact,
                    resumeWalkRemaining: resumeRem
                )
            }

        case .perch(let remaining, let phase):
            currentSpeedX = 0
            energy = max(0.0, energy - (dt / 180.0) * drainMult)
            let nextRem = remaining - dt
            if readyForAutonomousExit(remaining: nextRem) {
                lastAutonomousActivity = .perched
                chooseNextAutonomousBehavior()
            } else {
                state = .perch(remaining: nextRem, phase: phase + dt)
            }

        case .happy(let remaining):
            currentSpeedX = 0
            let nextRem = remaining - dt
            if nextRem <= 0 {
                enterState(.idle(remaining: 4.0))
            } else {
                state = .happy(remaining: nextRem)
            }

        case .meow(let remaining):
            currentSpeedX = 0
            let nextRem = remaining - dt
            if nextRem <= 0 {
                enterState(.idle(remaining: TimeInterval.random(in: 4.5...8.0)))
            } else {
                state = .meow(remaining: nextRem)
            }

        case .groom(let remaining, let phase, let variant):
            currentSpeedX = 0
            energy = max(0.0, energy - (dt / 120.0) * drainMult)
            let nextRem = remaining - dt
            if readyForAutonomousExit(remaining: nextRem) {
                lastAutonomousActivity = .groomed
                // Iconic real Zhumi combo (`IMG_3279.MOV`): finish rear grooming -> smug blink -> flop straight into side-sleep!
                let canDirectFlop = (variant == .butt)
                    && ClipStore.shared.transitionClipName(from: GroomVariant.butt.rawValue, to: SleepVariant.side.rawValue, packID: currentPackID) != nil
                    && energy < 0.65
                    && Double.random(in: 0...1) < 0.60
                if canDirectFlop {
                    let durRange = CircadianPhase.current(for: behavior).sleepDurationRange(for: behavior)
                    enterState(.sleep(
                        remaining: TimeInterval.random(in: durRange),
                        zTimer: 2.4,
                        variant: .side
                    ))
                } else {
                    enterState(.idle(remaining: TimeInterval.random(in: 4.5...8.0)))
                }
            } else {
                state = .groom(remaining: nextRem, phase: phase + dt, variant: variant)
            }

        case .ipad(let remaining, let phase):
            currentSpeedX = 0
            energy = max(0.0, energy - (dt / 170.0) * drainMult)
            let nextRem = remaining - dt
            if readyForAutonomousExit(remaining: nextRem) {
                lastAutonomousActivity = .watchedTablet
                enterState(.idle(remaining: TimeInterval.random(in: 4.5...8.5)))
            } else {
                state = .ipad(remaining: nextRem, phase: phase + dt)
            }

        case .belly(let remaining, let phase):
            currentSpeedX = 0
            energy = max(0.0, energy - (dt / 120.0) * drainMult)
            let nextRem = remaining - dt
            if readyForAutonomousExit(remaining: nextRem) {
                lastAutonomousActivity = .bellied
                enterState(.idle(remaining: TimeInterval.random(in: 4.5...8.0)))
            } else {
                state = .belly(remaining: nextRem, phase: phase + dt)
            }

        case .sleep(let remaining, var zTimer, let variant):
            currentSpeedX = 0
            energy = min(1.0, energy + dt / 145.0)
            // Only float `Zzz` for sleep variants explicitly opted into by the active Pet Pack manifest!
            if currentPack.manifest.capabilities.sleepZzzVariants.contains(variant.rawValue) {
                zTimer -= dt
                if zTimer <= 0 {
                    canvasView.spawnSleepZ()
                    zTimer = TimeInterval.random(in: 4.0...6.5)
                }
            }
            let nextRem = remaining - dt
            if readyForAutonomousExit(remaining: nextRem) {
                energy = max(energy, Double.random(in: 0.72...0.95))
                lastAutonomousActivity = .slept
                enterState(.idle(remaining: TimeInterval.random(in: 6.0...12.0)))
            } else {
                state = .sleep(remaining: nextRem, zTimer: zTimer, variant: variant)
            }

        case .transition(let clipName, let transElapsed, let transDuration, let nextState, var moveDir, let startSpeed, let endSpeed):
            if moveDir != 0 {
                facingRight = moveDir > 0
                let p = CGFloat(min(1.0, transElapsed / max(0.01, transDuration)))
                let smooth = p * p * (3.0 - 2.0 * p)
                let fallbackSpeed = startSpeed + (endSpeed - startSpeed) * smooth
                let targetMag = rootMotionTargetSpeed(
                    clipName: clipName,
                    elapsed: transElapsed,
                    duration: transDuration,
                    looping: false,
                    fallback: fallbackSpeed
                )
                if targetMag < 2.0 {
                    // Planted paws stationary -> snap cleanly to zero so braking never ice-skates!
                    currentSpeedX *= max(0, 1.0 - CGFloat(dt) * 28.0)
                    if abs(currentSpeedX) < 1.5 { currentSpeedX = 0 }
                } else {
                    currentSpeedX += (moveDir * targetMag - currentSpeedX) * min(1.0, CGFloat(dt) * 18.0)
                }
                if abs(currentSpeedX) > 0.5 {
                    let nextX = footCenter.x + currentSpeedX * CGFloat(dt)
                    let prevDir = moveDir
                    switch handleHorizontalSurfaceMotion(nextX: nextX, dir: &moveDir, isRunning: abs(currentSpeedX) > (walkSpeed + runSpeed) * 0.5) {
                    case .leapedOff:
                        return
                    case .hitWall(let newDir):
                        beginWallBumpTurn(
                            fromDirection: prevDir,
                            toDirection: newDir,
                            hardImpact: abs(currentSpeedX) > (walkSpeed + runSpeed) * 0.5,
                            resumeWalkRemaining: TimeInterval.random(in: 2.2...3.8)
                        )
                        return
                    case .moved:
                        break
                    }
                }
            } else if clipName == "wall_climb_to_fall" {
                // Authentic real-cat steep vertical wall stretch & dive (modeled on slow-motion YouTube footage):
                // Phase A (u < 0.56): hind paws stay anchored high on the vertical edge while spine & front legs
                //   visibly elongate steeply downward (~70-75°) toward the distant floor below.
                // Phase B (u >= 0.56): zero fake upward hop (`vy <= 0`), gentle wall clearance (`~125 pt/s`),
                //   releasing cleanly into a steep ~75° Newtonian dive right into `fall_dive.png -> land_dive.mov`!
                let live = canvasView.activeVideoPlaybackTime(forClip: clipName)
                let hasVideo = ClipStore.shared.url(named: clipName, packID: currentPackID) != nil
                let t = live?.time ?? (hasVideo ? 0.0 : transElapsed)
                let dur = max(0.01, live?.duration ?? transDuration)
                let u = CGFloat(min(1.0, max(0.0, t / dur)))
                let screen = activeScreen
                let vf = screen.visibleFrame
                let floorY = screen.frame.minY + SurfaceTracker.screenFloorBottomPadding
                let launchU: CGFloat = 0.56
                facingRight = wallJumpOnRightWall
                currentSpeedX = 0

                if u < launchU {
                    let stretchP = u / launchU
                    let stretchSmooth = stretchP * stretchP * (3.0 - 2.0 * stretchP)
                    let insetFrac = 0.166 + 0.040 * stretchSmooth
                    footCenter.x = wallJumpOnRightWall
                        ? (vf.maxX - insetFrac * windowWidth)
                        : (vf.minX + insetFrac * windowWidth)
                    footCenter.y = max(floorY + 24.0 * sizeScale, wallJumpOrigin.y - 24.0 * sizeScale * stretchSmooth)
                    velocity = .zero
                } else {
                    if !wallJumpAirStarted {
                        wallJumpAirStarted = true
                        canvasView.spawnDustPuff(movingRight: !wallJumpOnRightWall)
                    }
                    let takeoffX = wallJumpOnRightWall
                        ? (vf.maxX - 0.206 * windowWidth)
                        : (vf.minX + 0.206 * windowWidth)
                    let takeoffY = max(floorY + 24.0 * sizeScale, wallJumpOrigin.y - 24.0 * sizeScale)
                    let tAir = CGFloat(Double(u - launchU) * dur)
                    let prevY = footCenter.y
                    let bezelGuard = windowWidth * 0.16
                    footCenter.x = min(vf.maxX - bezelGuard, max(vf.minX + bezelGuard, takeoffX + wallJumpLaunchVx * tAir))
                    footCenter.y = takeoffY + wallJumpLaunchVy * tAir - 0.5 * gravity * tAir * tAir
                    let curVy = wallJumpLaunchVy - gravity * tAir
                    velocity = CGVector(dx: wallJumpLaunchVx, dy: curVy)
                    fallPeakY = max(fallPeakY, footCenter.y)

                    let ceilingY = vf.maxY - windowHeight * 0.85
                    if footCenter.y > ceilingY {
                        footCenter.y = ceilingY
                    }

                    // If she reaches a window ledge or the desktop floor before clip end, touch down cleanly
                    // into `land_dive.mov` (steep front-paws "handstand" landing) with zero floor clipping!
                    if curVy <= 0 {
                        if let landed = tracker.landingSurface(
                            atX: footCenter.x,
                            previousY: prevY,
                            currentY: footCenter.y,
                            halfFootWidth: windowHeight * 0.28,
                            onDisplayID: screen.displayID
                        ) {
                            facingRight = !wallJumpOnRightWall
                            fallPitchAngle = 0
                            land(on: landed)
                            return
                        }
                        if footCenter.y <= floorY {
                            let fallbackFloor = Surface(
                                id: "wall-jump-floor",
                                displayID: screen.displayID,
                                windowID: nil,
                                ownerPID: nil,
                                ownerName: "Desktop",
                                topY: floorY,
                                minX: vf.minX,
                                maxX: vf.maxX,
                                kind: .screenFloor
                            )
                            facingRight = !wallJumpOnRightWall
                            fallPitchAngle = 0
                            land(on: fallbackFloor)
                            return
                        }
                    }
                }
            } else {
                currentSpeedX = 0
            }

            let nextElapsed = transElapsed + dt
            // Lock bridge exit to AVPlayer's actual live video clock so pre-decode latency NEVER cuts
            // the final 2–6 seam-locked frames early!
            let reachedEnd: Bool
            if let live = canvasView.activeVideoPlaybackTime(forClip: clipName) {
                reachedEnd = (live.time >= live.duration - 0.018) || (nextElapsed >= transDuration + 0.45)
            } else {
                reachedEnd = nextElapsed >= transDuration
            }
            if reachedEnd {
                // Generic multi-hop chaining: extract the pose we just arrived at (`<from>_to_<arrived>`),
                // and if `nextState` needs one more bridge hop (e.g. `sleep_to_idle -> idle_to_walk -> walk_to_run`),
                // chain it directly at the exact matching frame with zero mid-stride detours!
                let arrivedKey = clipName.components(separatedBy: "_to_").last
                if let arrived = arrivedKey,
                   let tk = nextState.clipKey,
                   arrived != tk {
                    let nextBridgeName: String?
                    if let direct = ClipStore.shared.transitionClipName(from: arrived, to: tk, packID: currentPackID) {
                        nextBridgeName = direct
                    } else if arrived == ClipSlot.idle.rawValue && tk == ClipSlot.run.rawValue {
                        nextBridgeName = ClipStore.shared.transitionClipName(from: ClipSlot.idle.rawValue, to: ClipSlot.walk.rawValue, packID: currentPackID)
                    } else {
                        nextBridgeName = nil
                    }
                    if let bridge = nextBridgeName,
                       let bridgeDur = ClipStore.shared.duration(named: bridge, packID: currentPackID) {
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
                            if ClipStore.shared.rootMotionCurve(named: bridge, packID: currentPackID) != nil {
                                nextMoveDir = toLoco.direction
                            }
                        } else if arrived == ClipSlot.idle.rawValue, let f = desiredFacingRight(for: nextState) {
                            facingRight = f
                        }
                        nextCrossfadeDuration = 0.05
                        state = .transition(
                            clipName: bridge,
                            elapsed: 0,
                            duration: min(6.0, max(0.35, bridgeDur)),
                            nextState: nextState,
                            moveDirection: nextMoveDir,
                            startSpeed: nextV0,
                            endSpeed: nextV1
                        )
                        return
                    }
                }
                // If `run_to_walk` just finished right near a wall, chain directly at its exact 98% walk-frame-0 seam
                // straight into `turn.mov` instead of walking into the wall mid-stride!
                if clipName == "run_to_walk",
                   case .walk(let walkDir, let walkRem, _, _, let thenSleep, let jumpSurfID, _) = nextState,
                   thenSleep == 0 && jumpSurfID == nil,
                   ClipStore.shared.url(for: .turn, packID: currentPackID) != nil,
                   remainingDistanceAhead(direction: walkDir) <= 90 * sizeScale {
                    beginWallBumpTurn(
                        fromDirection: walkDir,
                        toDirection: -walkDir,
                        hardImpact: false,
                        resumeWalkRemaining: max(2.2, walkRem),
                        seamLocked: true
                    )
                    return
                }
                if clipName == "wall_climb_to_fall" {
                    // Hand off pixel-locked (`0.979 IoU`) from steep 70° stretch-release end frame straight
                    // into Newtonian `.fall` (`fall_dive.png`) carrying exact steep dive velocity & apex!
                    facingRight = !wallJumpOnRightWall
                    isSteepDiving = true
                    fallPitchAngle = 0
                    nextCrossfadeDuration = 0.04
                    state = .fall
                    return
                }
                if let f = desiredFacingRight(for: nextState) {
                    facingRight = f
                }
                let nextKey = nextState.clipKey
                let startsPixelLockedFromIdle = (arrivedKey == ClipSlot.idle.rawValue && (nextKey == ClipSlot.jumpUp.rawValue || nextKey == ClipSlot.jumpDown.rawValue))
                let isDirectShift = !startsPixelLockedFromIdle && ((nextKey == ClipSlot.ipad.rawValue) || (arrivedKey != nextKey && nextKey != nil))
                nextCrossfadeDuration = isDirectShift ? 0.24 : 0.05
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
            // Exact Newtonian parabolic projectile motion via Velocity-Verlet midpoint integration:
            // constant horizontal momentum in free-fall (zero artificial horizontal syrup brake!)
            // and clean gravitational acceleration `g` along Y — strictly bounded to `activeScreen`.
            let screen = activeScreen
            let vf = screen.visibleFrame
            let floorY = screen.frame.minY + SurfaceTracker.screenFloorBottomPadding

            let prevY = footCenter.y
            let prevVy = velocity.dy
            let dtF = CGFloat(dt)
            velocity.dy -= gravity * dtF

            footCenter.x += velocity.dx * dtF
            footCenter.y += 0.5 * (prevVy + velocity.dy) * dtF
            fallPeakY = max(fallPeakY, footCenter.y)

            let canWallClimb = wallClimbCooldown <= 0
                && currentPack.manifest.capabilities.wallClimb
                && ClipStore.shared.url(for: .wallClimb, packID: currentPackID) != nil

            // Catch vertical screen edges with claws instead of bouncing like a rubber ball or leaking into neighbor monitor!
            let edgeCatchInset = canWallClimb ? (windowWidth * 0.24) : (windowWidth * 0.44)
            let hitLeftWall = footCenter.x <= vf.minX + edgeCatchInset && velocity.dx < -25
            let hitRightWall = footCenter.x >= vf.maxX - edgeCatchInset && velocity.dx > 25

            if hitLeftWall || hitRightWall {
                let onRightWall = hitRightWall
                let heightAboveFloor = footCenter.y - floorY
                if canWallClimb && heightAboveFloor > 140 * sizeScale {
                    // Latch onto vertical screen edge and briskly scramble head-down to jump-off height like a real cat!
                    let clampedVy = max(-280 * sizeScale, min(80 * sizeScale, velocity.dy * 0.50))
                    velocity = .zero
                    facingRight = onRightWall
                    triggerBounce(intensity: 0.055)
                    canvasView.spawnDustPuff(movingRight: !onRightWall)
                    enterState(.wallClimb(onRightWall: onRightWall, elapsed: 0, slideVy: clampedVy), urgent: true)
                    return
                } else {
                    // Already close to floor (or sprite skin): absorb horizontal impact cleanly with zero rubber bounce!
                    let wallMargin = windowWidth * 0.44
                    footCenter.x = onRightWall ? (vf.maxX - wallMargin) : (vf.minX + wallMargin)
                    velocity.dx = 0
                }
            } else if wallClimbCooldown <= 0 {
                // Keep safely inside horizontal bounds when drifting toward an edge (never snap during wall dismount hop!)
                let wallMargin = windowWidth * 0.44
                if footCenter.x < vf.minX + wallMargin && velocity.dx <= 0 {
                    footCenter.x = vf.minX + wallMargin
                    velocity.dx = 0
                } else if footCenter.x > vf.maxX - wallMargin && velocity.dx >= 0 {
                    footCenter.x = vf.maxX - wallMargin
                    velocity.dx = 0
                }
            } else {
                // Even during wall-dismount cooldown, strictly guard against crossing the physical bezel into another monitor!
                let bezelGuard = windowWidth * 0.16
                if footCenter.x < vf.minX + bezelGuard {
                    footCenter.x = vf.minX + bezelGuard
                    if velocity.dx < 0 { velocity.dx = 0 }
                } else if footCenter.x > vf.maxX - bezelGuard {
                    footCenter.x = vf.maxX - bezelGuard
                    if velocity.dx > 0 { velocity.dx = 0 }
                }
            }

            // Soft top ceiling stop (absorbs upward speed cleanly without rubber-ball rebound!)
            let ceilingY = vf.maxY - windowHeight * 0.85
            if footCenter.y > ceilingY {
                footCenter.y = ceilingY
                if velocity.dy > 0 {
                    velocity.dy = 0
                }
            }
            if velocity.dx > 28 { facingRight = true }
            if velocity.dx < -28 { facingRight = false }

            // Smoothly align body pitch to the parabolic tangent while rising, leveling to 0.0°
            // front-paws-first brace during descent so `fall.png -> land_*.mov` matches seamlessly!
            let targetPitch: CGFloat
            if velocity.dy > 0 {
                let climbAngle = atan2(velocity.dy, max(360 * sizeScale, abs(velocity.dx)))
                let mag = min(0.22, climbAngle * 0.26)
                targetPitch = facingRight ? mag : -mag
            } else {
                targetPitch = 0.0
            }
            fallPitchAngle += (targetPitch - fallPitchAngle) * min(1.0, dtF * 12.0)

            if velocity.dy <= 0,
               let landed = tracker.landingSurface(
                    atX: footCenter.x,
                    previousY: prevY,
                    currentY: footCenter.y,
                    halfFootWidth: windowHeight * 0.28,
                    onDisplayID: screen.displayID,
                    ignoringSurfaceID: ignoredLandingSurfaceID,
                    ignoringWindowID: ignoredLandingWindowID
               ) {
                land(on: landed)
                return
            }

            if footCenter.y < floorY {
                let fallbackFloor = Surface(
                    id: "safety-floor",
                    displayID: screen.displayID,
                    windowID: nil,
                    ownerPID: nil,
                    ownerName: "Desktop",
                    topY: floorY,
                    minX: screen.visibleFrame.minX,
                    maxX: screen.visibleFrame.maxX,
                    kind: .screenFloor
                )
                land(on: fallbackFloor)
            }

        case .jumpUpTakeoff(let jElapsed, let jDur, let target, let targetX, let thenPerch):
            currentSpeedX = 0
            if abs(targetX - footCenter.x) > 12 {
                facingRight = targetX >= footCenter.x
            }
            let live = canvasView.activeVideoPlaybackTime(forClip: ClipSlot.jumpUp.rawValue)
            let hasVideo = ClipStore.shared.url(for: .jumpUp, packID: currentPackID) != nil
            let t = live?.time ?? (hasVideo ? 0.0 : jElapsed)
            let dur = max(0.05, live?.duration ?? jDur)
            let u = CGFloat(min(1.0, max(0.0, t / dur)))
            if jElapsed == 0 {
                jumpUpTakeoffBaseY = footCenter.y
            }
            // During the final explosive push-off (u = 0.76..1.00), begin lifting off the floor cleanly
            if u > 0.76 {
                let liftU = (u - 0.76) / 0.24
                let smoothLift = liftU * liftU
                footCenter.y = jumpUpTakeoffBaseY + 26.0 * sizeScale * smoothLift
            }
            let nextElapsed = jElapsed + dt
            let reachedEnd = (live != nil)
                ? (live!.time >= live!.duration - 0.018 || nextElapsed >= jDur + 0.45)
                : (nextElapsed >= jDur)
            if reachedEnd {
                let liveTarget = tracker.surfaces.first(where: { $0.id == target.id && $0.kind == .appWindow }) ?? target
                let liveTargetX = min(liveTarget.maxX - 24, max(liveTarget.minX + 24, targetX))
                let screen = activeScreen
                let dy = max(32.0 * sizeScale, liveTarget.topY - footCenter.y)
                let headroom = max(24.0 * sizeScale, screen.visibleFrame.maxY - 28.0 * sizeScale - liveTarget.topY)
                let apexClear = min(56.0 * sizeScale, max(24.0 * sizeScale, headroom * 0.48))
                let vy0 = sqrt(2.0 * gravity * (dy + apexClear))
                let tUp = vy0 / gravity
                let tDown = sqrt(2.0 * apexClear / gravity)
                let tTotal = max(0.22, tUp + tDown)
                let vx0 = max(-980.0 * sizeScale, min(980.0 * sizeScale, (liveTargetX - footCenter.x) / tTotal))

                attachedSurface = nil
                attachedWindowLastRect = nil
                velocity = CGVector(dx: vx0, dy: vy0)
                fallPeakY = liveTarget.topY + apexClear
                fallPitchAngle = 0
                canvasView.spawnDustPuff(movingRight: !facingRight)
                nextCrossfadeDuration = 0.04
                state = .jumpUpAir(target: liveTarget, targetX: liveTargetX, thenPerch: thenPerch)
            } else {
                state = .jumpUpTakeoff(elapsed: nextElapsed, duration: jDur, target: target, targetX: targetX, thenPerch: thenPerch)
            }

        case .jumpUpAir(let target, let targetX, let thenPerch):
            let screen = activeScreen
            let vf = screen.visibleFrame
            let prevY = footCenter.y
            let prevVy = velocity.dy
            let dtF = CGFloat(dt)
            velocity.dy -= gravity * dtF
            let edgeMargin = windowWidth * 0.36
            footCenter.x = min(vf.maxX - edgeMargin, max(vf.minX + edgeMargin, footCenter.x + velocity.dx * dtF))
            footCenter.y += 0.5 * (prevVy + velocity.dy) * dtF
            fallPeakY = max(fallPeakY, footCenter.y)

            let ceilingY = vf.maxY - windowHeight * 0.72
            if footCenter.y > ceilingY {
                footCenter.y = ceilingY
                if velocity.dy > 0 { velocity.dy = 0 }
            }
            if velocity.dx > 20 { facingRight = true }
            if velocity.dx < -20 { facingRight = false }

            // Gentle upward tilt while rising in `jump_up.png`, leveling smoothly to 0° in `fall.png` for touchdown
            let targetPitch: CGFloat
            if velocity.dy > 40 * sizeScale {
                let mag = min(0.16, (velocity.dy / max(450 * sizeScale, abs(velocity.dx) + 250 * sizeScale)) * 0.14)
                targetPitch = facingRight ? mag : -mag
            } else {
                targetPitch = 0.0
            }
            fallPitchAngle += (targetPitch - fallPitchAngle) * min(1.0, dtF * 14.0)

            // Refresh live target window frame in case user nudged the window mid-leap
            let liveTarget: Surface? = {
                if let winID = target.windowID, let rect = tracker.liveWindowFrame(windowID: winID) {
                    return Surface(
                        id: target.id,
                        displayID: screen.displayID,
                        windowID: winID,
                        ownerPID: target.ownerPID,
                        ownerName: target.ownerName,
                        topY: rect.maxY,
                        minX: max(vf.minX + 6, rect.minX + 14),
                        maxX: min(vf.maxX - 6, rect.maxX - 14),
                        kind: .appWindow
                    )
                }
                return tracker.surfaces.first(where: { $0.id == target.id && $0.displayID == screen.displayID && $0.kind == .appWindow })
            }()

            if velocity.dy <= 0 {
                if let lt = liveTarget,
                   footCenter.x >= lt.minX - 24 && footCenter.x <= lt.maxX + 24,
                   prevY >= lt.topY - 10 && footCenter.y <= lt.topY + 8 {
                    footCenter.x = min(lt.maxX - 16, max(lt.minX + 16, footCenter.x))
                    pendingPerchAfterLanding = thenPerch
                    fallPitchAngle = 0
                    land(on: lt, forceSoftTier: true)
                    return
                }
                // Fallback if target window vanished mid-jump: fall onto any lower surface / desktop floor on activeScreen
                if let landed = tracker.landingSurface(
                    atX: footCenter.x,
                    previousY: prevY,
                    currentY: footCenter.y,
                    halfFootWidth: windowHeight * 0.28,
                    onDisplayID: screen.displayID
                ) {
                    pendingPerchAfterLanding = (landed.kind == .appWindow && thenPerch)
                    fallPitchAngle = 0
                    land(on: landed)
                    return
                }
                let floorY = screen.frame.minY + SurfaceTracker.screenFloorBottomPadding
                if footCenter.y < floorY {
                    let fallbackFloor = Surface(
                        id: "jump-fallback-floor",
                        displayID: screen.displayID,
                        windowID: nil,
                        ownerPID: nil,
                        ownerName: "Desktop",
                        topY: floorY,
                        minX: vf.minX,
                        maxX: vf.maxX,
                        kind: .screenFloor
                    )
                    pendingPerchAfterLanding = false
                    fallPitchAngle = 0
                    land(on: fallbackFloor)
                    return
                }
            }
            state = .jumpUpAir(target: liveTarget ?? target, targetX: targetX, thenPerch: thenPerch)

        case .jumpDownTakeoff(let jElapsed, let jDur, let departingID, let departingWinID, let dir, let thenPerchOnLanding):
            currentSpeedX = 0
            facingRight = dir > 0
            let live = canvasView.activeVideoPlaybackTime(forClip: ClipSlot.jumpDown.rawValue)
            let hasVideo = ClipStore.shared.url(for: .jumpDown, packID: currentPackID) != nil
            let t = live?.time ?? (hasVideo ? 0.0 : jElapsed)
            let dur = max(0.05, live?.duration ?? jDur)
            let u = CGFloat(min(1.0, max(0.0, t / dur)))
            if jElapsed == 0 {
                jumpDownTakeoffBase = footCenter
                jumpDownDustSpawned = false
            }
            // During the forward push-off phase (u = 0.66..1.00), smoothly glide forward & downward off the ledge
            // so `jump_down.mov -> fall.png` has zero frozen pause and zero upward hop!
            if u > 0.66 {
                let p = min(1.0, max(0.0, (u - 0.66) / 0.34))
                let sm = p * p * (3.0 - 2.0 * p)
                let screen = activeScreen
                let vf = screen.visibleFrame
                let edgeMargin = windowWidth * 0.44
                let rawX = jumpDownTakeoffBase.x + dir * 26.0 * sizeScale * sm
                footCenter.x = min(vf.maxX - edgeMargin, max(vf.minX + edgeMargin, rawX))
                footCenter.y = jumpDownTakeoffBase.y - 10.0 * sizeScale * sm
                if !jumpDownDustSpawned && u >= 0.72 {
                    jumpDownDustSpawned = true
                    canvasView.spawnDustPuff(movingRight: !facingRight)
                }
            }
            let nextElapsed = jElapsed + dt
            let reachedEnd = (live != nil)
                ? (live!.time >= live!.duration - 0.018 || nextElapsed >= jDur + 0.45)
                : (nextElapsed >= jDur)
            if reachedEnd {
                attachedSurface = nil
                attachedWindowLastRect = nil
                windowOccludedScanStreak = 0
                ignoredLandingSurfaceID = departingID
                ignoredLandingWindowID = departingWinID
                ignoredLandingTimer = 0.38
                pendingPerchAfterLanding = thenPerchOnLanding
                fallPeakY = jumpDownTakeoffBase.y
                fallPitchAngle = 0
                isSteepDiving = false
                velocity = CGVector(dx: dir * 135.0 * sizeScale, dy: -35.0 * sizeScale)
                nextCrossfadeDuration = 0.04
                state = .fall
            } else {
                state = .jumpDownTakeoff(
                    elapsed: nextElapsed,
                    duration: jDur,
                    departingSurfaceID: departingID,
                    departingWindowID: departingWinID,
                    horizontalDir: dir,
                    thenPerchOnLanding: thenPerchOnLanding
                )
            }

        case .wallClimb(let onRightWall, let climbElapsed, var slideVy):
            // Real head-down feline vertical screen-edge climb:
            // High up on the screen edge, Zhumi scrambles briskly downward (`~175 pt/s`, matched to 1.95s 60fps
            // `wall_climb.mov`). Still HIGH above the floor (~355pt / ~38% up the screen — ~2x body lengths!),
            // she stops crawling, anchors her hind claws, reaches her front paws far downward, elongates her
            // spine, and pushes off the wall in a true feline jump (`wall_climb_to_fall -> fall -> land`)!
            let dtF = CGFloat(dt)
            let screen = activeScreen
            let vf = screen.visibleFrame
            let floorY = screen.frame.minY + SurfaceTracker.screenFloorBottomPadding

            // Exact flush paw-to-screen-edge anchor (`0.166 * windowWidth` at visualScale=1.18 puts gripping paws right on `vf.minX`/`vf.maxX`)
            let wallFootX = onRightWall
                ? (vf.maxX - 0.166 * windowWidth)
                : (vf.minX + 0.166 * windowWidth)
            footCenter.x += (wallFootX - footCenter.x) * min(1.0, dtF * 24.0)
            facingRight = onRightWall

            // Locked to brisk 1.95s 60fps planted-paw scramble cadence so every gripping paw drives Zhumi swiftly down!
            let stepCadence = 1.0 + 0.14 * CGFloat(sin(climbElapsed * 19.4))
            let targetVy = -175.0 * sizeScale * stepCadence
            slideVy += (targetVy - slideVy) * min(1.0, dtF * 14.0)
            footCenter.y += slideVy * dtF

            // Keep tail safely below menu bar if latched near the top corner
            let ceilingY = vf.maxY - windowHeight * 0.88
            if footCenter.y > ceilingY {
                footCenter.y = ceilingY
                if slideVy > 0 { slideVy = 0 }
            }

            // Real cats never gecko-crawl all the way to the bottom corner: from high up (~355pt / 38% screen height),
            // anchor hind paws on the wall, stretch front paws far down toward the ground, push off, and leap!
            let hasHighJumpOff = ClipStore.shared.transitionClipName(
                from: ClipSlot.wallClimb.rawValue,
                to: ClipSlot.fall.rawValue,
                packID: currentPackID
            ) != nil
            if hasHighJumpOff {
                let jumpTriggerHeight = min(380.0 * sizeScale, vf.height * 0.45)
                let jumpWindowY = floorY + jumpTriggerHeight
                let forceJumpY = floorY + max(145.0 * sizeScale, jumpTriggerHeight - 48.0 * sizeScale)
                let readyAfterCatch = climbElapsed >= 0.16
                let shouldJump = readyAfterCatch && (
                    footCenter.y <= forceJumpY
                    || (footCenter.y <= jumpWindowY && canvasView.isActiveLoopNearSeam(tolerance: 0.24))
                )
                if shouldJump {
                    wallJumpOnRightWall = onRightWall
                    wallJumpOrigin = NSPoint(x: wallFootX, y: footCenter.y)
                    // Real slow-motion feline wall dive: ZERO upward bounce (`vy <= 0`), gentle outward
                    // clearance (`~125 pt/s`) so she dives steeply (~75°) down near the base of the wall!
                    wallJumpLaunchVx = (onRightWall ? -1.0 : 1.0) * 125.0 * sizeScale
                    wallJumpLaunchVy = -40.0 * sizeScale
                    wallJumpAirStarted = false
                    isSteepDiving = true
                    wallClimbCooldown = 0.80
                    attachedSurface = nil
                    attachedWindowLastRect = nil
                    velocity = .zero
                    currentSpeedX = 0
                    fallPeakY = footCenter.y
                    facingRight = onRightWall
                    enterState(.fall)
                    return
                }
                state = .wallClimb(onRightWall: onRightWall, elapsed: climbElapsed + dt, slideVy: slideVy)
            } else {
                // Clean fallback for skins without `wall_climb_to_fall.mov` (e.g. pigHat sprites)
                let dismountHeight = floorY + min(220.0 * sizeScale, vf.height * 0.26)
                if footCenter.y <= dismountHeight && climbElapsed >= 0.16 {
                    let inward: CGFloat = onRightWall ? -1.0 : 1.0
                    wallClimbCooldown = 0.60
                    facingRight = inward > 0
                    footCenter.x += inward * 28.0 * sizeScale
                    velocity = CGVector(dx: inward * 220.0 * sizeScale, dy: 140.0 * sizeScale)
                    fallPeakY = footCenter.y + 30.0 * sizeScale
                    fallPitchAngle = 0
                    enterState(.fall, urgent: true)
                } else {
                    state = .wallClimb(onRightWall: onRightWall, elapsed: climbElapsed + dt, slideVy: slideVy)
                }
            }

        case .landing(let landElapsed, let landDuration, var slideVx, let tier):
            // Feline touchdown skid brake — stays cleanly inside landed surface & eases gently inside screen bounds!
            let b = horizontalMovementBounds(for: attachedSurface)
            if abs(slideVx) > 2 {
                let nextX = footCenter.x + slideVx * CGFloat(dt)
                if (slideVx > 0 && nextX > b.maxX) || (slideVx < 0 && nextX < b.minX) {
                    footCenter.x = min(max(nextX, b.minX), b.maxX)
                } else {
                    footCenter.x = nextX
                }
                slideVx *= pow(0.015, CGFloat(dt))
            } else {
                slideVx = 0
            }
            if footCenter.x < b.minX {
                footCenter.x += (b.minX - footCenter.x) * min(1.0, CGFloat(dt) * 6.0)
            } else if footCenter.x > b.maxX {
                footCenter.x += (b.maxX - footCenter.x) * min(1.0, CGFloat(dt) * 6.0)
            }

            let nextElapsed = landElapsed + dt
            let landReachedEnd: Bool
            if let live = canvasView.activeVideoPlaybackTime(forClip: tier.rawValue) {
                landReachedEnd = (live.time >= live.duration - 0.018) || (nextElapsed >= landDuration + 0.45)
            } else {
                landReachedEnd = nextElapsed >= landDuration
            }
            if landReachedEnd {
                let shouldPerch = pendingPerchAfterLanding || (attachedSurface?.kind == .appWindow && Double.random(in: 0...1) < 0.72)
                pendingPerchAfterLanding = false
                if attachedSurface?.kind == .appWindow && shouldPerch {
                    enterState(.perch(remaining: TimeInterval.random(in: 12...26), phase: 0))
                } else {
                    enterState(.idle(remaining: TimeInterval.random(in: 2.0...4.5)))
                }
            } else {
                state = .landing(elapsed: nextElapsed, duration: landDuration, slideVx: slideVx, tier: tier)
            }
        }
    }

    private func beginWallBumpTurn(
        fromDirection: CGFloat,
        toDirection: CGFloat,
        hardImpact: Bool,
        resumeWalkRemaining: TimeInterval,
        seamLocked: Bool = false
    ) {
        currentSpeedX = 0
        if let clipDur = ClipStore.shared.duration(for: .turn, packID: currentPackID) {
            facingRight = fromDirection > 0
            if hardImpact {
                canvasView.spawnDustPuff(movingRight: toDirection > 0)
            }
            nextCrossfadeDuration = seamLocked ? 0.05 : 0.16
            state = .turn(
                fromDirection: fromDirection,
                toDirection: toDirection,
                elapsed: 0,
                duration: min(4.0, max(0.45, clipDur)),
                recoilVx: 0,
                hardImpact: hardImpact,
                resumeWalkRemaining: resumeWalkRemaining
            )
        } else {
            // Clean fallback for skins without a dedicated `turn.mov` (e.g. pigHat sprites)
            facingRight = toDirection > 0
            nextCrossfadeDuration = 0.14
            state = .walk(direction: toDirection, remaining: resumeWalkRemaining, phase: 0)
        }
    }

    private func handleHorizontalSurfaceMotion(nextX: CGFloat, dir: inout CGFloat, isRunning: Bool) -> SurfaceMotionResult {
        let b = horizontalMovementBounds(for: attachedSurface)
        let leftBound = b.minX
        let rightBound = b.maxX

        if let surf = attachedSurface {
            if nextX < leftBound || nextX > rightBound {
                let hopChance = isRunning ? 0.36 : 0.22
                // Only leap off a window ledge when there is actual open screen room past the window corner
                let screen = activeScreen
                let screenEdgePad = windowWidth * 0.46 + 4.0
                let hasScreenRoom = (dir > 0)
                    ? (footCenter.x < screen.visibleFrame.maxX - screenEdgePad - 24)
                    : (footCenter.x > screen.visibleFrame.minX + screenEdgePad + 24)

                // Only leap off a window ledge when walking cleanly (never mid-run or mid-transition)
                // and ALWAYS use the real feline `walk_to_idle -> jump_down -> fall` sequence!
                let canGracefulEdgeJump: Bool
                if case .walk = state { canGracefulEdgeJump = (surf.kind == .appWindow) } else { canGracefulEdgeJump = false }
                if canGracefulEdgeJump && !chaseCursorEnabled && hasScreenRoom && Double.random(in: 0...1) < hopChance {
                    footCenter.x = min(max(nextX, leftBound), rightBound)
                    currentSpeedX = 0
                    beginJumpDownFromWindow(preferredDir: dir)
                    return .leapedOff
                } else {
                    let newDir = -dir
                    dir = newDir
                    footCenter.x = min(max(nextX, leftBound), rightBound)
                    return .hitWall(newDirection: newDir)
                }
            } else {
                footCenter.x = nextX
            }
        } else {
            if nextX < leftBound || nextX > rightBound {
                let newDir = -dir
                dir = newDir
                footCenter.x = min(max(nextX, leftBound), rightBound)
                return .hitWall(newDirection: newDir)
            } else {
                footCenter.x = nextX
            }
        }
        return .moved
    }

    private func resolveAvailableLandingTier(_ desired: LandingTier) -> LandingTier {
        if ClipStore.shared.url(named: desired.rawValue, packID: currentPackID) != nil {
            return desired
        }
        return .medium
    }

    private func land(on surface: Surface, forceSoftTier: Bool = false) {
        let impactSpeed = abs(velocity.dy)
        let dropHeight = max(0, fallPeakY - surface.topY) / max(0.5, sizeScale)
        let rawTier: LandingTier
        if forceSoftTier {
            rawTier = .soft
        } else if isSteepDiving && ClipStore.shared.url(named: LandingTier.dive.rawValue, packID: currentPackID) != nil {
            rawTier = .dive
        } else if dropHeight < 180 {
            rawTier = .soft
        } else if dropHeight < 460 {
            rawTier = .medium
        } else {
            rawTier = .high
        }
        isSteepDiving = false
        let tier = resolveAvailableLandingTier(rawTier)

        let slideMult: CGFloat = forceSoftTier ? 0.10 : ((tier == .dive) ? 0.16 : (tier == .high ? 0.42 : (tier == .medium ? 0.34 : 0.22)))
        let slideVx = velocity.dx * slideMult
        footCenter.y = surface.topY
        velocity = .zero
        currentSpeedX = 0
        let enteredNewWindow = (surface.kind == .appWindow && attachedSurface?.windowID != surface.windowID)
        attachedSurface = surface
        attachedWindowLastRect = surface.windowID.flatMap { tracker.liveWindowFrame(windowID: $0) }
        if enteredNewWindow {
            windowStayElapsed = 0
            windowStayTarget = TimeInterval.random(in: 24...52)
        } else if surface.kind != .appWindow {
            windowStayElapsed = 0
        }

        let crouchIntensity: CGFloat
        switch tier {
        case .soft:   crouchIntensity = 0.045
        case .medium: crouchIntensity = 0.085
        case .high:   crouchIntensity = 0.130
        case .dive:   crouchIntensity = 0.095
        }
        let landDuration: TimeInterval
        if let clipDur = ClipStore.shared.duration(named: tier.rawValue, packID: currentPackID) {
            landDuration = min(3.2, max(0.55, clipDur))
        } else {
            landDuration = min(0.68, max(0.38, 0.34 + Double(impactSpeed) / 3600.0))
        }
        triggerBounce(intensity: crouchIntensity)

        // Height-appropriate paw dust & soft vocal reaction
        if tier == .high || abs(slideVx) > 80 {
            canvasView.spawnDustPuff(movingRight: facingRight)
            canvasView.spawnDustPuff(movingRight: !facingRight)
        } else if tier == .medium && impactSpeed > 260 {
            canvasView.spawnDustPuff(movingRight: !facingRight)
        }
        if tier == .high && impactSpeed > 520 {
            SoundPlayer.shared.playVoice(for: currentPack, volume: 0.46, minCooldown: 3.0)
        }

        enterState(.landing(elapsed: 0, duration: landDuration, slideVx: slideVx, tier: tier), urgent: true)
    }

    /// Homeostatic + circadian autonomous behavior selector driven by the active Pet Pack's manifest.
    private func chooseNextAutonomousBehavior() {
        let behavior = currentPack.manifest.behavior
        let caps = currentPack.manifest.capabilities
        let w = behavior.weights
        let phase = CircadianPhase.current(for: behavior)
        let onWindow = attachedSurface?.kind == .appWindow
        let wideRunway = (attachedSurface?.width ?? 600) >= 340 * sizeScale

        // 1. Homeostatic sleep pressure: rises as energy drops, amplified after pre-nap grooming/belly rituals
        let phaseSleepBias: Double
        switch phase {
        case .crepuscular: phaseSleepBias = -0.10
        case .midday:      phaseSleepBias =  0.04
        case .lateNight:   phaseSleepBias =  0.14
        }
        let ritualBonus: Double
        switch lastAutonomousActivity {
        case .groomed, .bellied: ritualBonus = 0.24
        case .patrolled:         ritualBonus = 0.10
        default:                 ritualBonus = 0.0
        }
        let sleepAllowed = (lastAutonomousActivity != .slept)
        let sleepProb = max(0.0, min(0.90, (0.64 - energy) * 1.15 + phaseSleepBias + behavior.sleepPressureBias + ritualBonus))

        // 0. Autonomous return to desktop floor after spending natural time on an app window
        if onWindow && windowStayElapsed >= windowStayTarget {
            beginJumpDownFromWindow()
            return
        }

        if sleepAllowed && Double.random(in: 0...1) < sleepProb {
            if onWindow && windowStayElapsed >= 16.0 && Double.random(in: 0...1) < 0.55 {
                beginJumpDownFromWindow()
                return
            }
            beginCornerNap(duration: TimeInterval.random(in: phase.sleepDurationRange(for: behavior)))
            return
        }

        // 2. Awake behavior weights driven by manifest weights, capabilities, energy, and circadian clock
        let wIdle: Double = max(0.05, w.idle)
        var wPerch: Double = (onWindow && caps.windowPerch) ? w.perch : 0.0
        if lastAutonomousActivity == .perched { wPerch *= 0.35 }

        let wJumpDown: Double = (onWindow && windowStayElapsed >= 12.0)
            ? (lastAutonomousActivity == .perched ? 0.26 : 0.14)
            : 0.0

        let jumpableWindows: [Surface] = (!onWindow && effectiveAllowWindowPerching && energy > 0.28 && phase != .lateNight)
            ? tracker.jumpableWindowSurfaces(from: footCenter, on: activeScreen, minWidth: 165 * sizeScale, maxTopMargin: 60 * sizeScale)
            : []
        let wJumpUp: Double
        if !jumpableWindows.isEmpty {
            let baseJump = (phase == .crepuscular) ? w.jumpUpActive : w.jumpUpDefault
            wJumpUp = (lastAutonomousActivity == .perched) ? min(0.08, baseJump) : baseJump
        } else {
            wJumpUp = 0.0
        }

        let wGroom: Double
        if caps.groom {
            switch lastAutonomousActivity {
            case .slept, .patrolled: wGroom = w.groom * 1.65
            case .groomed:           wGroom = w.groom * 0.28
            default:                 wGroom = w.groom
            }
        } else {
            wGroom = 0.0
        }

        let wBelly: Double
        if caps.belly {
            switch lastAutonomousActivity {
            case .slept, .groomed: wBelly = w.belly * 1.65
            case .bellied:         wBelly = w.belly * 0.33
            default:               wBelly = w.belly
            }
        } else {
            wBelly = 0.0
        }

        let walkClockMult: Double
        switch phase {
        case .crepuscular: walkClockMult = 1.45
        case .midday:      walkClockMult = 0.90
        case .lateNight:   walkClockMult = 0.50
        }
        var wWalk: Double = (energy > 0.38 ? w.walk : w.walk * 0.28) * walkClockMult
        if lastAutonomousActivity == .patrolled { wWalk *= 0.30 }

        var wRun: Double = 0.0
        if wideRunway && energy > 0.64 && lastAutonomousActivity != .patrolled {
            switch phase {
            case .crepuscular: wRun = w.runActive
            case .midday:      wRun = w.runMidday
            case .lateNight:   wRun = w.runLateNight
            }
        }

        var wIpad: Double = 0.0
        if !onWindow,
           caps.tablet,
           ClipStore.shared.url(for: .ipad, packID: currentPackID) != nil,
           lastAutonomousActivity != .watchedTablet,
           phase != .lateNight {
            wIpad = (phase == .crepuscular) ? w.tabletActive : w.tabletDefault
        }

        let totalWeight = wIdle + wPerch + wJumpDown + wJumpUp + wGroom + wBelly + wWalk + wRun + wIpad
        var roll = Double.random(in: 0..<totalWeight)

        if roll < wPerch {
            enterState(.perch(remaining: TimeInterval.random(in: 18...42), phase: 0))
            return
        }
        roll -= wPerch

        if roll < wJumpDown {
            beginJumpDownFromWindow()
            return
        }
        roll -= wJumpDown

        if roll < wJumpUp, let chosenWin = jumpableWindows.randomElement() {
            beginJumpUpToSurface(chosenWin, thenPerch: true)
            return
        }
        roll -= wJumpUp

        if roll < wGroom {
            enterState(.groom(remaining: TimeInterval.random(in: 10...17), phase: 0, variant: pickNaturalGroomVariant()))
            return
        }
        roll -= wGroom

        if roll < wBelly {
            enterState(.belly(remaining: TimeInterval.random(in: 9...16), phase: 0))
            return
        }
        roll -= wBelly

        if roll < wIpad {
            enterState(.ipad(remaining: TimeInterval.random(in: 16...28), phase: 0))
            return
        }
        roll -= wIpad

        if roll < wWalk {
            let dir = preferredDirectionForCurrentSurface()
            enterState(.walk(direction: dir, remaining: TimeInterval.random(in: 5.5...9.5), phase: 0))
            return
        }
        roll -= wWalk

        if roll < wRun {
            let dir = preferredDirectionForCurrentSurface()
            enterState(.run(direction: dir, remaining: TimeInterval.random(in: 2.5...4.2), phase: 0, dustTimer: 0.1))
            return
        }

        enterState(.idle(remaining: TimeInterval.random(in: 7.0...14.0)))
    }

    /// Feline corner-nesting instinct: real cats prefer cozy corners over the middle of a room.
    /// Before curling up to sleep on the screen floor/dock, if Zhumi is in the middle 56% (where app input boxes live),
    /// she strolls over to the nearest bottom-left or bottom-right corner first, then curls up to nap.
    private func beginCornerNap(duration: TimeInterval) {
        let onFloorOrDock = (attachedSurface == nil || attachedSurface?.kind == .screenFloor || attachedSurface?.kind == .dock)
        if onFloorOrDock {
            let b = horizontalMovementBounds(for: attachedSurface)
            let span = b.maxX - b.minX
            if span >= 320 * sizeScale {
                let midMin = b.minX + span * 0.22
                let midMax = b.maxX - span * 0.22
                if footCenter.x > midMin && footCenter.x < midMax {
                    let nestPad = min(52 * sizeScale, span * 0.08)
                    let leftNestX = b.minX + nestPad
                    let rightNestX = b.maxX - nestPad
                    let targetX = (footCenter.x - leftNestX) <= (rightNestX - footCenter.x) ? leftNestX : rightNestX
                    let dir: CGFloat = targetX >= footCenter.x ? 1 : -1
                    let dist = abs(targetX - footCenter.x)
                    let estWalk = max(1.0, min(12.0, Double(dist / max(36, walkSpeed))))
                    enterState(.walk(direction: dir, remaining: estWalk, phase: 0, thenSleepDuration: duration))
                    return
                }
            }
        }
        enterState(.sleep(remaining: duration, zTimer: 2.2, variant: pickNaturalSleepVariant()))
    }

    private func faceMouseGentlyIfClose() {
        guard !isGhostActive else { return }
        // In video mode Zhumi's curled tail is asymmetric — instant 1-frame horizontal mirror flips
        // on mouse crossings look like a flicker; keep gentle sprite mouse-tracking for sprite skins only.
        if ClipStore.shared.url(for: .idle, packID: currentPackID) != nil { return }
        let mouse = NSEvent.mouseLocation
        guard activeScreen.frame.contains(mouse) else { return }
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
        case .walk(_, _, let phase, _, _, _, _):
            let frames = SpriteStore.shared.availableFrames(from: PetPose.walkCycle, fallback: .walk1, for: currentPackID)
            return frames[Int(phase * 6.8) % frames.count]
        case .run(_, _, let phase, _):
            let frames = SpriteStore.shared.availableFrames(from: PetPose.runCycle, fallback: .run1, for: currentPackID)
            return frames[Int(phase * 12.0) % frames.count]
        case .turn:
            return SpriteStore.shared.availableFrames(from: [.walk1], fallback: .idle, for: currentPackID).first ?? .idle
        case .perch(_, let phase):
            let frames = SpriteStore.shared.availableFrames(from: PetPose.perchCycle, fallback: .perch, for: currentPackID)
            return frames[Int(phase * 1.15) % frames.count]
        case .happy, .meow:
            return .happy
        case .groom(_, let phase, _):
            let frames = SpriteStore.shared.availableFrames(from: PetPose.groomCycle, fallback: .groom, for: currentPackID)
            return frames[Int(phase * 2.4) % frames.count]
        case .ipad:
            return .idle
        case .belly(_, let phase):
            let frames = SpriteStore.shared.availableFrames(from: PetPose.bellyCycle, fallback: .belly, for: currentPackID)
            return frames[Int(phase * 2.1) % frames.count]
        case .sleep:
            return .sleep
        case .drag(let phase):
            let frames = SpriteStore.shared.availableFrames(from: PetPose.dragCycle, fallback: .drag, for: currentPackID)
            return frames[Int(phase * 6.2) % frames.count]
        case .fall:
            if isSteepDiving {
                return SpriteStore.shared.availableFrames(from: [.fallDive], fallback: .fall, for: currentPackID).first ?? .fall
            }
            return .fall
        case .jumpUpTakeoff:
            return SpriteStore.shared.availableFrames(from: [.jumpUp], fallback: .fall, for: currentPackID).first ?? .fall
        case .jumpUpAir:
            if velocity.dy > 40 * sizeScale {
                return SpriteStore.shared.availableFrames(from: [.jumpUp], fallback: .fall, for: currentPackID).first ?? .fall
            }
            return .fall
        case .jumpDownTakeoff:
            return .fall
        case .wallClimb:
            return .fall
        case .landing(let landElapsed, let landDuration, _, _):
            let progress = landElapsed / max(0.01, landDuration)
            let desired: PetPose = progress < 0.58 ? .land1 : .land2
            let available = SpriteStore.shared.availableFrames(from: [desired], fallback: .idle, for: currentPackID)
            return available.first ?? .idle
        case .transition:
            return .idle
        }
    }

    private func poseForClipKey(_ key: String) -> PetPose {
        switch key {
        case ClipSlot.walk.rawValue: return .walk1
        case ClipSlot.run.rawValue: return .run1
        case ClipSlot.perch.rawValue: return .perch
        case ClipSlot.groom.rawValue: return .groom
        case ClipSlot.belly.rawValue: return .belly
        case ClipSlot.sleep.rawValue: return .sleep
        case ClipSlot.drag.rawValue: return .drag
        case ClipSlot.fall.rawValue: return .fall
        case ClipSlot.land.rawValue, ClipSlot.landSoft.rawValue, ClipSlot.landHigh.rawValue, ClipSlot.landDive.rawValue: return .land1
        default: return .idle
        }
    }

    private func visualScaleForClipKey(_ key: String) -> CGFloat {
        if ClipStore.shared.url(named: key, packID: currentPackID) != nil,
           let configured = currentPack.manifest.rendering.clipScales[key] {
            return CGFloat(configured)
        }
        return poseForClipKey(key).visualScale(for: currentPack)
    }

    private func normalizedClipProgress(clipName: String, fallbackElapsed: TimeInterval, fallbackDuration: TimeInterval) -> CGFloat {
        let live = canvasView.activeVideoPlaybackTime(forClip: clipName)
        let hasVideo = ClipStore.shared.url(named: clipName, packID: currentPackID) != nil
        let t = live?.time ?? (hasVideo ? 0.0 : fallbackElapsed)
        let dur = max(0.01, live?.duration ?? fallbackDuration)
        return CGFloat(min(1.0, max(0.0, t / dur)))
    }

    private func targetVisualScaleForState(pose: PetPose) -> CGFloat {
        let rc = currentPack.manifest.rendering
        if case .landing(let landElapsed, let landDuration, _, let tier) = state,
           ClipStore.shared.url(named: tier.rawValue, packID: currentPackID) != nil {
            let clipName = tier.rawValue
            let u = normalizedClipProgress(clipName: clipName, fallbackElapsed: landElapsed, fallbackDuration: landDuration)
            if let curved = rc.evalScaleCurve(for: clipName, at: u) {
                return curved
            }
            return visualScaleForClipKey(clipName)
        }
        if case .transition(let clipName, let transElapsed, let transDuration, _, _, _, _) = state {
            let u = normalizedClipProgress(clipName: clipName, fallbackElapsed: transElapsed, fallbackDuration: transDuration)
            if let curved = rc.evalScaleCurve(for: clipName, at: u) {
                return curved
            }
            let parts = clipName.components(separatedBy: "_to_")
            if parts.count == 2 {
                let s0 = visualScaleForClipKey(parts[0])
                let s1 = visualScaleForClipKey(parts[1])
                let smooth = u * u * (3.0 - 2.0 * u)
                return s0 + (s1 - s0) * smooth
            }
        }
        if case .fall = state {
            return pose.visualScale(for: currentPack)
        }
        if case .jumpUpAir = state {
            return pose.visualScale(for: currentPack)
        }
        if let key = state.clipKey {
            return visualScaleForClipKey(key)
        }
        return pose.visualScale(for: currentPack)
    }

    private func renderCurrentFrame(dt: TimeInterval) {
        let pose = currentPoseForRender()
        let videoClipName = state.clipKey
        let usingVideo = videoClipName.flatMap { ClipStore.shared.url(named: $0, packID: currentPackID) } != nil
        let rc = currentPack.manifest.rendering
        let spriteH = windowHeight * 0.88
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
        case .walk(_, _, let phase, _, _, _, _):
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
            if !usingVideo {
                let breath = sin(elapsed * 2.6) * 0.010
                scaleY += CGFloat(breath)
            }
        case .ipad:
            break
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
            let stretch = min(0.05, abs(velocity.dy) / (18000.0 * sizeScale))
            scaleY += stretch
            scaleX -= stretch * 0.5
            rot = fallPitchAngle
            if pose == .fallDive {
                offsetY = CGFloat(rc.clipOffsetsY["fall_dive"] ?? 0.025) * spriteH
            } else {
                offsetY = CGFloat(rc.clipOffsetsY["fall"] ?? -0.055) * spriteH
            }
        case .jumpUpTakeoff(let jElapsed, let jDur, _, _, _):
            let u = normalizedClipProgress(clipName: ClipSlot.jumpUp.rawValue, fallbackElapsed: jElapsed, fallbackDuration: jDur)
            let takeoffU = min(1.0, max(0.0, (u - 0.65) / 0.35))
            if let oy = rc.evalOffsetYCurve(for: ClipSlot.jumpUp.rawValue, at: u) {
                offsetY = oy * spriteH
            } else if rc.isFullHeightClip(ClipSlot.jumpUp.rawValue) {
                offsetY = CGFloat(rc.fullHeightOffsetY) * spriteH
            }
            shadowAlpha = Float(1.0 - takeoffU)
        case .jumpUpAir:
            rot = fallPitchAngle
            offsetY = CGFloat(rc.clipOffsetsY["jump_up_air"] ?? -0.055) * spriteH
            shadowAlpha = 0.0
        case .jumpDownTakeoff(let jElapsed, let jDur, _, _, _, _):
            let u = normalizedClipProgress(clipName: ClipSlot.jumpDown.rawValue, fallbackElapsed: jElapsed, fallbackDuration: jDur)
            let dropU = min(1.0, max(0.0, (u - 0.62) / 0.38))
            if let oy = rc.evalOffsetYCurve(for: ClipSlot.jumpDown.rawValue, at: u) {
                offsetY = oy * spriteH
            } else if rc.isFullHeightClip(ClipSlot.jumpDown.rawValue) {
                offsetY = CGFloat(rc.fullHeightOffsetY) * spriteH
            }
            shadowAlpha = Float(1.0 - dropU)
        case .wallClimb:
            shadowAlpha = 0.0
        case .landing(let landElapsed, let landDuration, _, let tier):
            if usingVideo {
                let clipName = tier.rawValue
                let u = normalizedClipProgress(clipName: clipName, fallbackElapsed: landElapsed, fallbackDuration: landDuration)
                if let oy = rc.evalOffsetYCurve(for: clipName, at: u) {
                    offsetY = oy * spriteH
                } else if rc.isFullHeightClip(clipName) {
                    offsetY = CGFloat(rc.fullHeightOffsetY) * spriteH
                }
                let shU = min(1.0, max(0.0, (u - 0.05) / 0.30))
                shadowAlpha = Float(shU * shU * (3.0 - 2.0 * shU))
            } else {
                let p = CGFloat(min(1.0, landElapsed / max(0.01, landDuration)))
                let compress = sin(min(1.0, p * 2.2) * .pi) * 0.06
                scaleX += compress * 0.7
                scaleY -= compress
            }
        case .transition(let clipName, let transElapsed, let transDuration, _, _, _, _):
            let u = normalizedClipProgress(clipName: clipName, fallbackElapsed: transElapsed, fallbackDuration: transDuration)
            let smooth = u * u * (3.0 - 2.0 * u)
            if clipName == "wall_climb_to_fall" {
                shadowAlpha = 0.0
            } else if clipName == "idle_to_perch" {
                shadowAlpha = Float(1.0 - smooth)
            } else if clipName == "perch_to_idle" {
                shadowAlpha = Float(smooth)
            }
            if usingVideo {
                if let oy = rc.evalOffsetYCurve(for: clipName, at: u) {
                    offsetY = oy * spriteH
                } else if let fixedOy = rc.clipOffsetsY[clipName] {
                    offsetY = CGFloat(fixedOy) * spriteH
                } else if rc.isFullHeightClip(clipName) {
                    offsetY = CGFloat(rc.fullHeightOffsetY) * spriteH
                }
            }
        case .turn:
            break
        }
        if usingVideo, let key = videoClipName {
            let hasStateDrivenOffset: Bool
            switch state {
            case .transition, .landing, .jumpUpTakeoff, .jumpDownTakeoff: hasStateDrivenOffset = true
            default: hasStateDrivenOffset = false
            }
            if !hasStateDrivenOffset {
                if let fixedOy = rc.clipOffsetsY[key] {
                    offsetY = CGFloat(fixedOy) * spriteH
                } else if rc.isFullHeightClip(key) {
                    offsetY = CGFloat(rc.fullHeightOffsetY) * spriteH
                }
            }
        }

        if squashTime < 0.42 {
            let t = CGFloat(squashTime)
            let wave = exp(-t * 11.5) * cos(t * 26.0) * squashIntensity
            scaleX += wave
            scaleY -= wave * 1.15
        }

        let targetVisualScale = targetVisualScaleForState(pose: pose)
        let clipChanged = (videoClipName != lastRenderedClipKey)
        lastRenderedClipKey = videoClipName
        if dt > 0 && !clipChanged {
            let snapFast: Bool
            switch state {
            case .drag, .fall, .jumpUpTakeoff, .jumpUpAir, .jumpDownTakeoff, .wallClimb, .perch, .transition, .landing: snapFast = true
            default: snapFast = false
            }
            if snapFast {
                currentVisualScale = targetVisualScale
            } else {
                currentVisualScale += (targetVisualScale - currentVisualScale) * min(1.0, CGFloat(dt) * 16.0)
            }
        } else {
            currentVisualScale = targetVisualScale
        }
        scaleX *= currentVisualScale
        scaleY *= currentVisualScale

        let defaultHang = CGFloat(rc.defaultGroundHang)
        let targetHang: CGFloat
        var hangSnapFast = false
        if usingVideo {
            switch state {
            case .perch:
                targetHang = pose.surfaceHangRatio(for: currentPack)
            case .transition(let clipName, let transElapsed, let transDuration, _, _, _, _)
                where rc.clipHangCurves[clipName] != nil:
                let u = normalizedClipProgress(clipName: clipName, fallbackElapsed: transElapsed, fallbackDuration: transDuration)
                targetHang = rc.evalHangCurve(for: clipName, at: u) ?? defaultHang
                hangSnapFast = true
            default:
                targetHang = defaultHang
            }
        } else {
            targetHang = pose.surfaceHangRatio(for: currentPack)
        }
        if dt > 0 && !hangSnapFast {
            currentHangRatio += (targetHang - currentHangRatio) * min(1.0, CGFloat(dt) * 14.0)
        } else {
            currentHangRatio = targetHang
        }
        syncPanelPosition()

        let videoLoops: Bool
        switch state {
        case .meow, .landing, .transition, .turn, .jumpUpTakeoff, .jumpDownTakeoff: videoLoops = false
        default: videoLoops = true
        }
        canvasView.render(
            pose: pose,
            packID: currentPackID,
            videoClipName: videoClipName,
            videoLoop: videoLoops,
            crossfadeDuration: nextCrossfadeDuration,
            facingRight: facingRight,
            scaleX: scaleX,
            scaleY: scaleY,
            rotation: rot,
            offsetY: offsetY,
            anchorTop: anchorTop,
            shadowAlpha: shadowAlpha
        )
    }

    private func syncPanelPosition() {
        let pSize = PetPanel.panelSize(forCatHeight: windowHeight)
        let bottomMargin = windowHeight * PetPanel.bottomMarginRatio
        let hangOffset = windowHeight * currentHangRatio
        let originX = footCenter.x - pSize.width * 0.5
        let originY = footCenter.y - bottomMargin - hangOffset
        let targetOrigin = NSPoint(x: round(originX), y: round(originY))
        if abs(targetOrigin.x - panel.frame.origin.x) > 0.001
            || abs(targetOrigin.y - panel.frame.origin.y) > 0.001 {
            panel.setFrameOrigin(targetOrigin)
        }
    }

    private func triggerBounce(intensity: CGFloat) {
        squashTime = 0
        squashIntensity = intensity
    }

    // MARK: - PetInteractionDelegate

    func petDidTap() {
        if case .sleep = state {
            currentSpeedX = 0
            energy = max(energy, 0.56)
            lastAutonomousActivity = .slept
            enterState(.idle(remaining: 6.0))
            triggerBounce(intensity: 0.12)
            canvasView.spawnHeartParticles(count: 3)
            canvasView.spawnVoiceBubble(texts: currentPack.manifest.ui.voiceBubbles)
            SoundPlayer.shared.playVoice(for: currentPack, volume: 0.48, minCooldown: 1.2)
            return
        }
        speakMeowNow()
    }

    func petDidDoubleTap() {
        cycleToNextPetPack()
        menuProvider?.syncPackPreference()
    }

    func petDidBeginDrag(atScreenPoint point: NSPoint) {
        energy = max(energy, 0.48)
        lastAutonomousActivity = .none
        currentSpeedX = 0
        isSteepDiving = false
        attachedSurface = nil
        attachedWindowLastRect = nil
        velocity = .zero
        dragOffsetFromCursor = NSPoint(x: footCenter.x - point.x, y: footCenter.y - point.y)
        lastDragX = point.x
        pendulumAngle = 0
        pendulumVel = 0
        enterState(.drag(phase: 0), urgent: true)
        tracker.refresh(includeAppWindows: effectiveAllowWindowPerching)
    }

    func petDidDrag(toScreenPoint point: NSPoint) {
        let dx = point.x - lastDragX
        lastDragX = point.x
        pendulumVel -= dx * 0.24
        footCenter = NSPoint(
            x: point.x + dragOffsetFromCursor.x,
            y: point.y + dragOffsetFromCursor.y
        )
        // Manual drag across monitors smoothly transfers display ownership to whichever monitor holds the pet's body center.
        let bodyCenter = NSPoint(x: footCenter.x, y: footCenter.y + windowHeight * 0.45)
        lockActiveDisplay(to: tracker.screen(nearestTo: bodyCenter))
    }

    func petDidEndDrag(velocity releaseVelocity: CGVector) {
        tracker.refresh(includeAppWindows: effectiveAllowWindowPerching)
        let bodyCenter = NSPoint(x: footCenter.x, y: footCenter.y + windowHeight * 0.45)
        lockActiveDisplay(to: tracker.screen(nearestTo: bodyCenter))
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
            self?.lastTickTime = 0
            self?.tracker.refresh(includeAppWindows: self?.effectiveAllowWindowPerching ?? true)
        }
        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.handleScreenConfigurationChanged()
        }
    }

    private func handleScreenConfigurationChanged() {
        tracker.refresh(includeAppWindows: effectiveAllowWindowPerching)
        let screen = activeScreen
        let b = horizontalMovementBounds(for: attachedSurface)
        let vf = screen.visibleFrame
        let floorY = screen.frame.minY + SurfaceTracker.screenFloorBottomPadding
        if !screen.frame.contains(NSPoint(x: footCenter.x, y: max(floorY, footCenter.y))) {
            attachedSurface = tracker.floorSurface(on: screen)
            attachedWindowLastRect = nil
            footCenter = NSPoint(
                x: min(max(footCenter.x, b.minX), b.maxX),
                y: attachedSurface?.topY ?? floorY
            )
            velocity = .zero
            currentSpeedX = 0
            if isBusyAirborne {
                enterState(.idle(remaining: 3.0), urgent: true)
            }
            syncPanelPosition()
        } else if !isBusyAirborne {
            footCenter.x = min(max(footCenter.x, b.minX), b.maxX)
            if attachedSurface?.kind == .screenFloor, let floor = tracker.floorSurface(on: screen) {
                attachedSurface = floor
                footCenter.y = floor.topY
            } else if footCenter.y > vf.maxY - windowHeight * 0.5 {
                detachAndFall()
            }
            syncPanelPosition()
        }
    }
}
