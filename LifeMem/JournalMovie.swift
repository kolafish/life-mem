import AVFoundation
import UIKit

struct JournalCard: Identifiable {
    let image: URL
    let voice: URL?
    var id: URL { image }
}

enum JournalMovie {
    static func render(_ pages: [JournalCard], in directory: URL) async throws -> URL {
        let silent = directory.appending(path: UUID().uuidString + ".mp4")
        let silence = directory.appending(path: UUID().uuidString + ".caf")
        defer {
            try? FileManager.default.removeItem(at: silent)
            try? FileManager.default.removeItem(at: silence)
        }
        let composition = AVMutableComposition()
        guard let voices = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid),
              let picture = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)
        else { throw CocoaError(.fileWriteUnknown) }
        var cursor = CMTime.zero
        var times: [CMTime] = []
        var voiceEnd = CMTime.zero
        for page in pages {
            try Task.checkCancellation()
            times.append(cursor)
            var duration = CMTime(value: 4, timescale: 1)
            if let url = page.voice {
                let asset = AVURLAsset(url: url)
                guard let track = try await asset.loadTracks(withMediaType: .audio).first else { throw CocoaError(.fileReadCorruptFile) }
                let range = try await track.load(.timeRange)
                guard range.duration.isNumeric, range.duration > .zero else { throw CocoaError(.fileReadCorruptFile) }
                try voices.insertTimeRange(range, of: track, at: cursor)
                voiceEnd = cursor + range.duration
                duration = max(duration, range.duration)
            }
            cursor = cursor + duration
        }
        if voiceEnd < cursor {
            try await padAudio(voices, from: voiceEnd, to: cursor, file: silence)
        }
        try await writePictures(pages, times: times, end: cursor, url: silent)
        let asset = AVURLAsset(url: silent)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw CocoaError(.fileReadCorruptFile) }
        let range = try await track.load(.timeRange)
        try picture.insertTimeRange(range, of: track, at: .zero)
        let destination = directory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        let url = destination.appending(path: "有声日记.mp4")
        guard let export = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetHighestQuality)
        else { throw CocoaError(.fileWriteUnknown) }
        // Flatten empty intervals to silence. Some chat players replay adjacent clips
        // across gaps when the MP4 represents those gaps with an audio edit list.
        let mix = AVMutableAudioMix()
        let trackMix = AVMutableAudioMixInputParameters(track: voices)
        trackMix.setVolume(1, at: .zero)
        mix.inputParameters = [trackMix]
        export.audioMix = mix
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
    // receiver that transcodes to the shorter track also includes the final pages.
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

    private static func writePictures(_ pages: [JournalCard], times: [CMTime], end: CMTime, url: URL) async throws {
        let width = 720, height = 960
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
            // A regular frame rate also lets chat apps seek and transcode a slideshow reliably.
            var frameIndex: Int64 = 0
            for (index, page) in pages.enumerated() {
                let frame = try makeFrame(page.image, pool: pixels.pixelBufferPool, width: width, height: height)
                let nextPage = index + 1 < times.count ? times[index + 1] : end
                var time = CMTime(value: frameIndex, timescale: 24)
                while time < nextPage {
                    while !input.isReadyForMoreMediaData {
                        guard writer.status == .writing else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
                        try await Task.sleep(for: .milliseconds(15))
                    }
                    try Task.checkCancellation()
                    guard pixels.append(frame, withPresentationTime: time) else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
                    frameIndex += 1
                    time = CMTime(value: frameIndex, timescale: 24)
                }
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

    private static func makeFrame(_ url: URL, pool: CVPixelBufferPool?, width: Int, height: Int) throws -> CVPixelBuffer {
        var pixel: CVPixelBuffer?
        guard let pool, CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pixel) == kCVReturnSuccess, let pixel,
              let image = UIImage(contentsOfFile: url.path)?.cgImage else { throw CocoaError(.fileReadCorruptFile) }
        CVPixelBufferLockBaseAddress(pixel, [])
        defer { CVPixelBufferUnlockBaseAddress(pixel, []) }
        guard let ctx = CGContext(data: CVPixelBufferGetBaseAddress(pixel), width: width, height: height, bitsPerComponent: 8,
                                  bytesPerRow: CVPixelBufferGetBytesPerRow(pixel), space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        else { throw CocoaError(.fileWriteUnknown) }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return pixel
    }
}
