import Foundation
import AVFoundation
import Vision
import CoreImage
import VideoToolbox
import AppKit

// Usage:
// 1) Encode white-matte video -> zero-judder HEVC-with-Alpha .mov (+ auto Root-Motion metadata):
//    swift video_to_alpha.swift <inputVideo> <outputMov> [startSec] [durationSec] [fps] [--pingpong] [--exact-canvas] [--speed=1.0] [--root-motion] [--loop-motion]
//
// 2) Losslessly compute & embed Root-Motion metadata into an existing transparent .mov (zero re-encoding):
//    swift video_to_alpha.swift --annotate-motion <clip.mov> [--loop-motion]
//
// 3) Constant-cadence arc-length retiming (eliminates AI ease-in/ease-out mid-air slow-motion & duplicate seam frames!)
//    and fresh Root-Motion embedding on an existing transparent .mov:
//    swift video_to_alpha.swift --retime-motion <clip.mov> --mode=loop|ramp-up|ramp-down
//
// Zero-judder design:
// - Uses sequential AVAssetReader frame decoding (no timestamp-seek rounding drift!).
// - Never drops frames unevenly (no 1-2-1-2 pulldown stutter on legs!):
//   picks the smallest integer frameStride (1 for speed <= 2.5x, 2 for <= 5.0x)
//   and encodes exact uniform timestamps at `effectiveFPS = (srcFPS * speed) / frameStride` (<= 60fps).
//
// First-principles Root-Motion design:
// - Measures exact horizontal ground-contact backward displacement of each planted paw blob in the
//   thin floor-contact strip (`floorY - 10 .. floorY + 2`), immune to front/hind paw aliasing.
// - Stationary grounded paws strictly output `0.0` (eliminates braking ice-skating!).
// - Airborne gallop suspension phases bridge ballistically via Newton's 1st law.
// - Stores a compact 32-bin dimensionless curve (`canvasHeight / sec`) directly inside QuickTime
//   metadata (`quickTimeMetadataDescription`: `{"rm":[...]}`) — single source of truth inside `.mov`.

let args = CommandLine.arguments
guard args.count >= 3 else {
    fputs("Usage:\n", stderr)
    fputs("  swift video_to_alpha.swift <inputVideo> <outputMov> [startSec] [durationSec] [fps] [--pingpong] [--exact-canvas] [--speed=1.0] [--root-motion] [--loop-motion]\n", stderr)
    fputs("  swift video_to_alpha.swift --annotate-motion <clip.mov> [--loop-motion]\n", stderr)
    fputs("  swift video_to_alpha.swift --retime-motion <clip.mov> --mode=loop|ramp-up|ramp-down\n", stderr)
    exit(1)
}

let cs = CGColorSpaceCreateDeviceRGB()

// MARK: - First-Principles Per-Paw-Blob Root-Motion Extractor

struct DownscaledFrame {
    let t: Double
    let rgba: [UInt8]
    let maxY: Int
}

func downscaleToRGBA(_ cg: CGImage, sw: Int, sh: Int) -> DownscaledFrame {
    var rgba = [UInt8](repeating: 0, count: sw * sh * 4)
    if let ctx = CGContext(
        data: &rgba, width: sw, height: sh,
        bitsPerComponent: 8, bytesPerRow: sw * 4,
        space: cs,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) {
        ctx.interpolationQuality = .medium
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: sw, height: sh))
    }
    var maxY = 0
    for y in stride(from: sh - 1, through: 0, by: -1) {
        let row = y * sw
        var found = false
        for x in 0..<sw {
            if rgba[(row + x) * 4 + 3] > 70 {
                maxY = y
                found = true
                break
            }
        }
        if found { break }
    }
    return DownscaledFrame(t: 0, rgba: rgba, maxY: maxY)
}

