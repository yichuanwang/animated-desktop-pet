import AppKit
import Foundation

// MARK: - Standard Pet Pack Specification (v1)
//
// Any animal or character can be added with ZERO Swift code changes by creating a folder:
//   ~/Library/Application Support/ZhumiPet/Pets/<pack-id>/   (user drop-in, highest priority)
//   or Sources/ZhumiPet/Resources/Pets/<pack-id>/            (bundled)
// containing:
//   - manifest.json  (metadata, UI labels, capabilities, behavior weights, rendering curves)
//   - Clips/         (optional transparent HEVC-with-Alpha `.mov` clips + `<from>_to_<to>.mov` bridges)
//   - Sprites/       (transparent `.png` sprites — at minimum `idle.png`, plus optional `fall.png`, `jump_up.png`, etc.)
//   - Sounds/        (optional pet voice file, e.g. `voice.m4a` / `meow.m4a` / `bark.wav`)

struct PetPackManifest: Codable {
    var schemaVersion: Int
    var id: String
    var displayName: String
    var shortName: String
    var order: Int
    var ui: UIConfig
    var sound: SoundConfig
    var capabilities: CapabilitiesConfig
    var behavior: BehaviorConfig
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
                speak: "🗣️ 叫一声",
                perch: "🪟 趴窗口",
                walk: "🐾 散步",
                run: "💨 跑酷",
                nap: "😴 打盹",
                groom: "🛁 理毛",
                belly: "💗 翻肚皮",
                tablet: "📱 刷平板"
            )

            init(
                speak: String = "🗣️ 叫一声",
                perch: String = "🪟 趴窗口",
                walk: String = "🐾 散步",
                run: String = "💨 跑酷",
                nap: String = "😴 打盹",
                groom: String = "🛁 理毛",
                belly: String = "💗 翻肚皮",
                tablet: String = "📱 刷平板"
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
        var defaultGroundHang: Double
        var fullHeightClips: [String]
        var fullHeightOffsetY: Double
        var fullHeightRootMotionMult: [String: Double]
        var walkSecondarySeamTime: Double?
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
            defaultGroundHang: Double = 0.032,
            fullHeightClips: [String] = [],
            fullHeightOffsetY: Double = -0.070,
            fullHeightRootMotionMult: [String: Double] = [:],
            walkSecondarySeamTime: Double? = nil,
            lightingSubjectMaxX: [String: Double] = [:],
            poseScales: [String: Double] = [:],
            poseHangs: [String: Double] = [:],
            clipScales: [String: Double] = [:],
            clipOffsetsY: [String: Double] = [:],
            clipScaleCurves: [String: [[Double]]] = [:],
            clipOffsetYCurves: [String: [[Double]]] = [:],
            clipHangCurves: [String: [[Double]]] = [:]
        ) {
            self.defaultGroundHang = defaultGroundHang
            self.fullHeightClips = fullHeightClips
            self.fullHeightOffsetY = fullHeightOffsetY
            self.fullHeightRootMotionMult = fullHeightRootMotionMult
            self.walkSecondarySeamTime = walkSecondarySeamTime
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
            defaultGroundHang = try c.decodeIfPresent(Double.self, forKey: .defaultGroundHang) ?? 0.032
            fullHeightClips = try c.decodeIfPresent([String].self, forKey: .fullHeightClips) ?? []
            fullHeightOffsetY = try c.decodeIfPresent(Double.self, forKey: .fullHeightOffsetY) ?? -0.070
            fullHeightRootMotionMult = try c.decodeIfPresent([String: Double].self, forKey: .fullHeightRootMotionMult) ?? [:]
            walkSecondarySeamTime = try c.decodeIfPresent(Double.self, forKey: .walkSecondarySeamTime)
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
        schemaVersion: Int = 1,
        id: String,
        displayName: String,
        shortName: String? = nil,
        order: Int = 100,
        ui: UIConfig = .default,
        sound: SoundConfig = .default,
        capabilities: CapabilitiesConfig = .default,
        behavior: BehaviorConfig = .default,
        rendering: RenderingConfig = .default
    ) {
        self.schemaVersion = schemaVersion
        self.id = id
        self.displayName = displayName
        self.shortName = shortName ?? displayName
        self.order = order
        self.ui = ui
        self.sound = sound
        self.capabilities = capabilities
        self.behavior = behavior
        self.rendering = rendering
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try c.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
        id = try c.decode(String.self, forKey: .id)
        displayName = try c.decodeIfPresent(String.self, forKey: .displayName) ?? id
        shortName = try c.decodeIfPresent(String.self, forKey: .shortName) ?? displayName
        order = try c.decodeIfPresent(Int.self, forKey: .order) ?? 100
        ui = try c.decodeIfPresent(UIConfig.self, forKey: .ui) ?? .default
        sound = try c.decodeIfPresent(SoundConfig.self, forKey: .sound) ?? .default
        capabilities = try c.decodeIfPresent(CapabilitiesConfig.self, forKey: .capabilities) ?? .default
        behavior = try c.decodeIfPresent(BehaviorConfig.self, forKey: .behavior) ?? .default
        rendering = try c.decodeIfPresent(RenderingConfig.self, forKey: .rendering) ?? .default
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

    static func == (lhs: PetPack, rhs: PetPack) -> Bool {
        lhs.id == rhs.id && lhs.rootURL == rhs.rootURL
    }
}

