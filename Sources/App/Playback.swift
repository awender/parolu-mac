import AVFoundation
import Foundation

@MainActor
final class Playback: NSObject, ObservableObject, AVAudioPlayerDelegate {
    enum Status { case stopped, preparing, playing, paused }
    typealias Render = @MainActor (String, SpeechSettings, Int) async throws -> [Int16]
    @Published private(set) var status = Status.stopped
    @Published private(set) var range: NSRange?
    @Published private(set) var waveform = [Double]()
    @Published private(set) var fileTitle: String?
    @Published private(set) var elapsed = 0.0
    @Published private(set) var duration = 0.0
    @Published var fileStep = 15
    var onUnit: ((NSRange) -> Void)?
    var onError: ((Error) -> Void)?
    private(set) var isPreview = false

    private var engine: VeraEngine?
    private let renderOverride: Render?
    private let muted: Bool
    private var task: Task<Void, Never>?
    private var timer: Timer?
    private var player: AVAudioPlayer?
    private var revision = UUID()
    private var completion: CheckedContinuation<Bool, Never>?
    private var files = [URL]()
    private var fileIndex = 0
    private var fileAccess: URL?
    private var fileDirectory: URL?
    private var meterFile: AVAudioFile?
    private var finishedPlaylist = false
    private var stoppedSeek: Double?
    private let silent = ProcessInfo.processInfo.arguments.contains("--parolu-ui-test")
    private var shouldPause = false

    init(render: Render? = nil, muted: Bool = false) {
        renderOverride = render
        self.muted = muted
        super.init()
    }

    func read(_ text: String, from start: Int, to end: Int? = nil, speech: SpeechSettings, reportPosition: Bool = true) {
        documentMode()
        let units = TextPipeline.segment(text, from: start, to: end)
        guard !units.isEmpty else { return }
        let revision = revision
        isPreview = !reportPosition
        status = .preparing
        task = Task {
            do {
                var next = Task { try await synthesize(units[0], speech, pause: pause(0, units, speech)) }
                defer { next.cancel() }
                for (index, unit) in units.enumerated() {
                    let pending = next
                    let samples = try await withTaskCancellationHandler(operation: { try await pending.value }, onCancel: { pending.cancel() })
                    try Task.checkCancellation()
                    guard self.revision == revision else { return }
                    if index + 1 < units.count {
                        let newIndex = index + 1
                        next = Task { try await synthesize(units[newIndex], speech, pause: pause(newIndex, units, speech)) }
                    }
                    if reportPosition { range = unit.range; onUnit?(unit.range) }
                    waveform = []
                    try activateAudioSession()
                    if silent {
                        status = shouldPause ? .paused : .playing
                        continue
                    }
                    let data = Self.wave(samples)
                    let player = try AVAudioPlayer(data: data)
                    player.delegate = self
                    if muted { player.volume = 0 }
                    self.player = player
                    startMeter(for: player) { Spectrum.at($0, samples: samples) }
                    if !(await withCheckedContinuation { wait in
                        completion = wait
                        if shouldPause {
                            status = .paused
                        } else if player.play() {
                            status = .playing
                        } else {
                            completion = nil
                            wait.resume(returning: false)
                        }
                    }) { break }
                }
                if self.revision == revision { stop() }
            } catch is CancellationError {
                if self.revision == revision { stop() }
            } catch {
                if self.revision == revision { stop(); onError?(error) }
            }
        }
    }

    private func synthesize(_ unit: TextUnit, _ speech: SpeechSettings, pause: Int) async throws -> [Int16] {
        if let renderOverride { return try await renderOverride(unit.text, speech, pause) }
        let engine = try self.engine ?? VeraEngine()
        self.engine = engine
        return try await engine.render(unit.text, speech: speech, pauseAfter: pause)
    }

    private func pause(_ index: Int, _ units: [TextUnit], _ speech: SpeechSettings) -> Int {
        index + 1 == units.count ? 0 : units[index].paragraphEnd ? speech.paragraphPause : speech.sentencePause
    }

    func toggle() {
        switch status {
        case .preparing, .playing:
            shouldPause = true
            player?.pause()
            status = .paused
        case .paused:
            shouldPause = false
            if !silent, player?.play() == true { status = .playing }
            else if player == nil { status = .preparing }
        case .stopped:
            guard fileTitle != nil else { return }
            if let offset = stoppedSeek {
                playFile(at: fileIndex, offset: offset)
            } else {
                playFile(at: finishedPlaylist ? 0 : fileIndex)
            }
        }
    }

    func stop() {
        revision = UUID()
        task?.cancel()
        task = nil
        stopPlayer()
        status = .stopped
        shouldPause = false
        isPreview = false
        range = nil
        if fileTitle == nil { waveform = [] }
    }

    func documentMode() {
        stop()
        files = []
        fileDirectory = nil
        fileTitle = nil
        stoppedSeek = nil
        elapsed = 0
        duration = 0
        waveform = []
    }