func computeRootMotionCurve(
    frames: [DownscaledFrame],
    duration: Double,
    sw: Int,
    sh: Int,
    looping: Bool,
    binCount: Int = 32
) -> [Double] {
    guard frames.count >= 2, duration > 0.05 else { return [] }

    let sortedMaxY = frames.map { $0.maxY }.sorted()
    let floorY = sortedMaxY[Int(Double(sortedMaxY.count - 1) * 0.90)]
    // Thin ground-contact band (~4.5% of height) so only truly planted paws register, while airborne toes do not drag velocity down
    let bandTop = max(0, floorY - 10)
    let bandBot = min(sh - 1, floorY + 2)

    func pawBlobs(in rgba: [UInt8]) -> [(x0: Int, x1: Int, pixels: Int)] {
        var colCount = [Int](repeating: 0, count: sw)
        for y in bandTop...bandBot {
            let row = y * sw
            for x in 0..<sw {
                if rgba[(row + x) * 4 + 3] > 75 { colCount[x] += 1 }
            }
        }
        var blobs: [(Int, Int, Int)] = []
        var x = 0
        while x < sw {
            if colCount[x] > 0 {
                let start = x
                var pix = 0
                while x < sw && colCount[x] > 0 {
                    pix += colCount[x]
                    x += 1
                }
                let end = x - 1
                if pix >= 14 && (end - start + 1) >= 4 {
                    blobs.append((start, end, pix))
                }
            } else {
                x += 1
            }
        }
        return blobs
    }

    func trackBlob(f0: [UInt8], f1: [UInt8], x0: Int, x1: Int, maxShift: Int) -> (shift: Double, err: Double)? {
        let pad = 3
        let bx0 = max(0, x0 - pad)
        let bx1 = min(sw - 1, x1 + pad)
        let negMax = max(3, maxShift / 2)
        var bestS = 0
        var bestErr = Double.greatestFiniteMagnitude
        var errMap = [Int: Double]()

        for s in (-negMax)...maxShift {
            var err = 0.0
            var cnt = 0.0
            for y in bandTop...bandBot {
                let row = y * sw
                for x in bx0...bx1 {
                    let x1Pos = x - s
                    if x1Pos < 0 || x1Pos >= sw { continue }
                    let i0 = (row + x) * 4
                    let i1 = (row + x1Pos) * 4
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
            errMap[s] = e
            if e < bestErr { bestErr = e; bestS = s }
        }
        guard bestErr < 165 else { return nil }
        var subS = Double(bestS)
        if let eL = errMap[bestS - 1], let eC = errMap[bestS], let eR = errMap[bestS + 1] {
            let denom = eL - 2 * eC + eR
            if denom > 1e-6 {
                subS += max(-0.5, min(0.5, 0.5 * (eL - eR) / denom))
            }
        }
        return (subS, bestErr)
    }

    let step = max(1, Int(round(0.038 * Double(frames.count) / max(0.1, duration))))
    struct Sample { let t: Double; let vNorm: Double; let grounded: Bool }
    var samples: [Sample] = []

    var i = 0
    while i + step < frames.count {
        let f0 = frames[i]
        let f1 = frames[i + step]
        let dt = f1.t - f0.t
        i += step
        guard dt > 0.005 else { continue }
        let tm = (f0.t + f1.t) * 0.5

        let blobs = pawBlobs(in: f0.rgba)
        if blobs.isEmpty {
            samples.append(Sample(t: tm, vNorm: 0, grounded: false))
            continue
        }

        // Physical bound <= 1.85 canvasHeights/sec (~323 pt/s @175pt) prevents cross-paw aliasing
        let maxShift = max(4, min(22, Int(ceil(1.85 * Double(sh) * dt))))
        var tracked: [(shift: Double, err: Double)] = []
        for b in blobs {
            if b.x1 - b.x0 > 54 {
                let mid = (b.x0 + b.x1) / 2
                if let r1 = trackBlob(f0: f0.rgba, f1: f1.rgba, x0: b.x0, x1: mid, maxShift: maxShift) { tracked.append(r1) }
                if let r2 = trackBlob(f0: f0.rgba, f1: f1.rgba, x0: mid, x1: b.x1, maxShift: maxShift) { tracked.append(r2) }
            } else {
                if let r = trackBlob(f0: f0.rgba, f1: f1.rgba, x0: b.x0, x1: b.x1, maxShift: maxShift) { tracked.append(r) }
            }
        }

        if tracked.isEmpty {
            samples.append(Sample(t: tm, vNorm: 0, grounded: false))
            continue
        }

        let nonSwinging = tracked.filter { $0.shift >= -0.35 }
        if nonSwinging.isEmpty {
            samples.append(Sample(t: tm, vNorm: 0, grounded: false))
            continue
        }
        let bestErr = nonSwinging.map { $0.err }.min()!
        let good = nonSwinging.filter { $0.err <= bestErr * 1.45 }
        let shifts = good.map { max(0.0, $0.shift) }.sorted()
        let chosenShift = shifts[shifts.count / 2]
        let vNorm = chosenShift < 0.25 ? 0.0 : chosenShift / (Double(sh) * dt)
        samples.append(Sample(t: tm, vNorm: vNorm, grounded: true))
    }

    guard !samples.isEmpty else { return [] }

    // Bridge airborne gaps ballistically (Newton's 1st law: smooth interpolation across suspension phases)
    var bridged = samples.map { $0.vNorm }
    let n = samples.count
    let anyGrounded = samples.contains { $0.grounded }
    if anyGrounded {
        for idx in 0..<n where !samples[idx].grounded {
            // Find nearest grounded sample backward and forward (wrapping circularly if looping)
            var leftIdx: Int? = nil
            var leftDist = 0
            for d in 1...n {
                let c = idx - d
                if c >= 0 {
                    if samples[c].grounded { leftIdx = c; leftDist = d; break }
                } else if looping {
                    let w = (c % n + n) % n
                    if samples[w].grounded { leftIdx = w; leftDist = d; break }
                } else {
                    break
                }
            }
            var rightIdx: Int? = nil
            var rightDist = 0
            for d in 1...n {
                let c = idx + d
                if c < n {
                    if samples[c].grounded { rightIdx = c; rightDist = d; break }
                } else if looping {
                    let w = c % n
                    if samples[w].grounded { rightIdx = w; rightDist = d; break }
                } else {
                    break
                }
            }
            if let li = leftIdx, let ri = rightIdx {
                let frac = Double(leftDist) / Double(leftDist + rightDist)
                bridged[idx] = samples[li].vNorm + (samples[ri].vNorm - samples[li].vNorm) * frac
            } else if let li = leftIdx {
                bridged[idx] = samples[li].vNorm
            } else if let ri = rightIdx {
                bridged[idx] = samples[ri].vNorm
            }
        }
    }

    // 3-tap median filter (kills isolated single-frame spikes without blurring crisp stops)
    var med = bridged
    if n >= 3 {
        for j in 0..<n {
            if !looping && (j == 0 || j == n - 1) { continue }
            let a = bridged[(j - 1 + n) % n]
            let b = bridged[j]
            let c = bridged[(j + 1) % n]
            med[j] = [a, b, c].sorted()[1]
        }
    }

    // Resample to uniform bins across [0, duration]
    var bins = [Double](repeating: 0, count: binCount)
    for b in 0..<binCount {
        let t0 = duration * Double(b) / Double(binCount)
        let t1 = duration * Double(b + 1) / Double(binCount)
        var sum = 0.0, cnt = 0.0
        for j in 0..<n where samples[j].t >= t0 && samples[j].t < t1 {
            sum += med[j]
            cnt += 1
        }
        if cnt > 0 {
            bins[b] = sum / cnt
        } else {
            // Fallback to nearest sample center
            let tc = (t0 + t1) * 0.5
            let nearest = (0..<n).min(by: { abs(samples[$0].t - tc) < abs(samples[$1].t - tc) }) ?? 0
            bins[b] = med[nearest]
        }
    }

    // Gentle 3-tap smoothing preserving crisp zero stops
    var out = bins
    if binCount >= 3 {
        for b in 0..<binCount {
            if !looping && (b == 0 || b == binCount - 1) { continue }
            if bins[b] < 0.025 {
                out[b] = 0.0
            } else {
                let prev = bins[(b - 1 + binCount) % binCount]
                let next = bins[(b + 1) % binCount]
                out[b] = 0.20 * prev + 0.60 * bins[b] + 0.20 * next
            }
        }
    }
    return out.map { (round($0 * 1000.0) / 1000.0) }
}

func makeRootMotionMetadataItem(curve: [Double]) -> AVMetadataItem? {
    guard !curve.isEmpty else { return nil }
    let joined = curve.map { String(format: "%.3f", $0) }.joined(separator: ",")
    let json = "{\"rm\":[\(joined)]}"
    let item = AVMutableMetadataItem()
    item.identifier = .quickTimeMetadataDescription
    item.dataType = kCMMetadataBaseDataType_UTF8 as String
    item.value = json as NSString
    return item
}

func printMotionSummary(name: String, dur: Double, curve: [Double]) {
    guard !curve.isEmpty else { return }
    let avgPt = (curve.reduce(0, +) / Double(curve.count)) * 175.0
    let maxPt = (curve.max() ?? 0) * 175.0
    let preview = stride(from: 0, to: curve.count, by: max(1, curve.count / 8)).map { i in
        String(format: "%.2fs:%.0f", dur * (Double(i) + 0.5) / Double(curve.count), curve[i] * 175.0)
    }.joined(separator: " | ")
    print("==> Root-Motion [\(name)]: \(curve.count) bins, avg=\(String(format: "%.0f", avgPt)) pt/s, max=\(String(format: "%.0f", maxPt)) pt/s @175pt")
    print("    \(preview)")
}

// MARK: - Mode 2: Lossless Annotate Existing Transparent MOV

if args[1] == "--annotate-motion" {
    let clipPath = args[2]
    let clipURL = URL(fileURLWithPath: clipPath)
    let stem = clipURL.deletingPathExtension().lastPathComponent.lowercased()
    let looping = args.contains("--loop-motion") || (!stem.contains("_to_") && (stem == "walk" || stem == "run"))

    let asset = AVURLAsset(url: clipURL)
    let dur = CMTimeGetSeconds(asset.duration)
    guard dur > 0.05, let track = asset.tracks(withMediaType: .video).first else {
        fputs("ERROR: Invalid clip at \(clipPath)\n", stderr)
        exit(1)
    }

    let sw = 384, sh = 256
    let decodeReader = try AVAssetReader(asset: asset)
    let decodeOut = AVAssetReaderTrackOutput(track: track, outputSettings: [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
    ])
    decodeReader.add(decodeOut)
    decodeReader.startReading()

    var dsFrames: [DownscaledFrame] = []
    while let sb = decodeOut.copyNextSampleBuffer() {
        let t = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sb))
        guard let pb = CMSampleBufferGetImageBuffer(sb) else { continue }
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb), bpr = CVPixelBufferGetBytesPerRow(pb)
        let base = CVPixelBufferGetBaseAddress(pb)!
        let srcCtx = CGContext(
            data: base, width: w, height: h,
            bitsPerComponent: 8, bytesPerRow: bpr,
            space: cs,
            bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        )!
        let cg = srcCtx.makeImage()!
        CVPixelBufferUnlockBaseAddress(pb, .readOnly)
        let df = downscaleToRGBA(cg, sw: sw, sh: sh)
        dsFrames.append(DownscaledFrame(t: t, rgba: df.rgba, maxY: df.maxY))
    }

    let curve = computeRootMotionCurve(frames: dsFrames, duration: dur, sw: sw, sh: sh, looping: looping)
    guard let metaItem = makeRootMotionMetadataItem(curve: curve) else {
        fputs("ERROR: Failed to extract Root-Motion curve for \(clipPath)\n", stderr)
        exit(1)
    }
    printMotionSummary(name: clipURL.lastPathComponent, dur: dur, curve: curve)

    // Lossless passthrough remux (zero re-encoding, preserves exact HEVC-with-Alpha bitstream!)
    let tmpURL = clipURL.deletingLastPathComponent().appendingPathComponent(".\(clipURL.lastPathComponent).tmp.mov")
    try? FileManager.default.removeItem(at: tmpURL)

    let remuxReader = try AVAssetReader(asset: asset)
    let remuxOut = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
    remuxReader.add(remuxOut)

    let remuxWriter = try AVAssetWriter(outputURL: tmpURL, fileType: .mov)
    remuxWriter.metadata = [metaItem]
    let formatDesc = track.formatDescriptions.first.map { $0 as! CMFormatDescription }
    let remuxIn = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: formatDesc)
    remuxIn.expectsMediaDataInRealTime = false
    remuxWriter.add(remuxIn)

    remuxWriter.startWriting()
    remuxReader.startReading()
    remuxWriter.startSession(atSourceTime: .zero)

    while let sb = remuxOut.copyNextSampleBuffer() {
        while !remuxIn.isReadyForMoreMediaData {
            Thread.sleep(forTimeInterval: 0.002)
        }
        remuxIn.append(sb)
    }
    remuxIn.markAsFinished()
    let sem = DispatchSemaphore(value: 0)
    remuxWriter.finishWriting { sem.signal() }
    sem.wait()

    guard remuxWriter.status == .completed else {
        try? FileManager.default.removeItem(at: tmpURL)
        fputs("ERROR remuxing \(clipPath): \(remuxWriter.error?.localizedDescription ?? "unknown")\n", stderr)
        exit(1)
    }
    _ = try FileManager.default.replaceItemAt(clipURL, withItemAt: tmpURL)
    print("==> SUCCESS! Embedded Root-Motion losslessly into \(clipPath)")
    exit(0)
}

