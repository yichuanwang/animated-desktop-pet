import AppKit
import CryptoKit
import Foundation

// MARK: - Standard Pet Pack Specification (v2)
//
// Any animal or character can be added with ZERO Swift code changes by creating a folder:
//   Sources/PawMate/Resources/Pets/<pack-id>/            (official bundled packs, authoritative for built-in IDs)
//   or ~/Library/Application Support/PawMate/Pets/<pack-id>/ (custom user drop-in packs)
// containing:
//   - manifest.json  (metadata, UI labels, capabilities, behavior weights, rendering curves)
//   - Clips/         (optional transparent HEVC-with-Alpha `.mov` clips + `<from>_to_<to>.mov` bridges)
//   - Sprites/       (transparent `.png` sprites — at minimum `idle.png`, plus optional `fall.png`, `jump_up.png`, etc.)
//   - Sounds/        (optional pet voice file, e.g. `voice.m4a` / `meow.m4a` / `bark.wav`)

enum PetSpecies: String, Codable, CaseIterable {
    case cat
    case dog

    var defaultStatusSymbol: String {
        switch self {
        case .cat: return "cat.fill"
        case .dog: return "dog.fill"
        }
    }

    var defaultTreat: PetPackManifest.TreatConfig {
        switch self {
        case .cat:
            return PetPackManifest.TreatConfig(
                label: "喂条小鱼干",
                clip: "eat_fish",
                banner: "🐟 小鱼干真香~",
                ownerFeedbackTemplate: "🐟 {actor} 给你的{pet}喂了条小鱼干"
            )
        case .dog:
            return PetPackManifest.TreatConfig(
                label: "喂根肉骨头",
                clip: "eat_bone",
                banner: "🦴 肉骨头真香~",
                ownerFeedbackTemplate: "🦴 {actor} 给你的{pet}喂了根肉骨头"
            )
        }
    }
}

struct PetPackManifest: Codable {
    struct TreatConfig: Codable, Equatable {
        var label: String
        var clip: String
        var banner: String
        var ownerFeedbackTemplate: String

        func ownerFeedback(petName: String, actorName: String) -> String {
            ownerFeedbackTemplate
                .replacingOccurrences(of: "{actor}", with: actorName)
                .replacingOccurrences(of: "{pet}", with: petName)
        }
    }

    /// Declarative species-specific action (e.g. cat: groom/belly/ipad; dog: pant_wag/shake_paw/play_bow/shake_fur/play_ball).
    struct CustomActionConfig: Codable, Equatable {
        struct Variant: Codable, Equatable {
            var clip: String
            var hub: String
            var weight: Double
            var chainToSleepVariant: String?
            var chainProbability: Double?

            init(
                clip: String,
                hub: String = "seated",
                weight: Double = 1.0,
                chainToSleepVariant: String? = nil,
                chainProbability: Double? = nil
            ) {
                self.clip = clip
                self.hub = hub
                self.weight = weight
                self.chainToSleepVariant = chainToSleepVariant
                self.chainProbability = chainProbability
            }

            init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                clip = try c.decode(String.self, forKey: .clip)
                hub = try c.decodeIfPresent(String.self, forKey: .hub) ?? "seated"
                weight = try c.decodeIfPresent(Double.self, forKey: .weight) ?? 1.0
                chainToSleepVariant = try c.decodeIfPresent(String.self, forKey: .chainToSleepVariant)
                chainProbability = try c.decodeIfPresent(Double.self, forKey: .chainProbability)
            }
        }

        var id: String
        var title: String
        var clip: String
        var hub: String
        var loop: Bool
        var durationRange: [Double]
        var weight: Double
        var activeWeight: Double?
        var allowOnWindow: Bool
        var allowLateNight: Bool
        var minEnergy: Double
        var energyDrainSeconds: Double
        var keyEquivalent: String?
        var fallbackPose: String?
        var requiresClip: Bool
        var playVoice: Bool
        var voiceBubble: String?
        /// Optional horizontal ground speed (pt/s at 1.0x size) for moving custom actions (e.g. crawling, rolling, scooting).
        var moveSpeed: Double?
        /// Optional normalized [startFrac, endFrac] window within the clip where `moveSpeed` applies (default [0, 1]).
        var movePhaseRange: [Double]?
        var variants: [Variant]

        var closedDurationRange: ClosedRange<TimeInterval> {
            guard durationRange.count >= 2 else { return 6.0...12.0 }
            let lo = max(1.0, durationRange[0])
            let hi = max(lo, durationRange[1])
            return lo...hi
        }

        var effectiveVariants: [Variant] {
            if !variants.isEmpty { return variants }
            return [Variant(clip: clip, hub: hub, weight: 1.0)]
        }

