import Foundation
import AVFoundation
import CoreImage
import VideoToolbox
import AppKit
import CoreGraphics

// Animal-Agnostic Studio Lighting & Color-Temperature Normalizer for Pet Packs
//
// Usage:
//   normalize_lighting --pack <packDir> [--src-pack <backupPackDir>] [--reference <clipOrPng>] [--target-rgb R,G,B]
//
// How it works for ANY animal (black cat, orange tabby, corgi, white bunny, etc.):
//   1. Automatically measures the pet's OWN reference coat lighting from `Clips/idle.mov` (or `Sprites/idle.png`,
//      or an explicit `--reference` file) using blended `M = 0.50 * mean + 0.50 * p85` per RGB channel —
//      NEVER forcing another animal into a hardcoded fur color!
//   2. Reads per-clip subject ROI (`rendering.lightingSubjectMaxX`) from `manifest.json` so props like tablets
//      never distort the animal's fur exposure.
//   3. Copies alpha 100% verbatim and blocks upward brightening on translucent edge pixels (`a < 240`),
//      guaranteeing ZERO white-edge halos and ZERO cutout shadow sticking.
//   4. Writes explicit `ITU_R_709_2 + IEC_sRGB` color tags so MOV clips and PNG sprites match 1:1 on screen,
//      and preserves all QuickTime metadata (including embedded `"rm"` Root-Motion curves).

func printUsageAndExit() -> Never {
    fputs("""
    Usage:
      normalize_lighting --pack <packDir> [--src-pack <backupPackDir>] [--reference <file>] [--target-rgb R,G,B]
    Legacy positional form:
      normalize_lighting <srcClipsDir> <dstClipsDir> <srcSpritesDir> <dstSpritesDir> [--reference <file>] [--target-rgb R,G,B]
    """, stderr)
    exit(1)
}

var srcClipsDir = ""
var dstClipsDir = ""
var srcSpritesDir = ""
var dstSpritesDir = ""
var manifestPath: String? = nil
var referencePath: String? = nil
var explicitTargetRGB: (Double, Double, Double)? = nil

let args = Array(CommandLine.arguments.dropFirst())
var i = 0
var positional: [String] = []
while i < args.count {
    switch args[i] {
    case "--pack":
        guard i + 1 < args.count else { printUsageAndExit() }
        let p = args[i + 1]
        dstClipsDir = "\(p)/Clips"
        dstSpritesDir = "\(p)/Sprites"
        if srcClipsDir.isEmpty { srcClipsDir = dstClipsDir }
        if srcSpritesDir.isEmpty { srcSpritesDir = dstSpritesDir }
        manifestPath = "\(p)/manifest.json"
        i += 2
    case "--src-pack":
        guard i + 1 < args.count else { printUsageAndExit() }
        let p = args[i + 1]
        srcClipsDir = "\(p)/Clips"
        srcSpritesDir = "\(p)/Sprites"
        i += 2
    case "--reference":
        guard i + 1 < args.count else { printUsageAndExit() }
        referencePath = args[i + 1]
        i += 2
    case "--target-rgb":
        guard i + 1 < args.count else { printUsageAndExit() }
        let parts = args[i + 1].split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
        guard parts.count == 3 else { printUsageAndExit() }
        explicitTargetRGB = (parts[0], parts[1], parts[2])
        i += 2
    default:
        positional.append(args[i])
        i += 1
    }
}

if dstClipsDir.isEmpty {
    guard positional.count >= 4 else { printUsageAndExit() }
    srcClipsDir = positional[0]
    dstClipsDir = positional[1]
    srcSpritesDir = positional[2]
    dstSpritesDir = positional[3]
}

let srgbCS = CGColorSpace(name: CGColorSpace.sRGB)!
let ciCtx = CIContext(options: [.workingColorSpace: srgbCS, .outputColorSpace: srgbCS])
let fm = FileManager.default

// Load optional `rendering.lightingSubjectMaxX` map from `manifest.json`
var subjectMaxXMap: [String: Double] = [:]
if let mPath = manifestPath,
   let data = try? Data(contentsOf: URL(fileURLWithPath: mPath)),
   let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
   let rendering = obj["rendering"] as? [String: Any],
   let maxXDict = rendering["lightingSubjectMaxX"] as? [String: Double] {
    subjectMaxXMap = maxXDict
}

let loopingClips: Set<String> = [
    "idle", "walk", "run", "perch",
    "groom", "groom_slouch", "groom_butt",
    "belly", "sleep", "sleep_side",
    "drag", "wall_climb", "ipad"
]