// MARK: - Mode 3: Constant-Cadence Arc-Length Retiming + Fresh Root-Motion Embedding

if args[1] == "--retime-motion" {
    let clipPath = args[2]
    let clipURL = URL(fileURLWithPath: clipPath)
    let modeArg = args.first(where: { $0.hasPrefix("--mode=") })?.replacingOccurrences(of: "--mode=", with: "") ?? "loop"
    let looping = (modeArg == "loop")

    let asset = AVURLAsset(url: clipURL)
    let origDur = CMTimeGetSeconds(asset.duration)
    guard origDur > 0.1, let track = asset.tracks(withMediaType: .video).first else {
        fputs("ERROR: Invalid clip at \(clipPath)\n", stderr)
        exit(1)
    }

    let reader = try AVAssetReader(asset: asset)
    let out = AVAssetReaderTrackOutput(track: track, outputSettings: [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
    ])
    reader.add(out)
    reader.startReading()

    let outW = 768, outH = 512
    let sw = 384, sh = 256
    let cw = 192, ch = 128

    var fullFrames: [CGImage] = []
    var cadenceRGBA: [[UInt8]] = []
    var motionFrames: [DownscaledFrame] = []

    while let sb = out.copyNextSampleBuffer() {
        guard let pb = CMSampleBufferGetImageBuffer(sb) else { continue }
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb), bpr = CVPixelBufferGetBytesPerRow(pb)
        let base = CVPixelBufferGetBaseAddress(pb)!
        let srcCtx = CGContext(
            data: base, width: w, height: h,
            bitsPerComponent: 8, bytesPerRow: bpr,
            space: cs,
            bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        )!
        let cg = srcCtx.makeImage()!
        CVPixelBufferUnlockBaseAddress(pb, .readOnly)
        fullFrames.append(cg)

        let df = downscaleToRGBA(cg, sw: sw, sh: sh)
        motionFrames.append(df)

        var cBuf = [UInt8](repeating: 0, count: cw * ch * 4)
        if let cCtx = CGContext(
            data: &cBuf, width: cw, height: ch,
            bitsPerComponent: 8, bytesPerRow: cw * 4,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) {
            cCtx.interpolationQuality = .low
            cCtx.draw(cg, in: CGRect(x: 0, y: 0, width: cw, height: ch))
        }
        cadenceRGBA.append(cBuf)
    }

    guard fullFrames.count >= 12 else {
        fputs("ERROR: Too few frames in \(clipPath)\n", stderr)
        exit(1)
    }

    func computeFrameMAD(_ a: [UInt8], _ b: [UInt8]) -> Double {
        var sum = 0.0, cnt = 0.0
        for i in stride(from: 0, to: a.count, by: 4) {
            if a[i + 3] > 30 || b[i + 3] > 30 {
                sum += abs(Double(a[i]) - Double(b[i]))
                    + abs(Double(a[i + 1]) - Double(b[i + 1]))
                    + abs(Double(a[i + 2]) - Double(b[i + 2]))
                    + abs(Double(a[i + 3]) - Double(b[i + 3]))
                cnt += 4
            }
        }
        return cnt > 0 ? sum / cnt : 0
    }

    var mads: [Double] = []
    for i in 0..<(cadenceRGBA.count - 1) {
        mads.append(computeFrameMAD(cadenceRGBA[i], cadenceRGBA[i + 1]))
    }

    // Reference cruise cadence (p75 of middle 80% frames so AI ease-in/out never biases reference)
    let trimN = max(0, mads.count / 10)
    let coreMads = Array(mads[trimN..<(mads.count - trimN)]).sorted()
    let mCruise = max(1.0, coreMads[Int(Double(coreMads.count - 1) * 0.75)])
    let baseDt = origDur / Double(fullFrames.count)

    // In loop mode, drop exact duplicate static seam frames (e.g. MAD < 0.14x cruise) so loop wrap has ZERO micro-hitch!
    var droppedHead = 0, droppedTail = 0
    if looping {
        while fullFrames.count > 24 && mads.first! < 0.14 * mCruise && droppedHead < 4 {
            fullFrames.removeFirst()
            motionFrames.removeFirst()
            mads.removeFirst()
            droppedHead += 1
        }
        while fullFrames.count > 24 && mads.last! < 0.14 * mCruise && droppedTail < 4 {
            fullFrames.removeLast()
            motionFrames.removeLast()
            mads.removeLast()
            droppedTail += 1
        }
    }

    // Smooth per-frame MAD with triangular kernel (radius=5) so we flatten Flow's ease-in/ease-out
    // while preserving the natural micro-rhythm of individual paw beats!
    let kCount = mads.count
    var smoothMad = [Double](repeating: 0, count: kCount)
    let radius = 5
    for i in 0..<kCount {
        var wSum = 0.0, vSum = 0.0
        for d in (-radius)...radius {
            let w = Double(radius + 1 - abs(d))
            let j: Int
            if looping {
                j = ((i + d) % kCount + kCount) % kCount
            } else {
                j = min(kCount - 1, max(0, i + d))
            }
            vSum += mads[j] * w
            wSum += w
        }
        smoothMad[i] = vSum / wSum
    }

    func smoothstep(_ x: Double) -> Double {
        let t = min(1.0, max(0.0, x))
        return t * t * (3.0 - 2.0 * t)
    }

    // Arc-length reparameterization: dt[i] proportional to actual visual progress / target cadence!
    let minFrameDt = 1.0 / 120.0
    var frameDts = [Double](repeating: baseDt, count: fullFrames.count)
    for i in 0..<kCount {
        let u = Double(i) / Double(max(1, kCount - 1))
        let target: Double
        let minScale: Double
        let maxScale: Double
        switch modeArg {
        case "ramp-up":
            // Brisk walk cadence at start -> full 1.0x gallop from u=0.40 all the way through the airborne exit!
            let env = u < 0.40 ? (0.52 + 0.48 * smoothstep(u / 0.40)) : 1.00
            target = mCruise * env
            minScale = 0.28
            maxScale = 1.10
        case "ramp-down":
            // Full gallop entry -> smooth continuous braking into brisk walk (eliminates tail stall!)
            let env = 1.35 - 0.80 * smoothstep(u)
            target = mCruise * env
            minScale = 0.24
            maxScale = 1.15
        default:
            // Constant-cadence loop (eliminates mid-air slow-motion hang at start/end!)
            target = mCruise
            minScale = 0.36
            maxScale = 1.12
        }
        let ratio = min(maxScale, max(minScale, smoothMad[i] / max(0.5, target)))
        frameDts[i] = max(minFrameDt, baseDt * ratio)
    }
    frameDts[fullFrames.count - 1] = frameDts[max(0, fullFrames.count - 2)]

    // Build exact retimed presentation timestamps (timescale = 12000)
    let timescale: Int32 = 12000
    var ptsValues = [Int64](repeating: 0, count: fullFrames.count)
    var ptsSecs = [Double](repeating: 0, count: fullFrames.count)
    var accSec = 0.0
    for i in 0..<fullFrames.count {
        let rawVal = Int64(round(accSec * Double(timescale)))
        let val = i == 0 ? 0 : max(ptsValues[i - 1] + 80, rawVal)
        ptsValues[i] = val
        ptsSecs[i] = Double(val) / Double(timescale)
        accSec += frameDts[i]
    }
    let newDur = accSec

    // Compute fresh Root-Motion curve synchronized to the EXACT retimed timestamps!
    let retimedMotionFrames = zip(motionFrames, ptsSecs).map { DownscaledFrame(t: $1, rgba: $0.rgba, maxY: $0.maxY) }
    let curve = computeRootMotionCurve(frames: retimedMotionFrames, duration: newDur, sw: sw, sh: sh, looping: looping)
    print("==> Retiming [\(clipURL.lastPathComponent)] mode=\(modeArg): \(fullFrames.count)f (dropped head=\(droppedHead), tail=\(droppedTail)), dur \(String(format: "%.2f", origDur))s -> \(String(format: "%.2f", newDur))s")
    printMotionSummary(name: clipURL.lastPathComponent, dur: newDur, curve: curve)

    let tmpURL = clipURL.deletingLastPathComponent().appendingPathComponent(".\(clipURL.lastPathComponent).retime.mov")
    try? FileManager.default.removeItem(at: tmpURL)

    let writer = try AVAssetWriter(outputURL: tmpURL, fileType: .mov)
    if let metaItem = makeRootMotionMetadataItem(curve: curve) {
        writer.metadata = [metaItem]
    }
    let videoSettings: [String: Any] = [
        AVVideoCodecKey: AVVideoCodecType.hevcWithAlpha,
        AVVideoWidthKey: outW,
        AVVideoHeightKey: outH,
        AVVideoCompressionPropertiesKey: [
            AVVideoAverageBitRateKey: 3_500_000,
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

    for (idx, cg) in fullFrames.enumerated() {
        while !writerInput.isReadyForMoreMediaData {
            Thread.sleep(forTimeInterval: 0.003)
        }
        var pbOpt: CVPixelBuffer?
        guard let pool = adaptor.pixelBufferPool else { break }
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pbOpt)
        guard let pb = pbOpt else { continue }
        CVPixelBufferLockBaseAddress(pb, [])
        if let base = CVPixelBufferGetBaseAddress(pb),
           let ctx = CGContext(
                data: base, width: outW, height: outH,
                bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(pb),
                space: cs,
                bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
           ) {
            ctx.clear(CGRect(x: 0, y: 0, width: outW, height: outH))
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: outW, height: outH))
        }
        CVPixelBufferUnlockBaseAddress(pb, [])
        let pts = CMTime(value: ptsValues[idx], timescale: timescale)
        if !adaptor.append(pb, withPresentationTime: pts) {
            fputs("ERROR appending retimed frame \(idx): \(writer.error?.localizedDescription ?? "unknown")\n", stderr)
            break
        }
    }
    writerInput.markAsFinished()
    let sem = DispatchSemaphore(value: 0)
    writer.finishWriting { sem.signal() }
    sem.wait()

    guard writer.status == .completed else {
        try? FileManager.default.removeItem(at: tmpURL)
        fputs("ERROR writing retimed clip: \(writer.error?.localizedDescription ?? "unknown")\n", stderr)
        exit(1)
    }
    _ = try FileManager.default.replaceItemAt(clipURL, withItemAt: tmpURL)
    let attrs = try? FileManager.default.attributesOfItem(atPath: clipPath)
    let kb = ((attrs?[.size] as? Int64) ?? 0) / 1024
    print("==> SUCCESS! Retimed \(clipPath) (\(kb) KB, \(fullFrames.count) frames, \(String(format: "%.2f", newDur))s)")
    exit(0)
}

