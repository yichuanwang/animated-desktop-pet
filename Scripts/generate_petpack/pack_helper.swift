import AVFoundation
import AppKit
import CoreGraphics
import CoreImage
import Foundation
import ImageIO
import UniformTypeIdentifiers

// Native macOS helper for Scripts/generate_petpack/generate_petpack.py
// Subcommands:
//   extract-frames <videoPath> <outDir> [count=3]
//   probe-video <videoPath>
//   extract-sprites <clipsDir> <spritesDir> [clipToSpriteJson]
//   audit-pack <packDir>

let srgbCS = CGColorSpace(name: CGColorSpace.sRGB)!
let ciCtx = CIContext(options: [.workingColorSpace: srgbCS, .outputColorSpace: srgbCS])

func writeJSON(_ obj: Any) {
    let data = try! JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys])
    FileHandle.standardOutput.write(data)
    FileHandle.standardOutput.write(Data("\n".utf8))
}

func fail(_ msg: String) -> Never {
    fputs("ERROR: \(msg)\n", stderr)
    exit(1)
}

func saveJPEG(_ cg: CGImage, to url: URL, quality: CGFloat = 0.92) throws {
    guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else {
        throw NSError(domain: "pack_helper", code: 1, userInfo: [NSLocalizedDescriptionKey: "Failed to create JPEG destination"])
    }
    let opts: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: quality]
    CGImageDestinationAddImage(dest, cg, opts as CFDictionary)
    if !CGImageDestinationFinalize(dest) {
        throw NSError(domain: "pack_helper", code: 2, userInfo: [NSLocalizedDescriptionKey: "Failed to write JPEG"])
    }
}

func savePNG(_ cg: CGImage, to url: URL) throws {
    guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
        throw NSError(domain: "pack_helper", code: 3, userInfo: [NSLocalizedDescriptionKey: "Failed to create PNG destination"])
    }
    CGImageDestinationAddImage(dest, cg, nil)
    if !CGImageDestinationFinalize(dest) {
        throw NSError(domain: "pack_helper", code: 4, userInfo: [NSLocalizedDescriptionKey: "Failed to write PNG"])
    }
}

func sharpnessScore(_ cg: CGImage) -> Double {
    let sw = 240
    let sh = max(60, Int(round(Double(cg.height) * Double(sw) / Double(max(1, cg.width)))))
    var rgba = [UInt8](repeating: 0, count: sw * sh * 4)
    rgba.withUnsafeMutableBytes { raw in
        guard let ctx = CGContext(
            data: raw.baseAddress, width: sw, height: sh,
            bitsPerComponent: 8, bytesPerRow: sw * 4,
            space: srgbCS, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return }
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: sw, height: sh))
    }
    var gray = [Double](repeating: 0, count: sw * sh)
    for i in 0..<(sw * sh) {
        let idx = i * 4
        gray[i] = 0.299 * Double(rgba[idx]) + 0.587 * Double(rgba[idx + 1]) + 0.114 * Double(rgba[idx + 2])
    }
    var lapSum = 0.0
    var lapSq = 0.0
    var count = 0.0
    for y in 1..<(sh - 1) {
        for x in 1..<(sw - 1) {
            let c = y * sw + x
            let lap = abs(-4.0 * gray[c] + gray[c - 1] + gray[c + 1] + gray[c - sw] + gray[c + sw])
            lapSum += lap
            lapSq += lap * lap
            count += 1.0
        }
    }
    guard count > 0 else { return 0 }
    let mean = lapSum / count
    let variance = max(0, lapSq / count - mean * mean)
    return variance
}