        init(
            id: String,
            title: String,
            clip: String,
            hub: String = "seated",
            loop: Bool = true,
            durationRange: [Double] = [8.0, 14.0],
            weight: Double = 0.14,
            activeWeight: Double? = nil,
            allowOnWindow: Bool = true,
            allowLateNight: Bool = true,
            minEnergy: Double = 0.0,
            energyDrainSeconds: Double = 135.0,
            keyEquivalent: String? = nil,
            fallbackPose: String? = nil,
            requiresClip: Bool = true,
            playVoice: Bool = false,
            voiceBubble: String? = nil,
            moveSpeed: Double? = nil,
            movePhaseRange: [Double]? = nil,
            variants: [Variant] = []
        ) {
            self.id = id
            self.title = title
            self.clip = clip
            self.hub = hub
            self.loop = loop
            self.durationRange = durationRange
            self.weight = weight
            self.activeWeight = activeWeight
            self.allowOnWindow = allowOnWindow
            self.allowLateNight = allowLateNight
            self.minEnergy = minEnergy
            self.energyDrainSeconds = energyDrainSeconds
            self.keyEquivalent = keyEquivalent
            self.fallbackPose = fallbackPose
            self.requiresClip = requiresClip
            self.playVoice = playVoice
            self.voiceBubble = voiceBubble
            self.moveSpeed = moveSpeed
            self.movePhaseRange = movePhaseRange
            self.variants = variants
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            id = try c.decode(String.self, forKey: .id)
            title = try c.decodeIfPresent(String.self, forKey: .title) ?? id
            clip = try c.decodeIfPresent(String.self, forKey: .clip) ?? id
            hub = try c.decodeIfPresent(String.self, forKey: .hub) ?? "seated"
            loop = try c.decodeIfPresent(Bool.self, forKey: .loop) ?? true
            durationRange = try c.decodeIfPresent([Double].self, forKey: .durationRange) ?? [8.0, 14.0]
            weight = try c.decodeIfPresent(Double.self, forKey: .weight) ?? 0.14
            activeWeight = try c.decodeIfPresent(Double.self, forKey: .activeWeight)
            allowOnWindow = try c.decodeIfPresent(Bool.self, forKey: .allowOnWindow) ?? true
            allowLateNight = try c.decodeIfPresent(Bool.self, forKey: .allowLateNight) ?? true
            minEnergy = try c.decodeIfPresent(Double.self, forKey: .minEnergy) ?? 0.0
            energyDrainSeconds = try c.decodeIfPresent(Double.self, forKey: .energyDrainSeconds) ?? 135.0
            keyEquivalent = try c.decodeIfPresent(String.self, forKey: .keyEquivalent)
            fallbackPose = try c.decodeIfPresent(String.self, forKey: .fallbackPose)
            requiresClip = try c.decodeIfPresent(Bool.self, forKey: .requiresClip) ?? true
            playVoice = try c.decodeIfPresent(Bool.self, forKey: .playVoice) ?? false
            voiceBubble = try c.decodeIfPresent(String.self, forKey: .voiceBubble)
            moveSpeed = try c.decodeIfPresent(Double.self, forKey: .moveSpeed)
            movePhaseRange = try c.decodeIfPresent([Double].self, forKey: .movePhaseRange)
            variants = try c.decodeIfPresent([Variant].self, forKey: .variants) ?? []
        }
    }

    var schemaVersion: Int
    var id: String
    var species: PetSpecies
    var displayName: String
    var shortName: String
    var order: Int
    var ui: UIConfig
    var sound: SoundConfig
    var treat: TreatConfig
    var capabilities: CapabilitiesConfig
    var behavior: BehaviorConfig
    var customActions: [CustomActionConfig]
    var rendering: RenderingConfig

    struct UIConfig: Codable {
        var statusBarSymbol: String
        var statusBarEmoji: String
        var voiceBubbles: [String]
        var actions: ActionLabels

        struct ActionLabels: Codable {
            var speak: String
            var perch: String
            var walk: String
            var run: String
            var nap: String
            var groom: String
            var belly: String
            var tablet: String

            static let `default` = ActionLabels(
                speak: "叫一声",
                perch: "趴窗口",
                walk: "散步",
                run: "跑酷",
                nap: "打盹",
                groom: "理毛",
                belly: "翻肚皮",
                tablet: "刷平板"
            )

            init(
                speak: String = "叫一声",
                perch: String = "趴窗口",
                walk: String = "散步",
                run: String = "跑酷",
                nap: String = "打盹",
                groom: String = "理毛",
                belly: String = "翻肚皮",
                tablet: String = "刷平板"
            ) {
                self.speak = speak
                self.perch = perch
                self.walk = walk
                self.run = run
                self.nap = nap
                self.groom = groom
                self.belly = belly
                self.tablet = tablet
            }

            init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                let d = ActionLabels.default
                speak = try c.decodeIfPresent(String.self, forKey: .speak) ?? d.speak
                perch = try c.decodeIfPresent(String.self, forKey: .perch) ?? d.perch
                walk = try c.decodeIfPresent(String.self, forKey: .walk) ?? d.walk
                run = try c.decodeIfPresent(String.self, forKey: .run) ?? d.run
                nap = try c.decodeIfPresent(String.self, forKey: .nap) ?? d.nap
                groom = try c.decodeIfPresent(String.self, forKey: .groom) ?? d.groom
                belly = try c.decodeIfPresent(String.self, forKey: .belly) ?? d.belly
                tablet = try c.decodeIfPresent(String.self, forKey: .tablet) ?? d.tablet
            }
        }

        static let `default` = UIConfig(
            statusBarSymbol: "pawprint.fill",
            statusBarEmoji: "🐾",
            voiceBubbles: ["~", "♡"],
            actions: .default
        )

        init(
            statusBarSymbol: String = "pawprint.fill",
            statusBarEmoji: String = "🐾",
            voiceBubbles: [String] = ["~", "♡"],
            actions: ActionLabels = .default
        ) {
            self.statusBarSymbol = statusBarSymbol
            self.statusBarEmoji = statusBarEmoji
            self.voiceBubbles = voiceBubbles
            self.actions = actions
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            let d = UIConfig.default
            statusBarSymbol = try c.decodeIfPresent(String.self, forKey: .statusBarSymbol) ?? d.statusBarSymbol
            statusBarEmoji = try c.decodeIfPresent(String.self, forKey: .statusBarEmoji) ?? d.statusBarEmoji
            voiceBubbles = try c.decodeIfPresent([String].self, forKey: .voiceBubbles) ?? d.voiceBubbles
            actions = try c.decodeIfPresent(ActionLabels.self, forKey: .actions) ?? d.actions
        }
    }

    struct SoundConfig: Codable {
        var voiceFile: String?
        var defaultVolume: Float
        var pitchRange: [Double]

        static let `default` = SoundConfig(voiceFile: nil, defaultVolume: 0.72, pitchRange: [0.96, 1.05])

        var pitchClosedRange: ClosedRange<Float> {
            let lo = Float(pitchRange.first ?? 0.96)
            let hi = Float(pitchRange.count >= 2 ? pitchRange[1] : Double(lo))
            return min(lo, hi)...max(lo, hi)
        }

        init(voiceFile: String? = nil, defaultVolume: Float = 0.72, pitchRange: [Double] = [0.96, 1.05]) {
            self.voiceFile = voiceFile
            self.defaultVolume = defaultVolume
            self.pitchRange = pitchRange
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            let d = SoundConfig.default
            voiceFile = try c.decodeIfPresent(String.self, forKey: .voiceFile)
            defaultVolume = try c.decodeIfPresent(Float.self, forKey: .defaultVolume) ?? d.defaultVolume
            pitchRange = try c.decodeIfPresent([Double].self, forKey: .pitchRange) ?? d.pitchRange
        }
    }

    struct CapabilitiesConfig: Codable {
        var windowPerch: Bool
        var wallClimb: Bool
        var groom: Bool
        var belly: Bool
        var tablet: Bool
        var sleepZzzVariants: [String]

        static let `default` = CapabilitiesConfig(
            windowPerch: true,
            wallClimb: false,
            groom: true,
            belly: true,
            tablet: false,
            sleepZzzVariants: ["sleep"]
        )

        init(
            windowPerch: Bool = true,
            wallClimb: Bool = false,
            groom: Bool = true,
            belly: Bool = true,
            tablet: Bool = false,
            sleepZzzVariants: [String] = ["sleep"]
        ) {
            self.windowPerch = windowPerch
            self.wallClimb = wallClimb
            self.groom = groom
            self.belly = belly
            self.tablet = tablet
            self.sleepZzzVariants = sleepZzzVariants
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            let d = CapabilitiesConfig.default
            windowPerch = try c.decodeIfPresent(Bool.self, forKey: .windowPerch) ?? d.windowPerch
            wallClimb = try c.decodeIfPresent(Bool.self, forKey: .wallClimb) ?? d.wallClimb
            groom = try c.decodeIfPresent(Bool.self, forKey: .groom) ?? d.groom
            belly = try c.decodeIfPresent(Bool.self, forKey: .belly) ?? d.belly
            tablet = try c.decodeIfPresent(Bool.self, forKey: .tablet) ?? d.tablet
            sleepZzzVariants = try c.decodeIfPresent([String].self, forKey: .sleepZzzVariants) ?? d.sleepZzzVariants
        }
    }

    struct BehaviorConfig: Codable {
        var baseWalkSpeed: Double
        var baseRunSpeed: Double
        var sleepPressureBias: Double
        var crepuscularHours: [[Int]]
        var sleepDurations: SleepDurations
        var weights: Weights

        struct SleepDurations: Codable {
            var active: [Double]
            var midday: [Double]
            var lateNight: [Double]

            static let `default` = SleepDurations(
                active: [85, 165],
                midday: [105, 210],
                lateNight: [135, 240]
            )

            func range(for values: [Double], fallback: ClosedRange<TimeInterval>) -> ClosedRange<TimeInterval> {
                guard values.count >= 2 else { return fallback }
                let lo = max(10, values[0])
                let hi = max(lo, values[1])
                return lo...hi
            }

            init(active: [Double] = [85, 165], midday: [Double] = [105, 210], lateNight: [Double] = [135, 240]) {
                self.active = active
                self.midday = midday
                self.lateNight = lateNight
            }

            init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                let d = SleepDurations.default
                active = try c.decodeIfPresent([Double].self, forKey: .active) ?? d.active
                midday = try c.decodeIfPresent([Double].self, forKey: .midday) ?? d.midday
                lateNight = try c.decodeIfPresent([Double].self, forKey: .lateNight) ?? d.lateNight
            }
        }

        struct Weights: Codable {
            var idle: Double
            var perch: Double
            var jumpUpActive: Double
            var jumpUpDefault: Double
            var groom: Double
            var belly: Double
            var walk: Double
            var runActive: Double
            var runMidday: Double
            var runLateNight: Double
            var tabletActive: Double
            var tabletDefault: Double

            static let `default` = Weights(
                idle: 0.18,
                perch: 0.34,
                jumpUpActive: 0.34,
                jumpUpDefault: 0.24,
                groom: 0.18,
                belly: 0.12,
                walk: 0.28,
                runActive: 0.14,
                runMidday: 0.03,
                runLateNight: 0.01,
                tabletActive: 0.14,
                tabletDefault: 0.10
            )

            init(
                idle: Double = 0.18,
                perch: Double = 0.34,
                jumpUpActive: Double = 0.34,
                jumpUpDefault: Double = 0.24,
                groom: Double = 0.18,
                belly: Double = 0.12,
                walk: Double = 0.28,
                runActive: Double = 0.14,
                runMidday: Double = 0.03,
                runLateNight: Double = 0.01,
                tabletActive: Double = 0.14,
                tabletDefault: Double = 0.10
            ) {
                self.idle = idle
                self.perch = perch
                self.jumpUpActive = jumpUpActive
                self.jumpUpDefault = jumpUpDefault
                self.groom = groom
                self.belly = belly
                self.walk = walk
                self.runActive = runActive
                self.runMidday = runMidday
                self.runLateNight = runLateNight
                self.tabletActive = tabletActive
                self.tabletDefault = tabletDefault
            }

            init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                let d = Weights.default
                idle = try c.decodeIfPresent(Double.self, forKey: .idle) ?? d.idle
                perch = try c.decodeIfPresent(Double.self, forKey: .perch) ?? d.perch
                jumpUpActive = try c.decodeIfPresent(Double.self, forKey: .jumpUpActive) ?? d.jumpUpActive
                jumpUpDefault = try c.decodeIfPresent(Double.self, forKey: .jumpUpDefault) ?? d.jumpUpDefault
                groom = try c.decodeIfPresent(Double.self, forKey: .groom) ?? d.groom
                belly = try c.decodeIfPresent(Double.self, forKey: .belly) ?? d.belly
                walk = try c.decodeIfPresent(Double.self, forKey: .walk) ?? d.walk
                runActive = try c.decodeIfPresent(Double.self, forKey: .runActive) ?? d.runActive
                runMidday = try c.decodeIfPresent(Double.self, forKey: .runMidday) ?? d.runMidday
                runLateNight = try c.decodeIfPresent(Double.self, forKey: .runLateNight) ?? d.runLateNight
                tabletActive = try c.decodeIfPresent(Double.self, forKey: .tabletActive) ?? d.tabletActive
                tabletDefault = try c.decodeIfPresent(Double.self, forKey: .tabletDefault) ?? d.tabletDefault
            }
        }

        static let `default` = BehaviorConfig(
            baseWalkSpeed: 82,
            baseRunSpeed: 215,
            sleepPressureBias: 0.0,
            crepuscularHours: [[7, 10], [19, 23]],
            sleepDurations: .default,
            weights: .default
        )

        func isActiveHour(_ hour: Int) -> Bool {
            for span in crepuscularHours where span.count >= 2 {
                if hour >= span[0] && hour <= span[1] { return true }
            }
            return false
        }

        init(
            baseWalkSpeed: Double = 82,
            baseRunSpeed: Double = 215,
            sleepPressureBias: Double = 0.0,
            crepuscularHours: [[Int]] = [[7, 10], [19, 23]],
            sleepDurations: SleepDurations = .default,
            weights: Weights = .default
        ) {
            self.baseWalkSpeed = baseWalkSpeed
            self.baseRunSpeed = baseRunSpeed
            self.sleepPressureBias = sleepPressureBias
            self.crepuscularHours = crepuscularHours
            self.sleepDurations = sleepDurations
            self.weights = weights
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            let d = BehaviorConfig.default
            baseWalkSpeed = try c.decodeIfPresent(Double.self, forKey: .baseWalkSpeed) ?? d.baseWalkSpeed
            baseRunSpeed = try c.decodeIfPresent(Double.self, forKey: .baseRunSpeed) ?? d.baseRunSpeed
            sleepPressureBias = try c.decodeIfPresent(Double.self, forKey: .sleepPressureBias) ?? d.sleepPressureBias
            crepuscularHours = try c.decodeIfPresent([[Int]].self, forKey: .crepuscularHours) ?? d.crepuscularHours
            sleepDurations = try c.decodeIfPresent(SleepDurations.self, forKey: .sleepDurations) ?? d.sleepDurations
            weights = try c.decodeIfPresent(Weights.self, forKey: .weights) ?? d.weights
        }
    }

    struct RenderingConfig: Codable {
        var defaultFacing: String
        var defaultGroundHang: Double
        var fullHeightClips: [String]
        var fullHeightOffsetY: Double
        var fullHeightRootMotionMult: [String: Double]
        var walkSecondarySeamTime: Double?
        var runStrideCount: Int?
        var lightingSubjectMaxX: [String: Double]
        var poseScales: [String: Double]
        var poseHangs: [String: Double]
        var clipScales: [String: Double]
        var clipOffsetsY: [String: Double]
        var clipScaleCurves: [String: [[Double]]]
        var clipOffsetYCurves: [String: [[Double]]]
        var clipHangCurves: [String: [[Double]]]

        static let `default` = RenderingConfig()

        init(
            defaultFacing: String = "right",
            defaultGroundHang: Double = 0.032,
            fullHeightClips: [String] = [],
            fullHeightOffsetY: Double = -0.070,
            fullHeightRootMotionMult: [String: Double] = [:],
            walkSecondarySeamTime: Double? = nil,
            runStrideCount: Int? = nil,
            lightingSubjectMaxX: [String: Double] = [:],
            poseScales: [String: Double] = [:],
            poseHangs: [String: Double] = [:],
            clipScales: [String: Double] = [:],
            clipOffsetsY: [String: Double] = [:],
            clipScaleCurves: [String: [[Double]]] = [:],
            clipOffsetYCurves: [String: [[Double]]] = [:],
            clipHangCurves: [String: [[Double]]] = [:]
        ) {
            self.defaultFacing = defaultFacing
            self.defaultGroundHang = defaultGroundHang
            self.fullHeightClips = fullHeightClips
            self.fullHeightOffsetY = fullHeightOffsetY
            self.fullHeightRootMotionMult = fullHeightRootMotionMult
            self.walkSecondarySeamTime = walkSecondarySeamTime
            self.runStrideCount = runStrideCount
            self.lightingSubjectMaxX = lightingSubjectMaxX
            self.poseScales = poseScales
            self.poseHangs = poseHangs
            self.clipScales = clipScales
            self.clipOffsetsY = clipOffsetsY
            self.clipScaleCurves = clipScaleCurves
            self.clipOffsetYCurves = clipOffsetYCurves
            self.clipHangCurves = clipHangCurves
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            defaultFacing = try c.decodeIfPresent(String.self, forKey: .defaultFacing) ?? "right"
            defaultGroundHang = try c.decodeIfPresent(Double.self, forKey: .defaultGroundHang) ?? 0.032
            fullHeightClips = try c.decodeIfPresent([String].self, forKey: .fullHeightClips) ?? []
            fullHeightOffsetY = try c.decodeIfPresent(Double.self, forKey: .fullHeightOffsetY) ?? -0.070
            fullHeightRootMotionMult = try c.decodeIfPresent([String: Double].self, forKey: .fullHeightRootMotionMult) ?? [:]
            walkSecondarySeamTime = try c.decodeIfPresent(Double.self, forKey: .walkSecondarySeamTime)
            runStrideCount = try c.decodeIfPresent(Int.self, forKey: .runStrideCount)
            lightingSubjectMaxX = try c.decodeIfPresent([String: Double].self, forKey: .lightingSubjectMaxX) ?? [:]
            poseScales = try c.decodeIfPresent([String: Double].self, forKey: .poseScales) ?? [:]
            poseHangs = try c.decodeIfPresent([String: Double].self, forKey: .poseHangs) ?? [:]
            clipScales = try c.decodeIfPresent([String: Double].self, forKey: .clipScales) ?? [:]
            clipOffsetsY = try c.decodeIfPresent([String: Double].self, forKey: .clipOffsetsY) ?? [:]
            clipScaleCurves = try c.decodeIfPresent([String: [[Double]]].self, forKey: .clipScaleCurves) ?? [:]
            clipOffsetYCurves = try c.decodeIfPresent([String: [[Double]]].self, forKey: .clipOffsetYCurves) ?? [:]
            clipHangCurves = try c.decodeIfPresent([String: [[Double]]].self, forKey: .clipHangCurves) ?? [:]
        }

        func poseScale(for pose: PetPose) -> CGFloat {
            if let exact = poseScales[pose.rawValue] { return CGFloat(exact) }
            if let group = poseScales[pose.manifestGroupKey] { return CGFloat(group) }
            return 1.0
        }

        func poseHang(for pose: PetPose) -> CGFloat {
            if let exact = poseHangs[pose.rawValue] { return CGFloat(exact) }
            if let group = poseHangs[pose.manifestGroupKey] { return CGFloat(group) }
            return CGFloat(defaultGroundHang)
        }

        func isFullHeightClip(_ clipName: String) -> Bool {
            fullHeightClips.contains(clipName)
        }

        func evalScaleCurve(for clipName: String, at u: CGFloat) -> CGFloat? {
            guard let pts = clipScaleCurves[clipName], !pts.isEmpty else { return nil }
            return Self.evalSmoothCurve(pts, at: u)
        }

        func evalOffsetYCurve(for clipName: String, at u: CGFloat) -> CGFloat? {
            guard let pts = clipOffsetYCurves[clipName], !pts.isEmpty else { return nil }
            return Self.evalSmoothCurve(pts, at: u)
        }

        func evalHangCurve(for clipName: String, at u: CGFloat) -> CGFloat? {
            guard let pts = clipHangCurves[clipName], !pts.isEmpty else { return nil }
            return Self.evalSmoothCurve(pts, at: u)
        }

        /// Smooth piecewise cubic Hermite interpolation over `[[u, value], ...]` keyframes.
        static func evalSmoothCurve(_ points: [[Double]], at u: CGFloat) -> CGFloat {
            let valid = points.filter { $0.count >= 2 }
            guard let first = valid.first, let last = valid.last else { return 1.0 }
            let uf = Double(u)
            if uf <= first[0] { return CGFloat(first[1]) }
            if uf >= last[0] { return CGFloat(last[1]) }
            for i in 0..<(valid.count - 1) {
                let u0 = valid[i][0], v0 = valid[i][1]
                let u1 = valid[i + 1][0], v1 = valid[i + 1][1]
                if uf >= u0 && uf <= u1 {
                    let p = (uf - u0) / max(0.0001, u1 - u0)
                    let sm = p * p * (3.0 - 2.0 * p)
                    return CGFloat(v0 + (v1 - v0) * sm)
                }
            }
            return CGFloat(last[1])
        }
    }

    init(
        schemaVersion: Int = 2,
        id: String,
        species: PetSpecies = .cat,
        displayName: String,
        shortName: String? = nil,
        order: Int = 100,
        ui: UIConfig = .default,
        sound: SoundConfig = .default,
        treat: TreatConfig? = nil,
        capabilities: CapabilitiesConfig = .default,
        behavior: BehaviorConfig = .default,
        customActions: [CustomActionConfig] = [],
        rendering: RenderingConfig = .default
    ) {
        self.schemaVersion = schemaVersion
        self.id = id
        self.species = species
        self.displayName = displayName
        self.shortName = shortName ?? displayName
        self.order = order
        self.ui = ui
        self.sound = sound
        self.treat = treat ?? species.defaultTreat
        self.capabilities = capabilities
        self.behavior = behavior
        self.customActions = customActions
        self.rendering = rendering
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try c.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
        id = try c.decode(String.self, forKey: .id)
        species = try c.decodeIfPresent(PetSpecies.self, forKey: .species) ?? .cat
        displayName = try c.decodeIfPresent(String.self, forKey: .displayName) ?? id
        shortName = try c.decodeIfPresent(String.self, forKey: .shortName) ?? displayName
        order = try c.decodeIfPresent(Int.self, forKey: .order) ?? 100
        ui = try c.decodeIfPresent(UIConfig.self, forKey: .ui) ?? .default
        sound = try c.decodeIfPresent(SoundConfig.self, forKey: .sound) ?? .default
        treat = try c.decodeIfPresent(TreatConfig.self, forKey: .treat) ?? species.defaultTreat
        capabilities = try c.decodeIfPresent(CapabilitiesConfig.self, forKey: .capabilities) ?? .default
        behavior = try c.decodeIfPresent(BehaviorConfig.self, forKey: .behavior) ?? .default
        customActions = try c.decodeIfPresent([CustomActionConfig].self, forKey: .customActions) ?? []
        rendering = try c.decodeIfPresent(RenderingConfig.self, forKey: .rendering) ?? .default
    }

    /// Returns v2 declarative `customActions` if defined, or automatically synthesizes legacy v1 cat actions
    /// from `capabilities` / `ui.actions` / `behavior.weights` for 100% backward compatibility.
    var resolvedCustomActions: [CustomActionConfig] {
        if !customActions.isEmpty {
            return customActions
        }
        guard species == .cat else { return [] }
        var out: [CustomActionConfig] = []
        let w = behavior.weights
        if capabilities.groom {
            out.append(CustomActionConfig(
                id: "groom",
                title: ui.actions.groom,
                clip: "groom",
                hub: "seated",
                loop: true,
                durationRange: [10.0, 17.0],
                weight: w.groom,
                allowOnWindow: true,
                allowLateNight: true,
                energyDrainSeconds: 120.0,
                keyEquivalent: "g",
                fallbackPose: "groom",
                requiresClip: false,
                variants: [
                    .init(clip: "groom", hub: "seated", weight: 0.40),
                    .init(clip: "groom_slouch", hub: "lying", weight: 0.35),
                    .init(clip: "groom_butt", hub: "lying", weight: 0.25, chainToSleepVariant: "sleep_side", chainProbability: 0.60)
                ]
            ))
        }
        if capabilities.belly {
            out.append(CustomActionConfig(
                id: "belly",
                title: ui.actions.belly,
                clip: "belly",
                hub: "lying",
                loop: true,
                durationRange: [9.0, 16.0],
                weight: w.belly,
                allowOnWindow: true,
                allowLateNight: true,
                energyDrainSeconds: 120.0,
                keyEquivalent: "b",
                fallbackPose: "belly",
                requiresClip: false
            ))
        }
        if capabilities.tablet {
            out.append(CustomActionConfig(
                id: "ipad",
                title: ui.actions.tablet,
                clip: "ipad",
                hub: "seated",
                loop: true,
                durationRange: [16.0, 28.0],
                weight: w.tabletDefault,
                activeWeight: w.tabletActive,
                allowOnWindow: false,
                allowLateNight: false,
                energyDrainSeconds: 170.0,
                keyEquivalent: "i",
                fallbackPose: "idle",
                requiresClip: true
            ))
        }
        return out
    }
}

