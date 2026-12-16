import FluidAudio
import Foundation
import os

/// The user's voice, learned from their own recordings.
struct OwnVoiceProfile: Codable, Sendable {
    static let currentModel = "wespeaker_v2"

    var model: String
    var embedding: [Float]
    var recordingCount: Int
    var sampleCount: Int
    var builtAt: Date
}

enum OwnVoiceSettings {
    static let isEnabledKey = "OwnVoiceFilterEnabled"
    static let isVoiceIsolationEnabledKey = "AppleVoiceIsolationEnabled"

    static var isEnabled: Bool { UserDefaults.standard.bool(forKey: isEnabledKey) }
    static var isVoiceIsolationEnabled: Bool { UserDefaults.standard.bool(forKey: isVoiceIsolationEnabledKey) }
}

/// Owns the voice profile and the models, and starts a filter session per recording.
@MainActor
final class OwnVoiceFilter: ObservableObject {
    static let shared = OwnVoiceFilter()

    enum Status: Equatable {
        case off
        case learning(progress: Double)
        case ready(recordings: Int)
        case needsRecordings
        case failed(String)
    }

    @Published private(set) var status: Status = .off

    private(set) var profile: OwnVoiceProfile?
    private var analyzer: OwnVoiceAnalyzer?
    private var preparationTask: Task<Void, Never>?
    private let logger = Logger(subsystem: AppConstants.logSubsystem, category: "OwnVoiceFilter")

    /// Profiles older than this are relearned in the background so a new microphone or voice is picked up.
    private let profileMaxAge: TimeInterval = 30 * 24 * 3600
    private let minimumRecordings = 8

    private init() {}

    nonisolated private static var profileURL: URL {
        AppConstants.applicationSupportDirectory.appendingPathComponent("OwnVoiceProfile.json")
    }
    nonisolated private static var recordingsDirectory: URL { AppConstants.recordingsDirectory }

    /// Loads the saved profile and models, learning the profile first if needed. Safe to call repeatedly.
    func prepareIfEnabled() {
        guard OwnVoiceSettings.isEnabled else {
            status = .off
            return
        }
        guard preparationTask == nil else { return }
        if profile == nil, let saved = Self.loadSavedProfile(), saved.model == OwnVoiceProfile.currentModel {
            profile = saved
        }
        if let profile, analyzer != nil, Date().timeIntervalSince(profile.builtAt) < profileMaxAge {
            status = .ready(recordings: profile.recordingCount)
            return
        }
        let needsLearning = profile.map { Date().timeIntervalSince($0.builtAt) >= profileMaxAge } ?? true
        preparationTask = Task { [weak self] in
            await self?.prepare(relearn: needsLearning)
            self?.preparationTask = nil
        }
    }

    /// Learns the profile again from the latest recordings.
    func relearn() {
        preparationTask?.cancel()
        preparationTask = Task { [weak self] in
            await self?.prepare(relearn: true)
            self?.preparationTask = nil
        }
    }

    func disable() {
        preparationTask?.cancel()
        preparationTask = nil
        status = .off
    }

    /// A session for the recording that is starting, or nil when the filter is off or not ready.
    func makeSession() -> OwnVoiceFilterSession? {
        guard OwnVoiceSettings.isEnabled, let analyzer, let profile else { return nil }
        return OwnVoiceFilterSession(analyzer: analyzer, profile: profile.embedding)
    }

    private func prepare(relearn: Bool) async {
        do {
            if analyzer == nil {
                status = .learning(progress: 0)
                analyzer = try await OwnVoiceAnalyzer.load()
            }
            guard let analyzer, !Task.isCancelled else { return }
            if relearn || profile == nil {
                status = .learning(progress: 0)
                let recordings = Self.profileRecordings()
                let built = try await Self.buildProfile(from: recordings, analyzer: analyzer) { [weak self] progress in
                    await MainActor.run { self?.status = .learning(progress: progress) }
                }
                guard !Task.isCancelled else { return }
                if let built, built.recordingCount >= minimumRecordings {
                    profile = built
                    Self.save(built)
                    logger.notice(
                        "Own voice profile learned from \(built.recordingCount, privacy: .public) recordings (\(built.sampleCount, privacy: .public) samples)"
                    )
                } else if profile == nil {
                    status = .needsRecordings
                    return
                }
            }
            if let profile { status = .ready(recordings: profile.recordingCount) }
        } catch {
            guard !Task.isCancelled else { return }
            logger.error("Own voice filter unavailable: \(error.localizedDescription, privacy: .public)")
            status = .failed(error.localizedDescription)
        }
    }