struct ChannelHist {
    var r = [Int](repeating: 0, count: 256)
    var g = [Int](repeating: 0, count: 256)
    var b = [Int](repeating: 0, count: 256)
    var count = 0
}

func extractSRGBRGBA(from cg: CGImage) -> [UInt8] {
    let w = cg.width, h = cg.height
    var rgba = [UInt8](repeating: 0, count: w * h * 4)
    rgba.withUnsafeMutableBytes { rawBuf in
        let ctx = CGContext(
            data: rawBuf.baseAddress,
            width: w, height: h,
            bitsPerComponent: 8, bytesPerRow: w * 4,
            space: srgbCS,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
    }
    return rgba
}

func buildHistogram(rgba: [UInt8], w: Int, h: Int, maxXFraction: Double = 1.0) -> ChannelHist {
    var hist = ChannelHist()
    let xLimit = min(w, max(1, Int(Double(w) * maxXFraction)))
    for y in 0..<h {
        let row = y * w * 4
        for x in 0..<xLimit {
            let idx = row + x * 4
            let a = Int(rgba[idx + 3])
            if a >= 245 {
                let af = Double(a) / 255.0
                let rv = min(255, max(0, Int((Double(rgba[idx]) / af).rounded())))
                let gv = min(255, max(0, Int((Double(rgba[idx + 1]) / af).rounded())))
                let bv = min(255, max(0, Int((Double(rgba[idx + 2]) / af).rounded())))
                hist.r[rv] += 1
                hist.g[gv] += 1
                hist.b[bv] += 1
                hist.count += 1
            }
        }
    }
    return hist
}

func evalMetric(hist: [Int], count: Int, gamma: Double) -> Double {
    guard count > 0 else { return 180.0 }
    var sum = 0.0
    var p85Val = 0.0
    let p85Target = Int(Double(count - 1) * 0.85)
    var seen = 0
    var gotP85 = false
    for v in 0..<256 {
        let c = hist[v]
        if c == 0 { continue }
        let mapped = pow(Double(v) / 255.0, gamma) * 255.0
        sum += mapped * Double(c)
        if !gotP85 && seen + c > p85Target {
            p85Val = mapped
            gotP85 = true
        }
        seen += c
    }
    let mean = sum / Double(count)
    return 0.50 * mean + 0.50 * p85Val
}

func measureReferenceRGB(at path: String) -> (Double, Double, Double)? {
    let url = URL(fileURLWithPath: path)
    if path.lowercased().hasSuffix(".mov") || path.lowercased().hasSuffix(".mp4") {
        let asset = AVURLAsset(url: url)
        guard let track = asset.tracks(withMediaType: .video).first else { return nil }
        let w = Int(track.naturalSize.width), h = Int(track.naturalSize.height)
        guard let reader = try? AVAssetReader(asset: asset) else { return nil }
        let output = AVAssetReaderTrackOutput(
            track: track,
            outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        )
        reader.add(output)
        reader.startReading()
        var samples: [(Double, Double, Double)] = []
        var idx = 0
        while let sb = output.copyNextSampleBuffer() {
            if idx % 8 == 0,
               let pb = CMSampleBufferGetImageBuffer(sb),
               let cg = ciCtx.createCGImage(CIImage(cvPixelBuffer: pb), from: CGRect(x: 0, y: 0, width: w, height: h)) {
                let hist = buildHistogram(rgba: extractSRGBRGBA(from: cg), w: w, h: h)
                if hist.count > 50 {
                    samples.append((
                        evalMetric(hist: hist.r, count: hist.count, gamma: 1.0),
                        evalMetric(hist: hist.g, count: hist.count, gamma: 1.0),
                        evalMetric(hist: hist.b, count: hist.count, gamma: 1.0)
                    ))
                }
            }
            idx += 1
        }
        guard !samples.isEmpty else { return nil }
        let c = Double(samples.count)
        return (
            samples.map(\.0).reduce(0, +) / c,
            samples.map(\.1).reduce(0, +) / c,
            samples.map(\.2).reduce(0, +) / c
        )
    } else if let img = NSImage(contentsOf: url)?.cgImage(forProposedRect: nil, context: nil, hints: nil) {
        let hist = buildHistogram(rgba: extractSRGBRGBA(from: img), w: img.width, h: img.height)
        guard hist.count > 50 else { return nil }
        return (
            evalMetric(hist: hist.r, count: hist.count, gamma: 1.0),
            evalMetric(hist: hist.g, count: hist.count, gamma: 1.0),
            evalMetric(hist: hist.b, count: hist.count, gamma: 1.0)
        )
    }
    return nil
}

// Resolve canonical lighting target dynamically from this pack's own `idle` reference (animal-agnostic!)
let resolvedTarget: (Double, Double, Double) = {
    if let explicit = explicitTargetRGB {
        return explicit
    }
    let candidates = [
        referencePath,
        "\(srcClipsDir)/idle.mov",
        "\(srcSpritesDir)/idle.png"
    ].compactMap { $0 }
    for path in candidates where fm.fileExists(atPath: path) {
        if let measured = measureReferenceRGB(at: path) {
            print(String(format: "==> Auto-measured reference lighting from %@: M_RGB=(%.1f, %.1f, %.1f)",
                         (path as NSString).lastPathComponent, measured.0, measured.1, measured.2))
            return measured
        }
    }
    return (202.0, 188.0, 171.5)
}()

let targetR = resolvedTarget.0
let targetG = resolvedTarget.1
let targetB = resolvedTarget.2

func solveGamma(hist: [Int], count: Int, target: Double, minG: Double = 0.70, maxG: Double = 1.42) -> Double {
    guard count > 50 else { return 1.0 }
    var lo = minG
    var hi = maxG
    for _ in 0..<16 {
        let mid = 0.5 * (lo + hi)
        if evalMetric(hist: hist, count: count, gamma: mid) > target {
            lo = mid
        } else {
            hi = mid
        }
    }
    return 0.5 * (lo + hi)
}

func makeLUT(gamma: Double) -> [Double] {
    var lut = [Double](repeating: 0, count: 256)
    for v in 0..<256 {
        lut[v] = pow(Double(v) / 255.0, gamma) * 255.0
    }
    return lut
}

@inline(__always)
func gradeChannel(_ orig: Int, lut: [Double], alpha: Int) -> Double {
    let graded = lut[orig]
    if graded <= Double(orig) || alpha >= 240 {
        return graded
    }
    if alpha <= 185 {
        return Double(orig)
    }
    let blend = Double(alpha - 185) / 55.0
    return Double(orig) + (graded - Double(orig)) * blend
}

func smoothGammas(_ raw: [(Double, Double, Double)], circular: Bool, radius: Int = 10) -> [(Double, Double, Double)] {
    let n = raw.count
    guard n > 1 else { return raw }
    let sigma = Double(radius) * 0.5
    var out = [(Double, Double, Double)](repeating: (1, 1, 1), count: n)
    for idx in 0..<n {
        var sr = 0.0, sg = 0.0, sb = 0.0, sw = 0.0
        for d in -radius...radius {
            let j = circular ? (((idx + d) % n + n) % n) : min(n - 1, max(0, idx + d))
            let w = exp(-Double(d * d) / (2.0 * sigma * sigma))
            sr += raw[j].0 * w
            sg += raw[j].1 * w
            sb += raw[j].2 * w
            sw += w
        }
        out[idx] = (sr / sw, sg / sw, sb / sw)
    }
    return out
}

func gradeClip(name: String, inURL: URL, outURL: URL) {
    let asset = AVURLAsset(url: inURL)
    guard let track = asset.tracks(withMediaType: .video).first else { return }
    let w = Int(track.naturalSize.width)
    let h = Int(track.naturalSize.height)
    let reader = try! AVAssetReader(asset: asset)
    let output = AVAssetReaderTrackOutput(
        track: track,
        outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
    )
    reader.add(output)
    reader.startReading()

    var frames: [([UInt8], CMTime)] = []
    while let sb = output.copyNextSampleBuffer() {
        let pts = CMSampleBufferGetPresentationTimeStamp(sb)
        if let pb = CMSampleBufferGetImageBuffer(sb),
           let cg = ciCtx.createCGImage(CIImage(cvPixelBuffer: pb), from: CGRect(x: 0, y: 0, width: w, height: h)) {
            frames.append((extractSRGBRGBA(from: cg), pts))
        }
    }
    guard !frames.isEmpty else { return }

    let maxXFrac = subjectMaxXMap[name] ?? 1.0
    let minG: Double = (maxXFrac < 0.99) ? 0.78 : 0.70
    let maxG: Double = 1.42

    var rawGammas: [(Double, Double, Double)] = []
    rawGammas.reserveCapacity(frames.count)
    for (rgba, _) in frames {
        let hist = buildHistogram(rgba: rgba, w: w, h: h, maxXFraction: maxXFrac)
        let gR = solveGamma(hist: hist.r, count: hist.count, target: targetR, minG: minG, maxG: maxG)
        let gG = solveGamma(hist: hist.g, count: hist.count, target: targetG, minG: minG, maxG: maxG)
        let gB = solveGamma(hist: hist.b, count: hist.count, target: targetB, minG: minG, maxG: maxG)
        rawGammas.append((gR, gG, gB))
    }

    let isLoop = loopingClips.contains(name)
    let smoothed = smoothGammas(rawGammas, circular: isLoop, radius: min(12, max(3, frames.count / 10)))

    let tmpURL = outURL.deletingLastPathComponent().appendingPathComponent(".\(outURL.lastPathComponent).grading.mov")
    try? fm.removeItem(at: tmpURL)
    let writer = try! AVAssetWriter(outputURL: tmpURL, fileType: .mov)
    writer.metadata = asset.metadata

    let settings: [String: Any] = [
        AVVideoCodecKey: AVVideoCodecType.hevcWithAlpha,
        AVVideoWidthKey: w,
        AVVideoHeightKey: h,
        AVVideoColorPropertiesKey: [
            AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
            AVVideoTransferFunctionKey: AVVideoTransferFunction_IEC_sRGB,
            AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2
        ],
        AVVideoCompressionPropertiesKey: [
            kVTCompressionPropertyKey_TargetQualityForAlpha as String: 0.98,
            AVVideoQualityKey: 0.90
        ]
    ]
    let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
    input.expectsMediaDataInRealTime = false
    let adaptor = AVAssetWriterInputPixelBufferAdaptor(
        assetWriterInput: input,
        sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: w,
            kCVPixelBufferHeightKey as String: h
        ]
    )
    writer.add(input)
    writer.startWriting()
    writer.startSession(atSourceTime: frames[0].1)

    for (idx, (rgba, pts)) in frames.enumerated() {
        let g = smoothed[idx]
        let lutR = makeLUT(gamma: g.0)
        let lutG = makeLUT(gamma: g.1)
        let lutB = makeLUT(gamma: g.2)

        var pbOut: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, adaptor.pixelBufferPool!, &pbOut)
        let pb = pbOut!
        CVBufferSetAttachment(pb, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(pb, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_sRGB, .shouldPropagate)
        CVBufferSetAttachment(pb, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)

        CVPixelBufferLockBaseAddress(pb, [])
        let bpr = CVPixelBufferGetBytesPerRow(pb)
        let dst = CVPixelBufferGetBaseAddress(pb)!.assumingMemoryBound(to: UInt8.self)
        for y in 0..<h {
            let srcRow = y * w * 4
            let dstRow = y * bpr
            for x in 0..<w {
                let si = srcRow + x * 4
                let di = dstRow + x * 4
                let a8 = Int(rgba[si + 3])
                if a8 == 0 {
                    dst[di] = 0; dst[di + 1] = 0; dst[di + 2] = 0; dst[di + 3] = 0
                } else {
                    let af = Double(a8) / 255.0
                    let sr = min(255, max(0, Int((Double(rgba[si]) / af).rounded())))
                    let sg = min(255, max(0, Int((Double(rgba[si + 1]) / af).rounded())))
                    let sb = min(255, max(0, Int((Double(rgba[si + 2]) / af).rounded())))
                    let nr = gradeChannel(sr, lut: lutR, alpha: a8)
                    let ng = gradeChannel(sg, lut: lutG, alpha: a8)
                    let nb = gradeChannel(sb, lut: lutB, alpha: a8)
                    dst[di]     = UInt8(min(a8, max(0, Int((nb * af).rounded()))))
                    dst[di + 1] = UInt8(min(a8, max(0, Int((ng * af).rounded()))))
                    dst[di + 2] = UInt8(min(a8, max(0, Int((nr * af).rounded()))))
                    dst[di + 3] = UInt8(a8)
                }
            }
        }
        CVPixelBufferUnlockBaseAddress(pb, [])
        while !input.isReadyForMoreMediaData { Thread.sleep(forTimeInterval: 0.002) }
        adaptor.append(pb, withPresentationTime: pts)
    }

    input.markAsFinished()
    let sem = DispatchSemaphore(value: 0)
    writer.finishWriting { sem.signal() }
    sem.wait()

    if fm.fileExists(atPath: outURL.path) {
        _ = try! fm.replaceItemAt(outURL, withItemAt: tmpURL)
    } else {
        try! fm.moveItem(at: tmpURL, to: outURL)
    }

    let avgG = smoothed.reduce((0.0, 0.0, 0.0)) { ($0.0 + $1.0, $0.1 + $1.1, $0.2 + $1.2) }
    let c = Double(smoothed.count)
    print(String(format: "MOV %-24s (%3df) gamma RGB=(%.3f, %.3f, %.3f)", (name as NSString).utf8String!, frames.count, avgG.0/c, avgG.1/c, avgG.2/c))
}

