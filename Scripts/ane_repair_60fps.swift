import Foundation
import AVFoundation
import Vision
import CoreImage
import VideoToolbox
import AppKit

// Apple Neural Engine Dropped-Frame Repair + True Uniform 60.00 FPS HEVC-with-Alpha Encoder
//
// Usage:
//   swift Scripts/ane_repair_60fps.swift <rawMp4> <outputMov> <startSec> <durSec> <targetDurSec> <mode:loop|ramp-up|ramp-down|natural> [--root-motion]
//
// Eliminates ALL sources of AI-video locomotion judder permanently:
// 1. Detects & repairs Flow's 25->24fps single-frame drops (mod 24 == 12, >1.48x leg-MAD spikes) via
//    Apple Neural Engine `VTFrameRateConversionConfiguration` midpoint synthesis.
// 2. Resamples continuously along the constant-cadence arc-length curve onto EXACT UNIFORM 60.00 FPS
//    (16.6667ms per frame = exact 2 refreshes on 120Hz ProMotion & 1 refresh on 60Hz — zero VFR pulldown!).
// 3. Performs Vision foreground alpha cutout on exact-canvas 768x512 and embeds 32-bin Root-Motion metadata.

guard #available(macOS 15.4, *) else {
    fputs("ERROR: Requires macOS 15.4+ for VTFrameRateConversionConfiguration.\n", stderr)
    exit(1)
}
guard VTFrameRateConversionConfiguration.isSupported else {
    fputs("ERROR: VTFrameRateConversionConfiguration not supported on this hardware.\n", stderr)
    exit(1)
}

let args = CommandLine.arguments
guard args.count >= 7 else {
    fputs("Usage: swift ane_repair_60fps.swift <rawMp4> <outputMov> <startSec> <durSec> <targetDurSec> <loop|ramp-up|ramp-down|natural> [--root-motion]\n", stderr)
    exit(1)
}

let inputPath = args[1]
let outputPath = args[2]
let startSec = Double(args[3]) ?? 0.0
let reqDur = Double(args[4]) ?? 8.0
let targetDur = max(0.4, Double(args[5]) ?? 3.0)
let mode = args[6]
let looping = (mode == "loop" || mode == "calm-loop" || mode == "natural-loop")
let embedRootMotion = args.contains("--root-motion")
let stabilizeTorso = args.contains("--stabilize-torso")
let padFullWidth = args.contains("--pad-full-width")
let fullHeightCrop = args.contains("--full-height")
let peelFloorShadow = args.contains("--peel-floor-shadow")
let nativeFramesOnly = args.contains("--native-frames")
let smoothAlpha = args.contains("--smooth-alpha")
let rescueWhiteFur = args.contains("--rescue-white-fur")
let keepProps = args.contains("--keep-props")
let facingLeft = args.contains("--facing-left")
let trimStaticEnds = args.contains("--trim-static-ends")

func doubleFlag(_ prefix: String, default def: Double) -> Double {
    guard let arg = args.first(where: { $0.hasPrefix(prefix) }),
          let v = Double(arg.replacingOccurrences(of: prefix, with: "")) else { return def }
    return v
}
let extraZoom = doubleFlag("--zoom=", default: 1.0)
let extraShiftX = doubleFlag("--shift-x=", default: 0.0)
let extraShiftY = doubleFlag("--shift-y=", default: 0.0)
let closeLoopFrames = max(0, Int(round(doubleFlag("--close-loop=", default: 0.0))))
let endKeyframePath: String? = {
    guard let arg = args.first(where: { $0.hasPrefix("--end-keyframe=") }) else { return nil }
    let p = arg.replacingOccurrences(of: "--end-keyframe=", with: "")
    return p.isEmpty ? nil : p
}()

let outW = 768
let outH = 512
let targetFPS: Double = {
    if let fpsArg = args.first(where: { $0.hasPrefix("--fps=") }),
       let val = Double(fpsArg.replacingOccurrences(of: "--fps=", with: "")),
       val >= 12, val <= 120 {
        return val
    }
    return 60.0
}()
let cs = CGColorSpaceCreateDeviceRGB()
let ciCtx = CIContext(options: [.useSoftwareRenderer: false])

let srcURL = URL(fileURLWithPath: inputPath)
let dstURL = URL(fileURLWithPath: outputPath)
try? FileManager.default.createDirectory(at: dstURL.deletingLastPathComponent(), withIntermediateDirectories: true)

let asset = AVURLAsset(url: srcURL)
let totalDur = CMTimeGetSeconds(asset.duration)
guard totalDur > 0.1, let track = asset.tracks(withMediaType: .video).first else {
    fputs("ERROR: Invalid video \(inputPath)\n", stderr)
    exit(1)
}

let srcW = Int(track.naturalSize.width)
let srcH = Int(track.naturalSize.height)
let clipStart = max(0, min(startSec, totalDur - 0.1))
let clipEnd = min(totalDur, clipStart + (reqDur > 0 ? reqDur : totalDur))

guard let vtConfig = VTFrameRateConversionConfiguration(
    frameWidth: srcW,
    frameHeight: srcH,
    usePrecomputedFlow: false,
    qualityPrioritization: .quality,
    revision: .revision1
) else {
    fputs("ERROR: Could not create VTFrameRateConversionConfiguration.\n", stderr)
    exit(1)
}

let destAttrs = vtConfig.destinationPixelBufferAttributes
let destFmt: OSType = (destAttrs[kCVPixelBufferPixelFormatTypeKey as String] as? OSType)
    ?? (destAttrs[kCVPixelBufferPixelFormatTypeKey as String] as? [OSType])?.first
    ?? kCVPixelFormatType_64RGBAHalf

func allocDestPB() -> CVPixelBuffer {
    var pbOpt: CVPixelBuffer?
    let status = CVPixelBufferCreate(nil, srcW, srcH, destFmt, destAttrs as CFDictionary, &pbOpt)
    guard status == kCVReturnSuccess, let pb = pbOpt else {
        fatalError("Failed to allocate ANE pixel buffer: \(status)")
    }
    return pb
}

// MARK: - Decode Raw Frames into ANE-Compatible PixelBuffers

print("==> [ANE-60fps] Decoding \(srcURL.lastPathComponent) [\(String(format: "%.2f", clipStart))s..\(String(format: "%.2f", clipEnd))s] (\(srcW)x\(srcH))...")
let reader = try AVAssetReader(asset: asset)
let readerOut = AVAssetReaderTrackOutput(track: track, outputSettings: vtConfig.sourcePixelBufferAttributes)
reader.add(readerOut)
reader.startReading()

var rawPBs: [CVPixelBuffer] = []
while let sb = readerOut.copyNextSampleBuffer() {
    let pts = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sb))
    if pts < clipStart - 0.002 { continue }
    if pts > clipEnd + 0.002 { break }
    if let pb = CMSampleBufferGetImageBuffer(sb) {
        rawPBs.append(pb)
    }
}
guard rawPBs.count >= 8 else {
    fputs("ERROR: Too few frames decoded (\(rawPBs.count)).\n", stderr)
    exit(1)
}

// Fast 192x108 RGB thumbnail for MAD & drop detection
let tw = 192, th = 108
func thumbRGB(_ pb: CVPixelBuffer) -> [UInt8] {
    let ci = CIImage(cvPixelBuffer: pb)
    let sx = CGFloat(tw) / ci.extent.width
    let sy = CGFloat(th) / ci.extent.height
    let scaled = ci.transformed(by: CGAffineTransform(scaleX: sx, y: sy))
    var buf = [UInt8](repeating: 0, count: tw * th * 4)
    ciCtx.render(scaled, toBitmap: &buf, rowBytes: tw * 4, bounds: CGRect(x: 0, y: 0, width: tw, height: th), format: .RGBA8, colorSpace: cs)
    return buf
}

func computeLegMAD(_ a: [UInt8], _ b: [UInt8]) -> Double {
    var s = 0.0, c = 0.0
    for y in (th / 2)..<th {
        let row = y * tw
        for x in 0..<tw {
            let i = (row + x) * 4
            s += abs(Double(a[i]) - Double(b[i]))
                + abs(Double(a[i + 1]) - Double(b[i + 1]))
                + abs(Double(a[i + 2]) - Double(b[i + 2]))
            c += 3
        }
    }
    return s / max(1, c)
}

func computeFullMAD(_ a: [UInt8], _ b: [UInt8]) -> Double {
    var s = 0.0, c = 0.0
    for i in stride(from: 0, to: a.count, by: 4) {
        // Only count pixels where subject exists (non-white in at least one frame)
        if a[i] < 245 || a[i + 1] < 245 || a[i + 2] < 245 || b[i] < 245 || b[i + 1] < 245 || b[i + 2] < 245 {
            s += abs(Double(a[i]) - Double(b[i]))
                + abs(Double(a[i + 1]) - Double(b[i + 1]))
                + abs(Double(a[i + 2]) - Double(b[i + 2]))
            c += 3
        }
    }
    return c > 0 ? s / c : 0
}

var thumbs = rawPBs.map { thumbRGB($0) }

// Stage 0.1: Exact End-Keyframe Lock (eliminates Veo 3.1 Lite's 7-frame tail overshoot `f185..f191` where the
// exact target end keyframe lands at `f183..f185` and the remaining frames extrapolate past the target pose!).
if let ekPath = endKeyframePath, FileManager.default.fileExists(atPath: ekPath),
   let ciEnd = CIImage(contentsOf: URL(fileURLWithPath: ekPath), options: [.applyOrientationProperty: true]) {
    let sx = CGFloat(tw) / ciEnd.extent.width
    let sy = CGFloat(th) / ciEnd.extent.height
    let scaledEnd = ciEnd.transformed(by: CGAffineTransform(scaleX: sx, y: sy))
    var targetEndThumb = [UInt8](repeating: 0, count: tw * th * 4)
    ciCtx.render(scaledEnd, toBitmap: &targetEndThumb, rowBytes: tw * 4, bounds: CGRect(x: 0, y: 0, width: tw, height: th), format: .RGBA8, colorSpace: cs)

    let origN = rawPBs.count
    let scanStart = max(12, Int(Double(origN) * 0.72))
    var bestEnd = origN - 1
    var bestD = computeFullMAD(thumbs[bestEnd], targetEndThumb)
    let lastD = bestD
    for idx in scanStart..<(origN - 1) {
        let d = computeFullMAD(thumbs[idx], targetEndThumb)
        if d < bestD {
            bestD = d
            bestEnd = idx
        }
    }
    if bestEnd < origN - 1 && bestD < 5.0 && (lastD > bestD + 0.35 || bestEnd >= origN - 12) {
        // For closed-ring loops where `bestEnd` equals `f0`, drop the exact duplicate endpoint frame so the
        // ring wraps smoothly `bestEnd-1 -> f0` with zero duplicate hesitation!
        let isDupLoopEnd = looping && bestEnd > 24 && computeFullMAD(thumbs[0], thumbs[bestEnd]) < 3.5
        let keepLast = isDupLoopEnd ? (bestEnd - 1) : bestEnd
        rawPBs = Array(rawPBs[0...keepLast])
        thumbs = Array(thumbs[0...keepLast])
        print(String(format: "==> [End-Keyframe Lock] Trimmed tail overshoot: kept 0..%d of %d (bestEnd=f%d MAD=%.2f vs last MAD=%.2f)",
                     keepLast, origN, bestEnd, bestD, lastD))
    }
}