struct PetPack: Equatable {
    let id: String
    let rootURL: URL
    let clipsDir: URL
    let spritesDir: URL
    let soundsDir: URL
    let manifest: PetPackManifest
    let isUserPack: Bool
    let isVisitorCache: Bool

    init(
        id: String,
        rootURL: URL,
        clipsDir: URL,
        spritesDir: URL,
        soundsDir: URL,
        manifest: PetPackManifest,
        isUserPack: Bool,
        isVisitorCache: Bool = false
    ) {
        self.id = id
        self.rootURL = rootURL
        self.clipsDir = clipsDir
        self.spritesDir = spritesDir
        self.soundsDir = soundsDir
        self.manifest = manifest
        self.isUserPack = isUserPack
        self.isVisitorCache = isVisitorCache
    }

    static func == (lhs: PetPack, rhs: PetPack) -> Bool {
        lhs.id == rhs.id && lhs.rootURL == rhs.rootURL
    }
}

/// Discovers and manages all bundled, user-installed, and visitor-cached Pet Packs dynamically.
/// Drop any `<pack-id>/` directory into `~/Library/Application Support/PawMate/Pets/`
/// with `manifest.json`, `Clips/`, `Sprites/`, `Sounds/` — zero code changes required!
/// Packs synced automatically from visiting friends are isolated in `VisitorCache/` so they
/// never clutter the host's own resident pet picker menu.
final class PetPackStore {
    static let shared = PetPackStore()
    static let syncFingerprintFilename = ".sync_fingerprint"

