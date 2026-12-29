import AppKit
import Foundation

/// Orchestrates pure body-language interactions between the resident pet and visiting pet(s)
/// using only single-pet clips (O(N) scalable across all species & custom Pet Packs) —
/// zero chatty text banners, zero heart-confetti spam.
final class SocialChoreographer {
    private enum BeatKind: CaseIterable {
        case chase
        case facePlay
        case sniffCheckin
        case buddyNap
    }

    private weak var resident: PetEngine?
    private weak var activeVisitor: PetEngine?

    private var timer: Timer?
    private var beatGeneration: Int = 0
    private var pendingWork: [DispatchWorkItem] = []
    private var isBeatRunning: Bool = false
    private var lastBeatKind: BeatKind?
    private var nextBeatTime: Date = Date().addingTimeInterval(14)
    private var visitorArrivedAt: Date = Date()
    private var lastJealousyAt: Date = .distantPast

    init(resident: PetEngine?) {
        self.resident = resident
    }

    func updateResident(_ resident: PetEngine?) {
        self.resident = resident
        wirePersonalSpace()
    }

    func attachVisitor(_ visitor: PetEngine) {
        cancelActiveBeat()
        activeVisitor = visitor
        visitorArrivedAt = Date()
        lastBeatKind = nil
        nextBeatTime = Date().addingTimeInterval(TimeInterval.random(in: 14...20))
        wirePersonalSpace()
        ensureTimerRunning()
    }

    func detachVisitor(_ visitor: PetEngine) {
        guard activeVisitor === visitor else { return }
        cancelActiveBeat()
        activeVisitor = nil
        wirePersonalSpace()
        stopTimer()
    }

    func stopAll() {
        cancelActiveBeat()
        activeVisitor = nil
        resident?.personalSpaceAvoidXProvider = nil
        stopTimer()
    }

    // MARK: - 1. Arrival Greeting (Mutual Approach + Nose-to-Nose Sniff)

    func handleVisitorArrived(_ visitor: PetEngine) {
        guard let resident, activeVisitor === visitor else { return }
        guard resident.isOnDesktopFloor || resident.isSleepingOnFloor else { return }
        guard visitor.isOnDesktopFloor else { return }

        cancelActiveBeat()
        isBeatRunning = true
        let gen = beatGeneration
        visitorArrivedAt = Date()

        // Wake resident gently if napping (pure body language — no banner, no heart spam)
        resident.wakeSilentlyForSocial(facingX: visitor.currentFootCenter.x)

        let scale = min(resident.currentSizeScale, visitor.currentSizeScale)
        let spacing: CGFloat = 118 * scale
        let (leftTarget, rightTarget, residentOnLeft) = computeMeetingPositions(
            resident: resident,
            visitor: visitor,
            spacing: spacing
        )

        let resTargetX = residentOnLeft ? leftTarget : rightTarget
        let visTargetX = residentOnLeft ? rightTarget : leftTarget
        let midX = (resTargetX + visTargetX) * 0.5

        var arrivedCount = 0
        var greetingFired = false

        let fireGreeting: () -> Void = { [weak self, weak resident, weak visitor] in
            guard let self, self.beatGeneration == gen, !greetingFired else { return }
            guard let resident, let visitor else { return }
            greetingFired = true

            // Stagger by 0.18s so the two pets feel organically reactive rather than robotic twins
            let resClips = self.sniffClipPreference(for: resident)
            let visClips = self.sniffClipPreference(for: visitor)
            resident.performSocialClip(resClips, faceX: visitor.currentFootCenter.x, holdIdleAfter: 4.5)

            self.scheduleAfter(0.18, gen: gen) {
                visitor.performSocialClip(visClips, faceX: resident.currentFootCenter.x, holdIdleAfter: 4.5)
            }
            self.scheduleAfter(5.2, gen: gen) {
                self.finishBeat(nextCooldown: TimeInterval.random(in: 12...19))
            }
        }

        let onOneArrived: () -> Void = { [weak self] in
            guard let self, self.beatGeneration == gen else { return }
            arrivedCount += 1
            if arrivedCount >= 2 {
                fireGreeting()
            }
        }

        resident.walkToMeet(targetX: resTargetX, faceX: midX, onArrived: onOneArrived)
        visitor.walkToMeet(targetX: visTargetX, faceX: midX, onArrived: onOneArrived)

        // Safety fallback if one pet takes longer to finish a bridge
        scheduleAfter(4.6, gen: gen) {
            fireGreeting()
        }
    }