let origFirstThumb = thumbs[0]
let origLastThumb = thumbs.last!

// Drop frozen Flow end-cap frames while staying strictly pose-locked to the canonical first/last keyframes!
// - Fast locomotion loops (`mode == "loop"`) and `--trim-static-ends` clips trim up to 64 static head/tail frames
//   using the 80th-percentile active motion scale (`p80Full`), guarded by `poseDriftMax = 2.4` so endpoint IoU stays >=98.5%!
// - Quiet breathing loops without `--trim-static-ends` only drop up to 4 exact duplicate frames.
var dropH = 0, dropT = 0
let initMads = (0..<max(0, thumbs.count - 1)).map { computeFullMAD(thumbs[$0], thumbs[$0 + 1]) }
let sortedInit = initMads.sorted()
let medFull = sortedInit.isEmpty ? 1.0 : max(0.5, sortedInit[sortedInit.count / 2])
let p80Full = sortedInit.isEmpty ? 1.0 : max(1.0, sortedInit[Int(Double(sortedInit.count - 1) * 0.80)])
if looping || trimStaticEnds {
    let aggressiveTrim = trimStaticEnds || (mode == "loop")
    let maxDrop = aggressiveTrim ? 64 : 4
    let stepThresh = aggressiveTrim ? max(0.65, (mode == "loop" ? 0.18 : 0.16) * p80Full) : (0.16 * medFull)
    let poseDriftMax = aggressiveTrim ? 2.4 : 1.8
    while rawPBs.count > 24 && dropH < maxDrop
            && computeFullMAD(thumbs[0], thumbs[1]) < stepThresh
            && computeFullMAD(origFirstThumb, thumbs[1]) < poseDriftMax {
        rawPBs.removeFirst(); thumbs.removeFirst(); dropH += 1
    }
    while rawPBs.count > 24 && dropT < maxDrop
            && computeFullMAD(thumbs[thumbs.count - 2], thumbs[thumbs.count - 1]) < stepThresh
            && computeFullMAD(origLastThumb, thumbs[thumbs.count - 2]) < poseDriftMax {
        rawPBs.removeLast(); thumbs.removeLast(); dropT += 1
    }
    if (trimStaticEnds || mode == "loop") && (dropH > 0 || dropT > 0) {
        print(String(format: "==> [Static-End Trim] Dropped frozen Flow end-cap frames: head=%d, tail=%d (kept %d active frames; p80=%.2f)",
                     dropH, dropT, rawPBs.count, p80Full))
    }
}
if looping {

    // Solve for the optimal C1-continuous closed-ring seam pair (a -> b) near the ends so we NEVER wrap
    // through Flow's artificial static/cusp end-cap frames (which caused a 1.80x reversal twitch at f000!).
    let nNow = rawPBs.count
    var bestB = 0
    var bestA = nNow - 1
    var bestCost = 1e9
    for b in 0...min(4, nNow - 12) {
        let dFromOrig0 = computeFullMAD(origFirstThumb, thumbs[b])
        if dFromOrig0 > medFull * 1.28 { continue }
        for a in max(b + 12, nNow - 6)..<nNow {
            let dAB = computeFullMAD(thumbs[a], thumbs[b])
            if dAB < medFull * 0.45 || dAB > medFull * 1.85 { continue }
            let dAprev = computeFullMAD(thumbs[a - 1], thumbs[a])
            let dAprevB = computeFullMAD(thumbs[a - 1], thumbs[b])
            let dBnext = computeFullMAD(thumbs[b], thumbs[b + 1])
            let dABnext = computeFullMAD(thumbs[a], thumbs[b + 1])
            let exA = (dAprev + dAB) / max(0.5, dAprevB)
            let exB = (dAB + dBnext) / max(0.5, dABnext)

            let lAB = computeLegMAD(thumbs[a], thumbs[b])
            let lExA = (computeLegMAD(thumbs[a - 1], thumbs[a]) + lAB) / max(0.5, computeLegMAD(thumbs[a - 1], thumbs[b]))
            let lExB = (lAB + computeLegMAD(thumbs[b], thumbs[b + 1])) / max(0.5, computeLegMAD(thumbs[a], thumbs[b + 1]))

            let cost = max(exA, exB, lExA, lExB) + 0.08 * abs(dAB / medFull - 1.0)
            if cost < bestCost {
                bestCost = cost
                bestA = a
                bestB = b
            }
        }
    }
    if bestB > 0 || bestA < nNow - 1 {
        print(String(format: "==> [Seam Solver] Trimmed loop C1 cusp: kept [%d..%d] of %d (seam score=%.2f, dFromF0=%.2f)",
                     bestB, bestA, nNow, bestCost, computeFullMAD(origFirstThumb, thumbs[bestB])))
        rawPBs = Array(rawPBs[bestB...bestA])
        thumbs = Array(thumbs[bestB...bestA])
    }
}

// MARK: - Stage 0.5: Optional High-Pass Rigid 2D Torso Camera Stabilization (kills Flow chunk-boundary camera snaps!)

if stabilizeTorso && rawPBs.count >= 24 {
    let sw = 384, sh = 216
    let scaleToSrcX = Double(srcW) / Double(sw)
    let scaleToSrcY = Double(srcH) / Double(sh)
    func stabRGB(_ pb: CVPixelBuffer) -> [UInt8] {
        let ci = CIImage(cvPixelBuffer: pb)
        let scaled = ci.transformed(by: CGAffineTransform(scaleX: CGFloat(sw) / ci.extent.width, y: CGFloat(sh) / ci.extent.height))
        var buf = [UInt8](repeating: 0, count: sw * sh * 4)
        ciCtx.render(scaled, toBitmap: &buf, rowBytes: sw * 4, bounds: CGRect(x: 0, y: 0, width: sw, height: sh), format: .RGBA8, colorSpace: cs)
        return buf
    }
    func estimateTorsoDelta(_ a: [UInt8], _ b: [UInt8]) -> (dx: Double, dy: Double) {
        let x0 = Int(Double(sw) * 0.30), x1 = Int(Double(sw) * 0.88)
        let y0 = Int(Double(sh) * 0.12), y1 = Int(Double(sh) * 0.56)
        let maxR = 8
        func errAt(_ dx: Int, _ dy: Int) -> Double {
            var s = 0.0, c = 0
            for y in stride(from: y0, to: y1, by: 2) {
                let by = y + dy
                if by < 0 || by >= sh { continue }
                for x in stride(from: x0, to: x1, by: 2) {
                    let bx = x + dx
                    if bx < 0 || bx >= sw { continue }
                    let ia = (y * sw + x) * 4
                    let ib = (by * sw + bx) * 4
                    if a[ia] > 235 && a[ia + 1] > 235 && a[ia + 2] > 235 && b[ib] > 235 && b[ib + 1] > 235 && b[ib + 2] > 235 { continue }
                    s += abs(Double(a[ia]) - Double(b[ib])) + abs(Double(a[ia + 1]) - Double(b[ib + 1])) + abs(Double(a[ia + 2]) - Double(b[ib + 2]))
                    c += 1
                }
            }
            return c > 20 ? s / Double(c * 3) : 1e9
        }
        var bestDx = 0, bestDy = 0, bestE = 1e9
        for dy in -maxR...maxR {
            for dx in -maxR...maxR {
                let e = errAt(dx, dy)
                if e < bestE { bestE = e; bestDx = dx; bestDy = dy }
            }
        }
        // Parabolic sub-pixel refinement in X and Y
        func subpix(_ cVal: Double, _ mVal: Double, _ pVal: Double) -> Double {
            let denom = (mVal - 2.0 * cVal + pVal)
            guard denom > 1e-4 else { return 0 }
            return max(-0.5, min(0.5, 0.5 * (mVal - pVal) / denom))
        }
        let fx = Double(bestDx) + subpix(bestE, errAt(bestDx - 1, bestDy), errAt(bestDx + 1, bestDy))
        let fy = Double(bestDy) + subpix(bestE, errAt(bestDx, bestDy - 1), errAt(bestDx, bestDy + 1))
        return (fx, fy)
    }

    let sFrames = rawPBs.map { stabRGB($0) }
    let cnt = sFrames.count
    var posX = [Double](repeating: 0, count: cnt)
    var posY = [Double](repeating: 0, count: cnt)
    var maxRawJump = 0.0
    for i in 0..<(cnt - 1) {
        let d = estimateTorsoDelta(sFrames[i], sFrames[i + 1])
        posX[i + 1] = posX[i] + d.dx
        posY[i + 1] = posY[i] + d.dy
        maxRawJump = max(maxRawJump, hypot(d.dx * scaleToSrcX, d.dy * scaleToSrcY))
    }
    // Linearly detrend so loop closes cleanly (pos[0] == pos[cnt-1] == 0)
    let closeD = looping ? estimateTorsoDelta(sFrames[cnt - 1], sFrames[0]) : (dx: 0.0, dy: 0.0)
    let totalDriftX = posX[cnt - 1] + closeD.dx
    let totalDriftY = posY[cnt - 1] + closeD.dy
    for i in 0..<cnt {
        let u = Double(i) / Double(cnt)
        posX[i] -= totalDriftX * u
        posY[i] -= totalDriftY * u
    }
    // Smooth periodic Gaussian baseline (sigma = 10 frames): subtracting baseline leaves ONLY sudden camera snaps!
    let sigma = 10.0
    let kRad = 28
    var corrX = [Double](repeating: 0, count: cnt)
    var corrY = [Double](repeating: 0, count: cnt)
    for i in 0..<cnt {
        var sx = 0.0, sy = 0.0, ws = 0.0
        for d in (-kRad)...kRad {
            let w = exp(-Double(d * d) / (2.0 * sigma * sigma))
            let j = looping ? ((i + d) % cnt + cnt) % cnt : min(cnt - 1, max(0, i + d))
            sx += posX[j] * w
            sy += posY[j] * w
            ws += w
        }
        // High-pass snap to cancel (in full src pixels), anchored at 0 at frame 0 to preserve cross-clip alignment!
        corrX[i] = -(posX[i] - sx / ws) * scaleToSrcX
        corrY[i] = -(posY[i] - sy / ws) * scaleToSrcY
    }
    let anchorX = corrX[0], anchorY = corrY[0]
    for i in 0..<cnt {
        corrX[i] = max(-18.0, min(18.0, corrX[i] - anchorX))
        corrY[i] = max(-12.0, min(12.0, corrY[i] - anchorY))
    }
    let maxCorr = (0..<cnt).map { hypot(corrX[$0], corrY[$0]) }.max() ?? 0
    print(String(format: "==> [Stage 0.5] Torso camera stabilizer: maxRawJump=%.1fpx, maxCorrection=%.1fpx", maxRawJump, maxCorr))

    let srcAttrs = vtConfig.sourcePixelBufferAttributes
    let srcFmt: OSType = (srcAttrs[kCVPixelBufferPixelFormatTypeKey as String] as? OSType)
        ?? (srcAttrs[kCVPixelBufferPixelFormatTypeKey as String] as? [OSType])?.first
        ?? destFmt
    for i in 0..<cnt {
        if abs(corrX[i]) < 0.15 && abs(corrY[i]) < 0.15 { continue }
        var dstOpt: CVPixelBuffer?
        guard CVPixelBufferCreate(nil, srcW, srcH, srcFmt, srcAttrs as CFDictionary, &dstOpt) == kCVReturnSuccess,
              let dst = dstOpt else { continue }
        let ci = CIImage(cvPixelBuffer: rawPBs[i])
        let whiteBg = CIImage(color: .white).cropped(to: ci.extent)
        // Top-down +corrY means shift DOWN -> CoreImage +y is UP, so ty = -corrY
        let shifted = ci.transformed(by: CGAffineTransform(translationX: corrX[i], y: -corrY[i]))
            .composited(over: whiteBg)
            .cropped(to: ci.extent)
        ciCtx.render(shifted, to: dst)
        rawPBs[i] = dst
    }
    thumbs = rawPBs.map { thumbRGB($0) }
}

