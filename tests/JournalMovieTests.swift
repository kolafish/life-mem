import AVFoundation
import UIKit
import XCTest

final class JournalMovieTests: XCTestCase {
    @MainActor func testMissingMapCallbackFinishesOnTimeoutAndCancellation() async {
        var cancelled = 0
        var late: JournalMapSnapshot.Completion?
        let request = JournalMapSnapshot(start: { late = $0 }, cancel: { cancelled += 1 })
        let image = await request.load(timeout: .milliseconds(15))
        XCTAssertNil(image)
        XCTAssertEqual(cancelled, 1)
        late?(nil)
        XCTAssertEqual(cancelled, 1)

        let started = expectation(description: "second map started")
        let another = JournalMapSnapshot(start: { _ in started.fulfill() }, cancel: { cancelled += 1 })
        let task = Task { await another.load(timeout: .seconds(30)) }
        await fulfillment(of: [started], timeout: 2)
        task.cancel()
        let stopped = await task.value
        XCTAssertNil(stopped)
        XCTAssertEqual(cancelled, 2)
    }

    func testVoiceAndSilenceCoverEveryCard() async throws {
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let image = directory.appending(path: "card.jpg")
        let size = CGSize(width: 36, height: 48)
        try UIGraphicsImageRenderer(size: size).jpegData(withCompressionQuality: 0.8) { page in
            UIColor.white.setFill()
            page.fill(CGRect(origin: .zero, size: size))
        }.write(to: image)
        let voice = directory.appending(path: "voice.caf")
        try makeTone(at: voice)
        let cards = [false, true, false, true, false].map { JournalCard(image: image, voice: $0 ? voice : nil) }
        let movie = try await JournalMovie.render(cards, in: directory)
        let asset = AVURLAsset(url: movie)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        let audio = try XCTUnwrap(tracks.first)
        let range = try await audio.load(.timeRange)
        XCTAssertEqual(range.start.seconds, 0, accuracy: 0.03)
        XCTAssertEqual(range.end.seconds, 20, accuracy: 0.03)
        let pictures = try await asset.loadTracks(withMediaType: .video)
        let video = try XCTUnwrap(pictures.first)
        let pictureRange = try await video.load(.timeRange)
        XCTAssertEqual(pictureRange.start.seconds, 0, accuracy: 0.05)
        XCTAssertEqual(pictureRange.end.seconds, 20, accuracy: 0.05)

        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: audio, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false
        ])
        reader.add(output)
        XCTAssertTrue(reader.startReading())
        var audiblePages = Set<Int>()
        var decodedPages = Set<Int>()
        while let buffer = output.copyNextSampleBuffer() {
            let time = buffer.presentationTimeStamp.seconds
            let offset = time.truncatingRemainder(dividingBy: 4)
            guard (0.5...1.5).contains(offset), let block = buffer.dataBuffer else { continue }
            let page = Int(time / 4)
            decodedPages.insert(page)
            let length = CMBlockBufferGetDataLength(block)
            var samples = [Int16](repeating: 0, count: length / 2)
            let status = samples.withUnsafeMutableBytes {
                CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: $0.baseAddress!)
            }
            XCTAssertEqual(status, noErr)
            if samples.contains(where: { $0.magnitude > 300 }) { audiblePages.insert(page) }
        }
        XCTAssertEqual(reader.status, .completed)
        XCTAssertEqual(decodedPages, Set(0..<5))
        XCTAssertEqual(audiblePages, [1, 3])
    }

    private func makeTone(at url: URL) throws {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 88_200))
        let samples = try XCTUnwrap(buffer.floatChannelData?[0])
        buffer.frameLength = buffer.frameCapacity
        for i in 0..<Int(buffer.frameLength) { samples[i] = 0.1 * sin(Float(i) * 2 * .pi * 440 / 44_100) }
        try AVAudioFile(forWriting: url, settings: format.settings).write(from: buffer)
    }
}
