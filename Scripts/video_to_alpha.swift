import Foundation
import AVFoundation
import Vision
import CoreImage
import VideoToolbox
import AppKit

// Usage:
// swift video_to_alpha.swift <inputVideo> <outputMov> [startSec] [durationSec] [fps] [--pingpong] [--exact-canvas] [--speed=1.0]
//
// Zero-judder design:
// - Uses sequential AVAssetReader frame decoding (no timestamp-seek rounding drift!).
// - Never drops frames unevenly (no 1-2-1-2 pulldown stutter on legs!):
//   picks the smallest integer frameStride (1 for speed <= 2.5x, 2 for <= 5.0x)
//   and encodes exact uniform timestamps at `effectiveFPS = (srcFPS * speed) / frameStride` (<= 60fps).
let args = CommandLine.arguments
guard args.count >= 3 else {
    fputs("Usage: swift video_to_alpha.swift <inputVideo> <outputMov> [startSec] [durationSec] [fps] [--pingpong] [--exact-canvas] [--speed=1.0]\n", stderr)
    exit(1)
}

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
let cs = CGColorSpaceCreateDeviceRGB()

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

// Sequential AVAssetReader decode respecting preferredTransform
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
        // Keep reference to the very last frame inside the window in case stride skipped the final end-seam frame
        lastSkippedCI = orientedCI
    }
    inWindowIdx += 1
}

// If exact end-frame was skipped by stride > 1 and clip is non-looping (or bridge), append it so end-seam stays 100% locked!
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
    let maxTargetW = CGFloat(outW) * 0.90
    let maxTargetH = CGFloat(outH) * 0.84
    let scale = min(maxTargetW / cropBox.width, maxTargetH / cropBox.height)
    let drawW = cropBox.width * scale
    let drawH = cropBox.height * scale
    drawRect = CGRect(
        x: (CGFloat(outW) - drawW) * 0.5,
        y: CGFloat(outH) * 0.02,
        width: drawW,
        height: drawH
    )
}

var sequence: [CGImage] = rawFrames.map { $0.cg }
if pingPong && sequence.count > 2 {
    sequence.append(contentsOf: sequence.dropFirst().dropLast().reversed())
}

print("==> Encoding \(sequence.count) transparent frames to HEVC-with-Alpha (\(outW)x\(outH) @ \(String(format: "%.2f", effectiveFPS))fps)...")

let writer = try AVAssetWriter(outputURL: dstURL, fileType: .mov)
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

// High-resolution timescale (12000) so fractional speeds (30fps, 34.8fps, 52.8fps) have EXACT uniform frame durations!
let timescale: Int32 = 12000
let frameStep = Int64(round(Double(timescale) / effectiveFPS))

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
    let outDur = Double(sequence.count) / effectiveFPS
    print("==> SUCCESS! Wrote HEVC-with-Alpha clip: \(outputPath) (\(bytes / 1024) KB, \(sequence.count) frames, \(String(format: "%.2f", outDur))s @ \(String(format: "%.1f", effectiveFPS))fps)")
} else {
    fputs("ERROR finishing write: \(writer.error?.localizedDescription ?? "unknown")\n", stderr)
    exit(1)
}
