import Photos
import Vision
import UIKit

// Keep synchronous thumbnail decoding and Vision inference off the UI actor and serial.
actor ReviewPhotoAnalysis {
    static let shared = ReviewPhotoAnalysis()

    struct Input: Sendable {
        let candidate: ReviewPhotoCandidate
        let saved: Data?
        let asset: PHAsset?
    }

    func select(_ inputs: [Input]) throws -> [String] {
        var prints: [String: VNFeaturePrintObservation] = [:]
        var updated = [ReviewPhotoCandidate]()
        for input in inputs {
            try Task.checkCancellation()
            var candidate = input.candidate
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
        return ReviewPhotoCandidate.select(updated) { a, b in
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
