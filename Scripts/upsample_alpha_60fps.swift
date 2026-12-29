#!/usr/bin/env swift
// Upsamples any existing HEVC-with-Alpha `.mov` (e.g. 24fps or 30fps) to exact uniform 60.00fps
// using Apple Neural Engine optical flow (`VTFrameRateConversionConfiguration`) on BOTH
// edge-dilated unpremultiplied RGB and the grayscale Alpha matte — preserving exact duration,
// exact canvas framing, exact first/last seam frames, and embedded QuickTime Root-Motion metadata!
//
// Usage:
//   upsample_alpha_60fps <input.mov> <output.mov> [--loop] [--fps=60]

import Foundation
import AVFoundation
import CoreImage
import VideoToolbox

guard #available(macOS 15.4, *) else {
    fputs("ERROR: Requires macOS 15.4+ for VTFrameRateConversionConfiguration.\n", stderr)
    exit(1)
}
guard VTFrameRateConversionConfiguration.isSupported else {
    fputs("ERROR: VTFrameRateConversionConfiguration not supported on this hardware.\n", stderr)
    exit(1)
}

let args = CommandLine.arguments
guard args.count >= 3 else {
    fputs("Usage: upsample_alpha_60fps <input.mov> <output.mov> [--loop] [--fps=60]\n", stderr)
    exit(1)
}

let inputPath = args[1]
let outputPath = args[2]
let looping = args.contains("--loop")
let targetFPS: Double = {
    if let a = args.first(where: { $0.hasPrefix("--fps=") }),
       let v = Double(a.replacingOccurrences(of: "--fps=", with: "")),
       v >= 24, v <= 120 { return v }
    return 60.0
}()

let srcURL = URL(fileURLWithPath: inputPath)
let dstURL = URL(fileURLWithPath: outputPath)
let cs = CGColorSpaceCreateDeviceRGB()
let ciCtx = CIContext(options: [.useSoftwareRenderer: false])

let asset = AVURLAsset(url: srcURL)
let origDur = CMTimeGetSeconds(asset.duration)
guard origDur > 0.05, let track = asset.tracks(withMediaType: .video).first else {
    fputs("ERROR: Invalid video \(inputPath)\n", stderr)
    exit(1)
}
let w = Int(track.naturalSize.width)
let h = Int(track.naturalSize.height)
let origFPS = Double(track.nominalFrameRate)

// 1. Decode all source frames as premultiplied 32BGRA byte arrays
let reader = try AVAssetReader(asset: asset)
let readerOut = AVAssetReaderTrackOutput(track: track, outputSettings: [
    kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
])
reader.add(readerOut)
reader.startReading()

var srcBGRA: [[UInt8]] = []
while let sb = readerOut.copyNextSampleBuffer(), let pb = CMSampleBufferGetImageBuffer(sb) {
    CVPixelBufferLockBaseAddress(pb, .readOnly)
    let bpr = CVPixelBufferGetBytesPerRow(pb)
    let base = CVPixelBufferGetBaseAddress(pb)!.assumingMemoryBound(to: UInt8.self)
    var buf = [UInt8](repeating: 0, count: w * h * 4)
    for y in 0..<h {
        let srcOff = y * bpr
        let dstOff = y * w * 4
        for x in 0..<(w * 4) { buf[dstOff + x] = base[srcOff + x] }
    }
    CVPixelBufferUnlockBaseAddress(pb, .readOnly)
    srcBGRA.append(buf)
}

let srcN = srcBGRA.count
guard srcN >= 4 else {
    fputs("ERROR: Too few frames (\(srcN)) in \(inputPath)\n", stderr)
    exit(1)
}

// Preserve QuickTime description metadata (e.g. embedded {"rm":[...]} Root-Motion curve)
var preservedMeta: [AVMetadataItem] = []
for m in asset.metadata {
    if m.identifier == .quickTimeMetadataDescription, let s = m.stringValue, !s.isEmpty {
        let item = AVMutableMetadataItem()
        item.identifier = .quickTimeMetadataDescription
        item.dataType = kCMMetadataBaseDataType_UTF8 as String
        item.value = s as NSString
        preservedMeta.append(item)
    }
}

