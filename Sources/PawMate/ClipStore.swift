import AppKit
import AVFoundation

enum ClipSlot: String, CaseIterable {
    case idle
    case walk
    case run
    case turn
    case groom
    case groomSlouch = "groom_slouch"
    case groomButt = "groom_butt"
    case ipad
    case perch
    case drag
    case fall
    case jumpUp = "jump_up"
    case jumpDown = "jump_down"
    case stepUp = "step_up"
    case stepDown = "step_down"
    case wallClimb = "wall_climb"
    case land
    case landSoft = "land_soft"
    case landHigh = "land_high"
    case landDive = "land_dive"
    case belly
    case sleep
    case sleepSide = "sleep_side"
    case meow
    case petted
    case eatFish = "eat_fish"
}

/// Normalized per-clip Root-Motion velocity curve (`canvasHeight / sec`) embedded directly in `.mov` metadata.
/// Drives horizontal translation strictly from measured planted-paw displacement so feet never skate or drift.
struct RootMotionCurve {
    let samples: [CGFloat]
    let averageSpeed: CGFloat
    let peakSpeed: CGFloat

    init?(samples: [CGFloat]) {
        guard !samples.isEmpty else { return nil }
        self.samples = samples
        self.averageSpeed = samples.reduce(0, +) / CGFloat(samples.count)
        self.peakSpeed = samples.max() ?? 0
    }

    func speed(atProgress progress: Double, looping: Bool) -> CGFloat {
        let n = samples.count
        guard n > 1 else { return samples.first ?? 0 }
        let p: Double
        if looping {
            let m = progress.truncatingRemainder(dividingBy: 1.0)
            p = m < 0 ? m + 1.0 : m
        } else {
            p = min(1.0, max(0.0, progress))
        }
        let pos = p * Double(n) - 0.5
        if looping {
            let i0 = Int(floor(pos))
            let frac = CGFloat(pos - Double(i0))
            let idx0 = ((i0 % n) + n) % n
            let idx1 = (idx0 + 1) % n
            return samples[idx0] + (samples[idx1] - samples[idx0]) * frac
        } else {
            if pos <= 0 { return samples[0] }
            if pos >= Double(n - 1) { return samples[n - 1] }
            let i0 = Int(floor(pos))
            let frac = CGFloat(pos - Double(i0))
            return samples[i0] + (samples[i0 + 1] - samples[i0]) * frac
        }
    }
}

/// Convention-over-configuration transparent video clip store backed by `PetPackStore`.
/// Automatically discovers ALL `*.mov` clips for every Pet Pack:
/// - Built-in & future mode clips: `<modeName>.mov` (e.g. `idle.mov`, `stretch.mov`, `eat.mov`)
/// - Optional transition bridge clips: `<from>_to_<to>.mov` (e.g. `idle_to_walk.mov`, `idle_to_sleep.mov`)
final class ClipStore {
    static let shared = ClipStore()

    private var clipURLs: [String: URL] = [:]
    private var clipDurations: [String: TimeInterval] = [:]
    private var hitMaskSequences: [String: [AlphaHitMask]] = [:]
    private var motionCurves: [String: RootMotionCurve] = [:]
    private let maskQueue = DispatchQueue(label: "com.personal.ZhumiPet.hitMasks", qos: .utility)
    private var reloadGeneration: Int = 0

    private init() {
        reload()
    }

    func reload() {
        reloadGeneration += 1
        let gen = reloadGeneration
        clipURLs.removeAll()
        clipDurations.removeAll()
        hitMaskSequences.removeAll()
        motionCurves.removeAll()

        var pendingRefinement: [(key: String, url: URL, duration: TimeInterval)] = []
        for pack in PetPackStore.shared.allLoadedPacks {
            pendingRefinement.append(contentsOf: indexClips(for: pack))
        }
        NSLog("[PawMate] ClipStore discovered \(clipURLs.count) transparent video clip(s) (\(motionCurves.count) with Root-Motion)")
        scheduleMaskRefinement(pendingRefinement, generation: gen)
    }

    /// Hot-loads or refreshes clips for a single PetPack (e.g. freshly synced visitor pack) without disrupting other packs.
    func loadPack(_ pack: PetPack) {
        let prefix = "\(pack.id)::"
        clipURLs = clipURLs.filter { !$0.key.hasPrefix(prefix) }
        clipDurations = clipDurations.filter { !$0.key.hasPrefix(prefix) }
        hitMaskSequences = hitMaskSequences.filter { !$0.key.hasPrefix(prefix) }
        motionCurves = motionCurves.filter { !$0.key.hasPrefix(prefix) }

        let pending = indexClips(for: pack)
        NSLog("[PawMate] ClipStore hot-loaded \(pending.count) clip(s) for pack '\(pack.id)'")
        scheduleMaskRefinement(pending, generation: reloadGeneration)
    }

