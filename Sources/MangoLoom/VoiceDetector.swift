import AVFoundation
import CoreML

/// In-memory summary of one detected voice on one audio source.
struct VoicePrint {
    let vector: [Float]
    let seconds: Double
    var usable: Bool {
        guard seconds >= 2, !vector.isEmpty, vector.allSatisfy(\.isFinite) else { return false }
        let lengthSquared = vector.reduce(Float.zero) { $0 + $1 * $1 }
        return (0.99...1.01).contains(lengthSquared)
    }
}

/// Per-recording diarization. Persistence is a separate explicit user action.
struct VoiceDetector {
    struct Span {
        var start: Double
        var end: Double
        let voice: Int
    }

    struct Analysis {
        var spans: [Span] = []
        var voices: [Int: VoicePrint] = [:]
    }

    private struct Cluster {
        var vector: [Float]
        var weight: Float
    }

    let folder: URL

    static var bundled: URL? {
        guard let url = Bundle.main.resourceURL?.appendingPathComponent("SpeakerModels"),
              FileManager.default.fileExists(atPath: url.appendingPathComponent("Segmentation.mlmodelc").path)
        else { return nil }
        return url
    }

    private static func unit(_ values: [Float]) -> [Float] {
        let norm = max(0.000001, values.reduce(Float.zero) { $0 + $1 * $1 }.squareRoot())
        return values.map { $0 / norm }
    }

    private static func output(_ model: MLModel, inputs: [String: MLMultiArray], key: String) throws -> MLMultiArray {
        let provider = try MLDictionaryFeatureProvider(dictionary: inputs)
        guard let result = try model.prediction(from: provider).featureValue(for: key)?.multiArrayValue else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return result
    }

