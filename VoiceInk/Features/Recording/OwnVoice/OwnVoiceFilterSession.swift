import AVFoundation
import FluidAudio
import Foundation
import os

/// Filters one recording. Audio arrives while recording and is analyzed in the background: each
/// finished 10 s window in full, and the window in progress every 2 s (stretch checks only), so
/// that stopping only has to analyze the last window and the last moments of speech.
final class OwnVoiceFilterSession: @unchecked Sendable {
    struct Result: Sendable {
        /// The filtered recording, or nil when nothing needed muting.
        let filteredURL: URL?
        let mutedSeconds: Double
        let stopLatency: TimeInterval
        let summary: String
    }

    private let analyzer: OwnVoiceAnalyzer
    private let profile: [Float]
    private let logger = Logger(subsystem: AppConstants.logSubsystem, category: "OwnVoiceFilter")

    private static let provisionalInterval = 2 * OwnVoiceAnalysis.sampleRate
    private static let provisionalMinimum = 3 * OwnVoiceAnalysis.sampleRate / 2
    /// Stretches this close to the live edge wait for more audio.
    private static let liveEdgeMargin = OwnVoiceAnalysis.sampleRate / 2
    private static let provisionalWindowIDBase = 10_000

    private struct State {
        var samples: [Float] = []
        var analyzedWindows = 0
        var provisionalUpTo = 0
        var provisionalPasses = 0
        var isCancelled = false
        var isFinishing = false
        var speakers: [OwnVoiceLocalSpeaker] = []
        var stretches: [OwnVoiceStretchScore] = []
        var verifiedFrames = Set<Int>()
        var backgroundTask: Task<Void, Never>?
        var failed = false
    }

    private enum Job {
        case window(index: Int, samples: [Float], verified: Set<Int>)
        case provisional(pass: Int, begin: Int, samples: [Float], verified: Set<Int>)
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    init(analyzer: OwnVoiceAnalyzer, profile: [Float]) {
        self.analyzer = analyzer
        self.profile = profile
    }

    /// 16 kHz mono Int16 PCM from the recorder's processing queue.
    func append(_ data: Data) {
        let count = data.count / MemoryLayout<Int16>.size
        guard count > 0 else { return }
        var chunk = [Float](repeating: 0, count: count)
        data.withUnsafeBytes { raw in
            let pcm = raw.bindMemory(to: Int16.self)
            for i in 0..<count { chunk[i] = Float(pcm[i]) / 32_768 }
        }
        let samples = chunk
        state.withLock { state in
            state.samples.append(contentsOf: samples)
            guard state.backgroundTask == nil, Self.nextJob(&state, claim: false) != nil else { return }
            state.backgroundTask = Task.detached(priority: .utility) { [weak self] in
                await self?.runBackgroundJobs()
            }
        }
    }

    func cancel() {
        let task = state.withLock { state -> Task<Void, Never>? in
            state.isCancelled = true
            return state.backgroundTask
        }
        task?.cancel()
    }

    /// The next piece of background work, if any. With `claim`, marks it as taken.
    private static func nextJob(_ state: inout State, claim: Bool) -> Job? {
        guard !state.isCancelled, !state.isFinishing, !state.failed else { return nil }
        let total = state.samples.count
        let window = OwnVoiceAnalysis.windowSamples
        if state.analyzedWindows < total / window {
            let index = state.analyzedWindows
            guard claim else { return .window(index: index, samples: [], verified: []) }
            return .window(index: index, samples: Array(state.samples[0..<((index + 1) * window)]), verified: state.verifiedFrames)
        }
        guard total >= provisionalMinimum, total - state.provisionalUpTo >= provisionalInterval else { return nil }
        let windowStart = state.analyzedWindows * window
        let begin = total - windowStart >= provisionalMinimum ? windowStart : max(0, total - window)
        guard claim else { return .provisional(pass: 0, begin: begin, samples: [], verified: []) }
        let pass = state.provisionalPasses
        state.provisionalPasses += 1
        state.provisionalUpTo = total
        return .provisional(pass: pass, begin: begin, samples: state.samples, verified: state.verifiedFrames)
    }

