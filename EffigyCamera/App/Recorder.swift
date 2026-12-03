import AVFoundation
import EffigyKit
import Foundation
import simd

/// Records one take on the device: full-quality video with scratch audio, plus every skeleton
/// frame. Everything is called on the capture queue.
final class Recorder {
    let take: String
    let folder: URL
    private let writer: AVAssetWriter
    private let videoInput: AVAssetWriterInput
    private let audioInput: AVAssetWriterInput
    private let adaptor: AVAssetWriterInputPixelBufferAdaptor
    private let joints: JointsFileWriter
    private let cameraInfoURL: URL
    private let depthURL: URL
    private var depth: DepthFileWriter?
    /// Set before the first frame: this recording is from the selfie camera, tracked by Vision.
    var selfie = false
    private var started = false
    private(set) var finished = false

    static var takesFolder: URL {
        URL.documentsDirectory.appendingPathComponent("Takes", isDirectory: true)
    }

    init(take: String, cameraName: String, width: Int, height: Int) throws {
        self.take = take
        folder = Self.takesFolder.appendingPathComponent(take, isDirectory: true)
        try? FileManager.default.removeItem(at: folder)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let prefix = cameraName.replacingOccurrences(of: " ", with: "")
        writer = try AVAssetWriter(outputURL: folder.appendingPathComponent("\(prefix).mov"), fileType: .mov)
        videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.hevc,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height
        ])
        videoInput.expectsMediaDataInRealTime = true
        adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: videoInput, sourcePixelBufferAttributes: nil)
        audioInput = AVAssetWriterInput(mediaType: .audio, outputSettings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVNumberOfChannelsKey: 1,
            AVSampleRateKey: 48_000,
            AVEncoderBitRateKey: 96_000
        ])
        audioInput.expectsMediaDataInRealTime = true
        if writer.canAdd(videoInput) { writer.add(videoInput) }
        if writer.canAdd(audioInput) { writer.add(audioInput) }
        joints = try JointsFileWriter(url: folder.appendingPathComponent("\(prefix).joints"))
        cameraInfoURL = folder.appendingPathComponent("\(prefix).camera.json")
        depthURL = folder.appendingPathComponent("\(prefix).depth")
    }

    func appendVideo(_ buffer: CVPixelBuffer, time: TimeInterval, intrinsics: simd_float3x3, orientation: String) {
        guard !finished else { return }
        let pts = CMTime(seconds: time, preferredTimescale: 1_000_000)
        if !started {
            guard writer.startWriting() else { return }
            writer.startSession(atSourceTime: pts)
            started = true
            // Lets the Mac draw the skeleton exactly over this video.
            var info = CameraInfo(intrinsics: intrinsics, width: CVPixelBufferGetWidth(buffer),
                                  height: CVPixelBufferGetHeight(buffer), videoStart: time, orientation: orientation)
            if selfie {
                info.tracker = "vision"
                info.front = true
            }
            try? info.write(to: cameraInfoURL)
        }
        if videoInput.isReadyForMoreMediaData { adaptor.append(buffer, withPresentationTime: pts) }
    }

    func appendAudio(_ sample: CMSampleBuffer) {
        guard started, !finished, audioInput.isReadyForMoreMediaData else { return }
        audioInput.append(sample)
    }

    /// A depth sensor reading (selfie camera), saved small so the Mac can check how useful it was.
    func appendDepth(_ data: AVDepthData, time: TimeInterval, videoLens: CameraLens) {
        guard started, !finished, let grid = SelfieTracker.grid(data, videoLens: videoLens) else { return }
        if depth == nil { depth = try? DepthFileWriter(url: depthURL, lens: grid.lens) }
        depth?.append(time: time, millimetres: grid.millimetres)
    }

    func appendFrame(_ frame: SkeletonFrame) {
        guard !finished else { return }
        joints.append(frame)
    }

    /// Finishes the files and returns what was written.
    func finish(completion: @escaping ([TakeFileInfo]) -> Void) {
        guard !finished else { return }
        finished = true
        joints.close()
        depth?.close()
        let done = { [folder, take] in
            let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.fileSizeKey])) ?? []
            completion(files.map { url in
                let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                return TakeFileInfo(take: take, file: url.lastPathComponent, bytes: Int64(size))
            })
        }
        if started {
            videoInput.markAsFinished()
            audioInput.markAsFinished()
            writer.finishWriting { done() }
        } else {
            writer.cancelWriting()
            done()
        }
    }
}