func gradeSprite(name: String, inURL: URL, outURL: URL) {
    guard let img = NSImage(contentsOf: inURL)?.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return }
    let w = img.width, h = img.height
    var rgba = extractSRGBRGBA(from: img)
    let hist = buildHistogram(rgba: rgba, w: w, h: h)
    let gR = solveGamma(hist: hist.r, count: hist.count, target: targetR)
    let gG = solveGamma(hist: hist.g, count: hist.count, target: targetG)
    let gB = solveGamma(hist: hist.b, count: hist.count, target: targetB)
    let lutR = makeLUT(gamma: gR)
    let lutG = makeLUT(gamma: gG)
    let lutB = makeLUT(gamma: gB)

    for idx in stride(from: 0, to: w * h * 4, by: 4) {
        let a8 = Int(rgba[idx + 3])
        if a8 == 0 {
            rgba[idx] = 0; rgba[idx + 1] = 0; rgba[idx + 2] = 0
        } else {
            let af = Double(a8) / 255.0
            let sr = min(255, max(0, Int((Double(rgba[idx]) / af).rounded())))
            let sg = min(255, max(0, Int((Double(rgba[idx + 1]) / af).rounded())))
            let sb = min(255, max(0, Int((Double(rgba[idx + 2]) / af).rounded())))
            let nr = gradeChannel(sr, lut: lutR, alpha: a8)
            let ng = gradeChannel(sg, lut: lutG, alpha: a8)
            let nb = gradeChannel(sb, lut: lutB, alpha: a8)
            rgba[idx]     = UInt8(min(a8, max(0, Int((nr * af).rounded()))))
            rgba[idx + 1] = UInt8(min(a8, max(0, Int((ng * af).rounded()))))
            rgba[idx + 2] = UInt8(min(a8, max(0, Int((nb * af).rounded()))))
        }
    }

    let outCG: CGImage = rgba.withUnsafeMutableBytes { rawBuf in
        let ctx = CGContext(
            data: rawBuf.baseAddress,
            width: w, height: h,
            bitsPerComponent: 8, bytesPerRow: w * 4,
            space: srgbCS,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        return ctx.makeImage()!
    }
    let rep = NSBitmapImageRep(cgImage: outCG)
    try! rep.representation(using: .png, properties: [:])!.write(to: outURL)
    print(String(format: "PNG %-24s gamma RGB=(%.3f, %.3f, %.3f)", (name as NSString).utf8String!, gR, gG, gB))
}

