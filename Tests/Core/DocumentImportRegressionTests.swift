import CoreGraphics
import CoreText
import PDFKit
import XCTest
@testable import Parolu

final class DocumentImportRegressionTests: XCTestCase {
    func testOfficeImportPreservesParagraphOwnershipAndWordSeparators() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let docx = try archive("nested.docx", part: "word/document.xml", in: directory, xml: """
        <w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main"
                    xmlns:v="urn:schemas-microsoft-com:vml"
                    xmlns:wps="http://schemas.microsoft.com/office/word/2010/wordprocessingShape"
                    xmlns:mc="http://schemas.openxmlformats.org/markup-compatibility/2006">
          <w:body>
            <w:p><w:r><w:t xml:space="preserve">Jen </w:t></w:r>
              <w:r><mc:AlternateContent>
                <mc:Choice Requires="wps"><w:drawing><wps:txbx><w:txbxContent>
                  <w:p><w:pPr><w:outlineLvl w:val="0"/></w:pPr><w:r><w:t>En la skatolo.</w:t></w:r></w:p>
                </w:txbxContent></wps:txbx></w:drawing></mc:Choice>
                <mc:Fallback><w:pict><v:shape><v:textbox><w:txbxContent>
                  <w:p><w:r><w:t>En la skatolo.</w:t></w:r></w:p>
                </w:txbxContent></v:textbox></v:shape></w:pict></mc:Fallback>
              </mc:AlternateContent></w:r>
              <w:r><w:t>la ekstera frazo.</w:t></w:r>
            </w:p>
            <w:p><w:r><w:t>En la skatolo.</w:t></w:r>
              <mc:AlternateContent><mc:Choice Requires="wps"><w:r><w:tab/></w:r></mc:Choice></mc:AlternateContent>
              <w:r><w:t>Denove.</w:t></w:r>
            </w:p>
            <mc:AlternateContent>
              <mc:Choice Requires="wps"><w:p><w:pPr><w:tabs><w:tab w:val="left" w:pos="360"/></w:tabs></w:pPr></w:p></mc:Choice>
              <mc:Fallback><w:p><w:r><w:t>Rezerva frazo.</w:t></w:r></w:p></mc:Fallback>
            </mc:AlternateContent>
          </w:body>
        </w:document>
        """)
        let word = try await DocumentImporter.read(docx)
        XCTAssertEqual(word.chapters.map(\.paragraphs), [
            ["Jen la ekstera frazo."], ["En la skatolo.", "En la skatolo. Denove.", "Rezerva frazo."]
        ])
        XCTAssertEqual(ReadingMap(word).text, "Jen la ekstera frazo.\n\nEn la skatolo.\n\nEn la skatolo. Denove.\n\nRezerva frazo.")