    func openAudio(_ urls: [URL], accessing directory: URL? = nil) {
        guard !urls.isEmpty else { return }
        documentMode()
        files = urls
        fileDirectory = directory
        playFile(at: 0)
    }

    func repeatFile() {
        guard fileTitle != nil else { return }
        playFile(at: fileIndex, paused: status == .paused)
    }

    func seek(_ newTime: Double) {
        guard fileTitle != nil, newTime.isFinite else { return }
        let time = min(max(0, newTime), duration)
        if let player { player.currentTime = time }
        else { stoppedSeek = time }
        elapsed = time
    }

    func jumpAudio(_ direction: Int) {
        guard files.indices.contains(fileIndex) else { return }
        do {
            var index = fileIndex
            var target = elapsed + Double(direction * fileStep)
            while target < 0 && index > 0 {
                index -= 1
                target += try fileDuration(at: index)
            }
            var length = try fileDuration(at: index)
            while target >= length && index < files.count - 1 {
                target -= length
                index += 1
                length = try fileDuration(at: index)
            }
            let paused = status == .paused
            playFile(at: index, offset: min(length, max(0, target)), paused: paused)
        } catch { onError?(error) }
    }

    private func fileDuration(at index: Int) throws -> Double {
        if index == fileIndex, duration > 0 { return duration }
        let url = files[index]
        let scope = fileDirectory ?? url
        let scoped = scope.startAccessingSecurityScopedResource()
        defer { if scoped { scope.stopAccessingSecurityScopedResource() } }
        return try AVAudioPlayer(contentsOf: url).duration
    }

    private func playFile(at index: Int, offset: Double = 0, paused: Bool = false) {
        guard files.indices.contains(index) else { stop(); return }
        stoppedSeek = nil
        stopPlayer()
        let url = files[index]
        let scope = fileDirectory ?? url
        if scope.startAccessingSecurityScopedResource() { fileAccess = scope }
        do {
            try activateAudioSession()
            let audio = try AVAudioPlayer(contentsOf: url)
            audio.delegate = self
            audio.volume = silent || muted ? 0 : 1
            fileIndex = index
            finishedPlaylist = false
            fileTitle = url.deletingPathExtension().lastPathComponent
            duration = audio.duration
            elapsed = min(offset, duration)
            waveform = []
            audio.currentTime = elapsed
            player = audio
            meterFile = try AVAudioFile(forReading: url)
            if !silent && !paused && !audio.play() { throw ParoluError("Ne eblas ludi la sondosieron.") }
            status = silent || paused ? .paused : .playing
            startMeter(for: audio) { [weak self] seconds in
                guard let self, let source = self.meterFile else { return [] }
                return (try? Spectrum.at(seconds, file: source)) ?? []
            }
        } catch {
            stop()
            onError?(error)
        }
    }

    private func startMeter(for audio: AVAudioPlayer, _ read: @escaping @MainActor (Double) -> [Double]) {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 0.065, repeats: true) { [weak self, weak audio] _ in
            Task { @MainActor in
                guard let self, let audio, self.player === audio, self.status == .playing else { return }
                if self.fileTitle != nil { self.elapsed = audio.currentTime }
                self.waveform = read(audio.currentTime)
            }
        }
    }

    private func activateAudioSession() throws {
        #if os(iOS)
        if !silent {
            try AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio)
            try AVAudioSession.sharedInstance().setActive(true)
        }
        #endif
    }

    private func stopPlayer() {
        timer?.invalidate()
        timer = nil
        player?.stop()
        player = nil
        meterFile = nil
        completion?.resume(returning: false)
        completion = nil
        fileAccess?.stopAccessingSecurityScopedResource()
        fileAccess = nil
    }

    nonisolated func audioPlayerDidFinishPlaying(_ audio: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in
            guard player === audio else { return }
            if let completion {
                self.completion = nil
                stopPlayer()
                if !shouldPause { status = .preparing }
                completion.resume(returning: flag)
            } else if fileTitle != nil && fileIndex + 1 < files.count && flag {
                playFile(at: fileIndex + 1)
            } else {
                elapsed = duration
                finishedPlaylist = flag
                stop()
            }
        }
    }

    private static func wave(_ samples: [Int16]) -> Data {
        func bytes(_ value: UInt32) -> Data { withUnsafeBytes(of: value.littleEndian) { Data($0) } }
        let length = UInt32(samples.count * 2)
        let rate = UInt32(VeraEngine.sampleRate)
        var wave = Data("RIFF".utf8)
        wave.append(bytes(36 + length))
        wave.append(Data("WAVEfmt ".utf8))
        wave.append(bytes(16))
        wave.append(contentsOf: [1, 0, 1, 0])
        wave.append(bytes(rate))
        wave.append(bytes(rate * 2))
        wave.append(contentsOf: [2, 0, 16, 0])
        wave.append(Data("data".utf8))
        wave.append(bytes(length))
        samples.withUnsafeBytes { wave.append(contentsOf: $0) }
        return wave
    }
}
