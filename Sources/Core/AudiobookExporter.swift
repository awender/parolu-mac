import Darwin
import Foundation
import LAME
import os

struct ExportRequest: Codable, Hashable {
    enum Encoding: String, Codable, Hashable, CaseIterable {
        case wav, mp3
    }
    let book: Book
    let chapters: [Int]
    let speech: SpeechSettings
    let format: Encoding
    let separate: Bool
    let chapterPause: Int
    let name: String
    let underscore: Bool
    let workers: Int
    let location: Data?

    func matchesDocument(_ id: String, text: String) -> Bool {
        book.id == id && book.readingText.utf8.elementsEqual(text.utf8)
    }

    func matchesChapters(of current: Book) -> Bool {
        book.chapters.count == current.chapters.count && zip(book.chapters, current.chapters).allSatisfy {
            $0.0.title.utf8.elementsEqual($0.1.title.utf8) && $0.0.text.utf8.elementsEqual($0.1.text.utf8)
        }
    }
}

struct ExportStatus: Sendable {
    let fraction: Double
    let chapter: String
    let remaining: TimeInterval?
    let reused: Bool
}

actor AudiobookExporter {
    private let store: StateStore
    private var running = false
    init(store: StateStore) { self.store = store }

    private struct Identity: Encodable {
        let revision = "apple-vera-1/ort-1.31.1"
        let model: String
        let config: String
        let title: String
        let author: String
        let cover: String
        let chapterIndices: [Int]
        let chapters: [Chapter]
        let speech: SpeechSettings
        let format: ExportRequest.Encoding
        let separate: Bool
        let pause: Int
    }

    private struct Checkpoint: Codable, Sendable {
        var chapters: [Int: String] = [:]
        var pending: [String: Pending] = [:]
    }

    private struct Pending: Codable, Sendable {
        let name: String
        let hash: String
    }

    private enum RenderUpdate: Sendable {
        case unit(Int, Double)
        case chapter(Int)
    }

    struct WorkProgress {
        let total: Double
        let baseline: Double
        private let start: TimeInterval
        private var lastUpdate = 0.0
        private var estimate: TimeInterval?
        private var lastWork = 0.0

        init(total: Double, baseline: Double, start: TimeInterval = ProcessInfo.processInfo.systemUptime) {
            self.total = total
            self.baseline = baseline
            self.start = start
        }

        mutating func status(_ work: Double, chapter: String, now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> ExportStatus {
            lastWork = max(lastWork, work)
            let elapsed = now - start
            if lastWork >= total {
                estimate = nil
            } else if elapsed >= 3, lastWork > baseline, estimate == nil || elapsed - lastUpdate >= 2 {
                let measured = elapsed * (total - lastWork) / (lastWork - baseline)
                estimate = estimate.map { $0 * 0.8 + measured * 0.2 } ?? measured
                lastUpdate = elapsed
            }
            return ExportStatus(fraction: min(0.999, lastWork / total), chapter: chapter, remaining: estimate, reused: false)
        }
    }

    private static func writeCheckpoint(_ checkpoint: Checkpoint, to path: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        try encoder.encode(checkpoint).write(to: path, options: .atomic)
    }

    func export(_ request: ExportRequest, to destination: URL, notify: @MainActor @Sendable (ExportStatus) -> Void) async throws -> [URL] {
        guard !running else { throw ParoluError("Eksporto jam funkcias.") }
        guard !request.chapters.isEmpty, Set(request.chapters).count == request.chapters.count,
              request.chapters.allSatisfy(request.book.chapters.indices.contains),
              (0...5000).contains(request.chapterPause) else { throw ParoluError("Elektu almenaŭ unu validan ĉapitron.") }
        running = true
        defer { running = false }

        guard let model = Bundle.main.url(forResource: "vera", withExtension: "onnx", subdirectory: "Runtime"),
              let config = Bundle.main.url(forResource: "vera", withExtension: "onnx.json", subdirectory: "Runtime") else {
            throw ParoluError("Mankas la modelo aŭ la agordo de Vera.")
        }
        let identity = Identity(model: try FileDigest.sha256(model), config: try FileDigest.sha256(config),
                                title: request.book.title, author: request.book.author, cover: request.book.cover.map(FileDigest.sha256) ?? "",
                                chapterIndices: request.chapters, chapters: request.chapters.map { request.book.chapters[$0] },
                                speech: request.speech, format: request.format, separate: request.separate, pause: request.chapterPause)
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let fingerprint = FileDigest.sha256(try encoder.encode(identity))
        let directory = destination.resolvingSymlinksInPath().standardizedFileURL
        let key = FileDigest.sha256(Data((fingerprint + "\n" + directory.path).utf8))
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("Parolu-Exports", isDirectory: true).appendingPathComponent(key)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        let locks = store.directory.appendingPathComponent("ExportLocks")
        try FileManager.default.createDirectory(at: locks, withIntermediateDirectories: true)
        let lease = Darwin.open(locks.appendingPathComponent(key).path, O_CREAT | O_RDWR, S_IRUSR | S_IWUSR)
        guard lease >= 0 else { throw ParoluError("Ne eblas ŝlosi la eksporttaskon.") }
        defer { Darwin.close(lease) }
        guard flock(lease, LOCK_EX | LOCK_NB) == 0 else { throw ParoluError("La sama eksporttasko jam funkcias.") }

        let checkpointPath = work.appendingPathComponent("checkpoint.json")
        let receipts = store.directory.appendingPathComponent("Exports").appendingPathComponent(fingerprint)
        try FileManager.default.createDirectory(at: receipts, withIntermediateDirectories: true)
        var checkpoint = try FileManager.default.fileExists(atPath: checkpointPath.path)
            ? JSONDecoder().decode(Checkpoint.self, from: Data(contentsOf: checkpointPath)) : Checkpoint()
        func saveCheckpoint() throws { try Self.writeCheckpoint(checkpoint, to: checkpointPath) }
        func receipt(_ name: String) -> URL {
            receipts.appendingPathComponent(FileDigest.sha256(Data(directory.appendingPathComponent(name).path.utf8)))
        }
        for (temporary, record) in checkpoint.pending {
            guard temporary.hasPrefix(".parolu-"), UUID(uuidString: String(temporary.dropFirst(8))) != nil,
                  record.name == URL(fileURLWithPath: record.name).lastPathComponent else { throw ParoluError("Nevalida eksportprotokolo.") }
            let staging = directory.appendingPathComponent(temporary)
            let final = directory.appendingPathComponent(record.name)
            let hasStaging = FileManager.default.fileExists(atPath: staging.path)
            if !hasStaging, FileManager.default.fileExists(atPath: final.path), try FileDigest.sha256(final) == record.hash {
                try Data(record.hash.utf8).write(to: receipt(record.name), options: .atomic)
            }
            if hasStaging, try FileDigest.sha256(staging) == record.hash { try FileManager.default.removeItem(at: staging) }
        }
        checkpoint.pending.removeAll()
        try saveCheckpoint()

        let groups = request.separate ? request.chapters.map { [$0] } : [request.chapters]
        let prefix = Self.safeName(request.name.trimmed.nonEmpty ?? request.book.title)
        let suffix = "." + request.format.rawValue
        let names = groups.enumerated().map { index, group in
            if !request.separate { return prefix + suffix }
            let separator = request.underscore ? "_" : " - "
            return prefix + separator + String(format: "%02d", index + 1) + separator + Self.safeName(request.book.chapters[group[0]].title) + suffix
        }
        let outputs = names.map { directory.appendingPathComponent($0) }
        var missing = [Int]()
        for index in names.indices {
            let url = outputs[index]
            if FileManager.default.fileExists(atPath: url.path) {
                guard let expected = try? String(contentsOf: receipt(names[index]), encoding: .utf8),
                      try FileDigest.sha256(url) == expected else {
                    throw ParoluError("La dosiero jam ekzistas: \(names[index]). Elektu alian dosiernomon aŭ dosierujon.")
                }
            } else { missing.append(index) }
        }

        let weights = Dictionary(uniqueKeysWithValues: request.chapters.map { ($0, Double(max(1, request.book.chapters[$0].text.utf16.count))) })
        let synthesisWeight = weights.values.reduce(0, +)
        let outputWeight = max(Double(groups.count), synthesisWeight * (request.format == .mp3 ? 0.15 : 0.04))
        let groupWeights = groups.map { indices in
            indices.reduce(0) { $0 + weights[$1, default: 1] } * outputWeight / synthesisWeight
        }
        let total = synthesisWeight + outputWeight
        let missingGroups = Set(missing)
        var completed = groups.indices.filter { !missingGroups.contains($0) }.reduce(0.0) { work, group in
            work + groups[group].reduce(groupWeights[group]) { $0 + weights[$1, default: 1] }
        }
        if completed > 0, !missing.isEmpty {
            await notify(ExportStatus(fraction: min(0.999, completed / total), chapter: request.book.title, remaining: nil, reused: true))
        }
        var live = [Int]()
        for index in missing.flatMap({ groups[$0] }) {
            try Task.checkCancellation()
            let path = work.appendingPathComponent("\(index).pcm")
            if let expected = checkpoint.chapters[index], FileManager.default.fileExists(atPath: path.path),
               try FileDigest.sha256(path) == expected {
                completed += weights[index, default: 1]
                await notify(ExportStatus(fraction: min(0.999, completed / total), chapter: request.book.chapters[index].title, remaining: nil, reused: true))
            } else { live.append(index) }
        }
        var progress = WorkProgress(total: total, baseline: completed)
        let workers = min(Preferences.maximumJobs, max(1, request.workers))
        if !live.isEmpty {
            let engines = try (0..<min(workers, live.count)).map { _ in
                try VeraEngine(threads: max(1, ProcessInfo.processInfo.activeProcessorCount / workers))
            }
            let groupsPerWorker = engines.indices.map { worker in
                live.enumerated().filter { $0.offset % engines.count == worker }.map(\.element)
            }
            let saved = OSAllocatedUnfairLock(initialState: checkpoint)
            let (updates, continuation) = AsyncStream<RenderUpdate>.makeStream()
            try await withThrowingTaskGroup(of: Void.self) { synthesis in
                synthesis.addTask {
                    defer { continuation.finish() }
                    try await withThrowingTaskGroup(of: Void.self) { tasks in
                        for worker in engines.indices {
                            tasks.addTask {
                                for index in groupsPerWorker[worker] {
                                    try Task.checkCancellation()
                                    let chapter = request.book.chapters[index]
                                    let path = work.appendingPathComponent("\(index).pcm")
                                    let joined = !request.separate && index != request.chapters.last
                                    let digest = try await Self.renderChapter(chapter, using: engines[worker], settings: request.speech,
                                                                              joinedPause: joined ? request.chapterPause : 0, to: path) {
                                        continuation.yield(.unit(index, $0))
                                    }
                                    // A cancelled progress consumer cannot lose a completed chapter.
                                    try saved.withLock { state in
                                        state.chapters[index] = digest
                                        try Self.writeCheckpoint(state, to: checkpointPath)
                                    }
                                    continuation.yield(.chapter(index))
                                }
                            }
                        }
                        for try await _ in tasks {}
                    }
                }
                var partial = [Int: Double]()
                for await update in updates {
                    try Task.checkCancellation()
                    let index: Int
                    switch update {
                    case let .unit(chapter, fraction):
                        index = chapter
                        partial[index] = weights[index, default: 1] * fraction
                    case let .chapter(chapter):
                        index = chapter
                        partial.removeValue(forKey: index)
                        completed += weights[index, default: 1]
                    }
                    let status = progress.status(completed + partial.values.reduce(0, +), chapter: request.book.chapters[index].title)
                    await notify(status)
                }
                try await synthesis.waitForAll()
            }
            checkpoint = saved.withLock { $0 }
        }

        for index in missing {
            try Task.checkCancellation()
            let temporaryName = ".parolu-" + UUID().uuidString
            let temporary = directory.appendingPathComponent(temporaryName)
            let final = outputs[index]
            var moved = false
            defer { if !moved { try? FileManager.default.removeItem(at: temporary) } }
            let group = groups[index]
            let title = request.separate ? request.book.chapters[group[0]].title : request.book.title
            let label = "Finpretigo · " + title
            let gaps = Set(group.dropLast().filter { !Self.endsAtDash(request.book.chapters[$0], speech: request.speech) })
            let pauseBytes = request.chapterPause * VeraEngine.sampleRate / 1000 * 2
            let inputs = group.map { work.appendingPathComponent("\($0).pcm") }
            let totalBytes = try inputs.reduce(gaps.count * pauseBytes) {
                $0 + (try $1.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
            }
            var written = 0
            var lastReported = 0
            await notify(progress.status(completed, chapter: label))
            let writer = try AudioWriter(url: temporary, format: request.format, title: title, author: request.book.author,
                                         album: request.book.title, cover: request.book.cover, track: request.separate ? index + 1 : nil)
            for (chapterIndex, path) in zip(group, inputs) {
                let input = try FileHandle(forReadingFrom: path)
                defer { try? input.close() }
                while let data = try input.read(upToCount: 8192), !data.isEmpty {
                    try Task.checkCancellation()
                    try writer.append(data)
                    written += data.count
                    if written - lastReported >= 262_144 {
                        lastReported = written
                        let fraction = Double(written) / Double(max(1, totalBytes))
                        await notify(progress.status(completed + groupWeights[index] * 0.9 * fraction, chapter: label))
                    }
                }
                if gaps.contains(chapterIndex) {
                    var bytes = pauseBytes
                    while bytes > 0 {
                        let count = min(bytes, 8192)
                        try writer.append(Data(count: count))
                        bytes -= count
                    }
                    written += pauseBytes
                }
            }
            await notify(progress.status(completed + groupWeights[index] * 0.9, chapter: label))
            try Task.checkCancellation()
            try writer.finish()
            let digest = try FileDigest.sha256(temporary)
            checkpoint.pending[temporaryName] = Pending(name: names[index], hash: digest)
            try saveCheckpoint()
            if renamex_np(temporary.path, final.path, UInt32(RENAME_EXCL)) != 0 {
                throw ParoluError(errno == EEXIST ? "La dosiero jam ekzistas: \(names[index])." : "Ne eblas publikigi \(names[index]).")
            }
            moved = true
            try Data(digest.utf8).write(to: receipt(names[index]), options: .atomic)
            checkpoint.pending.removeValue(forKey: temporaryName)
            try saveCheckpoint()
            completed += groupWeights[index]
            await notify(progress.status(completed, chapter: label))
        }
        try FileManager.default.removeItem(at: work)
        await notify(ExportStatus(fraction: 1, chapter: request.book.title, remaining: nil, reused: missing.isEmpty))
        return outputs
    }

    private static func endsAtDash(_ chapter: Chapter, speech: SpeechSettings) -> Bool {
        guard let final = TextPipeline.segment(chapter.text).last else { return false }
        let text = VeraText.normalize(final.text, convertX: speech.convertXSystem)
        return text.contains("—") && !TextPipeline.hasSpokenContent(text.components(separatedBy: "—").last ?? "")
    }

    private static func renderChapter(_ chapter: Chapter, using engine: VeraEngine, settings: SpeechSettings,
                                      joinedPause: Int, to destination: URL, notify: (Double) -> Void) async throws -> String {
        let temporary = destination.appendingPathExtension(UUID().uuidString)
        let handle = try createFile(temporary)
        defer { try? handle.close(); try? FileManager.default.removeItem(at: temporary) }
        let units = TextPipeline.segment(chapter.text)
        let total = max(1, units.reduce(0) { $0 + $1.range.length })
        var completed = 0
        for (index, unit) in units.enumerated() {
            try Task.checkCancellation()
            let pause = index + 1 == units.count ? (endsAtDash(chapter, speech: settings) ? joinedPause : 0) : unit.paragraphEnd ? settings.paragraphPause : settings.sentencePause
            let pcm = try await engine.render(unit.text, speech: settings, pauseAfter: pause)
            try handle.write(contentsOf: pcm.withUnsafeBytes { Data($0) })
            completed += unit.range.length
            notify(Double(completed) / Double(total))
        }
        if units.isEmpty { try handle.write(contentsOf: Data(count: 48)) }
        try handle.close()
        let digest = try FileDigest.sha256(temporary)
        try Task.checkCancellation()
        guard rename(temporary.path, destination.path) == 0 else { throw ParoluError("Ne eblas konservi la pretan ĉapitron.") }
        return digest
    }

    private static func safeName(_ input: String) -> String {
        let forbidden = CharacterSet(charactersIn: "/\\:*?\"<>|").union(.controlCharacters)
        let name = input.components(separatedBy: forbidden).joined(separator: "_").trimmingCharacters(in: CharacterSet(charactersIn: ". ").union(.whitespacesAndNewlines))
        var result = ""
        for character in name {
            if result.utf8.count + String(character).utf8.count > 105 { break }
            result.append(character)
        }
        return result.nonEmpty ?? "Parolu"
    }
}

private func createFile(_ url: URL) throws -> FileHandle {
    let handle = Darwin.open(url.path, O_WRONLY | O_CREAT | O_EXCL, S_IRUSR | S_IWUSR)
    guard handle >= 0 else { throw ParoluError("Ne eblas krei la dosieron \(url.lastPathComponent).") }
    return FileHandle(fileDescriptor: handle, closeOnDealloc: true)
}

private final class AudioWriter {
    private let output: FileHandle
    private var encoder: OpaquePointer?
    private var bytes: UInt64 = 0
    private let format: ExportRequest.Encoding
    private var waveTags = Data()

    init(url: URL, format: ExportRequest.Encoding, title: String, author: String, album: String, cover: Data?, track: Int?) throws {
        self.format = format
        output = try createFile(url)
        switch format {
        case .wav:
            try output.write(contentsOf: Data(count: 44))
            var info = Data("INFO".utf8)
            for (key, value) in [("INAM", title), ("IART", author), ("IPRD", album)] where !value.isEmpty {
                let field = Data(value.utf8) + Data([0])
                info += Data(key.utf8) + Self.le32(UInt32(field.count)) + field
                if field.count % 2 != 0 { info.append(0) }
            }
            waveTags = Data("LIST".utf8) + Self.le32(UInt32(info.count)) + info
        case .mp3:
            try output.write(contentsOf: Self.tags(title: title, author: author, album: album, cover: cover, track: track))
            guard let encoder = lame_init() else { throw ParoluError("Ne eblas aktivigi LAME.") }
            self.encoder = encoder
            lame_set_num_channels(encoder, 1)
            lame_set_in_samplerate(encoder, Int32(VeraEngine.sampleRate))
            lame_set_out_samplerate(encoder, Int32(VeraEngine.sampleRate))
            lame_set_brate(encoder, 128)
            lame_set_bWriteVbrTag(encoder, 0)
            guard lame_init_params(encoder) >= 0 else {
                lame_close(encoder)
                self.encoder = nil
                throw ParoluError("Ne eblas agordi LAME.")
            }
        }
    }

    deinit { if let encoder { lame_close(encoder) }; try? output.close() }

    func append(_ data: Data) throws {
        guard data.count % 2 == 0 else { throw ParoluError("La sondatumoj estas nekompletaj.") }
        if let encoder {
            var encoded = [UInt8](repeating: 0, count: data.count + 7200)
            let samples = data.withUnsafeBytes { raw in
                stride(from: 0, to: raw.count, by: 2).map { Int16(bitPattern: UInt16(raw[$0]) | (UInt16(raw[$0 + 1]) << 8)) }
            }
            let size = lame_encode_buffer(encoder, samples, samples, Int32(samples.count), &encoded, Int32(encoded.count))
            guard size >= 0 else { throw ParoluError("La MP3-kodigo malsukcesis.") }
            if size > 0 { try output.write(contentsOf: Data(encoded.prefix(Int(size)))) }
        } else {
            guard bytes + UInt64(data.count) + UInt64(waveTags.count) + 36 <= UInt64(UInt32.max) else {
                throw ParoluError("La WAV-dosiero superas la limon de 4 GiB.")
            }
            try output.write(contentsOf: data)
        }
        bytes += UInt64(data.count)
    }

    func finish() throws {
        if let encoder {
            var tail = [UInt8](repeating: 0, count: 7200)
            let size = lame_encode_flush(encoder, &tail, Int32(tail.count))
            guard size >= 0 else { throw ParoluError("Ne eblas fini la MP3-dosieron.") }
            try output.write(contentsOf: Data(tail.prefix(Int(size))))
        } else {
            try output.write(contentsOf: waveTags)
            try output.seek(toOffset: 0)
            let rate = UInt32(VeraEngine.sampleRate)
            var header = Data("RIFF".utf8) + Self.le32(36 + UInt32(bytes) + UInt32(waveTags.count)) + Data("WAVEfmt ".utf8)
            header += Self.le32(16) + Data([1, 0, 1, 0]) + Self.le32(rate) + Self.le32(rate * 2)
            header += Data([2, 0, 16, 0]) + Data("data".utf8) + Self.le32(UInt32(bytes))
            try output.write(contentsOf: header)
        }
        try output.synchronize()
        try output.close()
    }

    private static func le32(_ integer: UInt32) -> Data {
        withUnsafeBytes(of: integer.littleEndian) { Data($0) }
    }

    private static func tags(title: String, author: String, album: String, cover: Data?, track: Int?) -> Data {
        func sync(_ value: Int) -> Data {
            Data([UInt8((value >> 21) & 127), UInt8((value >> 14) & 127), UInt8((value >> 7) & 127), UInt8(value & 127)])
        }
        func frame(_ id: String, _ body: Data) -> Data {
            Data(id.utf8) + sync(body.count) + Data([0, 0]) + body
        }
        var fields = Data()
        for (id, value) in [("TIT2", title), ("TPE1", author), ("TALB", album), ("TRCK", track.map(String.init) ?? "")] where !value.isEmpty {
            fields += frame(id, Data([3]) + Data(value.utf8))
        }
        if let cover, cover.count <= 16 * 1024 * 1024 {
            let mime = cover.starts(with: [0x89, 0x50, 0x4e, 0x47]) ? "image/png" : cover.starts(with: [0xff, 0xd8]) ? "image/jpeg" : ""
            if !mime.isEmpty { fields += frame("APIC", Data([3]) + Data(mime.utf8) + Data([0, 3, 0]) + cover) }
        }
        return Data([0x49, 0x44, 0x33, 4, 0, 0]) + sync(fields.count) + fields
    }
}