// MARK: - Mode 1: Encode Raw Video -> HEVC-with-Alpha MOV (+ Auto Root-Motion)

let inputPath = args[1]
let outputPath = args[2]
let positional = args.dropFirst(3).filter { !$0.hasPrefix("--") }
let startSec = positional.count > 0 ? (Double(positional[0]) ?? 0.0) : 0.0
let requestedDur = positional.count > 1 ? (Double(positional[1]) ?? 0.0) : 0.0
let baseFPSArg = positional.count > 2 ? (Double(positional[2]) ?? 24.0) : 24.0
let pingPong = args.contains("--pingpong")
let exactCanvas = args.contains("--exact-canvas")
let speedArg = args.first(where: { $0.hasPrefix("--speed=") })
let speedFactor = max(0.25, min(8.0, speedArg.flatMap { Double($0.replacingOccurrences(of: "--speed=", with: "")) } ?? 1.0))
let fillHeightArg = args.first(where: { $0.hasPrefix("--fill-height=") })
let fillHeightRatio = max(0.50, min(0.96, fillHeightArg.flatMap { Double($0.replacingOccurrences(of: "--fill-height=", with: "")) } ?? 0.84))

let outStem = URL(fileURLWithPath: outputPath).deletingPathExtension().lastPathComponent.lowercased()
let computeRootMotion = args.contains("--root-motion") || outStem.contains("walk") || outStem.contains("run")
let loopMotion = args.contains("--loop-motion") || (!outStem.contains("_to_") && (outStem == "walk" || outStem == "run"))

