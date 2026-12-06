import AVFoundation
import Foundation

@MainActor
final class Playback: NSObject, ObservableObject, AVAudioPlayerDelegate {
    enum Status { case stopped, preparing, playing, paused }
    @Published private(set) var status = Status.stopped
    @Published private(set) var range: NSRange?
    @Published private(set) var waveform = [Double]()
    @Published private(set) var fileTitle: String?
    @Published private(set) var elapsed = 0.0
    @Published private(set) var duration = 0.0
    @Published var fileStep = 15
    var onPosition: ((Int) -> Void)?
    var onError: ((Error) -> Void)?

    private var engine: VeraEngine?
    private var task: Task<Void, Never>?
    private var timer: Timer?
    private var player: AVAudioPlayer?
    private var revision = UUID()
    private var completion: CheckedContinuation<Bool, Never>?
    private var files = [URL]()
    private var fileIndex = 0
    private var fileAccess: URL?
    private var silent = ProcessInfo.processInfo.arguments.contains("--parolu-ui-test")
    private var shouldPause = false

    func read(_ text: String, from start: Int, to end: Int? = nil, speech: SpeechSettings, reportPosition: Bool = true) {
        stop()
        files = []
        fileTitle = nil
        let units = TextPipeline.segment(text, from: start, to: end)
        guard !units.isEmpty else { return }
        let revision = revision
        status = .preparing
        task = Task {
            do {
                let engine = try self.engine ?? VeraEngine()
                self.engine = engine
                var next = Task { try await engine.render(units[0].text, speech: speech, pauseAfter: pause(0, units, speech)) }
                defer { next.cancel() }
                for (index, unit) in units.enumerated() {
                    let samples = try await withTaskCancellationHandler(operation: { try await next.value }, onCancel: { })
                    try Task.checkCancellation()
                    guard self.revision == revision else { return }
                    if index + 1 < units.count {
                        let newIndex = index + 1
                        next = Task { try await engine.render(units[newIndex].text, speech: speech, pauseAfter: pause(newIndex, units, speech)) }
                    }
                    if reportPosition { range = unit.range; onPosition?(unit.range.location) }
                    waveform = Self.envelope(samples)
                    try activateAudioSession()
                    if silent {
                        status = shouldPause ? .paused : .playing
                        continue
                    }
                    let data = Self.wave(samples)
                    let player = try AVAudioPlayer(data: data)
                    player.delegate = self
                    self.player = player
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
            if fileTitle != nil { playFile(at: fileIndex) }
        }
    }

    func stop() {
        revision = UUID()
        task?.cancel()
        task = nil
        stopPlayer()
        status = .stopped
        shouldPause = false
        range = nil
        if fileTitle == nil { waveform = [] }
    }

    func documentMode() {
        stop()
        files = []
        fileTitle = nil
        waveform = []
    }

    func openAudio(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        stop()
        files = urls
        playFile(at: 0)
    }

    func seek(_ newTime: Double) {
        guard fileTitle != nil, let player else { return }
        let time = min(max(0, newTime), player.duration)
        player.currentTime = time
        elapsed = time
    }

    func jumpAudio(_ direction: Int) {
        if elapsed + Double(direction * fileStep) < 0, fileIndex > 0 {
            playFile(at: fileIndex - 1)
            seek(duration + elapsed + Double(direction * fileStep))
        } else if elapsed + Double(direction * fileStep) > duration, fileIndex + 1 < files.count {
            let spill = elapsed + Double(direction * fileStep) - duration
            playFile(at: fileIndex + 1)
            seek(spill)
        } else { seek(elapsed + Double(direction * fileStep)) }
    }

    private func playFile(at index: Int) {
        guard files.indices.contains(index) else { stop(); return }
        stopPlayer()
        let url = files[index]
        if url.startAccessingSecurityScopedResource() { fileAccess = url }
        do {
            try activateAudioSession()
            let audio = try AVAudioPlayer(contentsOf: url)
            audio.delegate = self
            audio.isMeteringEnabled = true
            audio.volume = silent ? 0 : 1
            fileIndex = index
            fileTitle = url.deletingPathExtension().lastPathComponent
            duration = audio.duration
            elapsed = 0
            waveform = []
            player = audio
            if !silent && !audio.play() { throw ParoluError("Ne eblas ludi la sondosieron.") }
            status = silent ? .paused : .playing
            timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
                Task { @MainActor in
                    guard let self, let audio = self.player else { return }
                    audio.updateMeters()
                    self.elapsed = audio.currentTime
                    if self.status == .playing {
                        if self.waveform.count >= 72 { self.waveform.removeFirst() }
                        self.waveform.append(Double(pow(Float(10), audio.peakPower(forChannel: 0) / 20)))
                    }
                }
            }
        } catch {
            stop()
            onError?(error)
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
                completion.resume(returning: flag)
            } else if fileTitle != nil && fileIndex + 1 < files.count && flag {
                playFile(at: fileIndex + 1)
            } else {
                elapsed = duration
                stop()
            }
        }
    }

    private static func envelope(_ samples: [Int16]) -> [Double] {
        let count = min(72, samples.count)
        guard count > 0 else { return [] }
        return (0..<count).map { index in
            let start = index * samples.count / count
            let end = (index + 1) * samples.count / count
            return Double(samples[start..<end].map { abs(Int($0)) }.max() ?? 0) / 32768
        }
    }

    private static func wave(_ samples: [Int16]) -> Data {
        func bytes(_ value: UInt32) -> Data { withUnsafeBytes(of: value.littleEndian) { Data($0) } }
        let length = UInt32(samples.count * 2)
        let rate = UInt32(VeraEngine.sampleRate)
        return Data("RIFF".utf8) + bytes(36 + length) + Data("WAVEfmt ".utf8) + bytes(16)
            + Data([1, 0, 1, 0]) + bytes(rate) + bytes(rate * 2) + Data([2, 0, 16, 0])
            + Data("data".utf8) + bytes(length) + samples.withUnsafeBytes { Data($0) }
    }
}
