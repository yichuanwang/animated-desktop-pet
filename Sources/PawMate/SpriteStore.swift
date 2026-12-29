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
    /// Horizontal opaque silhouette reach left/right of canvas center (`0.0...0.5` of canvas width).
    let leftReachRatio: CGFloat
    let rightReachRatio: CGFloat

    init(width: Int, height: Int, pixels: [UInt8]) {
        self.width = width
        self.height = height
        self.pixels = pixels

        var minColSolid = width
        var maxColSolid = -1
        var minColAny = width
        var maxColAny = -1
        if width > 0 && height > 0 && pixels.count >= width * height {
            for x in 0..<width {
                var colCount = 0
                for y in 0..<height {
                    if pixels[y * width + x] > 0 {
                        colCount += 1
                    }
                }
                if colCount >= 1 {
                    if x < minColAny { minColAny = x }
                    if x > maxColAny { maxColAny = x }
                }
                if colCount >= 2 {
                    if x < minColSolid { minColSolid = x }
                    if x > maxColSolid { maxColSolid = x }
                }
            }
        }
        let xMin = (minColSolid <= maxColSolid) ? minColSolid : minColAny
        let xMax = (minColSolid <= maxColSolid) ? maxColSolid : maxColAny
        if xMin <= xMax && width > 0 {
            let wf = CGFloat(width)
            self.leftReachRatio = min(0.5, max(0.08, 0.5 - CGFloat(xMin) / wf))
            self.rightReachRatio = min(0.5, max(0.08, CGFloat(xMax + 1) / wf - 0.5))
        } else {
            self.leftReachRatio = 0.34
            self.rightReachRatio = 0.34
        }
    }

    /// Pixel-exact hit test when `padNormX == 0 && padNormY == 0`; when padding > 0
    /// (e.g. hover hysteresis in click-through mode), checks a tight elliptical radius around the point.
    func isOpaque(
        normalizedX: CGFloat,
        normalizedYFromBottom: CGFloat,
        padNormX: CGFloat = 0,
        padNormY: CGFloat = 0
    ) -> Bool {
        guard normalizedX >= -padNormX, normalizedX <= 1.0 + padNormX,
              normalizedYFromBottom >= -padNormY, normalizedYFromBottom <= 1.0 + padNormY else {
            return false
        }
        let cx = Int(floor(normalizedX * CGFloat(width)))
        let cy = Int(floor((1.0 - normalizedYFromBottom) * CGFloat(height)))
        let rx = max(0, Int(ceil(padNormX * CGFloat(width))))
        let ry = max(0, Int(ceil(padNormY * CGFloat(height))))
        if rx == 0 && ry == 0 {
            guard cx >= 0, cx < width, cy >= 0, cy < height else { return false }
            return pixels[cy * width + cx] > 0
        }
        let minY = max(0, cy - ry)
        let maxY = min(height - 1, cy + ry)
        let minX = max(0, cx - rx)
        let maxX = min(width - 1, cx + rx)
        guard minX <= maxX, minY <= maxY else { return false }
        let rxSq = Double(max(1, rx * rx))
        let rySq = Double(max(1, ry * ry))
        for y in minY...maxY {
            let dy = Double(y - cy)
            let dyNorm = (dy * dy) / rySq
            let row = y * width
            for x in minX...maxX {
                let dx = Double(x - cx)
                if (dx * dx) / rxSq + dyNorm <= 1.05, pixels[row + x] > 0 {
                    return true
                }
            }
        }
        return false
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

        for pack in PetPackStore.shared.allLoadedPacks {
            loadPack(pack)
        }
    }

    /// Hot-loads or refreshes sprites & alpha hit masks for a single PetPack without disturbing other packs.
    func loadPack(_ pack: PetPack) {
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
        NSLog("[PawMate] Pack '\(pack.id)': loaded \(packImgs.count)/\(PetPose.allCases.count) sprites")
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

    func hitTest(
        pose: PetPose,
        packID: String,
        normalizedX: CGFloat,
        normalizedYFromBottom: CGFloat,
        flippedX: Bool,
        padNormX: CGFloat = 0,
        padNormY: CGFloat = 0
    ) -> Bool {
        let nx = flippedX ? (1.0 - normalizedX) : normalizedX
        guard let mask = masks[packID]?[pose] ?? masks[packID]?[.idle] else {
            let dx = nx - 0.5
            let dy = normalizedYFromBottom - 0.45
            return (dx * dx + dy * dy) < 0.14
        }
        return mask.isOpaque(
            normalizedX: nx,
            normalizedYFromBottom: normalizedYFromBottom,
            padNormX: padNormX,
            padNormY: padNormY
        )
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
            maskPixels[i] = data[i * 4 + 3] > 64 ? 1 : 0
        }
        return AlphaHitMask(width: width, height: height, pixels: maskPixels)
    }
}