let outW = 768
let outH = 512

let srcURL = URL(fileURLWithPath: inputPath)
let dstURL = URL(fileURLWithPath: outputPath)
try? FileManager.default.createDirectory(at: dstURL.deletingLastPathComponent(), withIntermediateDirectories: true)
try? FileManager.default.removeItem(at: dstURL)

let asset = AVURLAsset(url: srcURL)
let totalDur = CMTimeGetSeconds(asset.duration)
guard totalDur > 0.1, let videoTrack = asset.tracks(withMediaType: .video).first else {
    fputs("ERROR: Invalid or empty video at \(inputPath)\n", stderr)
    exit(1)
}

let srcFPS = videoTrack.nominalFrameRate > 1.0 ? Double(videoTrack.nominalFrameRate) : baseFPSArg
let clipStart = max(0, min(startSec, totalDur - 0.1))
let clipDur = requestedDur > 0 ? min(requestedDur, totalDur - clipStart) : min(10.0, totalDur - clipStart)
let clipEnd = min(totalDur, clipStart + clipDur)

// Choose smallest integer stride so output FPS stays <= 60fps — ZERO uneven 1-2-1-2 frame dropping!
let frameStride = max(1, Int(ceil((srcFPS * speedFactor) / 60.0)))
let effectiveFPS = (srcFPS * speedFactor) / Double(frameStride)

