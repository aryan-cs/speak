import CoreML
import FluidAudio
import Foundation

/// One voice the segmenter found inside a 10 s analysis window.
struct OwnVoiceLocalSpeaker: Sendable {
    /// Analysis window this speaker came from; two speakers from one window are never the same voice.
    let windowID: Int
    /// First sample of the analysis window in the recording.
    let offset: Int
    /// Speaking activity per segmentation frame, starting at `offset`.
    let frames: [Float]
    /// Seconds this speaker talks alone.
    let cleanSeconds: Double
    /// L2-normalized voice embedding.
    let embedding: [Float]
}

/// How much one short stretch of a speaker's audio sounds like the profile.
struct OwnVoiceStretchScore: Sendable {
    /// Speaker the stretch belongs to (`windowID * 4 + speaker index`).
    let group: Int
    /// Recording frames where that speaker talks inside the stretch.
    let frames: [Int]
    let score: Float
}

enum OwnVoiceAnalysis {
    static let sampleRate = 16_000
    /// pyannote segmentation frame step.
    static let frameStep = 0.016875
    static let windowSamples = 160_000
    static let framesPerWindow = 589

    static func frameIndex(forSample sample: Int) -> Int {
        Int(Double(sample) / Double(sampleRate) / frameStep)
    }

    static func frameCount(forSamples samples: Int) -> Int {
        Int((Double(samples) / Double(sampleRate) / frameStep).rounded(.up))
    }

    static func dot(_ a: [Float], _ b: [Float]) -> Float {
        var sum: Float = 0
        for i in 0..<min(a.count, b.count) { sum += a[i] * b[i] }
        return sum
    }

    static func normalized(_ v: [Float]) -> [Float] {
        let norm = sqrt(dot(v, v))
        return norm > 0 ? v.map { $0 / norm } : v
    }

    /// The analysis window starting at `begin`, 10 s long. Zero padding distorts the embeddings,
    /// so a shorter stretch is repeated (with a short gap) to fill it.
    static func analysisWindow(_ samples: [Float], begin: Int) -> (audio: [Float], realSamples: Int) {
        let real = max(0, min(windowSamples, samples.count - begin))
        var audio = Array(samples[begin..<(begin + real)])
        if audio.count < windowSamples, real > 0 {
            let unit = audio + [Float](repeating: 0, count: 1_600)
            while audio.count < windowSamples { audio += unit }
            audio = Array(audio.prefix(windowSamples))
        } else if real == 0 {
            audio = [Float](repeating: 0, count: windowSamples)
        }
        return (audio, real)
    }

    struct Decision: Sendable {
        /// Keep (true) or mute (false) per segmentation frame.
        let keep: [Bool]
        /// Similarity to the profile and talk time of each voice, and whether it was kept.
        let voices: [(similarity: Float, seconds: Double, kept: Bool)]
        let mutedStretches: Int

        var mutesAnything: Bool { keep.contains(false) }
    }