    private func indexClips(for pack: PetPack) -> [(key: String, url: URL, duration: TimeInterval)] {
        var pendingRefinement: [(key: String, url: URL, duration: TimeInterval)] = []
        let fm = FileManager.default
        let dir = pack.clipsDir
        guard fm.fileExists(atPath: dir.path),
              let entries = try? fm.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: [.isRegularFileKey],
                options: [.skipsHiddenFiles]
              ) else { return pendingRefinement }

        for fileURL in entries where fileURL.pathExtension.lowercased() == "mov" {
            let clipName = fileURL.deletingPathExtension().lastPathComponent
            let key = cacheKey(name: clipName, packID: pack.id)
            guard clipURLs[key] == nil else { continue }

            clipURLs[key] = fileURL
            let asset = AVURLAsset(url: fileURL)
            let dur = CMTimeGetSeconds(asset.duration)
            let validDur = (dur.isFinite && dur > 0.05) ? dur : 1.0
            if dur.isFinite && dur > 0.05 {
                clipDurations[key] = dur
            }
            if let curve = extractRootMotionCurve(from: asset) {
                motionCurves[key] = curve
            }
            if let mask = Self.extractSampleMask(from: asset, atSeconds: min(0.20, validDur * 0.5)) {
                hitMaskSequences[key] = [mask]
            }
            if validDur > 0.35 {
                pendingRefinement.append((key, fileURL, validDur))
            }
        }
        return pendingRefinement
    }

    private func scheduleMaskRefinement(_ pendingRefinement: [(key: String, url: URL, duration: TimeInterval)], generation gen: Int) {
        guard !pendingRefinement.isEmpty else { return }
        // Refine animated clips to 8 time-indexed silhouettes asynchronously so hit-testing tracks
        // every movement phase (standing -> lying, turning 180°, lunging, etc.) with zero startup delay!
        maskQueue.async { [weak self] in
            var refined: [String: [AlphaHitMask]] = [:]
            for item in pendingRefinement {
                let seq = Self.extractMaskSequence(from: item.url, duration: item.duration, frameCount: 8)
                if !seq.isEmpty {
                    refined[item.key] = seq
                }
            }
            DispatchQueue.main.async {
                guard let self, self.reloadGeneration == gen else { return }
                for (key, seq) in refined {
                    self.hitMaskSequences[key] = seq
                }
            }
        }
    }

    // MARK: - Typed Slot API

    func url(for slot: ClipSlot, packID: String) -> URL? {
        url(named: slot.rawValue, packID: packID)
    }

    func duration(for slot: ClipSlot, packID: String) -> TimeInterval? {
        duration(named: slot.rawValue, packID: packID)
    }

    // MARK: - Extensible String-Keyed & Bridge Transition API

    func url(named name: String, packID: String) -> URL? {
        clipURLs[cacheKey(name: name, packID: packID)]
    }

    func duration(named name: String, packID: String) -> TimeInterval? {
        clipDurations[cacheKey(name: name, packID: packID)]
    }

    /// Discovers optional bridge clips named `<from>_to_<to>.mov` without hardcoding transition enums!
    func transitionClipName(from: String, to: String, packID: String) -> String? {
        guard from != to else { return nil }
        let candidate = "\(from)_to_\(to)"
        return url(named: candidate, packID: packID) != nil ? candidate : nil
    }

    func rootMotionCurve(named name: String, packID: String) -> RootMotionCurve? {
        motionCurves[cacheKey(name: name, packID: packID)]
    }

    /// Returns the peak opaque horizontal reach (`left`, `right` in `0.0...0.5` of canvas width from horizontal center)
    /// measured directly from the clip's alpha masks. Automatically adapts to every built-in and custom Pet Pack
    /// with zero extra video decoding so face-to-face social interactions never overlap bodies.
    func horizontalReach(named name: String, packID: String) -> (left: CGFloat, right: CGFloat) {
        let key = cacheKey(name: name, packID: packID)
        guard let seq = hitMaskSequences[key], !seq.isEmpty else {
            return (left: 0.34, right: 0.34)
        }
        var maxLeft: CGFloat = 0.14
        var maxRight: CGFloat = 0.14
        for mask in seq {
            maxLeft = max(maxLeft, mask.leftReachRatio)
            maxRight = max(maxRight, mask.rightReachRatio)
        }
        return (left: maxLeft, right: maxRight)
    }

    /// Returns instantaneous horizontal ground speed (`pt/s`) scaled to the clip's exact on-screen
    /// `renderedVideoHeight` (`windowHeight * 0.88 * visualScale`), guaranteeing 1:1 zero-slip paw lock!
    func rootMotionSpeed(
        named name: String,
        packID: String,
        atTime time: TimeInterval,
        duration: TimeInterval,
        looping: Bool,
        renderedVideoHeight: CGFloat
    ) -> CGFloat? {
        guard duration > 0.05, let curve = motionCurves[cacheKey(name: name, packID: packID)] else { return nil }
        let vNorm = curve.speed(atProgress: time / duration, looping: looping)
        return vNorm * renderedVideoHeight
    }

    func hitTest(
        clipName: String,
        packID: String,
        progress: Double? = nil,
        normalizedX: CGFloat,
        normalizedYFromBottom: CGFloat,
        flippedX: Bool,
        padNormX: CGFloat = 0,
        padNormY: CGFloat = 0
    ) -> Bool {
        let key = cacheKey(name: clipName, packID: packID)
        let nx = flippedX ? (1.0 - normalizedX) : normalizedX
        guard let seq = hitMaskSequences[key], !seq.isEmpty else {
            let dx = nx - 0.5
            let dy = normalizedYFromBottom - 0.45
            return (dx * dx + dy * dy) < 0.14
        }
        let idx: Int
        if let p = progress, seq.count > 1 {
            let clamped = min(0.9999, max(0.0, p))
            idx = Int(clamped * Double(seq.count))
        } else {
            idx = 0
        }
        return seq[idx].isOpaque(
            normalizedX: nx,
            normalizedYFromBottom: normalizedYFromBottom,
            padNormX: padNormX,
            padNormY: padNormY
        )
    }

    private func cacheKey(name: String, packID: String) -> String {
        "\(packID)::\(name)"
    }

    private func extractRootMotionCurve(from asset: AVURLAsset) -> RootMotionCurve? {
        let candidates = AVMetadataItem.metadataItems(
            from: asset.metadata,
            filteredByIdentifier: .quickTimeMetadataDescription
        ) + asset.commonMetadata
        for item in candidates {
            guard let text = item.stringValue, text.contains("\"rm\""),
                  let data = text.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let nums = obj["rm"] as? [Double], !nums.isEmpty,
                  (nums.max() ?? 0.0) >= 0.05 else {
                continue
            }
            return RootMotionCurve(samples: nums.map { CGFloat(max(0.0, $0)) })
        }
        return nil
    }

    private static func extractMaskSequence(from url: URL, duration: TimeInterval, frameCount: Int) -> [AlphaHitMask] {
        let asset = AVURLAsset(url: url)
        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = CGSize(width: 96, height: 64)
        let tol = CMTime(seconds: 0.08, preferredTimescale: 600)
        gen.requestedTimeToleranceBefore = tol
        gen.requestedTimeToleranceAfter = tol

        var masks: [AlphaHitMask] = []
        masks.reserveCapacity(frameCount)
        for i in 0..<frameCount {
            let frac = (Double(i) + 0.5) / Double(frameCount)
            let t = CMTime(seconds: duration * frac, preferredTimescale: 600)
            if let cg = try? gen.copyCGImage(at: t, actualTime: nil),
               let mask = rasterizeAlphaMask(cgImage: cg) {
                masks.append(mask)
            }
        }
        return masks
    }

    private static func extractSampleMask(from asset: AVURLAsset, atSeconds seconds: TimeInterval) -> AlphaHitMask? {
        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = CGSize(width: 96, height: 64)
        let tol = CMTime(seconds: 0.12, preferredTimescale: 600)
        gen.requestedTimeToleranceBefore = tol
        gen.requestedTimeToleranceAfter = tol
        guard let cg = try? gen.copyCGImage(at: CMTime(seconds: max(0, seconds), preferredTimescale: 600), actualTime: nil) else {
            return nil
        }
        return rasterizeAlphaMask(cgImage: cg)
    }

    private static func rasterizeAlphaMask(cgImage cg: CGImage) -> AlphaHitMask? {
        let w = 96, h = 64
        var data = [UInt8](repeating: 0, count: w * h * 4)
        let cs = CGColorSpaceCreateDeviceRGB()
        let ok = data.withUnsafeMutableBytes { rawBuf -> Bool in
            guard let ctx = CGContext(
                data: rawBuf.baseAddress, width: w, height: h,
                bitsPerComponent: 8, bytesPerRow: w * 4,
                space: cs,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            ctx.interpolationQuality = .low
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard ok else { return nil }
        var pixels = [UInt8](repeating: 0, count: w * h)
        for i in 0..<(w * h) {
            pixels[i] = data[i * 4 + 3] > 64 ? 1 : 0
        }
        return AlphaHitMask(width: w, height: h, pixels: pixels)
    }
}