    // MARK: - 2. Silent Jealousy / Curiosity when Human Pets or Feeds One Pet

    func handleHumanInteracted(with target: PetEngine) {
        guard let resident, let visitor = activeVisitor else { return }
        let observer: PetEngine = (target === resident) ? visitor : resident
        guard observer.isAvailableForSocialPlay, target.isOnDesktopFloor else { return }
        guard Date().timeIntervalSince(lastJealousyAt) >= 8.0 else { return }
        guard observer.currentDisplayID == target.currentDisplayID else { return }

        lastJealousyAt = Date()
        cancelActiveBeat()
        isBeatRunning = true
        let gen = beatGeneration

        let scale = observer.currentSizeScale
        let gap: CGFloat = 136 * scale
        let tx = target.currentFootCenter.x
        let standLeft = observer.currentFootCenter.x <= tx
        let bounds = observer.currentFloorHorizontalBounds
        var destX = standLeft ? (tx - gap) : (tx + gap)
        if destX < bounds.minX + 10 { destX = min(bounds.maxX - 10, tx + gap) }
        if destX > bounds.maxX - 10 { destX = max(bounds.minX + 10, tx - gap) }

        let performAppeal: () -> Void = { [weak self, weak observer, weak target] in
            guard let self, self.beatGeneration == gen, let observer, let target else { return }
            let clips = self.jealousyClipPreference(for: observer)
            observer.performSocialClip(clips, faceX: target.currentFootCenter.x, holdIdleAfter: 4.0)
            self.scheduleAfter(5.5, gen: gen) {
                self.finishBeat(nextCooldown: TimeInterval.random(in: 12...18))
            }
        }

        if abs(observer.currentFootCenter.x - destX) <= 36 * scale {
            observer.faceToward(x: tx)
            scheduleAfter(0.25, gen: gen) { performAppeal() }
        } else {
            observer.walkToMeet(targetX: destX, faceX: tx) { [weak self] in
                guard let self, self.beatGeneration == gen else { return }
                performAppeal()
            }
            scheduleAfter(5.0, gen: gen) { [weak self] in
                guard let self, self.beatGeneration == gen else { return }
                self.finishBeat(nextCooldown: TimeInterval.random(in: 10...15))
            }
        }
    }

    // MARK: - 3. Silent Farewell Before Visitor Walks Off Edge

    /// Attempts a brief pure body-language parting gesture before the visitor departs.
    /// Returns `true` when choreography took ownership and will invoke `onReadyToWalkOut`.
    func beginFarewell(for visitor: PetEngine, onReadyToWalkOut: @escaping () -> Void) -> Bool {
        guard let resident, activeVisitor === visitor else { return false }
        guard resident.isOnDesktopFloor, visitor.isOnDesktopFloor else { return false }
        guard resident.currentDisplayID == visitor.currentDisplayID else { return false }

        let dx = abs(resident.currentFootCenter.x - visitor.currentFootCenter.x)
        guard dx <= 560 * visitor.currentSizeScale else { return false }

        cancelActiveBeat()
        isBeatRunning = true
        let gen = beatGeneration

        // Both pause and face each other; visitor offers a brief paw wave / sniff gesture,
        // while resident stays watching toward the visitor's exit path.
        visitor.faceToward(x: resident.currentFootCenter.x)
        resident.faceToward(x: visitor.currentFootCenter.x)

        let visFarewell = farewellClipPreference(for: visitor)
        visitor.performSocialClip(visFarewell, faceX: resident.currentFootCenter.x, holdIdleAfter: 1.0)
        scheduleAfter(0.28, gen: gen) { [weak resident, weak visitor] in
            guard let resident, let visitor else { return }
            let resFarewell = self.farewellClipPreference(for: resident)
            resident.performSocialClip(resFarewell, faceX: visitor.currentFootCenter.x, holdIdleAfter: 5.0)
        }

        // Keep parting snappy (2.2s) so the visitor walks out smoothly right after gesturing
        scheduleAfter(2.2, gen: gen) { [weak self, weak resident, weak visitor] in
            guard let self, self.beatGeneration == gen else { return }
            if let resident, let visitor {
                let exitX: CGFloat = visitor.preferredVisitExitRight()
                    ? resident.currentFloorHorizontalBounds.maxX
                    : resident.currentFloorHorizontalBounds.minX
                resident.faceToward(x: exitX)
            }
            self.isBeatRunning = false
            onReadyToWalkOut()
        }
        return true
    }

