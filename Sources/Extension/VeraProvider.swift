import AVFAudio
import AudioToolbox
import Foundation

final class VeraFactory: NSObject, AUAudioUnitFactory {
    func beginRequest(with context: NSExtensionContext) {}

    func createAudioUnit(with description: AudioComponentDescription) throws -> AUAudioUnit {
        try VeraProvider(componentDescription: description, options: [])
    }
}

final class VeraProvider: AVSpeechSynthesisProviderAudioUnit {
    private let lock = NSLock()
    private var buffers = [[Int16]]()
    private var offset = 0
    private var completed = true
    private var generation = UUID()
    private var task: Task<Void, Never>?
    private var output: AUAudioUnitBusArray?
    private let engine: VeraEngine

    override init(componentDescription: AudioComponentDescription, options: AudioComponentInstantiationOptions = []) throws {
        engine = try VeraEngine(bundle: Bundle(for: VeraFactory.self), threads: 2)
        try super.init(componentDescription: componentDescription, options: options)
        let format = AVAudioFormat(standardFormatWithSampleRate: Double(VeraEngine.sampleRate), channels: 1)!
        let bus = try AUAudioUnitBus(format: format)
        output = AUAudioUnitBusArray(audioUnit: self, busType: .output, busses: [bus])
    }

    override var outputBusses: AUAudioUnitBusArray { output ?? super.outputBusses }

    override var speechVoices: [AVSpeechSynthesisProviderVoice] {
        get { [AVSpeechSynthesisProviderVoice(name: "Vera", identifier: "hu.ilei.parolu.vera", primaryLanguages: ["eo"], supportedLanguages: ["eo"])] }
        set {}
    }

    override func synthesizeSpeechRequest(_ request: AVSpeechSynthesisProviderRequest) {
        cancelSpeechRequest()
        let text = AVSpeechUtterance(ssmlRepresentation: request.ssmlRepresentation)?.speechString ?? ""
        lock.lock()
        completed = false
        let identifier = generation
        task = Task { [weak self, engine] in
            let settings = SpeechSettings()
            let units = TextPipeline.segment(text)
            defer { self?.finish(identifier) }
            for (index, unit) in units.enumerated() {
                let pause = index + 1 == units.count ? 0 : unit.paragraphEnd ? settings.paragraphPause : settings.sentencePause
                guard !Task.isCancelled,
                      let samples = try? await engine.render(unit.text, speech: settings, pauseAfter: pause) else { break }
                while !Task.isCancelled {
                    if self?.enqueue(samples, identifier: identifier) != false { break }
                    try? await Task.sleep(for: .milliseconds(16))
                }
            }
        }
        lock.unlock()
    }

    override func cancelSpeechRequest() {
        lock.lock()
        defer { lock.unlock() }
        task?.cancel()
        task = nil
        generation = UUID()
        completed = true
        buffers.removeAll()
        offset = 0
    }

    private func enqueue(_ pcm: [Int16], identifier: UUID) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if generation != identifier { return true }
        if buffers.count >= 2 { return false }
        buffers.append(pcm)
        return true
    }

    private func finish(_ identifier: UUID) {
        lock.lock()
        defer { lock.unlock() }
        if generation == identifier { completed = true }
    }

    override var internalRenderBlock: AUInternalRenderBlock {
        { [weak self] flags, _, frames, _, list, _, _ in
            guard let self, let raw = UnsafeMutableAudioBufferListPointer(list).first?.mData else { return kAudio_ParamError }
            let samples = raw.assumingMemoryBound(to: Float.self)
            samples.update(repeating: 0, count: Int(frames))
            if self.lock.try() {
                defer { self.lock.unlock() }
                var written = 0
                while written < Int(frames), let first = self.buffers.first {
                    let available = min(Int(frames) - written, first.count - self.offset)
                    for index in 0..<available { samples[written + index] = Float(first[self.offset + index]) / 32768 }
                    self.offset += available
                    written += available
                    if self.offset == first.count {
                        self.buffers.removeFirst()
                        self.offset = 0
                    }
                }
                if self.completed && self.buffers.isEmpty { flags.pointee.insert(.offlineUnitRenderAction_Complete) }
            }
            return noErr
        }
    }
}
