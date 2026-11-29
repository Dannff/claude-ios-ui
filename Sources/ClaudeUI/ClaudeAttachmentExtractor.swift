import Compression
import Foundation

public enum ClaudeAttachmentExtractor {
    public static let maxExtractedCharacters = 96_000

    public static func extractTextFromArchiveOrData(
        _ data: Data, fileName: String
    ) -> (mimeType: String, text: String)? {
        let ext = (fileName as NSString).pathExtension.lowercased()

        // 1. Check ZIP-based formats (.docx, .xlsx, .pptx, .epub, .zip, .jar)
        if data.count >= 4, data[data.startIndex] == 0x50, data[data.startIndex + 1] == 0x4B {
            if let zipText = extractFromZipContainer(data: data, fileExtension: ext), !zipText.isEmpty {
                return (mimeTypeForExtension(ext), truncateText(zipText))
            }
        }

        // 2. HTML files: include readable text plus raw source when compact
        if ext == "html" || ext == "htm" || ext == "xhtml" {
            if let raw = decodePlainString(data) {
                let readable = ClaudeDuckDuckGoSearch.extractReadableWebpage(
                    from: raw, fallbackTitle: fileName, limit: 32_000)
                let combined =
                    raw.count <= 32_000
                    ? raw
                    : "Title: \(readable.title)\n\n\(readable.excerpt)"
                return ("text/html", truncateText(combined))
            }
        }

        // 3. Plain text / source code / JSON / CSV / XML / YAML / Markdown / Logs
        if let decoded = decodePlainString(data), !looksLikeBinaryGarbage(decoded) {
            return (mimeTypeForExtension(ext), truncateText(decoded))
        }

        return nil
    }

    public static func decodePlainString(_ data: Data) -> String? {
        let slice = Data(data.prefix(256_000))
        if let utf8 = String(data: slice, encoding: .utf8) { return utf8 }
        if let utf16 = String(data: slice, encoding: .utf16) { return utf16 }
        if let latin = String(data: slice, encoding: .isoLatin1) { return latin }
        return nil
    }