// 2. Setup ANE VTFrameRateConversionConfiguration
guard let vtConfig = VTFrameRateConversionConfiguration(
    frameWidth: w,
    frameHeight: h,
    usePrecomputedFlow: false,
    qualityPrioritization: .quality,
    revision: .revision1
) else {
    fputs("ERROR: Could not create VTFrameRateConversionConfiguration (\(w)x\(h)).\n", stderr)
    exit(1)
}

let srcAttrs = vtConfig.sourcePixelBufferAttributes
let srcFmt: OSType = (srcAttrs[kCVPixelBufferPixelFormatTypeKey as String] as? OSType)
    ?? (srcAttrs[kCVPixelBufferPixelFormatTypeKey as String] as? [OSType])?.first
    ?? kCVPixelFormatType_32BGRA
let destAttrs = vtConfig.destinationPixelBufferAttributes
let destFmt: OSType = (destAttrs[kCVPixelBufferPixelFormatTypeKey as String] as? OSType)
    ?? (destAttrs[kCVPixelBufferPixelFormatTypeKey as String] as? [OSType])?.first
    ?? kCVPixelFormatType_32BGRA

func allocPB(fmt: OSType, attrs: [String: Any]) -> CVPixelBuffer {
    var pbOpt: CVPixelBuffer?
    let st = CVPixelBufferCreate(nil, w, h, fmt, attrs as CFDictionary, &pbOpt)
    guard st == kCVReturnSuccess, let pb = pbOpt else {
        fatalError("CVPixelBufferCreate failed: \(st)")
    }
    CVBufferSetAttachment(pb, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
    CVBufferSetAttachment(pb, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_sRGB, .shouldPropagate)
    CVBufferSetAttachment(pb, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
    return pb
}

func renderBGRAToANEBuffer(_ bgra: [UInt8]) -> CVPixelBuffer {
    let data = Data(bgra)
    let provider = CGDataProvider(data: data as CFData)!
    let cg = CGImage(
        width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
        space: cs,
        bitmapInfo: CGBitmapInfo(rawValue: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue),
        provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
    )!
    let ci = CIImage(cgImage: cg)
    let pb = allocPB(fmt: srcFmt, attrs: srcAttrs)
    ciCtx.render(ci, to: pb, bounds: CGRect(x: 0, y: 0, width: w, height: h), colorSpace: cs)
    return pb
}

func extractBGRAFromPB(_ pb: CVPixelBuffer) -> [UInt8] {
    let ci = CIImage(cvPixelBuffer: pb)
    var out = [UInt8](repeating: 0, count: w * h * 4)
    ciCtx.render(ci, toBitmap: &out, rowBytes: w * 4, bounds: CGRect(x: 0, y: 0, width: w, height: h), format: .BGRA8, colorSpace: cs)
    return out
}

// Edge-dilated unpremultiplied RGB + crisp grayscale Alpha matte from premultiplied BGRA
func splitRGBAndAlpha(_ premulBGRA: [UInt8]) -> (rgbPB: CVPixelBuffer, alphaPB: CVPixelBuffer) {
    let count = w * h
    var rgb = [UInt8](repeating: 128, count: count * 4)
    var valid = [Bool](repeating: false, count: count)
    var alpha = [UInt8](repeating: 0, count: count * 4)

    for idx in 0..<count {
        let p = idx * 4
        let a = Int(premulBGRA[p + 3])
        alpha[p]     = UInt8(a)
        alpha[p + 1] = UInt8(a)
        alpha[p + 2] = UInt8(a)
        alpha[p + 3] = 255
        if a >= 14 {
            let inv = 255.0 / Double(a)
            rgb[p]     = UInt8(min(255, Int(round(Double(premulBGRA[p]) * inv))))
            rgb[p + 1] = UInt8(min(255, Int(round(Double(premulBGRA[p + 1]) * inv))))
            rgb[p + 2] = UInt8(min(255, Int(round(Double(premulBGRA[p + 2]) * inv))))
            rgb[p + 3] = 255
            valid[idx] = true
        } else {
            rgb[p + 3] = 255
        }
    }

    // 10 iterations of 4-neighbor color bleeding into transparent margin -> zero halo bleed on optical flow!
    var curValid = valid
    var nextValid = valid
    var curRGB = rgb
    var nextRGB = rgb
    for _ in 0..<10 {
        var changed = false
        for y in 0..<h {
            let row = y * w
            for x in 0..<w {
                let idx = row + x
                if curValid[idx] { continue }
                var sb = 0, sg = 0, sr = 0, c = 0
                if x > 0 && curValid[idx - 1] {
                    let q = (idx - 1) * 4; sb += Int(curRGB[q]); sg += Int(curRGB[q+1]); sr += Int(curRGB[q+2]); c += 1
                }
                if x + 1 < w && curValid[idx + 1] {
                    let q = (idx + 1) * 4; sb += Int(curRGB[q]); sg += Int(curRGB[q+1]); sr += Int(curRGB[q+2]); c += 1
                }
                if y > 0 && curValid[idx - w] {
                    let q = (idx - w) * 4; sb += Int(curRGB[q]); sg += Int(curRGB[q+1]); sr += Int(curRGB[q+2]); c += 1
                }
                if y + 1 < h && curValid[idx + w] {
                    let q = (idx + w) * 4; sb += Int(curRGB[q]); sg += Int(curRGB[q+1]); sr += Int(curRGB[q+2]); c += 1
                }
                if c > 0 {
                    let p = idx * 4
                    nextRGB[p]     = UInt8(sb / c)
                    nextRGB[p + 1] = UInt8(sg / c)
                    nextRGB[p + 2] = UInt8(sr / c)
                    nextValid[idx] = true
                    changed = true
                }
            }
        }
        curRGB = nextRGB
        curValid = nextValid
        if !changed { break }
    }

    return (renderBGRAToANEBuffer(curRGB), renderBGRAToANEBuffer(alpha))
}

// 3. Build exact uniform 60.00fps schedule preserving exact duration & seam frames
let outCount = max(srcN, Int(round(origDur * targetFPS)))
struct OutPlan {
    let outIdx: Int
    let srcIdx: Int
    let phase: Float // 0 means bit-exact original frame
}
var plan: [OutPlan] = []
var phasesByBracket: [Int: [(outIdx: Int, phase: Float)]] = [:]

let span = looping ? Double(srcN) : Double(srcN - 1)
for n in 0..<outCount {
    let u = looping ? (Double(n) / Double(outCount)) : (Double(n) / Double(max(1, outCount - 1)))
    let pos = u * span
    let k = min(looping ? (srcN - 1) : (srcN - 2), Int(floor(pos)))
    let p = Float(min(1.0, max(0.0, pos - Double(k))))
    if p < 0.02 {
        plan.append(OutPlan(outIdx: n, srcIdx: k % srcN, phase: 0))
    } else if p > 0.98 {
        let nextK = looping ? ((k + 1) % srcN) : min(srcN - 1, k + 1)
        plan.append(OutPlan(outIdx: n, srcIdx: nextK, phase: 0))
    } else {
        plan.append(OutPlan(outIdx: n, srcIdx: k, phase: p))
        phasesByBracket[k, default: []].append((n, p))
    }
}

// Prepare split RGB & Alpha buffers only for source frames involved in interpolation brackets
var neededSrc = Set<Int>()
for k in phasesByBracket.keys {
    neededSrc.insert(k)
    neededSrc.insert(looping ? ((k + 1) % srcN) : (k + 1))
}
var rgbPBs: [Int: CVPixelBuffer] = [:]
var alphaPBs: [Int: CVPixelBuffer] = [:]
for idx in neededSrc.sorted() {
    let pair = splitRGBAndAlpha(srcBGRA[idx])
    rgbPBs[idx] = pair.rgbPB
    alphaPBs[idx] = pair.alphaPB
}

func runANE(processor: VTFrameProcessor, from pb0: CVPixelBuffer, to pb1: CVPixelBuffer, phases: [Float], seq: Int) -> [CVPixelBuffer] {
    var dstPBs: [CVPixelBuffer] = []
    var dstFrames: [VTFrameProcessorFrame] = []
    let t0 = CMTime(value: Int64(seq * 100), timescale: 2400)
    let t1 = CMTime(value: Int64((seq + 1) * 100), timescale: 2400)
    for p in phases {
        let pb = allocPB(fmt: destFmt, attrs: destAttrs)
        dstPBs.append(pb)
        let tp = CMTime(value: Int64(seq * 100) + Int64(round(Double(p) * 100.0)), timescale: 2400)
        dstFrames.append(VTFrameProcessorFrame(buffer: pb, presentationTimeStamp: tp)!)
    }
    let f0 = VTFrameProcessorFrame(buffer: pb0, presentationTimeStamp: t0)!
    let f1 = VTFrameProcessorFrame(buffer: pb1, presentationTimeStamp: t1)!
    guard let params = VTFrameRateConversionParameters(
        sourceFrame: f0, nextFrame: f1, opticalFlow: nil,
        interpolationPhase: phases, submissionMode: .random, destinationFrames: dstFrames
    ) else { return [] }
    let sem = DispatchSemaphore(value: 0)
    var ok = true
    processor.process(parameters: params) { _, err in
        if let err { fputs("  WARNING ANE failed: \(err)\n", stderr); ok = false }
        sem.signal()
    }
    sem.wait()
    return ok ? dstPBs : []
}

// 4. Synthesize interpolated frames with dual-channel ANE optical flow (RGB + Alpha)
var outBGRA = [[UInt8]](repeating: [], count: outCount)
for item in plan where item.phase == 0 {
    outBGRA[item.outIdx] = srcBGRA[item.srcIdx]
}

let rgbProc = VTFrameProcessor()
let alphaProc = VTFrameProcessor()
try rgbProc.startSession(configuration: vtConfig)
try alphaProc.startSession(configuration: vtConfig)

var synthCount = 0
for k in phasesByBracket.keys.sorted() {
    let reqs = phasesByBracket[k]!
    let phases = reqs.map { $0.phase }
    let nextK = looping ? ((k + 1) % srcN) : (k + 1)
    let rgbRes = runANE(processor: rgbProc, from: rgbPBs[k]!, to: rgbPBs[nextK]!, phases: phases, seq: k)
    let alpRes = runANE(processor: alphaProc, from: alphaPBs[k]!, to: alphaPBs[nextK]!, phases: phases, seq: k)
    if rgbRes.count == reqs.count && alpRes.count == reqs.count {
        for j in 0..<reqs.count {
            let rBuf = extractBGRAFromPB(rgbRes[j])
            let aBuf = extractBGRAFromPB(alpRes[j])
            var merged = [UInt8](repeating: 0, count: w * h * 4)
            for idx in 0..<(w * h) {
                let p = idx * 4
                // Average R,G,B of grayscale alpha for robustness against tiny YUV chroma jitter
                let aRaw = (Int(aBuf[p]) + Int(aBuf[p + 1]) + Int(aBuf[p + 2])) / 3
                if aRaw < 5 { continue }
                let a = aRaw > 250 ? 255 : aRaw
                let af = Double(a) / 255.0
                merged[p]     = UInt8(min(a, Int(round(Double(rBuf[p]) * af))))
                merged[p + 1] = UInt8(min(a, Int(round(Double(rBuf[p + 1]) * af))))
                merged[p + 2] = UInt8(min(a, Int(round(Double(rBuf[p + 2]) * af))))
                merged[p + 3] = UInt8(a)
            }
            outBGRA[reqs[j].outIdx] = merged
            synthCount += 1
        }
    } else {
        for req in reqs {
            outBGRA[req.outIdx] = req.phase < 0.5 ? srcBGRA[k] : srcBGRA[nextK]
        }
    }
}
rgbProc.endSession()
alphaProc.endSession()

// 5. Write exact uniform 60.00fps HEVC-with-Alpha MOV
let tmpURL = dstURL.deletingLastPathComponent().appendingPathComponent(".\(dstURL.lastPathComponent).up60.mov")
try? FileManager.default.removeItem(at: tmpURL)

let writer = try AVAssetWriter(outputURL: tmpURL, fileType: .mov)
if !preservedMeta.isEmpty { writer.metadata = preservedMeta }

let videoSettings: [String: Any] = [
    AVVideoCodecKey: AVVideoCodecType.hevcWithAlpha,
    AVVideoWidthKey: w,
    AVVideoHeightKey: h,
    AVVideoColorPropertiesKey: [
        AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
        AVVideoTransferFunctionKey: AVVideoTransferFunction_IEC_sRGB,
        AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2
    ],
    AVVideoCompressionPropertiesKey: [
        AVVideoAverageBitRateKey: 3_600_000,
        kVTCompressionPropertyKey_TargetQualityForAlpha: 0.90
    ]
]
let writerInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
writerInput.expectsMediaDataInRealTime = false
let pbAttrs: [String: Any] = [
    kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
    kCVPixelBufferWidthKey as String: w,
    kCVPixelBufferHeightKey as String: h
]
let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: writerInput, sourcePixelBufferAttributes: pbAttrs)
writer.add(writerInput)
writer.startWriting()
writer.startSession(atSourceTime: .zero)

let timescale: Int32 = 12000
let step = Int64(round(Double(timescale) / targetFPS)) // 60fps -> 200

for (idx, frame) in outBGRA.enumerated() {
    while !writerInput.isReadyForMoreMediaData { Thread.sleep(forTimeInterval: 0.002) }
    var pbOpt: CVPixelBuffer?
    guard let pool = adaptor.pixelBufferPool else { break }
    CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pbOpt)
    guard let pb = pbOpt else { continue }
    CVBufferSetAttachment(pb, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
    CVBufferSetAttachment(pb, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_sRGB, .shouldPropagate)
    CVBufferSetAttachment(pb, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
    CVPixelBufferLockBaseAddress(pb, [])
    let bpr = CVPixelBufferGetBytesPerRow(pb)
    let base = CVPixelBufferGetBaseAddress(pb)!.assumingMemoryBound(to: UInt8.self)
    frame.withUnsafeBytes { raw in
        let src = raw.baseAddress!.assumingMemoryBound(to: UInt8.self)
        for y in 0..<h {
            memcpy(base.advanced(by: y * bpr), src.advanced(by: y * w * 4), w * 4)
        }
    }
    CVPixelBufferUnlockBaseAddress(pb, [])
    let pts = CMTime(value: Int64(idx) * step, timescale: timescale)
    if !adaptor.append(pb, withPresentationTime: pts) {
        fputs("ERROR appending frame \(idx): \(writer.error?.localizedDescription ?? "?")\n", stderr)
        break
    }
}

writerInput.markAsFinished()
let sem = DispatchSemaphore(value: 0)
writer.finishWriting { sem.signal() }
sem.wait()

guard writer.status == .completed else {
    try? FileManager.default.removeItem(at: tmpURL)
    fputs("ERROR finishWriting: \(writer.error?.localizedDescription ?? "?")\n", stderr)
    exit(1)
}
_ = try FileManager.default.replaceItemAt(dstURL, withItemAt: tmpURL)
let kb = (((try? FileManager.default.attributesOfItem(atPath: outputPath))?[.size] as? Int64) ?? 0) / 1024
print(String(format: "==> [UP60] %@: %.1ffps (%df, %.2fs) -> %.0ffps (%df, %.2fs, synth=%d, meta=%d, %d KB)",
             dstURL.lastPathComponent, origFPS, srcN, origDur, targetFPS, outCount, Double(outCount)/targetFPS, synthCount, preservedMeta.count, kb))