    private(set) var packs: [PetPack] = []
    private var packsByID: [String: PetPack] = [:]
    private var visitorPacksByID: [String: PetPack] = [:]
    private var fingerprintCache: [String: (fingerprint: String, totalBytes: Int)] = [:]

    let userPetsDirectory: URL
    let visitorCacheDirectory: URL
    private let legacyUserPetsDirectory: URL

    /// Maps legacy `PetSkin` / retired pack IDs (`default` / `pigHat` / `zhumi-pighat`) to canonical Pet Pack IDs.
    private static let legacyIDAliases: [String: String] = [
        "default": "zhumi",
        "pigHat": "zhumi",
        "zhumi-pighat": "zhumi"
    ]

    private init() {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        self.userPetsDirectory = appSupport.appendingPathComponent("PawMate/Pets", isDirectory: true)
        self.visitorCacheDirectory = appSupport.appendingPathComponent("PawMate/VisitorCache", isDirectory: true)
        self.legacyUserPetsDirectory = appSupport.appendingPathComponent("ZhumiPet/Pets", isDirectory: true)
        try? FileManager.default.createDirectory(at: userPetsDirectory, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: visitorCacheDirectory, withIntermediateDirectories: true)
        reload()
    }

    /// All loaded packs (resident bundled/user packs PLUS cached visitor packs) for asset stores.
    var allLoadedPacks: [PetPack] {
        var out = packs
        for (id, vPack) in visitorPacksByID where packsByID[id] == nil {
            out.append(vPack)
        }
        return out
    }