    /// Community-1 uses 10 s of 16 kHz mono audio, with 589 frames of
    /// silence, single-speaker and pairwise overlap probabilities.
    func detect(_ url: URL) async throws -> Analysis {
        let config = MLModelConfiguration()
        config.computeUnits = .cpuAndGPU
        func load(_ name: String) throws -> MLModel {
            try MLModel(contentsOf: folder.appendingPathComponent(name + ".mlmodelc"), configuration: config)
        }
        let segmentation = try load("Segmentation")
        let frontend = try load("FBank")
        let encoder = try load("Embedding")
        let audio = try AVAudioFile(forReading: url)
        guard audio.processingFormat.sampleRate == 16000, audio.processingFormat.channelCount == 1,
              let buffer = AVAudioPCMBuffer(pcmFormat: audio.processingFormat, frameCapacity: 160000)
        else { return Analysis() }
        var clusters: [Cluster] = []
        var spans: [Span] = []
        var offset: Int64 = 0
        let length = audio.length
        while offset < length {
            try Task.checkCancellation()
            let final = length - offset <= 160000
            let base = Double(offset) / 16000
            try autoreleasepool {
                audio.framePosition = offset
                try audio.read(into: buffer, frameCount: 160000)
                guard let samples = buffer.floatChannelData?[0], buffer.frameLength > 0 else { return }
                let input = try MLMultiArray(shape: [1, 1, 160000], dataType: .float32)
                let data = input.dataPointer.assumingMemoryBound(to: Float.self)
                data.update(from: samples, count: Int(buffer.frameLength))
                (data + Int(buffer.frameLength)).update(repeating: 0, count: 160000 - Int(buffer.frameLength))
                let logits = try Self.output(segmentation, inputs: ["audio": input], key: "log_probs")
                guard logits.count == 589 * 7 else { throw CocoaError(.fileReadCorruptFile) }
                let frames = min(589, Int(buffer.frameLength) * 589 / 160000)
                var lanes = [Int](repeating: 0, count: frames)
                for t in 0..<frames {
                    let row = t * 7
                    lanes[t] = (0..<7).max { logits[row + $0].floatValue < logits[row + $1].floatValue } ?? 0
                }
                // Only use clean speech to characterize a voice. Process longer
                // turns first and keep simultaneous local voices distinct.
                let counts = (1...3).map { n in lanes.filter { $0 == n }.count }
                guard counts.max() ?? 0 >= 30 else { return }
                let features = try Self.output(frontend, inputs: ["audio": input], key: "fbank_features")
                var ids: [Int: Int] = [:]
                for index in counts.indices.sorted(by: { counts[$0] > counts[$1] }) where counts[index] >= 30 {
                    let lane = index + 1
                    let mask = try MLMultiArray(shape: [1,589], dataType: .float32)
                    for t in 0..<589 { mask[t] = t < frames && lanes[t] == lane ? 1 : 0 }
                    let vector = try Self.output(encoder, inputs: ["fbank_features": features, "weights": mask], key: "embedding")
                    let embedding = Self.unit((0..<vector.count).map { vector[$0].floatValue })
                    guard !embedding.isEmpty, embedding.allSatisfy(\.isFinite) else { continue }
                    let scores = clusters.map { cluster in
                        zip(embedding, cluster.vector).reduce(Float.zero) { $0 + $1.0 * $1.1 }
                    }
                    let weight = Float(counts[index])
                    let best = scores.indices.filter { !ids.values.contains($0) }.max { scores[$0] < scores[$1] }
                    if let best, scores[best] >= 0.42 {
                        let old = clusters[best]
                        clusters[best].vector = Self.unit(zip(old.vector, embedding).map { $0 * old.weight + $1 * weight })
                        clusters[best].weight += weight
                        ids[lane] = best
                    } else if weight >= 50 {
                        ids[lane] = clusters.count
                        clusters.append(Cluster(vector: embedding, weight: weight))
                    }
                }
                // Overlap windows by half, retaining their centres to avoid
                // counting the same words twice or splitting edge syllables.
                for t in lanes.indices {
                    let time = Double(t) * 10 / 589
                    guard (offset == 0 || time >= 2.5), (final || time < 7.5),
                          let id = ids[lanes[t]] else { continue }
                    let start = base + time
                    let end = start + 10.0 / 589
                    if let last = spans.last, last.voice == id, start - last.end < 0.35 {
                        spans[spans.count - 1].end = end
                    } else {
                        spans.append(Span(start: start, end: end, voice: id))
                    }
                }
            }
            if final { break }
            offset += 80000
        }
        let turns = spans.filter { $0.end - $0.start >= 0.15 }
        // A short padded window and a full conversational window can produce
        // very different embeddings of the same voice. Give every profile
        // the same 10-second input, repeating clean speech if necessary.
        var voices: [Int: VoicePrint] = [:]
        for (id, parts) in Dictionary(grouping: turns, by: \.voice) {
            try Task.checkCancellation()
            let clean = parts.filter { $0.end - $0.start > 0.4 }
            guard clean.reduce(0.0, { $0 + $1.end - $1.start }) >= 2 else { continue }
            try autoreleasepool {
                let input = try MLMultiArray(shape: [1, 1, 160000], dataType: .float32)
                let data = input.dataPointer.assumingMemoryBound(to: Float.self)
                var used = 0
                for part in clean.sorted(by: { $0.end - $0.start > $1.end - $1.start }) {
                    let count = min(160000 - used, Int((part.end - part.start - 0.08) * 16000))
                    if count <= 0 { break }
                    audio.framePosition = Int64((part.start + 0.04) * 16000)
                    try audio.read(into: buffer, frameCount: AVAudioFrameCount(count))
                    if let samples = buffer.floatChannelData?[0] {
                        (data + used).update(from: samples, count: Int(buffer.frameLength))
                        used += Int(buffer.frameLength)
                    }
                }
                guard used >= 32000 else { return }
                for i in used..<160000 { data[i] = data[i % used] }
                let features = try Self.output(frontend, inputs: ["audio": input], key: "fbank_features")
                let mask = try MLMultiArray(shape: [1,589], dataType: .float32)
                mask.dataPointer.assumingMemoryBound(to: Float.self).update(repeating: 1, count: 589)
                let vector = try Self.output(encoder, inputs: ["fbank_features": features, "weights": mask], key: "embedding")
                let embedding = Self.unit((0..<vector.count).map { vector[$0].floatValue })
                voices[id] = VoicePrint(vector: embedding, seconds: Double(used) / 16000)
            }
        }
        return Analysis(spans: turns, voices: voices)
    }
}