/// Discovers and manages all bundled and user-installed Pet Packs dynamically.
/// Drop any `<pack-id>/` directory into `~/Library/Application Support/ZhumiPet/Pets/`
/// with `manifest.json`, `Clips/`, `Sprites/`, `Sounds/` — zero code changes required!
final class PetPackStore {
    static let shared = PetPackStore()

    private(set) var packs: [PetPack] = []
    private var packsByID: [String: PetPack] = [:]

    let userPetsDirectory: URL

    /// Maps legacy `PetSkin` raw values (`default` / `pigHat`) to canonical Pet Pack IDs.
    private static let legacyIDAliases: [String: String] = [
        "default": "zhumi",
        "pigHat": "zhumi-pighat"
    ]

    private init() {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        self.userPetsDirectory = appSupport.appendingPathComponent("ZhumiPet/Pets", isDirectory: true)
        try? FileManager.default.createDirectory(at: userPetsDirectory, withIntermediateDirectories: true)
        reload()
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
        return packsByID[resolved] ?? defaultPack
    }

    func nextPack(after id: String) -> PetPack {
        guard packs.count > 1 else { return pack(id: id) }
        let resolved = resolveID(id)
        if let idx = packs.firstIndex(where: { $0.id == resolved }) {
            return packs[(idx + 1) % packs.count]
        }
        return defaultPack
    }

    func reload() {
        let fm = FileManager.default
        var discovered: [String: PetPack] = [:]

        var searchRoots: [(url: URL, isUser: Bool)] = [
            (userPetsDirectory, true)
        ]

        // 1. Standard standalone macOS .app bundle: Contents/Resources/Pets (safe on every Mac, zero SwiftPM Bundle.module!)
        if let appPets = Bundle.main.resourceURL?.appendingPathComponent("Pets", isDirectory: true),
           fm.fileExists(atPath: appPets.path) {
            searchRoots.append((appPets, false))
        } else {
            // 2. Non-fatal local dev fallback when running directly via `swift run` outside an .app bundle
            let devCandidates: [URL] = [
                URL(fileURLWithPath: fm.currentDirectoryPath, isDirectory: true)
                    .appendingPathComponent("Sources/ZhumiPet/Resources/Pets", isDirectory: true)
            ] + Self.ancestorDevPetsCandidates(from: Bundle.main.executableURL)
            for candidate in devCandidates where fm.fileExists(atPath: candidate.path) {
                searchRoots.append((candidate, false))
                break
            }
        }

        let decoder = JSONDecoder()
        for (root, isUser) in searchRoots {
            guard let entries = try? fm.contentsOfDirectory(
                at: root,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            ) else { continue }

            for dirURL in entries {
                let isDir = (try? dirURL.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                guard isDir else { continue }

                let folderID = dirURL.lastPathComponent
                let manifestURL = dirURL.appendingPathComponent("manifest.json")
                let clipsDir = dirURL.appendingPathComponent("Clips", isDirectory: true)
                let spritesDir = dirURL.appendingPathComponent("Sprites", isDirectory: true)
                let soundsDir = dirURL.appendingPathComponent("Sounds", isDirectory: true)

                // A directory is a valid Pet Pack if it contains `manifest.json`, `Clips/`, or `Sprites/`.
                let hasManifest = fm.fileExists(atPath: manifestURL.path)
                let hasAssets = fm.fileExists(atPath: clipsDir.path) || fm.fileExists(atPath: spritesDir.path)
                guard hasManifest || hasAssets else { continue }

                let manifest: PetPackManifest
                if hasManifest, let data = try? Data(contentsOf: manifestURL) {
                    do {
                        manifest = try decoder.decode(PetPackManifest.self, from: data)
                    } catch {
                        NSLog("[ZhumiPet] Failed decoding manifest at \(manifestURL.path): \(error)")
                        manifest = PetPackManifest(id: folderID, displayName: folderID)
                    }
                } else {
                    manifest = PetPackManifest(id: folderID, displayName: folderID)
                }

                // Highest-priority root wins (user pack overrides bundled pack with same id).
                guard discovered[manifest.id] == nil else { continue }

                discovered[manifest.id] = PetPack(
                    id: manifest.id,
                    rootURL: dirURL,
                    clipsDir: clipsDir,
                    spritesDir: spritesDir,
                    soundsDir: soundsDir,
                    manifest: manifest,
                    isUserPack: isUser
                )
            }
        }

        packs = discovered.values.sorted { lhs, rhs in
            if lhs.manifest.order != rhs.manifest.order {
                return lhs.manifest.order < rhs.manifest.order
            }
            return lhs.manifest.displayName.localizedStandardCompare(rhs.manifest.displayName) == .orderedAscending
        }
        packsByID = discovered
        NSLog("[ZhumiPet] PetPackStore discovered \(packs.count) pet pack(s): \(packs.map(\.id).joined(separator: ", "))")
    }

    /// Walks up from a local `.build/.../ZhumiPet` executable to find `Sources/ZhumiPet/Resources/Pets`
    /// when developers run via `swift run` without assembling a `.app` bundle. Never uses `Bundle.module`.
    private static func ancestorDevPetsCandidates(from executableURL: URL?) -> [URL] {
        guard var cursor = executableURL?.resolvingSymlinksInPath().deletingLastPathComponent() else {
            return []
        }
        var results: [URL] = []
        for _ in 0..<6 {
            results.append(cursor.appendingPathComponent("Sources/ZhumiPet/Resources/Pets", isDirectory: true))
            let parent = cursor.deletingLastPathComponent()
            if parent.path == cursor.path { break }
            cursor = parent
        }
        return results
    }
}
