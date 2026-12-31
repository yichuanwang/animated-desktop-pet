import AppKit
import AVFoundation
import QuartzCore

enum PetSizePreset: String, CaseIterable {
    case small = "小巧 (135pt)"
    case medium = "标准 (175pt)"
    case large = "大团子 (225pt)"
    case giant = "巨人版 (540pt)"

    var displayTitle: String {
        switch self {
        case .small: return "小巧"
        case .medium: return "标准"
        case .large: return "大团子"
        case .giant: return "巨人版"
        }
    }

    var points: CGFloat {
        switch self {
        case .small: return 135
        case .medium: return 175
        case .large: return 225
        case .giant: return 540
        }
    }
}

enum PetRole {
    case resident
    case visitor(profile: VisitPetProfile, stayDuration: TimeInterval)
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

    private enum LandingTier: String, CaseIterable {
        case soft = "land_soft"
        case medium = "land"
        case high = "land_high"
        case dive = "land_dive"
    }

    private enum ZoomiesSubPhase {
        case cruise(remaining: TimeInterval)
        case turboSurge(remaining: TimeInterval)
        case easeBrake(remaining: TimeInterval)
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
        /// Real 3D zoomies maneuver video (`run_turn.mov` 180° skidding U-turn or `zoomie_spin.mov` 360° joyful spin!)
        case zoomieManeuver(
            clipName: String,
            fromDirection: CGFloat,
            toDirection: CGFloat,
            elapsed: TimeInterval,
            duration: TimeInterval,
            resumeRunRemaining: TimeInterval
        )
        /// Wall-bump recoil & smooth 180° turnaround (plays `turn.mov` if available, else procedural bonk + front-pivot).
        case turn(
            fromDirection: CGFloat,
            toDirection: CGFloat,
            elapsed: TimeInterval,
            duration: TimeInterval,
            recoilVx: CGFloat,
            hardImpact: Bool,
            resumeWalkRemaining: TimeInterval,
            afterTurnState: State? = nil
        )
        case perch(remaining: TimeInterval, phase: TimeInterval)
        case happy(remaining: TimeInterval)
        case meow(remaining: TimeInterval)
        case petted(elapsed: TimeInterval, duration: TimeInterval)
        case eatTreat(clipName: String, elapsed: TimeInterval, duration: TimeInterval)
        /// Universal declarative species action state driven directly by `manifest.resolvedCustomActions`
        /// (e.g. cat: groom/belly/ipad; dog: pant_wag/shake_paw/play_bow/shake_fur/play_ball).
        case customAction(
            actionID: String,
            clipName: String,
            hub: PostureHub,
            loops: Bool,
            remaining: TimeInterval,
            elapsed: TimeInterval,
            phase: TimeInterval,
            energyDrainSec: Double,
            fallbackPose: PetPose,
            faceInward: Bool,
            chainToSleepVariant: String?,
            chainProb: Double
        )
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
        /// Real 3D step-up / step-down animation when macOS Dock appears or hides (`step_up.mov` / `step_down.mov`).
        /// Synchronizes `footCenter.y` (`startY -> targetY`) strictly to the paw-lift / paw-plant phase of the clip!
        case stepElevation(
            clipName: String,
            startY: CGFloat,
            targetY: CGFloat,
            startX: CGFloat,
            elapsed: TimeInterval,
            duration: TimeInterval,
            dustSpawned: Bool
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
        /// Smoothly walks past the screen bezel to leave for (or return from) a LAN visit.
        case leavingEdge(direction: CGFloat, phase: TimeInterval)
        /// Smoothly walks in from outside the screen bezel onto the desktop floor.
        case arrivingEdge(direction: CGFloat, targetX: CGFloat, phase: TimeInterval, greetOnArrival: Bool)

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
            case .zoomieManeuver(let clipName, _, _, _, _, _): return clipName
            case .turn: return ClipSlot.turn.rawValue
            case .perch: return ClipSlot.perch.rawValue
            case .sleep(_, _, let variant): return variant.rawValue
            case .drag: return ClipSlot.drag.rawValue
            case .fall: return ClipSlot.fall.rawValue
            case .jumpUpTakeoff: return ClipSlot.jumpUp.rawValue
            case .jumpUpAir: return nil
            case .jumpDownTakeoff: return ClipSlot.jumpDown.rawValue
            case .stepElevation(let clipName, _, _, _, _, _, _): return clipName
            case .wallClimb: return ClipSlot.wallClimb.rawValue
            case .landing(_, _, _, let tier): return tier.rawValue
            case .meow: return ClipSlot.meow.rawValue
            case .petted: return ClipSlot.petted.rawValue
            case .eatTreat(let clipName, _, _): return clipName
            case .customAction(_, let clipName, _, _, _, _, _, _, _, _, _, _): return clipName
            case .happy: return nil
            case .transition(let clipName, _, _, _, _, _, _): return clipName
            case .leavingEdge, .arrivingEdge: return ClipSlot.walk.rawValue
            }
        }

