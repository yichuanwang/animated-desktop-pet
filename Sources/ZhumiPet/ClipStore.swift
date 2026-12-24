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
    case wallClimb = "wall_climb"
    case land
    case landSoft = "land_soft"
    case landHigh = "land_high"
    case landDive = "land_dive"
    case belly
    case sleep
    case sleepSide = "sleep_side"
    case meow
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
    private var hitMasks: [String: AlphaHitMask] = [:]
    private var motionCurves: [String: RootMotionCurve] = [:]

    private init() {
        reload()
    }

    func reload() {
        clipURLs.removeAll()
        clipDurations.removeAll()
        hitMasks.removeAll()
        motionCurves.removeAll()

        let fm = FileManager.default
        for pack in PetPackStore.shared.packs {
            let dir = pack.clipsDir
            guard fm.fileExists(atPath: dir.path),
                  let entries = try? fm.contentsOfDirectory(
                    at: dir,
                    includingPropertiesForKeys: [.isRegularFileKey],
                    options: [.skipsHiddenFiles]
                  ) else { continue }

            for fileURL in entries where fileURL.pathExtension.lowercased() == "mov" {
                let clipName = fileURL.deletingPathExtension().lastPathComponent
                let key = cacheKey(name: clipName, packID: pack.id)
                guard clipURLs[key] == nil else { continue }

                clipURLs[key] = fileURL
                let asset = AVURLAsset(url: fileURL)
                let dur = CMTimeGetSeconds(asset.duration)
                if dur.isFinite && dur > 0.05 {
                    clipDurations[key] = dur
                }
                if let curve = extractRootMotionCurve(from: asset) {
                    motionCurves[key] = curve
                }
                if let mask = extractSampleMask(from: fileURL) {
                    hitMasks[key] = mask
                }
            }
        }
        NSLog("[ZhumiPet] ClipStore discovered \(clipURLs.count) transparent video clip(s) (\(motionCurves.count) with Root-Motion)")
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

    /// Returns instantaneous horizontal ground speed (`pt/s`) scaled to `windowHeight`,
    /// or `nil` if the clip has no embedded Root-Motion curve.
    func rootMotionSpeed(
        named name: String,
        packID: String,
        atTime time: TimeInterval,
        duration: TimeInterval,
        looping: Bool,
        windowHeight: CGFloat
    ) -> CGFloat? {
        guard duration > 0.05, let curve = motionCurves[cacheKey(name: name, packID: packID)] else { return nil }
        let vNorm = curve.speed(atProgress: time / duration, looping: looping)
        return vNorm * windowHeight
    }

    func hitTest(clipName: String, packID: String, normalizedX: CGFloat, normalizedYFromBottom: CGFloat, flippedX: Bool) -> Bool {
        let key = cacheKey(name: clipName, packID: packID)
        let nx = flippedX ? (1.0 - normalizedX) : normalizedX
        guard let mask = hitMasks[key] else {
            let dx = nx - 0.5
            let dy = normalizedYFromBottom - 0.45
            return (dx * dx + dy * dy) < 0.20
        }
        let stepX = 1.0 / CGFloat(mask.width)
        let stepY = 1.0 / CGFloat(mask.height)
        for ox in [-stepX, 0, stepX] {
            for oy in [-stepY, 0, stepY] {
                if mask.isOpaque(normalizedX: nx + ox, normalizedYFromBottom: normalizedYFromBottom + oy) {
                    return true
                }
            }
        }
        return false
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
                  let nums = obj["rm"] as? [Double], !nums.isEmpty else {
                continue
            }
            return RootMotionCurve(samples: nums.map { CGFloat(max(0.0, $0)) })
        }
        return nil
    }

    private func extractSampleMask(from url: URL) -> AlphaHitMask? {
        let asset = AVURLAsset(url: url)
        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        guard let cg = try? gen.copyCGImage(at: CMTime(seconds: 0.2, preferredTimescale: 600), actualTime: nil) else {
            return nil
        }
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
            pixels[i] = data[i * 4 + 3] > 28 ? 1 : 0
        }
        return AlphaHitMask(width: w, height: h, pixels: pixels)
    }
}
