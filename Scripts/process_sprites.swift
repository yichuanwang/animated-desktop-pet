import Foundation
import AppKit
import Vision
import CoreImage

// Usage: swift process_sprites.swift <outDir> <previewPath> <idleSheet> <actionSheet> <specialSheet> <walk6Sheet> <run6Sheet>
let args = CommandLine.arguments
guard args.count >= 8 else {
    fputs("Usage: swift process_sprites.swift <outDir> <previewPath> <idleSheet> <actionSheet> <specialSheet> <walk6Sheet> <run6Sheet>\n", stderr)
    exit(1)
}

let outDir = args[1]
let previewPath = args[2]
let idleSheetPath = args[3]
let actionSheetPath = args[4]
let specialSheetPath = args[5]
let walk6SheetPath = args[6]
let run6SheetPath = args[7]

try? FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)

let ciCtx = CIContext()

/// Unified 1.5:1 wide transparent canvas (768x512) so side-view walking & stretched running
/// keep 100% consistent 1:1 head & body proportions with seated poses across every size preset!
let canvasW = 768
let canvasH = 512

struct CropJob {
    let name: String
    let sourcePath: String
    let cropNorm: CGRect
    /// Target height relative to canvasH (512)
    let targetHeightRatio: CGFloat
    /// Shared group scale key so walk1..6 and run1..6 stay rock-steady in body size
    let groupKey: String?
    /// Max width relative to canvasW (768) for grouped horizontal actions
    let groupMaxWidthRatio: CGFloat
    let bottomPaddingRatio: CGFloat
    let alignByCenterOfMassX: Bool
}

let third: CGFloat = 1.0 / 3.0