    /// Groups the recording's speakers into voices, keeps the voice most like the profile (and any
    /// voice nearly as close), then mutes stretches where only other voices talk. Short stretches
    /// inside a kept voice that clearly don't sound like the profile are muted too: the segmenter
    /// sometimes lumps two people who talk back to back into one speaker.
    static func decide(
        speakers: [OwnVoiceLocalSpeaker],
        stretches: [OwnVoiceStretchScore],
        profile: [Float],
        totalSamples: Int
    ) -> Decision {
        let totalFrames = max(1, frameCount(forSamples: totalSamples))
        var groups: [[Int]] = speakers.indices.filter { speakers[$0].cleanSeconds >= 1.0 }.map { [$0] }

        func centroid(_ group: [Int]) -> [Float] {
            var sum = [Float](repeating: 0, count: speakers[group[0]].embedding.count)
            for i in group {
                let weight = Float(max(speakers[i].cleanSeconds, 0.1))
                for k in sum.indices { sum[k] += speakers[i].embedding[k] * weight }
            }
            return normalized(sum)
        }

        while groups.count > 1 {
            var best: (a: Int, b: Int, similarity: Float) = (0, 0, -1)
            for a in 0..<groups.count {
                for b in (a + 1)..<groups.count {
                    let windowsA = Set(groups[a].map { speakers[$0].windowID })
                    let windowsB = Set(groups[b].map { speakers[$0].windowID })
                    guard windowsA.isDisjoint(with: windowsB) else { continue }
                    let similarity = dot(centroid(groups[a]), centroid(groups[b]))
                    if similarity > best.similarity { best = (a, b, similarity) }
                }
            }
            guard best.similarity >= 0.45 else { break }
            groups[best.a] += groups[best.b]
            groups.remove(at: best.b)
        }

        // Without a voice long enough to judge there is nothing to compare; keep everything.
        guard !groups.isEmpty else {
            return Decision(keep: [Bool](repeating: true, count: totalFrames), voices: [], mutedStretches: 0)
        }

        let centroids = groups.map(centroid)
        let similarities = centroids.map { dot($0, profile) }
        let bestSimilarity = similarities.max() ?? 0
        let bestCentroid = centroids[similarities.firstIndex(of: bestSimilarity) ?? 0]
        var keptSpeakers = Set<Int>()
        var voices: [(similarity: Float, seconds: Double, kept: Bool)] = []
        for (index, group) in groups.enumerated() {
            let similarity = similarities[index]
            // The segmenter can split one person into two speakers within a window; those halves
            // sound far more alike than two different people do.
            let keep =
                similarity >= bestSimilarity - 0.15 || similarity >= 0.45
                || dot(centroids[index], bestCentroid) >= 0.5
            if keep { keptSpeakers.formUnion(group) }
            voices.append((similarity, group.reduce(0) { $0 + speakers[$1].cleanSeconds }, keep))
        }
        let keptCentroids = groups.indices.filter { voices[$0].kept }.map { centroids[$0] }
        let otherCentroids = groups.indices.filter { !voices[$0].kept }.map { centroids[$0] }
        for i in speakers.indices where speakers[i].cleanSeconds < 1.0 {
            let toKept = keptCentroids.map { dot($0, speakers[i].embedding) }.max() ?? -1
            let toOther = otherCentroids.map { dot($0, speakers[i].embedding) }.max() ?? -1
            if toKept >= toOther { keptSpeakers.insert(i) }
        }

        // Stretch scores: average per speaker, then the best speaker at each frame. A stretch only
        // counts against the frames of the speaker it was measured on.
        var stretchSum: [Int: [Int: (sum: Float, count: Int)]] = [:]
        for stretch in stretches {
            for frame in stretch.frames where frame >= 0 && frame < totalFrames {
                var entry = stretchSum[stretch.group, default: [:]][frame] ?? (0, 0)
                entry.sum += stretch.score
                entry.count += 1
                stretchSum[stretch.group, default: [:]][frame] = entry
            }
        }
        var bestStretch = [Float?](repeating: nil, count: totalFrames)
        for (_, frames) in stretchSum {
            for (frame, entry) in frames {
                let mean = entry.sum / Float(entry.count)
                bestStretch[frame] = max(bestStretch[frame] ?? -1, mean)
            }
        }
        // Another microphone can lower every score; never set the bar above what the best voice allows.
        let stretchThreshold = min(0.2, bestSimilarity - 0.4)

        // Frames where more than one speaker of the same window talks: overlapping speech is never
        // muted on a stretch score, since a stretch there may have measured the other person.
        var overlapping = Set<Int>()
        for windowID in Set(speakers.map(\.windowID)) {
            var talkers: [Int: Int] = [:]
            for speaker in speakers where speaker.windowID == windowID {
                let base = frameIndex(forSample: speaker.offset)
                for (f, activity) in speaker.frames.enumerated() where activity > 0 { talkers[base + f, default: 0] += 1 }
            }
            for (frame, count) in talkers where count > 1 { overlapping.insert(frame) }
        }

        var keptAt = [Bool](repeating: false, count: totalFrames)
        var otherAt = [Bool](repeating: false, count: totalFrames)
        var mutedStretchFrames = Set<Int>()
        for i in speakers.indices {
            let base = frameIndex(forSample: speakers[i].offset)
            for (f, activity) in speakers[i].frames.enumerated() where activity > 0 {
                let frame = base + f
                guard frame < totalFrames else { continue }
                if keptSpeakers.contains(i) {
                    if let score = bestStretch[frame], score < stretchThreshold, !overlapping.contains(frame) {
                        otherAt[frame] = true
                        mutedStretchFrames.insert(frame)
                    } else {
                        keptAt[frame] = true
                    }
                } else {
                    otherAt[frame] = true
                }
            }
        }

        // Another voice wins over the cushion around yours, never over your own speech.
        var keep = [Bool](repeating: true, count: totalFrames)
        let otherPad = Int(0.08 / frameStep)
        for (f, isOther) in otherAt.enumerated() where isOther {
            for k in max(0, f - otherPad)...min(totalFrames - 1, f + otherPad) where !keptAt[k] { keep[k] = false }
        }
        let keptPad = Int(0.2 / frameStep)
        for (f, isKept) in keptAt.enumerated() where isKept {
            for k in max(0, f - keptPad)...min(totalFrames - 1, f + keptPad) where !otherAt[k] { keep[k] = true }
        }

        var mutedStretches = 0
        var previousMuted = false
        for f in 0..<totalFrames {
            let muted = mutedStretchFrames.contains(f)
            if muted && !previousMuted { mutedStretches += 1 }
            previousMuted = muted
        }
        return Decision(keep: keep, voices: voices, mutedStretches: mutedStretches)
    }

