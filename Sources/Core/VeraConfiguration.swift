import Foundation

struct VeraConfiguration {
    private struct Raw: Decodable {
        struct Audio: Decodable { let sample_rate: Int }
        struct Inference: Decodable {
            let noise_scale: Float?
            let length_scale: Float?
            let noise_w: Float?
        }
        struct Piper: Decodable { let voice: String }
        let audio: Audio
        let inference: Inference?
        let phoneme_type: String
        let espeak: Piper?
        let num_symbols: Int
        let num_speakers: Int?
        let default_speaker_id: Int?
        let phoneme_id_map: [String: [Int64]]
        let vowel_clusters: [[String]]?
    }

    let sampleRate: Int
    let noise: Float
    let length: Float
    let noiseWidth: Float
    private let phonemeIDs: [String: [Int64]]
    private let clusters: Set<String>
    private let clusterLength: Int

    init(data: Data) throws {
        let config = try JSONDecoder().decode(Raw.self, from: data)
        // The central Piper config can label the Esperanto IPA table "espeak".
        guard config.phoneme_type == "ipa" || (config.phoneme_type == "espeak" && config.espeak?.voice == "eo"),
              (8000...192000).contains(config.audio.sample_rate), (config.num_speakers ?? 1) == 1,
              (config.default_speaker_id ?? 0) == 0 else {
            throw ParoluError("La agordo de la modelo Vera ne validas.")
        }
        sampleRate = config.audio.sample_rate
        noise = config.inference?.noise_scale ?? 0.667
        length = config.inference?.length_scale ?? 1
        noiseWidth = config.inference?.noise_w ?? 0.8
        let phonemeIDs = config.phoneme_id_map
        guard noise.isFinite, noise >= 0, length.isFinite, length > 0, noiseWidth.isFinite, noiseWidth >= 0,
              ["^", "_", "$", " "].allSatisfy({ phonemeIDs[$0] != nil }),
              phonemeIDs.allSatisfy({ !$0.key.isEmpty && !$0.value.isEmpty && $0.value.allSatisfy { $0 >= 0 && $0 < config.num_symbols } }) else {
            throw ParoluError("La sintezaj parametroj aŭ la fonemaro de Vera ne validas.")
        }
        let fields = config.vowel_clusters ?? []
        guard fields.allSatisfy({ $0.count > 1 && !$0.contains("") && phonemeIDs[$0.joined()] != nil }) else {
            throw ParoluError("Mankas identigilo por vokalgrupo de Vera.")
        }
        self.phonemeIDs = phonemeIDs
        clusters = Set(fields.map { $0.joined() })
        clusterLength = clusters.map { $0.unicodeScalars.count }.max() ?? 1
    }

    func encode(_ phonemes: String) throws -> [Int64] {
        let symbols = phonemes.decomposedStringWithCanonicalMapping.unicodeScalars.map(String.init)
        var ids = [Int64]()
        func append(_ symbol: String) throws {
            guard let values = phonemeIDs[symbol] else { throw ParoluError("Nekonata fonemo por Vera: '\(symbol)'.") }
            ids.append(contentsOf: values)
        }
        try append("^")
        try append("_")
        var index = 0
        while index < symbols.count {
            var length = min(clusterLength, symbols.count - index)
            var symbol = symbols[index]
            while length > 1 {
                let candidate = symbols[index..<(index + length)].joined()
                if clusters.contains(candidate) {
                    symbol = candidate
                    break
                }
                length -= 1
            }
            try append(symbol)
            try append("_")
            index += length
        }
        try append("$")
        return ids
    }
}