let jobs: [CropJob] = [
    // Idle sheet (2x2) — seated height ~80% of canvasH (~410px)
    CropJob(name: "idle",   sourcePath: idleSheetPath, cropNorm: CGRect(x: 0.0, y: 0.0, width: 0.5, height: 0.5), targetHeightRatio: 0.80, groupKey: nil, groupMaxWidthRatio: 0.92, bottomPaddingRatio: 0.02, alignByCenterOfMassX: false),
    CropJob(name: "blink",  sourcePath: idleSheetPath, cropNorm: CGRect(x: 0.5, y: 0.0, width: 0.5, height: 0.5), targetHeightRatio: 0.80, groupKey: nil, groupMaxWidthRatio: 0.92, bottomPaddingRatio: 0.02, alignByCenterOfMassX: false),
    CropJob(name: "happy",  sourcePath: idleSheetPath, cropNorm: CGRect(x: 0.0, y: 0.5, width: 0.5, height: 0.5), targetHeightRatio: 0.80, groupKey: nil, groupMaxWidthRatio: 0.92, bottomPaddingRatio: 0.02, alignByCenterOfMassX: false),
    CropJob(name: "groom",  sourcePath: idleSheetPath, cropNorm: CGRect(x: 0.5, y: 0.5, width: 0.5, height: 0.5), targetHeightRatio: 0.80, groupKey: nil, groupMaxWidthRatio: 0.92, bottomPaddingRatio: 0.02, alignByCenterOfMassX: false),

    // Action sheet (2x2)
    CropJob(name: "perch",  sourcePath: actionSheetPath, cropNorm: CGRect(x: 0.0, y: 0.0, width: 0.5, height: 0.5), targetHeightRatio: 0.74, groupKey: nil, groupMaxWidthRatio: 0.92, bottomPaddingRatio: 0.02, alignByCenterOfMassX: false),
    CropJob(name: "drag",   sourcePath: actionSheetPath, cropNorm: CGRect(x: 0.5, y: 0.0, width: 0.5, height: 0.5), targetHeightRatio: 0.88, groupKey: nil, groupMaxWidthRatio: 0.92, bottomPaddingRatio: 0.06, alignByCenterOfMassX: false),
    CropJob(name: "fall",   sourcePath: actionSheetPath, cropNorm: CGRect(x: 0.0, y: 0.5, width: 0.5, height: 0.5), targetHeightRatio: 0.80, groupKey: nil, groupMaxWidthRatio: 0.92, bottomPaddingRatio: 0.04, alignByCenterOfMassX: false),
    CropJob(name: "belly",  sourcePath: actionSheetPath, cropNorm: CGRect(x: 0.5, y: 0.5, width: 0.5, height: 0.5), targetHeightRatio: 0.72, groupKey: nil, groupMaxWidthRatio: 0.92, bottomPaddingRatio: 0.02, alignByCenterOfMassX: false),

    // Special sheet: supports either 16:9 1x2 (left half = sleep) OR dedicated 1:1 sleep image!
    CropJob(name: "sleep",  sourcePath: specialSheetPath, cropNorm: CGRect(x: 0.0, y: 0.0, width: 1.0, height: 1.0), targetHeightRatio: 0.60, groupKey: nil, groupMaxWidthRatio: 0.84, bottomPaddingRatio: 0.02, alignByCenterOfMassX: false),

    // 6-frame natural feline walk (3x2) — standing height ~69% of canvasH (~353px) matches 1:1 head size with idle!
    CropJob(name: "walk1", sourcePath: walk6SheetPath, cropNorm: CGRect(x: 0.0,       y: 0.0, width: third, height: 0.5), targetHeightRatio: 0.69, groupKey: "walk", groupMaxWidthRatio: 0.84, bottomPaddingRatio: 0.02, alignByCenterOfMassX: true),
    CropJob(name: "walk2", sourcePath: walk6SheetPath, cropNorm: CGRect(x: third,     y: 0.0, width: third, height: 0.5), targetHeightRatio: 0.69, groupKey: "walk", groupMaxWidthRatio: 0.84, bottomPaddingRatio: 0.02, alignByCenterOfMassX: true),
    CropJob(name: "walk3", sourcePath: walk6SheetPath, cropNorm: CGRect(x: third * 2, y: 0.0, width: third, height: 0.5), targetHeightRatio: 0.69, groupKey: "walk", groupMaxWidthRatio: 0.84, bottomPaddingRatio: 0.02, alignByCenterOfMassX: true),
    CropJob(name: "walk4", sourcePath: walk6SheetPath, cropNorm: CGRect(x: 0.0,       y: 0.5, width: third, height: 0.5), targetHeightRatio: 0.69, groupKey: "walk", groupMaxWidthRatio: 0.84, bottomPaddingRatio: 0.02, alignByCenterOfMassX: true),
    CropJob(name: "walk5", sourcePath: walk6SheetPath, cropNorm: CGRect(x: third,     y: 0.5, width: third, height: 0.5), targetHeightRatio: 0.69, groupKey: "walk", groupMaxWidthRatio: 0.84, bottomPaddingRatio: 0.02, alignByCenterOfMassX: true),
    CropJob(name: "walk6", sourcePath: walk6SheetPath, cropNorm: CGRect(x: third * 2, y: 0.5, width: third, height: 0.5), targetHeightRatio: 0.69, groupKey: "walk", groupMaxWidthRatio: 0.84, bottomPaddingRatio: 0.02, alignByCenterOfMassX: true),

    // 6-frame feline rotary gallop / run (3x2) — crouched/stretched height ~62% of canvasH (~317px), width up to ~90% of 768px -> exact 1:1 head size!
    CropJob(name: "run1", sourcePath: run6SheetPath, cropNorm: CGRect(x: 0.0,       y: 0.0, width: third, height: 0.5), targetHeightRatio: 0.63, groupKey: "run", groupMaxWidthRatio: 0.90, bottomPaddingRatio: 0.04, alignByCenterOfMassX: true),
    CropJob(name: "run2", sourcePath: run6SheetPath, cropNorm: CGRect(x: third,     y: 0.0, width: third, height: 0.5), targetHeightRatio: 0.63, groupKey: "run", groupMaxWidthRatio: 0.90, bottomPaddingRatio: 0.02, alignByCenterOfMassX: true),
    CropJob(name: "run3", sourcePath: run6SheetPath, cropNorm: CGRect(x: third * 2, y: 0.0, width: third, height: 0.5), targetHeightRatio: 0.63, groupKey: "run", groupMaxWidthRatio: 0.90, bottomPaddingRatio: 0.02, alignByCenterOfMassX: true),
    CropJob(name: "run4", sourcePath: run6SheetPath, cropNorm: CGRect(x: 0.0,       y: 0.5, width: third, height: 0.5), targetHeightRatio: 0.63, groupKey: "run", groupMaxWidthRatio: 0.90, bottomPaddingRatio: 0.02, alignByCenterOfMassX: true),
    CropJob(name: "run5", sourcePath: run6SheetPath, cropNorm: CGRect(x: third,     y: 0.5, width: third, height: 0.5), targetHeightRatio: 0.63, groupKey: "run", groupMaxWidthRatio: 0.90, bottomPaddingRatio: 0.04, alignByCenterOfMassX: true),
    CropJob(name: "run6", sourcePath: run6SheetPath, cropNorm: CGRect(x: third * 2, y: 0.5, width: third, height: 0.5), targetHeightRatio: 0.63, groupKey: "run", groupMaxWidthRatio: 0.90, bottomPaddingRatio: 0.05, alignByCenterOfMassX: true),
]

