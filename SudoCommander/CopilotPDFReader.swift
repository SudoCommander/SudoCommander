import CoreGraphics
import Foundation
import PDFKit
import Vision

/// Parse a verified in-memory snapshot. No file URL, web view, annotations,
/// embedded attachments or PDF actions are opened by the reader.
enum CopilotPDFReader {
    private static let pages = 200
    private static let recognitionPages = 30

    static func read(_ data: Data, ocr: Bool, into output: CopilotReadBuffer,
                     recognizePage: (CGImage) throws -> String = recognize) throws {
        guard let pdf = PDFDocument(data: data) else { throw CopilotReaderError.pdf }
        guard !pdf.isEncrypted, !pdf.isLocked, pdf.allowsCopying else { throw CopilotReaderError.protected }
        if pdf.pageCount > pages {
            output.warn(String(localized: "Only the first 200 PDF pages were checked."))
        }
        var attempts = 0
        for index in 0..<min(pages, pdf.pageCount) {
            try Task.checkCancellation()
            if output.full { output.truncated(); break }
            try autoreleasepool {
                guard let page = pdf.page(at: index) else {
                    output.warn(String(localized: "Some PDF pages could not be opened."))
                    return
                }
                if possibleCover(page) {
                    output.warn(String(localized: "Pages with annotations that may cover content were skipped."))
                    return
                }
                let number = index + 1
                if let text = page.string, !text.allSatisfy(\.isWhitespace) {
                    output.warn(String(localized: "The PDF text layer can contain invisible text. Check the excerpts before sending."))
                    output.add(String(localized: "Page \(number)"), text)
                    return
                }
                guard ocr else {
                    output.warn(String(localized: "Pages without text were skipped. Local OCR is off."))
                    return
                }
                guard attempts < recognitionPages else {
                    output.warn(String(localized: "Local OCR was limited to 30 pages without text."))
                    return
                }
                attempts += 1
                guard let image = image(of: page), let text = try? recognizePage(image), !text.isEmpty else {
                    try Task.checkCancellation()
                    output.warn(String(localized: "Local OCR could not read some pages."))
                    return
                }
                try Task.checkCancellation()
                output.warn(String(localized: "Check OCR excerpts against the original pages for recognition errors."))
                output.add(String(localized: "Page \(number) · OCR"), text)
            }
        }
    }

    // A black rectangle or a pending /Redact can cover text without removing
    // it. Core Graphics draws the page underneath annotations for OCR. Inspect
    // the raw dictionaries too, since PDFKit may omit unknown annotation types.
    private static func possibleCover(_ page: PDFPage) -> Bool {
        guard let dictionary = page.pageRef?.dictionary else { return true }
        guard CGPDFDictionaryGetObject(dictionary, "Annots", nil) else { return false }
        var annotations: CGPDFArrayRef?
        guard CGPDFDictionaryGetArray(dictionary, "Annots", &annotations), let annotations else { return true }
        let count = CGPDFArrayGetCount(annotations)
        guard count <= 4_096 else { return true }
        for index in 0..<count {
            var item: CGPDFDictionaryRef?
            var kind: UnsafePointer<CChar>?
            guard CGPDFArrayGetDictionary(annotations, index, &item), let item,
                  CGPDFDictionaryGetName(item, "Subtype", &kind), let kind, strcmp(kind, "Link") == 0,
                  !CGPDFDictionaryGetObject(item, "AP", nil) else { return true }
        }
        return false
    }

    private static func image(of page: PDFPage) -> CGImage? {
        guard let reference = page.pageRef else { return nil }
        let bounds = page.bounds(for: .cropBox)
        guard bounds.origin.x.isFinite, bounds.origin.y.isFinite, bounds.width.isFinite, bounds.height.isFinite,
              bounds.width >= 1, bounds.height >= 1, bounds.width <= 100_000, bounds.height <= 100_000 else { return nil }
        let scale = 2_048 / max(bounds.width, bounds.height)
        let width = max(1, Int((bounds.width * scale).rounded()))
        let height = max(1, Int((bounds.height * scale).rounded()))
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { return nil }
        let canvas = CGRect(x: 0, y: 0, width: width, height: height)
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(canvas)
        context.concatenate(reference.getDrawingTransform(.cropBox, rect: canvas, rotate: 0, preserveAspectRatio: true))
        context.drawPDFPage(reference)
        return context.makeImage()
    }

    private static func recognize(_ image: CGImage) throws -> String {
        try Task.checkCancellation()
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = ["de-DE", "en-US"]
        request.usesLanguageCorrection = true
        try VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
        return (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n")
    }
}