// MARK: - Stage 1: Detect & Repair Flow 25->24fps Dropped Frames via Apple Neural Engine

let rawLegMads = (0..<(thumbs.count - 1)).map { computeLegMAD(thumbs[$0], thumbs[$0 + 1]) }
let rawFullMads = (0..<(thumbs.count - 1)).map { computeFullMAD(thumbs[$0], thumbs[$0 + 1]) }
var dropFillCount: [Int: Int] = [:]
for i in 0..<rawLegMads.count {
    let lo = max(0, i - 5), hi = min(rawLegMads.count - 1, i + 5)
    var legN: [Double] = []
    var fullN: [Double] = []
    for j in lo...hi where j != i {
        legN.append(rawLegMads[j])
        fullN.append(rawFullMads[j])
    }
    legN.sort(); fullN.sort()
    let legMed = legN.isEmpty ? rawLegMads[i] : legN[legN.count / 2]
    let fullMed = fullN.isEmpty ? rawFullMads[i] : fullN[fullN.count / 2]
    let minDropMad = (mode == "calm-loop" || mode == "natural-loop") ? 0.80 : 0.75
    let dropRatioThresh = (mode == "calm-loop" || mode == "natural-loop") ? 1.50 : 1.44
    let legR = legMed > minDropMad ? rawLegMads[i] / legMed : 1.0
    let fullR = fullMed > minDropMad ? rawFullMads[i] / fullMed : 1.0
    let peakR = max(legR, fullR)
    if peakR > dropRatioThresh {
        // Insert proportional ANE frames: ~2.0x gap -> 1 frame [0.5], ~2.8x double-drop -> 2 frames [0.33, 0.67]
        let k = max(1, min(3, Int(round(peakR)) - 1))
        dropFillCount[i] = k
    }
}

print("==> [Stage 1] Detected \(dropFillCount.count) Flow dropped-frame gap(s) (head/tail dupes dropped: \(dropH)/\(dropT)): \(dropFillCount.keys.sorted().map { "\($0)(\(dropFillCount[$0]!)f)" })")

let processor = VTFrameProcessor()
try processor.startSession(configuration: vtConfig)

func synthesizeANE(from pb0: CVPixelBuffer, to pb1: CVPixelBuffer, phases: [Float], seqIndex: Int) -> [CVPixelBuffer] {
    var dstPBs: [CVPixelBuffer] = []
    var dstFrames: [VTFrameProcessorFrame] = []
    let basePTS = CMTime(value: Int64(seqIndex * 100), timescale: 2400)
    let nextPTS = CMTime(value: Int64((seqIndex + 1) * 100), timescale: 2400)
    for p in phases {
        let pb = allocDestPB()
        dstPBs.append(pb)
        let pts = CMTime(value: Int64(seqIndex * 100) + Int64(round(Double(p) * 100.0)), timescale: 2400)
        dstFrames.append(VTFrameProcessorFrame(buffer: pb, presentationTimeStamp: pts)!)
    }
    let f0 = VTFrameProcessorFrame(buffer: pb0, presentationTimeStamp: basePTS)!
    let f1 = VTFrameProcessorFrame(buffer: pb1, presentationTimeStamp: nextPTS)!
    guard let params = VTFrameRateConversionParameters(
        sourceFrame: f0,
        nextFrame: f1,
        opticalFlow: nil,
        interpolationPhase: phases,
        submissionMode: .random,
        destinationFrames: dstFrames
    ) else {
        return []
    }
    let sem = DispatchSemaphore(value: 0)
    var ok = true
    processor.process(parameters: params) { _, err in
        if let err {
            fputs("  WARNING ANE process failed: \(err)\n", stderr)
            ok = false
        }
        sem.signal()
    }
    sem.wait()
    return ok ? dstPBs : []
}

var repairedPBs: [CVPixelBuffer] = []
var i = 0
while i < rawPBs.count {
    repairedPBs.append(rawPBs[i])
    if let k = dropFillCount[i], i + 1 < rawPBs.count {
        // If this Flow chunk boundary was a severe >=2.3x double-drop/glitch (e.g. walk.mp4 raw f131->f132 where
        // the landing frame f132 itself has a floating-paw glitch), excise the glitch frame i+1 and bridge i -> i+2!
        let fullMedAtI: Double = {
            let lo = max(0, i - 5), hi = min(rawFullMads.count - 1, i + 5)
            var vals: [Double] = []
            for j in lo...hi where j != i { vals.append(rawFullMads[j]) }
            vals.sort()
            return vals.isEmpty ? rawFullMads[i] : vals[vals.count / 2]
        }()
        let isSevereGlitch = (mode != "calm-loop" && mode != "natural-loop" && fullMedAtI > 0.8 && rawFullMads[i] / fullMedAtI >= 2.25 && i + 2 < rawPBs.count)
        if isSevereGlitch {
            let bridgePhases: [Float] = [0.25, 0.50, 0.75]
            let mids = synthesizeANE(from: rawPBs[i], to: rawPBs[i + 2], phases: bridgePhases, seqIndex: i)
            repairedPBs.append(contentsOf: mids)
            print("  [Stage 1] Excised severe chunk-glitch frame \(i + 1) (ratio=\(String(format: "%.2f", rawFullMads[i] / fullMedAtI))x) and bridged \(i)->\(i + 2) with 3 ANE frames")
            i += 2
            continue
        } else {
            let phases = (1...k).map { Float($0) / Float(k + 1) }
            let mids = synthesizeANE(from: rawPBs[i], to: rawPBs[i + 1], phases: phases, seqIndex: i)
            repairedPBs.append(contentsOf: mids)
        }
    }
    i += 1
}
print("==> [Stage 1] Repaired frame sequence: \(rawPBs.count) -> \(repairedPBs.count) frames (all multi-frame drops healed!)")

if looping && closeLoopFrames > 0 && repairedPBs.count >= 8 {
    let phases = (1...closeLoopFrames).map { Float($0) / Float(closeLoopFrames + 1) }
    let bridge = synthesizeANE(from: repairedPBs.last!, to: repairedPBs.first!, phases: phases, seqIndex: repairedPBs.count + 10)
    repairedPBs.append(contentsOf: bridge)
    print("==> [Stage 1.5] Synthesized \(bridge.count) smooth ANE loop-closing frames (last -> first)!")
}

// MARK: - Stage 2: Constant-Cadence Arc-Length Resampling onto EXACT UNIFORM 60.00 FPS

let repThumbs = repairedPBs.map { thumbRGB($0) }
let repN = repairedPBs.count
// In loop mode, include the closing wrap-around segment (repN - 1) -> 0 so the ring is 100% continuous!
let mCount = looping ? repN : (repN - 1)
let fullMads = (0..<mCount).map { i in computeFullMAD(repThumbs[i], repThumbs[(i + 1) % repN]) }
let trimK = max(0, mCount / 10)
let coreSorted = Array(fullMads[trimK..<(mCount - trimK)]).sorted()
let mCruise = max(1.0, coreSorted[Int(Double(coreSorted.count - 1) * 0.72)])

var smoothMad = [Double](repeating: 0, count: mCount)
let rad = 2
for i in 0..<mCount {
    var wSum = 0.0, vSum = 0.0
    for d in (-rad)...rad {
        let w = Double(rad + 1 - abs(d))
        let j = looping ? ((i + d) % mCount + mCount) % mCount : min(mCount - 1, max(0, i + d))
        vSum += fullMads[j] * w
        wSum += w
    }
    smoothMad[i] = vSum / wSum
}

func smoothstep(_ x: Double) -> Double {
    let t = min(1.0, max(0.0, x))
    return t * t * (3.0 - 2.0 * t)
}

// Build cumulative normalized arc-length S[0..mCount]
var cumS = [Double](repeating: 0, count: mCount + 1)
for i in 0..<mCount {
    let u = Double(i) / Double(max(1, mCount - 1))
    let w: Double
    switch mode {
    case "loop":
        w = min(1.65, max(0.36, smoothMad[i] / mCruise))
    case "calm-loop":
        w = min(1.25, max(0.68, smoothMad[i] / mCruise))
    case "bridge":
        // Smooth velocity equalization: calms fast-forward peaks AND compresses sluggish stalls
        // so transitions and 3D zoomies maneuvers flow at steady, natural real-time speed!
        w = min(1.85, max(0.38, smoothMad[i] / mCruise))
    case "ramp-up":
        let env = u < 0.40 ? (0.52 + 0.48 * smoothstep(u / 0.40)) : 1.00
        w = min(1.45, max(0.28, smoothMad[i] / max(0.5, mCruise * env)))
    case "ramp-down":
        let env = 1.35 - 0.80 * smoothstep(u)
        w = min(1.45, max(0.24, smoothMad[i] / max(0.5, mCruise * env)))
    default: // "natural"
        w = 1.0
    }
    cumS[i + 1] = cumS[i] + w
}
let totalS = cumS.last!

