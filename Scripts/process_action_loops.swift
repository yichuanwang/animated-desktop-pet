import Foundation
import AppKit
import Vision
import CoreImage

// Cuts and aligns multi-frame loops (groom 6f, perch 4f, drag 4f, belly 4f) with action-semantic anchoring:
// - groom: bottom-aligned + shared scale (planted body & curled tail rock-steady!)
// - drag:  top-aligned + shared scale (held head stays rock-steady while hind legs & tail wiggle!)
// - perch: ledge-line-aligned + shared scale (straight chest cutoff hugs window top bar with 0 jitter!)
// - belly: center-of-mass-aligned + shared scale (torso stays steady while paws air-knead!)
//
// Usage: swift process_action_loops.swift <outDir> <previewPath> <groom6f> <perch4f> <drag4f> [belly4f]
let args = CommandLine.arguments
guard args.count >= 6 else {
    fputs("Usage: swift process_action_loops.swift <outDir> <previewPath> <groom6f> <perch4f> <drag4f> [belly4f] [perchLedgeRatio]\n", stderr)
    exit(1)
}

let outDir = args[1]
let previewPath = args[2]
let groomPath = args[3]
let perchPath = args[4]
let dragPath = args[5]
let bellyPath: String? = args.count >= 7 ? args[6] : nil
let perchLedgeRatio: CGFloat = args.count >= 8 ? (Double(args[7]).map { CGFloat($0) } ?? 0.194) : 0.194

try? FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)

let ciCtx = CIContext()
let canvasW = 768
let canvasH = 512
let cw = CGFloat(canvasW)
let ch = CGFloat(canvasH)

enum AnchorMode {
    case bottom(paddingRatio: CGFloat)
    case top(topPaddingRatio: CGFloat)
    case perchLedge(ledgeFromBottomRatio: CGFloat)
    case centerY(centerRatio: CGFloat)
}

struct LoopGroup {
    let key: String
    let sourcePath: String
    let cols: Int
    let rows: Int
    let names: [String]
    let targetHeightRatio: CGFloat
    let maxWidthRatio: CGFloat
    let anchor: AnchorMode
}

var groups: [LoopGroup] = [
    LoopGroup(
        key: "groom",
        sourcePath: groomPath,
        cols: 3, rows: 2,
        names: ["groom", "groom2", "groom3", "groom4", "groom5", "groom6"],
        targetHeightRatio: 0.80,
        maxWidthRatio: 0.90,
        anchor: .bottom(paddingRatio: 0.02)
    ),
    LoopGroup(
        key: "perch",
        sourcePath: perchPath,
        cols: 2, rows: 2,
        names: ["perch", "perch2", "perch3", "perch4"],
        targetHeightRatio: 0.74,
        maxWidthRatio: 0.88,
        // Match target perch ledge baseline (0.194 for default, 0.229 for pigHat with dangling pom-poms!)
        anchor: .perchLedge(ledgeFromBottomRatio: perchLedgeRatio)
    ),
    LoopGroup(
        key: "drag",
        sourcePath: dragPath,
        cols: 2, rows: 2,
        names: ["drag", "drag2", "drag3", "drag4"],
        targetHeightRatio: 0.88,
        maxWidthRatio: 0.88,
        anchor: .top(topPaddingRatio: 0.05)
    ),
]

if let bp = bellyPath, FileManager.default.fileExists(atPath: bp) {
    groups.append(LoopGroup(
        key: "belly",
        sourcePath: bp,
        cols: 2, rows: 2,
        names: ["belly", "belly2", "belly3", "belly4"],
        targetHeightRatio: 0.72,
        maxWidthRatio: 0.90,
        anchor: .bottom(paddingRatio: 0.02)
    ))
}

func loadCG(_ path: String) -> CGImage? {
    guard let ci = CIImage(contentsOf: URL(fileURLWithPath: path), options: [.applyOrientationProperty: true]) else { return nil }
    return ciCtx.createCGImage(ci, from: ci.extent)
}

func extractAlpha(_ cgCrop: CGImage) -> CGImage? {
    let ciInput = CIImage(cgImage: cgCrop)
    let req = VNGenerateForegroundInstanceMaskRequest()
    let handler = VNImageRequestHandler(ciImage: ciInput)
    do {
        try handler.perform([req])
        guard let result = req.results?.first else { return nil }
        let maskBuf = try result.generateScaledMaskForImage(forInstances: result.allInstances, from: handler)
        let maskCI = CIImage(cvPixelBuffer: maskBuf)
        let clearBg = CIImage(color: .clear).cropped(to: ciInput.extent)
        let blended = ciInput.applyingFilter("CIBlendWithMask", parameters: [
            kCIInputBackgroundImageKey: clearBg,
            kCIInputMaskImageKey: maskCI
        ])
        return ciCtx.createCGImage(blended, from: ciInput.extent)
    } catch {
        fputs("Vision err: \(error)\n", stderr)
        return nil
    }
}

