import CoreGraphics
import Foundation
import PDFKit
import Tesseract

enum PDFImport {
    struct Word {
        let text: String
        let box: CGRect
        var block = 0
        var line = 0
    }

    static func read(_ url: URL, title: String, progress: (String) -> Void) throws -> Book {
        guard let pdf = PDFDocument(url: url), !pdf.isLocked else { throw ParoluError("Ne eblas malfermi la PDF-dokumenton.") }
        let attributes = pdf.documentAttributes ?? [:]
        var book = Book(title: (attributes[PDFDocumentAttribute.titleAttribute] as? String)?.trimmed.nonEmpty ?? title,
                        author: attributes[PDFDocumentAttribute.authorAttribute] as? String ?? "", pdfPageCount: pdf.pageCount)
        var ocr: OCR?
        for index in 0..<pdf.pageCount {
            try Task.checkCancellation()
            guard let page = pdf.page(at: index) else { continue }
            progress("Legado de paĝo \(index + 1) / \(pdf.pageCount)")
            let paragraphs = try autoreleasepool {
                guard let reference = page.pageRef else { return [] as [String] }
                let nativeText = page.string?.trimmed ?? ""
                if !nativeText.isEmpty && !containsRaster(reference) {
                    return nativeText.lineNormalized.components(separatedBy: "\n\n")
                }
                progress("Rekonado de teksto · paĝo \(index + 1) / \(pdf.pageCount)")
                if ocr == nil { ocr = try OCR() }
                let (raster, pageToLayout) = try ocr!.recognize(reference)
                if nativeText.isEmpty { return rasterParagraphs(raster) }
                let native = nativeWords(on: page, applying: pageToLayout)
                if native.isEmpty { return [nativeText] + rasterParagraphs(raster) }
                let extra = raster.filter { word in
                    !native.contains { known in
                        let overlap = known.box.intersection(word.box)
                        if overlap.isNull { return false }
                        let nativeArea = known.box.width * known.box.height
                        let ocrArea = word.box.width * word.box.height
                        let coverage = overlap.width * overlap.height / max(1, min(nativeArea, ocrArea))
                        return coverage > 0.6 || (coverage > 0.15 && normalize(known.text) == normalize(word.text))
                    }
                }
                if extra.isEmpty { return nativeText.lineNormalized.components(separatedBy: "\n\n") }
                return mixedRows(native + extra, recognized: raster)
            }
            if !paragraphs.isEmpty {
                book.chapters.append(Chapter(title: "Paĝo \(index + 1)", paragraphs: paragraphs, page: index + 1))
            }
        }
        return book
    }