struct CutoutData {
    let job: CropJob
    let tightImage: CGImage
    let centerOfMassX: CGFloat
}

func loadCGImage(path: String) -> CGImage? {
    guard let ci = CIImage(contentsOf: URL(fileURLWithPath: path), options: [.applyOrientationProperty: true]) else {
        return nil
    }
    return ciCtx.createCGImage(ci, from: ci.extent)
}

func extractSubject(from cgCrop: CGImage) -> CGImage? {
    let ciInput = CIImage(cgImage: cgCrop)
    let req = VNGenerateForegroundInstanceMaskRequest()
    let handler = VNImageRequestHandler(ciImage: ciInput)
    do {
        try handler.perform([req])
        guard let result = req.results?.first else { return nil }
        let maskBuffer = try result.generateScaledMaskForImage(forInstances: result.allInstances, from: handler)
        let maskCI = CIImage(cvPixelBuffer: maskBuffer)
        let clearBg = CIImage(color: .clear).cropped(to: ciInput.extent)
        let blended = ciInput.applyingFilter("CIBlendWithMask", parameters: [
            kCIInputBackgroundImageKey: clearBg,
            kCIInputMaskImageKey: maskCI
        ])
        return ciCtx.createCGImage(blended, from: ciInput.extent)
    } catch {
        fputs("Vision error: \(error)\n", stderr)
        return nil
    }
}

func cleanAndTightCrop(_ cg: CGImage) -> (CGImage, CGFloat)? {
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
    var sumX: Double = 0
    var sumMass: Double = 0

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
    guard let cropped = cleaned.cropping(to: CGRect(x: rx, y: ry, width: rw, height: rh)) else { return nil }
    let comX = sumMass > 0 ? CGFloat((sumX / sumMass - Double(rx)) / Double(rw)) : 0.5
    return (cropped, comX)
}

var imageCache: [String: CGImage] = [:]
var cutouts: [CutoutData] = []

for job in jobs {
    let sheet: CGImage
    if let cached = imageCache[job.sourcePath] {
        sheet = cached
    } else if let loaded = loadCGImage(path: job.sourcePath) {
        imageCache[job.sourcePath] = loaded
        sheet = loaded
    } else {
        fputs("Failed to load sheet: \(job.sourcePath)\n", stderr)
        continue
    }

    let sw = CGFloat(sheet.width)
    let sh = CGFloat(sheet.height)
    var effectiveCrop = job.cropNorm
    if job.name == "sleep" && (sw / max(1, sh)) > 1.35 {
        effectiveCrop = CGRect(x: 0.0, y: 0.0, width: 0.5, height: 1.0)
    }
    let cropRect = CGRect(
        x: effectiveCrop.origin.x * sw,
        y: effectiveCrop.origin.y * sh,
        width: effectiveCrop.width * sw,
        height: effectiveCrop.height * sh
    ).integral

    guard let sub = sheet.cropping(to: cropRect),
          let extracted = extractSubject(from: sub),
          let (tight, comX) = cleanAndTightCrop(extracted) else {
        fputs("Failed to extract pose: \(job.name)\n", stderr)
        continue
    }
    cutouts.append(CutoutData(job: job, tightImage: tight, centerOfMassX: comX))
}

let cw = CGFloat(canvasW)
let ch = CGFloat(canvasH)
var groupScales: [String: CGFloat] = [:]
for key in Set(cutouts.compactMap { $0.job.groupKey }) {
    let members = cutouts.filter { $0.job.groupKey == key }
    let maxW = members.map { CGFloat($0.tightImage.width) }.max() ?? 1
    let maxH = members.map { CGFloat($0.tightImage.height) }.max() ?? 1
    let ratioW = members.first?.job.groupMaxWidthRatio ?? 0.88
    let ratioH = members.first?.job.targetHeightRatio ?? 0.68
    groupScales[key] = min((cw * ratioW) / maxW, (ch * ratioH) / maxH)
}