        var postureHub: PostureHub {
            switch self {
            case .idle, .meow, .happy, .petted, .eatTreat, .stepElevation: return .seated
            case .customAction(_, _, let hub, _, _, _, _, _, _, _, _, _): return hub
            case .walk, .run, .turn, .zoomieManeuver, .leavingEdge, .arrivingEdge: return .locomotion
            case .sleep: return .lying
            case .perch: return .perched
            case .drag, .fall, .jumpUpTakeoff, .jumpUpAir, .jumpDownTakeoff, .wallClimb, .landing: return .airborne
            case .transition(_, _, _, let next, _, _, _): return next.postureHub
            }
        }
    }

    let role: PetRole
    var isVisitor: Bool {
        if case .visitor = role { return true }
        return false
    }
    var visitorProfile: VisitPetProfile? {
        if case .visitor(let profile, _) = role { return profile }
        return nil
    }

    let panel: PetPanel
    let canvasView: PetCanvasView
    let tracker = SurfaceTracker()

    private(set) var isAwayVisiting: Bool = false
    var currentFootCenter: NSPoint { footCenter }
    var currentDisplayID: CGDirectDisplayID { activeScreen.displayID }
    var isAvailableForAutoVisit: Bool {
        guard !isVisitor && !isHidden && !isAwayVisiting && !isPausedForSleep && !isBusyAirborne else {
            return false
        }
        guard attachedSurface?.kind != .appWindow else { return false }
        switch state {
        case .idle, .walk: return true
        default: return false
        }
    }

    enum SocialChaseRole {
        case leader
        case chaser
    }

    /// LAN visiting & dual-pet social callbacks (wired by `VisitCoordinator` / `SocialChoreographer`).
    var residentFootCenterProvider: (() -> NSPoint?)?
    /// Returns `(partnerCenterX, partnerHalfWidthPoints)` for ambient wandering avoidance (inactive during beats).
    var personalSpaceAvoidXProvider: (() -> [(x: CGFloat, halfWidth: CGFloat)])?
    /// Always returns `(partnerCenterX, partnerForwardReachPoints)` for floor partner while co-present so moving
    /// custom actions (like Songshu's `army_crawl`) stop cleanly at the partner's silhouette edge instead of passing through!
    var partnerCollisionProvider: (() -> (x: CGFloat, halfWidth: CGFloat)?)?
    var companionMagnetXProvider: (() -> CGFloat?)?
    var socialChasePartnerProvider: (() -> (x: CGFloat, dir: CGFloat, isRunning: Bool)?)?
    var onVisitorInteraction: ((VisitInteractionKind) -> Void)?
    var onResidentHumanInteraction: (() -> Void)?
    var onVisitorRequestContextMenu: (() -> NSMenu)?
    var onVisitorArrivedOnScreen: ((CGFloat) -> Void)?
    var onRequestSocialFarewell: ((_ onReadyToWalkOut: @escaping () -> Void) -> Bool)?
    var onVisitorDeparted: (() -> Void)?
    var onRequestRecallFromVisit: (() -> Void)?
    var onResidentAutonomousVisitTrigger: (() -> Void)?

    var currentSpecies: PetSpecies { currentPack.manifest.species }
    var currentSizeScale: CGFloat { sizeScale }
    var currentWalkSpeedPointsPerSec: CGFloat { walkSpeed }
    var currentHorizontalDirection: CGFloat { facingRight ? 1 : -1 }
    var isRunningForSocial: Bool {
        switch state {
        case .run, .zoomieManeuver: return true
        default: return false
        }
    }
    var isCurrentlyWalkingForSocial: Bool {
        if case .walk = state { return true }
        return false
    }
    /// Exact horizontal ground distance (in macOS screen points) a transition bridge clip naturally travels
    /// according to its embedded Root-Motion curve (`0` if the clip doesn't exist or is stationary).
    func bridgeTravelDistancePoints(named clipName: String) -> CGFloat {
        guard let dur = ClipStore.shared.duration(named: clipName, packID: currentPackID),
              dur > 0.05,
              let curve = ClipStore.shared.rootMotionCurve(named: clipName, packID: currentPackID) else {
            return 0
        }
        let renderedVideoHeight = windowHeight * 0.88 * visualScaleForClipKey(clipName)
        let extraMult = CGFloat(currentPack.manifest.rendering.fullHeightRootMotionMult[clipName] ?? 1.0)
        return curve.averageSpeed * CGFloat(dur) * renderedVideoHeight * extraMult
    }
    /// Distance naturally traveled while smoothly braking from `.walk` to `.idle` via `walk_to_idle`.
    var walkBrakeDistancePoints: CGFloat {
        bridgeTravelDistancePoints(named: "walk_to_idle")
    }
    /// Distance naturally traveled while smoothly standing up from `.idle` into `.walk` (`0` if already walking).
    var walkStartDistancePoints: CGFloat {
        if case .walk = state { return 0 }
        if case .arrivingEdge = state { return 0 }
        return bridgeTravelDistancePoints(named: "idle_to_walk")
    }
    /// Minimum horizontal travel distance for a clean full-bridge walk cycle (`idle_to_walk -> walk_to_idle`).
    var minWalkMoveDistancePoints: CGFloat {
        walkStartDistancePoints + walkBrakeDistancePoints
    }
    /// Distance naturally traveled while smoothly decelerating from `.run` to `.idle` (`run_to_walk -> walk_to_idle`).
    var runBrakeDistancePoints: CGFloat {
        bridgeTravelDistancePoints(named: "run_to_walk") + walkBrakeDistancePoints
    }
    /// Minimum horizontal distance required to justify accelerating into `.run` via real bridges (`idle_to_walk -> walk_to_run -> run -> run_to_walk -> walk_to_idle`).
    var minRunMoveDistancePoints: CGFloat {
        walkStartDistancePoints
            + bridgeTravelDistancePoints(named: "walk_to_run")
            + runBrakeDistancePoints
            + 90 * sizeScale
    }
    /// Expected total duration of locomotion entry bridges before reaching `targetClip` (e.g. `"walk"` or `"run"`).
    func estimatedLocomotionEntryDuration(to targetClip: String) -> TimeInterval {
        var total: TimeInterval = 0
        if case .walk = state {
            if targetClip == ClipSlot.run.rawValue,
               let b = ClipStore.shared.transitionClipName(from: ClipSlot.walk.rawValue, to: ClipSlot.run.rawValue, packID: currentPackID),
               let d = ClipStore.shared.duration(named: b, packID: currentPackID) {
                total += d
            }
            return total
        }
        if case .run = state { return 0 }
        if let fk = state.clipKey, fk != ClipSlot.idle.rawValue,
           let exitB = ClipStore.shared.transitionClipName(from: fk, to: ClipSlot.idle.rawValue, packID: currentPackID),
           let d = ClipStore.shared.duration(named: exitB, packID: currentPackID) {
            total += d
        }
        if let i2w = ClipStore.shared.transitionClipName(from: ClipSlot.idle.rawValue, to: ClipSlot.walk.rawValue, packID: currentPackID),
           let d = ClipStore.shared.duration(named: i2w, packID: currentPackID) {
            total += d
        }
        if targetClip == ClipSlot.run.rawValue,
           let w2r = ClipStore.shared.transitionClipName(from: ClipSlot.walk.rawValue, to: ClipSlot.run.rawValue, packID: currentPackID),
           let d = ClipStore.shared.duration(named: w2r, packID: currentPackID) {
            total += d
        }
        return total
    }
    var currentFloorHorizontalBounds: (minX: CGFloat, maxX: CGFloat) {
        horizontalMovementBounds(for: tracker.floorSurface(on: activeScreen))
    }

    func hasClip(named name: String) -> Bool {
        ClipStore.shared.url(named: name, packID: currentPackID) != nil
    }

    func resolveFirstAvailableClip(_ candidates: [String]) -> String? {
        candidates.first { ClipStore.shared.url(named: $0, packID: currentPackID) != nil }
    }

    /// Exact distance (in macOS screen points) from `footCenter.x` to the pet's front-most opaque pixel
    /// (nose tip or outstretched paw) when facing a partner during `clipName`.
    func forwardReachPoints(forClip clipName: String) -> CGFloat {
        let reach = ClipStore.shared.horizontalReach(named: clipName, packID: currentPackID)
        let assetFacesLeft = (currentPack.manifest.rendering.defaultFacing == "left")
        let normForward = assetFacesLeft ? reach.left : reach.right
        let renderedWidth = windowHeight * 0.88 * PetPanel.canvasAspect * visualScaleForClipKey(clipName)
        return normForward * renderedWidth
    }

    /// Conservative horizontal half-width (in screen points) covering both front & rear silhouette bounds of `clipName`.
    func silhouetteHalfWidthPoints(forClip clipName: String) -> CGFloat {
        let reach = ClipStore.shared.horizontalReach(named: clipName, packID: currentPackID)
        let normMax = max(reach.left, reach.right)
        let renderedWidth = windowHeight * 0.88 * PetPanel.canvasAspect * visualScaleForClipKey(clipName)
        return normMax * renderedWidth
    }

    var currentSilhouetteHalfWidthPoints: CGFloat {
        silhouetteHalfWidthPoints(forClip: state.clipKey ?? ClipSlot.idle.rawValue)
    }

    var isSleepingOnFloor: Bool {
        guard !isHidden && !isAwayVisiting && attachedSurface?.kind != .appWindow else { return false }
        if case .sleep = state { return true }
        return false
    }

    var isOnDesktopFloor: Bool {
        guard !isHidden && !isAwayVisiting && !isPausedForSleep && !isBusyAirborne else { return false }
        guard attachedSurface?.kind != .appWindow else { return false }
        switch state {
        case .leavingEdge, .arrivingEdge: return false
        case .transition(_, _, _, .leavingEdge, _, _, _): return false
        default: return true
        }
    }

    var isAvailableForSocialPlay: Bool {
        guard isOnDesktopFloor else { return false }
        switch state {
        case .idle, .walk, .customAction, .transition:
            return true
        default:
            return false
        }
    }

    /// True whenever the pet is on the desktop floor and can cleanly respond to an explicit user-triggered
    /// or arrival social interaction (even if currently mid-transition, turning, running, or napping).
    var isReadyForForcedSocialBeat: Bool {
        isOnDesktopFloor || isSleepingOnFloor
    }

    /// True when a silent background app update can safely relaunch without interrupting a drag, jump, or active away visit.
    var isSafeForAutoRelaunch: Bool {
        !isBusyAirborne && !isAwayVisiting
    }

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
    ///   while you're actively typing (`keyDown` within 3.5s) and the pet is over the bottom input zone or near cursor,
    ///   it automatically fades to 24% & clicks through; holding `⌥ Option` over it also temporarily clicks through.
    /// - When ON: hovering near the pet always fades & clicks through; hold `⌥ Option` to grab/click/right-click it.
    var alwaysClickThroughEnabled: Bool = false {
        didSet {
            if !alwaysClickThroughEnabled {
                isGhostActive = false
                panel.ignoresMouseEvents = !canvasView.isScreenPointOnPet(NSEvent.mouseLocation)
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
        } else if case .customAction(let actionID, _, _, _, _, _, _, _, _, _, _, _) = state,
                  !availableCustomActions().contains(where: { $0.id == actionID }) {
            enterState(.idle(remaining: 4.0), urgent: true)
        } else if case .eatTreat(let clipName, _, _) = state,
                  ClipStore.shared.url(named: clipName, packID: pack.id) == nil {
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
        let changed = (activeDisplayID != 0 && activeDisplayID != screen.displayID)
        activeDisplayID = screen.displayID
        if changed && displayLink != nil {
            startTickTimer()
        }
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

    private enum AutonomousActivityTag: Equatable {
        case none
        case slept
        case patrolled
        case perched
        case custom(String)
    }

    private var blinkTimer: TimeInterval = 3.2
    private var blinkDurationLeft: TimeInterval = 0
    /// Homeostatic pet energy reserve (`0.0` sleepy -> `1.0` rested). Recharges during sleep, drains when awake/active.
    private var energy: Double = 0.62
    private var lastAutonomousActivity: AutonomousActivityTag = .slept
    private var manualVariantCycle: [String: Int] = [:]
    private var manualSleepCycleIndex: Int = 0
    private var zoomiesSubPhase: ZoomiesSubPhase = .cruise(remaining: 1.5)
    private var zoomiesMidSpinCooldown: TimeInterval = 2.4
    private var zoomiesBarked: Bool = false
    private var zoomiesPaceSmoothed: CGFloat = 1.0
    private var zoomiesLeanSmoothed: CGFloat = 0.0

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
        case .drag, .fall, .wallClimb, .jumpUpTakeoff, .jumpUpAir, .jumpDownTakeoff, .stepElevation:
            return true
        case .transition(let clipName, _, _, _, _, _, _):
            return clipName == "wall_climb_to_fall"
        default:
            return false
        }
    }

    private var isPausedForSleep = false
    private(set) var isHidden: Bool = false
    private(set) var isTornDown: Bool = false
    private var isGhostActive: Bool = false
    private var ghostAlpha: CGFloat = 1.0

    // LAN visit walk-out/in & visitor lifecycle state
    private var onEdgeExitComplete: (() -> Void)?
    private var pendingWalkOutAfterFloor: (exitRight: Bool, onExited: () -> Void)?
    private var pendingArrivalBanner: String?
    private var visitorElapsed: TimeInterval = 0
    private var visitorDeparting: Bool = false

    /// Active dual-pet social rendezvous target (cleared once arrival braking begins or on cancellation).
    private var socialWalkTarget: (targetX: CGFloat, faceX: CGFloat, onArrived: (() -> Void)?)?
    /// Pending arrival callback fired ONLY after the pet finishes its natural braking bridge (`walk_to_idle`) and settles cleanly into `.idle`.
    private var pendingSocialArrival: (faceX: CGFloat, onArrived: (() -> Void)?)?
    private var socialChaseRole: SocialChaseRole?
    private var socialChaseReverseTimer: TimeInterval = 0
    private var workspaceObservers: [NSObjectProtocol] = []
    private var defaultCenterObservers: [NSObjectProtocol] = []

    // Head/chin scratch hover detector (gentle cursor petting)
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

    init(
        role: PetRole = .resident,
        initialPackID: String? = nil,
        initialSizePreset: PetSizePreset? = nil,
        targetDisplayID: CGDirectDisplayID? = nil
    ) {
        self.role = role
        if let initialSizePreset {
            self.sizePreset = initialSizePreset
            self.windowHeight = initialSizePreset.points
        }
        if let initialPackID {
            self.currentPack = PetPackStore.shared.pack(id: initialPackID)
        }
        self.panel = PetPanel(height: windowHeight)
        let pSize = PetPanel.panelSize(forCatHeight: windowHeight)
        self.canvasView = PetCanvasView(frame: NSRect(origin: .zero, size: pSize))
        super.init()
        self.panel.contentView = canvasView
        self.canvasView.interactionDelegate = self
        if let targetDisplayID, targetDisplayID != 0 {
            self.activeDisplayID = targetDisplayID
        }
        if case .visitor(let profile, _) = role {
            self.chaseCursorEnabled = false
            self.canvasView.setNameBadge(profile.badgeText)
        }

        tracker.refresh(includeAppWindows: effectiveAllowWindowPerching)
        spawnAtComfortableSpot()
        registerSleepNotifications()
    }

    deinit {
        removeObservers()
    }

    func start() {
        guard !isTornDown else { return }
        panel.orderFrontRegardless()
        startTickTimer()
    }

    func stop() {
        stopTickTimer()
        canvasView.setPlaybackPaused(true)
    }

    /// Cleanly tears down a transient visitor engine so zero observers, DisplayLinks, or AVPlayers leak.
    func teardown() {
        guard !isTornDown else { return }
        isTornDown = true
        onEdgeExitComplete = nil
        pendingWalkOutAfterFloor = nil
        onVisitorArrivedOnScreen = nil
        onVisitorInteraction = nil
        onRequestSocialFarewell = nil
        onVisitorRequestContextMenu = nil
        onVisitorDeparted = nil
        residentFootCenterProvider = nil
        socialWalkTarget = nil
        pendingSocialArrival = nil
        stopTickTimer()
        removeObservers()
        canvasView.shutdown()
        canvasView.interactionDelegate = nil
        panel.orderOut(nil)
        panel.close()
    }

    private func removeObservers() {
        let ws = NSWorkspace.shared.notificationCenter
        for token in workspaceObservers {
            ws.removeObserver(token)
        }
        workspaceObservers.removeAll()
        for token in defaultCenterObservers {
            NotificationCenter.default.removeObserver(token)
        }
        defaultCenterObservers.removeAll()
    }

    private func startTickTimer() {
        lastTickTime = 0
        displayLink?.invalidate()
        // Bind CADisplayLink to the physical `activeScreen` (NOT `panel`) so VSync ticks NEVER pause
        // when the panel temporarily crosses completely off the screen bezel during visit walk-out/in!
        let link = activeScreen.displayLink(target: self, selector: #selector(displayLinkTick(_:)))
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
        if isAwayVisiting {
            onRequestRecallFromVisit?()
            return
        }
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
        tracker.refresh(includeAppWindows: effectiveAllowWindowPerching)
        validateAttachedSurfaceAfterFullScan()
        ghostAlpha = 0.0
        panel.alphaValue = 0.0
        panel.orderFrontRegardless()
        canvasView.setPlaybackPaused(false)
        renderCurrentFrame(dt: 0)
        panel.ignoresMouseEvents = !canvasView.isScreenPointOnPet(NSEvent.mouseLocation)
        startTickTimer()
        if playGreeting {
            triggerBounce(intensity: 0.10)
            canvasView.spawnHeartParticles(count: 2)
        }
    }

    private func ensureVisibleBeforeAction() {
        if isAwayVisiting {
            onRequestRecallFromVisit?()
            return
        }
        if isHidden {
            showPet(playGreeting: false)
        }
    }

    // MARK: - LAN Visiting Edge Transitions & Social Reactions

    /// True if another display touches `screen` on its left or right vertical edge.
    private func hasAdjacentScreen(onRight: Bool, of screen: NSScreen) -> Bool {
        let f = screen.frame
        for other in NSScreen.screens where other.displayID != screen.displayID {
            let of = other.frame
            let verticalOverlap = min(f.maxY, of.maxY) - max(f.minY, of.minY)
            guard verticalOverlap > 40 else { continue }
            if onRight && abs(of.minX - f.maxX) <= 12 {
                return true
            }
            if !onRight && abs(of.maxX - f.minX) <= 12 {
                return true
            }
        }
        return false
    }

    /// Always chooses whichever horizontal edge (left or right) of the active screen is closest to the pet.
    func preferredVisitExitRight() -> Bool {
        let vf = activeScreen.visibleFrame
        return (vf.maxX - footCenter.x) <= (footCenter.x - vf.minX)
    }

    /// Walks the pet smoothly off the chosen screen edge. Once fully clear of the bezel:
    /// - Resident enters `isAwayVisiting = true` (0 CPU/GPU, panel hidden).
    /// - Visitor hides its panel and fires `onExited` so the coordinator can tear it down.
    func beginWalkOutForVisit(exitRight: Bool, bannerText: String? = nil, onExited: @escaping () -> Void) {
        if !isVisitor && isAwayVisiting {
            onExited()
            return
        }
        if isHidden {
            showPet(playGreeting: false)
        }
        if let bannerText, !bannerText.isEmpty {
            canvasView.spawnVisitBanner(bannerText, duration: 1.8)
        }
        onEdgeExitComplete = nil
        pendingWalkOutAfterFloor = nil

        // If perched/standing on an elevated app window, jump down gracefully to the floor first, then walk out!
        if attachedSurface?.kind == .appWindow && !isBusyAirborne {
            pendingWalkOutAfterFloor = (exitRight, onExited)
            beginJumpDownFromWindow(preferredDir: exitRight ? 1 : -1)
            return
        }
        if isBusyAirborne {
            pendingWalkOutAfterFloor = (exitRight, onExited)
            return
        }
        startLeavingEdgeNow(exitRight: exitRight, onExited: onExited)
    }

    private func startLeavingEdgeNow(exitRight: Bool, onExited: @escaping () -> Void) {
        let dir: CGFloat = exitRight ? 1 : -1
        onEdgeExitComplete = onExited
        if attachedSurface?.kind == .appWindow {
            attachedSurface = tracker.floorSurface(on: activeScreen)
            attachedWindowLastRect = nil
        }
        enterState(.leavingEdge(direction: dir, phase: 0))
    }

    /// Aborts an in-progress walk-out (e.g. if the remote peer disconnected before we exited the edge).
    func cancelWalkOutIfPossible() {
        onEdgeExitComplete = nil
        pendingWalkOutAfterFloor = nil
        let isLeaving: Bool
        switch state {
        case .leavingEdge: isLeaving = true
        case .transition(_, _, _, .leavingEdge, _, _, _): isLeaving = true
        default: isLeaving = false
        }
        guard isLeaving else { return }
        let b = horizontalMovementBounds(for: attachedSurface)
        let clampedX = min(max(footCenter.x, b.minX), b.maxX)
        if abs(clampedX - footCenter.x) > 12 {
            let dir: CGFloat = clampedX >= footCenter.x ? 1 : -1
            facingRight = dir > 0
            state = .arrivingEdge(direction: dir, targetX: clampedX, phase: 0, greetOnArrival: false)
        } else {
            enterState(.idle(remaining: 3.5))
        }
    }

    /// Walks the pet smoothly IN from outside the specified screen edge onto the desktop floor.
    func beginWalkInFromVisit(fromRight: Bool, targetX: CGFloat? = nil, bannerText: String? = nil) {
        guard !isTornDown else { return }
        isAwayVisiting = false
        isHidden = false
        isGhostActive = false
        visitorDeparting = false
        onEdgeExitComplete = nil
        pendingWalkOutAfterFloor = nil

        tracker.refresh(includeAppWindows: effectiveAllowWindowPerching)
        let screen = activeScreen
        let vf = screen.visibleFrame
        let floor = tracker.floorSurface(on: screen)
        attachedSurface = floor
        attachedWindowLastRect = nil
        let floorY = floor?.topY ?? SurfaceTracker.floorY(for: screen)

        let hasAdj = hasAdjacentScreen(onRight: fromRight, of: screen)
        let startOffset = hasAdj ? (windowWidth * 0.04) : (windowWidth * 0.54)
        let startX = fromRight ? (vf.maxX + startOffset) : (vf.minX - startOffset)

        let b = horizontalMovementBounds(for: floor)
        let defaultDest = fromRight
            ? max(b.minX + 40, b.maxX - 165 * sizeScale)
            : min(b.maxX - 40, b.minX + 165 * sizeScale)
        let destX = min(max(targetX ?? defaultDest, b.minX), b.maxX)
        let dir: CGFloat = fromRight ? -1 : 1

        footCenter = NSPoint(x: startX, y: floorY)
        velocity = .zero
        facingRight = dir > 0
        currentSpeedX = dir * walkSpeed
        currentHangRatio = PetPose.walk1.surfaceHangRatio(for: currentPack)
        currentVisualScale = visualScaleForClipKey(ClipSlot.walk.rawValue)
        if case .visitor(let profile, _) = role {
            canvasView.setNameBadge(profile.badgeText)
        }
        pendingArrivalBanner = bannerText
        state = .arrivingEdge(direction: dir, targetX: destX, phase: 0, greetOnArrival: true)

        ghostAlpha = hasAdj ? 0.0 : 1.0
        panel.alphaValue = ghostAlpha
        panel.ignoresMouseEvents = true
        panel.orderFrontRegardless()
        canvasView.setPlaybackPaused(false)
        syncPanelPosition()
        renderCurrentFrame(dt: 0)
        startTickTimer()
    }

    private func finishEdgeWalkOut() {
        let cb = onEdgeExitComplete
        onEdgeExitComplete = nil
        pendingWalkOutAfterFloor = nil
        currentSpeedX = 0
        velocity = .zero

        if !isVisitor {
            isAwayVisiting = true
        }
        stopTickTimer()
        canvasView.setPlaybackPaused(true)
        panel.ignoresMouseEvents = true
        panel.orderOut(nil)
        state = .idle(remaining: 4.0)
        cb?()
    }

    /// Resident greets an arriving LAN visitor purely via body language (wakes gently and faces visitor;
    /// full mutual approach & nose-to-nose sniff is orchestrated by `SocialChoreographer`).
    func greetVisitor(at visitorX: CGFloat) {
        guard !isTornDown && !isVisitor && !isHidden && !isAwayVisiting && !isBusyAirborne else { return }
        wakeSilentlyForSocial(facingX: visitorX)
    }

    func wakeSilentlyForSocial(facingX: CGFloat) {
        guard !isTornDown && !isHidden && !isAwayVisiting && !isBusyAirborne else { return }
        if case .sleep = state {
            enterState(.idle(remaining: 7.0))
        }
        faceToward(x: facingX)
    }

    func faceToward(x targetX: CGFloat) {
        guard abs(targetX - footCenter.x) > 8 else { return }
        let wantRight = targetX >= footCenter.x
        guard wantRight != facingRight else { return }
        switch state {
        case .idle, .customAction:
            facingRight = wantRight
        default:
            break
        }
    }

    func clearSocialWalkTarget() {
        socialWalkTarget = nil
        pendingSocialArrival = nil
        socialChaseRole = nil
        socialChaseReverseTimer = 0
    }

    private func beginSocialArrivalBrake(_ social: (targetX: CGFloat, faceX: CGFloat, onArrived: (() -> Void)?)) {
        socialWalkTarget = nil
        pendingSocialArrival = (faceX: social.faceX, onArrived: social.onArrived)
        // ALWAYS brake via non-urgent `enterState(.idle)` so `.walk` plays `walk_to_idle` and `.run` plays `run_to_walk -> walk_to_idle`!
        enterState(.idle(remaining: 14.0))
    }

    private func completePendingSocialArrivalIfNeeded() {
        guard let arrival = pendingSocialArrival else { return }
        guard case .idle = state else { return }
        pendingSocialArrival = nil
        currentSpeedX = 0
        faceToward(x: arrival.faceX)
        arrival.onArrived?()
    }

    /// Moves on the desktop floor to `targetX` using ONLY real transition bridges and 1:1 Root-Motion locomotion
    /// (ZERO drifting, ZERO hard cuts, ZERO teleporting!). Chooses `.run` (`idle_to_walk -> walk_to_run -> run`)
    /// strictly when `absDx >= minRunMoveDistancePoints`; otherwise `.walk` (`idle_to_walk -> walk`), and predicts
    /// exact braking distance (`walk_to_idle` / `run_to_walk -> walk_to_idle`) before invoking `onArrived`.
    func walkToMeet(
        targetX: CGFloat,
        faceX: CGFloat,
        preferRun: Bool = false,
        onArrived: (() -> Void)? = nil
    ) {
        guard !isTornDown && !isHidden && !isAwayVisiting && !isBusyAirborne else {
            onArrived?()
            return
        }
        socialChaseRole = nil
        socialChaseReverseTimer = 0
        pendingSocialArrival = nil
        let b = horizontalMovementBounds(for: attachedSurface)
        let clampedX = min(max(targetX, b.minX + 6), b.maxX - 6)
        let dx = clampedX - footCenter.x
        let absDx = abs(dx)
        if absDx <= 12 * sizeScale {
            socialWalkTarget = nil
            if state.postureHub == .locomotion {
                beginSocialArrivalBrake((targetX: clampedX, faceX: faceX, onArrived: onArrived))
            } else if case .transition(let cName, let cElapsed, let cDur, _, let cDir, let cV0, let cV1) = state, cName != "wall_climb_to_fall" {
                pendingSocialArrival = (faceX: faceX, onArrived: onArrived)
                state = .transition(
                    clipName: cName,
                    elapsed: cElapsed,
                    duration: cDur,
                    nextState: .idle(remaining: 14.0),
                    moveDirection: cDir,
                    startSpeed: cV0,
                    endSpeed: cV1
                )
            } else {
                if case .idle = state {
                    faceToward(x: faceX)
                    state = .idle(remaining: 14.0)
                    onArrived?()
                } else {
                    pendingSocialArrival = (faceX: faceX, onArrived: onArrived)
                    enterState(.idle(remaining: 14.0))
                }
            }
            return
        }
        let dir: CGFloat = dx >= 0 ? 1 : -1
        socialWalkTarget = (targetX: clampedX, faceX: faceX, onArrived: onArrived)
        let shouldRun = preferRun && hasClip(named: ClipSlot.run.rawValue) && absDx >= minRunMoveDistancePoints
        if shouldRun {
            let estDur = max(1.2, min(10.0, Double(absDx / max(100, runSpeed)) + 2.5))
            enterState(.run(direction: dir, remaining: estDur, phase: 0, dustTimer: 0.16))
        } else {
            let estDur = max(1.4, min(16.0, Double(absDx / max(36, walkSpeed)) + 4.0))
            // If ALREADY walking in the exact same direction (e.g. seamlessly continuing from `arrivingEdge`), stay in `.walk`!
            if case .walk(let curDir, _, let curPhase, _, _, _, _) = state, curDir == dir {
                state = .walk(direction: dir, remaining: estDur, phase: curPhase)
                return
            }
            enterState(.walk(direction: dir, remaining: estDur, phase: 0))
        }
    }

    /// Plays the first available pure body-language social clip from `preferredClipNames` (O(N) scalable) at
    /// 100% natural 1.0x speed, strictly anchored in place (ZERO artificial sliding!). Non-looping one-shot clips
    /// ALWAYS play their full natural duration; `loopDuration` applies strictly to looping clips.
    /// Returns the total expected duration (including any real posture entry/exit bridges).
    @discardableResult
    func performSocialClip(
        _ preferredClipNames: [String],
        faceX: CGFloat? = nil,
        holdIdleAfter: TimeInterval = 4.5,
        loopDuration: TimeInterval? = nil,
        bringToFront: Bool = false
    ) -> TimeInterval {
        guard !isTornDown && !isHidden && !isAwayVisiting && !isBusyAirborne else { return 0 }
        socialWalkTarget = nil
        pendingSocialArrival = nil
        socialChaseRole = nil
        socialChaseReverseTimer = 0
        if bringToFront {
            panel.orderFrontRegardless()
        }
        if let faceX, abs(faceX - footCenter.x) > 8, state.postureHub == .seated {
            facingRight = faceX >= footCenter.x
        }
        guard let clipName = preferredClipNames.first(where: { ClipStore.shared.url(named: $0, packID: currentPackID) != nil }),
              let clipDur = ClipStore.shared.duration(named: clipName, packID: currentPackID) else {
            enterState(.idle(remaining: holdIdleAfter))
            return 0.6
        }

        if clipName == ClipSlot.petted.rawValue {
            let dur = min(9.5, max(2.2, clipDur))
            enterState(.petted(elapsed: 0, duration: dur), urgent: state.postureHub == .seated)
            return dur
        }

        let loopingSocialClips: Set<String> = ["pant_wag", "groom", "belly", "army_crawl"]
        let isLoop = loopingSocialClips.contains(clipName)
        let hub: PostureHub = (clipName == "belly" || clipName == "army_crawl") ? .lying : .seated
        let dur: TimeInterval
        if isLoop {
            let defaultLoopDur = (clipName == "army_crawl")
                ? min(4.2, max(2.8, clipDur))
                : min(5.2, max(3.6, clipDur))
            dur = loopDuration ?? defaultLoopDur
        } else {
            // Never truncate one-shot social animations (`sniff_greet`, `circle_sniff`, `paw_boop`, `play_bow`, `cautious_watch`, `head_bunt`)!
            dur = min(9.5, max(1.4, clipDur))
        }

        let matchedCfg = currentPack.manifest.resolvedCustomActions.first(where: { $0.id == clipName || $0.clip == clipName })
        let actionID = matchedCfg?.id ?? "social_\(clipName)"
        if clipName == "howl" {
            SoundPlayer.shared.playVoice(for: currentPack, volume: 0.56, minCooldown: 2.0)
        }

        // Always play real posture/locomotion bridges when transitioning from locomotion, lying, or into a lying pose (`army_crawl`, `belly`).
        let needsExitOrEntryBridge: Bool = {
            if state.postureHub == .locomotion || state.postureHub == .lying { return true }
            if case .transition = state { return true }
            if let fk = state.clipKey,
               ClipStore.shared.transitionClipName(from: fk, to: clipName, packID: currentPackID) != nil {
                return true
            }
            if state.postureHub == .seated,
               ClipStore.shared.transitionClipName(from: ClipSlot.idle.rawValue, to: clipName, packID: currentPackID) != nil {
                return true
            }
            return false
        }()
        let entryBridgeDur: TimeInterval = {
            guard needsExitOrEntryBridge else { return 0 }
            var total: TimeInterval = 0
            if case .run = state,
               let r2w = ClipStore.shared.transitionClipName(from: ClipSlot.run.rawValue, to: ClipSlot.walk.rawValue, packID: currentPackID),
               let d = ClipStore.shared.duration(named: r2w, packID: currentPackID) {
                total += d
            }
            if state.postureHub == .locomotion,
               let w2i = ClipStore.shared.transitionClipName(from: ClipSlot.walk.rawValue, to: ClipSlot.idle.rawValue, packID: currentPackID),
               let d = ClipStore.shared.duration(named: w2i, packID: currentPackID) {
                total += d
            } else if let fk = state.clipKey, fk != ClipSlot.idle.rawValue,
                      let ex = ClipStore.shared.transitionClipName(from: fk, to: ClipSlot.idle.rawValue, packID: currentPackID),
                      let d = ClipStore.shared.duration(named: ex, packID: currentPackID) {
                total += d
            }
            if let en = ClipStore.shared.transitionClipName(from: ClipSlot.idle.rawValue, to: clipName, packID: currentPackID),
               let d = ClipStore.shared.duration(named: en, packID: currentPackID) {
                total += min(7.5, max(0.35, d))
            }
            return total
        }()
        let exitBridgeDur: TimeInterval = {
            guard let b = ClipStore.shared.transitionClipName(from: clipName, to: ClipSlot.idle.rawValue, packID: currentPackID),
                  let bd = ClipStore.shared.duration(named: b, packID: currentPackID) else { return 0 }
            return min(7.5, max(0.35, bd))
        }()

        let alreadySameClip: Bool = {
            if case .customAction(_, let curClip, _, _, _, _, _, _, _, _, _, _) = state, curClip == clipName {
                return true
            }
            return false
        }()

        enterState(.customAction(
            actionID: actionID,
            clipName: clipName,
            hub: hub,
            loops: isLoop,
            remaining: dur,
            elapsed: 0,
            phase: 0,
            energyDrainSec: 120,
            fallbackPose: hub == .lying ? .sleep : .idle,
            faceInward: false,
            chainToSleepVariant: nil,
            chainProb: 0
        ), urgent: !needsExitOrEntryBridge)
        if alreadySameClip {
            canvasView.restartActiveVideo()
        }

        NSLog("[PawMate][Social] \(currentPackID) performSocialClip '\(clipName)' (dur=\(String(format: "%.2f", dur))s, bridge=\(String(format: "%.2f", entryBridgeDur))s)")
        return entryBridgeDur + dur + exitBridgeDur
    }

    @discardableResult
    func launchSocialChase(direction: CGFloat, duration: TimeInterval, role: SocialChaseRole = .leader) -> TimeInterval {
        guard !isTornDown && !isHidden && !isAwayVisiting && !isBusyAirborne else { return 0 }
        socialWalkTarget = nil
        pendingSocialArrival = nil
        socialChaseRole = role
        socialChaseReverseTimer = 0
        let dir: CGFloat = direction >= 0 ? 1 : -1
        zoomiesMidSpinCooldown = role == .leader ? 1.4 : 99.0
        let entryDur = estimatedLocomotionEntryDuration(to: ClipSlot.run.rawValue)
        // ALWAYS enter `.run` via real transition bridges (`idle_to_walk -> walk_to_run -> run`) — NEVER hard-cut!
        enterState(.run(direction: dir, remaining: duration, phase: 0, dustTimer: 0.14))
        return entryDur + duration
    }

    func startSocialNap(duration: TimeInterval, faceX: CGFloat) {
        guard !isTornDown && !isHidden && !isAwayVisiting && !isBusyAirborne else { return }
        socialWalkTarget = nil
        pendingSocialArrival = nil
        socialChaseRole = nil
        socialChaseReverseTimer = 0
        faceToward(x: faceX)
        enterState(.sleep(remaining: duration, zTimer: 4.0, variant: .curled))
    }

    /// Plays dedicated studio treat animations on a visiting pet purely through body language (zero text banner spam):
    /// - `.pet`: plays `petted.mov` (blissful squinting eyes & cheek nuzzle) + soft natural voice
    /// - `.feed`: plays the pack's species treat clip (`eat_fish.mov` for cats, `eat_bone.mov` for dogs) + soft natural voice
    func receiveHostTreat(kind: VisitInteractionKind) {
        guard !isTornDown && isVisitor && !visitorDeparting else { return }
        socialWalkTarget = nil

        let canPlaySeatedBehavior: Bool = {
            if isBusyAirborne { return false }
            switch state {
            case .leavingEdge, .arrivingEdge: return false
            default: return true
            }
        }()

        switch kind {
        case .pet:
            triggerBounce(intensity: 0.06)
            SoundPlayer.shared.playVoice(for: currentPack, volume: 0.45, minCooldown: 1.0)
            if canPlaySeatedBehavior {
                currentSpeedX = 0
                if let dur = ClipStore.shared.duration(for: .petted, packID: currentPackID) {
                    let alreadyPetted: Bool
                    if case .petted = state { alreadyPetted = true } else { alreadyPetted = false }
                    enterState(.petted(elapsed: 0, duration: min(12.0, max(2.0, dur))))
                    if alreadyPetted {
                        canvasView.restartActiveVideo()
                    }
                } else if availableCustomActions().contains(where: { $0.id == "belly" }) {
                    triggerCustomAction(id: "belly")
                } else if case .sleep = state {
                    enterState(.idle(remaining: 6.0))
                }
            }

        case .feed:
            let treat = currentPack.manifest.treat
            triggerBounce(intensity: 0.06)
            SoundPlayer.shared.playVoice(for: currentPack, volume: 0.48, minCooldown: 0.9)
            if canPlaySeatedBehavior {
                currentSpeedX = 0
                if let dur = ClipStore.shared.duration(named: treat.clip, packID: currentPackID) {
                    let alreadyEating: Bool
                    if case .eatTreat(let c, _, _) = state, c == treat.clip { alreadyEating = true } else { alreadyEating = false }
                    enterState(.eatTreat(clipName: treat.clip, elapsed: 0, duration: min(12.0, max(2.0, dur))))
                    if alreadyEating {
                        canvasView.restartActiveVideo()
                    }
                } else if let firstAction = availableCustomActions().first {
                    triggerCustomAction(id: firstAction.id)
                } else if case .sleep = state {
                    enterState(.idle(remaining: 6.0))
                }
            }

        case .tap:
            if case .sleep = state { enterState(.idle(remaining: 6.0)) }
            triggerBounce(intensity: 0.08)
            SoundPlayer.shared.playVoice(for: currentPack, volume: 0.44, minCooldown: 1.0)

        case .sendHome:
            departVisitorNow(bannerText: nil)
        }
    }

    /// Feeds the resident pet its species-specific treat (`eat_fish.mov` for cats, `eat_bone.mov` for dogs, etc.).
    func feedTreatNow() {
        if isAwayVisiting {
            onRequestRecallFromVisit?()
            return
        }
        ensureVisibleBeforeAction()
        if isBusyAirborne { return }
        let treat = currentPack.manifest.treat
        guard let dur = ClipStore.shared.duration(named: treat.clip, packID: currentPackID) else { return }
        socialWalkTarget = nil
        currentSpeedX = 0
        triggerBounce(intensity: 0.06)
        SoundPlayer.shared.playVoice(for: currentPack, volume: 0.48, minCooldown: 0.9)
        let alreadyEating: Bool
        if case .eatTreat(let c, _, _) = state, c == treat.clip { alreadyEating = true } else { alreadyEating = false }
        enterState(.eatTreat(clipName: treat.clip, elapsed: 0, duration: min(12.0, max(2.0, dur))))
        if alreadyEating {
            canvasView.restartActiveVideo()
        }
        onResidentHumanInteraction?()
    }

    var hasTreatClip: Bool {
        ClipStore.shared.url(named: currentPack.manifest.treat.clip, packID: currentPackID) != nil
    }

    /// Sends a visiting pet walking smoothly off the nearest screen edge (after an optional silent farewell gesture),
    /// then notifies `onVisitorDeparted`.
    func departVisitorNow(bannerText: String? = nil) {
        guard !isTornDown && isVisitor && !visitorDeparting else { return }
        visitorDeparting = true
        socialWalkTarget = nil
        let walkOut: () -> Void = { [weak self] in
            guard let self else { return }
            let exitRight = self.preferredVisitExitRight()
            self.beginWalkOutForVisit(exitRight: exitRight, bannerText: bannerText) { [weak self] in
                self?.onVisitorDeparted?()
            }
        }
        if let onRequestSocialFarewell, onRequestSocialFarewell(walkOut) {
            return
        }
        walkOut()
    }

    func summonToScreenCenter() {
        if isAwayVisiting {
            onRequestRecallFromVisit?()
            return
        }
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
        if isAwayVisiting {
            onRequestRecallFromVisit?()
            return
        }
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
        if isAwayVisiting {
            onRequestRecallFromVisit?()
            return
        }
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
            // Preserve the pet's current facing direction whenever that side has comfortable horizontal clearance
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

    private func resolveAvailableSleepVariant(_ desired: SleepVariant) -> SleepVariant {
        guard ClipStore.shared.url(named: desired.rawValue, packID: currentPackID) != nil else {
            return .curled
        }
        return desired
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

    // MARK: - Declarative Species Custom Actions (Cat & Dog Action Libraries)

    private func parseHub(_ raw: String) -> PostureHub {
        switch raw.lowercased() {
        case "lying": return .lying
        case "perched": return .perched
        default: return .seated
        }
    }

    private func parseFallbackPose(_ raw: String?) -> PetPose {
        guard let raw else { return .idle }
        switch raw.lowercased() {
        case "groom": return .groom
        case "belly": return .belly
        case "happy": return .happy
        case "sleep": return .sleep
        default: return .idle
        }
    }

    /// Returns all manifest-declared species custom actions that are actually playable in the active Pet Pack.
    func availableCustomActions() -> [PetPackManifest.CustomActionConfig] {
        currentPack.manifest.resolvedCustomActions.filter { action in
            if !action.requiresClip { return true }
            return action.effectiveVariants.contains { ClipStore.shared.url(named: $0.clip, packID: currentPackID) != nil }
        }
    }

    private func availableVariants(for action: PetPackManifest.CustomActionConfig) -> [PetPackManifest.CustomActionConfig.Variant] {
        let all = action.effectiveVariants
        let withClips = all.filter { ClipStore.shared.url(named: $0.clip, packID: currentPackID) != nil }
        if !withClips.isEmpty { return withClips }
        return all.first.map { [$0] } ?? []
    }

    private func makeCustomActionState(
        for action: PetPackManifest.CustomActionConfig,
        variant: PetPackManifest.CustomActionConfig.Variant
    ) -> State {
        let dur: TimeInterval
        if action.loop {
            dur = TimeInterval.random(in: action.closedDurationRange)
        } else {
            dur = ClipStore.shared.duration(named: variant.clip, packID: currentPackID)
                ?? TimeInterval.random(in: action.closedDurationRange)
        }
        return .customAction(
            actionID: action.id,
            clipName: variant.clip,
            hub: parseHub(variant.hub),
            loops: action.loop,
            remaining: dur,
            elapsed: 0,
            phase: 0,
            energyDrainSec: max(30.0, action.energyDrainSeconds),
            fallbackPose: parseFallbackPose(action.fallbackPose),
            faceInward: !action.allowOnWindow,
            chainToSleepVariant: variant.chainToSleepVariant,
            chainProb: variant.chainProbability ?? 0.0
        )
    }

    private func pickWeightedVariant(for action: PetPackManifest.CustomActionConfig) -> PetPackManifest.CustomActionConfig.Variant? {
        let candidates = availableVariants(for: action)
        guard !candidates.isEmpty else { return nil }
        let total = candidates.reduce(0.0) { $0 + max(0.01, $1.weight) }
        var roll = Double.random(in: 0..<total)
        for v in candidates {
            let w = max(0.01, v.weight)
            if roll < w { return v }
            roll -= w
        }
        return candidates.first
    }

    /// Triggers any species custom action declared in `manifest.customActions` (manual menu invocation).
    func triggerCustomAction(id: String) {
        if isAwayVisiting {
            onRequestRecallFromVisit?()
            return
        }
        ensureVisibleBeforeAction()
        if isBusyAirborne { return }
        guard let action = availableCustomActions().first(where: { $0.id == id }) else { return }
        let candidates = availableVariants(for: action)
        guard !candidates.isEmpty else { return }

        let idx = manualVariantCycle[id] ?? 0
        let chosen = candidates[idx % candidates.count]
        manualVariantCycle[id] = idx + 1
        currentSpeedX = 0

        let nextState = makeCustomActionState(for: action, variant: chosen)
        let alreadySameOneShot: Bool
        if !action.loop, case .customAction(_, let curClip, _, false, _, _, _, _, _, _, _, _) = state, curClip == chosen.clip {
            alreadySameOneShot = true
        } else {
            alreadySameOneShot = false
        }
        enterState(nextState)
        if alreadySameOneShot {
            canvasView.restartActiveVideo()
        }
        if action.playVoice {
            if let bubble = action.voiceBubble, !bubble.isEmpty {
                canvasView.spawnVoiceBubble(texts: [bubble])
            } else {
                canvasView.spawnVoiceBubble(texts: currentPack.manifest.ui.voiceBubbles)
            }
            SoundPlayer.shared.playVoice(for: currentPack, volume: 0.72, minCooldown: 0.6)
        }
    }

    func groomNow() { triggerCustomAction(id: "groom") }
    func watchTabletNow() { triggerCustomAction(id: "ipad") }
    func bellyKneadNow() { triggerCustomAction(id: "belly") }

    func napNow() {
        if isAwayVisiting {
            onRequestRecallFromVisit?()
            return
        }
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
        if isAwayVisiting {
            onRequestRecallFromVisit?()
            return
        }
        ensureVisibleBeforeAction()
        if isBusyAirborne { return }
        let dir = preferredDirectionForCurrentSurface()
        enterState(.walk(direction: dir, remaining: TimeInterval.random(in: 4.0...7.0), phase: 0))
    }

    func triggerZoomiesRun() {
        if isAwayVisiting {
            onRequestRecallFromVisit?()
            return
        }
        ensureVisibleBeforeAction()
        if isBusyAirborne { return }
        let dir = preferredDirectionForCurrentSurface(minRunway: 320 * sizeScale)
        let isDog = currentPack.manifest.species == .dog
        let durRange: ClosedRange<TimeInterval> = isDog ? 12.0...17.0 : 8.5...12.5
        resetZoomiesChoreography(startWithTurbo: true)
        enterState(.run(direction: dir, remaining: TimeInterval.random(in: durRange), phase: 0, dustTimer: 0.08))
        canvasView.spawnDustPuff(movingRight: dir > 0)
    }

    private func resetZoomiesChoreography(startWithTurbo: Bool) {
        zoomiesSubPhase = startWithTurbo
            ? .turboSurge(remaining: TimeInterval.random(in: 1.2...1.9))
            : .cruise(remaining: TimeInterval.random(in: 1.2...1.8))
        zoomiesMidSpinCooldown = TimeInterval.random(in: 2.2...3.4)
        zoomiesBarked = false
        zoomiesPaceSmoothed = startWithTurbo ? 1.15 : 1.0
        zoomiesLeanSmoothed = 0.0
    }

    private func preferredDirectionForCurrentSurface(minRunway customMinRunway: CGFloat? = nil) -> CGFloat {
        let b = horizontalMovementBounds(for: attachedSurface)
        let spaceLeft = footCenter.x - b.minX
        let spaceRight = b.maxX - footCenter.x
        let minRunway = customMinRunway ?? (140 * sizeScale)
        if spaceLeft < minRunway && spaceRight > spaceLeft { return 1 }
        if spaceRight < minRunway && spaceLeft > spaceRight { return -1 }
        // Ambient companion magnetism: while a buddy is visiting on the same floor, stay in their neighborhood!
        if let buddyX = companionMagnetXProvider?() {
            let dx = buddyX - footCenter.x
            if abs(dx) > 250 * sizeScale && Double.random(in: 0...1) < 0.82 {
                return dx >= 0 ? 1 : -1
            }
        }
        // Keep current facing direction when both sides have open runway so seated idle -> walk/run
        // never triggers an unnecessary 180° horizontal mirror flip (pet will naturally use 3D `turn.mov` at edges).
        return facingRight ? 1 : -1
    }

    // MARK: - Spawn & Sizing

    private func spawnAtComfortableSpot() {
        let screen = NSScreen.main ?? NSScreen.screens[0]
        lockActiveDisplay(to: screen)
        // Prefer the quiet bottom-right corner nest on startup so the pet never spawns over center input boxes,
        // automatically standing above the Dock when shown or near the bottom bezel when hidden.
        let floor = tracker.floorSurface(on: screen)
            ?? tracker.surfaces.first(where: { $0.kind == .screenFloor })
        attachedSurface = floor
        footCenter = NSPoint(
            x: screen.visibleFrame.maxX - 180,
            y: floor?.topY ?? SurfaceTracker.floorY(for: screen)
        )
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
        guard !isTornDown && !isPausedForSleep && !isHidden && !isAwayVisiting else { return }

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
        case .walk, .leavingEdge, .arrivingEdge: scanInterval = 0.45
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

        if chaseCursorEnabled {
            evaluateCursorChase(dt: dt)
        }
        if !isGhostActive {
            evaluateHeadScratchHover(dt: dt)
        }

        stepState(dt: dt)
        // `stepState` can finish an edge walk-out and call `teardown()` (for visitors) or set
        // `isAwayVisiting = true` (for resident). Bail out immediately so we NEVER spawn a zombie
        // AVURLAsset / AVPlayerLooper onto a torn-down or hidden panel!
        guard !isTornDown && !isPausedForSleep && !isHidden && !isAwayVisiting else { return }
        trackLiveFloorHeight(dt: dt)
        renderCurrentFrame(dt: dt)
        // Run AFTER renderCurrentFrame so `panel.frame` and `visibleLayer.transform` are 0-frame-lagged
        // when toggling WindowServer click-through (`ignoresMouseEvents`) around the exact pet silhouette!
        updateFocusGhostState(dt: dt)
    }

    /// True pixel-accurate WindowServer pass-through + optional Ghost Click-Through mode:
    /// - macOS WindowServer treats hardware `AVPlayerLayer` bounds as a solid rectangle whenever
    ///   `ignoresMouseEvents == false`, swallowing clicks in transparent padding around the cat.
    /// - Therefore, in DEFAULT mode (`alwaysClickThroughEnabled == false`), we dynamically set
    ///   `panel.ignoresMouseEvents = !cursorOnPet` at 120Hz using the exact animated alpha silhouette:
    ///   every transparent pixel around the cat passes clicks/scrolls/hovers straight through to underlying apps,
    ///   while hovering directly on the cat's body unlocks left-click, drag, double-click, and right-click!
    /// - In Click-Through mode (`alwaysClickThroughEnabled == true`): hovering near the cat's tight silhouette
    ///   fades to 24% & clicks through; hold `⌥ Option` directly over her body to grab or right-click.
    private func updateFocusGhostState(dt: TimeInterval) {
        let isDraggingState: Bool
        if case .drag = state { isDraggingState = true } else { isDraggingState = false }
        let isLeavingEdgeState: Bool
        if case .leavingEdge = state { isLeavingEdgeState = true } else { isLeavingEdgeState = false }
        let isInteracting = isDraggingState || canvasView.isPointerTracking

        let mouse = NSEvent.mouseLocation
        let cursorOnPet = canvasView.isScreenPointOnPet(mouse)
        let shouldIgnoreMouse: Bool

        if isLeavingEdgeState {
            isGhostActive = false
            shouldIgnoreMouse = true
        } else if isInteracting {
            isGhostActive = false
            shouldIgnoreMouse = false
        } else if !alwaysClickThroughEnabled || chaseCursorEnabled {
            isGhostActive = false
            shouldIgnoreMouse = !cursorOnPet
        } else {
            // Query live WindowServer/HID Option key state directly (reliable even when PawMate is inactive!).
            let optionHeld = CGEventSource.flagsState(.combinedSessionState).contains(.maskAlternate)
                || NSEvent.modifierFlags.contains(.option)

            let hoverPad: CGFloat = isGhostActive ? (20.0 * sizeScale) : (8.0 * sizeScale)
            let cursorNearPet = cursorOnPet || canvasView.isScreenPointOnPet(mouse, paddingPoints: hoverPad)
            isGhostActive = !optionHeld && cursorNearPet
            shouldIgnoreMouse = !(optionHeld && cursorOnPet)
        }

        if panel.ignoresMouseEvents != shouldIgnoreMouse {
            panel.ignoresMouseEvents = shouldIgnoreMouse
        }

        // Smooth edge portal fade ONLY when crossing a display edge that touches an adjacent secondary monitor
        // (prevents ghost bleed onto the neighbor display while letting single-monitor bezels clip naturally).
        var edgePortalAlpha: CGFloat = 1.0
        switch state {
        case .leavingEdge(let dir, _):
            let screen = activeScreen
            if hasAdjacentScreen(onRight: dir > 0, of: screen) {
                let vf = screen.visibleFrame
                let distInside = dir > 0 ? (vf.maxX - footCenter.x) : (footCenter.x - vf.minX)
                let fadeStart = windowWidth * 0.44
                let fadeEnd: CGFloat = 0.0
                edgePortalAlpha = min(1.0, max(0.0, (distInside - fadeEnd) / max(1.0, fadeStart - fadeEnd)))
            }
        case .arrivingEdge(let dir, _, _, _):
            let screen = activeScreen
            if hasAdjacentScreen(onRight: dir < 0, of: screen) {
                let vf = screen.visibleFrame
                let distInside = dir < 0 ? (vf.maxX - footCenter.x) : (footCenter.x - vf.minX)
                let fadeStart: CGFloat = 0.0
                let fadeEnd = windowWidth * 0.44
                edgePortalAlpha = min(1.0, max(0.0, (distInside - fadeStart) / max(1.0, fadeEnd - fadeStart)))
            }
        default:
            break
        }

        let targetAlpha: CGFloat = (isGhostActive ? 0.24 : 1.0) * edgePortalAlpha
        if edgePortalAlpha < 0.999 {
            ghostAlpha = targetAlpha
        } else {
            ghostAlpha += (targetAlpha - ghostAlpha) * min(1.0, CGFloat(dt) * 14.0)
            if abs(ghostAlpha - targetAlpha) < 0.004 {
                ghostAlpha = targetAlpha
            }
        }
        if abs(panel.alphaValue - ghostAlpha) > 0.002 {
            panel.alphaValue = ghostAlpha
        }
    }

    /// Gentle head/chin scratch detector: softly rubbing cursor over the pet's head triggers a happy squint!
    private func evaluateHeadScratchHover(dt: TimeInterval) {
        let mouse = NSEvent.mouseLocation
        defer { lastHoverMouse = mouse }

        if headRubCooldown > 0 {
            headRubCooldown = max(0, headRubCooldown - dt)
            headRubAccum = 0
            return
        }

        switch state {
        case .idle, .perch:
            break
        case .customAction(let aid, _, _, _, _, _, _, _, _, _, _, _) where aid == "belly" || aid == "pant_wag":
            break
        default:
            headRubAccum = 0
            return
        }

        let dx = mouse.x - footCenter.x
        let dy = mouse.y - footCenter.y
        let inHeadZone = canvasView.isScreenPointOnPet(mouse)
            && abs(dx) < windowHeight * 0.32
            && dy > windowHeight * 0.14
            && dy < windowHeight * 0.82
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
                triggerBounce(intensity: 0.07)
                if !isVisitor {
                    onResidentHumanInteraction?()
                } else {
                    onVisitorInteraction?(.pet)
                }
                // Play dedicated `petted.mov` head-scratch bliss video when sitting in `.idle`!
                if case .idle = state, let petDur = ClipStore.shared.duration(for: .petted, packID: currentPackID) {
                    enterState(.petted(elapsed: 0, duration: min(12.0, max(2.0, petDur))))
                } else {
                    let activeHasVideo = state.clipKey.flatMap { ClipStore.shared.url(named: $0, packID: currentPackID) } != nil
                    if !activeHasVideo {
                        enterState(.happy(remaining: 1.8), urgent: true)
                    }
                }
                if Double.random(in: 0...1) < 0.45 {
                    SoundPlayer.shared.playVoice(for: currentPack, volume: 0.42, minCooldown: 4.5)
                }
                if isVisitor {
                    canvasView.spawnVisitBanner("💗 好舒服~", duration: 1.6)
                    onVisitorInteraction?(.pet)
                }
            }
        } else {
            headRubAccum = max(0, headRubAccum - dt * 0.8)
        }
    }

    private func evaluateCursorChase(dt: TimeInterval) {
        if isVisitor { return }
        switch state {
        case .drag, .fall, .jumpUpTakeoff, .jumpUpAir, .jumpDownTakeoff, .wallClimb, .landing, .happy, .meow, .petted, .eatTreat, .transition, .turn, .leavingEdge, .arrivingEdge: return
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

        let sprintThreshold: CGFloat = max(240 * sizeScale, minRunMoveDistancePoints * 0.75)
        let walkThreshold: CGFloat = max(72 * sizeScale, walkBrakeDistancePoints + 12 * sizeScale)
        let keepRunThreshold: CGFloat = max(140 * sizeScale, runBrakeDistancePoints * 0.65)

        if absDx > sprintThreshold && absDx < 1100 * max(1.0, sizeScale) {
            if case .run(let curDir, _, let phase, let dust) = state, curDir == dir {
                state = .run(direction: dir, remaining: 0.8, phase: phase, dustTimer: dust)
            } else {
                // ALWAYS use real bridges (`idle_to_walk -> walk_to_run -> run` or `walk_to_run -> run`)!
                enterState(.run(direction: dir, remaining: 0.9, phase: 0, dustTimer: 0.08))
            }
        } else if absDx > walkThreshold && absDx <= sprintThreshold {
            if case .walk(let curDir, _, let phase, _, _, _, _) = state, curDir == dir {
                state = .walk(direction: dir, remaining: 0.6, phase: phase)
            } else if case .run(let curDir, _, let phase, let dust) = state, curDir == dir, absDx > keepRunThreshold {
                state = .run(direction: dir, remaining: 0.4, phase: phase, dustTimer: dust)
            } else if case .run = state {
                enterState(.walk(direction: dir, remaining: 0.8, phase: 0))
            } else {
                // ALWAYS use real `idle_to_walk` bridge!
                enterState(.walk(direction: dir, remaining: 0.8, phase: 0))
            }
        } else if absDx <= walkThreshold {
            // Caught up to cursor -> cleanly decelerate via `run_to_walk -> walk_to_idle` / `walk_to_idle`!
            if case .walk = state {
                enterState(.idle(remaining: 2.0))
            } else if case .run = state {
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
            }
        }
    }

    /// Continuously monitors the live floor baseline at 120Hz when macOS Dock is shown, hidden (`⌥⌘D`),
    /// resized, or moved between edges/monitors:
    /// - Significant elevation shift (`|ΔY| >= 12pt`, Dock shown/hidden): triggers real `step_up.mov` / `step_down.mov`
    ///   animation (or physical mini-hop fallback) instead of flat elevator levitation!
    /// - Tiny micro-adjustments (`< 12pt`, e.g. subtle Dock resize): eases smoothly in place.
    private func trackLiveFloorHeight(dt: TimeInterval) {
        guard !isBusyAirborne else { return }
        guard let surf = attachedSurface, surf.kind == .screenFloor else { return }
        if case .leavingEdge = state { return }
        if case .arrivingEdge = state { return }
        if case .landing = state { return }

        let screen = activeScreen
        let targetY = SurfaceTracker.floorY(for: screen)
        let deltaY = targetY - footCenter.y

        if abs(deltaY) >= 12.0 {
            beginStepElevation(fromY: footCenter.y, toY: targetY, on: screen)
            return
        }

        if abs(deltaY) > 0.25 {
            let alpha = min(1.0, CGFloat(dt) * 16.0)
            footCenter.y += deltaY * alpha
            if abs(footCenter.y - targetY) <= 0.35 {
                footCenter.y = targetY
            }
        }
        let b = horizontalMovementBounds(for: attachedSurface)
        if footCenter.x < b.minX || footCenter.x > b.maxX {
            footCenter.x = min(max(footCenter.x, b.minX), b.maxX)
        }
    }

    private func beginStepElevation(fromY startY: CGFloat, toY targetY: CGFloat, on screen: NSScreen) {
        let isUp = targetY > startY
        let clipName = isUp ? ClipSlot.stepUp.rawValue : ClipSlot.stepDown.rawValue
        let clipDur = ClipStore.shared.duration(named: clipName, packID: currentPackID)
        let hasClip = (clipDur != nil)
        let duration = clipDur ?? 0.48

        let vf = screen.visibleFrame
        let updatedFloor = tracker.floorSurface(on: screen) ?? Surface(
            id: "floor-live-\(screen.displayID)",
            displayID: screen.displayID,
            windowID: nil,
            ownerPID: nil,
            ownerName: "Desktop",
            topY: targetY,
            minX: vf.minX,
            maxX: vf.maxX,
            kind: .screenFloor
        )
        attachedSurface = updatedFloor
        attachedWindowLastRect = nil
        currentSpeedX = 0
        velocity = .zero
        canvasView.setActiveVideoRate(1.0)

        let wasIdle: Bool
        if case .idle = state { wasIdle = true } else { wasIdle = false }
        nextCrossfadeDuration = (wasIdle && hasClip) ? 0.05 : 0.12

        state = .stepElevation(
            clipName: clipName,
            startY: startY,
            targetY: targetY,
            startX: footCenter.x,
            elapsed: 0,
            duration: duration,
            dustSpawned: false
        )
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
        case .leavingEdge(let dir, _): return (dir, walkSpeed)
        case .arrivingEdge(let dir, _, _, _): return (dir, walkSpeed)
        default: return nil
        }
    }

    /// Resolves physically grounded horizontal speed (`pt/s`) from the active clip's embedded Root-Motion
    /// curve synchronized to AVPlayer's live frame clock and exact on-screen rendered video height
    /// (`windowHeight * 0.88 * visualScale`), eliminating forward/backward paw sliding across all scales & clips.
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
        let activeScale: CGFloat = {
            let rc = currentPack.manifest.rendering
            if dur > 0.05, rc.clipScaleCurves[clipName] != nil {
                let u = CGFloat(min(1.0, max(0.0, t / dur)))
                if let curved = rc.evalScaleCurve(for: clipName, at: u) {
                    return curved
                }
            }
            return visualScaleForClipKey(clipName)
        }()
        let renderedVideoHeight = windowHeight * 0.88 * activeScale
        if let speed = ClipStore.shared.rootMotionSpeed(
            named: clipName,
            packID: currentPackID,
            atTime: t,
            duration: dur,
            looping: looping,
            renderedVideoHeight: renderedVideoHeight
        ) {
            let extraMult = CGFloat(currentPack.manifest.rendering.fullHeightRootMotionMult[clipName] ?? 1.0)
            let raw = speed * extraMult
            if looping {
                // Steady-state walk/run loops oscillate naturally around gait speed but NEVER stall to a
                // near-zero treadmill crawl due to noisy white-fur optical-flow troughs.
                let minSpeed = fallback * 0.78
                let maxSpeed = max(minSpeed, fallback * 1.60)
                return min(maxSpeed, max(minSpeed, raw))
            }
            if fallback > 4.0 {
                // Transition bridges: prevent vertical-hop spikes (e.g. 400+ pt/s during idle_to_walk),
                // and STRICTLY obey the embedded Root-Motion curve (`floorSpeed = 0`) on `idle_to_*` and `*_to_idle`
                // so planted/seated paws NEVER drift or ice-skate across the floor!
                let maxSpeed = max(fallback * 1.45, walkSpeed * 1.25)
                if clipName.hasPrefix("idle_to_") || clipName.hasSuffix("_to_idle") {
                    return min(maxSpeed, max(0.0, raw))
                } else {
                    // Continuous locomotion-to-locomotion bridge (`walk_to_run`, `run_to_walk`)
                    return min(maxSpeed, max(fallback * 0.78, raw))
                }
            }
            return raw
        }
        return fallback
    }

    /// Resolves horizontal motion direction & fallback speed envelope for any transition bridge clip.
    /// When the bridge has an embedded Root-Motion curve, the curve itself governs instantaneous speed
    /// bounded cleanly by these physical start/end velocities.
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
            let endSpd = clipName == "idle_to_walk" ? walkSpeed : tl.speed
            return (hasRM ? tl.direction : 0, 0, endSpd)
        }
        if let fl = fromLoco {
            let hasRM = ClipStore.shared.rootMotionCurve(named: clipName, packID: currentPackID) != nil
            let startSpd = abs(currentSpeedX) > 10 ? abs(currentSpeedX) : fl.speed
            return (hasRM ? fl.direction : 0, startSpd, 0)
        }
        return (0, 0, 0)
    }

    /// Single source of truth for horizontal movement bounds of `footCenter.x`.
    /// Cat nose/tail extend up to ±0.45 * windowWidth from `footCenter.x`, so screen edges enforce
    /// `0.46 * windowWidth + 4pt` padding so the pet NEVER walks off-screen before turning back!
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
        case .walk(let dir, _, _, _, _, _, _), .run(let dir, _, _, _), .leavingEdge(let dir, _), .arrivingEdge(let dir, _, _, _):
            return dir > 0
        case .jumpUpTakeoff(_, _, _, let targetX, _):
            return abs(targetX - footCenter.x) > 12 ? (targetX >= footCenter.x) : nil
        case .jumpDownTakeoff(_, _, _, _, let dir, _):
            return dir > 0
        case .customAction(_, _, _, _, _, _, _, _, _, let faceInward, _, _) where faceInward:
            // Only flip inward when truly close to the edge the pet currently faces so props don't clip,
            // avoiding unnecessary 180° mirror flips in the middle of the desktop!
            let b = horizontalMovementBounds(for: attachedSurface)
            let spaceRight = b.maxX - footCenter.x
            let spaceLeft = footCenter.x - b.minX
            let ahead = facingRight ? spaceRight : spaceLeft
            if ahead < windowWidth * 0.28 {
                return spaceRight >= spaceLeft
            }
            return nil
        default:
            return nil
        }
    }

    private func isClipPixelLockedToIdle(_ key: String?) -> Bool {
        guard let key else { return false }
        switch key {
        case ClipSlot.idle.rawValue,
             ClipSlot.land.rawValue, ClipSlot.landSoft.rawValue, ClipSlot.landHigh.rawValue, ClipSlot.landDive.rawValue,
             ClipSlot.petted.rawValue,
             ClipSlot.stepUp.rawValue, ClipSlot.stepDown.rawValue,
             "sniff_greet", "paw_boop", "head_bunt", "cautious_watch",
             "kpop_dance", "play_tennis", "dig_floor", "play_dead", "chase_tail",
             "belly_rub", "shake_toy", "sneeze_shake":
            return true
        default:
            return key == currentPack.manifest.treat.clip
        }
    }

    private func bridgeEntryCrossfadeDuration(fromKey: String?, bridgeStartKey: String) -> CFTimeInterval {
        let seamMatches = (fromKey == bridgeStartKey)
            || (bridgeStartKey == ClipSlot.idle.rawValue && isClipPixelLockedToIdle(fromKey))
        guard seamMatches else {
            // Exiting a non-idle pose that lacks a dedicated `*_to_idle` bridge (e.g. standalone prop/groom clip):
            // never hard-cut in 0.05s! Use a gentle solid cross-dissolve.
            return 0.26
        }
        switch state {
        case .transition, .turn:
            return 0.05
        default:
            return canvasView.isActiveLoopNearSeam(tolerance: 0.24) ? 0.05 : 0.15
        }
    }

    /// True when standing up from `idle` toward a locomotion target in the OPPOSITE horizontal direction
    /// can cleanly execute `idle_to_walk (current facing) -> 3D turn.mov -> target` with zero mirror flash.
    private func shouldStandUpThenTurn(bridgeName: String, currentDir: CGFloat, targetDir: CGFloat) -> Bool {
        guard bridgeName == "idle_to_walk", targetDir != 0, targetDir != currentDir else { return false }
        guard ClipStore.shared.url(for: .turn, packID: currentPackID) != nil else { return false }
        return remainingDistanceAhead(direction: currentDir) >= 24 * sizeScale
    }

    private func enterState(_ desired: State, urgent: Bool = false) {
        if case .run = desired {
            // Keep zoomies playback rate active while entering run
        } else {
            canvasView.setActiveVideoRate(1.0)
            zoomiesLeanSmoothed = 0.0
        }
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
            completePendingSocialArrivalIfNeeded()
            return
        }

        // If ALREADY playing a non-airborne transition bridge (e.g. `sleep_to_idle`, `walk_to_idle`, `idle_to_walk`),
        // NEVER cut it mid-stride — simply redirect `nextState` so completion chains cleanly via multi-hop bridges!
        if case .transition(let cName, let cElapsed, let cDur, _, let cDir, let cV0, let cV1) = state,
           cName != "wall_climb_to_fall" {
            state = .transition(
                clipName: cName,
                elapsed: cElapsed,
                duration: cDur,
                nextState: desired,
                moveDirection: cDir,
                startSpeed: cV0,
                endSpeed: cV1
            )
            return
        }

        let fromHub = state.postureHub
        let fromKey = state.clipKey

        // Reversing walk direction cleanly without mid-stride mirror pop:
        // Use dedicated `turn.mov` if available; otherwise brake via `walk_to_idle -> idle_to_walk -> walk`!
        if case .walk(let curDir, _, _, _, _, _, _) = state,
           case .walk(let newDir, let newRem, _, _, _, _, _) = desired,
           curDir != newDir {
            if ClipStore.shared.url(for: .turn, packID: currentPackID) != nil {
                beginWallBumpTurn(fromDirection: curDir, toDirection: newDir, hardImpact: false, resumeWalkRemaining: max(1.6, newRem))
                return
            } else if let w2i = ClipStore.shared.transitionClipName(from: ClipSlot.walk.rawValue, to: ClipSlot.idle.rawValue, packID: currentPackID),
                      let dur = ClipStore.shared.duration(named: w2i, packID: currentPackID) {
                let m = transitionMotionParams(clipName: w2i, from: state, to: .idle(remaining: 0))
                nextCrossfadeDuration = bridgeEntryCrossfadeDuration(fromKey: fromKey, bridgeStartKey: ClipSlot.walk.rawValue)
                state = .transition(
                    clipName: w2i,
                    elapsed: 0,
                    duration: min(7.5, max(0.35, dur)),
                    nextState: desired,
                    moveDirection: m.direction,
                    startSpeed: m.startSpeed,
                    endSpeed: m.endSpeed
                )
                return
            }
        }

        // Natural acceleration when launching `run` from a non-locomotion hub:
        // - If BOTH `idle_to_walk` and `walk_to_run` exist, chain them directly:
        //   idle -> idle_to_walk -> walk_to_run -> run.
        // - If ONLY `walk_to_run` exists, do a brief walk warm-up first.
        var resolvedTarget = desired
        if fromHub != .locomotion,
           case .run(let dir, let runRem, _, _) = desired {
            let hasWalkToRun = ClipStore.shared.transitionClipName(from: ClipSlot.walk.rawValue, to: ClipSlot.run.rawValue, packID: currentPackID) != nil
            let hasIdleToWalk = ClipStore.shared.transitionClipName(from: ClipSlot.idle.rawValue, to: ClipSlot.walk.rawValue, packID: currentPackID) != nil
            if hasWalkToRun && !hasIdleToWalk {
                resolvedTarget = .walk(direction: dir, remaining: 0.85, phase: 0, thenRunDuration: runRem)
            }
        }

        let toKey = resolvedTarget.clipKey

        // 3a) Direct convention bridge `<from>_to_<to>.mov` (driven by embedded Root-Motion curve!)
        if let fk = fromKey, let tk = toKey,
           let bridgeName = ClipStore.shared.transitionClipName(from: fk, to: tk, packID: currentPackID),
           let dur = ClipStore.shared.duration(named: bridgeName, packID: currentPackID) {
            let curDir: CGFloat = facingRight ? 1.0 : -1.0
            let wantDir: CGFloat = desiredFacingRight(for: resolvedTarget).map { $0 ? 1.0 : -1.0 } ?? curDir
            let standThenTurn = (fk == ClipSlot.idle.rawValue) && shouldStandUpThenTurn(bridgeName: bridgeName, currentDir: curDir, targetDir: wantDir)
            // Only apply new facing direction when departing from the neutral seated `idle` hub (or locomotion-to-locomotion)
            // AND not deferring reversal to a real 3D `turn.mov` after standing up!
            if !standThenTurn,
               (fk == ClipSlot.idle.rawValue || fromHub == .locomotion),
               let f = desiredFacingRight(for: resolvedTarget) {
                facingRight = f
            }
            var m = transitionMotionParams(clipName: bridgeName, from: state, to: resolvedTarget)
            if standThenTurn && m.direction != 0 {
                m.direction = curDir
            }
            nextCrossfadeDuration = bridgeEntryCrossfadeDuration(fromKey: fk, bridgeStartKey: fk)
            state = .transition(
                clipName: bridgeName,
                elapsed: 0,
                duration: min(7.5, max(0.35, dur)),
                nextState: resolvedTarget,
                moveDirection: m.direction,
                startSpeed: m.startSpeed,
                endSpeed: m.endSpeed
            )
            return
        }

        // 3a-2) Decelerating out of `.run` toward any non-run target (e.g. `.idle`, seated social clip, `.sleep`):
        // ALWAYS hop cleanly via `run_to_walk` -> (chains automatically into `walk_to_idle` -> target)!
        if let fk = fromKey, fk == ClipSlot.run.rawValue, toKey != ClipSlot.run.rawValue,
           let decelBridge = ClipStore.shared.transitionClipName(from: ClipSlot.run.rawValue, to: ClipSlot.walk.rawValue, packID: currentPackID),
           let dur = ClipStore.shared.duration(named: decelBridge, packID: currentPackID) {
            let curDir: CGFloat = facingRight ? 1.0 : -1.0
            let v0 = abs(currentSpeedX) > 10 ? abs(currentSpeedX) : runSpeed
            nextCrossfadeDuration = bridgeEntryCrossfadeDuration(fromKey: fk, bridgeStartKey: ClipSlot.run.rawValue)
            state = .transition(
                clipName: decelBridge,
                elapsed: 0,
                duration: min(7.5, max(0.35, dur)),
                nextState: resolvedTarget,
                moveDirection: curDir,
                startSpeed: v0,
                endSpeed: walkSpeed
            )
            return
        }

        // 3b) Exit-to-hub bridge `<from>_to_idle.mov` (chains onward via `idle_to_*` upon completion!)
        if let fk = fromKey, let tk = toKey, fk != tk, fk != ClipSlot.idle.rawValue, tk != ClipSlot.idle.rawValue,
           let exitBridge = ClipStore.shared.transitionClipName(from: fk, to: ClipSlot.idle.rawValue, packID: currentPackID),
           let dur = ClipStore.shared.duration(named: exitBridge, packID: currentPackID) {
            let m = transitionMotionParams(clipName: exitBridge, from: state, to: .idle(remaining: 0))
            nextCrossfadeDuration = bridgeEntryCrossfadeDuration(fromKey: fk, bridgeStartKey: fk)
            state = .transition(
                clipName: exitBridge,
                elapsed: 0,
                duration: min(7.5, max(0.35, dur)),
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
                let curDir: CGFloat = facingRight ? 1.0 : -1.0
                let wantDir: CGFloat = desiredFacingRight(for: resolvedTarget).map { $0 ? 1.0 : -1.0 } ?? curDir
                let standThenTurn = shouldStandUpThenTurn(bridgeName: enterBridge, currentDir: curDir, targetDir: wantDir)
                if !standThenTurn, let f = desiredFacingRight(for: resolvedTarget) {
                    facingRight = f
                }
                var m = transitionMotionParams(clipName: enterBridge, from: state, to: resolvedTarget)
                if standThenTurn && m.direction != 0 {
                    m.direction = curDir
                }
                nextCrossfadeDuration = fromLanding ? 0.05 : bridgeEntryCrossfadeDuration(fromKey: fromKey, bridgeStartKey: ClipSlot.idle.rawValue)
                state = .transition(
                    clipName: enterBridge,
                    elapsed: 0,
                    duration: min(7.5, max(0.35, dur)),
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
        let treatClip = currentPack.manifest.treat.clip
        if fromLanding && toKey == ClipSlot.idle.rawValue {
            nextCrossfadeDuration = 0.05
        } else if toKey == treatClip {
            nextCrossfadeDuration = 0.14
        } else if (fromKey == ClipSlot.idle.rawValue && isClipPixelLockedToIdle(toKey))
                    || (isClipPixelLockedToIdle(fromKey) && toKey == ClipSlot.idle.rawValue) {
            nextCrossfadeDuration = 0.05
        } else if toKey == ClipSlot.ipad.rawValue || fromKey == ClipSlot.ipad.rawValue || toKey == "pighat" || fromKey == "pighat" {
            nextCrossfadeDuration = 0.26
        } else {
            nextCrossfadeDuration = (fromHub == resolvedTarget.postureHub) ? 0.16 : 0.24
        }
        state = resolvedTarget
        completePendingSocialArrivalIfNeeded()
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

        // Visitor stay timer: after roaming for `stayDuration`, automatically walk back off screen!
        if case .visitor(_, let stayDuration) = role, !visitorDeparting {
            visitorElapsed += dt
            if visitorElapsed >= stayDuration && !isBusyAirborne {
                let canDepartNow: Bool
                switch state {
                case .leavingEdge, .arrivingEdge: canDepartNow = false
                case .transition(_, _, _, .leavingEdge, _, _, _): canDepartNow = false
                default: canDepartNow = true
                }
                if canDepartNow {
                    departVisitorNow(bannerText: nil)
                    return
                }
            }
        }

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
                if let social = socialWalkTarget {
                    beginSocialArrivalBrake(social)
                    return
                }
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
            if let social = socialWalkTarget {
                // Predictive zero-snap braking: begin `walk_to_idle` at exact `walkBrakeDistancePoints` before `targetX`
                // so the pet naturally decelerates via 1:1 Root-Motion and sits right at `targetX` with ZERO slide or snap!
                let distToTarget = dir > 0 ? (social.targetX - footCenter.x) : (footCenter.x - social.targetX)
                let brakeLead = walkBrakeDistancePoints + 6 * sizeScale
                if distToTarget <= brakeLead || nextRem <= 0 {
                    beginSocialArrivalBrake(social)
                    return
                }
            } else if let avoidZones = personalSpaceAvoidXProvider?(), !avoidZones.isEmpty, thenSleepDur == 0, jumpSurfID == nil {
                // Keep exact silhouette-based personal space during free wandering so pets never walk through each other
                let myHalf = silhouetteHalfWidthPoints(forClip: ClipSlot.walk.rawValue)
                let tooClose = avoidZones.contains { zone in
                    let ahead = dir > 0 ? (zone.x - footCenter.x) : (footCenter.x - zone.x)
                    let minGap = myHalf + zone.halfWidth + 14 * sizeScale
                    return ahead > 0 && ahead < minGap
                }
                if tooClose {
                    enterState(.idle(remaining: TimeInterval.random(in: 1.6...3.0)))
                    return
                }
            }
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
            energy = max(0.0, energy - (dt / 26.0) * drainMult)
            let nextRem = remaining - dt
            zoomiesMidSpinCooldown = max(0, zoomiesMidSpinCooldown - dt)
            facingRight = dir > 0

            let targetPace: CGFloat
            let targetLean: CGFloat
            let dustInterval: ClosedRange<TimeInterval>

            // Strictly keep video playback rate locked at 1.0x during `.run` so the gallop NEVER suffers
            // abrupt fast-forward/slow-motion jumps; express zoomies energy via real 3D maneuvers + dust puffs!
            switch zoomiesSubPhase {
            case .turboSurge(let subRem):
                targetPace = 1.05
                targetLean = -dir * 0.028
                dustInterval = 0.12...0.18
                if !zoomiesBarked && phase > 1.2 && currentPack.manifest.species == .dog {
                    zoomiesBarked = true
                    canvasView.spawnVoiceBubble(texts: currentPack.manifest.ui.voiceBubbles)
                }
                if subRem - dt <= 0 {
                    zoomiesSubPhase = .cruise(remaining: TimeInterval.random(in: 1.0...1.65))
                } else {
                    zoomiesSubPhase = .turboSurge(remaining: subRem - dt)
                }

            case .easeBrake(let subRem):
                targetPace = 1.00
                targetLean = 0.0
                dustInterval = 0.18...0.26
                if subRem - dt <= 0 {
                    zoomiesSubPhase = .turboSurge(remaining: TimeInterval.random(in: 1.15...1.80))
                    canvasView.spawnDustPuff(movingRight: dir > 0)
                } else {
                    zoomiesSubPhase = .easeBrake(remaining: subRem - dt)
                }

            case .cruise(let subRem):
                targetPace = 1.00
                targetLean = -dir * 0.014
                dustInterval = 0.17...0.24
                if subRem - dt <= 0 {
                    zoomiesSubPhase = .turboSurge(remaining: TimeInterval.random(in: 1.15...1.80))
                    canvasView.spawnDustPuff(movingRight: dir > 0)
                } else {
                    zoomiesSubPhase = .cruise(remaining: subRem - dt)
                }
            }

            zoomiesPaceSmoothed += (targetPace - zoomiesPaceSmoothed) * min(1.0, CGFloat(dt) * 5.0)
            zoomiesLeanSmoothed += (targetLean - zoomiesLeanSmoothed) * min(1.0, CGFloat(dt) * 8.0)
            canvasView.setActiveVideoRate(1.0)

            let baseMag = rootMotionTargetSpeed(
                clipName: ClipSlot.run.rawValue,
                elapsed: phase,
                duration: nil,
                looping: true,
                fallback: runSpeed
            )
            // Always preserve authentic 1:1 Root-Motion sprint speed (NEVER throttle horizontal speed during `.run`,
            // which caused paw-slip slow-mo; natural passing overlap during tag chases is completely expected!).
            if socialWalkTarget == nil, let chaseRole = socialChaseRole, let partner = socialChasePartnerProvider?() {
                let dxToPartner = partner.x - footCenter.x
                let aheadDist = dir > 0 ? dxToPartner : -dxToPartner
                if chaseRole == .chaser {
                    // If leader reversed behind us, react after ~0.22s and pivot cleanly to keep chasing!
                    if aheadDist < -55 * sizeScale {
                        socialChaseReverseTimer += dt
                        if socialChaseReverseTimer >= 0.22 {
                            socialChaseReverseTimer = 0
                            let newDir: CGFloat = dxToPartner >= 0 ? 1 : -1
                            if nextRem > 1.2, let turnDur = ClipStore.shared.duration(named: "run_turn", packID: currentPackID) {
                                enterZoomieManeuver(clipName: "run_turn", fromDir: dir, toDir: newDir, duration: turnDur, resumeRunRemaining: nextRem)
                            } else {
                                facingRight = newDir > 0
                                state = .run(direction: newDir, remaining: nextRem, phase: phase, dustTimer: dustTimer)
                            }
                            return
                        }
                    } else {
                        socialChaseReverseTimer = 0
                    }
                } else if chaseRole == .leader {
                    // Faster leader (e.g. Bagel) cheekily spins in place or pivots back when far ahead of slower chaser (e.g. Songshu)
                    let behindGap = -aheadDist
                    if behindGap > 340 * sizeScale && zoomiesMidSpinCooldown <= 0 && nextRem > 1.8 {
                        zoomiesMidSpinCooldown = 2.4
                        if let spinDur = ClipStore.shared.duration(named: "zoomie_spin", packID: currentPackID) {
                            enterZoomieManeuver(clipName: "zoomie_spin", fromDir: dir, toDir: dir, duration: spinDur, resumeRunRemaining: nextRem)
                            return
                        } else if let turnDur = ClipStore.shared.duration(named: "run_turn", packID: currentPackID) {
                            enterZoomieManeuver(clipName: "run_turn", fromDir: dir, toDir: -dir, duration: turnDur, resumeRunRemaining: nextRem)
                            return
                        }
                    }
                }
            }
            let targetVx = dir * baseMag * zoomiesPaceSmoothed
            currentSpeedX += (targetVx - currentSpeedX) * min(1.0, CGFloat(dt) * 16.0)
            let nextX = footCenter.x + currentSpeedX * CGFloat(dt)

            // Predictive social deceleration during `.run`: smoothly transition `run -> run_to_walk -> walk -> walk_to_idle`
            // well before `targetX` (NEVER snap or hard-cut from full gallop to seated!).
            if let social = socialWalkTarget {
                let distToTarget = dir > 0 ? (social.targetX - footCenter.x) : (footCenter.x - social.targetX)
                let runBrakeLead = runBrakeDistancePoints + 24 * sizeScale
                if distToTarget <= runBrakeLead || nextRem <= 0 {
                    canvasView.setActiveVideoRate(1.0)
                    let remWalkDur = max(1.6, Double(max(0, distToTarget) / max(36, walkSpeed)) + 3.0)
                    enterState(.walk(direction: dir, remaining: remWalkDur, phase: 0))
                    return
                }
            }

            switch handleHorizontalSurfaceMotion(nextX: nextX, dir: &dir, isRunning: true) {
            case .leapedOff:
                canvasView.setActiveVideoRate(1.0)
                return
            case .hitWall(let newDir):
                canvasView.setActiveVideoRate(1.0)
                if let social = socialWalkTarget {
                    beginSocialArrivalBrake(social)
                    return
                }
                if nextRem > 2.2, let turnDur = ClipStore.shared.duration(named: "run_turn", packID: currentPackID) {
                    enterZoomieManeuver(clipName: "run_turn", fromDir: -newDir, toDir: newDir, duration: turnDur, resumeRunRemaining: nextRem)
                    return
                }
                beginWallBumpTurn(fromDirection: -newDir, toDirection: newDir, hardImpact: true, resumeWalkRemaining: TimeInterval.random(in: 2.0...3.4))
                return
            case .moved:
                break
            }

            dustTimer -= dt
            if dustTimer <= 0 {
                canvasView.spawnDustPuff(movingRight: dir > 0)
                dustTimer = TimeInterval.random(in: dustInterval)
            }

            let distAhead = remainingDistanceAhead(direction: dir)
            let distBehind = remainingDistanceAhead(direction: -dir)
            let runStrides = currentPack.manifest.rendering.runStrideCount ?? 1
            let nearRunStrideSeam = canvasView.isActiveLoopNearStrideSeam(strideCount: runStrides, tolerance: 0.085)

            // Real 3D edge turnaround (`run_turn.mov`) — waits for a matching outstretched stride peak!
            if nextRem > 2.2 && phase > 0.35 && distAhead <= 165 * sizeScale
                && (nearRunStrideSeam || distAhead <= 65 * sizeScale),
               let turnDur = ClipStore.shared.duration(named: "run_turn", packID: currentPackID) {
                enterZoomieManeuver(clipName: "run_turn", fromDir: dir, toDir: -dir, duration: turnDur, resumeRunRemaining: nextRem)
                return
            }

            // Real 3D mid-screen zoomies flourish: strictly stride-locked entry so `run` hands off cleanly to `zoomie_spin`/`run_turn`!
            if nextRem > 3.0 && zoomiesMidSpinCooldown <= 0 && nearRunStrideSeam
                && distAhead > 180 * sizeScale && distBehind > 180 * sizeScale {
                let hasSpin = ClipStore.shared.duration(named: "zoomie_spin", packID: currentPackID)
                let hasTurn = ClipStore.shared.duration(named: "run_turn", packID: currentPackID)
                if hasSpin != nil || hasTurn != nil {
                    zoomiesMidSpinCooldown = TimeInterval.random(in: 3.0...4.6)
                    if let spinDur = hasSpin, (hasTurn == nil || Double.random(in: 0...1) < 0.62) {
                        enterZoomieManeuver(clipName: "zoomie_spin", fromDir: dir, toDir: dir, duration: spinDur, resumeRunRemaining: nextRem)
                        return
                    } else if let turnDur = hasTurn {
                        enterZoomieManeuver(clipName: "run_turn", fromDir: dir, toDir: -dir, duration: turnDur, resumeRunRemaining: nextRem)
                        return
                    }
                }
            }

            // Final cooldown when zoomies finishes (or nearing edge near the very end)
            let hasRunToWalk = ClipStore.shared.transitionClipName(from: ClipSlot.run.rawValue, to: ClipSlot.walk.rawValue, packID: currentPackID) != nil
            let finalBrakeMargin = hasRunToWalk ? (200 * sizeScale) : (95 * sizeScale)
            let finalWallBrake = nextRem <= 2.2 && phase > 0.35 && distAhead <= finalBrakeMargin
                && (nearRunStrideSeam || distAhead <= 65 * sizeScale)
            let runTimeDone = nextRem <= 0 && (nearRunStrideSeam || nextRem <= -2.4)

            if finalWallBrake || runTimeDone {
                socialChaseRole = nil
                socialChaseReverseTimer = 0
                canvasView.setActiveVideoRate(1.0)
                zoomiesLeanSmoothed = 0.0
                // Dogs love catching their breath with happy panting (`pant_wag`) after a big zoomies sprint!
                if !hasRunToWalk,
                   currentPack.manifest.species == .dog,
                   let pantAction = availableCustomActions().first(where: { $0.id == "pant_wag" }),
                   let variant = pickWeightedVariant(for: pantAction),
                   Double.random(in: 0...1) < 0.58 {
                    currentSpeedX = 0
                    enterState(makeCustomActionState(for: pantAction, variant: variant))
                } else {
                    enterState(.walk(direction: dir, remaining: TimeInterval.random(in: 1.8...3.2), phase: 0))
                }
            } else {
                let speedFactor = Double(abs(currentSpeedX) / max(1, runSpeed))
                state = .run(
                    direction: dir,
                    remaining: nextRem,
                    phase: phase + dt * max(0.5, speedFactor),
                    dustTimer: dustTimer
                )
            }

        case .zoomieManeuver(let clipName, let fromDir, let toDir, let mElapsed, let mDur, let resumeRunRem):
            energy = max(0.0, energy - (dt / 32.0) * drainMult)
            let nextElapsed = mElapsed + dt
            let liveClip = canvasView.activeVideoPlaybackTime(forClip: clipName)
            let u: Double
            if let live = liveClip, live.duration > 0.05 {
                u = min(1.0, max(0.0, live.time / live.duration))
            } else {
                u = min(1.0, max(0.0, nextElapsed / max(0.25, mDur)))
            }
            // Video starts facing `fromDir` (for `run_turn` it physically pivots 180° to `toDir`; for `zoomie_spin` it spins 360° back to `fromDir`!)
            facingRight = fromDir > 0
            zoomiesLeanSmoothed = 0.0
            canvasView.setActiveVideoRate(1.0)

            // Sync horizontal velocity cleanly with each maneuver's actual brake / pivot / launch-sprint phase
            // so the pet NEVER gallops in mid-air while standing still on screen!
            let isTurn = (clipName == "run_turn")
            let brakeEnd: Double = isTurn ? 0.24 : 0.16
            let launchStart: Double = isTurn ? 0.46 : 0.68
            let b = horizontalMovementBounds(for: attachedSurface)
            if u < brakeEnd {
                // Smooth skid-deceleration in `fromDir` into the pivot/spin
                let decelFrac = CGFloat(1.0 - (u / brakeEnd))
                let brakeTarget = fromDir * runSpeed * 0.90 * decelFrac * decelFrac
                currentSpeedX += (brakeTarget - currentSpeedX) * min(1.0, CGFloat(dt) * 16.0)
                footCenter.x = min(max(footCenter.x + currentSpeedX * CGFloat(dt), b.minX), b.maxX)
            } else if u >= launchStart {
                // Smooth energetic acceleration in `toDir` straight into full-stride gallop exit
                let launchU = CGFloat(min(1.0, (u - launchStart) / max(0.08, 1.0 - launchStart)))
                let smoothLaunch = launchU * (2.0 - launchU) // fast ease-out so first stride already moves forward!
                let launchTarget = toDir * runSpeed * (0.35 + 0.72 * smoothLaunch)
                currentSpeedX += (launchTarget - currentSpeedX) * min(1.0, CGFloat(dt) * 18.0)
                footCenter.x = min(max(footCenter.x + currentSpeedX * CGFloat(dt), b.minX), b.maxX)
            } else {
                currentSpeedX *= max(0.0, 1.0 - CGFloat(dt) * 22.0)
                if abs(currentSpeedX) < 2.0 { currentSpeedX = 0 }
                if abs(currentSpeedX) > 0.5 {
                    footCenter.x = min(max(footCenter.x + currentSpeedX * CGFloat(dt), b.minX), b.maxX)
                }
            }

            let reachedEnd: Bool
            if let live = liveClip {
                reachedEnd = (live.time >= live.duration - 0.025) || (nextElapsed >= mDur + 0.35)
            } else {
                reachedEnd = nextElapsed >= mDur
            }

            if reachedEnd {
                facingRight = toDir > 0
                zoomiesSubPhase = .turboSurge(remaining: TimeInterval.random(in: 1.25...1.95))
                zoomiesPaceSmoothed = 1.04
                zoomiesMidSpinCooldown = TimeInterval.random(in: 2.8...4.2)
                nextCrossfadeDuration = 0.04
                canvasView.spawnDustPuff(movingRight: toDir > 0)
                state = .run(direction: toDir, remaining: max(1.4, resumeRunRem), phase: 0, dustTimer: 0.12)
            } else {
                state = .zoomieManeuver(
                    clipName: clipName,
                    fromDirection: fromDir,
                    toDirection: toDir,
                    elapsed: nextElapsed,
                    duration: mDur,
                    resumeRunRemaining: max(0.8, resumeRunRem - dt * 0.5)
                )
            }

        case .turn(let fromDir, let toDir, let turnElapsed, let turnDuration, _, let hardImpact, let resumeRem, let afterTurnState):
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
                if let nextTarget = afterTurnState {
                    if case .run = nextTarget,
                       let w2r = ClipStore.shared.transitionClipName(from: ClipSlot.walk.rawValue, to: ClipSlot.run.rawValue, packID: currentPackID),
                       let w2rDur = ClipStore.shared.duration(named: w2r, packID: currentPackID) {
                        state = .transition(
                            clipName: w2r,
                            elapsed: 0,
                            duration: min(7.5, max(0.35, w2rDur)),
                            nextState: nextTarget,
                            moveDirection: toDir,
                            startSpeed: walkSpeed,
                            endSpeed: runSpeed
                        )
                    } else {
                        state = nextTarget
                    }
                } else {
                    state = .walk(direction: toDir, remaining: resumeRem, phase: 0)
                }
            } else {
                state = .turn(
                    fromDirection: fromDir,
                    toDirection: toDir,
                    elapsed: nextElapsed,
                    duration: turnDuration,
                    recoilVx: 0,
                    hardImpact: hardImpact,
                    resumeWalkRemaining: resumeRem,
                    afterTurnState: afterTurnState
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

        case .petted(let petElapsed, let petDuration):
            currentSpeedX = 0
            let nextElapsed = petElapsed + dt
            let reachedEnd: Bool
            if let live = canvasView.activeVideoPlaybackTime(forClip: ClipSlot.petted.rawValue) {
                reachedEnd = (live.time >= live.duration - 0.025) || (nextElapsed >= petDuration + 0.45)
            } else {
                reachedEnd = nextElapsed >= petDuration
            }
            if reachedEnd {
                nextCrossfadeDuration = 0.05
                state = .idle(remaining: TimeInterval.random(in: 4.5...7.5))
            } else {
                state = .petted(elapsed: nextElapsed, duration: petDuration)
            }

        case .eatTreat(let treatClip, let eatElapsed, let eatDuration):
            currentSpeedX = 0
            let nextElapsed = eatElapsed + dt
            let reachedEnd: Bool
            if let live = canvasView.activeVideoPlaybackTime(forClip: treatClip) {
                reachedEnd = (live.time >= live.duration - 0.025) || (nextElapsed >= eatDuration + 0.45)
            } else {
                reachedEnd = nextElapsed >= eatDuration
            }
            if reachedEnd {
                nextCrossfadeDuration = 0.05
                state = .idle(remaining: TimeInterval.random(in: 4.5...7.5))
            } else {
                state = .eatTreat(clipName: treatClip, elapsed: nextElapsed, duration: eatDuration)
            }

        case .customAction(let actionID, let clipName, let hub, let loops, let remaining, let actElapsed, let phase, let drainSec, let fallbackPose, let faceInward, let chainSleep, let chainProb):
            if let cfg = currentPack.manifest.resolvedCustomActions.first(where: { $0.id == actionID }),
               let rawSpeed = cfg.moveSpeed, rawSpeed > 0.5 {
                let liveClip = canvasView.activeVideoPlaybackTime(forClip: clipName)
                let liveT = liveClip?.time ?? actElapsed
                let liveDur = max(0.05, liveClip?.duration ?? remaining)
                let frac = max(0.0, min(1.0, liveT / liveDur))
                let pStart = (cfg.movePhaseRange?.count ?? 0) >= 2 ? max(0.0, min(1.0, cfg.movePhaseRange![0])) : 0.0
                let pEnd = (cfg.movePhaseRange?.count ?? 0) >= 2 ? max(pStart + 0.02, min(1.0, cfg.movePhaseRange![1])) : 1.0
                let env: Double
                if frac < pStart || frac > pEnd {
                    env = 0.0
                } else {
                    let ramp = min(0.06, (pEnd - pStart) * 0.25)
                    let inEnv = ramp > 0.001 ? min(1.0, (frac - pStart) / ramp) : 1.0
                    let outEnv = ramp > 0.001 ? min(1.0, (pEnd - frac) / ramp) : 1.0
                    env = min(inEnv, outEnv)
                }
                let renderedVideoHeight = windowHeight * 0.88 * visualScaleForClipKey(clipName)
                let spd: CGFloat
                if let rmSpeed = ClipStore.shared.rootMotionSpeed(
                    named: clipName,
                    packID: currentPackID,
                    atTime: liveT,
                    duration: liveDur,
                    looping: loops,
                    renderedVideoHeight: renderedVideoHeight
                ) {
                    // True 1:1 zero-slip paw-to-floor lock: advances strictly in sync with pulling front paws!
                    let clamped = min(CGFloat(rawSpeed * 2.2) * sizeScale, max(0.0, rmSpeed))
                    spd = clamped * CGFloat(env)
                } else {
                    spd = CGFloat(rawSpeed * env) * sizeScale
                }
                let dir: CGFloat = facingRight ? 1.0 : -1.0
                let b = horizontalMovementBounds(for: attachedSurface)
                var nextX = max(b.minX, min(b.maxX, footCenter.x + dir * spd * CGFloat(dt)))
                // Prevent moving custom actions (e.g. Songshu's `army_crawl`) from crawling through a floor companion!
                var hitPartnerStopLine = false
                if let partner = partnerCollisionProvider?() {
                    let ahead = dir > 0 ? (partner.x - footCenter.x) : (footCenter.x - partner.x)
                    if ahead > 0 {
                        let minGap = forwardReachPoints(forClip: clipName) + partner.halfWidth + 8 * sizeScale
                        let stopX = partner.x - dir * minGap
                        if (dir > 0 && nextX >= stopX) || (dir < 0 && nextX <= stopX) {
                            nextX = (dir > 0) ? min(footCenter.x, stopX) : max(footCenter.x, stopX)
                            hitPartnerStopLine = true
                        }
                    }
                }
                currentSpeedX = (nextX - footCenter.x) / max(0.001, CGFloat(dt))
                footCenter.x = nextX
                if hitPartnerStopLine {
                    currentSpeedX = 0
                    enterState(.idle(remaining: TimeInterval.random(in: 3.5...6.0)))
                    return
                }
            } else {
                currentSpeedX = 0
            }
            energy = max(0.0, energy - (dt / max(30.0, drainSec)) * drainMult)
            if loops {
                let nextRem = remaining - dt
                if readyForAutonomousExit(remaining: nextRem) {
                    lastAutonomousActivity = .custom(actionID)
                    if let sleepKey = chainSleep,
                       let sleepVar = SleepVariant(rawValue: sleepKey),
                       ClipStore.shared.transitionClipName(from: clipName, to: sleepKey, packID: currentPackID) != nil,
                       energy < 0.65,
                       Double.random(in: 0...1) < chainProb {
                        let durRange = CircadianPhase.current(for: behavior).sleepDurationRange(for: behavior)
                        enterState(.sleep(remaining: TimeInterval.random(in: durRange), zTimer: 2.4, variant: sleepVar))
                    } else {
                        enterState(.idle(remaining: TimeInterval.random(in: 4.5...8.0)))
                    }
                } else {
                    state = .customAction(
                        actionID: actionID,
                        clipName: clipName,
                        hub: hub,
                        loops: true,
                        remaining: nextRem,
                        elapsed: actElapsed + dt,
                        phase: phase + dt,
                        energyDrainSec: drainSec,
                        fallbackPose: fallbackPose,
                        faceInward: faceInward,
                        chainToSleepVariant: chainSleep,
                        chainProb: chainProb
                    )
                }
            } else {
                let nextElapsed = actElapsed + dt
                let reachedEnd: Bool
                if let live = canvasView.activeVideoPlaybackTime(forClip: clipName) {
                    reachedEnd = (live.time >= live.duration - 0.025) || (nextElapsed >= remaining + 0.45)
                } else {
                    reachedEnd = nextElapsed >= remaining
                }
                if reachedEnd {
                    lastAutonomousActivity = .custom(actionID)
                    enterState(.idle(remaining: TimeInterval.random(in: 4.5...8.0)))
                } else {
                    state = .customAction(
                        actionID: actionID,
                        clipName: clipName,
                        hub: hub,
                        loops: false,
                        remaining: remaining,
                        elapsed: nextElapsed,
                        phase: phase + dt,
                        energyDrainSec: drainSec,
                        fallbackPose: fallbackPose,
                        faceInward: faceInward,
                        chainToSleepVariant: chainSleep,
                        chainProb: chainProb
                    )
                }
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

        case .transition(let clipName, let transElapsed, let transDuration, var nextState, var moveDir, let startSpeed, let endSpeed):
            if moveDir != 0 {
                facingRight = moveDir > 0
                let liveClip = canvasView.activeVideoPlaybackTime(forClip: clipName)
                let liveT = liveClip?.time ?? transElapsed
                let liveDur = max(0.01, liveClip?.duration ?? transDuration)
                let p = CGFloat(min(1.0, max(0.0, liveT / liveDur)))
                let smooth = p * p * (3.0 - 2.0 * p)
                let fallbackSpeed = startSpeed + (endSpeed - startSpeed) * smooth
                let targetMag = rootMotionTargetSpeed(
                    clipName: clipName,
                    elapsed: liveT,
                    duration: liveDur,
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
                    let isLeavingNext: Bool
                    if case .leavingEdge = nextState { isLeavingNext = true } else { isLeavingNext = false }
                    if isLeavingNext {
                        // Allow walking seamlessly past the screen edge without bouncing back into the room!
                        footCenter.x = nextX
                    } else {
                        let prevDir = moveDir
                        switch handleHorizontalSurfaceMotion(nextX: nextX, dir: &moveDir, isRunning: abs(currentSpeedX) > (walkSpeed + runSpeed) * 0.5) {
                        case .leapedOff:
                            return
                        case .hitWall(let newDir):
                            if let social = socialWalkTarget {
                                socialWalkTarget = nil
                                pendingSocialArrival = (faceX: social.faceX, onArrived: social.onArrived)
                                currentSpeedX = 0
                                nextState = .idle(remaining: 14.0)
                            } else if pendingSocialArrival != nil || clipName.hasSuffix("_to_idle") {
                                // Already decelerating into seated stop at screen edge — finish sitting cleanly!
                                currentSpeedX = 0
                            } else {
                                let preserveAfterTurn: State? = (locomotionMetrics(for: nextState)?.direction == newDir) ? nextState : nil
                                beginWallBumpTurn(
                                    fromDirection: prevDir,
                                    toDirection: newDir,
                                    hardImpact: abs(currentSpeedX) > (walkSpeed + runSpeed) * 0.5,
                                    resumeWalkRemaining: TimeInterval.random(in: 2.2...3.8),
                                    afterTurnState: preserveAfterTurn
                                )
                                return
                            }
                        case .moved:
                            if let social = socialWalkTarget, clipName != "walk_to_idle" {
                                // If we enter braking range during an active bridge (e.g. `idle_to_walk` or `run_to_walk`),
                                // NEVER hard-cut! Redirect `nextState` to `.idle` so completion seamlessly chains `walk_to_idle`!
                                let distToTarget = moveDir > 0 ? (social.targetX - footCenter.x) : (footCenter.x - social.targetX)
                                if distToTarget <= walkBrakeDistancePoints + 6 * sizeScale {
                                    socialWalkTarget = nil
                                    pendingSocialArrival = (faceX: social.faceX, onArrived: social.onArrived)
                                    nextState = .idle(remaining: 14.0)
                                }
                            }
                        }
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
                let floorY = SurfaceTracker.floorY(for: screen)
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
                let curDir: CGFloat = facingRight ? 1.0 : -1.0

                // If we stood up via `idle_to_walk` in `curDir` while `nextState` heads in the OPPOSITE direction,
                // execute a real seam-locked 3D `turn.mov` right at `walk` frame 0 instead of mirror-flashing!
                if arrivedKey == ClipSlot.walk.rawValue,
                   let toLoco = locomotionMetrics(for: nextState),
                   toLoco.direction != curDir,
                   ClipStore.shared.url(for: .turn, packID: currentPackID) != nil {
                    beginWallBumpTurn(
                        fromDirection: curDir,
                        toDirection: toLoco.direction,
                        hardImpact: false,
                        resumeWalkRemaining: 3.0,
                        seamLocked: true,
                        afterTurnState: nextState
                    )
                    return
                }

                if let arrived = arrivedKey,
                   let tk = nextState.clipKey,
                   arrived != tk {
                    let nextBridgeName: String?
                    if let direct = ClipStore.shared.transitionClipName(from: arrived, to: tk, packID: currentPackID) {
                        nextBridgeName = direct
                    } else if arrived == ClipSlot.idle.rawValue && tk == ClipSlot.run.rawValue {
                        nextBridgeName = ClipStore.shared.transitionClipName(from: ClipSlot.idle.rawValue, to: ClipSlot.walk.rawValue, packID: currentPackID)
                    } else if arrived == ClipSlot.walk.rawValue && nextState.postureHub != .locomotion {
                        nextBridgeName = ClipStore.shared.transitionClipName(from: ClipSlot.walk.rawValue, to: ClipSlot.idle.rawValue, packID: currentPackID)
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
                        } else if arrived == ClipSlot.walk.rawValue,
                                  ClipStore.shared.rootMotionCurve(named: bridge, packID: currentPackID) != nil {
                            // Braking out of walk (`run_to_walk -> walk_to_idle` or `idle_to_walk -> walk_to_idle`):
                            // preserve exact forward Root-Motion direction so paws stay 1:1 locked while stopping!
                            nextMoveDir = (moveDir != 0) ? moveDir : curDir
                            nextV0 = abs(currentSpeedX) > 10 ? abs(currentSpeedX) : walkSpeed
                            nextV1 = 0
                        } else if let toLoco = locomotionMetrics(for: nextState) {
                            let standThenTurn = (arrived == ClipSlot.idle.rawValue)
                                && shouldStandUpThenTurn(bridgeName: bridge, currentDir: curDir, targetDir: toLoco.direction)
                            let bridgeDir = standThenTurn ? curDir : toLoco.direction
                            facingRight = bridgeDir > 0
                            if ClipStore.shared.rootMotionCurve(named: bridge, packID: currentPackID) != nil {
                                nextMoveDir = bridgeDir
                            }
                        } else if arrived == ClipSlot.idle.rawValue, let f = desiredFacingRight(for: nextState) {
                            facingRight = f
                        }
                        nextCrossfadeDuration = 0.05
                        state = .transition(
                            clipName: bridge,
                            elapsed: 0,
                            duration: min(7.5, max(0.35, bridgeDur)),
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
                let isSoftTreatEntry = (arrivedKey == ClipSlot.idle.rawValue && nextKey == currentPack.manifest.treat.clip)
                let startsPixelLockedFromIdle = (arrivedKey == ClipSlot.idle.rawValue && !isSoftTreatEntry && (
                    nextKey == ClipSlot.jumpUp.rawValue
                    || nextKey == ClipSlot.jumpDown.rawValue
                    || isClipPixelLockedToIdle(nextKey)
                ))
                let isDirectShift = !startsPixelLockedFromIdle && !isSoftTreatEntry && (arrivedKey != nextKey && nextKey != nil)
                nextCrossfadeDuration = isSoftTreatEntry ? 0.14 : (isDirectShift ? 0.24 : 0.05)
                state = nextState
                completePendingSocialArrivalIfNeeded()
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
            let floorY = SurfaceTracker.floorY(for: screen)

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
                let floorY = SurfaceTracker.floorY(for: screen)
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

        case .stepElevation(let clipName, let startY, let targetY, let startX, let sElapsed, let sDur, var dustSpawned):
            currentSpeedX = 0
            let isUp = targetY > startY
            let live = canvasView.activeVideoPlaybackTime(forClip: clipName)
            let hasVideo = ClipStore.shared.url(named: clipName, packID: currentPackID) != nil
            let t = live?.time ?? (hasVideo ? 0.0 : sElapsed)
            let dur = max(0.20, live?.duration ?? sDur)
            let u = CGFloat(min(1.0, max(0.0, t / dur)))

            let b = horizontalMovementBounds(for: attachedSurface)
            if hasVideo {
                // Synchronize vertical elevation strictly to the airborne paw-lift -> paw-plant window of `step_up` / `step_down`!
                let liftStart: CGFloat = isUp ? 0.34 : 0.36
                let landEnd: CGFloat = isUp ? 0.72 : 0.70
                if u <= liftStart {
                    footCenter.y = startY
                } else if u >= landEnd {
                    footCenter.y = targetY
                    if !isUp && !dustSpawned {
                        dustSpawned = true
                        canvasView.spawnDustPuff(movingRight: !facingRight)
                    }
                } else {
                    let p = (u - liftStart) / max(0.01, landEnd - liftStart)
                    let smooth = p * p * (3.0 - 2.0 * p)
                    let arcClear: CGFloat = (isUp ? 11.0 : 6.0) * sizeScale
                    footCenter.y = startY + (targetY - startY) * smooth + sin(p * .pi) * arcClear
                    if isUp && p >= 0.10 && !dustSpawned {
                        dustSpawned = true
                        canvasView.spawnDustPuff(movingRight: !facingRight)
                    }
                }
                footCenter.x = min(max(footCenter.x, b.minX), b.maxX)
            } else {
                // Crisp physical mini-hop fallback for packs without `step_up.mov` / `step_down.mov`
                let dir: CGFloat = facingRight ? 1.0 : -1.0
                if u < 0.22 {
                    let dip = sin((u / 0.22) * .pi) * 2.5 * sizeScale
                    footCenter.y = startY - dip
                } else if u < 0.78 {
                    let p = (u - 0.22) / 0.56
                    let smooth = p * p * (3.0 - 2.0 * p)
                    let arcClear: CGFloat = (isUp ? 18.0 : 12.0) * sizeScale
                    footCenter.y = startY + (targetY - startY) * smooth + sin(p * .pi) * arcClear
                    let stepX = startX + dir * 14.0 * sizeScale * smooth
                    footCenter.x = min(max(stepX, b.minX), b.maxX)
                    if !dustSpawned {
                        dustSpawned = true
                        canvasView.spawnDustPuff(movingRight: !facingRight)
                    }
                } else {
                    footCenter.y = targetY
                    footCenter.x = min(max(footCenter.x, b.minX), b.maxX)
                }
            }

            let nextElapsed = sElapsed + dt
            let reachedEnd: Bool
            if let live {
                reachedEnd = (live.time >= live.duration - 0.018) || (nextElapsed >= sDur + 0.45)
            } else {
                reachedEnd = nextElapsed >= sDur
            }

            if reachedEnd {
                footCenter.y = targetY
                if !hasVideo {
                    triggerBounce(intensity: 0.11)
                }
                nextCrossfadeDuration = hasVideo ? 0.05 : 0.10
                state = .idle(remaining: TimeInterval.random(in: 3.5...6.5))
            } else {
                state = .stepElevation(
                    clipName: clipName,
                    startY: startY,
                    targetY: targetY,
                    startX: startX,
                    elapsed: nextElapsed,
                    duration: sDur,
                    dustSpawned: dustSpawned
                )
            }

        case .wallClimb(let onRightWall, let climbElapsed, var slideVy):
            // Real head-down feline vertical screen-edge climb:
            // High up on the screen edge, the pet scrambles briskly downward (`~175 pt/s`, matched to 1.95s 60fps
            // `wall_climb.mov`). Still HIGH above the floor (~355pt / ~38% up the screen — ~2x body lengths!),
            // she stops crawling, anchors her hind claws, reaches her front paws far downward, elongates her
            // spine, and pushes off the wall in a true feline jump (`wall_climb_to_fall -> fall -> land`)!
            let dtF = CGFloat(dt)
            let screen = activeScreen
            let vf = screen.visibleFrame
            let floorY = SurfaceTracker.floorY(for: screen)

            // Exact flush paw-to-screen-edge anchor (`0.166 * windowWidth` at visualScale=1.18 puts gripping paws right on `vf.minX`/`vf.maxX`)
            let wallFootX = onRightWall
                ? (vf.maxX - 0.166 * windowWidth)
                : (vf.minX + 0.166 * windowWidth)
            footCenter.x += (wallFootX - footCenter.x) * min(1.0, dtF * 24.0)
            facingRight = onRightWall

            // Locked to brisk 1.95s 60fps planted-paw scramble cadence so every gripping paw drives the pet swiftly down!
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
                let minForceHeight = min(145.0 * sizeScale, jumpTriggerHeight * 0.80)
                let forceJumpY = floorY + max(minForceHeight, jumpTriggerHeight - 48.0 * sizeScale)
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
                if let pending = pendingWalkOutAfterFloor {
                    pendingWalkOutAfterFloor = nil
                    startLeavingEdgeNow(exitRight: pending.exitRight, onExited: pending.onExited)
                    return
                }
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

        case .leavingEdge(let dir, let phase):
            facingRight = dir > 0
            // Exact 1:1 Root-Motion lock while walking off-screen (ZERO artificial speed boost / sliding!)
            let targetMag = rootMotionTargetSpeed(
                clipName: ClipSlot.walk.rawValue,
                elapsed: phase,
                duration: nil,
                looping: true,
                fallback: walkSpeed
            )
            currentSpeedX += (dir * targetMag - currentSpeedX) * min(1.0, CGFloat(dt) * 18.0)
            footCenter.x += currentSpeedX * CGFloat(dt)

            let screen = activeScreen
            let vf = screen.visibleFrame
            let exitOffset = hasAdjacentScreen(onRight: dir > 0, of: screen)
                ? (windowWidth * 0.06)
                : (windowWidth * 0.56)
            let cleared = (dir > 0 && footCenter.x >= vf.maxX + exitOffset)
                || (dir < 0 && footCenter.x <= vf.minX - exitOffset)
                || phase >= 16.0
            if cleared {
                finishEdgeWalkOut()
            } else {
                let speedFactor = Double(abs(currentSpeedX) / max(1, walkSpeed))
                state = .leavingEdge(direction: dir, phase: phase + dt * max(0.5, speedFactor))
            }

        case .arrivingEdge(let dir, let targetX, let phase, let greetOnArrival):
            facingRight = dir > 0
            // Exact 1:1 Root-Motion lock while walking onto screen (ZERO artificial floor boost / sliding!)
            let targetMag = rootMotionTargetSpeed(
                clipName: ClipSlot.walk.rawValue,
                elapsed: phase,
                duration: nil,
                looping: true,
                fallback: walkSpeed
            )
            currentSpeedX += (dir * targetMag - currentSpeedX) * min(1.0, CGFloat(dt) * 18.0)
            footCenter.x += currentSpeedX * CGFloat(dt)

            let reached = (dir > 0 && footCenter.x >= targetX)
                || (dir < 0 && footCenter.x <= targetX)
                || phase >= 12.0
            if reached {
                // Seamlessly stay on the active `walk.mov` clip (ZERO hard-cut to seated `.idle` and ZERO snap!),
                // let `onVisitorArrivedOnScreen` continue walking straight to the resident if needed, or smoothly
                // decelerate via `walk_to_idle` if staying right here!
                state = .walk(direction: dir, remaining: 0.6, phase: phase)
                if greetOnArrival {
                    if let banner = pendingArrivalBanner {
                        pendingArrivalBanner = nil
                        if !banner.isEmpty {
                            canvasView.spawnVisitBanner(banner, duration: 2.0)
                        }
                    }
                    if isVisitor {
                        canvasView.fadeOutNameBadge(after: 4.2)
                    }
                    SoundPlayer.shared.playVoice(for: currentPack, volume: 0.42, minCooldown: 2.0)
                    onVisitorArrivedOnScreen?(footCenter.x)
                }
                if socialWalkTarget == nil && pendingSocialArrival == nil, case .walk = state {
                    enterState(.idle(remaining: TimeInterval.random(in: 3.5...6.0)))
                }
            } else {
                let speedFactor = Double(abs(currentSpeedX) / max(1, walkSpeed))
                state = .arrivingEdge(direction: dir, targetX: targetX, phase: phase + dt * max(0.5, speedFactor), greetOnArrival: greetOnArrival)
            }
        }
    }

    private func enterZoomieManeuver(
        clipName: String,
        fromDir: CGFloat,
        toDir: CGFloat,
        duration: TimeInterval,
        resumeRunRemaining: TimeInterval
    ) {
        canvasView.setActiveVideoRate(1.0)
        zoomiesLeanSmoothed = 0.0
        facingRight = fromDir > 0
        nextCrossfadeDuration = 0.04
        canvasView.spawnDustPuff(movingRight: fromDir > 0)
        state = .zoomieManeuver(
            clipName: clipName,
            fromDirection: fromDir,
            toDirection: toDir,
            elapsed: 0,
            duration: max(0.5, duration),
            resumeRunRemaining: resumeRunRemaining
        )
    }

    private func beginWallBumpTurn(
        fromDirection: CGFloat,
        toDirection: CGFloat,
        hardImpact: Bool,
        resumeWalkRemaining: TimeInterval,
        seamLocked: Bool = false,
        afterTurnState: State? = nil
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
                resumeWalkRemaining: resumeWalkRemaining,
                afterTurnState: afterTurnState
            )
        } else {
            // Clean fallback for skins without a dedicated `turn.mov` (e.g. pigHat sprites)
            facingRight = toDirection > 0
            nextCrossfadeDuration = 0.14
            state = afterTurnState ?? .walk(direction: toDirection, remaining: resumeWalkRemaining, phase: 0)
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
        case .custom("groom"), .custom("belly"): ritualBonus = 0.24
        case .custom:                            ritualBonus = 0.12
        case .patrolled:                         ritualBonus = 0.10
        default:                                 ritualBonus = 0.0
        }
        let sleepAllowed = (lastAutonomousActivity != .slept)
        let sleepProb = max(0.0, min(0.90, (0.64 - energy) * 1.15 + phaseSleepBias + behavior.sleepPressureBias + ritualBonus))

        // Resident occasional autonomous LAN visiting check (rate-limited inside VisitCoordinator)
        if !isVisitor && isAvailableForAutoVisit {
            onResidentAutonomousVisitTrigger?()
            // If VisitCoordinator just started walking out to visit, stop choosing local behaviors!
            if case .leavingEdge = state { return }
            if case .transition(_, _, _, .leavingEdge, _, _, _) = state { return }
        }

        // Visitors stay lively & social during their short visit rather than curling up for a 3-minute nap,
        // and occasionally stroll over near the host's resident pet!
        if isVisitor {
            if !onWindow,
               let residentPt = residentFootCenterProvider?(),
               activeScreen.frame.contains(residentPt) {
                let dx = residentPt.x - footCenter.x
                if abs(dx) > 170 * sizeScale && Double.random(in: 0...1) < 0.34 {
                    let dir: CGFloat = dx >= 0 ? 1 : -1
                    let dist = max(60 * sizeScale, abs(dx) - 125 * sizeScale)
                    let walkDur = max(1.2, min(6.5, Double(dist / max(36, walkSpeed))))
                    enterState(.walk(direction: dir, remaining: walkDur, phase: 0))
                    return
                }
            }
        }

        // 0. Autonomous return to desktop floor after spending natural time on an app window
        if onWindow && windowStayElapsed >= windowStayTarget {
            beginJumpDownFromWindow()
            return
        }

        if !isVisitor && sleepAllowed && Double.random(in: 0...1) < sleepProb {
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

        // Dynamic species-specific custom actions declared in `manifest.resolvedCustomActions`
        var scoredActions: [(action: PetPackManifest.CustomActionConfig, weight: Double)] = []
        for action in availableCustomActions() {
            if onWindow && !action.allowOnWindow { continue }
            if phase == .lateNight && !action.allowLateNight { continue }
            if energy < action.minEnergy { continue }
            var aw = (phase == .crepuscular ? (action.activeWeight ?? action.weight) : action.weight)
            guard aw > 0 else { continue }
            if lastAutonomousActivity == .custom(action.id) {
                aw *= 0.30
            } else if lastAutonomousActivity == .slept || lastAutonomousActivity == .patrolled {
                aw *= 1.35
            }
            if isVisitor && action.id == "kpop_dance" {
                aw *= 1.65
            }
            scoredActions.append((action, aw))
        }
        let totalCustomWeight = scoredActions.reduce(0.0) { $0 + $1.weight }

        let totalWeight = wIdle + wPerch + wJumpDown + wJumpUp + totalCustomWeight + wWalk + wRun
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

        for entry in scoredActions {
            if roll < entry.weight {
                if let variant = pickWeightedVariant(for: entry.action) {
                    enterState(makeCustomActionState(for: entry.action, variant: variant))
                    return
                }
            }
            roll -= entry.weight
        }

        if roll < wWalk {
            let dir = preferredDirectionForCurrentSurface()
            enterState(.walk(direction: dir, remaining: TimeInterval.random(in: 5.5...9.5), phase: 0))
            return
        }
        roll -= wWalk

        if roll < wRun {
            let dir = preferredDirectionForCurrentSurface(minRunway: 260 * sizeScale)
            let isDog = currentPack.manifest.species == .dog
            resetZoomiesChoreography(startWithTurbo: isDog)
            enterState(.run(direction: dir, remaining: TimeInterval.random(in: isDog ? 7.5...11.5 : 4.5...7.0), phase: 0, dustTimer: 0.1))
            return
        }

        enterState(.idle(remaining: TimeInterval.random(in: 7.0...14.0)))
    }

    /// Feline corner-nesting instinct: real cats prefer cozy corners over the middle of a room.
    /// Before curling up to sleep on the screen floor/dock, if the pet is in the middle 56% (where app input boxes live),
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
        // In video mode the curled tail is asymmetric — instant 1-frame horizontal mirror flips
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
        case .walk(_, _, let phase, _, _, _, _), .leavingEdge(_, let phase), .arrivingEdge(_, _, let phase, _):
            let frames = SpriteStore.shared.availableFrames(from: PetPose.walkCycle, fallback: .walk1, for: currentPackID)
            return frames[Int(phase * 6.8) % frames.count]
        case .run(_, _, let phase, _):
            let frames = SpriteStore.shared.availableFrames(from: PetPose.runCycle, fallback: .run1, for: currentPackID)
            return frames[Int(phase * 12.0) % frames.count]
        case .turn, .zoomieManeuver:
            return SpriteStore.shared.availableFrames(from: [.walk1], fallback: .idle, for: currentPackID).first ?? .idle
        case .perch(_, let phase):
            let frames = SpriteStore.shared.availableFrames(from: PetPose.perchCycle, fallback: .perch, for: currentPackID)
            return frames[Int(phase * 1.15) % frames.count]
        case .happy, .meow, .petted:
            return .happy
        case .eatTreat:
            return .idle
        case .customAction(_, _, _, _, _, _, let phase, _, let fallbackPose, _, _, _):
            if fallbackPose == .groom {
                let frames = SpriteStore.shared.availableFrames(from: PetPose.groomCycle, fallback: .groom, for: currentPackID)
                return frames[Int(phase * 2.4) % frames.count]
            } else if fallbackPose == .belly {
                let frames = SpriteStore.shared.availableFrames(from: PetPose.bellyCycle, fallback: .belly, for: currentPackID)
                return frames[Int(phase * 2.1) % frames.count]
            }
            return SpriteStore.shared.availableFrames(from: [fallbackPose], fallback: .idle, for: currentPackID).first ?? .idle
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
        case .stepElevation:
            return .idle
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
            if let explicitScale = rc.clipScales[clipName] {
                return CGFloat(explicitScale)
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
        guard !isTornDown else { return }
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
        case .walk(_, _, let phase, _, _, _, _), .leavingEdge(_, let phase), .arrivingEdge(_, _, let phase, _):
            if !usingVideo {
                let glide = sin(phase * 6.8 * .pi / 2.5)
                offsetY = CGFloat(max(0, glide)) * 0.9 * sizeScale
            }
            rot = 0
        case .run(_, _, let phase, _):
            if usingVideo {
                rot = zoomiesLeanSmoothed
            } else {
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
        case .petted, .eatTreat:
            break
        case .customAction(_, _, let hub, _, _, _, _, _, _, _, _, _):
            if !usingVideo {
                let breath = sin(elapsed * (hub == .lying ? 1.8 : 2.4)) * (hub == .lying ? 0.014 : 0.010)
                scaleY += CGFloat(breath)
                if hub == .lying { scaleX += CGFloat(breath * 0.3) }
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
                let defaultFallOffsetY: Double = rc.isFullHeightClip(ClipSlot.land.rawValue) ? -0.055 : 0.0
                offsetY = CGFloat(rc.clipOffsetsY["fall"] ?? defaultFallOffsetY) * spriteH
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
        case .stepElevation(let clipName, let startY, let targetY, _, let sElapsed, let sDur, _):
            let isUp = targetY > startY
            let u = normalizedClipProgress(clipName: clipName, fallbackElapsed: sElapsed, fallbackDuration: sDur)
            if usingVideo {
                let liftStart: CGFloat = isUp ? 0.34 : 0.36
                let landEnd: CGFloat = isUp ? 0.72 : 0.70
                if u > liftStart && u < landEnd {
                    let p = (u - liftStart) / max(0.01, landEnd - liftStart)
                    shadowAlpha = Float(max(0.28, 1.0 - sin(p * .pi) * 0.72))
                }
            } else {
                let dir: CGFloat = facingRight ? 1.0 : -1.0
                if u < 0.22 {
                    let c = sin((u / 0.22) * .pi)
                    scaleX += c * 0.08
                    scaleY -= c * 0.11
                } else if u < 0.78 {
                    let p = (u - 0.22) / 0.56
                    let air = sin(p * .pi)
                    scaleY += air * 0.06
                    scaleX -= air * 0.04
                    rot = dir * (isUp ? 0.14 : -0.11) * sin(p * .pi * 1.15)
                    shadowAlpha = Float(max(0.25, 1.0 - air * 0.75))
                } else {
                    let q = (u - 0.78) / 0.22
                    let sq = sin(q * .pi)
                    scaleX += sq * 0.07
                    scaleY -= sq * 0.09
                }
            }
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
        case .turn, .zoomieManeuver:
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
            case .drag, .fall, .jumpUpTakeoff, .jumpUpAir, .jumpDownTakeoff, .wallClimb, .perch, .transition, .landing, .eatTreat, .petted, .customAction: snapFast = true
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
        case .meow, .petted, .eatTreat, .landing, .transition, .turn, .zoomieManeuver, .jumpUpTakeoff, .jumpDownTakeoff, .stepElevation: videoLoops = false
        case .customAction(_, _, _, let loops, _, _, _, _, _, _, _, _): videoLoops = loops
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
        if isVisitor {
            receiveHostTreat(kind: .tap)
            onVisitorInteraction?(.tap)
            return
        }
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
        if isVisitor {
            receiveHostTreat(kind: .pet)
            onVisitorInteraction?(.pet)
            return
        }
        // Never switch pets on double-click (avoids accidental swaps when poking/playing).
        petDidTap()
        triggerBounce(intensity: 0.14)
        canvasView.spawnHeartParticles(count: 4)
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
        if isVisitor {
            return onVisitorRequestContextMenu?() ?? NSMenu()
        }
        return menuProvider?.buildPetContextMenu() ?? NSMenu()
    }

    private func registerSleepNotifications() {
        let nc = NSWorkspace.shared.notificationCenter
        workspaceObservers.append(
            nc.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main) { [weak self] _ in
                self?.isPausedForSleep = true
            }
        )
        workspaceObservers.append(
            nc.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak self] _ in
                self?.isPausedForSleep = false
                self?.lastTickTime = 0
                self?.tracker.refresh(includeAppWindows: self?.effectiveAllowWindowPerching ?? true)
            }
        )
        defaultCenterObservers.append(
            NotificationCenter.default.addObserver(
                forName: NSApplication.didChangeScreenParametersNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                self?.handleScreenConfigurationChanged()
            }
        )
    }

    private func handleScreenConfigurationChanged() {
        tracker.refresh(includeAppWindows: effectiveAllowWindowPerching)
        let screen = activeScreen
        let b = horizontalMovementBounds(for: attachedSurface)
        let vf = screen.visibleFrame
        let floorY = SurfaceTracker.floorY(for: screen)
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
            } else if footCenter.y > vf.maxY - windowHeight * 0.5 {
                detachAndFall()
            }
            syncPanelPosition()
        }
    }
}
