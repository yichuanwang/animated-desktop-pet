import AppKit
import CoreGraphics

enum PetPose: String, CaseIterable {
    case idle
    case blink
    case happy
    case groom, groom2, groom3, groom4, groom5, groom6
    case walk1, walk2, walk3, walk4, walk5, walk6
    case run1, run2, run3, run4, run5, run6
    case perch, perch2, perch3, perch4
    case drag, drag2, drag3, drag4
    case fall
    case fallDive = "fall_dive"
    case jumpUp = "jump_up"
    case land1, land2
    case belly, belly2, belly3, belly4
    case sleep

    var filename: String { "\(rawValue).png" }

    /// Canonical group key for `manifest.json` `poseScales` / `poseHangs` lookup.
    var manifestGroupKey: String {
        switch self {
        case .walk1, .walk2, .walk3, .walk4, .walk5, .walk6: return "walk"
        case .run1, .run2, .run3, .run4, .run5, .run6: return "run"
        case .groom, .groom2, .groom3, .groom4, .groom5, .groom6: return "groom"
        case .perch, .perch2, .perch3, .perch4: return "perch"
        case .drag, .drag2, .drag3, .drag4: return "drag"
        case .belly, .belly2, .belly3, .belly4: return "belly"
        case .land1, .land2: return "land"
        default: return rawValue
        }
    }

    static let walkCycle: [PetPose] = [.walk1, .walk2, .walk6, .walk5, .walk3]
    static let runCycle: [PetPose] = [.run1, .run2, .run3, .run4, .run5, .run6]
    static let groomCycle: [PetPose] = [.groom, .groom2, .groom3, .groom4, .groom5, .groom6]
    static let perchCycle: [PetPose] = [.perch, .perch, .perch2, .perch, .perch3, .perch4, .perch4, .perch2]
    static let dragCycle: [PetPose] = [.drag, .drag2, .drag3, .drag4]
    static let bellyCycle: [PetPose] = [.belly, .belly2, .belly3, .belly4]

    func surfaceHangRatio(for pack: PetPack) -> CGFloat {
        pack.manifest.rendering.poseHang(for: self)
    }

    /// Anatomical visual scale normalizer driven by each Pet Pack's `manifest.json`.
    func visualScale(for pack: PetPack) -> CGFloat {
        pack.manifest.rendering.poseScale(for: self)
    }

    var showsGroundShadow: Bool {
        switch self {
        case .drag, .drag2, .drag3, .drag4, .fall, .fallDive, .jumpUp, .perch, .perch2, .perch3, .perch4:
            return false
        default:
            return true
        }
    }

    var shadowWidthRatio: CGFloat {
        switch self {
        case .sleep: return 0.46
        case .belly, .belly2, .belly3, .belly4: return 0.48
        case .walk1, .walk2, .walk3, .walk4, .walk5, .walk6: return 0.52
        case .run1, .run5, .run6: return 0.48
        case .run2, .run3, .run4: return 0.54
        case .land1: return 0.58
        case .land2: return 0.48
        default: return 0.34
        }
    }

    /// Slow expressive poses benefit from an ultra-subtle cross-fade to feel extra fluid.
    var prefersSoftTransition: Bool {
        switch self {
        case .groom, .groom2, .groom3, .groom4, .groom5, .groom6,
             .perch, .perch2, .perch3, .perch4,
             .belly, .belly2, .belly3, .belly4,
             .drag, .drag2, .drag3, .drag4,
             .land2:
            return true
        default:
            return false
        }
    }
}

struct AlphaHitMask {
    let width: Int
    let height: Int
    let pixels: [UInt8]

    func isOpaque(normalizedX: CGFloat, normalizedYFromBottom: CGFloat) -> Bool {
        guard normalizedX >= 0, normalizedX <= 1, normalizedYFromBottom >= 0, normalizedYFromBottom <= 1 else {
            return false
        }
        let x = min(width - 1, max(0, Int(normalizedX * CGFloat(width))))
        let y = min(height - 1, max(0, Int((1.0 - normalizedYFromBottom) * CGFloat(height))))
        return pixels[y * width + x] > 0
    }
}

/// Dynamically loads transparent `.png` sprites and alpha hit-test masks for every discovered `PetPack`.
final class SpriteStore {
    static let shared = SpriteStore()

    private var images: [String: [PetPose: CGImage]] = [:]
    private var masks: [String: [PetPose: AlphaHitMask]] = [:]

    private init() {
        reload()
    }

    func reload() {
        images.removeAll()
        masks.removeAll()

        for pack in PetPackStore.shared.packs {
            let spritesDir = pack.spritesDir
            var packImgs: [PetPose: CGImage] = [:]
            var packMasks: [PetPose: AlphaHitMask] = [:]
            for pose in PetPose.allCases {
                let url = spritesDir.appendingPathComponent(pose.filename)
                guard let nsImage = NSImage(contentsOf: url),
                      let cg = nsImage.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
                    continue
                }
                packImgs[pose] = cg
                packMasks[pose] = buildHitMask(from: cg, width: 96, height: 64)
            }
            images[pack.id] = packImgs
            masks[pack.id] = packMasks
            NSLog("[ZhumiPet] Pack '\(pack.id)': loaded \(packImgs.count)/\(PetPose.allCases.count) sprites")
        }
    }

    /// Returns only the frames natively present in `packID` so switching packs never flickers to another animal!
    func availableFrames(from cycle: [PetPose], fallback: PetPose, for packID: String) -> [PetPose] {
        guard let packMap = images[packID] else { return [fallback] }
        let present = cycle.filter { packMap[$0] != nil }
        return present.isEmpty ? [fallback] : present
    }

    func hasSprite(_ pose: PetPose, for packID: String) -> Bool {
        images[packID]?[pose] != nil
    }

    /// Resolves sprite strictly within `packID` (falling back to that pack's own `idle.png` — never another animal!).
    func cgImage(for pose: PetPose, packID: String) -> CGImage? {
        if let packMap = images[packID] {
            return packMap[pose] ?? packMap[.idle] ?? packMap.values.first
        }
        let fallbackID = PetPackStore.shared.defaultPack.id
        return images[fallbackID]?[pose] ?? images[fallbackID]?[.idle]
    }

    func hitTest(pose: PetPose, packID: String, normalizedX: CGFloat, normalizedYFromBottom: CGFloat, flippedX: Bool) -> Bool {
        let nx = flippedX ? (1.0 - normalizedX) : normalizedX
        guard let mask = masks[packID]?[pose] ?? masks[packID]?[.idle] else {
            let dx = nx - 0.5
            let dy = normalizedYFromBottom - 0.45
            return (dx * dx + dy * dy) < 0.18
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

    private func buildHitMask(from image: CGImage, width: Int, height: Int) -> AlphaHitMask {
        var data = [UInt8](repeating: 0, count: width * height * 4)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let ok = data.withUnsafeMutableBytes { rawBuf -> Bool in
            guard let ctx = CGContext(
                data: rawBuf.baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else {
                return false
            }
            ctx.interpolationQuality = .low
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard ok else {
            return AlphaHitMask(width: width, height: height, pixels: [UInt8](repeating: 1, count: width * height))
        }
        var maskPixels = [UInt8](repeating: 0, count: width * height)
        for i in 0..<(width * height) {
            maskPixels[i] = data[i * 4 + 3] > 28 ? 1 : 0
        }
        return AlphaHitMask(width: width, height: height, pixels: maskPixels)
    }
}