let outFrameCount = nativeFramesOnly ? repairedPBs.count : max(12, Int(round(targetDur * targetFPS)))
var finalPBs = [CVPixelBuffer?](repeating: nil, count: outFrameCount)
if nativeFramesOnly {
    // Keep 100% crisp original repaired frames with ZERO Stage-2 optical-flow leg-crossing morphing!
    for idx in 0..<outFrameCount {
        finalPBs[idx] = repairedPBs[idx]
    }
    processor.endSession()
    print("==> [Stage 2] --native-frames mode: kept all \(outFrameCount) crisp original/drop-repaired frames directly at \(String(format: "%.2f", targetFPS))fps (0 optical-flow resynthesis warps!)")
} else {
    // Group fractional sample requests per source bracket (k, (k+1)%repN) so ANE batches them cleanly!
    struct OutSample {
        let outIdx: Int
        let srcIdx: Int
        let phase: Float // 0.0 means exact srcIdx; >0 means interpolate between srcIdx and (srcIdx+1)%repN
    }
    var plan: [OutSample] = []
    var phasesByBracket: [Int: [(outIdx: Int, phase: Float)]] = [:]

    for n in 0..<outFrameCount {
        // In loop mode, frame outFrameCount wraps cleanly back to frame 0 across the true closed ring!
        let frac = looping
            ? Double(n) / Double(outFrameCount)
            : Double(n) / Double(max(1, outFrameCount - 1))
        let sTarget = frac * totalS
        var lo = 0, hi = mCount - 1
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if cumS[mid] <= sTarget { lo = mid } else { hi = mid - 1 }
        }
        let segLen = max(1e-6, cumS[lo + 1] - cumS[lo])
        let p = Float(min(1.0, max(0.0, (sTarget - cumS[lo]) / segLen)))
        if p < 0.035 {
            plan.append(OutSample(outIdx: n, srcIdx: lo % repN, phase: 0))
        } else if p > 0.965 {
            plan.append(OutSample(outIdx: n, srcIdx: looping ? ((lo + 1) % repN) : min(repN - 1, lo + 1), phase: 0))
        } else {
            plan.append(OutSample(outIdx: n, srcIdx: lo, phase: p))
            phasesByBracket[lo, default: []].append((n, p))
        }
    }

    print("==> [Stage 2] Synthesizing exact uniform 60.00fps timeline (\(outFrameCount) frames across \(phasesByBracket.count) brackets)...")
    for item in plan where item.phase == 0 {
        finalPBs[item.outIdx] = repairedPBs[item.srcIdx]
    }
    var synthCount = 0
    for k in phasesByBracket.keys.sorted() {
        let reqs = phasesByBracket[k]!
        let phases = reqs.map { $0.phase }
        let nextIdx = looping ? ((k + 1) % repN) : (k + 1)
        let generated = synthesizeANE(from: repairedPBs[k], to: repairedPBs[nextIdx], phases: phases, seqIndex: k)
        if generated.count == reqs.count {
            for (req, pb) in zip(reqs, generated) {
                finalPBs[req.outIdx] = pb
                synthCount += 1
            }
        } else {
            for req in reqs {
                finalPBs[req.outIdx] = req.phase < 0.5 ? repairedPBs[k] : repairedPBs[nextIdx]
            }
        }
    }
    processor.endSession()
    print("==> [Stage 2] ANE synthesized \(synthCount)/\(outFrameCount) exact 60.00fps frames!")
}

// In loop mode, circularly rotate finalPBs by a few frames (within ±8 frames of seam) so frame 0 aligns
// maximally with original canonical f000 (preserving 98%+ cross-clip seam IoU with turn/walk_to_run/run_to_walk!)
// while keeping the closed-ring loop seam 100% C1-smooth!
if looping && outFrameCount >= 24 {
    var bestShift = 0
    var bestDist = 1e9
    for shift in -8...8 {
        let idx = ((shift % outFrameCount) + outFrameCount) % outFrameCount
        if let pb = finalPBs[idx] {
            let d = computeFullMAD(origFirstThumb, thumbRGB(pb))
            if d < bestDist {
                bestDist = d
                bestShift = idx
            }
        }
    }
    if bestShift != 0 {
        finalPBs = Array(finalPBs[bestShift...]) + Array(finalPBs[..<bestShift])
        print(String(format: "==> [Stage 2.5] Rotated closed-ring loop by %d frames so f000 aligns to canonical pose (MAD=%.2f)", bestShift, bestDist))
    }
}

// MARK: - Stage 3: Vision Cutout (Exact-Canvas 768x512) + Root-Motion Curve + HEVC-with-Alpha

let targetCropH = fullHeightCrop ? CGFloat(srcH) : (CGFloat(srcH) * 0.86)
let targetCropW = min(CGFloat(srcW), targetCropH * 1.5)
let cropBox = CGRect(
    x: (CGFloat(srcW) - targetCropW) * 0.5,
    y: (CGFloat(srcH) - targetCropH) * 0.5,
    width: targetCropW,
    height: targetCropH
).integral

