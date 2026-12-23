import AppKit
import AVFoundation

enum ClipSlot: String, CaseIterable {
    case idle
    case walk
    case run
    case groom
    case perch
    case drag
    case fall
    case land
    case belly
    case sleep
    case meow
}

/// Convention-over-configuration transparent video clip store.
/// Automatically discovers ALL `*.mov` clips in bundle and user folders:
/// - Built-in & future mode clips: `<modeName>.mov` (e.g. `idle.mov`, `stretch.mov`, `eat.mov`)
/// - Optional transition bridge clips: `<from>_to_<to>.mov` (e.g. `idle_to_walk.mov`, `idle_to_sleep.mov`)
final class ClipStore {
    static let shared = ClipStore()

    private var clipURLs: [String: URL] = [:]
    private var clipDurations: [String: TimeInterval] = [:]
    private var hitMasks: [String: AlphaHitMask] = [:]

    let userClipsDirectory: URL

    private init() {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        self.userClipsDirectory = appSupport.appendingPathComponent("ZhumiPet/Clips", isDirectory: true)
        ensureUserDirectoriesExist()
        reload()
    }

    func ensureUserDirectoriesExist() {
        let fm = FileManager.default
        try? fm.createDirectory(at: userClipsDirectory.appendingPathComponent("default"), withIntermediateDirectories: true)
        try? fm.createDirectory(at: userClipsDirectory.appendingPathComponent("pigHat"), withIntermediateDirectories: true)
    }

    func reload() {
        clipURLs.removeAll()
        clipDurations.removeAll()
        hitMasks.removeAll()

        let fm = FileManager.default
        let bundleRoots: [URL] = [
            Bundle.main.resourceURL?.appendingPathComponent("Clips"),
            Bundle.module.resourceURL?.appendingPathComponent("Resources/Clips"),
            Bundle.module.resourceURL?.appendingPathComponent("Clips")
        ].compactMap { $0 }.filter { fm.fileExists(atPath: $0.path) }

        for skin in PetSkin.allCases {
            // Ordered from highest priority (user overrides) to lowest (app bundle defaults)
            var searchDirs: [URL] = [
                userClipsDirectory.appendingPathComponent(skin.rawValue)
            ]
            if skin == .default {
                searchDirs.append(userClipsDirectory)
            }
            for root in bundleRoots {
                searchDirs.append(root.appendingPathComponent(skin.rawValue))
                if skin == .default {
                    searchDirs.append(root)
                }
            }

            for dir in searchDirs {
                guard let entries = try? fm.contentsOfDirectory(
                    at: dir,
                    includingPropertiesForKeys: [.isRegularFileKey],
                    options: [.skipsHiddenFiles]
                ) else { continue }

                for fileURL in entries where fileURL.pathExtension.lowercased() == "mov" {
                    let clipName = fileURL.deletingPathExtension().lastPathComponent
                    let key = cacheKey(name: clipName, skin: skin)
                    // Keep highest-priority match (user override wins over bundle)
                    guard clipURLs[key] == nil else { continue }

                    clipURLs[key] = fileURL
                    let asset = AVURLAsset(url: fileURL)
                    let dur = CMTimeGetSeconds(asset.duration)
                    if dur.isFinite && dur > 0.05 {
                        clipDurations[key] = dur
                    }
                    if let mask = extractSampleMask(from: fileURL) {
                        hitMasks[key] = mask
                    }
                }
            }
        }
        NSLog("[ZhumiPet] ClipStore discovered \(clipURLs.count) transparent video clip(s)")
    }

    // MARK: - Typed Slot API

    func url(for slot: ClipSlot, skin: PetSkin) -> URL? {
        url(named: slot.rawValue, skin: skin)
    }

    func duration(for slot: ClipSlot, skin: PetSkin) -> TimeInterval? {
        duration(named: slot.rawValue, skin: skin)
    }

    // MARK: - Extensible String-Keyed & Bridge Transition API

    func url(named name: String, skin: PetSkin) -> URL? {
        clipURLs[cacheKey(name: name, skin: skin)]
    }

    func duration(named name: String, skin: PetSkin) -> TimeInterval? {
        clipDurations[cacheKey(name: name, skin: skin)]
    }

    /// Discovers optional bridge clips named `<from>_to_<to>.mov` without hardcoding transition enums!
    func transitionClipName(from: String, to: String, skin: PetSkin) -> String? {
        guard from != to else { return nil }
        let candidate = "\(from)_to_\(to)"
        return url(named: candidate, skin: skin) != nil ? candidate : nil
    }

    func hitTest(clipName: String, skin: PetSkin, normalizedX: CGFloat, normalizedYFromBottom: CGFloat, flippedX: Bool) -> Bool {
        let key = cacheKey(name: clipName, skin: skin)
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

    private func cacheKey(name: String, skin: PetSkin) -> String {
        "\(skin.rawValue)::\(name)"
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
        guard let ctx = CGContext(
            data: &data, width: w, height: h,
            bitsPerComponent: 8, bytesPerRow: w * 4,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        ctx.interpolationQuality = .low
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        var pixels = [UInt8](repeating: 0, count: w * h)
        for i in 0..<(w * h) {
            pixels[i] = data[i * 4 + 3] > 28 ? 1 : 0
        }
        return AlphaHitMask(width: w, height: h, pixels: pixels)
    }
}