print("==> Input: \(inputPath) (total \(String(format: "%.2f", totalDur))s @ \(String(format: "%.2f", srcFPS))fps)")
print("==> Zero-judder decode: window \(String(format: "%.2f", clipStart))s..\(String(format: "%.2f", clipEnd))s, speed=\(String(format: "%.2f", speedFactor))x, stride=\(frameStride), outFPS=\(String(format: "%.2f", effectiveFPS))")

let ciCtx = CIContext(options: [.useSoftwareRenderer: false])

func cleanSoftShadow(_ cg: CGImage) -> (CGImage, CGRect)? {
    let w = cg.width, h = cg.height
    var rgba = [UInt8](repeating: 0, count: w * h * 4)
    guard let ctx = CGContext(
        data: &rgba, width: w, height: h,
        bitsPerComponent: 8, bytesPerRow: w * 4,
        space: cs,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else { return nil }
    ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))

    var minX = w, minY = h, maxX = -1, maxY = -1
    for y in 0..<h {
        for x in 0..<w {
            let idx = (y * w + x) * 4
            let a = Int(rgba[idx + 3])
            if a < 18 {
                rgba[idx] = 0; rgba[idx + 1] = 0; rgba[idx + 2] = 0; rgba[idx + 3] = 0
                continue
            }
            if a < 175 {
                let r = Int(rgba[idx]) * 255 / max(1, a)
                let g = Int(rgba[idx + 1]) * 255 / max(1, a)
                let b = Int(rgba[idx + 2]) * 255 / max(1, a)
                let spread = max(r, max(g, b)) - min(r, min(g, b))
                if r > 224 && g > 224 && b > 224 && spread < 15 {
                    rgba[idx] = 0; rgba[idx + 1] = 0; rgba[idx + 2] = 0; rgba[idx + 3] = 0
                    continue
                }
            }
            if rgba[idx + 3] > 32 {
                if x < minX { minX = x }
                if x > maxX { maxX = x }
                if y < minY { minY = y }
                if y > maxY { maxY = y }
            }
        }
    }
    guard maxX >= minX, maxY >= minY, let cleaned = ctx.makeImage() else { return nil }
    return (cleaned, CGRect(x: minX, y: minY, width: maxX - minX + 1, height: maxY - minY + 1))
}

