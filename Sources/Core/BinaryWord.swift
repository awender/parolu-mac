import Foundation

// Word 97–2003 stores its text in the piece table of an OLE compound file.
enum BinaryWord {
    private static let invalid = ParoluError("La binara Word-dokumento ne validas aŭ estas ĉifrita.")

    static func read(_ file: Data, title: String) throws -> Book {
        let streams = try Compound(data: file)
        let word = try streams.stream("WordDocument")
        guard word.u16(0) == 0xa5ec, let flags = word.u16(10),
              flags & 0x8100 == 0, let words = word.u16(32) else { throw invalid }
        let longsAt = 34 + words * 2
        guard let longs = word.u16(longsAt), longs > 3, let textLength = word.u32(longsAt + 14) else { throw invalid }
        let references = longsAt + 2 + longs * 4
        guard let count = word.u16(references), count > 33,
              let start = word.u32(references + 2 + 33 * 8), let size = word.u32(references + 6 + 33 * 8) else { throw invalid }
        let table = try streams.stream(flags & 0x0200 == 0 ? "0Table" : "1Table")
        guard let clx = table.part(start, size) else { throw invalid }
        var offset = 0
        while clx.byte(offset) == 1 {
            guard let skip = clx.u16(offset + 1) else { throw invalid }
            offset += 3 + skip
        }
        guard clx.byte(offset) == 2, let pieceBytes = clx.u32(offset + 1), pieceBytes >= 4, (pieceBytes - 4) % 12 == 0,
              let pieces = clx.part(offset + 5, pieceBytes) else { throw invalid }
        let pieceCount = (pieceBytes - 4) / 12
        var text = ""
        var locations = [(range: Range<Int>, start: Int, width: Int)]()
        let styles = paragraphStyles(word: word, table: table, references: references)
        for index in 0..<pieceCount {
            try Task.checkCancellation()
            guard let lower = pieces.u32(4 * index), let upper = pieces.u32(4 * (index + 1)),
                  let stored = pieces.u32(4 * (pieceCount + 1) + index * 8 + 2),
                  lower <= upper else { throw invalid }
            if lower >= textLength { break }
            let characters = min(upper, textLength) - lower
            let compressed = (stored & 0x40000000) != 0
            let address = stored & 0x3fffffff
            let start = compressed ? address / 2 : address
            let width = compressed ? 1 : 2
            guard let data = word.part(start, characters * width) else { throw invalid }
            locations.append((lower..<(lower + characters), start, width))
            text += String(data: data, encoding: compressed ? .windowsCP1252 : .utf16LittleEndian) ?? DocumentImporter.decode(data)
        }
        let metadata = (try? streams.stream("\u{0005}SummaryInformation")).map(summary) ?? [:]
        let source = text as NSString
        let paragraphRanges = TextPipeline.regex(#"[^\r\n\x07]+"#).matches(in: text, range: NSRange(location: 0, length: source.length))
        var piece = 0
        var blocks = [(String, Int)]()
        for paragraph in paragraphRanges {
            let end = NSMaxRange(paragraph.range) - 1
            while piece + 1 < locations.count && end >= locations[piece].range.upperBound { piece += 1 }
            var level = 0
            if locations.indices.contains(piece) {
                let location = locations[piece]
                let offset = location.start + (end - location.range.lowerBound) * location.width
                var low = 0
                var high = styles.count
                while low < high {
                    let middle = (low + high) / 2
                    if styles[middle].range.upperBound <= offset { low = middle + 1 } else { high = middle }
                }
                if styles.indices.contains(low), styles[low].range.contains(offset) { level = styles[low].level }
            }
            blocks.append((source.substring(with: paragraph.range), level))
        }
        return DocumentImporter.makeBook(title: metadata[2]?.nonEmpty ?? title, author: metadata[4] ?? "", blocks: blocks)
    }

    private static func paragraphStyles(word: Data, table: Data, references: Int) -> [(range: Range<Int>, level: Int)] {
        func section(_ index: Int) -> Data? {
            let reference = references + 2 + index * 8
            guard let start = word.u32(reference), let length = word.u32(reference + 4) else { return nil }
            return table.part(start, length)
        }
        guard let sheet = section(1), let headerSize = sheet.u16(0), let styleCount = sheet.u16(2), styleCount <= 4096,
              let pages = section(13), pages.count >= 4, (pages.count - 4) % 8 == 0 else { return [] }
        var styleLevels = [Int: Int]()
        var position = headerSize + 2
        for index in 0..<styleCount {
            guard let length = sheet.u16(position) else { break }
            if length >= 2, let identifier = sheet.u16(position + 2) {
                let style = identifier & 0x0fff
                if (1...9).contains(style) { styleLevels[index] = style }
            }
            position += length + 2
        }
        if styleLevels.isEmpty { return [] }
        let count = (pages.count - 4) / 8
        var result = [(range: Range<Int>, level: Int)]()
        for index in 0..<count {
            guard let pageNumber = pages.u32((count + 1 + index) * 4), pageNumber < word.count / 512,
                  let page = word.part(pageNumber * 512, 512), let paragraphs = page.byte(511), paragraphs <= 29 else { continue }
            for i in 0..<Int(paragraphs) {
                guard let start = page.u32(i * 4), let end = page.u32((i + 1) * 4), end > start,
                      let address = page.byte((Int(paragraphs) + 1) * 4 + i * 13), address > 0 else { continue }
                let metadata = Int(address) * 2
                let styleOffset = page.byte(metadata) == 0 ? metadata + 2 : metadata + 1
                if let style = page.u16(styleOffset), let level = styleLevels[style] { result.append((start..<end, level)) }
            }
        }
        return result.sorted { $0.range.upperBound < $1.range.upperBound }
    }

    private static func summary(_ data: Data) -> [Int: String] {
        guard data.u16(0) == 0xfffe, let section = data.u32(44),
              let entries = data.u32(section + 4), entries <= 1024 else { return [:] }
        var result = [Int: String]()
        for index in 0..<entries {
            let item = section + 8 + index * 8
            guard let property = data.u32(item), property == 2 || property == 4,
                  let relative = data.u32(item + 4),
                  let kind = data.u32(section + relative),
                  let length = data.u32(section + relative + 4), length > 0 else { continue }
            let start = section + relative + 8
            if kind == 30, let bytes = data.part(start, length - 1) {
                result[property] = DocumentImporter.decode(bytes)
            } else if kind == 31, let bytes = data.part(start, (length - 1) * 2) {
                result[property] = String(data: bytes, encoding: .utf16LittleEndian)
            }
        }
        return result
    }

    private struct Compound {
        let data: Data
        let sectorSize: Int
        let miniSize: Int
        let cutoff: Int
        let fat: [Int]
        let miniFat: [Int]
        let root: Data
        let directory: Data
        private static let end = 0xfffffffe

        init(data: Data) throws {
            guard data.starts(with: [0xd0, 0xcf, 0x11, 0xe0, 0xa1, 0xb1, 0x1a, 0xe1]),
                  data.u16(28) == 0xfffe, let shift = data.u16(30), shift == 9 || shift == 12, data.u16(32) == 6,
                  let fatCount = data.u32(44), let directoryID = data.u32(48),
                  let cutoff = data.u32(56), let miniID = data.u32(60), let miniCount = data.u32(64),
                  let difID = data.u32(68), let difCount = data.u32(72) else { throw invalid }
            let sectorSize = 1 << shift
            let maxSectors = data.count / sectorSize
            guard fatCount < maxSectors, miniCount < maxSectors, difCount < maxSectors else { throw invalid }
            func sector(_ id: Int) -> Data? {
                guard id >= 0, id < maxSectors - 1 else { return nil }
                return data.part((id + 1) * sectorSize, sectorSize)
            }
            var fatIDs = (0..<109).compactMap { data.u32(76 + 4 * $0) }.filter { $0 < maxSectors }
            var next = difID
            var visited = Set<Int>()
            for _ in 0..<difCount {
                guard visited.insert(next).inserted, let bytes = sector(next), let following = bytes.u32(sectorSize - 4) else { throw invalid }
                fatIDs += (0..<(sectorSize / 4 - 1)).compactMap { bytes.u32($0 * 4) }.filter { $0 < maxSectors }
                next = following
            }
            guard fatIDs.count == fatCount, Set(fatIDs).count == fatCount else { throw invalid }
            var fat = [Int]()
            for id in fatIDs {
                guard let bytes = sector(id) else { throw invalid }
                fat += (0..<(sectorSize / 4)).compactMap { bytes.u32(4 * $0) }
            }
            let directory = try Self.chain(directoryID, table: fat, blockSize: sectorSize, size: nil, sector: sector)
            guard directory.byte(66) == 5, let rootID = directory.u32(116), let rootSize = directory.u32(120),
                  rootSize <= data.count else { throw invalid }
            let root = try Self.chain(rootID, table: fat, blockSize: sectorSize, size: rootSize, sector: sector)
            let mini = try Self.chain(miniID, table: fat, blockSize: sectorSize, size: miniCount * sectorSize, sector: sector)
            self.data = data
            self.sectorSize = sectorSize
            self.miniSize = 64
            self.cutoff = cutoff
            self.fat = fat
            self.miniFat = (0..<(mini.count / 4)).compactMap { mini.u32($0 * 4) }
            self.root = root
            self.directory = directory
        }

        func stream(_ name: String) throws -> Data {
            for at in stride(from: 0, to: directory.count, by: 128) {
                guard directory.byte(at + 66) == 2, let length = directory.u16(at + 64), (2...64).contains(length),
                      let bytes = directory.part(at, length - 2), String(data: bytes, encoding: .utf16LittleEndian) == name,
                      let id = directory.u32(at + 116), let size = directory.u32(at + 120), size <= data.count else { continue }
                if size < cutoff {
                    return try Self.chain(id, table: miniFat, blockSize: miniSize, size: size) { root.part($0 * miniSize, miniSize) }
                }
                return try Self.chain(id, table: fat, blockSize: sectorSize, size: size) { data.part(($0 + 1) * sectorSize, sectorSize) }
            }
            throw invalid
        }

        private static func chain(_ start: Int, table: [Int], blockSize: Int, size: Int?, sector: (Int) -> Data?) throws -> Data {
            if size == 0 { return Data() }
            var bytes = Data()
            var seen = Set<Int>()
            var current = start
            while current != end, size.map({ bytes.count < $0 }) ?? true {
                try Task.checkCancellation()
                guard table.indices.contains(current), seen.insert(current).inserted, let block = sector(current) else { throw invalid }
                bytes.append(block)
                current = table[current]
            }
            if let size {
                guard size <= bytes.count else { throw invalid }
                return bytes.prefix(size)
            }
            return bytes
        }
    }
}

private extension Data {
    func byte(_ offset: Int) -> UInt8? { offset >= 0 && offset < count ? self[startIndex + offset] : nil }
    func part(_ offset: Int, _ length: Int) -> Data? {
        guard offset >= 0, length >= 0, offset <= count, length <= count - offset else { return nil }
        return subdata(in: (startIndex + offset)..<(startIndex + offset + length))
    }
    func u16(_ offset: Int) -> Int? {
        guard let a = byte(offset), let b = byte(offset + 1) else { return nil }
        return Int(a) | (Int(b) << 8)
    }
    func u32(_ offset: Int) -> Int? {
        guard let a = u16(offset), let b = u16(offset + 2) else { return nil }
        return a | (b << 16)
    }
}
