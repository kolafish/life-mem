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

    func testContinuousJPEGIncludesEveryStripAndBoundsItsSize() throws {
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let strips = try [UIColor.black, .white, .black].enumerated().map { i, color in
            let url = directory.appending(path: "\(i).png")
            let size = CGSize(width: 360, height: 900)
            try UIGraphicsImageRenderer(size: size).pngData { ctx in
                color.setFill()
                ctx.fill(CGRect(origin: .zero, size: size))
            }.write(to: url)
            return (url: url, height: size.height)
        }
        let output = directory.appending(path: "journal.jpg")
        try JournalLongImage.write(strips: strips, width: 360, background: .white, to: output)
        let bytes = try Data(contentsOf: output)
        XCTAssertEqual(Array(bytes.prefix(2)), [0xff, 0xd8])
        let image = try XCTUnwrap(UIImage(data: bytes)?.cgImage)
        XCTAssertEqual(image.width, 1080)
        XCTAssertEqual(image.height, (2700 + 18) * 3)
        for (i, bright) in [false, true, false].enumerated() {
            let sample = try XCTUnwrap(image.cropping(to: CGRect(x: 50, y: (i * 900 + 350) * 3, width: 1, height: 1)))
            guard let ctx = CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 1,
                                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0) else { return XCTFail("bitmap") }
            ctx.draw(sample, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            XCTAssertEqual(ctx.data!.load(as: UInt8.self) > 128, bright)
        }
        XCTAssertEqual(JournalLongImage.scale(width: 360, height: 5500), 2)
        XCTAssertThrowsError(try JournalLongImage.write(strips: [(output, 8100)], width: 360, background: .white, to: output))
        XCTAssertEqual(try Data(contentsOf: output), bytes)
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
        let longer = directory.appending(path: "long.caf")
        try makeTone(at: longer, duration: 6.5)
        let clips: [URL?] = [nil, voice, nil, longer, nil]
        let cards = clips.map { JournalMovie.Scene(frames: [.init(image: image, weight: 1)], seconds: 4, voice: $0) }
        let movie = try await JournalMovie.render(cards, in: directory)
        let asset = AVURLAsset(url: movie)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        let audio = try XCTUnwrap(tracks.first)
        let range = try await audio.load(.timeRange)
        XCTAssertEqual(range.start.seconds, 0, accuracy: 0.03)
        XCTAssertEqual(range.end.seconds, 20.5, accuracy: 0.03)
        let pictures = try await asset.loadTracks(withMediaType: .video)
        let video = try XCTUnwrap(pictures.first)
        let dimensions = try await video.load(.naturalSize)
        XCTAssertEqual(dimensions, CGSize(width: 720, height: 1280))
        let pictureRange = try await video.load(.timeRange)
        XCTAssertEqual(pictureRange.start.seconds, 0, accuracy: 0.05)
        XCTAssertEqual(pictureRange.end.seconds, 20.5, accuracy: 0.05)

        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: audio, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false
        ])
        reader.add(output)
        XCTAssertTrue(reader.startReading())
        var audibleAfterSixSeconds = false
        var audiblePages = Set<Int>()
        var decodedPages = Set<Int>()
        while let buffer = output.copyNextSampleBuffer() {
            let time = buffer.presentationTimeStamp.seconds
            let starts: [Double] = [0, 4, 6, 10, 16.5]
            guard let page = starts.lastIndex(where: { time >= $0 }),
                  (0.5...1.5).contains(time - starts[page]) || (16.05...16.35).contains(time),
                  let block = buffer.dataBuffer else { continue }
            decodedPages.insert(page)
            let length = CMBlockBufferGetDataLength(block)
            var samples = [Int16](repeating: 0, count: length / 2)
            let status = samples.withUnsafeMutableBytes {
                CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: $0.baseAddress!)
            }
            XCTAssertEqual(status, noErr)
            if samples.contains(where: { $0.magnitude > 300 }) {
                audiblePages.insert(page)
                if (16.05...16.35).contains(time) { audibleAfterSixSeconds = true }
            }
        }
        XCTAssertEqual(reader.status, .completed)
        XCTAssertEqual(decodedPages, Set(0..<5))
        XCTAssertEqual(audiblePages, [1, 3])
        XCTAssertTrue(audibleAfterSixSeconds)
    }

    func testVoiceCaptionsKeepCompleteSentencesAndAllCharacters() {
        let sentences = ["今天先从书店出发。", "绕过街角就到了球馆。", "一直走到咖啡馆。"]
        XCTAssertEqual(JournalCaptions.pages(for: sentences.joined(), spoken: true), sentences)
        let unbroken = String(repeating: "沿河散步", count: 70)
        let pages = JournalCaptions.pages(for: unbroken, spoken: true)
        XCTAssertEqual(pages.joined(), unbroken)
        XCTAssertTrue(pages.allSatisfy { !$0.isEmpty && $0.count <= 34 })
    }

    func testOpeningKeepsNumberedPlacesTogether() {
        let places = (1...18).map { "\($0)  沿河的第\($0)处休息点" }
        let pages = JournalCaptions.opening(summary: "沿途", legend: places)
        XCTAssertGreaterThan(pages.count, 1)
        for place in places { XCTAssertTrue(pages.contains { $0.contains(place) }) }
    }

    func testLongHeadingsCanBeReadAcrossShots() {
        for title in ["第一行标题\n第二行标题\n第三行标题\n第四行标题", String(repeating: "长街尽头的羽毛球馆", count: 12)] {
            let pages = JournalCaptions.titles(for: title)
            XCTAssertEqual(pages.joined(), title)
            XCTAssertGreaterThan(pages.count, 1)
            XCTAssertTrue(pages.allSatisfy { !$0.isEmpty })
        }
    }

    func testFinalOneCharacterCaptionReachesTheMovie() async throws {
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "voice.caf")
        try makeTone(at: url)
        let weights = JournalCaptions.pages(for: String(repeating: "字", count: 69), spoken: true).map(\.count)
        XCTAssertEqual(weights, [34, 34, 1])
        let frames = try weights.enumerated().map { i, weight in
            let file = directory.appending(path: "\(i).jpg")
            let rect = CGRect(x: 0, y: 0, width: 36, height: 64)
            try UIGraphicsImageRenderer(size: rect.size).jpegData(withCompressionQuality: 1) { context in
                (i == 2 ? UIColor.white : .black).setFill()
                context.fill(rect)
            }.write(to: file)
            return JournalMovie.Frame(image: file, weight: weight)
        }
        let scenes = [JournalMovie.Scene(frames: [frames[0]], seconds: 4.5, voice: nil),
                      JournalMovie.Scene(frames: frames, seconds: 2, voice: url)]
        let movie = try await JournalMovie.render(scenes, in: directory)
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: movie))
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let last = try await generator.image(at: CMTime(value: 155, timescale: 24)).image
        let ctx = try XCTUnwrap(CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 1,
                                          space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0))
        ctx.draw(last, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        XCTAssertGreaterThan(ctx.data!.load(as: UInt8.self), 220)
    }

    func testSilentStoryChangesFramesInsideScene() async throws {
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        func frame(_ name: String, color: UIColor) throws -> JournalMovie.Frame {
            let url = directory.appending(path: name + ".jpg")
            let size = CGSize(width: 36, height: 64)
            try UIGraphicsImageRenderer(size: size).jpegData(withCompressionQuality: 1) { ctx in
                color.setFill()
                ctx.fill(CGRect(origin: .zero, size: size))
            }.write(to: url)
            return .init(image: url, weight: 1)
        }
        let scene = try JournalMovie.Scene(frames: [frame("start", color: .black), frame("end", color: .white)],
                                           seconds: 2, voice: nil)
        let url = try await JournalMovie.render([scene], in: directory)
        let asset = AVURLAsset(url: url)
        let audio = try await asset.loadTracks(withMediaType: .audio)
        XCTAssertTrue(audio.isEmpty)
        let image = AVAssetImageGenerator(asset: asset)
        image.requestedTimeToleranceBefore = .zero
        image.requestedTimeToleranceAfter = .zero
        for (time, bright) in [(0.5, false), (1.5, true)] {
            let sample = try await image.image(at: CMTime(seconds: time, preferredTimescale: 600)).image
            let ctx = try XCTUnwrap(CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8,
                                              bytesPerRow: 1, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0))
            ctx.draw(sample, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            XCTAssertEqual(ctx.data!.load(as: UInt8.self) > 128, bright)
        }
    }

    private func makeTone(at url: URL, duration: Double = 2) throws {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(44_100 * duration)))
        let samples = try XCTUnwrap(buffer.floatChannelData?[0])
        buffer.frameLength = buffer.frameCapacity
        for i in 0..<Int(buffer.frameLength) { samples[i] = 0.1 * sin(Float(i) * 2 * .pi * 440 / 44_100) }
        try AVAudioFile(forWriting: url, settings: format.settings).write(from: buffer)
    }
}