struct ExtractedCell {
    let name: String
    let tight: CGImage
    let comX: CGFloat
    /// Distance in pixels from bottom of `tight` up to the horizontal perch ledge line
    let ledgeFromBottomPx: CGFloat
}

func cleanAndMeasure(_ cg: CGImage, detectLedge: Bool) -> ExtractedCell? {
    let w = cg.width, h = cg.height
    var rgba = [UInt8](repeating: 0, count: w * h * 4)
    let cs = CGColorSpaceCreateDeviceRGB()
    guard let ctx = CGContext(
        data: &rgba, width: w, height: h,
        bitsPerComponent: 8, bytesPerRow: w * 4,
        space: cs,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else { return nil }
    ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))

    var minX = w, minY = h, maxX = -1, maxY = -1
    var sumX: Double = 0, sumMass: Double = 0

    for y in 0..<h {
        for x in 0..<w {
            let idx = (y * w + x) * 4
            let a = Int(rgba[idx + 3])
            if a < 18 {
                rgba[idx] = 0; rgba[idx + 1] = 0; rgba[idx + 2] = 0; rgba[idx + 3] = 0
                continue
            }
            if a < 165 {
                let r = Int(rgba[idx]) * 255 / max(1, a)
                let g = Int(rgba[idx + 1]) * 255 / max(1, a)
                let b = Int(rgba[idx + 2]) * 255 / max(1, a)
                let spread = max(r, max(g, b)) - min(r, min(g, b))
                if r > 228 && g > 228 && b > 228 && spread < 14 {
                    rgba[idx] = 0; rgba[idx + 1] = 0; rgba[idx + 2] = 0; rgba[idx + 3] = 0
                    continue
                }
            }
            if rgba[idx + 3] > 28 {
                if x < minX { minX = x }
                if x > maxX { maxX = x }
                if y < minY { minY = y }
                if y > maxY { maxY = y }
                let m = Double(rgba[idx + 3])
                sumX += Double(x) * m
                sumMass += m
            }
        }
    }

    guard maxX >= minX, maxY >= minY, let cleaned = ctx.makeImage() else { return nil }
    let pad = 4
    let rx = max(0, minX - pad)
    let ry = max(0, minY - pad)
    let rw = min(w - rx, maxX - minX + 1 + pad * 2)
    let rh = min(h - ry, maxY - minY + 1 + pad * 2)
    guard let tight = cleaned.cropping(to: CGRect(x: rx, y: ry, width: rw, height: rh)) else { return nil }
    let comX = sumMass > 0 ? CGFloat((sumX / sumMass - Double(rx)) / Double(rw)) : 0.5

    // Detect sharp jump in opaque row width from bottom upward (exact perch chest cutoff line!)
    var ledgePx: CGFloat = CGFloat(rh) * 0.24
    if detectLedge {
        var rowWidths = [Int](repeating: 0, count: rh)
        for ty in 0..<rh {
            let sy = ry + ty
            var cnt = 0
            for tx in 0..<rw {
                if rgba[(sy * w + (rx + tx)) * 4 + 3] > 80 { cnt += 1 }
            }
            rowWidths[ty] = cnt
        }
        let maxRowW = rowWidths.max() ?? 1
        // Scan from bottom (ty = rh - 1) upward until row width jumps above 72% of max chest width
        for ty in stride(from: rh - 1, through: rh / 3, by: -1) {
            if Double(rowWidths[ty]) >= Double(maxRowW) * 0.72 {
                ledgePx = CGFloat(rh - 1 - ty)
                break
            }
        }
    }

    return ExtractedCell(name: "", tight: tight, comX: comX, ledgeFromBottomPx: ledgePx)
}

var allPreview: [(String, CGImage)] = []
let cs = CGColorSpaceCreateDeviceRGB()

