import Photos
import SwiftUI
import UIKit
import Vision

// Keep synchronous thumbnail decoding and Vision inference off the UI actor and serial.
actor ReviewPhotoAnalysis {
    static let shared = ReviewPhotoAnalysis()

    struct Input: Sendable {
        let candidate: ReviewPhotoCandidate
        let saved: Data?
        let asset: PHAsset?

        @MainActor init(_ candidate: ReviewPhotoCandidate, photo: GalleryPhoto) {
            self.candidate = candidate
            saved = photo.saved?.thumbnail ?? photo.saved?.image
            asset = photo.asset
        }
    }

    func select(_ inputs: [Input], keepVoices: Bool = false) throws -> [String] {
        var thumbnails: [String: Data] = [:]
        var prints: [String: VNFeaturePrintObservation] = [:]
        var updated = [ReviewPhotoCandidate]()
        for input in inputs {
            try Task.checkCancellation()
            var candidate = input.candidate
            thumbnails[candidate.id] = input.saved
            autoreleasepool {
                guard let image = thumbnail(input), let cgImage = image.cgImage else { return }
                let printRequest = VNGenerateImageFeaturePrintRequest()
                printRequest.revision = VNGenerateImageFeaturePrintRequestRevision2
                let score = VNCalculateImageAestheticsScoresRequest()
                let handler = VNImageRequestHandler(cgImage: cgImage)
                do { try handler.perform([printRequest, score]) }
                catch { return }
                prints[candidate.id] = printRequest.results?.first
                if let result = score.results?.first, result.overallScore.isFinite {
                    candidate.aesthetic = result.overallScore
                    candidate.utility = result.isUtility
                }
            }
            updated.append(candidate)
        }
        try Task.checkCancellation()
        return ReviewPhotoCandidate.select(updated, keepVoices: keepVoices) { a, b in
            if let data = thumbnails[a], !data.isEmpty, data == thumbnails[b] { return true }
            guard let left = prints[a], let right = prints[b] else { return false }
            var distance: Float = 0
            do { try left.computeDistance(&distance, to: right) }
            catch { return false }
            return distance < 0.15
        }
    }

    private func thumbnail(_ input: Input) -> UIImage? {
        if let image = GalleryPhoto.preview(input.saved, maxPixels: 512) { return image }
        guard let asset = input.asset else { return nil }
        let access = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard access == .authorized || access == .limited else { return nil }
        let options = PHImageRequestOptions()
        options.isSynchronous = true
        options.isNetworkAccessAllowed = false
        options.deliveryMode = .fastFormat
        var result: UIImage?
        PHImageManager.default().requestImage(for: asset, targetSize: CGSize(width: 512, height: 512),
                                              contentMode: .aspectFit, options: options) { image, _ in
            result = image
        }
        return result
    }
}

extension GalleryPhoto {
    @MainActor func candidate(id: String, event: String, noted: Bool = false) -> ReviewPhotoCandidate {
        let picks = asset?.burstSelectionTypes ?? []
        return ReviewPhotoCandidate(
            id: id, event: event, taken: taken, burst: asset?.burstIdentifier,
            manual: saved != nil, voiced: saved?.voiceDuration != nil, favorite: asset?.isFavorite == true,
            userPick: picks.contains(.userPick), noted: noted, autoPick: picks.contains(.autoPick)
        )
    }
}

// Filter only the reading view. Keep the original items, attachment owners and chronological order.
struct CuratedPhotos<Item: Identifiable, Content: View>: View where Item.ID == String {
    let items: [Item]
    let photo: (Item) -> GalleryPhoto
    @ViewBuilder let content: ([Item]) -> Content
    @AppStorage("reviewVision") private var enabled = true
    @Environment(\.scenePhase) private var phase
    @State private var expanded = false
    @State private var refined: (sources: [Source], ids: Set<String>)?

    private struct Source: Equatable {
        let candidate: ReviewPhotoCandidate
        let saved: ObjectIdentifier?
        let asset: String?
        let modified: Date?
    }

    var body: some View {
        if enabled && items.count > 1 {
            let candidates = ReviewPhotoCandidate.readingShortlist(items.map {
                photo($0).candidate(id: $0.id, event: "entry")
            })
            let byID = Dictionary(items.map { ($0.id, photo($0)) }, uniquingKeysWith: { first, _ in first })
            let sources = candidates.map { item in
                let photo = byID[item.id]
                return Source(candidate: item, saved: photo?.saved.map(ObjectIdentifier.init),
                              asset: photo?.asset?.localIdentifier, modified: photo?.asset?.modificationDate)
            }
            let selected = refined.flatMap { $0.sources == sources ? $0.ids : nil }
                ?? Set(ReviewPhotoCandidate.select(candidates, keepVoices: true))
            let picks = items.filter { selected.contains($0.id) }
            VStack(alignment: .leading, spacing: 4) {
                if picks.count < items.count {
                    Button {
                        expanded.toggle()
                    } label: {
                        HStack(spacing: 5) {
                            Text(expanded ? "收起照片" : "查看全部 \(items.count) 张照片")
                            Image(systemName: expanded ? "chevron.up" : "chevron.down")
                                .font(.caption2.weight(.semibold))
                        }
                        .font(.subheadline.weight(.medium))
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .accessibilityIdentifier("photo-selection-toggle")
                }
                content(expanded ? items : picks)
            }
            .task(id: phase == .active ? sources : [], priority: .utility) {
                guard phase == .active, refined?.sources != sources, candidates.count > 1,
                      candidates.contains(where: { !$0.voiced }) else { return }
                do {
                    try await Task.sleep(for: .milliseconds(250))
                    let inputs = candidates.compactMap { item in
                        byID[item.id].map { ReviewPhotoAnalysis.Input(item, photo: $0) }
                    }
                    let ids = try await ReviewPhotoAnalysis.shared.select(inputs, keepVoices: true)
                    try Task.checkCancellation()
                    refined = (sources, Set(ids))
                } catch { return }
            }
        } else {
            content(items)
        }
    }
}