    var defaultPack: PetPack {
        if let zhumi = packsByID["zhumi"] { return zhumi }
        if let first = packs.first { return first }
        let fallbackURL = userPetsDirectory.appendingPathComponent("zhumi", isDirectory: true)
        return PetPack(
            id: "zhumi",
            rootURL: fallbackURL,
            clipsDir: fallbackURL.appendingPathComponent("Clips", isDirectory: true),
            spritesDir: fallbackURL.appendingPathComponent("Sprites", isDirectory: true),
            soundsDir: fallbackURL.appendingPathComponent("Sounds", isDirectory: true),
            manifest: PetPackManifest(id: "zhumi", displayName: "🐱 猪咪", shortName: "猪咪", order: 0),
            isUserPack: false
        )
    }

    func resolveID(_ rawID: String) -> String {
        Self.legacyIDAliases[rawID] ?? rawID
    }

    func pack(id: String) -> PetPack {
        let resolved = resolveID(id)
        return packsByID[resolved] ?? visitorPacksByID[resolved] ?? defaultPack
    }

    /// Returns true if the host can already render `rawID` cleanly without requesting a TCP pack sync.
    /// - Bundled / user-installed resident packs always count as locally available (never overwritten by visitors).
    /// - Visitor-cached packs count as available when present and matching the visitor's fingerprint (if provided).
    func hasPackAvailableForVisitor(id rawID: String, fingerprint: String? = nil) -> Bool {
        let resolved = resolveID(rawID)
        if packsByID[resolved] != nil {
            return true
        }
        guard let cached = visitorPacksByID[resolved] else {
            return false
        }
        guard let expected = fingerprint, !expected.isEmpty else {
            return true
        }
        let stored = storedSyncFingerprint(at: cached.rootURL)
        return stored == expected
    }

