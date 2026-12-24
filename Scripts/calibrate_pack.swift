import Foundation
import AVFoundation
import CoreImage
import AppKit
import CoreGraphics

// Automatic Pet Pack Calibrator & Manifest Generator
//
// Usage:
//   swift Scripts/calibrate_pack.swift <packDir> [--write] [--name "显示名称"] [--short "简称"]
//
// Scans `<packDir>/Clips/*.mov`, `<packDir>/Sprites/*.png`, and `<packDir>/Sounds/*`:
//   1. Measures canonical reference subject height from `idle.mov` (or `idle.png`)
//   2. Automatically detects `--full-height` clips (bottom foot margin higher than standard 0.86h studio baseline)
//   3. Computes suggested `clipScales`, `poseScales`, `capabilities`, and `sound.voiceFile`
//   4. Prints a clean calibration report (and with `--write`, writes/merges `<packDir>/manifest.json`)

let args = Array(CommandLine.arguments.dropFirst())
guard let packDir = args.first else {
    fputs("Usage: calibrate_pack <packDir> [--write] [--name \"Display Name\"] [--short \"Short\"]\n", stderr)
    exit(1)
}

var shouldWrite = false
var customName: String? = nil
var customShort: String? = nil
var idx = 1
while idx < args.count {
    switch args[idx] {
    case "--write": shouldWrite = true; idx += 1
    case "--name": if idx + 1 < args.count { customName = args[idx + 1] }; idx += 2
    case "--short": if idx + 1 < args.count { customShort = args[idx + 1] }; idx += 2
    default: idx += 1
    }
}

let fm = FileManager.default
let srgbCS = CGColorSpace(name: CGColorSpace.sRGB)!
let ciCtx = CIContext(options: [.workingColorSpace: srgbCS, .outputColorSpace: srgbCS])

struct BoxMetrics {
    let w: Int; let h: Int
    let minY: Int; let maxY: Int
    let imgW: Int; let imgH: Int
    var footMarginFrac: Double { Double(imgH - 1 - maxY) / Double(max(1, imgH)) }
    var heightFrac: Double { Double(h) / Double(max(1, imgH)) }
}

