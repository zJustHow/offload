import Foundation
import Vision

/// On-device text recognition with Vision (Simplified Chinese and English).
public enum OCR {
    /// Returns the text recognized in encoded image data (JPEG/PNG), one line per text observation, top to bottom.
    public static func recognize(imageData: Data) throws -> String { try recognize(handler: VNImageRequestHandler(data: imageData)) }

    /// Returns the text recognized in an image file.
    public static func recognize(url: URL) throws -> String { try recognize(handler: VNImageRequestHandler(url: url)) }

    private static func recognize(handler: VNImageRequestHandler) throws -> String {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        request.recognitionLanguages = ["zh-Hans", "en-US"]
        try handler.perform([request])
        // Vision uses a bottom-left origin, so descending midY gives top-to-bottom reading order.
        let observations = (request.results ?? []).sorted { $0.boundingBox.midY > $1.boundingBox.midY }
        return observations.compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n")
    }
}