    private func runBackgroundJobs() async {
        while true {
            let job = state.withLock { state -> Job? in
                let job = Self.nextJob(&state, claim: true)
                if job == nil { state.backgroundTask = nil }
                return job
            }
            guard let job else { return }
            do {
                switch job {
                case .window(let index, let samples, let verified):
                    let analysis = try await analyzer.analyzeWindow(
                        samples,
                        begin: index * OwnVoiceAnalysis.windowSamples,
                        windowID: index,
                        profile: profile,
                        verified: verified
                    )
                    record(analysis)
                    state.withLock { $0.analyzedWindows = index + 1 }
                case .provisional(let pass, let begin, let samples, let verified):
                    let analysis = try await analyzer.analyzeWindow(
                        samples,
                        begin: begin,
                        windowID: Self.provisionalWindowIDBase + pass,
                        profile: profile,
                        verified: verified,
                        includeSpeakers: false,
                        stretchEndFrame: OwnVoiceAnalysis.frameIndex(forSample: samples.count - Self.liveEdgeMargin)
                    )
                    record(analysis)
                }
            } catch {
                logger.error("Own voice analysis failed: \(error.localizedDescription, privacy: .public)")
                state.withLock { state in
                    state.failed = true
                    state.backgroundTask = nil
                }
                return
            }
        }
    }

    private func record(_ analysis: OwnVoiceAnalyzer.WindowAnalysis) {
        state.withLock { state in
            state.speakers += analysis.speakers
            state.stretches += analysis.stretches
            for stretch in analysis.stretches { state.verifiedFrames.formUnion(stretch.frames) }
        }
    }

    /// Finishes the analysis using the saved recording and writes a filtered copy when other
    /// voices need muting.
    func finish(recordingURL: URL) async -> Result {
        let stopStart = Date()
        let running = state.withLock { state -> Task<Void, Never>? in
            state.isFinishing = true
            return state.backgroundTask
        }
        await running?.value

        do {
            let recording = try AudioConverter().resampleAudioFile(recordingURL)
            guard recording.count >= OwnVoiceAnalysis.sampleRate / 2 else {
                return Result(filteredURL: nil, mutedSeconds: 0, stopLatency: Date().timeIntervalSince(stopStart), summary: "too short")
            }
            let windowsDone = state.withLock { state -> Int in
                guard state.failed else { return state.analyzedWindows }
                state.speakers = []
                state.stretches = []
                state.verifiedFrames = []
                return 0
            }

            // Windows the background pass did not reach, then one ending at the recording's end.
            var starts: [Int] = []
            var begin = windowsDone * OwnVoiceAnalysis.windowSamples
            while begin + OwnVoiceAnalysis.windowSamples < recording.count {
                starts.append(begin)
                begin += OwnVoiceAnalysis.windowSamples
            }
            let lastStart = max(0, recording.count - OwnVoiceAnalysis.windowSamples)
            if windowsDone * OwnVoiceAnalysis.windowSamples < recording.count || starts.isEmpty {
                if !(windowsDone > 0 && lastStart == (windowsDone - 1) * OwnVoiceAnalysis.windowSamples) {
                    starts.append(lastStart)
                }
            }
            for (k, start) in starts.enumerated() {
                let verified = state.withLock { $0.verifiedFrames }
                let analysis = try await analyzer.analyzeWindow(
                    recording,
                    begin: start,
                    windowID: windowsDone + k,
                    profile: profile,
                    verified: verified,
                    minimalCover: true
                )
                record(analysis)
            }

            let (allSpeakers, allStretches) = state.withLock { ($0.speakers, $0.stretches) }
            let decision = OwnVoiceAnalysis.decide(
                speakers: allSpeakers,
                stretches: allStretches,
                profile: profile,
                totalSamples: recording.count
            )
            let summary =
                decision.voices.map {
                    String(format: "%.2f/%.1fs%@", $0.similarity, $0.seconds, $0.kept ? "+" : "-")
                }.joined(separator: " ") + " stretches=\(decision.mutedStretches)"

            guard decision.mutesAnything else {
                return Result(filteredURL: nil, mutedSeconds: 0, stopLatency: Date().timeIntervalSince(stopStart), summary: summary)
            }
            let filtered = OwnVoiceAnalysis.apply(decision, to: recording)
            let mutedFrames = decision.keep.filter { !$0 }.count
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("SpeakOwnVoice-\(UUID().uuidString).wav")
            try Self.writeWAV(filtered, to: url)
            return Result(
                filteredURL: url,
                mutedSeconds: Double(mutedFrames) * OwnVoiceAnalysis.frameStep,
                stopLatency: Date().timeIntervalSince(stopStart),
                summary: summary
            )
        } catch {
            logger.error("Own voice filter skipped: \(error.localizedDescription, privacy: .public)")
            return Result(filteredURL: nil, mutedSeconds: 0, stopLatency: Date().timeIntervalSince(stopStart), summary: "failed")
        }
    }

    static func writeWAV(_ samples: [Float], to url: URL) throws {
        guard let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1),
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)),
            let channel = buffer.floatChannelData?[0]
        else { throw CocoaError(.fileWriteUnknown) }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { channel.update(from: $0.baseAddress!, count: samples.count) }
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 16_000,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
        ]
        let file = try AVAudioFile(forWriting: url, settings: settings)
        try file.write(from: buffer)
    }
}
