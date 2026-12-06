import Foundation
#if os(macOS)
import AppKit
#else
import UIKit
#endif

enum RTFImport {
    // Foundation decodes text and ANSI code pages; paragraph controls retain Word outline metadata.
    static func read(_ data: Data, title: String) throws -> Book {
        let rtf = String(decoding: data.map(UInt16.init), as: UTF16.self)
        let styles = TextPipeline.regex(#"\{\\s(-?\d+)\b[^{}]*?\\outlinelevel([0-9])\b"#)
        var outline = [Int: Int]()
        for match in styles.matches(in: rtf, range: NSRange(location: 0, length: rtf.utf16.count)) {
            if let style = Int(rtf.slice(match.range(at: 1))), let level = Int(rtf.slice(match.range(at: 2))) {
                outline[style] = level < 9 ? level + 1 : 0
            }
        }

        let marker = "PAROLU" + UUID().uuidString.replacingOccurrences(of: "-", with: "") + "OUTLINE"
        let controls = TextPipeline.regex(#"\\([a-z]+)(-?\d+)? ?|\\[^a-z]|[{}]"#)
        let matches = controls.matches(in: rtf, range: NSRange(location: 0, length: rtf.utf16.count))
        var depth = 0
        var style = 0
        var direct: Int?
        var ignoreBinaryUntil = 0
        let decorated = NSMutableString(string: rtf)
        var adjustments = [(Int, Int)]()
        for match in matches {
            try Task.checkCancellation()
            if match.range.location < ignoreBinaryUntil { continue }
            let value = rtf.slice(match.range)
            if value == "{" { depth += 1; continue }
            if value == "}" {
                if depth == 1 { adjustments.append((match.range.location, direct ?? outline[style] ?? 0)) }
                depth -= 1
                continue
            }
            guard match.range(at: 1).location != NSNotFound else { continue }
            let word = rtf.slice(match.range(at: 1))
            let parameter = match.range(at: 2).location == NSNotFound ? nil : Int(rtf.slice(match.range(at: 2)))
            if word == "bin" {
                let content = NSMaxRange(match.range)
                guard let parameter, parameter >= 0, parameter <= rtf.utf16.count - content else {
                    throw ParoluError("La binara enhavo de la RTF-dokumento ne validas.")
                }
                ignoreBinaryUntil = content + parameter
            }
            guard depth == 1 else { continue }
            switch word {
            case "pard": style = 0; direct = nil
            case "s": style = parameter ?? 0
            case "outlinelevel": direct = parameter.flatMap { (0...8).contains($0) ? $0 + 1 : 0 }
            case "par": adjustments.append((match.range.location, direct ?? outline[style] ?? 0))
            default: break
            }
        }
        for (index, level) in adjustments.reversed() where level > 0 {
            decorated.insert("{\(marker)\(level)}", at: index)
        }
        let bytes = Data((decorated as String).utf16.map(UInt8.init(truncatingIfNeeded:)))
        let plain = try NSAttributedString(data: bytes, options: [.documentType: NSAttributedString.DocumentType.rtf], documentAttributes: nil).string
        let blocks = plain.lineNormalized.components(separatedBy: "\n").map { line -> (String, Int) in
            guard let start = line.range(of: marker, options: .backwards),
                  let level = line[start.upperBound...].first?.wholeNumberValue else { return (line, 0) }
            return (String(line[..<start.lowerBound]), level)
        }
        return DocumentImporter.makeBook(title: title, blocks: blocks)
    }
}