    /// Up to 80 recent recordings between 2 s and 60 s, spread over the latest 600.
    nonisolated private static func profileRecordings() -> [URL] {
        let fileManager = FileManager.default
        guard
            let files = try? fileManager.contentsOfDirectory(
                at: recordingsDirectory,
                includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey]
            )
        else { return [] }
        let usable = files.filter { $0.pathExtension == "wav" }
            .compactMap { url -> (URL, Date)? in
                guard let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]),
                    let size = values.fileSize, let date = values.contentModificationDate
                else { return nil }
                let seconds = Double(size - 44) / 32_000
                return (2...60).contains(seconds) ? (url, date) : nil
            }
            .sorted { $0.1 > $1.1 }
            .prefix(600)
            .map(\.0)
        let stride = max(1, usable.count / 80)
        return Swift.stride(from: 0, to: usable.count, by: stride).prefix(80).map { usable[$0] }
    }

    /// Averages each recording's main voice, then drops outliers (recordings of someone else).
    nonisolated private static func buildProfile(
        from recordings: [URL],
        analyzer: OwnVoiceAnalyzer,
        progress: @escaping @Sendable (Double) async -> Void
    ) async throws -> OwnVoiceProfile? {
        let converter = AudioConverter()
        var embeddings: [[Float]] = []
        var usedRecordings = 0
        for (index, url) in recordings.enumerated() {
            try Task.checkCancellation()
            guard let samples = try? converter.resampleAudioFile(url), !samples.isEmpty else { continue }
            var starts: [Int] = []
            var begin = 0
            while begin + OwnVoiceAnalysis.windowSamples < samples.count {
                starts.append(begin)
                begin += OwnVoiceAnalysis.windowSamples
            }
            starts.append(max(0, samples.count - OwnVoiceAnalysis.windowSamples))
            var usedThis = false
            for (windowID, start) in starts.enumerated() {
                let analysis = try await analyzer.analyzeWindow(samples, begin: start, windowID: windowID, profile: nil)
                if let main = analysis.speakers.max(by: { $0.cleanSeconds < $1.cleanSeconds }), main.cleanSeconds >= 1.5 {
                    embeddings.append(main.embedding)
                    usedThis = true
                }
            }
            if usedThis { usedRecordings += 1 }
            await progress(Double(index + 1) / Double(max(recordings.count, 1)))
        }
        guard !embeddings.isEmpty else { return nil }
        func mean(_ vectors: [[Float]]) -> [Float] {
            var sum = [Float](repeating: 0, count: vectors[0].count)
            for v in vectors { for i in sum.indices { sum[i] += v[i] } }
            return OwnVoiceAnalysis.normalized(sum)
        }
        var centroid = mean(embeddings)
        let similarities = embeddings.map { OwnVoiceAnalysis.dot($0, centroid) }.sorted()
        let median = similarities[similarities.count / 2]
        let consistent = embeddings.filter { OwnVoiceAnalysis.dot($0, centroid) >= median - 0.2 }
        if !consistent.isEmpty { centroid = mean(consistent) }
        return OwnVoiceProfile(
            model: OwnVoiceProfile.currentModel,
            embedding: centroid,
            recordingCount: usedRecordings,
            sampleCount: consistent.count,
            builtAt: Date()
        )
    }

    nonisolated private static func loadSavedProfile() -> OwnVoiceProfile? {
        guard let data = try? Data(contentsOf: profileURL) else { return nil }
        return try? JSONDecoder().decode(OwnVoiceProfile.self, from: data)
    }

    nonisolated private static func save(_ profile: OwnVoiceProfile) {
        guard let data = try? JSONEncoder().encode(profile) else { return }
        try? data.write(to: profileURL, options: .atomic)
    }
}
