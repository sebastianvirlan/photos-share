// photos-share-video: makes a small copy of a video for streaming.
//
//   photos-share-video SOURCE OUTPUT.mp4 [--max-side 1920] [--bitrate 5000000]
//
// H.264 (plays in every browser) at a fixed average bitrate (less for a source that uses less), at most --max-side pixels on
// its longer side and 30 frames a second, with stereo AAC sound. HDR is converted to SDR
// (H.264 copies are 8-bit). It uses the Mac's hardware encoder and writes the index at
// the start of the file, so playback can begin before the whole file arrives.
// Exits 0 on success; otherwise prints why on stderr and exits 1.

import AVFoundation
import Foundation

struct Failure: Error, CustomStringConvertible { let description: String }

func option(_ name: String, _ fallback: Double) -> Double {
    let args = CommandLine.arguments
    guard let i = args.firstIndex(of: name), i + 1 < args.count, let v = Double(args[i + 1]) else {
        return fallback
    }
    return v
}

func even(_ v: Double) -> Int { max(2, Int((v / 2).rounded()) * 2) }

func makeCopy(source: URL, output: URL, maxSide: Double, bitrate: Double) async throws {
    let asset = AVURLAsset(url: source)
    guard let video = try await asset.loadTracks(withMediaType: .video).first else {
        throw Failure(description: "no video track")
    }
    let audio = try await asset.loadTracks(withMediaType: .audio).first
    let duration = try await asset.load(.duration)
    let fps = try await video.load(.nominalFrameRate)
    let transform = try await video.load(.preferredTransform)
    // Never more than the source uses: H.264 needs about 1.5× HEVC's bitrate for the same look.
    let sourceRate = Double(try await video.load(.estimatedDataRate))
    let rate = sourceRate > 0 ? min(bitrate, max(1_000_000, sourceRate * 1.5)) : bitrate

    // The composition turns the picture upright, scales it down, converts HDR to SDR
    // (by asking for Rec. 709 colour) and drops frames above 30 a second.
    let comp = try await AVMutableVideoComposition.videoComposition(withPropertiesOf: asset)
    // Where the rotated picture lands, moved back to the origin (not every file's rotation
    // includes that offset).
    let natural = try await video.load(.naturalSize)
    let upright = CGRect(origin: .zero, size: natural).applying(transform)
    let scale = min(1, maxSide / max(upright.width, upright.height))
    let size = CGSize(width: even(upright.width * scale), height: even(upright.height * scale))
    let layer = AVMutableVideoCompositionLayerInstruction(assetTrack: video)
    layer.setTransform(transform
        .concatenating(CGAffineTransform(translationX: -upright.minX, y: -upright.minY))
        .concatenating(CGAffineTransform(scaleX: scale, y: scale)), at: .zero)
    let step = AVMutableVideoCompositionInstruction()
    step.timeRange = CMTimeRange(start: .zero, duration: duration)
    step.layerInstructions = [layer]
    comp.instructions = [step]
    comp.renderSize = size
    if fps > 30.5 || comp.frameDuration.seconds < 1.0 / 30.5 {
        comp.frameDuration = CMTime(value: 1, timescale: 30)
        comp.sourceTrackIDForFrameTiming = kCMPersistentTrackID_Invalid   // else frames follow the source's rate
    }
    comp.colorPrimaries = AVVideoColorPrimaries_ITU_R_709_2
    comp.colorTransferFunction = AVVideoTransferFunction_ITU_R_709_2
    comp.colorYCbCrMatrix = AVVideoYCbCrMatrix_ITU_R_709_2

    let reader = try AVAssetReader(asset: asset)
    let videoOut = AVAssetReaderVideoCompositionOutput(
        videoTracks: [video],
        videoSettings: [kCVPixelBufferPixelFormatTypeKey as String:
                            kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange])
    videoOut.videoComposition = comp
    videoOut.alwaysCopiesSampleData = false
    reader.add(videoOut)
    var audioOut: AVAssetReaderAudioMixOutput?
    if let audio {
        let out = AVAssetReaderAudioMixOutput(audioTracks: [audio], audioSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ])
        reader.add(out)
        audioOut = out
    }

    try? FileManager.default.removeItem(at: output)
    let writer = try AVAssetWriter(outputURL: output, fileType: .mp4)
    writer.shouldOptimizeForNetworkUse = true   // index first: playback starts straight away
    let videoIn = AVAssetWriterInput(mediaType: .video, outputSettings: [
        AVVideoCodecKey: AVVideoCodecType.h264,
        AVVideoWidthKey: Int(size.width), AVVideoHeightKey: Int(size.height),
        AVVideoColorPropertiesKey: [
            AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
            AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
            AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
        ],
        AVVideoCompressionPropertiesKey: [
            AVVideoAverageBitRateKey: Int(rate),
            AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
            AVVideoMaxKeyFrameIntervalDurationKey: 2,   // seeking lands within 2 seconds
            AVVideoExpectedSourceFrameRateKey: min(30, max(1, Int(fps.rounded()))),
        ],
    ])
    videoIn.expectsMediaDataInRealTime = false
    writer.add(videoIn)
    var audioIn: AVAssetWriterInput?
    if audioOut != nil {
        let input = AVAssetWriterInput(mediaType: .audio, outputSettings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 2,
            AVEncoderBitRateKey: 128_000,
        ])
        input.expectsMediaDataInRealTime = false
        writer.add(input)
        audioIn = input
    }

    guard reader.startReading() else {
        throw Failure(description: "can't read: \(reader.error?.localizedDescription ?? "unknown")")
    }
    guard writer.startWriting() else {
        throw Failure(description: "can't write: \(writer.error?.localizedDescription ?? "unknown")")
    }
    writer.startSession(atSourceTime: .zero)

    // Each track is copied on its own queue; both must finish before the file is closed.
    let group = DispatchGroup()
    func pump(_ out: AVAssetReaderOutput, _ input: AVAssetWriterInput, _ label: String) {
        group.enter()
        let queue = DispatchQueue(label: label)
        input.requestMediaDataWhenReady(on: queue) {
            while input.isReadyForMoreMediaData {
                guard let sample = out.copyNextSampleBuffer() else {
                    input.markAsFinished()
                    group.leave()
                    return
                }
                if !input.append(sample) {
                    reader.cancelReading()
                    input.markAsFinished()
                    group.leave()
                    return
                }
            }
        }
    }
    pump(videoOut, videoIn, "video")
    if let audioOut, let audioIn { pump(audioOut, audioIn, "audio") }
    await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
        group.notify(queue: .global()) { done.resume() }
    }

    if reader.status == .failed || writer.status == .failed {
        writer.cancelWriting()
        let why = writer.error ?? reader.error
        throw Failure(description: why?.localizedDescription ?? "conversion failed")
    }
    await writer.finishWriting()
    if writer.status != .completed {
        throw Failure(description: writer.error?.localizedDescription ?? "couldn't finish the file")
    }
}

let args = CommandLine.arguments
guard args.count >= 3, !args[1].hasPrefix("-"), !args[2].hasPrefix("-") else {
    FileHandle.standardError.write(Data(
        "usage: photos-share-video SOURCE OUTPUT.mp4 [--max-side 1920] [--bitrate 5000000]\n".utf8))
    exit(2)
}
let source = URL(fileURLWithPath: args[1]), output = URL(fileURLWithPath: args[2])
let maxSide = option("--max-side", 1920), bitrate = option("--bitrate", 5_000_000)
let finished = DispatchSemaphore(value: 0)
var failure: Error?
Task {
    do { try await makeCopy(source: source, output: output, maxSide: maxSide, bitrate: bitrate) } catch {
        failure = error
    }
    finished.signal()
}
finished.wait()
if let failure {
    try? FileManager.default.removeItem(at: output)
    FileHandle.standardError.write(Data("photos-share-video: \(failure)\n".utf8))
    exit(1)
}