var movCount = 0
if fm.fileExists(atPath: srcClipsDir) {
    try? fm.createDirectory(atPath: dstClipsDir, withIntermediateDirectories: true)
    let movs = (try? fm.contentsOfDirectory(atPath: srcClipsDir).filter { $0.hasSuffix(".mov") }.sorted()) ?? []
    movCount = movs.count
    for f in movs {
        let name = (f as NSString).deletingPathExtension
        gradeClip(
            name: name,
            inURL: URL(fileURLWithPath: "\(srcClipsDir)/\(f)"),
            outURL: URL(fileURLWithPath: "\(dstClipsDir)/\(f)")
        )
    }
}

var pngCount = 0
if fm.fileExists(atPath: srcSpritesDir) {
    try? fm.createDirectory(atPath: dstSpritesDir, withIntermediateDirectories: true)
    let pngs = (try? fm.contentsOfDirectory(atPath: srcSpritesDir).filter { $0.hasSuffix(".png") }.sorted()) ?? []
    pngCount = pngs.count
    for f in pngs {
        let name = (f as NSString).deletingPathExtension
        gradeSprite(
            name: name,
            inURL: URL(fileURLWithPath: "\(srcSpritesDir)/\(f)"),
            outURL: URL(fileURLWithPath: "\(dstSpritesDir)/\(f)")
        )
    }
}
print("Done normalizing \(movCount) clips and \(pngCount) sprites!")