    public static func truncateText(_ text: String, maxCharacters: Int = maxExtractedCharacters) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > maxCharacters else { return trimmed }
        return String(trimmed.prefix(maxCharacters)) + "\n\n[… File truncated at \(maxCharacters) characters …]"
    }

    public static func formatByteCount(_ bytes: Int) -> String {
        if bytes < 1024 { return "\(bytes) B" }
        let kb = Double(bytes) / 1024.0
        if kb < 1024 { return String(format: "%.1f KB", kb) }
        return String(format: "%.1f MB", kb / 1024.0)
    }

    public static func mimeTypeForExtension(_ ext: String) -> String {
        switch ext {
        case "pdf": "application/pdf"
        case "json": "application/json"
        case "csv": "text/csv"
        case "tsv": "text/tab-separated-values"
        case "md", "markdown": "text/markdown"
        case "html", "htm": "text/html"
        case "xml", "svg": "application/xml"
        case "docx": "application/vnd.openxmlformats-officedocument.wordprocessingml.document"
        case "xlsx": "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"
        case "pptx": "application/vnd.openxmlformats-officedocument.presentationml.presentation"
        case "zip": "application/zip"
        default: "text/plain"
        }
    }

    private static func looksLikeBinaryGarbage(_ text: String) -> Bool {
        let sample = text.prefix(2048)
        guard !sample.isEmpty else { return true }
        var controlCount = 0
        for scalar in sample.unicodeScalars {
            if scalar.value == 0 { return true }
            if scalar.value < 32 && scalar.value != 9 && scalar.value != 10 && scalar.value != 13 {
                controlCount += 1
            }
        }
        return Double(controlCount) / Double(sample.count) > 0.08
    }

    // MARK: - Lightweight Pure-Swift ZIP + Deflate Extractor (.docx, .xlsx, .pptx, .zip)

    public static func extractFromZipContainer(data: Data, fileExtension: String) -> String? {
        let entries = readZipEntries(from: data, maxEntries: 40)
        guard !entries.isEmpty else { return nil }

        if fileExtension == "docx" {
            if let docEntry = entries.first(where: { $0.name == "word/document.xml" }),
                let xml = decodePlainString(docEntry.data)
            {
                return extractOpenXMLText(xml, paragraphTag: "w:p")
            }
        }

        if fileExtension == "xlsx" {
            var parts: [String] = []
            if let shared = entries.first(where: { $0.name == "xl/sharedStrings.xml" }),
                let xml = decodePlainString(shared.data)
            {
                let text = extractOpenXMLText(xml, paragraphTag: "si")
                if !text.isEmpty { parts.append("Shared Strings:\n" + text) }
            }
            for sheet in entries where sheet.name.hasPrefix("xl/worksheets/sheet") && sheet.name.hasSuffix(".xml") {
                if let xml = decodePlainString(sheet.data) {
                    let values = extractNumericOrInlineCells(xml)
                    if !values.isEmpty { parts.append("Sheet (\(sheet.name)):\n" + values) }
                }
            }
            if !parts.isEmpty { return parts.joined(separator: "\n\n") }
        }

        if fileExtension == "pptx" {
            var slides: [String] = []
            let slideEntries = entries.filter {
                $0.name.hasPrefix("ppt/slides/slide") && $0.name.hasSuffix(".xml")
            }.sorted { $0.name < $1.name }
            for (idx, slide) in slideEntries.enumerated() {
                if let xml = decodePlainString(slide.data) {
                    let text = extractOpenXMLText(xml, paragraphTag: "a:p")
                    if !text.isEmpty { slides.append("--- Slide \(idx + 1) ---\n\(text)") }
                }
            }
            if !slides.isEmpty { return slides.joined(separator: "\n\n") }
        }

        // Generic .zip / archive of code or text files
        var sections: [String] = []
        var totalChars = 0
        for entry in entries {
            guard !entry.name.hasSuffix("/"), !entry.name.contains("__MACOSX/") else { continue }
            guard let text = decodePlainString(entry.data), !looksLikeBinaryGarbage(text) else { continue }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let snippet = String(trimmed.prefix(12_000))
            sections.append("--- Archive Entry: \(entry.name) ---\n\(snippet)")
            totalChars += snippet.count
            if totalChars >= maxExtractedCharacters { break }
        }
        return sections.isEmpty ? nil : sections.joined(separator: "\n\n")
    }

    private struct ZipEntry {
        let name: String
        let data: Data
    }

    private static func readZipEntries(from archive: Data, maxEntries: Int) -> [ZipEntry] {
        var results: [ZipEntry] = []
        let bytes = [UInt8](archive)
        let count = bytes.count
        var offset = 0

        while offset + 30 <= count && results.count < maxEntries {
            guard bytes[offset] == 0x50, bytes[offset + 1] == 0x4B,
                bytes[offset + 2] == 0x03, bytes[offset + 3] == 0x04
            else { break }

            let flags = UInt16(bytes[offset + 6]) | (UInt16(bytes[offset + 7]) << 8)
            // Data descriptor bit (bit 3) without known sizes in local header: fall back to central directory
            if (flags & 0x0008) != 0 {
                return readZipEntriesViaCentralDirectory(bytes: bytes, maxEntries: maxEntries)
            }

            let method = UInt16(bytes[offset + 8]) | (UInt16(bytes[offset + 9]) << 8)
            let compSize = Int(readUInt32LE(bytes, offset + 18))
            let uncompSize = Int(readUInt32LE(bytes, offset + 22))
            let nameLen = Int(UInt16(bytes[offset + 26]) | (UInt16(bytes[offset + 27]) << 8))
            let extraLen = Int(UInt16(bytes[offset + 28]) | (UInt16(bytes[offset + 29]) << 8))

            let nameStart = offset + 30
            let dataStart = nameStart + nameLen + extraLen
            let dataEnd = dataStart + compSize
            guard nameStart + nameLen <= count, dataEnd <= count, compSize >= 0 else { break }

            let name = String(bytes: bytes[nameStart..<(nameStart + nameLen)], encoding: .utf8) ?? ""
            if !name.hasSuffix("/"), uncompSize <= 2_000_000 {
                let slice = Data(bytes[dataStart..<dataEnd])
                if method == 0 {
                    results.append(ZipEntry(name: name, data: slice))
                } else if method == 8, let inflated = inflateRawDeflate(slice, expectedSize: max(uncompSize, 4096)) {
                    results.append(ZipEntry(name: name, data: inflated))
                }
            }
            offset = dataEnd
        }

        if results.isEmpty {
            return readZipEntriesViaCentralDirectory(bytes: bytes, maxEntries: maxEntries)
        }
        return results
    }

    private static func readZipEntriesViaCentralDirectory(bytes: [UInt8], maxEntries: Int) -> [ZipEntry] {
        let count = bytes.count
        guard count >= 22 else { return [] }
        let minSearch = max(0, count - 65_557)
        var eocdOffset = -1
        for i in stride(from: count - 22, through: minSearch, by: -1) {
            if bytes[i] == 0x50, bytes[i + 1] == 0x4B, bytes[i + 2] == 0x05, bytes[i + 3] == 0x06 {
                eocdOffset = i
                break
            }
        }
        guard eocdOffset >= 0 else { return [] }
        let cdSize = Int(readUInt32LE(bytes, eocdOffset + 12))
        let cdOffset = Int(readUInt32LE(bytes, eocdOffset + 16))
        guard cdOffset >= 0, cdOffset + cdSize <= count else { return [] }

        var results: [ZipEntry] = []
        var pos = cdOffset
        while pos + 46 <= cdOffset + cdSize && results.count < maxEntries {
            guard bytes[pos] == 0x50, bytes[pos + 1] == 0x4B, bytes[pos + 2] == 0x01, bytes[pos + 3] == 0x02 else {
                break
            }
            let method = UInt16(bytes[pos + 10]) | (UInt16(bytes[pos + 11]) << 8)
            let compSize = Int(readUInt32LE(bytes, pos + 20))
            let uncompSize = Int(readUInt32LE(bytes, pos + 24))
            let nameLen = Int(UInt16(bytes[pos + 28]) | (UInt16(bytes[pos + 29]) << 8))
            let extraLen = Int(UInt16(bytes[pos + 30]) | (UInt16(bytes[pos + 31]) << 8))
            let commentLen = Int(UInt16(bytes[pos + 32]) | (UInt16(bytes[pos + 33]) << 8))
            let localHeaderOffset = Int(readUInt32LE(bytes, pos + 42))

            let nameStart = pos + 46
            guard nameStart + nameLen <= count else { break }
            let name = String(bytes: bytes[nameStart..<(nameStart + nameLen)], encoding: .utf8) ?? ""

            if !name.hasSuffix("/"), uncompSize <= 2_000_000, localHeaderOffset + 30 <= count {
                let lNameLen = Int(
                    UInt16(bytes[localHeaderOffset + 26]) | (UInt16(bytes[localHeaderOffset + 27]) << 8))
                let lExtraLen = Int(
                    UInt16(bytes[localHeaderOffset + 28]) | (UInt16(bytes[localHeaderOffset + 29]) << 8))
                let dataStart = localHeaderOffset + 30 + lNameLen + lExtraLen
                let dataEnd = dataStart + compSize
                if dataStart >= 0, dataEnd <= count {
                    let slice = Data(bytes[dataStart..<dataEnd])
                    if method == 0 {
                        results.append(ZipEntry(name: name, data: slice))
                    } else if method == 8,
                        let inflated = inflateRawDeflate(slice, expectedSize: max(uncompSize, 4096))
                    {
                        results.append(ZipEntry(name: name, data: inflated))
                    }
                }
            }
            pos = nameStart + nameLen + extraLen + commentLen
        }
        return results
    }

    private static func inflateRawDeflate(_ compressed: Data, expectedSize: Int) -> Data? {
        guard !compressed.isEmpty else { return Data() }
        let cap = min(max(expectedSize + 1024, compressed.count * 4), 2_500_000)
        var destination = Data(count: cap)
        let decodedCount = destination.withUnsafeMutableBytes { dstPtr -> Int in
            compressed.withUnsafeBytes { srcPtr -> Int in
                guard let dstBase = dstPtr.bindMemory(to: UInt8.self).baseAddress,
                    let srcBase = srcPtr.bindMemory(to: UInt8.self).baseAddress
                else { return 0 }
                return compression_decode_buffer(
                    dstBase, cap, srcBase, compressed.count, nil, COMPRESSION_ZLIB)
            }
        }
        guard decodedCount > 0 else { return nil }
        destination.count = decodedCount
        return destination
    }

    private static func readUInt32LE(_ bytes: [UInt8], _ offset: Int) -> UInt32 {
        UInt32(bytes[offset])
            | (UInt32(bytes[offset + 1]) << 8)
            | (UInt32(bytes[offset + 2]) << 16)
            | (UInt32(bytes[offset + 3]) << 24)
    }

    private static func extractOpenXMLText(_ xml: String, paragraphTag: String) -> String {
        let withBreaks = xml.replacingOccurrences(
            of: "</\(paragraphTag)>", with: "\n", options: .caseInsensitive)
        let stripped = withBreaks.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
        return ClaudeDuckDuckGoSearch.decodeHTMLEntities(stripped)
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
    }

    private static func extractNumericOrInlineCells(_ xml: String) -> String {
        let withRows = xml.replacingOccurrences(of: "</row>", with: "\n", options: .caseInsensitive)
            .replacingOccurrences(of: "</c>", with: "\t", options: .caseInsensitive)
        let stripped = withRows.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
        return ClaudeDuckDuckGoSearch.decodeHTMLEntities(stripped)
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
    }
}