func extractAlphaFrame(from ciInput: CIImage) -> (CGImage, CGRect)? {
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
        guard let outCG = ciCtx.createCGImage(blended, from: ciInput.extent) else { return nil }
        return cleanSoftShadow(outCG)
    } catch {
        return nil
    }
}

let reader = try AVAssetReader(asset: asset)
let readerOutput = AVAssetReaderTrackOutput(
    track: videoTrack,
    outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
)
readerOutput.alwaysCopiesSampleData = false
reader.add(readerOutput)
reader.startReading()

let prefTransform = videoTrack.preferredTransform

var rawFrames: [(cg: CGImage, bbox: CGRect)] = []
var unionBox = CGRect.null
var inWindowIdx = 0
var lastSkippedCI: CIImage?
var lastKeptInWindowIdx = -1

while let sb = readerOutput.copyNextSampleBuffer() {
    let pts = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sb))
    if pts < clipStart - 0.002 { continue }
    if pts > clipEnd + 0.002 { break }

    guard let pb = CMSampleBufferGetImageBuffer(sb) else { continue }
    let baseCI = CIImage(cvPixelBuffer: pb)
    let orientedCI: CIImage
    if prefTransform.isIdentity {
        orientedCI = baseCI
    } else {
        let transformed = baseCI.transformed(by: prefTransform)
        orientedCI = transformed.transformed(by: CGAffineTransform(translationX: -transformed.extent.origin.x, y: -transformed.extent.origin.y))
    }

    if inWindowIdx % frameStride == 0 {
        if let (cutout, bbox) = extractAlphaFrame(from: orientedCI) {
            rawFrames.append((cutout, bbox))
            unionBox = unionBox.isNull ? bbox : unionBox.union(bbox)
            lastKeptInWindowIdx = inWindowIdx
            lastSkippedCI = nil
        }
        if rawFrames.count % 24 == 0 {
            print("  Vision cutout progress: \(rawFrames.count) kept frames (t=\(String(format: "%.2f", pts))s)")
        }
    } else {
        lastSkippedCI = orientedCI
    }
    inWindowIdx += 1
}

if frameStride > 1, let tailCI = lastSkippedCI, lastKeptInWindowIdx < inWindowIdx - 1 {
    if let (cutout, bbox) = extractAlphaFrame(from: tailCI) {
        rawFrames.append((cutout, bbox))
        unionBox = unionBox.isNull ? bbox : unionBox.union(bbox)
    }
}

guard !rawFrames.isEmpty, !unionBox.isNull else {
    fputs("ERROR: No foreground subject detected in video.\n", stderr)
    exit(1)
}

let srcW = CGFloat(rawFrames[0].cg.width)
let srcH = CGFloat(rawFrames[0].cg.height)
let cropBox: CGRect
let drawRect: CGRect

if exactCanvas {
    let targetH = srcH * 0.86
    let targetW = targetH * 1.5
    cropBox = CGRect(
        x: (srcW - targetW) * 0.5,
        y: (srcH - targetH) * 0.5,
        width: targetW,
        height: targetH
    ).integral
    drawRect = CGRect(x: 0, y: 0, width: CGFloat(outW), height: CGFloat(outH))
} else {
    let pad: CGFloat = 8
    cropBox = CGRect(
        x: max(0, unionBox.minX - pad),
        y: max(0, unionBox.minY - pad),
        width: min(srcW - max(0, unionBox.minX - pad), unionBox.width + pad * 2),
        height: min(srcH - max(0, unionBox.minY - pad), unionBox.height + pad * 2)
    ).integral
    let maxTargetW = CGFloat(outW) * 0.92
    let maxTargetH = CGFloat(outH) * CGFloat(fillHeightRatio)
    let scale = min(maxTargetW / cropBox.width, maxTargetH / cropBox.height)
    let drawW = cropBox.width * scale
    let drawH = cropBox.height * scale
    let bottomPad = fillHeightRatio > 0.88 ? (CGFloat(outH) - drawH) * 0.5 : CGFloat(outH) * 0.02
    drawRect = CGRect(
        x: (CGFloat(outW) - drawW) * 0.5,
        y: bottomPad,
        width: drawW,
        height: drawH
    )
}

var sequence: [CGImage] = rawFrames.map { $0.cg }
if pingPong && sequence.count > 2 {
    sequence.append(contentsOf: sequence.dropFirst().dropLast().reversed())
}