    private static func nativeWords(on page: PDFPage, applying pageToLayout: CGAffineTransform) -> [Word] {
        let text = page.string ?? ""
        let words = TextPipeline.regex(#"[^\s]+"#).matches(in: text, range: NSRange(location: 0, length: text.utf16.count))
        return words.compactMap { match in
            guard NSMaxRange(match.range) <= page.numberOfCharacters,
                  let selection = page.selection(for: match.range) else { return nil }
            let bounds = selection.bounds(for: page)
            guard !bounds.isEmpty else { return nil }
            return Word(text: text.slice(match.range), box: bounds.applying(pageToLayout))
        }
    }

    private static func rasterParagraphs(_ words: [Word]) -> [String] {
        var paragraphs = [String]()
        var previousBlock: Int?
        var previousLine: Int?
        for word in words {
            if word.block != previousBlock {
                paragraphs.append(word.text)
            } else {
                let separator = word.line == previousLine ? " " : "\n"
                paragraphs[paragraphs.count - 1] += separator + word.text
            }
            previousBlock = word.block
            previousLine = word.line
        }
        return paragraphs
    }

    static func mixedRows(_ words: [Word], recognized: [Word]) -> [String] {
        let heights = words.map(\.box.height).sorted()
        guard !heights.isEmpty else { return [] }
        let lineHeight = heights[heights.count / 2]
        let recognizedBlocks = Dictionary(grouping: recognized, by: \.block).values.map {
            $0.reduce(CGRect.null) { $0.union($1.box) }
        }

        func readRegion(_ region: [Word], depth: Int) -> [String] {
            guard region.count > 1, depth < 24 else { return rows(region) }
            func columns(_ pair: ([Word], [Word])?) -> [String]? {
                guard let (left, right) = pair else { return nil }
                let leftBounds = left.reduce(CGRect.null) { $0.union($1.box) }
                let rightBounds = right.reduce(CGRect.null) { $0.union($1.box) }
                guard min(leftBounds.maxY, rightBounds.maxY) > max(leftBounds.minY, rightBounds.minY) else { return nil }
                return readRegion(left, depth: depth + 1) + readRegion(right, depth: depth + 1)
            }
            let bounds = region.reduce(CGRect.null) { $0.union($1.box) }
            // Split on whitespace gutters before forming rows. A spanning heading can
            // prevent a column split until its horizontal band is separated.
            if let wide = columns(split(region, lower: \.box.minX, upper: \.box.maxX, minimumGap: max(12, lineHeight * 1.5))) {
                return wide
            }
            let blocks = recognizedBlocks.filter { $0.intersects(bounds) }
            let narrow = split(region, lower: \.box.minX, upper: \.box.maxX, minimumGap: max(4, lineHeight * 0.4)) { edge, next in
                // The native words and the OCR blocks may have different edges.
                for leftEdge in blocks.map(\.maxX) where leftEdge < next {
                    let cut = max(edge, leftEdge)
                    let leftBlocks = blocks.filter { $0.maxX <= cut }
                    let rightBlocks = blocks.filter { $0.minX > cut }
                    if leftBlocks.count + rightBlocks.count == blocks.count, leftBlocks.contains(where: { left in
                        rightBlocks.contains { right in min(left.maxY, right.maxY) > max(left.minY, right.minY) }
                    }) { return true }
                }
                return false
            }
            if let narrow {
                let ocrBounds = blocks.reduce(CGRect.null) { $0.union($1) }
                if let (bottom, top) = split(region, lower: \.box.minY, upper: \.box.maxY, minimumGap: 0,
                                             accepting: { edge, next in
                    if edge >= ocrBounds.maxY {
                        return spanningBand(narrow, lineHeight: lineHeight, aboveColumns: true) { $0.box.minY >= next }
                    }
                    if next <= ocrBounds.minY {
                        return spanningBand(narrow, lineHeight: lineHeight, aboveColumns: false) { $0.box.maxY <= edge }
                    }
                    return false
                }) {
                    return readRegion(top, depth: depth + 1) + readRegion(bottom, depth: depth + 1)
                }
                if let ordered = columns(narrow) { return ordered }
            }
            if let (bottom, top) = split(region, lower: \.box.minY, upper: \.box.maxY,
                                         minimumGap: lineHeight * 0.6) {
                return readRegion(top, depth: depth + 1) + readRegion(bottom, depth: depth + 1)
            }
            return rows(region)
        }
        return readRegion(words, depth: 0)
    }

    private static func spanningBand(_ columns: ([Word], [Word]), lineHeight: CGFloat, aboveColumns: Bool,
                                     inBand: (Word) -> Bool) -> Bool {
        let left = columns.0.filter(inBand)
        let right = columns.1.filter(inBand)
        guard !left.isEmpty, !right.isEmpty,
              let rightColumnStart = columns.1.filter({ !inBand($0) }).map(\.box.minX).min(),
              let leftColumnStart = columns.0.filter({ !inBand($0) }).map(\.box.minX).min(),
              let rightEdge = right.map(\.box.minX).min() else { return false }
        let lines = lineGroups(left + right)
        let crossing = lines.indices.filter { index in
            let line = lines[index]
            return line.contains { $0.box.minX < rightEdge } && line.contains { $0.box.minX >= rightEdge }
        }
        // A one-sided line between the heading and the OCR blocks belongs to the columns.
        guard aboveColumns ? crossing.last == lines.indices.last : crossing.first == lines.indices.first else { return false }
        return crossing.allSatisfy { index in
            let line = lines[index]
            let leftWords = line.filter { $0.box.minX < rightEdge }
            let rightWords = line.filter { $0.box.minX >= rightEdge }
            guard let start = leftWords.map(\.box.minX).min(), let end = leftWords.map(\.box.maxX).max(),
                  let rightStart = rightWords.map(\.box.minX).min() else { return false }
            // Partially recognized columns still align with the rest of the text.
            let alignment = max(3, lineHeight * 0.35)
            let centered = abs(start - leftColumnStart) > alignment || abs(rightStart - rightColumnStart) > alignment
            return line.contains { $0.box.height > lineHeight * 1.15 } || (centered && rightStart - end < lineHeight * 0.9)
        }
    }

    private static func split(_ words: [Word], lower: KeyPath<Word, CGFloat>, upper: KeyPath<Word, CGFloat>,
                              minimumGap: CGFloat, accepting: (CGFloat, CGFloat) -> Bool = { _, _ in true }) -> ([Word], [Word])? {
        let sorted = words.sorted { $0[keyPath: lower] < $1[keyPath: lower] }
        var edge = sorted[0][keyPath: upper]
        var largestGap = minimumGap
        var cut: Int?
        for index in sorted.indices.dropFirst() {
            let word = sorted[index]
            let next = word[keyPath: lower]
            let gap = next - edge
            if gap > largestGap && accepting(edge, next) {
                largestGap = gap
                cut = index
            }
            edge = max(edge, word[keyPath: upper])
        }
        guard let cut else { return nil }
        return (Array(sorted[..<cut]), Array(sorted[cut...]))
    }

    private static func rows(_ words: [Word]) -> [String] {
        lineGroups(words).map(lineText)
    }

    private static func lineText(_ words: [Word]) -> String {
        words.sorted { $0.box.minX < $1.box.minX }.map(\.text).joined(separator: " ")
    }

    private static func lineGroups(_ words: [Word]) -> [[Word]] {
        var lines = [[Word]]()
        for word in words.sorted(by: { $0.box.midY > $1.box.midY }) {
            if let last = lines.last?.first,
               abs(last.box.midY - word.box.midY) <= min(last.box.height, word.box.height) * 0.6 {
                lines[lines.count - 1].append(word)
            } else {
                lines.append([word])
            }
        }
        return lines
    }

    private static func normalize(_ text: String) -> String {
        text.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    private static func containsRaster(_ page: CGPDFPage) -> Bool {
        guard let pageDictionary = page.dictionary else { return false }
        var node: CGPDFDictionaryRef? = pageDictionary
        for _ in 0..<32 {
            guard let current = node else { break }
            var resources: CGPDFDictionaryRef?
            if CGPDFDictionaryGetDictionary(current, "Resources", &resources), let resources {
                if hasImage(resources, depth: 0) { return true }
            }
            node = nil
            _ = CGPDFDictionaryGetDictionary(current, "Parent", &node)
        }
        return false
    }

    private static func hasImage(_ resources: CGPDFDictionaryRef, depth: Int) -> Bool {
        guard depth < 16 else { return false }
        var objects: CGPDFDictionaryRef?
        guard CGPDFDictionaryGetDictionary(resources, "XObject", &objects), let objects else { return false }
        let result = UnsafeMutablePointer<(Bool, Int)>.allocate(capacity: 1)
        result.initialize(to: (false, depth))
        defer { result.deinitialize(count: 1); result.deallocate() }
        CGPDFDictionaryApplyFunction(objects, { _, value, user in
            guard let user else { return }
            let state = user.assumingMemoryBound(to: (Bool, Int).self)
            guard !state.pointee.0 else { return }
            var stream: CGPDFStreamRef?
            guard CGPDFObjectGetValue(value, .stream, &stream), let stream,
                  let properties = CGPDFStreamGetDictionary(stream) else { return }
            var subtype: UnsafePointer<CChar>?
            if CGPDFDictionaryGetName(properties, "Subtype", &subtype), let subtype, String(cString: subtype) == "Image" {
                state.pointee.0 = true
            } else {
                var nested: CGPDFDictionaryRef?
                if CGPDFDictionaryGetDictionary(properties, "Resources", &nested), let nested {
                    state.pointee.0 = PDFImport.hasImage(nested, depth: state.pointee.1 + 1)
                }
            }
        }, result)
        return result.pointee.0
    }

    private final class OCR {
        let handle: OpaquePointer
        init() throws {
            guard let data = Bundle.main.url(forResource: "epo", withExtension: "traineddata", subdirectory: "Runtime/tessdata"),
                  let engine = TessBaseAPICreate() else { throw ParoluError("Mankas la Esperanto-datumoj por tekstrekono.") }
            guard TessBaseAPIInit3(engine, data.deletingLastPathComponent().path, "epo") == 0 else {
                TessBaseAPIDelete(engine)
                throw ParoluError("Ne eblas ŝargi la Esperanto-datumojn por tekstrekono.")
            }
            handle = engine
            TessBaseAPISetPageSegMode(handle, PSM_AUTO)
        }
        deinit { TessBaseAPIDelete(handle) }

        func recognize(_ page: CGPDFPage) throws -> ([Word], CGAffineTransform) {
            let crop = page.getBoxRect(.cropBox).intersection(page.getBoxRect(.mediaBox))
            let size = page.rotationAngle % 180 == 0 ? crop.size : CGSize(width: crop.height, height: crop.width)
            guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0 else { throw ParoluError("La PDF-paĝo ne validas.") }
            let pageToLayout = page.getDrawingTransform(.cropBox, rect: CGRect(origin: .zero, size: size),
                                                        rotate: 0, preserveAspectRatio: true)
            let scale = min(3, sqrt(18_000_000 / (size.width * size.height)), 6500 / max(size.width, size.height))
            let width = max(1, Int((size.width * scale).rounded(.up)))
            let height = max(1, Int((size.height * scale).rounded(.up)))
            let pixelsPerPointX = CGFloat(width) / size.width
            let pixelsPerPointY = CGFloat(height) / size.height
            guard let image = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                        bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue),
                  let pixels = image.data else { throw ParoluError("Ne eblas bildigi la PDF-paĝon.") }
            let rect = CGRect(x: 0, y: 0, width: width, height: height)
            image.setFillColor(gray: 1, alpha: 1)
            image.fill(rect)
            // Scale the raster explicitly. The PDF transform positions and rotates the page in point space.
            image.scaleBy(x: pixelsPerPointX, y: pixelsPerPointY)
            image.concatenate(pageToLayout)
            image.drawPDFPage(page)
            TessBaseAPISetImage(handle, pixels.assumingMemoryBound(to: UInt8.self), Int32(width), Int32(height), 1, Int32(width))
            defer { TessBaseAPIClear(handle) }
            try Task.checkCancellation()
            guard TessBaseAPIRecognize(handle, nil) == 0 else { throw ParoluError("La tekstrekono malsukcesis.") }
            try Task.checkCancellation()
            guard let iterator = TessBaseAPIGetIterator(handle) else { return ([], pageToLayout) }
            defer { TessResultIteratorDelete(iterator) }
            let level = RIL_WORD
            var lines = [Word]()
            var block = 0
            var line = 0
            repeat {
                guard let position = TessResultIteratorGetPageIterator(iterator) else { continue }
                if TessPageIteratorIsAtBeginningOf(position, RIL_BLOCK) != 0 { block += 1 }
                if TessPageIteratorIsAtBeginningOf(position, RIL_TEXTLINE) != 0 { line += 1 }
                guard let output = TessResultIteratorGetUTF8Text(iterator, level) else { continue }
                let text = String(cString: output).trimmed
                TessDeleteText(output)
                guard !text.isEmpty else { continue }
                var (left, top, right, bottom): (Int32, Int32, Int32, Int32) = (0, 0, 0, 0)
                guard TessPageIteratorBoundingBox(position, level, &left, &top, &right, &bottom) != 0 else { continue }
                let rect = CGRect(x: CGFloat(left) / pixelsPerPointX, y: CGFloat(Int32(height) - bottom) / pixelsPerPointY,
                                  width: CGFloat(right - left) / pixelsPerPointX, height: CGFloat(bottom - top) / pixelsPerPointY)
                lines.append(Word(text: text, box: rect, block: block, line: line))
            } while TessResultIteratorNext(iterator, level) != 0
            return (lines, pageToLayout)
        }
    }
}
