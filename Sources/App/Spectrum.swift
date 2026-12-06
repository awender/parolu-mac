import AVFoundation
import Foundation

// Each position represents the same frequency band throughout playback.
enum Spectrum {
    static func shape(rate: Double, count: Int, sample: (Int) -> Double) -> [Double] {
        let frequencies = [180.0, 450, 1000, 2200, 5000]
        let coefficients = frequencies.map { 1 - exp(-2 * .pi * $0 / rate) }
        var filters = [Double](repeating: 0, count: 5)
        var energy = [Double](repeating: 0, count: 6)
        var measured = 0
        for index in 0..<count {
            let frame = sample(index)
            var previous = 0.0
            let measure = index >= count - Int(rate * 0.04)
            for band in filters.indices {
                filters[band] += coefficients[band] * (frame - filters[band])
                let filtered = filters[band] - previous
                if measure { energy[band] += filtered * filtered }
                previous = filters[band]
            }
            if measure {
                energy[5] += (frame - previous) * (frame - previous)
                measured += 1
            }
        }
        let bands = energy.map { sqrt($0 / Double(max(1, measured))) }
        return (0..<48).map { index in
            let x = Double(index) / 47
            let position = x * 5
            let band = min(4, Int(position))
            let fraction = position - Double(band)
            return min(1, 4 * (bands[band] * (1 - fraction) + bands[band + 1] * fraction) * sin(.pi * x))
        }
    }

    static func at(_ seconds: Double, file: AVAudioFile) throws -> [Double] {
        let rate = file.processingFormat.sampleRate
        let end = min(file.length, AVAudioFramePosition(seconds * rate))
        let start = max(0, end - AVAudioFramePosition(rate * 0.055))
        guard end > start,
              let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(end - start)),
              let samples = buffer.floatChannelData else { return [] }
        file.framePosition = start
        try file.read(into: buffer)
        let channels = Int(buffer.format.channelCount)
        return shape(rate: rate, count: Int(buffer.frameLength)) { index in
            var mono = 0.0
            for channel in 0..<channels { mono += Double(samples[channel][index]) }
            return mono / Double(channels)
        }
    }

    static func at(_ seconds: Double, samples: [Int16]) -> [Double] {
        let rate = Double(VeraEngine.sampleRate)
        let end = min(samples.count, max(0, Int(seconds * rate)))
        let start = max(0, end - Int(rate * 0.055))
        return shape(rate: rate, count: end - start) { Double(samples[start + $0]) / 32768 }
    }
}