    func storedSyncFingerprint(at rootURL: URL) -> String? {
        let url = rootURL.appendingPathComponent(Self.syncFingerprintFilename)
        guard let raw = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Returns a deterministic content fingerprint + byte size for any local PetPack (cached per root path).
    func packFingerprint(for pack: PetPack) -> (fingerprint: String, totalBytes: Int) {
        let cacheKey = "\(pack.id)::\(pack.rootURL.path)"
        if let hit = fingerprintCache[cacheKey] {
            return hit
        }
        let computed = Self.computeDirectoryFingerprint(at: pack.rootURL)
        fingerprintCache[cacheKey] = computed
        return computed
    }

    static func computeDirectoryFingerprint(at rootURL: URL) -> (fingerprint: String, totalBytes: Int) {
        let fm = FileManager.default
        var entries: [(rel: String, url: URL, size: Int)] = []

        let manifestURL = rootURL.appendingPathComponent("manifest.json")
        if let attrs = try? fm.attributesOfItem(atPath: manifestURL.path),
           let sz = attrs[.size] as? Int {
            entries.append(("manifest.json", manifestURL, sz))
        }
        let subdirs: [(name: String, exts: Set<String>)] = [
            ("Clips", ["mov"]),
            ("Sprites", ["png"]),
            ("Sounds", ["m4a", "wav", "mp3", "aiff", "caf"])
        ]
        for sub in subdirs {
            let dir = rootURL.appendingPathComponent(sub.name, isDirectory: true)
            guard let files = try? fm.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
                options: [.skipsHiddenFiles]
            ) else { continue }
            for file in files {
                let ext = file.pathExtension.lowercased()
                guard sub.exts.contains(ext) else { continue }
                let vals = try? file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
                guard vals?.isRegularFile == true, let sz = vals?.fileSize else { continue }
                entries.append(("\(sub.name)/\(file.lastPathComponent)", file, sz))
            }
        }
        entries.sort { $0.rel < $1.rel }

        var hasher = SHA256()
        var total = 0
        for item in entries {
            total += item.size
            hasher.update(data: Data("\(item.rel):\(item.size):".utf8))
            if let data = try? Data(contentsOf: item.url, options: [.mappedIfSafe]) {
                let fileDigest = SHA256.hash(data: data)
                hasher.update(data: Data(fileDigest))
            }
            hasher.update(data: Data("\n".utf8))
        }
        let digest = hasher.finalize()
        let hex = digest.prefix(8).map { String(format: "%02x", $0) }.joined()
        return (hex, total)
    }

