import AVFoundation
import Foundation

actor VeraEngine {
    static let sampleRate = 24_000
    private let model: URL
    private let configuration: VeraConfiguration
    private let threads: Int
    private var session: Session?

    private final class Session {
        let handle: OpaquePointer
        init(_ value: OpaquePointer) { handle = value }
        deinit { vera_close(handle) }
    }

    init(bundle: Bundle = .main, threads: Int = min(4, max(1, ProcessInfo.processInfo.activeProcessorCount / 2))) throws {
        guard let model = bundle.url(forResource: "vera", withExtension: "onnx", subdirectory: "Runtime"),
              let config = bundle.url(forResource: "vera", withExtension: "onnx.json", subdirectory: "Runtime") else {
            throw ParoluError("Mankas la modelo aŭ la agordo de Vera.")
        }
        self.model = model
        configuration = try VeraConfiguration(data: Data(contentsOf: config))
        self.threads = threads
    }

    func render(_ unit: String, speech: SpeechSettings, pauseAfter: Int) throws -> [Int16] {
        try Task.checkCancellation()
        let text = VeraText.normalize(unit, convertX: speech.convertXSystem)
        let hasDash = text.contains("—")
        guard TextPipeline.hasSpokenContent(text) else {
            return [Int16](repeating: 0, count: max(hasDash ? 500 : 1, pauseAfter) * Self.sampleRate / 1000)
        }

        var parts = [String]()
        let pieces = text.components(separatedBy: "—")
        if hasDash {
            for part in pieces.map(\.trimmed) where !part.isEmpty {
                if TextPipeline.hasSpokenContent(part) {
                    parts.append(part)
                } else if !parts.isEmpty, part.contains(where: { ",;:.!?…".contains($0) }) {
                    parts[parts.count - 1] += part
                }
            }
        } else {
            parts = [text]
        }

        var result = [Int16]()
        for (index, part) in parts.enumerated() {
            var pcm = [Int16]()
            let sentences = try VeraPhonemizer.phonemize(part)
            for sentence in sentences {
                try Task.checkCancellation()
                if !pcm.isEmpty { pcm.append(contentsOf: repeatElement(0, count: configuration.sampleRate / 6)) }
                pcm.append(contentsOf: try infer(sentence, speech: speech))
            }
            let converted = try Self.resample(pcm, sourceRate: configuration.sampleRate)
            let trailing = converted.reversed().prefix { abs(Int($0)) <= 100 }.count
            let endsAtDash = hasDash && pieces.last.map { !TextPipeline.hasSpokenContent($0) } == true
            let pause = index + 1 < parts.count ? 500 : endsAtDash ? max(500, pauseAfter) : pauseAfter
            let additional = max(0, pause - trailing * 1000 / Self.sampleRate)
            result += converted
            result.append(contentsOf: repeatElement(0, count: additional * Self.sampleRate / 1000))
        }
        return result
    }

    private func infer(_ phonemes: String, speech: SpeechSettings) throws -> [Int16] {
        var error = [CChar](repeating: 0, count: 1024)
        if session == nil {
            guard let handle = vera_open(model.path, Int32(threads), &error, error.count) else {
                throw ParoluError("Ne eblas ŝargi Vera: \(String(cString: error)).")
            }
            session = Session(handle)
        }
        let ids = try configuration.encode(phonemes)
        let scales = [configuration.noise, configuration.length / Float(min(2, max(0.5, speech.rate))), configuration.noiseWidth]
        var buffer: UnsafeMutablePointer<Float>?
        var frames = 0
        let ran = vera_run(session!.handle, ids, ids.count, scales, &buffer, &frames, &error, error.count)
        guard ran != 0, let buffer else { throw ParoluError("La sintezo malsukcesis: \(String(cString: error)).") }
        defer { free(buffer) }
        try Task.checkCancellation()
        let samples = UnsafeBufferPointer(start: buffer, count: frames)
        guard samples.allSatisfy(\.isFinite), let peak = samples.map({ abs($0) }).max(), peak >= 0.000001 else {
            throw ParoluError("La modelo kreis nevalidan aŭ silentan sonon.")
        }
        let gain = Float(min(1, max(0, speech.volume))) / max(peak, 0.01) * 0.95
        return samples.map { Int16(($0 * gain * 32767).rounded()) }
    }

    private static func resample(_ samples: [Int16], sourceRate: Int) throws -> [Int16] {
        if sourceRate == sampleRate { return samples }
        guard !samples.isEmpty,
              let source = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Double(sourceRate), channels: 1, interleaved: false),
              let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Double(sampleRate), channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: source, to: target),
              let input = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: AVAudioFrameCount(samples.count)),
              let destination = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: AVAudioFrameCount(ceil(Double(samples.count) * Double(sampleRate) / Double(sourceRate)) + 256)),
              let inputChannel = input.floatChannelData?[0] else { throw ParoluError("Ne eblas konverti la sonfrekvencon.") }
        input.frameLength = AVAudioFrameCount(samples.count)
        for (index, sample) in samples.enumerated() { inputChannel[index] = Float(sample) / 32768 }
        var pending = true
        var error: NSError?
        let status = converter.convert(to: destination, error: &error) { _, flag in
            if !pending { flag.pointee = .endOfStream; return nil }
            pending = false
            flag.pointee = .haveData
            return input
        }
        guard status != .error, let channel = destination.floatChannelData?[0] else {
            throw error ?? ParoluError("Ne eblas konverti la sonfrekvencon.") as NSError
        }
        return (0..<Int(destination.frameLength)).map { Int16(clamping: Int((min(1, max(-1, channel[$0])) * 32767).rounded())) }
    }
}
