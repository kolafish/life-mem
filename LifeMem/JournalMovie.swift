import AVFoundation
import UIKit

enum JournalMovie {
    struct Frame {
        let image: URL
        let weight: Int
    }

    struct Scene {
        let frames: [Frame]
        let seconds: Double
        let voice: URL?
    }

    private struct TimedFrame {
        let image: URL
        let start: CMTime
        let dissolve: Bool
    }

    static let size = CGSize(width: 720, height: 1280)

    static func render(_ scenes: [Scene], in directory: URL) async throws -> URL {
        guard !scenes.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
        let silent = directory.appending(path: UUID().uuidString + ".mp4")
        let silence = directory.appending(path: UUID().uuidString + ".caf")
        defer {
            try? FileManager.default.removeItem(at: silent)
            try? FileManager.default.removeItem(at: silence)
        }
        let composition = AVMutableComposition()
        let hasVoice = scenes.contains { $0.voice != nil }
        let voices = hasVoice ? composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) : nil
        guard let picture = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid),
              !hasVoice || voices != nil else { throw CocoaError(.fileWriteUnknown) }
        var cursor = CMTime.zero
        var timeline: [TimedFrame] = []
        var voiceEnd = CMTime.zero
        for scene in scenes {
            try Task.checkCancellation()
            guard !scene.frames.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
            var duration = CMTime(seconds: scene.seconds, preferredTimescale: 600)
            if let url = scene.voice, let voices {
                let asset = AVURLAsset(url: url)
                guard let track = try await asset.loadTracks(withMediaType: .audio).first else { throw CocoaError(.fileReadCorruptFile) }
                let range = try await track.load(.timeRange)
                guard range.duration.isNumeric, range.duration > .zero else { throw CocoaError(.fileReadCorruptFile) }
                try voices.insertTimeRange(range, of: track, at: cursor)
                duration = range.duration
                voiceEnd = cursor + duration
            }
            // Assign whole 24 fps samples. Even a one-character tail needs a frame of its own.
            let count = Int64(scene.frames.count)
            let first = CMTimeConvertScale(cursor, timescale: 24, method: .roundTowardPositiveInfinity).value
            let end = CMTimeConvertScale(cursor + duration, timescale: 24, method: .roundTowardPositiveInfinity).value
            let ticks = max(count, end - first)
            if end - first < count { duration = CMTime(value: first + ticks, timescale: 24) - cursor }
            let minimum = min(12, ticks / count)
            let extra = ticks - minimum * count
            let total = scene.frames.reduce(0) { $0 + max(1, $1.weight) }
            var weight = 0
            for (i, frame) in scene.frames.enumerated() {
                let offset = Int64(i) * minimum + Int64(Double(extra) * Double(weight) / Double(total))
                let start = i == 0 ? cursor : CMTime(value: first + offset, timescale: 24)
                timeline.append(TimedFrame(image: frame.image, start: start, dissolve: scene.voice == nil && i == 0))
                weight += max(1, frame.weight)
            }
            cursor = cursor + duration
        }
        if let voices, voiceEnd < cursor { try await padAudio(voices, from: voiceEnd, to: cursor, file: silence) }
        try await writePictures(timeline, end: cursor, url: silent)
        let asset = AVURLAsset(url: silent)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw CocoaError(.fileReadCorruptFile) }
        let range = try await track.load(.timeRange)
        try picture.insertTimeRange(range, of: track, at: .zero)
        let destination = directory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        let url = destination.appending(path: "行程日记.mp4")
        guard let export = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetHighestQuality)
        else { throw CocoaError(.fileWriteUnknown) }
        // Flatten empty intervals to silence. Some chat players replay adjacent clips
        // across gaps when the MP4 represents those gaps with an audio edit list.
        if let voices {
            let mix = AVMutableAudioMix()
            let trackMix = AVMutableAudioMixInputParameters(track: voices)
            trackMix.setVolume(1, at: .zero)
            mix.inputParameters = [trackMix]
            export.audioMix = mix
        }
        export.outputURL = url
        export.outputFileType = .mp4
        do {
            try Task.checkCancellation()
            await withTaskCancellationHandler {
                await export.export()
            } onCancel: { export.cancelExport() }
            try Task.checkCancellation()
            guard export.status == .completed else { throw export.error ?? CocoaError(.fileWriteUnknown) }
            return url
        } catch { try? FileManager.default.removeItem(at: url); throw error }
    }

    // The exporter trims trailing empty edits. Place real silence at the end so a
    // receiver that transcodes to the shorter track also includes the final scene.
    private static func padAudio(_ track: AVMutableCompositionTrack, from start: CMTime, to end: CMTime, file: URL) async throws {
        let frames: AVAudioFrameCount = 2_048
        guard let format = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames),
              let samples = buffer.floatChannelData?[0] else { throw CocoaError(.fileWriteUnknown) }
        samples.update(repeating: 0, count: Int(frames))
        buffer.frameLength = frames
        do {
            let output = try AVAudioFile(forWriting: file, settings: format.settings)
            try output.write(from: buffer)
        }
        let asset = AVURLAsset(url: file)
        guard let silence = try await asset.loadTracks(withMediaType: .audio).first else { throw CocoaError(.fileReadCorruptFile) }
        let range = try await silence.load(.timeRange)
        let length = min(end - start, range.duration)
        try track.insertTimeRange(CMTimeRange(start: range.start, duration: length), of: silence, at: end - length)
    }

    private static func writePictures(_ timeline: [TimedFrame], end: CMTime, url: URL) async throws {
        let width = Int(size.width), height = Int(size.height)
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height
        ])
        let pixels = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: true
        ])
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
        writer.startSession(atSourceTime: .zero)
        do {
            // A regular frame rate also lets chat apps seek and transcode the story reliably.
            var frameIndex: Int64 = 0
            var previous: CGImage?
            for (index, shot) in timeline.enumerated() {
                guard let image = UIImage(contentsOfFile: shot.image.path)?.cgImage else { throw CocoaError(.fileReadCorruptFile) }
                let frame = try makeFrame(image, previous: nil, opacity: 1, pool: pixels.pixelBufferPool, width: width, height: height)
                let next = index + 1 < timeline.count ? timeline[index + 1].start : end
                var time = CMTime(value: frameIndex, timescale: 24)
                while time < next {
                    while !input.isReadyForMoreMediaData {
                        guard writer.status == .writing else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
                        try await Task.sleep(for: .milliseconds(15))
                    }
                    try Task.checkCancellation()
                    let elapsed = (time - shot.start).seconds
                    let opacity = CGFloat(min(1, max(0, elapsed / 0.22)))
                    let sample = shot.dissolve && previous != nil && opacity < 1
                        ? try makeFrame(image, previous: previous, opacity: opacity, pool: pixels.pixelBufferPool, width: width, height: height)
                        : frame
                    guard pixels.append(sample, withPresentationTime: time) else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
                    frameIndex += 1
                    time = CMTime(value: frameIndex, timescale: 24)
                }
                previous = image
            }
            input.markAsFinished()
            writer.endSession(atSourceTime: end)
            await writer.finishWriting()
            guard writer.status == .completed else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
        } catch {
            if writer.status == .writing { writer.cancelWriting() }
            throw error
        }
    }

    private static func makeFrame(_ image: CGImage, previous: CGImage?, opacity: CGFloat, pool: CVPixelBufferPool?, width: Int, height: Int) throws -> CVPixelBuffer {
        var pixel: CVPixelBuffer?
        guard let pool, CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pixel) == kCVReturnSuccess, let pixel else { throw CocoaError(.fileReadCorruptFile) }
        CVPixelBufferLockBaseAddress(pixel, [])
        defer { CVPixelBufferUnlockBaseAddress(pixel, []) }
        guard let ctx = CGContext(data: CVPixelBufferGetBaseAddress(pixel), width: width, height: height, bitsPerComponent: 8,
                                  bytesPerRow: CVPixelBufferGetBytesPerRow(pixel), space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        else { throw CocoaError(.fileWriteUnknown) }
        if let previous {
            ctx.draw(previous, in: CGRect(x: 0, y: 0, width: width, height: height))
            ctx.setAlpha(opacity)
        }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return pixel
    }
}