// High-resolution timescale (12000) so fractional speeds have EXACT uniform frame durations!
let timescale: Int32 = 12000
let frameStep = Int64(round(Double(timescale) / effectiveFPS))
let outDur = Double(sequence.count) * Double(frameStep) / Double(timescale)

// Pre-compute Root-Motion curve directly on the final cropped 768x512 canvas frames so metadata embeds in a single pass!
var metadataItems: [AVMetadataItem] = []
if computeRootMotion {
    let sw = 384, sh = 256
    var dsFrames: [DownscaledFrame] = []
    dsFrames.reserveCapacity(sequence.count)
    let scaleX = CGFloat(sw) / CGFloat(outW)
    let scaleY = CGFloat(sh) / CGFloat(outH)
    let scaledDrawRect = CGRect(
        x: drawRect.minX * scaleX,
        y: drawRect.minY * scaleY,
        width: drawRect.width * scaleX,
        height: drawRect.height * scaleY
    )
    for (idx, frameCG) in sequence.enumerated() {
        var rgba = [UInt8](repeating: 0, count: sw * sh * 4)
        if let ctx = CGContext(
            data: &rgba, width: sw, height: sh,
            bitsPerComponent: 8, bytesPerRow: sw * 4,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) {
            ctx.interpolationQuality = .medium
            if let cropped = frameCG.cropping(to: cropBox) {
                ctx.draw(cropped, in: scaledDrawRect)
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
        let t = Double(idx) * Double(frameStep) / Double(timescale)
        dsFrames.append(DownscaledFrame(t: t, rgba: rgba, maxY: maxY))
    }
    let curve = computeRootMotionCurve(frames: dsFrames, duration: outDur, sw: sw, sh: sh, looping: loopMotion)
    if let item = makeRootMotionMetadataItem(curve: curve) {
        metadataItems.append(item)
        printMotionSummary(name: dstURL.lastPathComponent, dur: outDur, curve: curve)
    }
}

print("==> Encoding \(sequence.count) transparent frames to HEVC-with-Alpha (\(outW)x\(outH) @ \(String(format: "%.2f", effectiveFPS))fps)...")

let writer = try AVAssetWriter(outputURL: dstURL, fileType: .mov)
if !metadataItems.isEmpty {
    writer.metadata = metadataItems
}
let videoSettings: [String: Any] = [
    AVVideoCodecKey: AVVideoCodecType.hevcWithAlpha,
    AVVideoWidthKey: outW,
    AVVideoHeightKey: outH,
    AVVideoCompressionPropertiesKey: [
        AVVideoAverageBitRateKey: 3_500_000,
        kVTCompressionPropertyKey_TargetQualityForAlpha: 0.90
    ]
]
let writerInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
writerInput.expectsMediaDataInRealTime = false

let pixelBufferAttrs: [String: Any] = [
    kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
    kCVPixelBufferWidthKey as String: outW,
    kCVPixelBufferHeightKey as String: outH,
    kCVPixelBufferCGImageCompatibilityKey as String: true,
    kCVPixelBufferCGBitmapContextCompatibilityKey as String: true
]
let adaptor = AVAssetWriterInputPixelBufferAdaptor(
    assetWriterInput: writerInput,
    sourcePixelBufferAttributes: pixelBufferAttrs
)

guard writer.canAdd(writerInput) else {
    fputs("ERROR: AVAssetWriter cannot add HEVC-with-Alpha input.\n", stderr)
    exit(1)
}
writer.add(writerInput)
writer.startWriting()
writer.startSession(atSourceTime: .zero)

for (idx, frameCG) in sequence.enumerated() {
    while !writerInput.isReadyForMoreMediaData {
        Thread.sleep(forTimeInterval: 0.005)
    }
    var pbOpt: CVPixelBuffer?
    guard let pool = adaptor.pixelBufferPool else { break }
    CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pbOpt)
    guard let pb = pbOpt else { continue }

    CVPixelBufferLockBaseAddress(pb, [])
    if let base = CVPixelBufferGetBaseAddress(pb),
       let ctx = CGContext(
            data: base,
            width: outW,
            height: outH,
            bitsPerComponent: 8,
            bytesPerRow: CVPixelBufferGetBytesPerRow(pb),
            space: cs,
            bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
       ) {
        ctx.clear(CGRect(x: 0, y: 0, width: outW, height: outH))
        ctx.interpolationQuality = .high
        if let cropped = frameCG.cropping(to: cropBox) {
            ctx.draw(cropped, in: drawRect)
        }
    }
    CVPixelBufferUnlockBaseAddress(pb, [])

    let pts = CMTime(value: Int64(idx) * frameStep, timescale: timescale)
    if !adaptor.append(pb, withPresentationTime: pts) {
        fputs("ERROR appending frame \(idx): \(writer.error?.localizedDescription ?? "unknown")\n", stderr)
        break
    }
}

writerInput.markAsFinished()
let sem = DispatchSemaphore(value: 0)
writer.finishWriting { sem.signal() }
sem.wait()

if writer.status == .completed {
    let attrs = try? FileManager.default.attributesOfItem(atPath: outputPath)
    let bytes = (attrs?[.size] as? Int64) ?? 0
    print("==> SUCCESS! Wrote HEVC-with-Alpha clip: \(outputPath) (\(bytes / 1024) KB, \(sequence.count) frames, \(String(format: "%.2f", outDur))s @ \(String(format: "%.1f", effectiveFPS))fps)")
} else {
    fputs("ERROR finishing write: \(writer.error?.localizedDescription ?? "unknown")\n", stderr)
    exit(1)
}