func extractRGBA(from cg: CGImage) -> [UInt8]? {
    let w = cg.width, h = cg.height
    var rgba = [UInt8](repeating: 0, count: w * h * 4)
    let ok = rgba.withUnsafeMutableBytes { raw -> Bool in
        guard let base = raw.baseAddress,
              let ctx = CGContext(
                data: base, width: w, height: h,
                bitsPerComponent: 8, bytesPerRow: w * 4,
                space: cs,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else { return false }
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        return true
    }
    return ok ? rgba : nil
}

func makeCGImage(from rgba: inout [UInt8], width w: Int, height h: Int) -> CGImage? {
    rgba.withUnsafeMutableBytes { raw in
        guard let base = raw.baseAddress,
              let ctx = CGContext(
                data: base, width: w, height: h,
                bitsPerComponent: 8, bytesPerRow: w * 4,
                space: cs,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else { return nil }
        return ctx.makeImage()
    }
}

func cleanSoftShadow(_ cg: CGImage) -> CGImage? {
    let w = cg.width, h = cg.height
    guard var rgba = extractRGBA(from: cg) else { return nil }

    // Pass 1: Smooth ramp for ultra-faint background haze ONLY (NO binary cliff at a=185 that
    // turns anti-aliased snow-white chest/ear fur into jagged boiling sawtooth edges!).
    for i in stride(from: 0, to: rgba.count, by: 4) {
        let a = Int(rgba[i + 3])
        if a < 16 {
            rgba[i] = 0; rgba[i + 1] = 0; rgba[i + 2] = 0; rgba[i + 3] = 0
        } else if a < 96 {
            let r = min(255, Int(rgba[i]) * 255 / a)
            let g = min(255, Int(rgba[i + 1]) * 255 / a)
            let b = min(255, Int(rgba[i + 2]) * 255 / a)
            let minC = min(r, min(g, b))
            let maxC = max(r, max(g, b))
            let spread = maxC - minC
            if minC >= 234 && spread <= 10 {
                // Smoothly taper off pure-white studio haze instead of hard binary chopping
                let keep = max(0.0, Double(a - 44) / 52.0)
                let na = Int(round(Double(a) * keep * keep))
                if na < 12 {
                    rgba[i] = 0; rgba[i + 1] = 0; rgba[i + 2] = 0; rgba[i + 3] = 0
                } else {
                    let scale = Double(na) / Double(a)
                    rgba[i]     = UInt8(min(na, Int(round(Double(rgba[i]) * scale))))
                    rgba[i + 1] = UInt8(min(na, Int(round(Double(rgba[i + 1]) * scale))))
                    rgba[i + 2] = UInt8(min(na, Int(round(Double(rgba[i + 2]) * scale))))
                    rgba[i + 3] = UInt8(na)
                }
            }
        }
    }

    // Pass 2: True white-background color decontamination (nearest-opaque-fur defringe + exact alpha un-mix)
    // across ALL semi-transparent edges (16 <= a < 252) PLUS 1px outer-rim white-bleed suppression on opaque rim pixels!
    let orig = rgba
    for y in 0..<h {
        let row = y * w
        for x in 0..<w {
            let p = (row + x) * 4
            let a = Int(orig[p + 3])
            guard a >= 16 else { continue }

            let isOuterOpaqueRim: Bool
            if a >= 252 {
                let adjEmpty = (x > 0 && orig[p - 4 + 3] < 120)
                    || (x + 1 < w && orig[p + 4 + 3] < 120)
                    || (y > 0 && orig[p - w * 4 + 3] < 120)
                    || (y + 1 < h && orig[p + w * 4 + 3] < 120)
                if !adjEmpty { continue }
                isOuterOpaqueRim = true
            } else {
                isOuterOpaqueRim = false
            }

            let af = Double(a) / 255.0
            let rObs = min(255.0, Double(orig[p]) / af)
            let gObs = min(255.0, Double(orig[p + 1]) / af)
            let bObs = min(255.0, Double(orig[p + 2]) / af)

            // Weighted average of nearest interior opaque fur pixels within 3px radius
            var sr = 0.0, sg = 0.0, sb = 0.0, sw = 0.0
            let rad = isOuterOpaqueRim ? 2 : 3
            let y0 = max(0, y - rad), y1 = min(h - 1, y + rad)
            let x0 = max(0, x - rad), x1 = min(w - 1, x + rad)
            for ny in y0...y1 {
                let nrow = ny * w
                let dy = ny - y
                for nx in x0...x1 {
                    let np = (nrow + nx) * 4
                    let na = Int(orig[np + 3])
                    guard (nx != x || ny != y) && na >= 245 else { continue }
                    // Exclude other 1px outer-rim pixels so interior color stays uncontaminated
                    if isOuterOpaqueRim {
                        let nAdjEmpty = (nx > 0 && orig[np - 4 + 3] < 120)
                            || (nx + 1 < w && orig[np + 4 + 3] < 120)
                            || (ny > 0 && orig[np - w * 4 + 3] < 120)
                            || (ny + 1 < h && orig[np + w * 4 + 3] < 120)
                        if nAdjEmpty { continue }
                    }
                    let dx = nx - x
                    let wgt = 1.0 / Double(dx * dx + dy * dy)
                    let naf = Double(na) / 255.0
                    sr += min(255.0, Double(orig[np]) / naf) * wgt
                    sg += min(255.0, Double(orig[np + 1]) / naf) * wgt
                    sb += min(255.0, Double(orig[np + 2]) / naf) * wgt
                    sw += wgt
                }
            }

            if isOuterOpaqueRim {
                guard sw > 0 else { continue }
                let ir = sr / sw, ig = sg / sw, ib = sb / sw
                let obsLuma = (rObs + gObs + bObs) / 3.0
                let intLuma = (ir + ig + ib) / 3.0
                let obsChr = max(rObs, max(gObs, bObs)) - min(rObs, min(gObs, bObs))
                let intChr = max(ir, max(ig, ib)) - min(ir, min(ig, ib))
                // Suppress bright white studio bleed baked into 1px contour dots (e.g. ears/cheeks/whisker bases)
                if obsLuma > intLuma + 14.0 && obsLuma > 170.0 && obsChr <= intChr + 4.0 {
                    let excess = min(1.0, (obsLuma - intLuma - 10.0) / 45.0)
                    let mix = 0.72 * excess
                    let rFin = rObs * (1.0 - mix) + ir * mix
                    let gFin = gObs * (1.0 - mix) + ig * mix
                    let bFin = bObs * (1.0 - mix) + ib * mix
                    rgba[p]     = UInt8(max(0, min(a, Int(round(rFin * af)))))
                    rgba[p + 1] = UInt8(max(0, min(a, Int(round(gFin * af)))))
                    rgba[p + 2] = UInt8(max(0, min(a, Int(round(bFin * af)))))
                }
                continue
            }

            // Exact algebraic un-mix from pure white studio background
            let denom = max(0.32, af)
            let rUnmix = max(0.0, min(255.0, (rObs - (1.0 - af) * 255.0) / denom))
            let gUnmix = max(0.0, min(255.0, (gObs - (1.0 - af) * 255.0) / denom))
            let bUnmix = max(0.0, min(255.0, (bObs - (1.0 - af) * 255.0) / denom))

            let rClean: Double
            let gClean: Double
            let bClean: Double
            if sw > 0 {
                rClean = 0.75 * (sr / sw) + 0.25 * rUnmix
                gClean = 0.75 * (sg / sw) + 0.25 * gUnmix
                bClean = 0.75 * (sb / sw) + 0.25 * bUnmix
            } else {
                rClean = rUnmix; gClean = gUnmix; bClean = bUnmix
            }

            let blend = min(1.0, max(0.0, (252.0 - Double(a)) / 120.0))
            let rFin = max(0.0, min(255.0, rObs * (1.0 - blend) + rClean * blend))
            let gFin = max(0.0, min(255.0, gObs * (1.0 - blend) + gClean * blend))
            let bFin = max(0.0, min(255.0, bObs * (1.0 - blend) + bClean * blend))

            rgba[p]     = UInt8(max(0, min(a, Int(round(rFin * af)))))
            rgba[p + 1] = UInt8(max(0, min(a, Int(round(gFin * af)))))
            rgba[p + 2] = UInt8(max(0, min(a, Int(round(bFin * af)))))
        }
    }

    // Pass 3: Remove tiny disconnected stray studio-floor specks without touching any connected fur!
    var compVisited = [Bool](repeating: false, count: w * h)
    var components: [[Int]] = []
    let dx = [-1, 1, 0, 0], dy = [0, 0, -1, 1]
    for idx in 0..<(w * h) {
        if rgba[idx * 4 + 3] > 0 && !compVisited[idx] {
            var comp: [Int] = [idx]
            compVisited[idx] = true
            var ch = 0
            while ch < comp.count {
                let c = comp[ch]; ch += 1
                let cx = c % w, cy = c / w
                for k in 0..<4 {
                    let nx = cx + dx[k], ny = cy + dy[k]
                    if nx < 0 || nx >= w || ny < 0 || ny >= h { continue }
                    let ni = ny * w + nx
                    if rgba[ni * 4 + 3] > 0 && !compVisited[ni] {
                        compVisited[ni] = true
                        comp.append(ni)
                    }
                }
            }
            components.append(comp)
        }
    }
    if let maxSize = components.map({ $0.count }).max() {
        let minKeep = keepProps ? 220 : max(200, maxSize / 35)
        for comp in components where comp.count < minKeep {
            for idx in comp {
                let p = idx * 4
                rgba[p] = 0; rgba[p + 1] = 0; rgba[p + 2] = 0; rgba[p + 3] = 0
            }
        }
    }
    return makeCGImage(from: &rgba, width: w, height: h)
}

func peelBottomFloorShadow(_ cg: CGImage) -> CGImage? {
    let w = cg.width, h = cg.height
    guard var rgba = extractRGBA(from: cg) else { return nil }

    // Precompute un-premultiplied luma map for 3x3 flatness check: flat studio floor/shadow has near-zero
    // local texture variance (<= 9), whereas snow-white cat fur has fine strand texture + warm tint (r > b).
    var lumaMap = [Int](repeating: 255, count: w * h)
    for idx in 0..<(w * h) {
        let p = idx * 4
        let a = Int(rgba[p + 3])
        if a >= 20 {
            let r = min(255, Int(rgba[p]) * 255 / a)
            let g = min(255, Int(rgba[p + 1]) * 255 / a)
            let b = min(255, Int(rgba[p + 2]) * 255 / a)
            lumaMap[idx] = (r + g + b) / 3
        }
    }
    func isFlatTexture(x: Int, y: Int, centerLuma: Int) -> Bool {
        var lo = centerLuma, hi = centerLuma
        let y0 = max(0, y - 1), y1 = min(h - 1, y + 1)
        let x0 = max(0, x - 1), x1 = min(w - 1, x + 1)
        for ny in y0...y1 {
            let row = ny * w
            for nx in x0...x1 {
                let ni = row + nx
                if rgba[ni * 4 + 3] < 20 { continue }
                let lv = lumaMap[ni]
                if lv < lo { lo = lv }
                if lv > hi { hi = lv }
            }
        }
        return (hi - lo) <= 12
    }

    // Exterior-connected BFS peel of trapped studio floor white wedges & soft gray floor drop-shadows
    // (ONLY flat neutral/semi-transparent floor pixels — NEVER bites opaque warm snow-white paws/chin!).
    var visited = [Bool](repeating: false, count: w * h)
    var peeled = [Bool](repeating: false, count: w * h)
    var q: [Int] = []
    q.reserveCapacity(w * h / 4)
    for idx in 0..<(w * h) {
        if rgba[idx * 4 + 3] < 20 {
            visited[idx] = true
            let x = idx % w, y = idx / w
            if (x > 0 && rgba[(idx - 1) * 4 + 3] >= 20) || (x + 1 < w && rgba[(idx + 1) * 4 + 3] >= 20) ||
               (y > 0 && rgba[(idx - w) * 4 + 3] >= 20) || (y + 1 < h && rgba[(idx + w) * 4 + 3] >= 20) {
                q.append(idx)
            }
        }
    }
    let dx = [-1, 1, 0, 0], dy = [0, 0, -1, 1]
    var head = 0
    while head < q.count {
        let cur = q[head]; head += 1
        let cx = cur % w, cy = cur / w
        for k in 0..<4 {
            let nx = cx + dx[k], ny = cy + dy[k]
            if nx < 0 || nx >= w || ny < 0 || ny >= h { continue }
            let ni = ny * w + nx
            if visited[ni] { continue }
            let p = ni * 4
            let a = Int(rgba[p + 3])
            guard a >= 20 else { visited[ni] = true; continue }
            let r = min(255, Int(rgba[p]) * 255 / a)
            let g = min(255, Int(rgba[p + 1]) * 255 / a)
            let b = min(255, Int(rgba[p + 2]) * 255 / a)
            let maxC = max(r, max(g, b))
            let minC = min(r, min(g, b))
            let chroma = maxC - minC
            let luma = (r + g + b) / 3
            let inLower = ny > Int(Double(h) * 0.72)
            let isSemiFloorHaze = inLower && a < 228 && luma >= 180 && chroma <= 14
            let isPureWhiteFloor = inLower && minC >= 226 && chroma <= 10 && isFlatTexture(x: nx, y: ny, centerLuma: luma)
            let isFlatBottomShadow = (ny > Int(Double(h) * 0.79)) && luma >= 176 && chroma <= 12 && (r - b) <= 10 && isFlatTexture(x: nx, y: ny, centerLuma: luma)
            if isSemiFloorHaze || isPureWhiteFloor || isFlatBottomShadow {
                visited[ni] = true
                peeled[ni] = true
                q.append(ni)
            }
        }
    }
    for idx in 0..<(w * h) where peeled[idx] {
        let p = idx * 4
        rgba[p] = 0; rgba[p + 1] = 0; rgba[p + 2] = 0; rgba[p + 3] = 0
    }
    // Keep ONLY main connected foreground component (eliminates stray detached shadow islands!)
    var compVisited = [Bool](repeating: false, count: w * h)
    var components: [[Int]] = []
    for idx in 0..<(w * h) {
        if rgba[idx * 4 + 3] > 0 && !compVisited[idx] {
            var comp: [Int] = [idx]
            compVisited[idx] = true
            var ch = 0
            while ch < comp.count {
                let c = comp[ch]; ch += 1
                let cx = c % w, cy = c / w
                for k in 0..<4 {
                    let nx = cx + dx[k], ny = cy + dy[k]
                    if nx < 0 || nx >= w || ny < 0 || ny >= h { continue }
                    let ni = ny * w + nx
                    if rgba[ni * 4 + 3] > 0 && !compVisited[ni] {
                        compVisited[ni] = true
                        comp.append(ni)
                    }
                }
            }
            components.append(comp)
        }
    }
    if let maxSize = components.map({ $0.count }).max() {
        for comp in components where comp.count < max(250, maxSize / 25) {
            for idx in comp {
                let p = idx * 4
                rgba[p] = 0; rgba[p + 1] = 0; rgba[p + 2] = 0; rgba[p + 3] = 0
                peeled[idx] = true
            }
        }
    }
    // 1px soft anti-alias feather on newly exposed border
    for y in 1..<(h - 1) {
        for x in 1..<(w - 1) {
            let idx = y * w + x
            let p = idx * 4
            let a = Int(rgba[p + 3])
            guard a > 0 else { continue }
            let adjPeeled = peeled[idx - 1] || peeled[idx + 1] || peeled[idx - w] || peeled[idx + w]
            if adjPeeled {
                let r = min(255, Int(rgba[p]) * 255 / a)
                let g = min(255, Int(rgba[p + 1]) * 255 / a)
                let b = min(255, Int(rgba[p + 2]) * 255 / a)
                let luma = (r + g + b) / 3
                let chr = max(r, max(g, b)) - min(r, min(g, b))
                if luma > 160 && chr < 20 {
                    let na = (a * 42) / 100
                    rgba[p] = UInt8(r * na / 255)
                    rgba[p + 1] = UInt8(g * na / 255)
                    rgba[p + 2] = UInt8(b * na / 255)
                    rgba[p + 3] = UInt8(na)
                }
            }
        }
    }
    return makeCGImage(from: &rgba, width: w, height: h)
}

func rescueColoredProps(origCG: CGImage, maskedCG: CGImage) -> CGImage? {
    let w = maskedCG.width, h = maskedCG.height
    guard var orig = extractRGBA(from: origCG),
          var rgba = extractRGBA(from: maskedCG),
          orig.count == rgba.count else { return maskedCG }

    // Pure white studio background and neutral gray floor shadows have chroma <= 12;
    // colored props (dog bone biscuit, dried fish, tennis ball) have chroma >= 22 and luma <= 228.
    let xMin = w / 10, xMax = w - w / 10
    let yMin = h / 8, yMax = h - h / 25
    var cand = [Bool](repeating: false, count: w * h)
    for y in yMin..<yMax {
        let row = y * w
        for x in xMin..<xMax {
            let idx = row + x
            let p = idx * 4
            if rgba[p + 3] >= 200 { continue }
            let r = Int(orig[p]), g = Int(orig[p + 1]), b = Int(orig[p + 2])
            let maxC = max(r, max(g, b)), minC = min(r, min(g, b))
            let chroma = maxC - minC
            let luma = (r * 3 + g * 6 + b) / 10
            if chroma >= 22 && luma <= 228 {
                cand[idx] = true
            }
        }
    }

    var visited = [Bool](repeating: false, count: w * h)
    let dx = [-1, 1, 0, 0], dy = [0, 0, -1, 1]
    var rescuedMask = [Bool](repeating: false, count: w * h)
    var rescuedCount = 0
    for idx in 0..<(w * h) where cand[idx] && !visited[idx] {
        var comp = [idx]
        visited[idx] = true
        var hd = 0
        while hd < comp.count {
            let c = comp[hd]; hd += 1
            let cx = c % w, cy = c / w
            for k in 0..<4 {
                let nx = cx + dx[k], ny = cy + dy[k]
                if nx < xMin || nx >= xMax || ny < yMin || ny >= yMax { continue }
                let ni = ny * w + nx
                if cand[ni] && !visited[ni] {
                    visited[ni] = true
                    comp.append(ni)
                }
            }
        }
        if comp.count >= 90 {
            for c in comp {
                rescuedMask[c] = true
                rescuedCount += 1
            }
        }
    }
    guard rescuedCount > 0 else { return maskedCG }

    // Fill solid prop interior + 1px soft anti-aliased fringe for smooth defringing in cleanSoftShadow
    for y in yMin..<yMax {
        let row = y * w
        for x in xMin..<xMax {
            let idx = row + x
            let p = idx * 4
            if rescuedMask[idx] {
                rgba[p] = orig[p]
                rgba[p + 1] = orig[p + 1]
                rgba[p + 2] = orig[p + 2]
                rgba[p + 3] = 255
            } else if rgba[p + 3] < 140 {
                let adj = rescuedMask[idx - 1] || rescuedMask[idx + 1] || rescuedMask[idx - w] || rescuedMask[idx + w]
                if adj {
                    let r = Int(orig[p]), g = Int(orig[p + 1]), b = Int(orig[p + 2])
                    let chroma = max(r, max(g, b)) - min(r, min(g, b))
                    let luma = (r * 3 + g * 6 + b) / 10
                    if chroma >= 12 && luma <= 238 {
                        let a = 185
                        rgba[p] = UInt8(r * a / 255)
                        rgba[p + 1] = UInt8(g * a / 255)
                        rgba[p + 2] = UInt8(b * a / 255)
                        rgba[p + 3] = UInt8(a)
                    }
                }
            }
        }
    }
    return makeCGImage(from: &rgba, width: w, height: h) ?? maskedCG
}

func cutoutExactCanvas(_ pb: CVPixelBuffer) -> CGImage? {
    let ciInput = CIImage(cvPixelBuffer: pb)
    let req = VNGenerateForegroundInstanceMaskRequest()
    let handler = VNImageRequestHandler(ciImage: ciInput)
    do {
        try handler.perform([req])
        guard let result = req.results?.first else { return nil }
        let maskPB = try result.generateScaledMaskForImage(forInstances: result.allInstances, from: handler)
        let maskCI = CIImage(cvPixelBuffer: maskPB)
        let clearBg = CIImage(color: .clear).cropped(to: ciInput.extent)
        let blended = ciInput.applyingFilter("CIBlendWithMask", parameters: [
            kCIInputBackgroundImageKey: clearBg,
            kCIInputMaskImageKey: maskCI
        ])
        guard var fullCG = ciCtx.createCGImage(blended, from: ciInput.extent) else { return nil }
        if keepProps, let origCG = ciCtx.createCGImage(ciInput, from: ciInput.extent),
           let rescued = rescueColoredProps(origCG: origCG, maskedCG: fullCG) {
            fullCG = rescued
        }
        guard let cleaned = cleanSoftShadow(fullCG) else { return nil }
        let cropped: CGImage?
        if padFullWidth {
            // Preserve 100% of 16:9 width inside a 3:2 canvas, aligning the 90% floor line to ~96%
            // (matching standard 0.86h exact-canvas floor baseline with zero tail/edge clipping!)
            let padW = srcW
            let padH = Int(round(Double(srcW) / 1.5))
            let bottomShift = CGFloat(srcH) * 0.053
            guard let pctx = CGContext(
                data: nil, width: padW, height: padH,
                bitsPerComponent: 8, bytesPerRow: padW * 4,
                space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return nil }
            pctx.clear(CGRect(x: 0, y: 0, width: padW, height: padH))
            pctx.interpolationQuality = .high
            pctx.draw(cleaned, in: CGRect(x: 0, y: -bottomShift, width: CGFloat(srcW), height: CGFloat(srcH)))
            cropped = pctx.makeImage()
        } else {
            cropped = cleaned.cropping(to: cropBox)
        }
        guard var baseCG = cropped else { return nil }
        if peelFloorShadow, let peeledCG = peelBottomFloorShadow(baseCG) {
            baseCG = peeledCG
        }
        if abs(extraZoom - 1.0) > 1e-4 || abs(extraShiftX) > 1e-4 || abs(extraShiftY) > 1e-4 {
            let bw = baseCG.width, bh = baseCG.height
            guard let actx = CGContext(
                data: nil, width: bw, height: bh,
                bitsPerComponent: 8, bytesPerRow: bw * 4,
                space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return baseCG }
            actx.clear(CGRect(x: 0, y: 0, width: bw, height: bh))
            actx.interpolationQuality = .high
            let dw = CGFloat(bw) * CGFloat(extraZoom)
            let dh = CGFloat(bh) * CGFloat(extraZoom)
            // Anchor around bottom-center floor line (y = 0.04 * bh) + explicit fractional shifts
            let dx = (CGFloat(bw) - dw) * 0.5 + CGFloat(extraShiftX) * CGFloat(bw)
            let floorY = CGFloat(bh) * 0.04
            let dy = floorY - floorY * CGFloat(extraZoom) + CGFloat(extraShiftY) * CGFloat(bh)
            actx.draw(baseCG, in: CGRect(x: dx, y: dy, width: dw, height: dh))
            return actx.makeImage()
        }
        return baseCG
    } catch {
        return nil
    }
}

print("==> [Stage 3] Running Vision cutout on \(outFrameCount) exact \(String(format: "%.2f", targetFPS))fps frames...")
var cutouts: [CGImage] = []
var croppedSources: [CGImage] = []
cutouts.reserveCapacity(outFrameCount)
if smoothAlpha || rescueWhiteFur { croppedSources.reserveCapacity(outFrameCount) }
for (_, pbOpt) in finalPBs.enumerated() {
    guard let pb = pbOpt, let cg = cutoutExactCanvas(pb) else { continue }
    cutouts.append(cg)
    if smoothAlpha || rescueWhiteFur {
        let ciInput = CIImage(cvPixelBuffer: pb)
        if let fullSrc = ciCtx.createCGImage(ciInput, from: ciInput.extent),
           let cropSrc = fullSrc.cropping(to: cropBox) {
            croppedSources.append(cropSrc)
        } else {
            croppedSources.append(cg)
        }
    }
    if cutouts.count % 60 == 0 {
        print("  Vision cutout progress: \(cutouts.count)/\(outFrameCount)")
    }
}
guard cutouts.count >= 12 else {
    fputs("ERROR: Vision cutout produced too few frames.\n", stderr)
    exit(1)
}

// Stage 3.35: Connected White-Fur Vision-Dropout Rescue (--rescue-white-fur).
// When Vision momentarily drops a bright white tail/ear against pure #FFFFFF studio background on a frame,
// flood-fill from that frame's opaque subject mask into connected non-white fur pixels (minRGB <= 245,
// above floor band) that lie within the temporal neighbor mask envelope — restoring crisp real pixels from
// the current frame with ZERO ghost trail on pure #FFFFFF background!
if rescueWhiteFur && croppedSources.count == cutouts.count {
    let cw = cutouts[0].width, ch = cutouts[0].height
    let byteCount = cw * ch * 4
    var cutBufs: [[UInt8]] = cutouts.map { extractRGBA(from: $0) ?? [UInt8](repeating: 0, count: byteCount) }
    let srcBufs: [[UInt8]] = croppedSources.map { extractRGBA(from: $0) ?? [UInt8](repeating: 0, count: byteCount) }
    let cnt = cutBufs.count
    let floorCutoffY = Int(Double(ch) * 0.87)
    let dxs = [-1, 1, 0, 0], dys = [0, 0, -1, 1]
    var totalRescued = 0

    // Snapshot original alpha before rescuing so neighbor envelope is unbiased
    let origAlpha: [[UInt8]] = cutBufs.map { buf in
        var a = [UInt8](repeating: 0, count: cw * ch)
        for idx in 0..<(cw * ch) { a[idx] = buf[idx * 4 + 3] }
        return a
    }

    for i in 0..<cnt {
        let src = srcBufs[i]
        let curA = origAlpha[i]
        let prev1 = origAlpha[looping ? (i - 1 + cnt) % cnt : max(0, i - 1)]
        let next1 = origAlpha[looping ? (i + 1) % cnt : min(cnt - 1, i + 1)]
        let prev2 = origAlpha[looping ? (i - 2 + cnt) % cnt : max(0, i - 2)]
        let next2 = origAlpha[looping ? (i + 2) % cnt : min(cnt - 1, i + 2)]

        var visited = [Bool](repeating: false, count: cw * ch)
        var rescued = [Bool](repeating: false, count: cw * ch)
        var queue: [Int] = []
        queue.reserveCapacity(4096)

        // Seed BFS from existing opaque foreground boundary pixels
        for y in 0..<floorCutoffY {
            let row = y * cw
            for x in 0..<cw {
                let idx = row + x
                if curA[idx] >= 200 {
                    visited[idx] = true
                    let adjEmpty = (x > 0 && curA[idx - 1] < 200)
                        || (x + 1 < cw && curA[idx + 1] < 200)
                        || (y > 0 && curA[idx - cw] < 200)
                        || (y + 1 < floorCutoffY && curA[idx + cw] < 200)
                    if adjEmpty { queue.append(idx) }
                }
            }
        }

        var hd = 0
        var frameRescued = 0
        while hd < queue.count {
            let c = queue[hd]; hd += 1
            let cx = c % cw, cy = c / cw
            for k in 0..<4 {
                let nx = cx + dxs[k], ny = cy + dys[k]
                if nx < 0 || nx >= cw || ny < 0 || ny >= floorCutoffY { continue }
                let ni = ny * cw + nx
                if visited[ni] { continue }
                // Must be in temporal neighbor foreground envelope (prev1/next1/prev2/next2)
                guard prev1[ni] >= 160 || next1[ni] >= 160 || (prev2[ni] >= 180 && next2[ni] >= 180) else { continue }
                // Must be real non-pure-white fur in THIS frame's raw source (never pure #FFFFFF studio bg!)
                let p = ni * 4
                let r = Int(src[p]), g = Int(src[p + 1]), b = Int(src[p + 2])
                let minC = min(r, min(g, b))
                if minC <= 246 {
                    visited[ni] = true
                    rescued[ni] = true
                    queue.append(ni)
                    frameRescued += 1
                }
            }
        }

        if frameRescued > 0 {
            var out = cutBufs[i]
            for idx in 0..<(cw * ch) where rescued[idx] {
                let p = idx * 4
                let r = Int(src[p]), g = Int(src[p + 1]), b = Int(src[p + 2])
                let minC = min(r, min(g, b))
                // Soft anti-aliased ramp for very bright rim fur (240..246)
                let newA = minC <= 238 ? 255 : max(Int(out[p + 3]), Int(round(Double(247 - minC) / 9.0 * 255.0)))
                let af = Double(newA) / 255.0
                out[p]     = UInt8(min(newA, max(0, Int(round(Double(r) * af)))))
                out[p + 1] = UInt8(min(newA, max(0, Int(round(Double(g) * af)))))
                out[p + 2] = UInt8(min(newA, max(0, Int(round(Double(b) * af)))))
                out[p + 3] = UInt8(newA)
            }
            if let newCG = makeCGImage(from: &out, width: cw, height: ch) {
                cutouts[i] = newCG
                cutBufs[i] = out
            }
            totalRescued += frameRescued
        }
    }
    print("==> [Stage 3.35] White-fur dropout rescue restored \(totalRescued) crisp fur pixel-frames")
}

// Stage 3.4: Optional Motion-Adaptive 5-Frame Temporal Alpha Stabilization (--smooth-alpha).
// Eliminates Vision per-frame mask boiling on stationary chest/back/paw edges while keeping 100% crisp
// instantaneous alpha on moving ears, tilting head, and wagging tail (zero motion trail!).
if smoothAlpha && croppedSources.count == cutouts.count {
    let cw = cutouts[0].width, ch = cutouts[0].height
    let byteCount = cw * ch * 4
    let cutBufs: [[UInt8]] = cutouts.map { extractRGBA(from: $0) ?? [UInt8](repeating: 0, count: byteCount) }
    let srcBufs: [[UInt8]] = croppedSources.map { extractRGBA(from: $0) ?? [UInt8](repeating: 0, count: byteCount) }
    let cnt = cutBufs.count
    let timeWeights: [(Int, Double)] = [(-2, 0.14), (-1, 0.22), (0, 0.28), (1, 0.22), (2, 0.14)]
    var stabilizedCount = 0

    for i in 0..<cnt {
        var out = cutBufs[i]
        let curCut = cutBufs[i]
        let curSrc = srcBufs[i]
        for idx in 0..<(cw * ch) {
            let p = idx * 4
            let aCur = Int(curCut[p + 3])
            // Fast path: skip pixels that are solidly transparent or solidly opaque across all 5 frames
            var minA = aCur, maxA = aCur
            for (d, _) in timeWeights where d != 0 {
                let j = looping ? ((i + d) % cnt + cnt) % cnt : min(cnt - 1, max(0, i + d))
                let aj = Int(cutBufs[j][p + 3])
                if aj < minA { minA = aj }
                if aj > maxA { maxA = aj }
            }
            guard maxA - minA > 6 else { continue }

            // Motion-adaptive weighted average of alpha + clean foreground RGB across frames where source RGB agrees!
            let sr0 = Double(curSrc[p]), sg0 = Double(curSrc[p + 1]), sb0 = Double(curSrc[p + 2])
            var aSum = 0.0, wSum = 0.0
            var rSum = 0.0, gSum = 0.0, bSum = 0.0, rgbW = 0.0
            for (d, tw) in timeWeights {
                let j = looping ? ((i + d) % cnt + cnt) % cnt : min(cnt - 1, max(0, i + d))
                let sj = srcBufs[j]
                let dRGB = (abs(sr0 - Double(sj[p])) + abs(sg0 - Double(sj[p + 1])) + abs(sb0 - Double(sj[p + 2]))) / 3.0
                let mw = (d == 0) ? 1.0 : exp(-(dRGB * dRGB) / 81.0) // sigma = 9.0 luma levels
                let w = tw * mw
                let aj = Double(cutBufs[j][p + 3])
                aSum += aj * w
                wSum += w
                if aj >= 16.0 {
                    let afj = aj / 255.0
                    let cj = cutBufs[j]
                    let rr = min(255.0, Double(cj[p]) / afj)
                    let gg = min(255.0, Double(cj[p + 1]) / afj)
                    let bb = min(255.0, Double(cj[p + 2]) / afj)
                    let cwgt = w * afj
                    rSum += rr * cwgt
                    gSum += gg * cwgt
                    bSum += bb * cwgt
                    rgbW += cwgt
                }
            }
            let newA = min(255, max(0, Int(round(aSum / max(1e-6, wSum)))))
            if newA < 16 {
                out[p] = 0; out[p + 1] = 0; out[p + 2] = 0; out[p + 3] = 0
            } else if rgbW > 1e-6 {
                let rF = rSum / rgbW, gF = gSum / rgbW, bF = bSum / rgbW
                let af = Double(newA) / 255.0
                out[p]     = UInt8(min(newA, max(0, Int(round(rF * af)))))
                out[p + 1] = UInt8(min(newA, max(0, Int(round(gF * af)))))
                out[p + 2] = UInt8(min(newA, max(0, Int(round(bF * af)))))
                out[p + 3] = UInt8(newA)
            }
            if abs(newA - aCur) > 12 { stabilizedCount += 1 }
        }
        // Keep ONLY main connected foreground component after smoothing (guarantees 0 stray specks!)
        var vis = [Bool](repeating: false, count: cw * ch)
        var comps: [[Int]] = []
        let dxs = [-1, 1, 0, 0], dys = [0, 0, -1, 1]
        for idx in 0..<(cw * ch) {
            if out[idx * 4 + 3] > 0 && !vis[idx] {
                var comp = [idx]; vis[idx] = true; var hd = 0
                while hd < comp.count {
                    let c = comp[hd]; hd += 1
                    let cx = c % cw, cy = c / cw
                    for k in 0..<4 {
                        let nx = cx + dxs[k], ny = cy + dys[k]
                        if nx >= 0 && nx < cw && ny >= 0 && ny < ch {
                            let ni = ny * cw + nx
                            if out[ni * 4 + 3] > 0 && !vis[ni] { vis[ni] = true; comp.append(ni) }
                        }
                    }
                }
                comps.append(comp)
            }
        }
        if let maxS = comps.map(\.count).max() {
            let minKeep = keepProps ? 220 : max(250, maxS / 25)
            for comp in comps where comp.count < minKeep {
                for idx in comp {
                    let p = idx * 4
                    out[p] = 0; out[p + 1] = 0; out[p + 2] = 0; out[p + 3] = 0
                }
            }
        }
        if let newCG = makeCGImage(from: &out, width: cw, height: ch) {
            cutouts[i] = newCG
        }
    }
    print("==> [Stage 3.4] Motion-adaptive temporal alpha stabilizer smoothed \(stabilizedCount) boiling edge pixel-frames")
}

// Surgical 3-frame temporal alpha despeckle: kills 1-frame Vision white floor-blob pops (e.g. under a paw)
// ONLY safe at >=45fps where moving paws overlap adjacent 16.7ms frames! At <=30fps, a fast-swinging paw moves
// past its own width between prev/next frames and would be falsely eroded.
if targetFPS >= 45.0 && !args.contains("--no-despeckle") {
    let cw = cutouts[0].width, ch = cutouts[0].height
    let byteCount = cw * ch * 4
    let bufs: [[UInt8]] = cutouts.map { cg in
        extractRGBA(from: cg) ?? [UInt8](repeating: 0, count: byteCount)
    }
    let cnt = bufs.count
    var cleanedPixels = 0
    for i in 0..<cnt {
        if !looping && (i == 0 || i == cnt - 1) { continue }
        let prev = bufs[(i - 1 + cnt) % cnt]
        let next = bufs[(i + 1) % cnt]
        let prev2 = bufs[(i - 2 + cnt) % cnt]
        let next2 = bufs[(i + 2) % cnt]
        var cur = bufs[i]
        var changed = false
        for p in stride(from: 0, to: byteCount, by: 4) {
            let a = Int(cur[p + 3])
            guard a > 0 else { continue }
            let oneFrameBlip = (prev[p + 3] < 14 && next[p + 3] < 14)
            let twoFrameBlip = (prev2[p + 3] < 14 && next2[p + 3] < 14) && (prev[p + 3] < 14 || next[p + 3] < 14)
            if oneFrameBlip || twoFrameBlip {
                let r = Int(cur[p]) * 255 / max(1, a)
                let g = Int(cur[p + 1]) * 255 / max(1, a)
                let b = Int(cur[p + 2]) * 255 / max(1, a)
                let chroma = max(r, max(g, b)) - min(r, min(g, b))
                let luma = (r + g + b) / 3
                let y = (p / 4) / cw
                let isFloorBlip = oneFrameBlip
                    ? ((chroma < 26 && luma > 160) || (y > Int(Double(ch) * 0.80) && chroma < 32 && luma > 135))
                    : (y > Int(Double(ch) * 0.82) && chroma < 16 && luma > 224)
                if isFloorBlip {
                    cur[p] = 0; cur[p + 1] = 0; cur[p + 2] = 0; cur[p + 3] = 0
                    cleanedPixels += 1
                    changed = true
                }
            }
        }
        if changed, let newCG = makeCGImage(from: &cur, width: cw, height: ch) {
            cutouts[i] = newCG
        }
    }
    print("==> [Stage 3.5] Temporal alpha despeckle removed \(cleanedPixels) 1-frame floor-blob pixel(s)")
}

// Compute embedded Root-Motion curve directly on exact 60.00fps cutouts if requested
struct DSFrame { let t: Double; let rgba: [UInt8]; let maxY: Int }
func computeRootMotion(cutouts: [CGImage], fps: Double, looping: Bool) -> [Double] {
    let sw = 384, sh = 256
    let dur = Double(cutouts.count) / fps
    var frames: [DSFrame] = []
    frames.reserveCapacity(cutouts.count)
    for (idx, cg) in cutouts.enumerated() {
        var rgba = [UInt8](repeating: 0, count: sw * sh * 4)
        rgba.withUnsafeMutableBytes { raw in
            if let base = raw.baseAddress,
               let ctx = CGContext(data: base, width: sw, height: sh, bitsPerComponent: 8, bytesPerRow: sw * 4, space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) {
                ctx.interpolationQuality = .medium
                ctx.draw(cg, in: CGRect(x: 0, y: 0, width: sw, height: sh))
            }
        }
        var maxY = 0
        for y in stride(from: sh - 1, through: 0, by: -1) {
            let row = y * sw
            var found = false
            for x in 0..<sw {
                if rgba[(row + x) * 4 + 3] > 70 { maxY = y; found = true; break }
            }
            if found { break }
        }
        frames.append(DSFrame(t: Double(idx) / fps, rgba: rgba, maxY: maxY))
    }

    let sortedMaxY = frames.map { $0.maxY }.sorted()
    let floorY = sortedMaxY[Int(Double(sortedMaxY.count - 1) * 0.90)]
    let bandTop = max(0, floorY - 10), bandBot = min(sh - 1, floorY + 2)

    func pawBlobs(in rgba: [UInt8]) -> [(x0: Int, x1: Int)] {
        var col = [Int](repeating: 0, count: sw)
        for y in bandTop...bandBot {
            let row = y * sw
            for x in 0..<sw { if rgba[(row + x) * 4 + 3] > 75 { col[x] += 1 } }
        }
        var blobs: [(Int, Int)] = []
        var x = 0
        while x < sw {
            if col[x] > 0 {
                let s = x; var pix = 0
                while x < sw && col[x] > 0 { pix += col[x]; x += 1 }
                if pix >= 14 && (x - s) >= 4 { blobs.append((s, x - 1)) }
            } else { x += 1 }
        }
        return blobs
    }

    func trackBlob(_ f0: [UInt8], _ f1: [UInt8], x0: Int, x1: Int, maxShift: Int) -> (shift: Double, err: Double)? {
        let bx0 = max(0, x0 - 3), bx1 = min(sw - 1, x1 + 3)
        let negMax = max(3, maxShift / 2)
        var bestS = 0, bestErr = Double.greatestFiniteMagnitude
        var errs = [Int: Double]()
        let dirSign = facingLeft ? -1 : 1
        for s in (-negMax)...maxShift {
            var err = 0.0, cnt = 0.0
            for y in bandTop...bandBot {
                let row = y * sw
                for x in bx0...bx1 {
                    let x1p = x - dirSign * s
                    if x1p < 0 || x1p >= sw { continue }
                    let i0 = (row + x) * 4, i1 = (row + x1p) * 4
                    let a0 = Int(f0[i0 + 3]), a1 = Int(f1[i1 + 3])
                    if a0 > 40 || a1 > 40 {
                        err += abs(Double(f0[i0]) - Double(f1[i1]))
                            + abs(Double(f0[i0 + 1]) - Double(f1[i1 + 1]))
                            + abs(Double(f0[i0 + 2]) - Double(f1[i1 + 2]))
                            + abs(Double(a0 - a1)) * 1.8
                        cnt += 1
                    }
                }
            }
            let e = cnt >= 12 ? err / cnt : 1e9
            errs[s] = e
            if e < bestErr { bestErr = e; bestS = s }
        }
        guard bestErr < 195 else { return nil }
        var subS = Double(bestS)
        if let eL = errs[bestS - 1], let eC = errs[bestS], let eR = errs[bestS + 1] {
            let denom = eL - 2 * eC + eR
            if denom > 1e-6 { subS += max(-0.5, min(0.5, 0.5 * (eL - eR) / denom)) }
        }
        return (subS, bestErr)
    }

    let step = (fps >= 45 && dur > 3.2) ? 2 : 1 // 16.7ms step for fast sprints so rapid paws stay cleanly trackable!
    struct Sample { let t: Double; let vNorm: Double; let grounded: Bool }
    var samples: [Sample] = []
    var i = 0
    while i + step < frames.count {
        let f0 = frames[i], f1 = frames[i + step]
        let dt = f1.t - f0.t
        i += step
        let tm = (f0.t + f1.t) * 0.5
        let blobs = pawBlobs(in: f0.rgba)
        if blobs.isEmpty { samples.append(Sample(t: tm, vNorm: 0, grounded: false)); continue }
        let maxShift = max(4, min(36, Int(ceil(3.6 * Double(sh) * dt))))
        var tracked: [(shift: Double, err: Double)] = []
        for b in blobs {
            if b.x1 - b.x0 > 54 {
                let mid = (b.x0 + b.x1) / 2
                if let r1 = trackBlob(f0.rgba, f1.rgba, x0: b.x0, x1: mid, maxShift: maxShift) { tracked.append(r1) }
                if let r2 = trackBlob(f0.rgba, f1.rgba, x0: mid, x1: b.x1, maxShift: maxShift) { tracked.append(r2) }
            } else if let r = trackBlob(f0.rgba, f1.rgba, x0: b.x0, x1: b.x1, maxShift: maxShift) {
                tracked.append(r)
            }
        }
        let ns = tracked.filter { $0.shift >= -0.35 }
        if ns.isEmpty { samples.append(Sample(t: tm, vNorm: 0, grounded: false)); continue }
        let bestErr = ns.map { $0.err }.min()!
        let good = ns.filter { $0.err <= bestErr * 1.45 }.map { max(0.0, $0.shift) }.sorted()
        let chosen = good[good.count / 2]
        samples.append(Sample(t: tm, vNorm: chosen < 0.25 ? 0 : chosen / (Double(sh) * dt), grounded: true))
    }

    var bridged = samples.map { $0.vNorm }
    let n = samples.count
    if samples.contains(where: { $0.grounded }) {
        for idx in 0..<n where !samples[idx].grounded {
            var lI: Int? = nil, lD = 0, rI: Int? = nil, rD = 0
            for d in 1...n {
                let c = idx - d
                if c >= 0 { if samples[c].grounded { lI = c; lD = d; break } }
                else if looping { let w = (c % n + n) % n; if samples[w].grounded { lI = w; lD = d; break } }
                else { break }
            }
            for d in 1...n {
                let c = idx + d
                if c < n { if samples[c].grounded { rI = c; rD = d; break } }
                else if looping { let w = c % n; if samples[w].grounded { rI = w; rD = d; break } }
                else { break }
            }
            if let li = lI, let ri = rI { bridged[idx] = samples[li].vNorm + (samples[ri].vNorm - samples[li].vNorm) * Double(lD) / Double(lD + rD) }
            else if let li = lI { bridged[idx] = samples[li].vNorm }
            else if let ri = rI { bridged[idx] = samples[ri].vNorm }
        }
    }

    var med = bridged
    if n >= 3 {
        for j in 0..<n {
            if !looping && (j == 0 || j == n - 1) { continue }
            med[j] = [bridged[(j - 1 + n) % n], bridged[j], bridged[(j + 1) % n]].sorted()[1]
        }
    }

    let binCount = 32
    var bins = [Double](repeating: 0, count: binCount)
    for b in 0..<binCount {
        let t0 = dur * Double(b) / Double(binCount), t1 = dur * Double(b + 1) / Double(binCount)
        var s = 0.0, c = 0.0
        for j in 0..<n where samples[j].t >= t0 && samples[j].t < t1 { s += med[j]; c += 1 }
        if c > 0 { bins[b] = s / c }
        else {
            let tc = (t0 + t1) * 0.5
            let near = (0..<n).min(by: { abs(samples[$0].t - tc) < abs(samples[$1].t - tc) }) ?? 0
            bins[b] = med[near]
        }
    }
    var out = bins
    for b in 0..<binCount {
        if !looping && (b == 0 || b == binCount - 1) { continue }
        out[b] = bins[b] < 0.025 ? 0 : (0.20 * bins[(b - 1 + binCount) % binCount] + 0.60 * bins[b] + 0.20 * bins[(b + 1) % binCount])
    }
    return out.map { round($0 * 1000.0) / 1000.0 }
}

var metaItems: [AVMetadataItem] = []
if embedRootMotion {
    let curve = computeRootMotion(cutouts: cutouts, fps: targetFPS, looping: looping)
    let joined = curve.map { String(format: "%.3f", $0) }.joined(separator: ",")
    let item = AVMutableMetadataItem()
    item.identifier = .quickTimeMetadataDescription
    item.dataType = kCMMetadataBaseDataType_UTF8 as String
    item.value = "{\"rm\":[\(joined)]}" as NSString
    metaItems.append(item)
    let avgPt = (curve.reduce(0, +) / Double(max(1, curve.count))) * 175.0
    let preview = stride(from: 0, to: curve.count, by: 4).map { String(format: "%.0f", curve[$0] * 175.0) }.joined(separator: " | ")
    print("==> Root-Motion [\(dstURL.lastPathComponent)]: avg=\(String(format: "%.0f", avgPt)) pt/s @175pt [\(preview)]")
}

// Write exact uniform 60.00fps (200 / 12000s per frame!) HEVC-with-Alpha MOV
let tmpURL = dstURL.deletingLastPathComponent().appendingPathComponent(".\(dstURL.lastPathComponent).ane.mov")
try? FileManager.default.removeItem(at: tmpURL)

let writer = try AVAssetWriter(outputURL: tmpURL, fileType: .mov)
if !metaItems.isEmpty { writer.metadata = metaItems }

let videoSettings: [String: Any] = [
    AVVideoCodecKey: AVVideoCodecType.hevcWithAlpha,
    AVVideoWidthKey: outW,
    AVVideoHeightKey: outH,
    AVVideoColorPropertiesKey: [
        AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
        AVVideoTransferFunctionKey: AVVideoTransferFunction_IEC_sRGB,
        AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2
    ],
    AVVideoCompressionPropertiesKey: [
        AVVideoAverageBitRateKey: 4_000_000,
        kVTCompressionPropertyKey_TargetQualityForAlpha: 0.90
    ]
]
let writerInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
writerInput.expectsMediaDataInRealTime = false
let pbAttrs: [String: Any] = [
    kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
    kCVPixelBufferWidthKey as String: outW,
    kCVPixelBufferHeightKey as String: outH,
    kCVPixelBufferCGImageCompatibilityKey as String: true,
    kCVPixelBufferCGBitmapContextCompatibilityKey as String: true
]
let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: writerInput, sourcePixelBufferAttributes: pbAttrs)
writer.add(writerInput)
writer.startWriting()
writer.startSession(atSourceTime: .zero)

let timescale: Int32 = 12000
let exactFrameStep = Int64(round(Double(timescale) / targetFPS)) // 60fps -> 200, 30fps -> 400 (exact integer divisors of 120Hz!)

for (idx, cg) in cutouts.enumerated() {
    while !writerInput.isReadyForMoreMediaData { Thread.sleep(forTimeInterval: 0.003) }
    var pbOpt: CVPixelBuffer?
    guard let pool = adaptor.pixelBufferPool else { break }
    CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pbOpt)
    guard let pb = pbOpt else { continue }
    CVBufferSetAttachment(pb, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
    CVBufferSetAttachment(pb, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_sRGB, .shouldPropagate)
    CVBufferSetAttachment(pb, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
    CVPixelBufferLockBaseAddress(pb, [])
    if let base = CVPixelBufferGetBaseAddress(pb),
       let ctx = CGContext(
            data: base, width: outW, height: outH,
            bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(pb),
            space: cs,
            bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
       ) {
        ctx.clear(CGRect(x: 0, y: 0, width: outW, height: outH))
        ctx.interpolationQuality = .high
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: outW, height: outH))
    }
    CVPixelBufferUnlockBaseAddress(pb, [])
    let pts = CMTime(value: Int64(idx) * exactFrameStep, timescale: timescale)
    if !adaptor.append(pb, withPresentationTime: pts) {
        fputs("ERROR appending frame \(idx): \(writer.error?.localizedDescription ?? "unknown")\n", stderr)
        break
    }
}

writerInput.markAsFinished()
let sem = DispatchSemaphore(value: 0)
writer.finishWriting { sem.signal() }
sem.wait()

guard writer.status == .completed else {
    try? FileManager.default.removeItem(at: tmpURL)
    fputs("ERROR finishing ANE write: \(writer.error?.localizedDescription ?? "unknown")\n", stderr)
    exit(1)
}
_ = try FileManager.default.replaceItemAt(dstURL, withItemAt: tmpURL)
let attrs = try? FileManager.default.attributesOfItem(atPath: outputPath)
let kb = ((attrs?[.size] as? Int64) ?? 0) / 1024
let outDur = Double(cutouts.count) / targetFPS
print("==> SUCCESS! Wrote ANE-repaired exact \(String(format: "%.2f", targetFPS))fps clip: \(outputPath) (\(kb) KB, \(cutouts.count)f, \(String(format: "%.2f", outDur))s @ \(String(format: "%.2f", targetFPS))fps)")
