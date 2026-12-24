import AppKit
import CoreGraphics

enum PetSkin: String, CaseIterable {
    case `default` = "default"
    case pigHat = "pigHat"

    var displayName: String {
        switch self {
        case .default: return "经典本猫"
        case .pigHat: return "🐷 粉色小猪头套"
        }
    }
}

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
    case land1, land2
    case belly, belly2, belly3, belly4
    case sleep

    var filename: String { "\(rawValue).png" }

    static let walkCycle: [PetPose] = [.walk1, .walk2, .walk6, .walk5, .walk3]
    static let runCycle: [PetPose] = [.run1, .run2, .run3, .run4, .run5, .run6]
    static let groomCycle: [PetPose] = [.groom, .groom2, .groom3, .groom4, .groom5, .groom6]
    static let perchCycle: [PetPose] = [.perch, .perch, .perch2, .perch, .perch3, .perch4, .perch4, .perch2]
    static let dragCycle: [PetPose] = [.drag, .drag2, .drag3, .drag4]
    static let bellyCycle: [PetPose] = [.belly, .belly2, .belly3, .belly4]

    func surfaceHangRatio(for skin: PetSkin) -> CGFloat {
        switch self {
        case .perch, .perch2, .perch3, .perch4:
            return skin == .pigHat ? 0.154 : 0.123
        case .belly, .belly2, .belly3, .belly4:
            return 0.02
        case .sleep:
            return 0.020
        case .run1, .run2, .run3, .run4, .run5, .run6:
            return 0.028
        case .land1, .land2:
            return 0.026
        default:
            return 0.032
        }
    }

    /// Anatomical visual scale normalizer so Zhumi maintains a single consistent cat size across
    /// every mode (`idle`, `walk`, `run`, `drag`, `fall`, `land`, `perch`, `sleep`, `belly`, `groom`).
    func visualScale(for skin: PetSkin) -> CGFloat {
        switch skin {
        case .default:
            switch self {
            case .drag, .drag2, .drag3, .drag4:
                return 1.42
            case .perch, .perch2, .perch3, .perch4:
                return 0.72
            case .sleep:
                return 0.82
            case .walk1, .walk2, .walk3, .walk4, .walk5, .walk6:
                return 0.94
            case .fall:
                return 1.14
            case .fallDive:
                return 1.28
            default:
                return 1.0
            }
        case .pigHat:
            switch self {
            case .perch, .perch2, .perch3, .perch4:
                return 0.76
            case .sleep:
                return 0.84
            case .belly, .belly2, .belly3, .belly4:
                return 1.12
            default:
                return 1.0
            }
        }
    }

    var showsGroundShadow: Bool {
        switch self {
        case .drag, .drag2, .drag3, .drag4, .fall, .fallDive, .perch, .perch2, .perch3, .perch4:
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

final class SpriteStore {
    static let shared = SpriteStore()

    private var images: [PetSkin: [PetPose: CGImage]] = [:]
    private var masks: [PetSkin: [PetPose: AlphaHitMask]] = [:]

    private init() {
        loadAllSkins()
    }

    private func spritesRootDirectory() -> URL? {
        if let bundleRes = Bundle.main.resourceURL?.appendingPathComponent("Sprites"),
           FileManager.default.fileExists(atPath: bundleRes.path) {
            return bundleRes
        }
        if let modRes = Bundle.module.resourceURL?.appendingPathComponent("Resources/Sprites"),
           FileManager.default.fileExists(atPath: modRes.path) {
            return modRes
        }
        if let modResFlat = Bundle.module.resourceURL?.appendingPathComponent("Sprites"),
           FileManager.default.fileExists(atPath: modResFlat.path) {
            return modResFlat
        }
        return nil
    }

    private func loadAllSkins() {
        guard let root = spritesRootDirectory() else {
            NSLog("[ZhumiPet] Sprites root directory not found!")
            return
        }
        for skin in PetSkin.allCases {
            let skinDir = root.appendingPathComponent(skin.rawValue)
            var skinImgs: [PetPose: CGImage] = [:]
            var skinMasks: [PetPose: AlphaHitMask] = [:]
            for pose in PetPose.allCases {
                let url = skinDir.appendingPathComponent(pose.filename)
                guard let nsImage = NSImage(contentsOf: url),
                      let cg = nsImage.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
                    continue
                }
                skinImgs[pose] = cg
                skinMasks[pose] = buildHitMask(from: cg, width: 96, height: 64)
            }
            images[skin] = skinImgs
            masks[skin] = skinMasks
            NSLog("[ZhumiPet] Skin '\(skin.rawValue)': loaded \(skinImgs.count)/\(PetPose.allCases.count) sprites")
        }
    }

    /// Returns only the frames natively present in `skin` so switching skins never flickers to another skin!
    func availableFrames(from cycle: [PetPose], fallback: PetPose, for skin: PetSkin) -> [PetPose] {
        guard let skinMap = images[skin] else { return [fallback] }
        let present = cycle.filter { skinMap[$0] != nil }
        return present.isEmpty ? [fallback] : present
    }

    func cgImage(for pose: PetPose, skin: PetSkin) -> CGImage? {
        images[skin]?[pose] ?? images[.default]?[pose] ?? images[.default]?[.idle]
    }

    func hitTest(pose: PetPose, skin: PetSkin, normalizedX: CGFloat, normalizedYFromBottom: CGFloat, flippedX: Bool) -> Bool {
        let nx = flippedX ? (1.0 - normalizedX) : normalizedX
        guard let mask = masks[skin]?[pose] ?? masks[.default]?[pose] ?? masks[.default]?[.idle] else {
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
        guard let ctx = CGContext(
            data: &data,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return AlphaHitMask(width: width, height: height, pixels: [UInt8](repeating: 1, count: width * height))
        }
        ctx.interpolationQuality = .low
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))

        var maskPixels = [UInt8](repeating: 0, count: width * height)
        for i in 0..<(width * height) {
            maskPixels[i] = data[i * 4 + 3] > 28 ? 1 : 0
        }
        return AlphaHitMask(width: width, height: height, pixels: maskPixels)
    }
}
