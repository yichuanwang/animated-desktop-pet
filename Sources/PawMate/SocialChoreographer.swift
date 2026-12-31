import AppKit
import Foundation

/// Orchestrates ethologically authentic, pure body-language interactions between the resident pet
/// and visiting pet(s) using only single-pet clips (O(N) scalable across all species & custom Pet Packs) —
/// zero chatty text banners, zero heart-confetti spam, and ZERO human-only cues (like `shake_paw`) between pets.
///
/// Ethology-grounded interaction rules:
/// - **Dog ↔ Dog** (e.g. Bagel ↔ Songshu):
///   - Greeting: calming curved side-sniff (`circle_sniff` / `sniff_greet`) -> authentic canine `play_bow` invite
///   - Play: `play_bow` / small-dog submissive `army_crawl` -> high-energy role-reversing tag chase -> `pant_wag` cooldown
///   - Rest: side-by-side buddy nap with exact non-overlapping silhouette spacing
/// - **Dog ↔ Cat** (e.g. Bagel/Songshu ↔ Zhumi):
///   - Greeting: eager dog `sniff_greet` / `circle_sniff` met by cautious feline assessment (`cautious_watch` / nose `sniff_greet`)
///   - Play: comedic species contrast — enthusiastic dog `play_bow` / `pant_wag` vs cat's cautious bap (`paw_boop`),
///     aloof displacement grooming (`groom`), or warm cheek scent-marking (`head_bunt`) once warmed up!
/// - **Human-directed jealousy only**: `shake_paw` is strictly reserved for appealing to the human when the human
///   pets or feeds the other pet, never performed toward another animal.
/// - **Exact silhouette-edge spacing & 1.0x natural pacing**: Zero body overlap in face-to-face scenes (natural overlap
///   allowed only during active tag chases), zero mid-clip hard cuts, and 1:1 Root-Motion chases.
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
    private var nextBeatTime: Date = Date().addingTimeInterval(8)
    private var visitorArrivedAt: Date = Date()
    private var lastJealousyAt: Date = .distantPast

    private var isWarmedUp: Bool {
        Date().timeIntervalSince(visitorArrivedAt) >= 35.0
    }

    init(resident: PetEngine?) {
        self.resident = resident
    }

    func updateResident(_ resident: PetEngine?) {
        self.resident = resident
        wireCompanionHooks()
    }

    func attachVisitor(_ visitor: PetEngine) {
        cancelActiveBeat()
        activeVisitor = visitor
        visitorArrivedAt = Date()
        lastBeatKind = nil
        nextBeatTime = Date().addingTimeInterval(TimeInterval.random(in: 7.5...11.0))
        wireCompanionHooks()
        ensureTimerRunning()
    }

    func detachVisitor(_ visitor: PetEngine) {
        guard activeVisitor === visitor else { return }
        cancelActiveBeat()
        activeVisitor = nil
        wireCompanionHooks()
        stopTimer()
    }

    func stopAll() {
        cancelActiveBeat()
        activeVisitor = nil
        clearHooks(on: resident)
        stopTimer()
    }

    // MARK: - 1. Arrival Greeting (Species-Authentic First Meeting)

    func handleVisitorArrived(_ visitor: PetEngine) {
        guard let resident, activeVisitor === visitor else {
            NSLog("[PawMate][Social] handleVisitorArrived skipped: resident/visitor mismatch")
            return
        }
        guard resident.isReadyForForcedSocialBeat, visitor.isOnDesktopFloor else {
            NSLog("[PawMate][Social] handleVisitorArrived skipped: residentReady=\(resident.isReadyForForcedSocialBeat) visitorOnFloor=\(visitor.isOnDesktopFloor)")
            return
        }
        NSLog("[PawMate][Social] handleVisitorArrived START: resident=\(resident.currentPackID)@\(Int(resident.currentFootCenter.x)) visitor=\(visitor.currentPackID)@\(Int(visitor.currentFootCenter.x))")

        cancelActiveBeat()
        isBeatRunning = true
        let gen = beatGeneration
        visitorArrivedAt = Date()

        // Wake resident gently if napping (pure body language — no banner, no heart spam)
        resident.wakeSilentlyForSocial(facingX: visitor.currentFootCenter.x)

        let resClip1 = resident.resolveFirstAvailableClip(arrivalGreetingPreference(actor: resident, partner: visitor)) ?? ClipSlot.idle.rawValue
        let visClip1 = visitor.resolveFirstAvailableClip(arrivalGreetingPreference(actor: visitor, partner: resident)) ?? ClipSlot.idle.rawValue
        let dogDogButtSniff = (resident.currentSpecies == .dog && visitor.currentSpecies == .dog
                               && resident.hasClip(named: "circle_sniff") && visitor.hasClip(named: "circle_sniff"))

        // Size strictly to Round 1's actual clips so noses genuinely meet (NEVER padded by Round 2's wide reaches!):
        // - Nose-to-nose `sniff_greet` uses `-14pt` so outstretched noses kiss cleanly with zero chest overlap
        // - Dog-Cat cautious meeting gives `4pt` comfortable feline buffer
        let firstClearance: CGFloat
        if resClip1 == "sniff_greet" && visClip1 == "sniff_greet" {
            firstClearance = -14.0
        } else if resident.currentSpecies != visitor.currentSpecies {
            firstClearance = 4.0
        } else {
            firstClearance = -10.0
        }
        let spacing = meetingSpacing(
            resident: resident,
            residentClips: [resClip1],
            visitor: visitor,
            visitorClips: [visClip1],
            clearance: firstClearance
        )

        convergeToMeet(
            resident: resident,
            visitor: visitor,
            spacing: spacing,
            preferRunWhenFar: true,
            gen: gen
        ) { [weak self, weak resident, weak visitor] in
            guard let self, self.beatGeneration == gen, let resident, let visitor else { return }

            // Round 1: Synchronized nose-to-nose greeting (`0.04s` micro-stagger so noses genuinely touch in frame!)
            let dR1 = resident.performSocialClip([resClip1], faceX: visitor.currentFootCenter.x, holdIdleAfter: 3.0)
            let dV1Est = self.estimatedSocialClipDuration(clip: visClip1, on: visitor, loopDuration: 4.4)
            self.scheduleAfter(0.04, gen: gen) {
                visitor.performSocialClip([visClip1], faceX: resident.currentFootCenter.x, holdIdleAfter: 3.0)
            }

            // Round 2:
            // - Dog ↔ Dog: Excited canine `play_bow` / `pant_wag` welcome (anchored cleanly in place — ZERO sliding!)
            // - Dog ↔ Cat / Cat ↔ Cat: Authentic species-contrast follow-up!
            let trimLead: TimeInterval = dogDogButtSniff ? 0.24 : 0.12
            let round2Start = max(0.8, max(dR1, dV1Est + 0.04) - trimLead)
            self.scheduleAfter(round2Start, gen: gen) { [weak self, weak resident, weak visitor] in
                guard let self, self.beatGeneration == gen, let resident, let visitor else { return }
                let bothCanKpop = resident.hasClip(named: "kpop_dance") && visitor.hasClip(named: "kpop_dance")
                var visClip2: String
                var resClip2: String
                if bothCanKpop && Double.random(in: 0...1) < 0.24 {
                    // Synchronized dual-pet K-pop idol welcome stage!
                    visClip2 = "kpop_dance"
                    resClip2 = "kpop_dance"
                } else {
                    visClip2 = visitor.resolveFirstAvailableClip(self.arrivalFollowUpPreference(actor: visitor, partner: resident)) ?? ClipSlot.idle.rawValue
                    resClip2 = resident.resolveFirstAvailableClip(self.arrivalFollowUpPreference(actor: resident, partner: visitor)) ?? ClipSlot.idle.rawValue
                }
                var visLoopDur: TimeInterval = 4.4
                var resLoopDur: TimeInterval = 4.4
                if visClip2 == "kpop_dance" && resClip2 != "kpop_dance" && resident.currentSpecies == .dog && resident.hasClip(named: "pant_wag") {
                    resClip2 = "pant_wag"
                    let kDur = self.estimatedSocialClipDuration(clip: visClip2, on: visitor, loopDuration: 4.4)
                    resLoopDur = max(4.4, kDur - 0.35)
                } else if resClip2 == "kpop_dance" && visClip2 != "kpop_dance" && visitor.currentSpecies == .dog && visitor.hasClip(named: "pant_wag") {
                    visClip2 = "pant_wag"
                    let kDur = self.estimatedSocialClipDuration(clip: resClip2, on: resident, loopDuration: 4.4)
                    visLoopDur = max(4.4, kDur + 0.10)
                }
                let syncStagger: TimeInterval = (visClip2 == "kpop_dance" && resClip2 == "kpop_dance") ? 0.06 : 0.24
                let dV2 = visitor.performSocialClip([visClip2], faceX: resident.currentFootCenter.x, holdIdleAfter: 3.5, loopDuration: visLoopDur)
                let dR2Est = self.estimatedSocialClipDuration(clip: resClip2, on: resident, loopDuration: resLoopDur)
                self.scheduleAfter(syncStagger, gen: gen) {
                    resident.performSocialClip([resClip2], faceX: visitor.currentFootCenter.x, holdIdleAfter: 3.5, loopDuration: resLoopDur)
                }
                let doneAfter = max(dV2, dR2Est + syncStagger) + 0.35
                self.scheduleAfter(doneAfter, gen: gen) {
                    self.finishBeat(nextCooldown: TimeInterval.random(in: 6.5...10.0))
                }
            }
        }
    }

    // MARK: - 2. Silent Jealousy / Appeal to the Human when Human Pets or Feeds One Pet

    func handleHumanInteracted(with target: PetEngine) {
        guard let resident, let visitor = activeVisitor else { return }
        let observer: PetEngine = (target === resident) ? visitor : resident
        guard observer.isAvailableForSocialPlay, target.isOnDesktopFloor else { return }
        guard Date().timeIntervalSince(lastJealousyAt) >= 7.0 else { return }
        guard observer.currentDisplayID == target.currentDisplayID else { return }

        lastJealousyAt = Date()
        cancelActiveBeat()
        isBeatRunning = true
        let gen = beatGeneration

        let scale = min(observer.currentSizeScale, target.currentSizeScale)
        let clips = humanAppealJealousyPreference(for: observer)
        let obsClip = observer.resolveFirstAvailableClip(clips) ?? ClipSlot.idle.rawValue
        let crawlRunway: CGFloat = (obsClip == "army_crawl") ? (115 * scale) : 0
        let gap = target.currentSilhouetteHalfWidthPoints
            + observer.forwardReachPoints(forClip: obsClip)
            + 14 * scale
            + crawlRunway

        let tx = target.currentFootCenter.x
        let standLeft = observer.currentFootCenter.x <= tx
        let bounds = observer.currentFloorHorizontalBounds
        var destX = standLeft ? (tx - gap) : (tx + gap)
        if destX < bounds.minX + 10 { destX = min(bounds.maxX - 10, tx + gap) }
        if destX > bounds.maxX - 10 { destX = max(bounds.minX + 10, tx - gap) }

        var fired = false
        let performAppeal: () -> Void = { [weak self, weak observer, weak target] in
            guard let self, self.beatGeneration == gen, !fired, let observer, let target else { return }
            fired = true
            let dur = observer.performSocialClip([obsClip], faceX: target.currentFootCenter.x, holdIdleAfter: 3.5, loopDuration: 4.0)
            self.scheduleAfter(max(3.5, dur + 0.4), gen: gen) {
                self.finishBeat(nextCooldown: TimeInterval.random(in: 6.5...10.5))
            }
        }

        let dist = abs(observer.currentFootCenter.x - destX)
        if dist < max(24 * scale, observer.minWalkMoveDistancePoints * 0.85) {
            observer.faceToward(x: tx)
            scheduleAfter(0.18, gen: gen) { performAppeal() }
        } else {
            observer.walkToMeet(targetX: destX, faceX: tx, preferRun: true) {
                performAppeal()
            }
            let entryDur = observer.estimatedLocomotionEntryDuration(to: ClipSlot.walk.rawValue)
            let brakeDur = ClipStore.shared.duration(named: "walk_to_idle", packID: observer.currentPackID) ?? 3.5
            let timeout = max(12.0, entryDur + brakeDur + Double(dist / 70.0) + 4.0)
            scheduleAfter(timeout, gen: gen) { [weak self, weak observer, weak target] in
                guard let self, self.beatGeneration == gen, !fired else { return }
                if let observer, let target,
                   abs(observer.currentFootCenter.x - target.currentFootCenter.x) <= (gap + 160 * scale) {
                    performAppeal()
                } else {
                    self.finishBeat(nextCooldown: TimeInterval.random(in: 6.0...9.0))
                }
            }
        }
    }

    // MARK: - 3. Natural Farewell (Brief Parting Sniff / Head-Bunt or Glance, Never Human Waving)

    func beginFarewell(for visitor: PetEngine, onReadyToWalkOut: @escaping () -> Void) -> Bool {
        guard let resident, activeVisitor === visitor else { return false }
        guard resident.isOnDesktopFloor, visitor.isOnDesktopFloor else { return false }
        guard resident.currentDisplayID == visitor.currentDisplayID else { return false }

        let dx = abs(resident.currentFootCenter.x - visitor.currentFootCenter.x)
        let visClip = visitor.resolveFirstAvailableClip(farewellClipPreference(for: visitor, partner: resident)) ?? ClipSlot.idle.rawValue
        let resClip = resident.resolveFirstAvailableClip(farewellClipPreference(for: resident, partner: visitor)) ?? ClipSlot.idle.rawValue
        let minNoOverlap = meetingSpacing(
            resident: resident,
            residentClips: [resClip],
            visitor: visitor,
            visitorClips: [visClip],
            clearance: 0.0
        )
        // If pets are far apart, don't force artificial long-distance waving — just glance and walk out cleanly!
        guard dx >= minNoOverlap * 0.88 && dx <= 460 * visitor.currentSizeScale else { return false }

        cancelActiveBeat()
        isBeatRunning = true
        let gen = beatGeneration

        visitor.faceToward(x: resident.currentFootCenter.x)
        resident.faceToward(x: visitor.currentFootCenter.x)

        let visDur = visitor.performSocialClip([visClip], faceX: resident.currentFootCenter.x, holdIdleAfter: 0.8)
        scheduleAfter(0.24, gen: gen) { [weak resident, weak visitor] in
            guard let resident, let visitor else { return }
            resident.performSocialClip([resClip], faceX: visitor.currentFootCenter.x, holdIdleAfter: 4.5)
        }

        scheduleAfter(max(2.4, visDur + 0.1), gen: gen) { [weak self, weak resident, weak visitor] in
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
        guard let resident, let visitor = activeVisitor else {
            NSLog("[PawMate][Social] triggerSocialBeatNow skipped: missing resident or visitor")
            return
        }
        guard resident.isReadyForForcedSocialBeat, visitor.isReadyForForcedSocialBeat else {
            NSLog("[PawMate][Social] triggerSocialBeatNow skipped: residentReady=\(resident.isReadyForForcedSocialBeat) visitorReady=\(visitor.isReadyForForcedSocialBeat)")
            return
        }
        guard resident.currentDisplayID == visitor.currentDisplayID else { return }

        cancelActiveBeat()
        resident.wakeSilentlyForSocial(facingX: visitor.currentFootCenter.x)
        visitor.wakeSilentlyForSocial(facingX: resident.currentFootCenter.x)
        // Prioritize unmistakable face-to-face greeting / call-and-response beats on explicit user trigger!
        let preferredOrder: [BeatKind] = [.sniffCheckin, .facePlay, .chase]
        let nextIdx: Int = {
            guard let last = lastBeatKind, let idx = preferredOrder.firstIndex(of: last) else { return 0 }
            return (idx + 1) % preferredOrder.count
        }()
        let kind = preferredOrder[nextIdx]
        NSLog("[PawMate][Social] triggerSocialBeatNow -> \(kind) (res=\(resident.currentPackID)@\(Int(resident.currentFootCenter.x)), vis=\(visitor.currentPackID)@\(Int(visitor.currentFootCenter.x)))")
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
        guard resident.currentDisplayID == visitor.currentDisplayID else { return }

        if resident.isSleepingOnFloor && visitor.isAvailableForSocialPlay {
            runJoinSleepingBuddy(sleeper: resident, joiner: visitor)
            return
        }
        if visitor.isSleepingOnFloor && resident.isAvailableForSocialPlay {
            runJoinSleepingBuddy(sleeper: visitor, joiner: resident)
            return
        }

        guard resident.isAvailableForSocialPlay, visitor.isAvailableForSocialPlay else { return }

        let stayedLongEnoughForNap = Date().timeIntervalSince(visitorArrivedAt) >= 24.0
        let kind = pickNextBeatKind(resident: resident, visitor: visitor, allowNap: stayedLongEnoughForNap)
        startBeat(kind, resident: resident, visitor: visitor)
    }

    private func pickNextBeatKind(resident: PetEngine, visitor: PetEngine, allowNap: Bool) -> BeatKind {
        var candidates: [BeatKind]
        if resident.currentSpecies == .dog && visitor.currentSpecies == .dog {
            // Dog ↔ Dog: high energy play-bows, curved sniffs & tag chases!
            candidates = [.chase, .chase, .facePlay, .facePlay, .sniffCheckin]
        } else {
            // Dog ↔ Cat / Cat ↔ Cat: rich face-to-face body-language nuance & scent check-ins, occasional chases
            candidates = [.facePlay, .facePlay, .sniffCheckin, .sniffCheckin, .chase]
        }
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

    /// Scene A: Authentic canine `play_bow` invite -> 1:1 Root-Motion Leader-Follower tag chase
    /// (natural passing overlap allowed during running!) -> Species-authentic non-overlapping cool-down!
    private func runChaseBeat(resident: PetEngine, visitor: PetEngine, gen: Int) {
        let scale = min(resident.currentSizeScale, visitor.currentSizeScale)

        let leader: PetEngine
        let chaser: PetEngine
        if resident.currentSpecies == .dog && visitor.currentSpecies != .dog {
            leader = resident; chaser = visitor
        } else if visitor.currentSpecies == .dog && resident.currentSpecies != .dog {
            leader = visitor; chaser = resident
        } else {
            let swap = Bool.random()
            leader = swap ? resident : visitor
            chaser = swap ? visitor : resident
        }

        // Dogs ALWAYS use `play_bow` as the authentic chase invitation; cats use `paw_boop` or `sniff_greet`
        let inviteCandidates = leader.currentSpecies == .dog
            ? ["play_bow", "circle_sniff", "sniff_greet"]
            : ["paw_boop", "sniff_greet"]
        let inviteClip = leader.resolveFirstAvailableClip(inviteCandidates) ?? ClipSlot.idle.rawValue
        let preSpacing = meetingSpacing(
            resident: resident,
            residentClips: [resident === leader ? inviteClip : ClipSlot.idle.rawValue],
            visitor: visitor,
            visitorClips: [visitor === leader ? inviteClip : ClipSlot.idle.rawValue],
            clearance: 16.0
        )

        let launchSequence: () -> Void = { [weak self, weak leader, weak chaser] in
            guard let self, self.beatGeneration == gen, let leader, let chaser else { return }

            let bounds = leader.currentFloorHorizontalBounds
            let spaceRight = bounds.maxX - leader.currentFootCenter.x
            let spaceLeft = leader.currentFootCenter.x - bounds.minX
            let dir: CGFloat = spaceRight >= spaceLeft ? 1.0 : -1.0

            leader.faceToward(x: chaser.currentFootCenter.x)
            chaser.faceToward(x: leader.currentFootCenter.x)

            // Play the full natural invite clip before bolting into the chase — AND keep the chaser lively
            // (`pant_wag` for eager dog, `cautious_watch` for cat) instead of sitting frozen watching!
            let inviteDur = leader.performSocialClip([inviteClip], faceX: chaser.currentFootCenter.x, holdIdleAfter: 0.5)
            if chaser.currentSpecies == .cat && chaser.hasClip(named: "cautious_watch") {
                self.scheduleAfter(0.18, gen: gen) { [weak chaser, weak leader] in
                    guard let chaser, let leader else { return }
                    chaser.performSocialClip(["cautious_watch"], faceX: leader.currentFootCenter.x, holdIdleAfter: 0.5)
                }
            } else if chaser.currentSpecies == .dog && chaser.hasClip(named: "pant_wag") {
                self.scheduleAfter(0.18, gen: gen) { [weak chaser, weak leader] in
                    guard let chaser, let leader else { return }
                    chaser.performSocialClip(["pant_wag"], faceX: leader.currentFootCenter.x, holdIdleAfter: 0.5, loopDuration: max(2.2, inviteDur - 0.35))
                }
            }

            // Launch chase smoothly via real bridges (`idle_to_walk -> walk_to_run -> run`) right as `play_bow` completes!
            let boltDelay = max(1.2, inviteDur - 0.15)
            let chaseDur = TimeInterval.random(in: 5.2...6.8)
            let estEntryL = leader.estimatedLocomotionEntryDuration(to: ClipSlot.run.rawValue)
            let estEntryC = chaser.estimatedLocomotionEntryDuration(to: ClipSlot.run.rawValue)
            let totalChaseWindow = max(estEntryL + chaseDur, estEntryC + chaseDur + 0.55)

            self.scheduleAfter(boltDelay, gen: gen) { [weak leader] in
                leader?.launchSocialChase(direction: dir, duration: chaseDur, role: .leader)
            }
            self.scheduleAfter(boltDelay + 0.32, gen: gen) { [weak chaser] in
                chaser?.launchSocialChase(direction: dir, duration: chaseDur + 0.25, role: .chaser)
            }

            // Post-chase cool-down: scheduled AFTER the full `idle_to_walk -> walk_to_run -> run` sequence finishes!
            self.scheduleAfter(boltDelay + totalChaseWindow + 2.4, gen: gen) { [weak self, weak leader, weak chaser] in
                guard let self, self.beatGeneration == gen, let leader, let chaser else { return }
                leader.clearSocialWalkTarget()
                chaser.clearSocialWalkTarget()
                let coolA = leader.resolveFirstAvailableClip(leader.currentSpecies == .dog ? ["pant_wag", "circle_sniff"] : ["groom", "cautious_watch"]) ?? ClipSlot.idle.rawValue
                let coolB = chaser.resolveFirstAvailableClip(chaser.currentSpecies == .dog ? ["pant_wag", "circle_sniff"] : ["groom", "cautious_watch"]) ?? ClipSlot.idle.rawValue
                let minCoolGap = self.meetingSpacing(
                    resident: leader,
                    residentClips: [coolA],
                    visitor: chaser,
                    visitorClips: [coolB],
                    clearance: 8.0
                )
                let gapNow = abs(leader.currentFootCenter.x - chaser.currentFootCenter.x)
                if gapNow >= minCoolGap && gapNow <= 420 * scale {
                    let dA = leader.performSocialClip([coolA], faceX: chaser.currentFootCenter.x, holdIdleAfter: 2.5, loopDuration: 3.8)
                    let dB = chaser.performSocialClip([coolB], faceX: leader.currentFootCenter.x, holdIdleAfter: 2.5, loopDuration: 3.8)
                    self.scheduleAfter(max(dA, dB) + 0.4, gen: gen) {
                        self.finishBeat(nextCooldown: TimeInterval.random(in: 7.0...11.0))
                    }
                } else {
                    self.finishBeat(nextCooldown: TimeInterval.random(in: 6.5...10.0))
                }
            }
        }

        let curGap = abs(resident.currentFootCenter.x - visitor.currentFootCenter.x)
        if curGap < preSpacing * 0.92 || curGap > preSpacing + 140 * scale {
            convergeToMeet(resident: resident, visitor: visitor, spacing: preSpacing, preferRunWhenFar: true, gen: gen) {
                launchSequence()
            }
        } else {
            launchSequence()
        }
    }

    /// Scene B: Ethologically authentic 2-round face-to-face play (zero `shake_paw`, zero overlap!):
    /// - Dog ↔ Dog: `play_bow`, `circle_sniff`, `army_crawl` (small-dog submissive play!), `pant_wag`, `howl` -> 50% chain to chase!
    /// - Dog ↔ Cat: Dog eager `play_bow` / `circle_sniff` / `pant_wag` vs Cat `cautious_watch`, `paw_boop` (bap-bap),
    ///   aloof displacement `groom`, or affectionate `head_bunt` once warmed up!
    private func runFacePlayBeat(resident: PetEngine, visitor: PetEngine, gen: Int) {
        let scale = min(resident.currentSizeScale, visitor.currentSizeScale)
        let dogDogPair = (resident.currentSpecies == .dog && visitor.currentSpecies == .dog)
        let first = Bool.random() ? resident : visitor
        let second = (first === resident) ? visitor : resident

        let r1FirstClip = first.resolveFirstAvailableClip(playActionPreference(actor: first, partner: second)) ?? ClipSlot.idle.rawValue
        let r1SecondClip = second.resolveFirstAvailableClip(playResponsePreference(actor: second, partner: first)) ?? ClipSlot.idle.rawValue
        let hasCrawl = (r1FirstClip == "army_crawl" || r1SecondClip == "army_crawl")
        let extraRunway: CGFloat = hasCrawl ? (125 * scale) : 0

        let resClip1 = (first === resident) ? r1FirstClip : r1SecondClip
        let visClip1 = (first === visitor) ? r1FirstClip : r1SecondClip

        // Size strictly to Round 1's clips (never let a hypothetical Round 2 `head_bunt` force a giant air gap!)
        let r1Clearance: CGFloat
        if resClip1 == "head_bunt" || visClip1 == "head_bunt" {
            r1Clearance = -12.0
        } else if resClip1 == "sniff_greet" || visClip1 == "sniff_greet" {
            r1Clearance = -12.0
        } else {
            r1Clearance = dogDogPair ? 4.0 : 6.0
        }

        let spacing = meetingSpacing(
            resident: resident,
            residentClips: [resClip1],
            visitor: visitor,
            visitorClips: [visClip1],
            clearance: r1Clearance
        ) + extraRunway

        convergeToMeet(resident: resident, visitor: visitor, spacing: spacing, preferRunWhenFar: true, gen: gen) { [weak self, weak resident, weak visitor, weak first, weak second] in
            guard let self, self.beatGeneration == gen,
                  let resident, let visitor, let first, let second else { return }

            // Round 1: First initiates, second reacts 0.24s later — if either plays a long showcase clip (`army_crawl` or `kpop_dance`),
            // keep a dog partner actively wagging (`pant_wag`) watching instead of finishing early and sitting frozen!
            let firstLongShowcase = (r1FirstClip == "army_crawl" || r1FirstClip == "kpop_dance")
            let secondIsKpop = (r1SecondClip == "kpop_dance")
            let firstClipActual = (secondIsKpop && !firstLongShowcase && first.currentSpecies == .dog && first.hasClip(named: "pant_wag"))
                ? "pant_wag"
                : r1FirstClip
            let firstLoopDur: TimeInterval = secondIsKpop
                ? max(4.2, self.estimatedSocialClipDuration(clip: r1SecondClip, on: second, loopDuration: 3.8) + 0.10)
                : 3.8
            let d1 = first.performSocialClip([firstClipActual], faceX: second.currentFootCenter.x, holdIdleAfter: 3.2, loopDuration: firstLoopDur)
            let secondClipActual = (firstLongShowcase && second.currentSpecies == .dog && second.hasClip(named: "pant_wag"))
                ? "pant_wag"
                : r1SecondClip
            let secondLoopDur = firstLongShowcase ? max(4.2, d1 - 0.3) : 3.8
            let d2Est = self.estimatedSocialClipDuration(clip: secondClipActual, on: second, loopDuration: secondLoopDur)
            self.scheduleAfter(0.24, gen: gen) {
                second.performSocialClip([secondClipActual], faceX: first.currentFootCenter.x, holdIdleAfter: 3.2, loopDuration: secondLoopDur)
            }

            let round2Start = max(1.2, max(d1, d2Est + 0.24) - 0.12)
            self.scheduleAfter(round2Start, gen: gen) { [weak self, weak resident, weak visitor, weak first, weak second] in
                guard let self, self.beatGeneration == gen,
                      let resident, let visitor, let first, let second else { return }

                // Authentic play-bow -> tag chase escalation (50% for Dog-Dog, 26% for Dog-Cat)
                let chaseChance = dogDogPair ? 0.50 : 0.26
                if Double.random(in: 0...1) < chaseChance {
                    self.lastBeatKind = .chase
                    self.runChaseBeat(resident: resident, visitor: visitor, gen: gen)
                    return
                }

                // Round 2: Synchronized dual-pet K-pop dance battle OR species-authentic response!
                let dA: TimeInterval
                let dBEst: TimeInterval
                let bothCanKpop = first.hasClip(named: "kpop_dance") && second.hasClip(named: "kpop_dance")
                if bothCanKpop && Double.random(in: 0...1) < 0.28 {
                    NSLog("[PawMate][Social] Dual-pet synchronized K-pop stage! (\(first.currentPackID) + \(second.currentPackID))")
                    dA = first.performSocialClip(["kpop_dance"], faceX: second.currentFootCenter.x, holdIdleAfter: 3.2)
                    dBEst = self.estimatedSocialClipDuration(clip: "kpop_dance", on: second, loopDuration: 4.2)
                    self.scheduleAfter(0.06, gen: gen) {
                        second.performSocialClip(["kpop_dance"], faceX: first.currentFootCenter.x, holdIdleAfter: 3.2)
                    }
                } else if first.currentSpecies != second.currentSpecies {
                    let cat = (first.currentSpecies == .cat) ? first : second
                    let dog = (cat === first) ? second : first
                    let catPool: [String]
                    if cat.hasClip(named: "kpop_dance") && Double.random(in: 0...1) < 0.24 {
                        catPool = ["kpop_dance", "head_bunt", "groom"]
                    } else if self.isWarmedUp {
                        catPool = Bool.random() ? ["head_bunt", "groom", "paw_boop"] : ["groom", "belly", "head_bunt"]
                    } else {
                        catPool = Bool.random() ? ["groom", "cautious_watch", "paw_boop"] : ["paw_boop", "groom", "cautious_watch"]
                    }
                    let catClip = cat.resolveFirstAvailableClip(catPool) ?? ClipSlot.idle.rawValue
                    let dogPool: [String]
                    if catClip == "kpop_dance" {
                        dogPool = ["pant_wag", "play_bow", "circle_sniff"]
                    } else {
                        dogPool = self.stationaryPlayPreference(actor: dog, partner: cat)
                    }
                    let dogClip = dog.resolveFirstAvailableClip(dogPool) ?? ClipSlot.idle.rawValue
                    dA = cat.performSocialClip([catClip], faceX: dog.currentFootCenter.x, holdIdleAfter: 3.2, loopDuration: 4.2)
                    let dogLoopDur: TimeInterval = (catClip == "kpop_dance") ? max(4.2, dA - 0.35) : 4.2
                    dBEst = self.estimatedSocialClipDuration(clip: dogClip, on: dog, loopDuration: dogLoopDur)
                    self.scheduleAfter(0.28, gen: gen) {
                        dog.performSocialClip([dogClip], faceX: cat.currentFootCenter.x, holdIdleAfter: 3.2, loopDuration: dogLoopDur)
                    }
                } else {
                    var r2BClip = second.resolveFirstAvailableClip(self.stationaryPlayPreference(actor: second, partner: first)) ?? ClipSlot.idle.rawValue
                    var r2AClip = first.resolveFirstAvailableClip(self.stationaryResponsePreference(actor: first, partner: second)) ?? ClipSlot.idle.rawValue
                    var loopB: TimeInterval = 4.2
                    var loopA: TimeInterval = 4.2
                    if r2BClip == "kpop_dance" && r2AClip != "kpop_dance" && first.currentSpecies == .dog && first.hasClip(named: "pant_wag") {
                        r2AClip = "pant_wag"
                        loopA = max(4.2, self.estimatedSocialClipDuration(clip: r2BClip, on: second, loopDuration: 4.2) - 0.35)
                    } else if r2AClip == "kpop_dance" && r2BClip != "kpop_dance" && second.currentSpecies == .dog && second.hasClip(named: "pant_wag") {
                        r2BClip = "pant_wag"
                        loopB = max(4.2, self.estimatedSocialClipDuration(clip: r2AClip, on: first, loopDuration: 4.2) + 0.10)
                    }
                    dA = second.performSocialClip([r2BClip], faceX: first.currentFootCenter.x, holdIdleAfter: 3.2, loopDuration: loopB)
                    dBEst = self.estimatedSocialClipDuration(clip: r2AClip, on: first, loopDuration: loopA)
                    self.scheduleAfter(0.32, gen: gen) {
                        first.performSocialClip([r2AClip], faceX: second.currentFootCenter.x, holdIdleAfter: 3.2, loopDuration: loopA)
                    }
                }

                self.scheduleAfter(max(dA, dBEst + 0.32) + 0.45, gen: gen) {
                    self.finishBeat(nextCooldown: TimeInterval.random(in: 6.5...10.5))
                }
            }
        }
    }

    /// Scene C:
    /// - Dog ↔ Dog: Up-close mutual `circle_sniff` (walked to via real bridges, anchored strictly in place with ZERO sliding!)
    ///   followed seamlessly by `play_bow` + `pant_wag`!
    /// - Dog ↔ Cat / Cat ↔ Cat: Tight nose-to-nose `sniff_greet` followed by Cat `head_bunt` / `paw_boop` / `groom`.
    private func runSniffCheckinBeat(resident: PetEngine, visitor: PetEngine, gen: Int) {
        let canDogButtSniff = (resident.currentSpecies == .dog && visitor.currentSpecies == .dog
                               && resident.hasClip(named: "circle_sniff") && visitor.hasClip(named: "circle_sniff"))

        if canDogButtSniff {
            let scale = min(resident.currentSizeScale, visitor.currentSizeScale)
            // Verified zero-slide sweet spot: zero seated overlap at frame 0, genuine close nose-to-shoulder/back
            // contact when standing up purely via each dog's own animated legs (ZERO artificial sliding!).
            let closeSpacing = 92.0 * scale
            convergeToMeet(resident: resident, visitor: visitor, spacing: closeSpacing, preferRunWhenFar: false, gen: gen) { [weak self, weak resident, weak visitor] in
                guard let self, self.beatGeneration == gen, let resident, let visitor else { return }
                let durButt = self.performZeroSlideCircleSniff(dogA: resident, dogB: visitor)
                // Seamless handoff straight into mutual play-bow + wagging response (neither dog sits frozen!)
                self.scheduleAfter(max(1.0, durButt - 0.14), gen: gen) { [weak self, weak resident, weak visitor] in
                    guard let self, self.beatGeneration == gen, let resident, let visitor else { return }
                    let actor = Bool.random() ? resident : visitor
                    let other = (actor === resident) ? visitor : resident
                    let followClip = actor.resolveFirstAvailableClip(["play_bow", "pant_wag"]) ?? ClipSlot.idle.rawValue
                    let dFollow = actor.performSocialClip([followClip], faceX: other.currentFootCenter.x, holdIdleAfter: 3.0, loopDuration: 4.0)
                    let reactClip = other.resolveFirstAvailableClip(followClip == "play_bow" ? ["pant_wag", "play_bow"] : ["play_bow", "pant_wag"]) ?? ClipSlot.idle.rawValue
                    self.scheduleAfter(0.20, gen: gen) {
                        other.performSocialClip([reactClip], faceX: actor.currentFootCenter.x, holdIdleAfter: 3.0, loopDuration: max(3.6, dFollow - 0.2))
                    }
                    self.scheduleAfter(dFollow + 0.35, gen: gen) {
                        self.finishBeat(nextCooldown: TimeInterval.random(in: 6.5...10.5))
                    }
                }
            }
            return
        }

        let resSniff = resident.resolveFirstAvailableClip(sniffCheckinPreference(actor: resident, partner: visitor)) ?? ClipSlot.idle.rawValue
        let visSniff = visitor.resolveFirstAvailableClip(sniffCheckinPreference(actor: visitor, partner: resident)) ?? ClipSlot.idle.rawValue
        let resFollow = resident.resolveFirstAvailableClip(postSniffFollowUpPreference(actor: resident, partner: visitor)) ?? ClipSlot.idle.rawValue
        let visFollow = visitor.resolveFirstAvailableClip(postSniffFollowUpPreference(actor: visitor, partner: resident)) ?? ClipSlot.idle.rawValue

        // Tight nose-kiss spacing sized strictly to the actual sniff clips!
        let spacing = meetingSpacing(
            resident: resident,
            residentClips: [resSniff],
            visitor: visitor,
            visitorClips: [visSniff],
            clearance: -12.0
        )

        convergeToMeet(resident: resident, visitor: visitor, spacing: spacing, preferRunWhenFar: false, gen: gen) { [weak self, weak resident, weak visitor] in
            guard let self, self.beatGeneration == gen, let resident, let visitor else { return }

            let dR = resident.performSocialClip([resSniff], faceX: visitor.currentFootCenter.x, holdIdleAfter: 3.0)
            let dVEst = self.estimatedSocialClipDuration(clip: visSniff, on: visitor, loopDuration: 4.4)
            self.scheduleAfter(0.05, gen: gen) {
                visitor.performSocialClip([visSniff], faceX: resident.currentFootCenter.x, holdIdleAfter: 3.0)
            }

            let followAt = max(0.8, max(dR, dVEst + 0.05) - 0.12)
            self.scheduleAfter(followAt, gen: gen) { [weak self, weak resident, weak visitor] in
                guard let self, self.beatGeneration == gen, let resident, let visitor else { return }
                let actor: PetEngine
                let other: PetEngine
                let followClip: String
                if resident.currentSpecies == .cat && visitor.currentSpecies == .dog {
                    actor = resident; other = visitor; followClip = resFollow
                } else if visitor.currentSpecies == .cat && resident.currentSpecies == .dog {
                    actor = visitor; other = resident; followClip = visFollow
                } else {
                    let pickRes = Bool.random()
                    actor = pickRes ? resident : visitor
                    other = pickRes ? visitor : resident
                    followClip = pickRes ? resFollow : visFollow
                }
                let dFollow = actor.performSocialClip([followClip], faceX: other.currentFootCenter.x, holdIdleAfter: 3.0, loopDuration: 4.0)
                if other.currentSpecies == .dog && other.hasClip(named: "pant_wag") {
                    self.scheduleAfter(0.20, gen: gen) {
                        other.performSocialClip(["pant_wag"], faceX: actor.currentFootCenter.x, holdIdleAfter: 3.0, loopDuration: max(3.2, dFollow - 0.2))
                    }
                }
                self.scheduleAfter(dFollow + 0.35, gen: gen) {
                    self.finishBeat(nextCooldown: TimeInterval.random(in: 6.5...10.5))
                }
            }
        }
    }

    /// Plays synchronized canine `circle_sniff` strictly anchored in place (`0.0pt` horizontal/vertical sliding!).
    /// Both dogs naturally stand up and step into close nose-to-shoulder/rump proximity purely through their own
    /// animated paws, with the foreground dog ordered cleanly in front.
    private func performZeroSlideCircleSniff(dogA: PetEngine, dogB: PetEngine) -> TimeInterval {
        let leftDog = (dogA.currentFootCenter.x <= dogB.currentFootCenter.x) ? dogA : dogB
        let rightDog = (leftDog === dogA) ? dogB : dogA
        let curGap = abs(rightDog.currentFootCenter.x - leftDog.currentFootCenter.x)

        let dRight = rightDog.performSocialClip(
            ["circle_sniff", "sniff_greet"],
            faceX: leftDog.currentFootCenter.x,
            holdIdleAfter: 3.0,
            bringToFront: false
        )
        let dLeft = leftDog.performSocialClip(
            ["circle_sniff", "sniff_greet"],
            faceX: rightDog.currentFootCenter.x,
            holdIdleAfter: 3.0,
            bringToFront: true
        )
        NSLog("[PawMate][Social] Zero-slide mutual circle_sniff at fixed gap=\(Int(curGap))pt")
        return max(dLeft, dRight)
    }

    /// Scene D: Snug side-by-side buddy nap with zero curled-body overlap!
    private func runBuddyNapBeat(resident: PetEngine, visitor: PetEngine, gen: Int) {
        let clearance: CGFloat = (resident.currentSpecies != visitor.currentSpecies) ? 18.0 : 12.0
        let spacing = meetingSpacing(
            resident: resident,
            residentClips: [ClipSlot.sleep.rawValue],
            visitor: visitor,
            visitorClips: [ClipSlot.sleep.rawValue],
            clearance: clearance,
            useFullHalfWidth: true
        )
        let napDur = TimeInterval.random(in: 12...17)
        let sleepBridgePad: TimeInterval = 11.5

        convergeToMeet(resident: resident, visitor: visitor, spacing: spacing, preferRunWhenFar: false, gen: gen) { [weak self, weak resident, weak visitor] in
            guard let self, self.beatGeneration == gen, let resident, let visitor else { return }

            resident.startSocialNap(duration: napDur, faceX: visitor.currentFootCenter.x)
            self.scheduleAfter(0.35, gen: gen) {
                visitor.startSocialNap(duration: napDur - 0.3, faceX: resident.currentFootCenter.x)
            }
            self.scheduleAfter(napDur + sleepBridgePad, gen: gen) {
                self.finishBeat(nextCooldown: TimeInterval.random(in: 7.0...11.0))
            }
        }
    }

    /// Ambient companion response: when one pet spontaneously naps, the awake buddy walks over and curls up beside it!
    private func runJoinSleepingBuddy(sleeper: PetEngine, joiner: PetEngine) {
        isBeatRunning = true
        lastBeatKind = .buddyNap
        let gen = beatGeneration

        let scale = min(sleeper.currentSizeScale, joiner.currentSizeScale)
        let clearance: CGFloat = (sleeper.currentSpecies != joiner.currentSpecies) ? 18.0 : 12.0
        let gap = meetingSpacing(
            resident: sleeper,
            residentClips: [ClipSlot.sleep.rawValue],
            visitor: joiner,
            visitorClips: [ClipSlot.sleep.rawValue],
            clearance: clearance,
            useFullHalfWidth: true
        )
        let sx = sleeper.currentFootCenter.x
        let bounds = joiner.currentFloorHorizontalBounds
        let preferLeft = joiner.currentFootCenter.x <= sx
        var targetX = preferLeft ? (sx - gap) : (sx + gap)
        if targetX < bounds.minX + 12 { targetX = min(bounds.maxX - 12, sx + gap) }
        if targetX > bounds.maxX - 12 { targetX = max(bounds.minX + 12, sx - gap) }

        let napDur = TimeInterval.random(in: 11...16)
        var joined = false
        let curlUp: () -> Void = { [weak self, weak sleeper, weak joiner] in
            guard let self, self.beatGeneration == gen, !joined, let sleeper, let joiner else { return }
            joined = true
            joiner.startSocialNap(duration: napDur, faceX: sleeper.currentFootCenter.x)
            self.scheduleAfter(napDur + 11.5, gen: gen) {
                self.finishBeat(nextCooldown: TimeInterval.random(in: 7.0...11.0))
            }
        }

        let dist = abs(joiner.currentFootCenter.x - targetX)
        if dist < max(24 * scale, joiner.minWalkMoveDistancePoints * 0.85) {
            curlUp()
            return
        }
        joiner.walkToMeet(targetX: targetX, faceX: sx, preferRun: false) {
            curlUp()
        }
        let entryDur = joiner.estimatedLocomotionEntryDuration(to: ClipSlot.walk.rawValue)
        let brakeDur = ClipStore.shared.duration(named: "walk_to_idle", packID: joiner.currentPackID) ?? 3.5
        let timeout = max(12.0, entryDur + brakeDur + Double(dist / 70.0) + 4.0)
        scheduleAfter(timeout, gen: gen) { [weak self, weak sleeper, weak joiner] in
            guard let self, self.beatGeneration == gen, !joined else { return }
            if let sleeper, let joiner,
               abs(sleeper.currentFootCenter.x - joiner.currentFootCenter.x) <= (gap + 160 * scale) {
                curlUp()
            } else {
                self.finishBeat(nextCooldown: TimeInterval.random(in: 6.0...9.0))
            }
        }
    }

    // MARK: - Dynamic Exact Silhouette-Edge Spacing & Convergence

    private func meetingSpacing(
        resident: PetEngine,
        residentClips: [String],
        visitor: PetEngine,
        visitorClips: [String],
        clearance: CGFloat,
        useFullHalfWidth: Bool = false
    ) -> CGFloat {
        let scale = min(resident.currentSizeScale, visitor.currentSizeScale)
        let reachFor: (PetEngine, [String]) -> CGFloat = { engine, clips in
            let valid = clips.filter { engine.hasClip(named: $0) }
            let list = valid.isEmpty ? [ClipSlot.idle.rawValue] : valid
            return list.map {
                useFullHalfWidth
                    ? engine.silhouetteHalfWidthPoints(forClip: $0)
                    : engine.forwardReachPoints(forClip: $0)
            }.max() ?? (68 * engine.currentSizeScale)
        }
        let rReach = reachFor(resident, residentClips)
        let vReach = reachFor(visitor, visitorClips)
        let rawSpacing = rReach + vReach + clearance * scale

        let bounds = resident.currentFloorHorizontalBounds
        let maxUsable = max(120 * scale, (bounds.maxX - bounds.minX) - 36)
        return min(rawSpacing, maxUsable)
    }

    private func estimatedSocialClipDuration(clip: String, on engine: PetEngine, loopDuration: TimeInterval) -> TimeInterval {
        let loops: Set<String> = ["pant_wag", "groom", "belly", "army_crawl"]
        let clipDur = ClipStore.shared.duration(named: clip, packID: engine.currentPackID) ?? 4.8
        let core = loops.contains(clip) ? loopDuration : min(9.5, max(1.4, clipDur))
        let entryDur = ClipStore.shared.transitionClipName(from: ClipSlot.idle.rawValue, to: clip, packID: engine.currentPackID)
            .flatMap { ClipStore.shared.duration(named: $0, packID: engine.currentPackID) } ?? 0
        let exitDur = ClipStore.shared.transitionClipName(from: clip, to: ClipSlot.idle.rawValue, packID: engine.currentPackID)
            .flatMap { ClipStore.shared.duration(named: $0, packID: engine.currentPackID) } ?? 0
        return entryDur + core + exitDur
    }

    private func convergeToMeet(
        resident: PetEngine,
        visitor: PetEngine,
        spacing: CGFloat,
        preferRunWhenFar: Bool,
        gen: Int,
        onConverged: @escaping () -> Void
    ) {
        let scale = min(resident.currentSizeScale, visitor.currentSizeScale)
        let bounds = resident.currentFloorHorizontalBounds
        let resXNow = resident.currentFootCenter.x
        let visXNow = visitor.currentFootCenter.x
        let curGap = abs(resXNow - visXNow)
        let residentOnLeft = resXNow <= visXNow

        let resMinWalk = resident.minWalkMoveDistancePoints
        let visMinWalk = visitor.minWalkMoveDistancePoints

        // Determine exact bridge-safe targets so EVERY moving pet plays full `idle_to_walk -> walk (-> run -> walk) -> walk_to_idle`
        // without EVER drifting, hard-cutting, or overshooting a short gap!
        let resTarget: CGFloat
        let visTarget: CGFloat
        var moveRes = false
        var moveVis = false

        if !resident.isCurrentlyWalkingForSocial && !visitor.isCurrentlyWalkingForSocial
            && curGap >= spacing - 24 * scale && curGap <= spacing + 64 * scale {
            // Already within crisp interactive spacing -> face each other immediately (zero micro-walk, zero drift!)
            resident.faceToward(x: visXNow)
            visitor.faceToward(x: resXNow)
            NSLog("[PawMate][Social] convergeToMeet ALREADY CLOSE: curGap=\(Int(curGap))pt targetSpacing=\(Int(spacing))pt")
            onConverged()
            return
        }

        if curGap >= spacing {
            let delta = curGap - spacing
            if visitor.isCurrentlyWalkingForSocial && !resident.isCurrentlyWalkingForSocial
                && delta <= resMinWalk + 90 * scale {
                // Visitor just walked in (already in `.walk`, zero `idle_to_walk` needed!): let Visitor continue
                // smoothly all the way to `resident ± spacing` and brake via `walk_to_idle` while Resident wags!
                let rawVisDest = residentOnLeft ? (resXNow + spacing) : (resXNow - spacing)
                visTarget = min(max(rawVisDest, bounds.minX + 12), bounds.maxX - 12)
                resTarget = resXNow
                moveVis = true
            } else if delta >= resMinWalk + visMinWalk {
                // Plenty of floor for BOTH pets to run full transition bridges cleanly to the speed-weighted midpoint!
                let (leftT, rightT, _) = computeMeetingPositions(resident: resident, visitor: visitor, spacing: spacing)
                resTarget = residentOnLeft ? leftT : rightT
                visTarget = residentOnLeft ? rightT : leftT
                moveRes = true
                moveVis = true
            } else if delta >= visMinWalk || delta >= resMinWalk {
                // Enough distance for ONE pet to play a complete `idle_to_walk -> walk -> walk_to_idle` cycle cleanly!
                let pickVis = (delta >= visMinWalk) && (visitor.isCurrentlyWalkingForSocial || visMinWalk <= resMinWalk || delta < resMinWalk)
                if pickVis {
                    let rawVisDest = residentOnLeft ? (resXNow + spacing) : (resXNow - spacing)
                    visTarget = min(max(rawVisDest, bounds.minX + 12), bounds.maxX - 12)
                    resTarget = resXNow
                    moveVis = true
                } else {
                    let rawResDest = residentOnLeft ? (visXNow - spacing) : (visXNow + spacing)
                    resTarget = min(max(rawResDest, bounds.minX + 12), bounds.maxX - 12)
                    visTarget = visXNow
                    moveRes = true
                }
            } else if visitor.isCurrentlyWalkingForSocial {
                // Visitor is currently walking and already within `walk_to_idle` range -> brake smoothly right now!
                visTarget = visXNow
                resTarget = resXNow
                moveVis = true
            } else {
                // Gap difference is smaller than either pet's full `idle_to_walk + walk_to_idle` cycle:
                // NEVER slide or overshoot! Face each other cleanly and interact from current spots!
                resident.faceToward(x: visXNow)
                visitor.faceToward(x: resXNow)
                NSLog("[PawMate][Social] convergeToMeet IN-PLACE (delta=\(Int(delta))pt < minBridge \(Int(min(resMinWalk, visMinWalk)))pt)")
                onConverged()
                return
            }
        } else {
            // Currently closer than `spacing - 24pt` (e.g. just finished a tag chase):
            // Back ONE pet off cleanly using a full bridge if there is room behind it; otherwise interact cleanly!
            let needed = spacing - curGap
            let visBackDir: CGFloat = residentOnLeft ? 1 : -1
            let resBackDir: CGFloat = -visBackDir
            let visStep = max(needed, visMinWalk)
            let resStep = max(needed, resMinWalk)
            let visDest = visXNow + visBackDir * visStep
            let resDest = resXNow + resBackDir * resStep
            if visDest >= bounds.minX + 12 && visDest <= bounds.maxX - 12 {
                visTarget = visDest
                resTarget = resXNow
                moveVis = true
            } else if resDest >= bounds.minX + 12 && resDest <= bounds.maxX - 12 {
                resTarget = resDest
                visTarget = visXNow
                moveRes = true
            } else {
                resident.faceToward(x: visXNow)
                visitor.faceToward(x: resXNow)
                onConverged()
                return
            }
        }

        let midX = (resTarget + visTarget) * 0.5
        let resDist = moveRes ? abs(resTarget - resXNow) : 0
        let visDist = moveVis ? abs(visTarget - visXNow) : 0
        let maxDist = max(resDist, visDist)
        let expectedArrivals = (moveRes ? 1 : 0) + (moveVis ? 1 : 0)

        var arrivedCount = 0
        var started = false

        let fireIfClose: (Bool) -> Void = { [weak self, weak resident, weak visitor] isTimeout in
            guard let self, self.beatGeneration == gen, !started else { return }
            guard let resident, let visitor else { return }
            let actualGap = abs(resident.currentFootCenter.x - visitor.currentFootCenter.x)
            if isTimeout && actualGap > spacing + 340 * scale {
                NSLog("[PawMate][Social] convergeToMeet TIMEOUT ABORT: actualGap=\(Int(actualGap)) targetSpacing=\(Int(spacing))")
                self.finishBeat(nextCooldown: TimeInterval.random(in: 5.0...8.0))
                return
            }
            started = true
            NSLog("[PawMate][Social] convergeToMeet ARRIVED (timeout=\(isTimeout)): actualGap=\(Int(actualGap))pt targetSpacing=\(Int(spacing))pt")
            resident.faceToward(x: visitor.currentFootCenter.x)
            visitor.faceToward(x: resident.currentFootCenter.x)
            onConverged()
        }

        let onArrivedFor: (PetEngine, PetEngine) -> Void = { [weak self] arrivedPet, waitingForPet in
            guard let self, self.beatGeneration == gen else { return }
            arrivedCount += 1
            if arrivedCount >= expectedArrivals {
                fireIfClose(false)
            } else if arrivedPet.currentSpecies == .dog && arrivedPet.hasClip(named: "pant_wag") {
                // Keep the earlier-arriving dog happily wagging facing its approaching buddy instead of sitting frozen!
                arrivedPet.performSocialClip(["pant_wag"], faceX: waitingForPet.currentFootCenter.x, holdIdleAfter: 8.0, loopDuration: 8.0)
            }
        }

        // If only one pet is walking, let the waiting dog face its approaching buddy and happily wag!
        if !moveRes && moveVis {
            if resident.currentSpecies == .dog && resident.hasClip(named: "pant_wag") {
                resident.performSocialClip(["pant_wag"], faceX: visitor.currentFootCenter.x, holdIdleAfter: 12.0, loopDuration: 12.0)
            } else {
                resident.faceToward(x: visitor.currentFootCenter.x)
            }
        } else if moveRes && !moveVis {
            if visitor.currentSpecies == .dog && visitor.hasClip(named: "pant_wag") {
                visitor.performSocialClip(["pant_wag"], faceX: resident.currentFootCenter.x, holdIdleAfter: 12.0, loopDuration: 12.0)
            } else {
                visitor.faceToward(x: resident.currentFootCenter.x)
            }
        }

        NSLog("[PawMate][Social] convergeToMeet START: moveRes=\(moveRes)(\(Int(resDist))pt) moveVis=\(moveVis)(\(Int(visDist))pt) targetSpacing=\(Int(spacing))pt")
        if moveRes {
            resident.walkToMeet(
                targetX: resTarget,
                faceX: midX,
                preferRun: preferRunWhenFar,
                onArrived: { onArrivedFor(resident, visitor) }
            )
        }
        if moveVis {
            visitor.walkToMeet(
                targetX: visTarget,
                faceX: midX,
                preferRun: preferRunWhenFar,
                onArrived: { onArrivedFor(visitor, resident) }
            )
        }

        let maxEntryDur = max(
            moveRes ? resident.estimatedLocomotionEntryDuration(to: ClipSlot.walk.rawValue) : 0,
            moveVis ? visitor.estimatedLocomotionEntryDuration(to: ClipSlot.walk.rawValue) : 0
        )
        let maxBrakeDur = max(
            ClipStore.shared.duration(named: "walk_to_idle", packID: resident.currentPackID) ?? 3.5,
            ClipStore.shared.duration(named: "walk_to_idle", packID: visitor.currentPackID) ?? 3.5
        )
        let safetyTimeout = max(14.0, maxEntryDur + maxBrakeDur + Double(maxDist / 60.0) + 5.0)
        scheduleAfter(safetyTimeout, gen: gen) {
            fireIfClose(true)
        }
    }

    // MARK: - Ethology-Grounded Species-Pair Clip Selectors (Zero `shake_paw` Between Pets!)

    private func arrivalGreetingPreference(actor: PetEngine, partner: PetEngine) -> [String] {
        switch actor.currentSpecies {
        case .dog:
            // Round 1 of arrival is synchronized nose-to-nose `sniff_greet` (followed in Round 2 by 2.5D head-to-tail butt-sniff!)
            return ["sniff_greet", "circle_sniff"]
        case .cat:
            if partner.currentSpecies == .dog {
                return Double.random(in: 0...1) < 0.65
                    ? ["cautious_watch", "sniff_greet"]
                    : ["sniff_greet", "cautious_watch"]
            }
            return ["sniff_greet", "head_bunt", "cautious_watch"]
        }
    }

    private func arrivalFollowUpPreference(actor: PetEngine, partner: PetEngine) -> [String] {
        switch actor.currentSpecies {
        case .dog:
            let roll = Double.random(in: 0...1)
            if actor.hasClip(named: "kpop_dance") && roll < 0.22 {
                return ["kpop_dance", "play_bow", "pant_wag"]
            }
            if actor.hasClip(named: "chase_tail") && roll < 0.34 {
                return ["chase_tail", "play_bow", "pant_wag"]
            }
            if actor.hasClip(named: "belly_rub") && roll < 0.36 {
                return ["belly_rub", "pant_wag", "play_bow"]
            }
            // Authentic canine play-invitation & friendly excitement (NEVER `shake_paw`!)
            return Bool.random()
                ? ["play_bow", "pant_wag", "circle_sniff"]
                : ["pant_wag", "play_bow", "circle_sniff"]
        case .cat:
            if actor.hasClip(named: "kpop_dance") && Double.random(in: 0...1) < 0.28 {
                return ["kpop_dance", "paw_boop", "groom"]
            }
            if partner.currentSpecies == .dog {
                // Classic cat reaction to an excited dog: boundary-testing bap or aloof displacement grooming!
                return Bool.random()
                    ? ["paw_boop", "groom", "cautious_watch"]
                    : ["groom", "paw_boop", "cautious_watch"]
            }
            return ["head_bunt", "groom", "paw_boop"]
        }
    }

    private func sniffCheckinPreference(actor: PetEngine, partner: PetEngine) -> [String] {
        switch actor.currentSpecies {
        case .dog:
            return Bool.random() ? ["circle_sniff", "sniff_greet"] : ["sniff_greet", "circle_sniff"]
        case .cat:
            if isWarmedUp {
                return Bool.random() ? ["sniff_greet", "head_bunt"] : ["head_bunt", "sniff_greet"]
            }
            return partner.currentSpecies == .dog
                ? ["sniff_greet", "cautious_watch"]
                : ["sniff_greet", "head_bunt"]
        }
    }

    private func postSniffFollowUpPreference(actor: PetEngine, partner: PetEngine) -> [String] {
        switch actor.currentSpecies {
        case .dog:
            let roll = Double.random(in: 0...1)
            if actor.hasClip(named: "kpop_dance") && roll < 0.20 {
                return ["kpop_dance", "play_bow", "pant_wag"]
            }
            if actor.hasClip(named: "dig_floor") && roll < 0.32 {
                return ["dig_floor", "play_bow", "pant_wag"]
            }
            if actor.hasClip(named: "sneeze_shake") && roll < 0.32 {
                return ["sneeze_shake", "pant_wag", "play_bow"]
            }
            return Bool.random() ? ["play_bow", "pant_wag"] : ["pant_wag", "play_bow"]
        case .cat:
            if actor.hasClip(named: "kpop_dance") && Double.random(in: 0...1) < 0.26 {
                return ["kpop_dance", "head_bunt", "paw_boop"]
            }
            if isWarmedUp {
                return Double.random(in: 0...1) < 0.60
                    ? ["head_bunt", "groom", "paw_boop"]
                    : ["paw_boop", "head_bunt", "groom"]
            }
            return Bool.random()
                ? ["paw_boop", "cautious_watch", "groom"]
                : ["groom", "paw_boop", "cautious_watch"]
        }
    }

    private func stationaryPlayPreference(actor: PetEngine, partner: PetEngine) -> [String] {
        switch actor.currentSpecies {
        case .dog:
            let roll = Double.random(in: 0...1)
            if actor.hasClip(named: "kpop_dance") && roll < 0.20 {
                return ["kpop_dance", "play_bow", "pant_wag"]
            }
            if actor.hasClip(named: "play_tennis") && roll < 0.30 {
                return ["play_tennis", "play_bow", "pant_wag"]
            }
            if actor.hasClip(named: "chase_tail") && roll < 0.40 {
                return ["chase_tail", "dig_floor", "play_bow"]
            }
            if actor.hasClip(named: "shake_toy") && roll < 0.32 {
                return ["shake_toy", "belly_rub", "play_bow"]
            }
            if actor.hasClip(named: "belly_rub") && roll < 0.44 {
                return ["belly_rub", "pant_wag", "play_bow"]
            }
            if partner.currentSpecies == .dog {
                // Dog ↔ Dog: play bow, curved calming sniff, cheerful panting, occasional joyful howl (NO shake_paw!)
                if roll < 0.68 { return ["play_bow", "circle_sniff", "pant_wag"] }
                if roll < 0.86 { return ["circle_sniff", "play_bow", "pant_wag"] }
                return ["howl", "play_bow", "pant_wag"]
            } else {
                // Dog trying to befriend Cat: bouncy play bow, curious sniff, eager panting
                return Bool.random()
                    ? ["play_bow", "circle_sniff", "pant_wag"]
                    : ["circle_sniff", "play_bow", "pant_wag"]
            }
        case .cat:
            if actor.hasClip(named: "kpop_dance") && Double.random(in: 0...1) < 0.26 {
                return ["kpop_dance", "paw_boop", "groom"]
            }
            if partner.currentSpecies == .dog {
                if isWarmedUp {
                    let roll = Double.random(in: 0...1)
                    if roll < 0.42 { return ["head_bunt", "paw_boop", "groom"] }
                    if roll < 0.74 { return ["paw_boop", "groom", "head_bunt"] }
                    return ["groom", "belly", "head_bunt"]
                }
                return Bool.random()
                    ? ["cautious_watch", "paw_boop", "groom"]
                    : ["paw_boop", "cautious_watch", "groom"]
            }
            return ["head_bunt", "paw_boop", "groom", "belly"]
        }
    }

    private func stationaryResponsePreference(actor: PetEngine, partner: PetEngine) -> [String] {
        switch actor.currentSpecies {
        case .dog:
            return Bool.random()
                ? ["play_bow", "pant_wag", "circle_sniff"]
                : ["pant_wag", "circle_sniff", "play_bow"]
        case .cat:
            if actor.hasClip(named: "kpop_dance") && Double.random(in: 0...1) < 0.22 {
                return ["kpop_dance", "groom", "paw_boop"]
            }
            if partner.currentSpecies == .dog {
                if isWarmedUp {
                    return Double.random(in: 0...1) < 0.50
                        ? ["head_bunt", "groom", "paw_boop"]
                        : ["groom", "paw_boop", "belly"]
                }
                return Double.random(in: 0...1) < 0.55
                    ? ["cautious_watch", "groom", "paw_boop"]
                    : ["paw_boop", "groom", "cautious_watch"]
            }
            return ["head_bunt", "groom", "paw_boop"]
        }
    }

    private func playActionPreference(actor: PetEngine, partner: PetEngine) -> [String] {
        // Small dog (Songshu) authentically uses submissive crawling (`army_crawl`) to invite play with a bigger buddy!
        if actor.hasClip(named: "army_crawl") && Double.random(in: 0...1) < 0.42 {
            return ["army_crawl", "play_bow", "circle_sniff"]
        }
        return stationaryPlayPreference(actor: actor, partner: partner)
    }

    private func playResponsePreference(actor: PetEngine, partner: PetEngine) -> [String] {
        return stationaryResponsePreference(actor: actor, partner: partner)
    }

    /// Only place where `shake_paw` is ethologically valid: appealing to the HUMAN owner when the human pets/feeds the other pet!
    private func humanAppealJealousyPreference(for engine: PetEngine) -> [String] {
        let roll = Double.random(in: 0...1)
        if engine.hasClip(named: "kpop_dance") && roll < 0.28 {
            return ["kpop_dance", "pant_wag", "play_bow"]
        }
        if engine.hasClip(named: "play_dead") && roll < 0.50 {
            return ["play_dead", "shake_paw", "pant_wag"]
        }
        if engine.hasClip(named: "belly_rub") && roll < 0.52 {
            return ["belly_rub", "army_crawl", "pant_wag"]
        }
        if engine.hasClip(named: "army_crawl") {
            return ["army_crawl", "pant_wag", "play_bow"]
        }
        switch engine.currentSpecies {
        case .cat:
            if engine.hasClip(named: "kpop_dance") && Double.random(in: 0...1) < 0.35 {
                return ["kpop_dance", "head_bunt", "belly"]
            }
            return ["head_bunt", "belly", "groom", "petted"]
        case .dog:
            return Bool.random()
                ? ["shake_paw", "pant_wag", "play_bow"]
                : ["pant_wag", "shake_paw", "play_bow"]
        }
    }

    private func farewellClipPreference(for engine: PetEngine, partner: PetEngine) -> [String] {
        // Real pets part with a brief final sniff or warm head-bunt — NEVER waving or shaking hands!
        switch engine.currentSpecies {
        case .cat:
            return isWarmedUp ? ["head_bunt", "sniff_greet"] : ["sniff_greet", "cautious_watch"]
        case .dog:
            return ["sniff_greet", "circle_sniff"]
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
        // Speed-weighted rendezvous (`t_res == t_vis`): faster Bagel travels proportionally further so both
        // pets arrive at the EXACT same moment with ZERO awkward sitting wait!
        let vR = max(40.0, resident.currentWalkSpeedPointsPerSec)
        let vV = max(40.0, visitor.currentWalkSpeedPointsPerSec)
        let rawMid = (resident.currentFootCenter.x * vV + visitor.currentFootCenter.x * vR) / (vR + vV)
        let mid = min(max(rawMid, minMid), maxMid)
        let residentOnLeft = resident.currentFootCenter.x <= visitor.currentFootCenter.x
        return (mid - half, mid + half, residentOnLeft)
    }

    private func clearHooks(on engine: PetEngine?) {
        engine?.personalSpaceAvoidXProvider = nil
        engine?.partnerCollisionProvider = nil
        engine?.companionMagnetXProvider = nil
        engine?.socialChasePartnerProvider = nil
    }

    private func wireCompanionHooks() {
        clearHooks(on: resident)
        clearHooks(on: activeVisitor)

        resident?.personalSpaceAvoidXProvider = { [weak self] in
            guard let self, !self.isBeatRunning, let v = self.activeVisitor, v.isOnDesktopFloor else { return [] }
            return [(x: v.currentFootCenter.x, halfWidth: v.currentSilhouetteHalfWidthPoints)]
        }
        activeVisitor?.personalSpaceAvoidXProvider = { [weak self] in
            guard let self, !self.isBeatRunning, let r = self.resident, r.isOnDesktopFloor else { return [] }
            return [(x: r.currentFootCenter.x, halfWidth: r.currentSilhouetteHalfWidthPoints)]
        }

        resident?.partnerCollisionProvider = { [weak self] in
            guard let self, let r = self.resident, let v = self.activeVisitor,
                  v.isOnDesktopFloor, r.currentDisplayID == v.currentDisplayID else { return nil }
            return (x: v.currentFootCenter.x, halfWidth: v.currentSilhouetteHalfWidthPoints)
        }
        activeVisitor?.partnerCollisionProvider = { [weak self] in
            guard let self, let r = self.resident, let v = self.activeVisitor,
                  r.isOnDesktopFloor, r.currentDisplayID == v.currentDisplayID else { return nil }
            return (x: r.currentFootCenter.x, halfWidth: r.currentSilhouetteHalfWidthPoints)
        }

        resident?.companionMagnetXProvider = { [weak self] in
            guard let self, let r = self.resident, let v = self.activeVisitor,
                  v.isOnDesktopFloor, r.currentDisplayID == v.currentDisplayID else { return nil }
            return v.currentFootCenter.x
        }
        activeVisitor?.companionMagnetXProvider = { [weak self] in
            guard let self, let r = self.resident, let v = self.activeVisitor,
                  r.isOnDesktopFloor, r.currentDisplayID == v.currentDisplayID else { return nil }
            return r.currentFootCenter.x
        }

        resident?.socialChasePartnerProvider = { [weak self] in
            guard let self, let r = self.resident, let v = self.activeVisitor,
                  r.currentDisplayID == v.currentDisplayID else { return nil }
            return (v.currentFootCenter.x, v.currentHorizontalDirection, v.isRunningForSocial)
        }
        activeVisitor?.socialChasePartnerProvider = { [weak self] in
            guard let self, let r = self.resident, let v = self.activeVisitor,
                  r.currentDisplayID == v.currentDisplayID else { return nil }
            return (r.currentFootCenter.x, r.currentHorizontalDirection, r.isRunningForSocial)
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