func measureCG(_ cg: CGImage) -> BoxMetrics? {
    let w = cg.width, h = cg.height
    var rgba = [UInt8](repeating: 0, count: w * h * 4)
    rgba.withUnsafeMutableBytes { rawBuf in
        let ctx = CGContext(
            data: rawBuf.baseAddress, width: w, height: h,
            bitsPerComponent: 8, bytesPerRow: w * 4,
            space: srgbCS, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
    }
    var minX = w, maxX = 0, minY = h, maxY = 0
    for y in 0..<h {
        let row = y * w * 4
        for x in 0..<w where rgba[row + x * 4 + 3] > 128 {
            if x < minX { minX = x }; if x > maxX { maxX = x }
            if y < minY { minY = y }; if y > maxY { maxY = y }
        }
    }
    guard maxY >= minY, maxX >= minX else { return nil }
    return BoxMetrics(w: maxX - minX + 1, h: maxY - minY + 1, minY: minY, maxY: maxY, imgW: w, imgH: h)
}

func firstFrame(of url: URL) -> CGImage? {
    let asset = AVURLAsset(url: url)
    guard let track = asset.tracks(withMediaType: .video).first else { return nil }
    let w = Int(track.naturalSize.width), h = Int(track.naturalSize.height)
    guard let reader = try? AVAssetReader(asset: asset) else { return nil }
    let out = AVAssetReaderTrackOutput(track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
    reader.add(out)
    reader.startReading()
    guard let sb = out.copyNextSampleBuffer(), let pb = CMSampleBufferGetImageBuffer(sb) else { return nil }
    return ciCtx.createCGImage(CIImage(cvPixelBuffer: pb), from: CGRect(x: 0, y: 0, width: w, height: h))
}

let packURL = URL(fileURLWithPath: packDir)
let packID = packURL.lastPathComponent
let clipsDir = packURL.appendingPathComponent("Clips")
let spritesDir = packURL.appendingPathComponent("Sprites")
let soundsDir = packURL.appendingPathComponent("Sounds")

let movFiles = (try? fm.contentsOfDirectory(atPath: clipsDir.path).filter { $0.hasSuffix(".mov") }.sorted()) ?? []
let pngFiles = (try? fm.contentsOfDirectory(atPath: spritesDir.path).filter { $0.hasSuffix(".png") }.sorted()) ?? []
let audioExts: Set<String> = ["m4a", "wav", "mp3", "aiff", "caf"]
let voiceFile = (try? fm.contentsOfDirectory(atPath: soundsDir.path).sorted().first { audioExts.contains(($0 as NSString).pathExtension.lowercased()) })

// Measure canonical `idle` reference height fraction
let refBox: BoxMetrics? = {
    let idleMov = clipsDir.appendingPathComponent("idle.mov")
    if fm.fileExists(atPath: idleMov.path), let cg = firstFrame(of: idleMov) { return measureCG(cg) }
    let idlePng = spritesDir.appendingPathComponent("idle.png")
    if fm.fileExists(atPath: idlePng.path), let cg = NSImage(contentsOf: idlePng)?.cgImage(forProposedRect: nil, context: nil, hints: nil) { return measureCG(cg) }
    return nil
}()

let refHeightFrac = refBox?.heightFrac ?? 0.78
print("==> Calibrating Pet Pack '\(packID)': clips=\(movFiles.count), sprites=\(pngFiles.count), voice=\(voiceFile ?? "none"), refH=\(String(format: "%.3f", refHeightFrac))")

var fullHeightClips: [String] = []
var clipScales: [String: Double] = [:]
for f in movFiles {
    let name = (f as NSString).deletingPathExtension
    guard let cg = firstFrame(of: clipsDir.appendingPathComponent(f)), let m = measureCG(cg) else { continue }
    let isFullH = m.footMarginFrac > 0.065 && name != "drag" && name != "wall_climb" && name != "perch"
    if isFullH { fullHeightClips.append(name) }
    let skipAutoScale = name.contains("_to_") || name.hasPrefix("sleep") || name.hasPrefix("belly") || name == "ipad"
    let rawScale = (isFullH && !skipAutoScale) ? round((refHeightFrac / max(0.35, m.heightFrac)) * 100.0) / 100.0 : 1.0
    let suggestedScale = min(1.38, max(0.75, rawScale))
    if abs(suggestedScale - 1.0) >= 0.04 {
        clipScales[name] = suggestedScale
    }
    print(String(format: "  MOV %-24s hFrac=%.3f footMargin=%.3f fullH=%@ scale=%.2f",
                 (name as NSString).utf8String!, m.heightFrac, m.footMarginFrac, isFullH ? "YES" : "no ", suggestedScale))
}

let hasSet = Set(movFiles.map { ($0 as NSString).deletingPathExtension } + pngFiles.map { ($0 as NSString).deletingPathExtension })
var soundDict: [String: Any] = [
    "defaultVolume": 0.72,
    "pitchRange": [0.96, 1.05]
]
if let vf = voiceFile {
    soundDict["voiceFile"] = vf
}
let manifest: [String: Any] = [
    "schemaVersion": 1,
    "id": packID,
    "displayName": customName ?? packID,
    "shortName": customShort ?? customName ?? packID,
    "order": 100,
    "ui": [
        "statusBarSymbol": "pawprint.fill",
        "statusBarEmoji": "🐾",
        "voiceBubbles": ["~", "♡"]
    ],
    "sound": soundDict,
    "capabilities": [
        "windowPerch": hasSet.contains("perch"),
        "wallClimb": hasSet.contains("wall_climb"),
        "groom": hasSet.contains("groom"),
        "belly": hasSet.contains("belly"),
        "tablet": hasSet.contains("ipad"),
        "sleepZzzVariants": ["sleep"]
    ],
    "rendering": [
        "defaultGroundHang": 0.032,
        "fullHeightClips": fullHeightClips,
        "fullHeightOffsetY": -0.070,
        "clipScales": clipScales
    ]
]

if shouldWrite {
    let dst = packURL.appendingPathComponent("manifest.json")
    let data = try! JSONSerialization.data(withJSONObject: manifest, options: [.prettyPrinted, .sortedKeys])
    try! data.write(to: dst)
    print("==> Wrote \(dst.path)")
} else {
    print("==> Dry-run complete (pass --write to generate \(packURL.appendingPathComponent("manifest.json").path))")
}