        let odt = try archive("separators.odt", part: "content.xml", in: directory, xml: """
        <office:document-content xmlns:office="urn:oasis:names:tc:opendocument:xmlns:office:1.0"
                                 xmlns:text="urn:oasis:names:tc:opendocument:xmlns:text:1.0">
          <office:body><office:text>
            <text:h text:outline-level="1">Unua<text:s/>sekcio</text:h>
            <text:p>Saluton<text:tab/><text:span>amikoj<text:s text:c="3"/>kaj</text:span><text:line-break/>fratoj!</text:p>
          </office:text></office:body>
        </office:document-content>
        """)
        let openDocument = try await DocumentImporter.read(odt)
        XCTAssertEqual(ReadingMap(openDocument).text, "Unua sekcio\n\nSaluton amikoj kaj fratoj!")
    }

    func testMixedPDFReadsWholeColumnsAndKeepsNativeAndRasterOnlyPages() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".pdf")
        defer { try? FileManager.default.removeItem(at: url) }
        let consumer = try XCTUnwrap(CGDataConsumer(url: url as CFURL))
        var page = CGRect(x: 0, y: 0, width: 610, height: 750)
        let pdf = try XCTUnwrap(CGContext(consumer: consumer, mediaBox: &page, nil))
        let raster = try rasterText(["Dua linio.", "Plia linio."])
        let imageBounds = CGRect(x: 42, y: 465, width: 225, height: 80)

        pdf.beginPDFPage(nil)
        draw("Dokumento kun du kolumnoj por legado", in: pdf, at: CGPoint(x: 42, y: 682), size: 23)
        draw("Unua linio.", in: pdf, at: CGPoint(x: 42, y: 575))
        pdf.draw(raster, in: imageBounds)
        draw("Tria linio.", in: pdf, at: CGPoint(x: 42, y: 437))
        draw("Kvara linio.", in: pdf, at: CGPoint(x: 345, y: 575))
        draw("Kvina linio.", in: pdf, at: CGPoint(x: 345, y: 513))
        draw("Sesa linio.", in: pdf, at: CGPoint(x: 345, y: 437))
        pdf.endPDFPage()
        pdf.beginPDFPage(nil)
        draw("Unua linio.", in: pdf, at: CGPoint(x: 42, y: 565))
        pdf.endPDFPage()
        pdf.beginPDFPage(nil)
        pdf.draw(raster, in: imageBounds)
        pdf.endPDFPage()
        pdf.closePDF()

        let document = try XCTUnwrap(PDFDocument(url: url))
        let first = try XCTUnwrap(document.page(at: 0))
        let native = try XCTUnwrap(first.string)
        XCTAssertTrue(native.contains("Unua linio."), native)
        XCTAssertTrue(native.contains("Sesa linio."), native)
        XCTAssertFalse(native.contains("Dua linio."), native)
        let book = try await DocumentImporter.read(url)
        XCTAssertEqual(book.chapters.map(\.page), [1, 2, 3])
        let expected = [
            ["Dokumento kun du kolumnoj por legado", "Unua linio.", "Dua linio.", "Plia linio.",
             "Tria linio.", "Kvara linio.", "Kvina linio.", "Sesa linio."],
            ["Unua linio."], ["Dua linio.", "Plia linio."]
        ]
        for (page, (chapter, sentences)) in zip(book.chapters, expected).enumerated() {
            let actual = ReadingMap(Book(chapters: [chapter])).sentences.map(\.text)
            if page == 0, actual != sentences, let reference = first.pageRef {
                let box = first.bounds(for: .cropBox)
                print("XCTAssert PDF geometry: crop \(box), Core Graphics crop \(reference.getBoxRect(.cropBox))")
                for match in TextPipeline.regex(#"[^\s]+"#).matches(in: native, range: NSRange(location: 0, length: native.utf16.count)) {
                    if NSMaxRange(match.range) <= first.numberOfCharacters, let selection = first.selection(for: match.range) {
                        print("XCTAssert PDF selection \(native.slice(match.range)): \(selection.bounds(for: first))")
                    }
                }
                let words = PDFImport.nativeWords(on: first, in: box)
                let rasterWords = (try? PDFImport.OCR().recognize(reference, size: box.size)) ?? []
                for (origin, examples) in [("native", words), ("OCR", rasterWords)] {
                    for word in examples {
                        print("XCTAssert PDF \(origin) word \(word.text): \(word.box)")
                    }
                }
            }
            XCTAssertEqual(actual.count, sentences.count, "PDF page \(page + 1): \(actual.joined(separator: " | "))")
            for (index, (read, wanted)) in zip(actual, sentences).enumerated() {
                XCTAssertEqual(read, wanted, "PDF page \(page + 1), reading unit \(index + 1)")
            }
        }
        XCTAssertEqual(ReadingMap(book).sentences.map(\.text), expected.flatMap { $0 })
    }

    func testMixedPDFLayoutUsesOCRBlocksForANarrowGutter() {
        func word(_ text: String, x: CGFloat, y: CGFloat, width: CGFloat = 65, height: CGFloat = 14, block: Int = 0) -> PDFImport.Word {
            PDFImport.Word(text: text, box: CGRect(x: x, y: y, width: width, height: height), block: block)
        }
        let nativeTop = word("Unua", x: 40, y: 160)
        let nativeBottom = word("Kvara", x: 123, y: 140)
        let leftBottom = word("Dua", x: 40, y: 140, block: 1)
        let rightTop = word("Tria", x: 123, y: 160, block: 2)
        let recognized = [
            word("Unua", x: 40, y: 160, width: 76, block: 1), leftBottom,
            rightTop, word("Kvara", x: 121, y: 140, block: 2)
        ]
        let body = [nativeTop, nativeBottom, leftBottom, rightTop]
        let heading = [
            word("Antaŭparolo", x: 40, y: 203),
            word("Komuna", x: 40, y: 180, height: 18), word("titolo", x: 123, y: 180, height: 18)
        ]
        XCTAssertEqual(PDFImport.mixedRows(heading + body, recognized: recognized),
                       ["Antaŭparolo", "Komuna titolo", "Unua", "Dua", "Tria", "Kvara"])
        let aligned = [word("Supra maldekstra", x: 40, y: 210), word("Supra dekstra", x: 123, y: 210)]
        XCTAssertEqual(PDFImport.mixedRows(aligned + body, recognized: recognized),
                       ["Supra maldekstra", "Unua", "Dua", "Supra dekstra", "Tria", "Kvara"])
        let upperHeading = [
            word("Antaŭparolo", x: 40, y: 250),
            word("Komuna", x: 40, y: 225, height: 18), word("titolo", x: 123, y: 225, height: 18)
        ]
        let earlyRight = word("Komenco dekstre", x: 123, y: 197)
        XCTAssertEqual(PDFImport.mixedRows(upperHeading + [earlyRight] + body, recognized: recognized),
                       ["Antaŭparolo", "Komuna titolo", "Unua", "Dua", "Komenco dekstre", "Tria", "Kvara"])
    }

    private func archive(_ name: String, part: String, in directory: URL, xml: String) throws -> URL {
        let file = directory.appendingPathComponent(name)
        let content = directory.appendingPathComponent(part)
        try FileManager.default.createDirectory(at: content.deletingLastPathComponent(), withIntermediateDirectories: true)
        try xml.write(to: content, atomically: true, encoding: .utf8)
        let zip = Process()
        zip.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        zip.currentDirectoryURL = directory
        zip.arguments = ["-q", file.path, part]
        try zip.run()
        zip.waitUntilExit()
        XCTAssertEqual(zip.terminationStatus, 0)
        return file
    }

    private func draw(_ text: String, in context: CGContext, at position: CGPoint, size: CGFloat = 20) {
        let font = CTFontCreateWithName("Helvetica" as CFString, size, nil)
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): font
        ]))
        context.textMatrix = .identity
        context.textPosition = position
        CTLineDraw(line, context)
    }

    private func rasterText(_ lines: [String]) throws -> CGImage {
        let bitmap = try XCTUnwrap(CGContext(data: nil, width: 450, height: 160, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue))
        bitmap.setFillColor(gray: 1, alpha: 1)
        bitmap.fill(CGRect(x: 0, y: 0, width: 450, height: 160))
        bitmap.setFillColor(gray: 0, alpha: 1)
        for (index, line) in lines.enumerated() {
            draw(line, in: bitmap, at: CGPoint(x: 8, y: 106 - 65 * index), size: 40)
        }
        return try XCTUnwrap(bitmap.makeImage())
    }
}