func cmdExtractFrames(videoPath: String, outDir: String, count: Int) {
    let srcURL = URL(fileURLWithPath: videoPath)
    let outURL = URL(fileURLWithPath: outDir)
    try? FileManager.default.createDirectory(at: outURL, withIntermediateDirectories: true)

    let asset = AVURLAsset(url: srcURL)
    let dur = CMTimeGetSeconds(asset.duration)
    guard dur > 0.05 else { fail("Invalid or empty video: \(videoPath)") }

    let gen = AVAssetImageGenerator(asset: asset)
    gen.appliesPreferredTrackTransform = true
    gen.requestedTimeToleranceBefore = CMTime(seconds: 0.15, preferredTimescale: 600)
    gen.requestedTimeToleranceAfter = CMTime(seconds: 0.15, preferredTimescale: 600)
    gen.maximumSize = CGSize(width: 1920, height: 1920)

    let sampleCount = max(count * 4, min(24, Int(dur * 3.0)))
    struct Candidate {
        let time: Double
        let score: Double
        let image: CGImage
    }
    var candidates: [Candidate] = []
    for i in 0..<sampleCount {
        let frac = (Double(i) + 0.5) / Double(sampleCount)
        let t = max(0.05, min(dur - 0.05, dur * frac))
        var actual = CMTime.zero
        if let cg = try? gen.copyCGImage(at: CMTime(seconds: t, preferredTimescale: 600), actualTime: &actual) {
            candidates.append(Candidate(time: CMTimeGetSeconds(actual), score: sharpnessScore(cg), image: cg))
        }
    }
    guard !candidates.isEmpty else { fail("Could not decode any frames from \(videoPath)") }

    let targetCount = max(1, min(count, candidates.count))
    let minGap = dur / Double(targetCount + 1) * 0.55
    let sorted = candidates.sorted { $0.score > $1.score }
    var picked: [Candidate] = []
    for c in sorted {
        if picked.allSatisfy({ abs($0.time - c.time) >= minGap }) {
            picked.append(c)
            if picked.count >= targetCount { break }
        }
    }
    if picked.count < targetCount {
        for c in sorted where !picked.contains(where: { abs($0.time - c.time) < 1e-3 }) {
            picked.append(c)
            if picked.count >= targetCount { break }
        }
    }
    picked.sort { $0.time < $1.time }

    let stem = srcURL.deletingPathExtension().lastPathComponent
        .replacingOccurrences(of: " ", with: "_")
    var outputs: [[String: Any]] = []
    for (idx, p) in picked.enumerated() {
        let fileURL = outURL.appendingPathComponent(String(format: "ref_%@_%02d.jpg", stem, idx + 1))
        do {
            try saveJPEG(p.image, to: fileURL, quality: 0.93)
            outputs.append([
                "path": fileURL.path,
                "time": round(p.time * 100.0) / 100.0,
                "sharpness": round(p.score * 10.0) / 10.0,
                "width": p.image.width,
                "height": p.image.height
            ])
        } catch {
            fail("Failed saving frame: \(error.localizedDescription)")
        }
    }
    writeJSON([
        "source": videoPath,
        "duration": round(dur * 1000.0) / 1000.0,
        "frames": outputs
    ])
}

func cmdProbeVideo(videoPath: String) {
    let asset = AVURLAsset(url: URL(fileURLWithPath: videoPath))
    let dur = CMTimeGetSeconds(asset.duration)
    guard let track = asset.tracks(withMediaType: .video).first else {
        fail("No video track found in \(videoPath)")
    }
    let size = track.naturalSize.applying(track.preferredTransform)
    let fps = Double(track.nominalFrameRate)
    writeJSON([
        "path": videoPath,
        "duration": round(dur * 1000.0) / 1000.0,
        "width": Int(round(abs(size.width))),
        "height": Int(round(abs(size.height))),
        "fps": round(fps * 100.0) / 100.0
    ])
}

struct AlphaFrameAnalysis {
    let w: Int
    let h: Int
    let minX: Int
    let maxX: Int
    let minY: Int
    let maxY: Int
    let opaqueCount: Int
    let topClip: Int
    let bottomClip: Int
    let leftClip: Int
    let rightClip: Int
    let mask: [Bool]

    var boxW: Int { maxX >= minX ? (maxX - minX + 1) : 0 }
    var boxH: Int { maxY >= minY ? (maxY - minY + 1) : 0 }
    var heightFrac: Double { Double(boxH) / Double(max(1, h)) }
    var widthFrac: Double { Double(boxW) / Double(max(1, w)) }
    var footMarginFrac: Double { Double(h - 1 - maxY) / Double(max(1, h)) }
    var bottomYFrac: Double { Double(maxY) / Double(max(1, h)) }
    var topYFrac: Double { Double(minY) / Double(max(1, h)) }
    var centerXFrac: Double { Double(minX + maxX) * 0.5 / Double(max(1, w)) }

    func toDict() -> [String: Any] {
        return [
            "minX": minX, "maxX": maxX, "minY": minY, "maxY": maxY,
            "boxW": boxW, "boxH": boxH,
            "heightFrac": round(heightFrac * 10000.0) / 10000.0,
            "widthFrac": round(widthFrac * 10000.0) / 10000.0,
            "footMarginFrac": round(footMarginFrac * 10000.0) / 10000.0,
            "bottomYFrac": round(bottomYFrac * 10000.0) / 10000.0,
            "topYFrac": round(topYFrac * 10000.0) / 10000.0,
            "centerXFrac": round(centerXFrac * 10000.0) / 10000.0,
            "opaquePixels": opaqueCount,
            "clips": [topClip, bottomClip, leftClip, rightClip]
        ]
    }
}