    // MARK: - 4. On-Demand & Organic Social Beats

    func triggerSocialBeatNow() {
        guard let resident, let visitor = activeVisitor else { return }
        guard resident.isAvailableForSocialPlay, visitor.isAvailableForSocialPlay else { return }
        guard resident.currentDisplayID == visitor.currentDisplayID else { return }

        cancelActiveBeat()
        let kind = pickNextBeatKind(allowNap: false)
        startBeat(kind, resident: resident, visitor: visitor)
    }

    private func ensureTimerRunning() {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            self?.tick()
        }
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
    }

    private func tick() {
        guard !isBeatRunning, Date() >= nextBeatTime else { return }
        guard let resident, let visitor = activeVisitor else { return }
        guard resident.isAvailableForSocialPlay, visitor.isAvailableForSocialPlay else { return }
        guard resident.currentDisplayID == visitor.currentDisplayID else { return }

        let stayedLongEnoughForNap = Date().timeIntervalSince(visitorArrivedAt) >= 26.0
        let kind = pickNextBeatKind(allowNap: stayedLongEnoughForNap)
        startBeat(kind, resident: resident, visitor: visitor)
    }

    private func pickNextBeatKind(allowNap: Bool) -> BeatKind {
        var candidates: [BeatKind] = [.chase, .facePlay, .sniffCheckin]
        if allowNap { candidates.append(.buddyNap) }
        let filtered = candidates.filter { $0 != lastBeatKind }
        return (filtered.isEmpty ? candidates : filtered).randomElement() ?? .facePlay
    }

    private func startBeat(_ kind: BeatKind, resident: PetEngine, visitor: PetEngine) {
        lastBeatKind = kind
        isBeatRunning = true
        let gen = beatGeneration

        switch kind {
        case .chase:
            runChaseBeat(resident: resident, visitor: visitor, gen: gen)
        case .facePlay:
            runFacePlayBeat(resident: resident, visitor: visitor, gen: gen)
        case .sniffCheckin:
            runSniffCheckinBeat(resident: resident, visitor: visitor, gen: gen)
        case .buddyNap:
            runBuddyNapBeat(resident: resident, visitor: visitor, gen: gen)
        }
    }

    /// Scene A: Play-bow invite -> sprint burst -> partner gives chase 0.35s later!
    private func runChaseBeat(resident: PetEngine, visitor: PetEngine, gen: Int) {
        // Prefer a dog as chase initiator when pairing cat + dog (dogs naturally initiate zoomie chases!)
        let initiator: PetEngine
        let chaser: PetEngine
        if resident.currentSpecies == .dog && visitor.currentSpecies != .dog {
            initiator = resident; chaser = visitor
        } else if visitor.currentSpecies == .dog && resident.currentSpecies != .dog {
            initiator = visitor; chaser = resident
        } else {
            let swap = Bool.random()
            initiator = swap ? resident : visitor
            chaser = swap ? visitor : resident
        }

        let bounds = initiator.currentFloorHorizontalBounds
        let spaceRight = bounds.maxX - initiator.currentFootCenter.x
        let spaceLeft = initiator.currentFootCenter.x - bounds.minX
        let dir: CGFloat = spaceRight >= spaceLeft ? 1.0 : -1.0

        // Brief play-bow or alert glance toward partner before bolting
        initiator.faceToward(x: chaser.currentFootCenter.x)
        chaser.faceToward(x: initiator.currentFootCenter.x)
        let hasPlayBow = initiator.hasClip(named: "play_bow")
        if hasPlayBow {
            initiator.performSocialClip(["play_bow"], faceX: chaser.currentFootCenter.x, holdIdleAfter: 1.0)
        }

        let boltDelay: TimeInterval = hasPlayBow ? 1.45 : 0.45
        let chaseDur = TimeInterval.random(in: 4.0...5.6)

        scheduleAfter(boltDelay, gen: gen) { [weak initiator] in
            initiator?.launchSocialChase(direction: dir, duration: chaseDur)
        }
        scheduleAfter(boltDelay + 0.36, gen: gen) { [weak chaser] in
            chaser?.launchSocialChase(direction: dir, duration: chaseDur + 0.2)
        }
        scheduleAfter(boltDelay + chaseDur + 2.4, gen: gen) { [weak self] in
            self?.finishBeat(nextCooldown: TimeInterval.random(in: 14...22))
        }
    }

    /// Scene B: Meet face-to-face for paw boops, dog play-bows, Songshu army-crawl, or cat aloof grooming!
    private func runFacePlayBeat(resident: PetEngine, visitor: PetEngine, gen: Int) {
        let scale = min(resident.currentSizeScale, visitor.currentSizeScale)
        let spacing: CGFloat = 122 * scale
        let (leftTarget, rightTarget, residentOnLeft) = computeMeetingPositions(
            resident: resident,
            visitor: visitor,
            spacing: spacing
        )
        let resX = residentOnLeft ? leftTarget : rightTarget
        let visX = residentOnLeft ? rightTarget : leftTarget
        let midX = (resX + visX) * 0.5

        var arrived = 0
        var started = false
        let firePlay: () -> Void = { [weak self, weak resident, weak visitor] in
            guard let self, self.beatGeneration == gen, !started else { return }
            guard let resident, let visitor else { return }
            started = true

            let first = Bool.random() ? resident : visitor
            let second = (first === resident) ? visitor : resident

            let firstClips = self.playActionPreference(actor: first, partner: second)
            let secondClips = self.playResponsePreference(actor: second, partner: first)

            first.performSocialClip(firstClips, faceX: second.currentFootCenter.x, holdIdleAfter: 4.5)
            self.scheduleAfter(0.45, gen: gen) {
                second.performSocialClip(secondClips, faceX: first.currentFootCenter.x, holdIdleAfter: 4.5)
            }
            self.scheduleAfter(6.5, gen: gen) {
                self.finishBeat(nextCooldown: TimeInterval.random(in: 14...22))
            }
        }

        let onArrived: () -> Void = { [weak self] in
            guard let self, self.beatGeneration == gen else { return }
            arrived += 1
            if arrived >= 2 { firePlay() }
        }
        resident.walkToMeet(targetX: resX, faceX: midX, onArrived: onArrived)
        visitor.walkToMeet(targetX: visX, faceX: midX, onArrived: onArrived)
        scheduleAfter(4.8, gen: gen) { firePlay() }
    }

    /// Scene C: Gentle mid-visit nose-to-nose sniff check-in.
    private func runSniffCheckinBeat(resident: PetEngine, visitor: PetEngine, gen: Int) {
        let scale = min(resident.currentSizeScale, visitor.currentSizeScale)
        let spacing: CGFloat = 114 * scale
        let (leftTarget, rightTarget, residentOnLeft) = computeMeetingPositions(
            resident: resident,
            visitor: visitor,
            spacing: spacing
        )
        let resX = residentOnLeft ? leftTarget : rightTarget
        let visX = residentOnLeft ? rightTarget : leftTarget
        let midX = (resX + visX) * 0.5

        var arrived = 0
        var started = false
        let fireSniff: () -> Void = { [weak self, weak resident, weak visitor] in
            guard let self, self.beatGeneration == gen, !started else { return }
            guard let resident, let visitor else { return }
            started = true

            resident.performSocialClip(self.sniffClipPreference(for: resident), faceX: visitor.currentFootCenter.x, holdIdleAfter: 4.0)
            self.scheduleAfter(0.20, gen: gen) {
                visitor.performSocialClip(self.sniffClipPreference(for: visitor), faceX: resident.currentFootCenter.x, holdIdleAfter: 4.0)
            }
            self.scheduleAfter(5.2, gen: gen) {
                self.finishBeat(nextCooldown: TimeInterval.random(in: 14...22))
            }
        }

        let onArrived: () -> Void = { [weak self] in
            guard let self, self.beatGeneration == gen else { return }
            arrived += 1
            if arrived >= 2 { fireSniff() }
        }
        resident.walkToMeet(targetX: resX, faceX: midX, onArrived: onArrived)
        visitor.walkToMeet(targetX: visX, faceX: midX, onArrived: onArrived)
        scheduleAfter(4.6, gen: gen) { fireSniff() }
    }

    /// Scene D: Side-by-side buddy nap!
    private func runBuddyNapBeat(resident: PetEngine, visitor: PetEngine, gen: Int) {
        let scale = min(resident.currentSizeScale, visitor.currentSizeScale)
        let spacing: CGFloat = 128 * scale
        let (leftTarget, rightTarget, residentOnLeft) = computeMeetingPositions(
            resident: resident,
            visitor: visitor,
            spacing: spacing
        )
        let resX = residentOnLeft ? leftTarget : rightTarget
        let visX = residentOnLeft ? rightTarget : leftTarget
        let midX = (resX + visX) * 0.5

        var arrived = 0
        var started = false
        let napDur = TimeInterval.random(in: 13...19)
        let fireNap: () -> Void = { [weak self, weak resident, weak visitor] in
            guard let self, self.beatGeneration == gen, !started else { return }
            guard let resident, let visitor else { return }
            started = true

            resident.startSocialNap(duration: napDur, faceX: visitor.currentFootCenter.x)
            self.scheduleAfter(0.35, gen: gen) {
                visitor.startSocialNap(duration: napDur - 0.3, faceX: resident.currentFootCenter.x)
            }
            self.scheduleAfter(napDur + 2.6, gen: gen) {
                self.finishBeat(nextCooldown: TimeInterval.random(in: 12...18))
            }
        }

        let onArrived: () -> Void = { [weak self] in
            guard let self, self.beatGeneration == gen else { return }
            arrived += 1
            if arrived >= 2 { fireNap() }
        }
        resident.walkToMeet(targetX: resX, faceX: midX, onArrived: onArrived)
        visitor.walkToMeet(targetX: visX, faceX: midX, onArrived: onArrived)
        scheduleAfter(5.0, gen: gen) { fireNap() }
    }

    // MARK: - Species-Aware Pure Body-Language Clip Selectors (O(N))

    private func sniffClipPreference(for engine: PetEngine) -> [String] {
        switch engine.currentSpecies {
        case .cat:
            return ["sniff_greet", "paw_boop", "petted"]
        case .dog:
            return ["sniff_greet", "pant_wag", "play_bow"]
        }
    }

    private func playActionPreference(actor: PetEngine, partner: PetEngine) -> [String] {
        // Signature playful body language first (e.g. Songshu's army_crawl or dog play_bow / paw_boop)
        if actor.hasClip(named: "army_crawl") && Double.random(in: 0...1) < 0.45 {
            return ["army_crawl", "paw_boop", "play_bow"]
        }
        switch actor.currentSpecies {
        case .cat:
            return ["paw_boop", "sniff_greet", "belly", "groom"]
        case .dog:
            if partner.currentSpecies == .cat {
                return ["play_bow", "paw_boop", "sniff_greet", "pant_wag"]
            }
            return Bool.random()
                ? ["paw_boop", "play_bow", "shake_paw", "pant_wag"]
                : ["play_bow", "paw_boop", "howl", "pant_wag"]
        }
    }

    private func playResponsePreference(actor: PetEngine, partner: PetEngine) -> [String] {
        if actor.currentSpecies == .cat && partner.currentSpecies == .dog {
            // Classic cat-meets-enthusiastic-dog contrast: either a curious paw swipe OR aloof grooming!
            return Double.random(in: 0...1) < 0.58
                ? ["paw_boop", "sniff_greet", "groom"]
                : ["groom", "paw_boop", "belly"]
        }
        if actor.hasClip(named: "army_crawl") && Double.random(in: 0...1) < 0.42 {
            return ["army_crawl", "paw_boop", "shake_paw"]
        }
        switch actor.currentSpecies {
        case .cat:
            return ["paw_boop", "sniff_greet", "belly", "groom"]
        case .dog:
            return ["paw_boop", "shake_paw", "pant_wag", "play_bow"]
        }
    }

    private func jealousyClipPreference(for engine: PetEngine) -> [String] {
        if engine.hasClip(named: "army_crawl") {
            return ["army_crawl", "shake_paw", "play_bow"]
        }
        switch engine.currentSpecies {
        case .cat:
            return ["belly", "paw_boop", "groom", "petted"]
        case .dog:
            return ["shake_paw", "paw_boop", "play_bow", "pant_wag"]
        }
    }

    private func farewellClipPreference(for engine: PetEngine) -> [String] {
        switch engine.currentSpecies {
        case .cat:
            return ["paw_boop", "sniff_greet"]
        case .dog:
            return ["paw_boop", "sniff_greet", "shake_paw"]
        }
    }

    // MARK: - Helpers

    private func computeMeetingPositions(
        resident: PetEngine,
        visitor: PetEngine,
        spacing: CGFloat
    ) -> (leftX: CGFloat, rightX: CGFloat, residentOnLeft: Bool) {
        let bounds = resident.currentFloorHorizontalBounds
        let half = spacing * 0.5
        let minMid = bounds.minX + half + 16
        let maxMid = bounds.maxX - half - 16
        let rawMid = (resident.currentFootCenter.x + visitor.currentFootCenter.x) * 0.5
        let mid = min(max(rawMid, minMid), maxMid)
        let residentOnLeft = resident.currentFootCenter.x <= visitor.currentFootCenter.x
        return (mid - half, mid + half, residentOnLeft)
    }

    private func wirePersonalSpace() {
        resident?.personalSpaceAvoidXProvider = { [weak self] in
            guard let self, !self.isBeatRunning, let v = self.activeVisitor, v.isOnDesktopFloor else { return [] }
            return [v.currentFootCenter.x]
        }
        activeVisitor?.personalSpaceAvoidXProvider = { [weak self] in
            guard let self, !self.isBeatRunning, let r = self.resident, r.isOnDesktopFloor else { return [] }
            return [r.currentFootCenter.x]
        }
    }

    private func cancelActiveBeat() {
        beatGeneration &+= 1
        for item in pendingWork { item.cancel() }
        pendingWork.removeAll()
        isBeatRunning = false
        resident?.clearSocialWalkTarget()
        activeVisitor?.clearSocialWalkTarget()
    }

    private func finishBeat(nextCooldown: TimeInterval) {
        isBeatRunning = false
        nextBeatTime = Date().addingTimeInterval(nextCooldown)
    }

    private func scheduleAfter(_ delay: TimeInterval, gen: Int, block: @escaping () -> Void) {
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.beatGeneration == gen else { return }
            block()
        }
        pendingWork.append(item)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }
}