    /// Applies a keep/mute mask with 10 ms fades.
    static func apply(_ decision: Decision, to samples: [Float]) -> [Float] {
        guard !decision.keep.isEmpty else { return samples }
        var output = samples
        var gain: Float = decision.keep[0] ? 1 : 0
        let step: Float = 1.0 / 160
        for n in samples.indices {
            let frame = min(decision.keep.count - 1, frameIndex(forSample: n))
            let target: Float = decision.keep[frame] ? 1 : 0
            if gain < target { gain = min(target, gain + step) } else if gain > target { gain = max(target, gain - step) }
            output[n] = samples[n] * gain
        }
        return output
    }
}

/// Runs the segmentation and voice-embedding models. Calls are serialized.
actor OwnVoiceAnalyzer {
    private let segmentationModel: MLModel
    private let segmenter = SegmentationProcessor()
    private let extractor: EmbeddingExtractor

    init(models: DiarizerModels) {
        segmentationModel = models.segmentationModel
        extractor = EmbeddingExtractor(embeddingModel: models.embeddingModel)
    }

    /// Downloads the models once (about 13 MB) and loads them on the CPU and GPU, leaving the
    /// Neural Engine to Parakeet.
    static func load() async throws -> OwnVoiceAnalyzer {
        let configuration = MLModelConfiguration()
        configuration.computeUnits = .cpuAndGPU
        let models = try await DiarizerModels.download(configuration: configuration)
        return OwnVoiceAnalyzer(models: models)
    }

    struct WindowAnalysis: Sendable {
        let speakers: [OwnVoiceLocalSpeaker]
        let stretches: [OwnVoiceStretchScore]
    }

    /// Speakers in the 10 s window starting at `begin`, plus 1.5 s stretch scores (every 0.5 s) for
    /// each speaker's talking. Stretches whose frames are all in `verified`, or that end at or after
    /// `stretchEndFrame`, are skipped. With `includeSpeakers` false only stretches are measured. With
    /// `minimalCover`, only as few stretches as cover the unverified talking are measured (when stopping).
    func analyzeWindow(
        _ samples: [Float],
        begin: Int,
        windowID: Int,
        profile: [Float]?,
        verified: Set<Int> = [],
        includeSpeakers: Bool = true,
        stretchEndFrame: Int? = nil,
        minimalCover: Bool = false
    ) throws -> WindowAnalysis {
        let (audio, real) = OwnVoiceAnalysis.analysisWindow(samples, begin: begin)
        guard real > 0 else { return WindowAnalysis(speakers: [], stretches: []) }
        let (segments, _) = try segmenter.getSegments(audioChunk: audio[...], segmentationModel: segmentationModel)
        let frames = segments[0]
        guard let speakerCount = frames.first?.count else { return WindowAnalysis(speakers: [], stretches: []) }
        let step = OwnVoiceAnalysis.frameStep
        let realFrames = min(frames.count, Int(Double(real) / Double(OwnVoiceAnalysis.sampleRate) / step))
        let base = OwnVoiceAnalysis.frameIndex(forSample: begin)

        // Every embedding this window needs, measured three at a time.
        enum Request {
            case speaker(index: Int, active: Double, clean: Double)
            case stretch(group: Int, frames: [Int])
        }
        var requests: [(request: Request, mask: [Float])] = []
        let maskLength = OwnVoiceAnalysis.framesPerWindow

        for s in 0..<speakerCount {
            let activity = frames.prefix(realFrames).map { $0[s] }
            let active = Double(activity.reduce(0, +)) * step
            guard active >= 0.3 else { continue }
            if includeSpeakers {
                let clean = frames.map { frame in frame.reduce(0, +) < 2 ? frame[s] : 0 }
                let cleanSeconds = Double(clean.prefix(realFrames).reduce(0, +)) * step
                requests.append((.speaker(index: s, active: active, clean: cleanSeconds), clean))
            }
            guard profile != nil else { continue }
            let stretchFrames = Int(1.5 / step)
            let hopFrames = Int(0.5 / step)
            var candidates: [[Int]] = []
            var start = 0
            while start < activity.count {
                let end = min(activity.count, start + stretchFrames)
                let talking = (start..<end).filter { activity[$0] > 0 }
                if Double(talking.count) * step >= 0.6 { candidates.append(talking) }
                if end == activity.count { break }
                start += hopFrames
            }
            // A speaker with a single stretch is judged as a whole.
            guard candidates.count > 1 else { continue }
            var covered = Set<Int>()
            let ordered = minimalCover ? Array(candidates.reversed()) : candidates
            for talking in ordered {
                guard let last = talking.last else { continue }
                if let stretchEndFrame, base + last >= stretchEndFrame { continue }
                let unverified = talking.filter { !verified.contains(base + $0) }
                guard !unverified.isEmpty else { continue }
                if minimalCover {
                    guard unverified.contains(where: { !covered.contains($0) }) else { continue }
                    covered.formUnion(talking)
                }
                var mask = [Float](repeating: 0, count: maskLength)
                for f in talking where f < maskLength { mask[f] = activity[f] }
                requests.append((.stretch(group: windowID * 4 + s, frames: talking.map { base + $0 }), mask))
            }
        }

        var speakers: [OwnVoiceLocalSpeaker] = []
        var stretches: [OwnVoiceStretchScore] = []
        for batchStart in stride(from: 0, to: requests.count, by: 3) {
            let batch = Array(requests[batchStart..<min(requests.count, batchStart + 3)])
            var masks = batch.map(\.mask)
            while masks.count < 3 { masks.append([Float](repeating: 0, count: maskLength)) }
            let embeddings = try extractor.getEmbeddings(audio: audio, masks: masks, minActivityThreshold: 10)
            for (k, item) in batch.enumerated() where k < embeddings.count {
                let embedding = OwnVoiceAnalysis.normalized(embeddings[k])
                switch item.request {
                case .speaker(let index, _, let clean):
                    speakers.append(
                        OwnVoiceLocalSpeaker(
                            windowID: windowID,
                            offset: begin,
                            frames: frames.prefix(realFrames).map { $0[index] },
                            cleanSeconds: clean,
                            embedding: embedding
                        ))
                case .stretch(let group, let stretchFrames):
                    if let profile {
                        stretches.append(
                            OwnVoiceStretchScore(group: group, frames: stretchFrames, score: OwnVoiceAnalysis.dot(embedding, profile)))
                    }
                }
            }
        }
        return WindowAnalysis(speakers: speakers, stretches: stretches)
    }
}