func analyzeAlpha(_ cg: CGImage) -> AlphaFrameAnalysis {
    let w = cg.width
    let h = cg.height
    var rgba = [UInt8](repeating: 0, count: w * h * 4)
    rgba.withUnsafeMutableBytes { raw in
        let ctx = CGContext(
            data: raw.baseAddress, width: w, height: h,
            bitsPerComponent: 8, bytesPerRow: w * 4,
            space: srgbCS, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
    }
    var minX = w, maxX = -1, minY = h, maxY = -1
    var opaque = 0
    var topC = 0, botC = 0, leftC = 0, rightC = 0
    var mask = [Bool](repeating: false, count: w * h)
    for y in 0..<h {
        let row = y * w
        for x in 0..<w {
            let a = rgba[(row + x) * 4 + 3]
            if a > 80 {
                mask[row + x] = true
                opaque += 1
                if x < minX { minX = x }
                if x > maxX { maxX = x }
                if y < minY { minY = y }
                if y > maxY { maxY = y }
                if y <= 1 { topC += 1 }
                if y >= h - 2 { botC += 1 }
                if x <= 1 { leftC += 1 }
                if x >= w - 2 { rightC += 1 }
            }
        }
    }
    if maxX < minX {
        minX = 0; maxX = 0; minY = 0; maxY = 0
    }
    return AlphaFrameAnalysis(
        w: w, h: h, minX: minX, maxX: maxX, minY: minY, maxY: maxY,
        opaqueCount: opaque, topClip: topC, bottomClip: botC, leftClip: leftC, rightClip: rightC,
        mask: mask
    )
}

func maskIoU(_ a: AlphaFrameAnalysis, _ b: AlphaFrameAnalysis) -> Double {
    guard a.w == b.w && a.h == b.h else { return 0 }
    var inter = 0
    var uni = 0
    for i in 0..<a.mask.count {
        let ma = a.mask[i]
        let mb = b.mask[i]
        if ma && mb { inter += 1 }
        if ma || mb { uni += 1 }
    }
    return uni > 0 ? Double(inter) / Double(uni) : 0
}

struct ClipDecodeSummary {
    let width: Int
    let height: Int
    let frameCount: Int
    let duration: Double
    let fps: Double
    let firstFrame: CGImage?
    let middleFrame: CGImage?
    let lastFrame: CGImage?
    let maxClips: [Int]
}

func decodeClipSummary(_ url: URL) -> ClipDecodeSummary? {
    let asset = AVURLAsset(url: url)
    guard let track = asset.tracks(withMediaType: .video).first else { return nil }
    let w = Int(track.naturalSize.width)
    let h = Int(track.naturalSize.height)
    let dur = CMTimeGetSeconds(asset.duration)
    let nomFPS = Double(track.nominalFrameRate)
    guard let reader = try? AVAssetReader(asset: asset) else { return nil }
    let out = AVAssetReaderTrackOutput(
        track: track,
        outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
    )
    reader.add(out)
    guard reader.startReading() else { return nil }

    var frames: [CGImage] = []
    while let sb = out.copyNextSampleBuffer(), let pb = CMSampleBufferGetImageBuffer(sb) {
        if let cg = ciCtx.createCGImage(CIImage(cvPixelBuffer: pb), from: CGRect(x: 0, y: 0, width: w, height: h)) {
            frames.append(cg)
        }
    }
    guard !frames.isEmpty else { return nil }

    // Sample up to 12 frames across clip for worst-case edge clipping
    var maxClips = [0, 0, 0, 0]
    let step = max(1, frames.count / 12)
    var sampleIndices = Array(stride(from: 0, to: frames.count, by: step))
    if sampleIndices.last != frames.count - 1 { sampleIndices.append(frames.count - 1) }
    for idx in sampleIndices {
        let an = analyzeAlpha(frames[idx])
        maxClips[0] = max(maxClips[0], an.topClip)
        maxClips[1] = max(maxClips[1], an.bottomClip)
        maxClips[2] = max(maxClips[2], an.leftClip)
        maxClips[3] = max(maxClips[3], an.rightClip)
    }

    let effFPS = nomFPS > 0.1 ? nomFPS : (dur > 0.01 ? Double(frames.count) / dur : 24.0)
    return ClipDecodeSummary(
        width: w,
        height: h,
        frameCount: frames.count,
        duration: dur,
        fps: effFPS,
        firstFrame: frames.first,
        middleFrame: frames[frames.count / 2],
        lastFrame: frames.last,
        maxClips: maxClips
    )
}

func cmdExtractSprites(clipsDir: String, spritesDir: String, mappingJSON: String?) {
    let fm = FileManager.default
    let clipsURL = URL(fileURLWithPath: clipsDir)
    let spritesURL = URL(fileURLWithPath: spritesDir)
    try? fm.createDirectory(at: spritesURL, withIntermediateDirectories: true)

    var mapping: [String: String] = [
        "idle": "idle",
        "walk": "walk",
        "sleep": "sleep",
        "petted": "petted",
        "groom": "groom",
        "belly": "belly",
        "perch": "perch",
        "run": "run"
    ]
    if let jsonStr = mappingJSON,
       let data = jsonStr.data(using: .utf8),
       let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: String] {
        for (k, v) in parsed { mapping[k] = v }
    }

    var written: [String] = []
    for (clipName, spriteName) in mapping.sorted(by: { $0.key < $1.key }) {
        let movURL = clipsURL.appendingPathComponent("\(clipName).mov")
        guard fm.fileExists(atPath: movURL.path) else { continue }
        guard let summary = decodeClipSummary(movURL) else { continue }
        let useFirstFrame = (clipName == "idle" || spriteName == "fall" || clipName == "land")
        let chosen = useFirstFrame ? summary.firstFrame : (summary.middleFrame ?? summary.firstFrame)
        guard let cg = chosen else { continue }
        let outPNG = spritesURL.appendingPathComponent("\(spriteName).png")
        do {
            try savePNG(cg, to: outPNG)
            written.append(outPNG.lastPathComponent)
        } catch {
            fail("Failed writing sprite \(outPNG.path): \(error.localizedDescription)")
        }
    }

    // Ensure `fall.png` fallback exists (reuse idle.png if no dedicated fall sprite was provided)
    let idlePNG = spritesURL.appendingPathComponent("idle.png")
    let fallPNG = spritesURL.appendingPathComponent("fall.png")
    if fm.fileExists(atPath: idlePNG.path) && !fm.fileExists(atPath: fallPNG.path) {
        try? fm.copyItem(at: idlePNG, to: fallPNG)
        written.append("fall.png")
    }

    writeJSON(["written": written.sorted()])
}