#if canImport(UIKit)
    import PDFKit
    import UIKit
    import Vision

    extension ClaudeAttachmentExtractor {
        public static func loadFileURL(_ url: URL) async -> ClaudeAttachmentPayload? {
            let accessed = url.startAccessingSecurityScopedResource()
            defer { if accessed { url.stopAccessingSecurityScopedResource() } }

            var coordinatorError: NSError?
            var loadedData: Data?
            let coordinator = NSFileCoordinator()
            coordinator.coordinate(readingItemAt: url, options: .withoutChanges, error: &coordinatorError) { coordURL in
                loadedData = try? Data(contentsOf: coordURL)
            }
            if loadedData == nil {
                loadedData = try? Data(contentsOf: url)
            }
            guard let data = loadedData, !data.isEmpty else { return nil }
            return await payloadFromData(data, fileName: url.lastPathComponent)
        }

        public static func payloadFromData(_ data: Data, fileName: String) async -> ClaudeAttachmentPayload? {
            let ext = (fileName as NSString).pathExtension.lowercased()

            // 1. PDF Document extraction via PDFKit
            if ext == "pdf" || (data.count >= 4 && String(data: data.prefix(4), encoding: .ascii) == "%PDF") {
                if let pdf = PDFDocument(data: data) {
                    var pages: [String] = []
                    var total = 0
                    for idx in 0..<pdf.pageCount {
                        if let pageText = pdf.page(at: idx)?.string?.trimmingCharacters(in: .whitespacesAndNewlines),
                            !pageText.isEmpty
                        {
                            pages.append("--- Page \(idx + 1) of \(pdf.pageCount) ---\n\(pageText)")
                            total += pageText.count
                            if total >= maxExtractedCharacters { break }
                        }
                    }
                    let combined =
                        pages.isEmpty
                        ? "[Scanned PDF with \(pdf.pageCount) page(s) and no embedded selectable text layer.]"
                        : truncateText(pages.joined(separator: "\n\n"))
                    return ClaudeAttachmentPayload(
                        fileName: fileName, kind: .textFile, mimeType: "application/pdf",
                        textContent: combined, byteCount: data.count)
                }
            }

            // 2. RTF / RTFD Document extraction
            if ext == "rtf",
                let attr = try? NSAttributedString(
                    data: data,
                    options: [.documentType: NSAttributedString.DocumentType.rtf],
                    documentAttributes: nil)
            {
                let text = truncateText(attr.string)
                if !text.isEmpty {
                    return ClaudeAttachmentPayload(
                        fileName: fileName, kind: .textFile, mimeType: "application/rtf",
                        textContent: text, byteCount: data.count)
                }
            }

            // 3. Image data (JPEG, PNG, HEIC, WebP, GIF, BMP, TIFF)
            let imageExtensions: Set<String> = ["jpg", "jpeg", "png", "heic", "heif", "webp", "gif", "bmp", "tiff"]
            if imageExtensions.contains(ext) || (!["svg", "xml", "html"].contains(ext) && UIImage(data: data) != nil) {
                if let image = UIImage(data: data) {
                    return await encodeImagePayload(image, fileName: fileName)
                }
            }

            // 4. ZIP / DOCX / XLSX / PPTX / Source Code / JSON / CSV / Markdown / Plain Text
            if let extracted = extractTextFromArchiveOrData(data, fileName: fileName) {
                return ClaudeAttachmentPayload(
                    fileName: fileName, kind: .textFile, mimeType: extracted.mimeType,
                    textContent: extracted.text, byteCount: data.count)
            }

            return nil
        }

        public static func encodeImagePayload(_ image: UIImage, fileName: String) async -> ClaudeAttachmentPayload? {
            let maxDimension: CGFloat = 1280
            let size = image.size
            guard size.width > 0, size.height > 0 else { return nil }
            let scale = min(1.0, maxDimension / max(size.width, size.height))
            let targetSize = CGSize(
                width: max(1, round(size.width * scale)),
                height: max(1, round(size.height * scale)))
            let format = UIGraphicsImageRendererFormat.default()
            format.scale = 1.0
            let renderer = UIGraphicsImageRenderer(size: targetSize, format: format)
            let resized = renderer.image { _ in
                image.draw(in: CGRect(origin: .zero, size: targetSize))
            }
            guard let jpeg = resized.jpegData(compressionQuality: 0.84) else { return nil }
            let ocr = await recognizeTextInImage(resized)
            let ratio = Double(targetSize.width / max(1, targetSize.height))
            return ClaudeAttachmentPayload(
                fileName: fileName, kind: .image, mimeType: "image/jpeg",
                base64Data: jpeg.base64EncodedString(), ocrText: ocr,
                aspectRatio: ratio, byteCount: jpeg.count)
        }

        public static func recognizeTextInImage(_ image: UIImage) async -> String {
            guard let cgImage = image.cgImage else { return "" }
            return await Task.detached(priority: .userInitiated) {
                let request = VNRecognizeTextRequest()
                request.recognitionLevel = .accurate
                request.usesLanguageCorrection = true
                let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
                try? handler.perform([request])
                let lines = (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }
                return String(lines.joined(separator: "\n").prefix(12_000))
            }.value
        }
    }
#endif