for grp in groups {
    guard let sheet = loadCG(grp.sourcePath) else {
        fputs("Cannot load \(grp.sourcePath)\n", stderr)
        continue
    }
    let sw = CGFloat(sheet.width)
    let sh = CGFloat(sheet.height)
    let cellW = sw / CGFloat(grp.cols)
    let cellH = sh / CGFloat(grp.rows)
    let isPerch: Bool
    if case .perchLedge = grp.anchor { isPerch = true } else { isPerch = false }

    var cells: [ExtractedCell] = []
    for (idx, name) in grp.names.enumerated() {
        let col = idx % grp.cols
        let row = idx / grp.cols
        let rect = CGRect(x: CGFloat(col) * cellW, y: CGFloat(row) * cellH, width: cellW, height: cellH).integral
        guard let sub = sheet.cropping(to: rect),
              let alpha = extractAlpha(sub),
              let measured = cleanAndMeasure(alpha, detectLedge: isPerch) else {
            fputs("Failed cell \(name)\n", stderr)
            continue
        }
        cells.append(ExtractedCell(name: name, tight: measured.tight, comX: measured.comX, ledgeFromBottomPx: measured.ledgeFromBottomPx))
    }

    let maxW = cells.map { CGFloat($0.tight.width) }.max() ?? 1
    let maxH = cells.map { CGFloat($0.tight.height) }.max() ?? 1
    let sharedScale = min((ch * grp.targetHeightRatio) / maxH, (cw * grp.maxWidthRatio) / maxW)

    for cell in cells {
        let dw = CGFloat(cell.tight.width) * sharedScale
        let dh = CGFloat(cell.tight.height) * sharedScale
        var dx = cw * 0.5 - dw * cell.comX
        dx = max(cw * 0.03, min(cw * 0.97 - dw, dx))

        let dy: CGFloat
        switch grp.anchor {
        case .bottom(let pad):
            dy = ch * pad
        case .top(let topPad):
            dy = max(ch * 0.02, ch * (1.0 - topPad) - dh)
        case .perchLedge(let targetLedgeRatio):
            // Place cell so its horizontal chest cutoff sits at EXACT targetLedgeRatio * ch!
            let scaledLedge = cell.ledgeFromBottomPx * sharedScale
            dy = max(2, ch * targetLedgeRatio - scaledLedge)
        case .centerY(let ratio):
            dy = max(ch * 0.02, ch * ratio - dh * 0.5)
        }

        guard let ctx = CGContext(
            data: nil, width: canvasW, height: canvasH,
            bitsPerComponent: 8, bytesPerRow: canvasW * 4,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { continue }
        ctx.interpolationQuality = .high
        ctx.draw(cell.tight, in: CGRect(x: dx, y: dy, width: dw, height: dh))

        if let outImg = ctx.makeImage(),
           let png = NSBitmapImageRep(cgImage: outImg).representation(using: .png, properties: [:]) {
            let outPath = "\(outDir)/\(cell.name).png"
            try? png.write(to: URL(fileURLWithPath: outPath))
            print("OK \(cell.name) -> \(Int(dw))x\(Int(dh)) at dy=\(Int(dy)) (ledgePx=\(Int(cell.ledgeFromBottomPx)))")
            allPreview.append((cell.name, outImg))
        }
    }
}

// Render inspection contact sheet
let cols = 6
let rows = (allPreview.count + cols - 1) / cols
let pCellW = 260, pCellH = 200
let pw = cols * pCellW, ph = rows * pCellH
let preview = NSImage(size: NSSize(width: pw, height: ph))
preview.lockFocus()

for y in stride(from: 0, to: ph, by: 20) {
    for x in stride(from: 0, to: pw, by: 20) {
        let dark = ((x / 20) + (y / 20)) % 2 == 0
        NSColor(calibratedRed: dark ? 0.22 : 0.27, green: dark ? 0.24 : 0.29, blue: dark ? 0.28 : 0.34, alpha: 1.0).setFill()
        NSRect(x: x, y: y, width: 20, height: 20).fill()
    }
}

for (i, (name, cg)) in allPreview.enumerated() {
    let col = i % cols
    let row = i / cols
    let x = col * pCellW
    let y = ph - (row + 1) * pCellH

    let drawW = CGFloat(pCellW - 20)
    let drawH = drawW / 1.5
    let drawRect = NSRect(x: CGFloat(x) + 10, y: CGFloat(y) + 26, width: drawW, height: drawH)

    // Draw red alignment guide line (bottom baseline or perch ledge line!)
    NSColor(calibratedRed: 1, green: 0.4, blue: 0.4, alpha: 0.55).setFill()
    if name.hasPrefix("perch") {
        let ly = drawRect.minY + drawRect.height * perchLedgeRatio
        NSRect(x: drawRect.minX, y: ly, width: drawRect.width, height: 1.5).fill()
    } else {
        NSRect(x: drawRect.minX, y: drawRect.minY + drawRect.height * 0.02, width: drawRect.width, height: 1).fill()
    }

    NSImage(cgImage: cg, size: NSSize(width: canvasW, height: canvasH))
        .draw(in: drawRect, from: .zero, operation: .sourceOver, fraction: 1.0)

    let para = NSMutableParagraphStyle()
    para.alignment = .center
    let attrs: [NSAttributedString.Key: Any] = [
        .font: NSFont.monospacedSystemFont(ofSize: 14, weight: .semibold),
        .foregroundColor: NSColor.white,
        .paragraphStyle: para
    ]
    (name as NSString).draw(in: NSRect(x: x, y: y + 4, width: pCellW, height: 20), withAttributes: attrs)
}
preview.unlockFocus()

if let tiff = preview.tiffRepresentation,
   let rep = NSBitmapImageRep(data: tiff),
   let jpg = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.90]) {
    try? jpg.write(to: URL(fileURLWithPath: previewPath))
    print("Preview saved -> \(previewPath)")
}