var processedResults: [(String, CGImage)] = []
let cs = CGColorSpaceCreateDeviceRGB()

for item in cutouts {
    let sw = CGFloat(item.tightImage.width)
    let sh = CGFloat(item.tightImage.height)
    let scale: CGFloat
    if let gk = item.job.groupKey, let gs = groupScales[gk] {
        scale = gs
    } else {
        scale = min((ch * item.job.targetHeightRatio) / sh, (cw * item.job.groupMaxWidthRatio) / sw)
    }

    let dw = sw * scale
    let dh = sh * scale
    var dx: CGFloat
    if item.job.alignByCenterOfMassX {
        dx = cw * 0.5 - dw * item.centerOfMassX
        dx = max(cw * 0.02, min(cw * 0.98 - dw, dx))
    } else {
        dx = (cw - dw) * 0.5
    }
    let dy = ch * item.job.bottomPaddingRatio

    guard let ctx = CGContext(
        data: nil, width: canvasW, height: canvasH,
        bitsPerComponent: 8, bytesPerRow: canvasW * 4,
        space: cs,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else { continue }
    ctx.interpolationQuality = .high
    ctx.draw(item.tightImage, in: CGRect(x: dx, y: dy, width: dw, height: dh))

    guard let norm = ctx.makeImage() else { continue }
    let rep = NSBitmapImageRep(cgImage: norm)
    if let png = rep.representation(using: .png, properties: [:]) {
        let outFile = "\(outDir)/\(item.job.name).png"
        try? png.write(to: URL(fileURLWithPath: outFile))
        print("OK \(item.job.name) -> drawn \(Int(dw))x\(Int(dh)) inside \(canvasW)x\(canvasH)")
        processedResults.append((item.job.name, norm))
    }
}

// Contact sheet preview (1.5:1 cells so true relative head/body scale is directly visible!)
let cols = 6
let rows = (processedResults.count + cols - 1) / cols
let cellW = 270
let cellH = 210
let pw = cols * cellW
let ph = rows * cellH
let previewImg = NSImage(size: NSSize(width: pw, height: ph))
previewImg.lockFocus()

for y in stride(from: 0, to: ph, by: 20) {
    for x in stride(from: 0, to: pw, by: 20) {
        let dark = ((x / 20) + (y / 20)) % 2 == 0
        NSColor(calibratedRed: dark ? 0.22 : 0.27, green: dark ? 0.24 : 0.29, blue: dark ? 0.28 : 0.34, alpha: 1.0).setFill()
        NSRect(x: x, y: y, width: 20, height: 20).fill()
    }
}

for (i, (name, cg)) in processedResults.enumerated() {
    let col = i % cols
    let row = i / cols
    let x = col * cellW
    let y = ph - (row + 1) * cellH

    NSColor(calibratedRed: 1, green: 0.4, blue: 0.4, alpha: 0.45).setFill()
    NSRect(x: x + 12, y: y + 32, width: cellW - 24, height: 1).fill()

    let drawW = CGFloat(cellW - 24)
    let drawH = drawW / 1.5
    let drawRect = NSRect(x: CGFloat(x) + 12, y: CGFloat(y) + 28, width: drawW, height: drawH)
    NSImage(cgImage: cg, size: NSSize(width: canvasW, height: canvasH))
        .draw(in: drawRect, from: .zero, operation: .sourceOver, fraction: 1.0)

    let para = NSMutableParagraphStyle()
    para.alignment = .center
    let attrs: [NSAttributedString.Key: Any] = [
        .font: NSFont.monospacedSystemFont(ofSize: 14, weight: .semibold),
        .foregroundColor: NSColor.white,
        .paragraphStyle: para
    ]
    (name as NSString).draw(in: NSRect(x: x, y: y + 5, width: cellW, height: 20), withAttributes: attrs)
}
previewImg.unlockFocus()

if let tiff = previewImg.tiffRepresentation,
   let rep = NSBitmapImageRep(data: tiff),
   let jpg = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.90]) {
    try? jpg.write(to: URL(fileURLWithPath: previewPath))
    print("Preview saved -> \(previewPath)")
}