func cmdAuditPack(packDir: String) {
    let fm = FileManager.default
    let packURL = URL(fileURLWithPath: packDir)
    let clipsURL = packURL.appendingPathComponent("Clips")
    let spritesURL = packURL.appendingPathComponent("Sprites")
    let soundsURL = packURL.appendingPathComponent("Sounds")

    let movFiles = ((try? fm.contentsOfDirectory(atPath: clipsURL.path)) ?? [])
        .filter { $0.hasSuffix(".mov") }.sorted()
    let pngFiles = ((try? fm.contentsOfDirectory(atPath: spritesURL.path)) ?? [])
        .filter { $0.hasSuffix(".png") }.sorted()
    let audioExts: Set<String> = ["m4a", "wav", "mp3", "aiff", "caf"]
    let soundFiles = ((try? fm.contentsOfDirectory(atPath: soundsURL.path)) ?? [])
        .filter { audioExts.contains(($0 as NSString).pathExtension.lowercased()) }.sorted()

    // Measure idle reference first
    var idleFirstAnalysis: AlphaFrameAnalysis? = nil
    let idleMovURL = clipsURL.appendingPathComponent("idle.mov")
    if fm.fileExists(atPath: idleMovURL.path),
       let s = decodeClipSummary(idleMovURL),
       let f0 = s.firstFrame {
        idleFirstAnalysis = analyzeAlpha(f0)
    } else {
        let idlePngURL = spritesURL.appendingPathComponent("idle.png")
        if fm.fileExists(atPath: idlePngURL.path),
           let cg = NSImage(contentsOf: idlePngURL)?.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            idleFirstAnalysis = analyzeAlpha(cg)
        }
    }

    let refH = idleFirstAnalysis?.heightFrac ?? 0.78
    let refBottomY = idleFirstAnalysis?.bottomYFrac ?? 0.96

    var clipReports: [[String: Any]] = []
    for f in movFiles {
        let name = (f as NSString).deletingPathExtension
        let url = clipsURL.appendingPathComponent(f)
        guard let sum = decodeClipSummary(url), let f0 = sum.firstFrame, let fN = sum.lastFrame else {
            clipReports.append(["name": name, "error": "Failed to decode video"])
            continue
        }
        let a0 = analyzeAlpha(f0)
        let aN = analyzeAlpha(fN)
        let loopIoU = maskIoU(a0, aN)
        let firstIdleIoU = idleFirstAnalysis.map { maskIoU(a0, $0) }
        let lastIdleIoU = idleFirstAnalysis.map { maskIoU(aN, $0) }

        let isFullHeight = a0.footMarginFrac > 0.065 && name != "drag" && name != "wall_climb" && name != "perch"
        // Compute scale & offsetY that matches idle's exact seated height and floor baseline when calibrated
        // For treat/prop clips (where the last frame returns cleanly to idle without prop), prefer aN!
        let refFrameForCal = (name.hasPrefix("eat_") || name.hasSuffix("_to_idle")) ? aN : a0
        let rawScale = refH / max(0.25, refFrameForCal.heightFrac)
        let suggestedScale = round(min(1.42, max(0.75, rawScale)) * 1000.0) / 1000.0
        // PetPanel anchors scale transforms at bottom-center (y_from_bottom = 0), so a clip's foot
        // sits at `footMarginFrac * suggestedScale` above bottom; shift to match idle's `refFootMargin`.
        let refFootMargin = 1.0 - refBottomY
        let scaledFootDelta = refFootMargin - refFrameForCal.footMarginFrac * suggestedScale
        let suggestedOffsetY = round(max(-0.18, min(0.10, scaledFootDelta)) * 1000.0) / 1000.0

        var item: [String: Any] = [
            "name": name,
            "width": sum.width,
            "height": sum.height,
            "frameCount": sum.frameCount,
            "duration": round(sum.duration * 1000.0) / 1000.0,
            "fps": round(sum.fps * 100.0) / 100.0,
            "first": a0.toDict(),
            "last": aN.toDict(),
            "maxClips": sum.maxClips,
            "loopIoU": round(loopIoU * 10000.0) / 10000.0,
            "isFullHeight": isFullHeight,
            "suggestedScale": suggestedScale,
            "suggestedOffsetY": suggestedOffsetY
        ]
        if let v = firstIdleIoU { item["firstVsIdleIoU"] = round(v * 10000.0) / 10000.0 }
        if let v = lastIdleIoU { item["lastVsIdleIoU"] = round(v * 10000.0) / 10000.0 }
        clipReports.append(item)
    }

    var spriteReports: [[String: Any]] = []
    for f in pngFiles {
        let name = (f as NSString).deletingPathExtension
        let url = spritesURL.appendingPathComponent(f)
        if let cg = NSImage(contentsOf: url)?.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            let a = analyzeAlpha(cg)
            spriteReports.append([
                "name": name,
                "width": cg.width,
                "height": cg.height,
                "opaquePixels": a.opaqueCount,
                "heightFrac": round(a.heightFrac * 10000.0) / 10000.0,
                "clips": [a.topClip, a.bottomClip, a.leftClip, a.rightClip]
            ])
        }
    }

    writeJSON([
        "packDir": packDir,
        "refHeightFrac": round(refH * 10000.0) / 10000.0,
        "refBottomYFrac": round(refBottomY * 10000.0) / 10000.0,
        "clips": clipReports,
        "sprites": spriteReports,
        "sounds": soundFiles
    ])
}

let args = Array(CommandLine.arguments.dropFirst())
guard let cmd = args.first else {
    fail("Usage: pack_helper <extract-frames|probe-video|extract-sprites|audit-pack> ...")
}

switch cmd {
case "extract-frames":
    guard args.count >= 3 else { fail("Usage: pack_helper extract-frames <videoPath> <outDir> [count]") }
    let count = args.count >= 4 ? (Int(args[3]) ?? 3) : 3
    cmdExtractFrames(videoPath: args[1], outDir: args[2], count: count)
case "probe-video":
    guard args.count >= 2 else { fail("Usage: pack_helper probe-video <videoPath>") }
    cmdProbeVideo(videoPath: args[1])
case "extract-sprites":
    guard args.count >= 3 else { fail("Usage: pack_helper extract-sprites <clipsDir> <spritesDir> [mappingJson]") }
    cmdExtractSprites(clipsDir: args[1], spritesDir: args[2], mappingJSON: args.count >= 4 ? args[3] : nil)
case "audit-pack":
    guard args.count >= 2 else { fail("Usage: pack_helper audit-pack <packDir>") }
    cmdAuditPack(packDir: args[1])
default:
    fail("Unknown subcommand: \(cmd)")
}