    /// Hot-registers a freshly synced visitor pack into `VisitorCache/` without reloading or interrupting resident packs!
    @discardableResult
    func registerVisitorPack(at dirURL: URL, fingerprint: String) -> PetPack? {
        guard let loaded = Self.loadPackDirectory(at: dirURL, isUser: false, isVisitorCache: true) else {
            return nil
        }
        // Touch directory mtime for LRU pruning
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: dirURL.path)
        visitorPacksByID[loaded.id] = loaded
        fingerprintCache.removeValue(forKey: "\(loaded.id)::\(dirURL.path)")
        ClipStore.shared.loadPack(loaded)
        SpriteStore.shared.loadPack(loaded)
        SoundPlayer.shared.loadPack(loaded)
        pruneVisitorCache(maxCount: 12, keeping: loaded.id)
        NSLog("[PawMate] PetPackStore hot-registered visitor pack '\(loaded.id)' (fp=\(fingerprint))")
        return loaded
    }

    func pruneVisitorCache(maxCount: Int = 12, keeping keepID: String) {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: visitorCacheDirectory,
            includingPropertiesForKeys: [.isDirectoryKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return }

        let dirs = entries.compactMap { url -> (url: URL, id: String, date: Date)? in
            let vals = try? url.resourceValues(forKeys: [.isDirectoryKey, .contentModificationDateKey])
            guard vals?.isDirectory == true else { return nil }
            let id = url.lastPathComponent
            guard !id.hasPrefix(".staging-") else { return nil }
            return (url, id, vals?.contentModificationDate ?? .distantPast)
        }.sorted { $0.date > $1.date }

        guard dirs.count > maxCount else { return }
        for item in dirs.dropFirst(maxCount) where item.id != keepID {
            try? fm.removeItem(at: item.url)
            visitorPacksByID.removeValue(forKey: item.id)
        }
    }

    func nextPack(after id: String) -> PetPack {
        guard packs.count > 1 else { return pack(id: id) }
        let resolved = resolveID(id)
        if let idx = packs.firstIndex(where: { $0.id == resolved }) {
            return packs[(idx + 1) % packs.count]
        }
        return defaultPack
    }

    private static func loadPackDirectory(at dirURL: URL, isUser: Bool, isVisitorCache: Bool) -> PetPack? {
        let fm = FileManager.default
        let folderID = dirURL.lastPathComponent
        let manifestURL = dirURL.appendingPathComponent("manifest.json")
        let clipsDir = dirURL.appendingPathComponent("Clips", isDirectory: true)
        let spritesDir = dirURL.appendingPathComponent("Sprites", isDirectory: true)
        let soundsDir = dirURL.appendingPathComponent("Sounds", isDirectory: true)

        let hasManifest = fm.fileExists(atPath: manifestURL.path)
        let hasAssets = fm.fileExists(atPath: clipsDir.path) || fm.fileExists(atPath: spritesDir.path)
        guard hasManifest || hasAssets else { return nil }

        let decoder = JSONDecoder()
        let manifest: PetPackManifest
        if hasManifest, let data = try? Data(contentsOf: manifestURL) {
            do {
                manifest = try decoder.decode(PetPackManifest.self, from: data)
            } catch {
                NSLog("[PawMate] Failed decoding manifest at \(manifestURL.path): \(error)")
                manifest = PetPackManifest(id: folderID, displayName: folderID)
            }
        } else {
            manifest = PetPackManifest(id: folderID, displayName: folderID)
        }

        return PetPack(
            id: manifest.id,
            rootURL: dirURL,
            clipsDir: clipsDir,
            spritesDir: spritesDir,
            soundsDir: soundsDir,
            manifest: manifest,
            isUserPack: isUser,
            isVisitorCache: isVisitorCache
        )
    }

    func reload() {
        let fm = FileManager.default
        var discovered: [String: PetPack] = [:]
        var discoveredVisitorCache: [String: PetPack] = [:]
        fingerprintCache.removeAll()

        var searchRoots: [(url: URL, isUser: Bool)] = []

        // 1. Official bundled packs inside PawMate.app (authoritative so stale user drop-ins of
        //    pre-bundled IDs like `bagel`/`songshu` NEVER silently shadow app updates!)
        if let appPets = Bundle.main.resourceURL?.appendingPathComponent("Pets", isDirectory: true),
           fm.fileExists(atPath: appPets.path) {
            searchRoots.append((appPets, false))
        } else {
            // 2. Non-fatal local dev fallback when running directly via `swift run` outside an .app bundle
            let devCandidates: [URL] = [
                URL(fileURLWithPath: fm.currentDirectoryPath, isDirectory: true)
                    .appendingPathComponent("Sources/PawMate/Resources/Pets", isDirectory: true)
            ] + Self.ancestorDevPetsCandidates(from: Bundle.main.executableURL)
            for candidate in devCandidates where fm.fileExists(atPath: candidate.path) {
                searchRoots.append((candidate, false))
                break
            }
        }

        // 3. Custom user drop-in pet packs (new pack IDs not already bundled in the app)
        searchRoots.append((userPetsDirectory, true))
        searchRoots.append((legacyUserPetsDirectory, true))

        for (root, isUser) in searchRoots {
            guard let entries = try? fm.contentsOfDirectory(
                at: root,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            ) else { continue }

            for dirURL in entries {
                let isDir = (try? dirURL.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                guard isDir, let loaded = Self.loadPackDirectory(at: dirURL, isUser: isUser, isVisitorCache: false) else { continue }
                // Highest-priority root wins (bundled official pack wins over stale user copy of same built-in ID).
                guard discovered[loaded.id] == nil else { continue }
                discovered[loaded.id] = loaded
            }
        }

        // Also scan previously synced visiting packs in VisitorCache/ (kept isolated from resident `packs`!)
        if let cacheEntries = try? fm.contentsOfDirectory(
            at: visitorCacheDirectory,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) {
            for dirURL in cacheEntries {
                let isDir = (try? dirURL.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                guard isDir, !dirURL.lastPathComponent.hasPrefix(".staging-") else { continue }
                guard let loaded = Self.loadPackDirectory(at: dirURL, isUser: false, isVisitorCache: true) else { continue }
                discoveredVisitorCache[loaded.id] = loaded
            }
        }

        packs = discovered.values.sorted { lhs, rhs in
            if lhs.manifest.order != rhs.manifest.order {
                return lhs.manifest.order < rhs.manifest.order
            }
            return lhs.manifest.displayName.localizedStandardCompare(rhs.manifest.displayName) == .orderedAscending
        }
        packsByID = discovered
        visitorPacksByID = discoveredVisitorCache
        let cacheNote = discoveredVisitorCache.isEmpty ? "" : " + \(discoveredVisitorCache.count) visitor-cached (\(discoveredVisitorCache.keys.sorted().joined(separator: ", ")))"
        NSLog("[PawMate] PetPackStore discovered \(packs.count) pet pack(s): \(packs.map(\.id).joined(separator: ", "))\(cacheNote)")
    }

    /// Walks up from a local `.build/.../PawMate` executable to find `Sources/PawMate/Resources/Pets`
    /// when developers run via `swift run` without assembling a `.app` bundle. Never uses `Bundle.module`.
    private static func ancestorDevPetsCandidates(from executableURL: URL?) -> [URL] {
        guard var cursor = executableURL?.resolvingSymlinksInPath().deletingLastPathComponent() else {
            return []
        }
        var results: [URL] = []
        for _ in 0..<6 {
            results.append(cursor.appendingPathComponent("Sources/PawMate/Resources/Pets", isDirectory: true))
            let parent = cursor.deletingLastPathComponent()
            if parent.path == cursor.path { break }
            cursor = parent
        }
        return results
    }
}
