//
//  VoiceInkTests.swift
//  VoiceInkTests
//
//  Created by Prakash Joshi on 15/10/2024.
//

import Foundation
import Testing
@testable import VoiceInk

struct VoiceInkTests {

    @Test func example() async throws {
        // Write your test here and use APIs like `#expect(...)` to check expected conditions.
    }

    @Test func silentTranscriptionDoesNotPaste() {
        #expect(!TranscriptionPastePolicy.shouldPaste(nil))
        #expect(!TranscriptionPastePolicy.shouldPaste(""))
        #expect(!TranscriptionPastePolicy.shouldPaste(" \t\n"))
        #expect(!TranscriptionPastePolicy.shouldPaste("\u{00A0}"))
        #expect(TranscriptionPastePolicy.shouldPaste("hello"))
        #expect(TranscriptionPastePolicy.shouldPaste(" hello "))
    }

    @Test func audioDuckingProfilesPreferCallsOverMusic() {
        #expect(
            AudioDuckingPolicy.profile(for: ["com.spotify.client"]) == .music
        )
        #expect(
            AudioDuckingPolicy.profile(for: ["com.microsoft.teams2"]) == .communication
        )
        #expect(
            AudioDuckingPolicy.profile(
                for: ["com.spotify.client", "com.microsoft.teams2.helper"]
            ) == .communication
        )
        #expect(
            AudioDuckingPolicy.profile(for: ["com.example.player"]) == .standard
        )
    }

    @Test func audioDuckingProfilesUseConfiguredStaticLevels() {
        #expect(
            AudioDuckingPolicy.level(
                for: .music,
                standardLevel: 0.2,
                musicLevel: 0.15,
                communicationLevel: 0.3
            ) == 0.15
        )
        #expect(
            AudioDuckingPolicy.level(
                for: .standard,
                standardLevel: 0.2,
                musicLevel: 0.15,
                communicationLevel: 0.3
            ) == 0.2
        )
        #expect(
            AudioDuckingPolicy.level(
                for: .communication,
                standardLevel: 0.2,
                musicLevel: 0.15,
                communicationLevel: 0.3
            ) == 0.3
        )
    }

    @Test func spectrumAnalyzerLightsTheBandContainingATone() throws {
        let sampleRate = 48_000.0
        let analyzer = try #require(SpectrumAnalyzer(sampleRate: sampleRate))
        // 0.3 s of a 1 kHz tone at -12 dBFS, fed in 10 ms callbacks like the audio unit does.
        let chunk = 480
        var phase = 0.0
        var buffer = [Float](repeating: 0, count: chunk)
        for _ in 0..<30 {
            for index in 0..<chunk {
                buffer[index] = Float(0.25 * sin(phase))
                phase += 2 * .pi * 1_000 / sampleRate
            }
            buffer.withUnsafeBufferPointer { analyzer.process($0.baseAddress!, frameCount: chunk, channelCount: 1) }
        }
        let loudest = try #require(analyzer.levels.indices.max { analyzer.levels[$0] < analyzer.levels[$1] })
        // Bands are log-spaced 80 Hz–8 kHz, so 1 kHz falls in band 4 (800–1423 Hz).
        #expect(loudest == 4)
        #expect(analyzer.levels[4] > 0.9)
        #expect(analyzer.levels[0] < 0.2)
    }

    @Test func spectrumAnalyzerStaysFlatInSilence() throws {
        let analyzer = try #require(SpectrumAnalyzer(sampleRate: 16_000))
        let silence = [Float](repeating: 0, count: 160)
        for _ in 0..<20 {
            silence.withUnsafeBufferPointer { analyzer.process($0.baseAddress!, frameCount: 160, channelCount: 1) }
        }
        #expect(analyzer.levels.allSatisfy { $0 == 0 })
    }

    @Test func autoLearnFindsMisheardProductNames() throws {
        let pasted = "We should ship the whisper flow integration on Friday."
        let snapshot = AutoLearnFieldSnapshot(
            baselineFieldText: "Notes: " + pasted,
            finalFieldText: "Notes: We should ship the Wispr Flow integration on Friday.",
            pastedRange: NSRange(location: 7, length: (pasted as NSString).length),
            originalPastedText: pasted
        )
        let revision = try #require(FinalSnapshotDiffEngine.revision(from: snapshot))
        let candidates = CorrectionDiffEngine.candidates(from: revision)
        #expect(candidates.count == 1)
        #expect(candidates.first?.originalText.contains("whisper flow") == true)
        #expect(candidates.first?.correctedText.contains("Wispr Flow") == true)
    }

    @Test func autoLearnIgnoresUntouchedPastes() {
        let pasted = "Nothing changed here."
        let snapshot = AutoLearnFieldSnapshot(
            baselineFieldText: pasted,
            finalFieldText: pasted,
            pastedRange: NSRange(location: 0, length: (pasted as NSString).length),
            originalPastedText: pasted
        )
        #expect(FinalSnapshotDiffEngine.revision(from: snapshot) == nil)
    }

    @Test func autoLearnRepairsTruncatedReviewerSpans() {
        let original = "Please email prakash joshi packs about the release"
        let corrected = "Please email Prakash Joshi Pax about the release"
        let repaired = CorrectionDiffEngine.repairedReviewSpans(
            incorrectText: "prakash joshi packs",
            correctedTerm: "Prakash Joshi",
            originalText: original,
            correctedText: corrected
        )
        #expect(repaired.incorrectText == "prakash joshi packs")
        #expect(repaired.correctedTerm == "Prakash Joshi Pax")
    }

    @Test func autoLearnRepairsSwappedReviewerSource() {
        let repaired = CorrectionDiffEngine.repairedReviewSpans(
            incorrectText: "Wispr Flow",
            correctedTerm: "Wispr Flow",
            originalText: "should ship the whisper flow integration on Friday",
            correctedText: "should ship the Wispr Flow integration on Friday"
        )
        #expect(repaired.incorrectText == "whisper flow")
        #expect(repaired.correctedTerm == "Wispr Flow")
    }

    @Test func autoLearnKeepsUnchangedNamePartsFromReviewer() {
        let repaired = CorrectionDiffEngine.repairedReviewSpans(
            incorrectText: "Prakash Joshi Pages",
            correctedTerm: "Prakash Joshi Pax",
            originalText: "Prakash Joshi Pages said hi",
            correctedText: "Prakash Joshi Pax said hi"
        )
        #expect(repaired.incorrectText == "Prakash Joshi Pages")
        #expect(repaired.correctedTerm == "Prakash Joshi Pax")
    }

    @Test func autoLearnReviewToleratesStrayCharactersAroundJSON() throws {
        // A real reply from a small local model: valid array followed by a stray brace.
        let reply = #"[{"candidateID":0,"reason":"'olama' sounds like 'Ollama'.","learningAction":"addReplacementAndVocabulary","incorrectTextToReplace":"olama","correctedVocabularyTerm":"Ollama"}]}"#
        let array = try #require(AutoLearnAIReviewer.firstJSONArray(in: reply))
        #expect(array.hasSuffix("}]"))
        #expect(AutoLearnAIReviewer.firstJSONArray(in: "```json\n[{\"candidateID\":0}]\n```") == #"[{"candidateID":0}]"#)
        #expect(AutoLearnAIReviewer.firstJSONArray(in: "no decisions") == nil)
    }

    @Test func autoLearnSeesSentChatMessageLeaveTheField() {
        // A Chromium composer reads "\n" when empty, as the Claude app's does after Enter sends.
        let pasted = "Add the setup with the Gracki and the Alama model to the README.md."
        func snapshot(final: String) -> AutoLearnFieldSnapshot {
            AutoLearnFieldSnapshot(
                baselineFieldText: pasted + "\n",
                finalFieldText: final,
                pastedRange: NSRange(location: 0, length: pasted.utf16.count),
                originalPastedText: pasted
            )
        }
        #expect(FinalSnapshotDiffEngine.currentPastedText(in: snapshot(final: "\n")) == "")
        #expect(
            FinalSnapshotDiffEngine.currentPastedText(
                in: snapshot(final: "Add the setup with the Groq key and the Ollama model to the README.md.\n")
            ) == "Add the setup with the Groq key and the Ollama model to the README.md."
        )
    }

    @Test func autoLearnMatchesPastesTheEditorReflowed() {
        // A real paste: two paragraphs with smart quotes. The Claude app's box read it back with
        // one newline between paragraphs and Speak could not find its own paste.
        let pasted = "For example, when I say the word “whisper flow,” it is wrong.\n\nBut when I changed it. "
        let field = "For example, when I say the word \"whisper flow,\" it is wrong.\nBut when I changed it.\n"
        #expect(AutoLearnTextNormalizer.accessibilityComparable(pasted) == AutoLearnTextNormalizer.accessibilityComparable(field))
    }

    @Test func autoLearnIgnoresEditsThatReplaceThePasteWholesale() {
        // Queued from a browser address bar, which shows the search URL after Return.
        #expect(!AutoLearnTextSimilarity.isCorrection(of: "Does AirCard work? Are cards still functional", to: "google.com/search"))
        #expect(!AutoLearnTextSimilarity.isCorrection(of: "Help me plan an intern trip to the Catskill Mountains.", to: "Ask Gemini"))
        // Real corrections the user made.
        #expect(AutoLearnTextSimilarity.isCorrection(of: "I'm using Whisperflow and it's just", to: "I'm using WisprFlow and it's just"))
        #expect(AutoLearnTextSimilarity.isCorrection(of: "Walker Tootie and Humanoid look", to: "Walker2d and Humanoid look"))
        #expect(AutoLearnTextSimilarity.isCorrection(of: "we're in a C group", to: "we're in a cgroup"))
    }

    @Test func silenceGuardDropsStockLinesOnlyWhenNoOneSpoke() {
        // Peak speech probabilities measured on real recordings Whisper transcribed.
        #expect(SilenceHallucinationGuard.filter("Thank you.", peakSpeechProbability: 0.596) == "")
        #expect(SilenceHallucinationGuard.filter("you", peakSpeechProbability: 0.653) == "")
        #expect(SilenceHallucinationGuard.filter(".", peakSpeechProbability: 0.616) == "")
        #expect(SilenceHallucinationGuard.filter("Thank you. Thank you.", peakSpeechProbability: 0.5) == "")
        // Real thanks, spoken clearly.
        #expect(SilenceHallucinationGuard.filter("Thank you.", peakSpeechProbability: 1.0) == "Thank you.")
        // Quiet real speech the detector scored low; Parakeet heard the same words.
        #expect(SilenceHallucinationGuard.filter("Try now.", peakSpeechProbability: 0.393) == "Try now.")
        #expect(SilenceHallucinationGuard.filter("Or not?", peakSpeechProbability: 0.795) == "Or not?")
        #expect(SilenceHallucinationGuard.filter("Thank you for the help.", peakSpeechProbability: 0.5) == "Thank you for the help.")
        #expect(SilenceHallucinationGuard.filter("...", peakSpeechProbability: 1.0) == "")
        #expect(SilenceHallucinationGuard.filter("2", peakSpeechProbability: 1.0) == "2")
    }

    @Test func silenceGuardRecognizesStockLinesInOtherLanguages() {
        #expect(SilenceHallucinationGuard.isSilencePhrase("Sous-titres réalisés par la communauté d'Amara.org"))
        #expect(SilenceHallucinationGuard.isSilencePhrase("ご視聴ありがとうございました"))
        #expect(SilenceHallucinationGuard.isSilencePhrase("Thanks for watching! Bye."))
        #expect(!SilenceHallucinationGuard.isSilencePhrase("Thanks for watching the build, then deploy it."))
        #expect(!SilenceHallucinationGuard.isSilencePhrase("Visit amara.org"))
    }

    @Test func silenceGuardDropsOnlyStockLinesSaidOverSilence() {
        // 30.3 s recording, speech until 27.75 s (as in a real one), then room tone.
        let frame = 4096.0 / 16_000
        let probabilities = (0..<119).map { Double($0) * frame < 27.75 ? Float(1.0) : Float(0.3) }
        let transcript = SegmentedTranscript(
            text: " Keep the lighter fill. Thank you. Things aren't aligned. Thank you.",
            segments: [
                .init(start: 0, end: 12.0, text: " Keep the lighter fill."),
                .init(start: 12.0, end: 12.8, text: " Thank you."),
                .init(start: 12.8, end: 27.76, text: " Things aren't aligned."),
                .init(start: 27.76, end: 30.29, text: " Thank you."),
            ])
        let dropped = SilenceHallucinationGuard.droppedSegments(transcript.segments!, frameProbabilities: probabilities)
        #expect(dropped == IndexSet([3]))
        #expect(
            SilenceHallucinationGuard.text(of: transcript, dropping: dropped)
                == "Keep the lighter fill. Thank you. Things aren't aligned.")
    }

    @MainActor
    @Test func rateLimitedModelsAreSkippedForAMinute() {
        ModelCooldowns.coolDown(provider: .groq, model: "test-model-a")
        #expect(ModelCooldowns.isCoolingDown(provider: .groq, model: "test-model-a"))
        #expect(!ModelCooldowns.isCoolingDown(provider: .groq, model: "test-model-b"))
        ModelCooldowns.coolDown(provider: .groq, model: "test-model-a", seconds: -1)
        #expect(!ModelCooldowns.isCoolingDown(provider: .groq, model: "test-model-a"))
    }

    @Test func onDeviceFallbackOnlyAppliesToCloudModels() throws {
        let groq = try #require(TranscriptionModelRegistry.models.first { $0.name == "whisper-large-v3-turbo" })
        let parakeet = try #require(TranscriptionModelRegistry.models.first { $0.name == "parakeet-ultra" })
        #expect(!ModelFallbackSettings.runsOnDevice(groq))
        #expect(ModelFallbackSettings.runsOnDevice(parakeet))
        #expect(ModelFallbackSettings.transcriptionFallback(for: parakeet, usableModels: [groq, parakeet]) == nil)
        #expect(ModelFallbackSettings.automaticTranscriptionFallback(in: [parakeet])?.name == "parakeet-ultra")
    }

    @Test func vocabularyBoostingNeverPadsTheCtcWindowWithSilence() {
        // Silence padding left the CTC model with no output for clips under ~5 s and for the
        // last window of longer audio, so every window must hold real audio.
        let window = ParakeetVocabularyBooster.modelWindowSamples
        let short = (0..<48_000).map { Float($0 % 7) }
        let filled = ParakeetVocabularyBooster.filledForModelWindow(short)
        #expect(filled.count == window)
        #expect(Array(filled.prefix(short.count)) == short)
        #expect(Array(filled[short.count..<(short.count * 2)]) == short)

        let long = [Float](repeating: 0.5, count: window + 16_000)
        let extended = ParakeetVocabularyBooster.filledForModelWindow(long)
        #expect(extended.count == long.count + window)
        #expect(Array(extended.prefix(long.count)) == long)
        #expect(ParakeetVocabularyBooster.filledForModelWindow([]).isEmpty)
    }

    @Test func vocabularyBoostingKeepsEverydayWordsItWouldOnlyLengthen() async {
        // Replays of real recordings: a spoken "code" became "Codex", and the transcript's
        // punctuation ("code.", "model.") hid the word from the everyday check entirely.
        let words: Set<String> = ["code", "coded", "model", "grok", "astro", "include"]
        let isEverydayWord: @Sendable (String) async -> Bool = { words.contains($0.lowercased()) }
        func rewrites(_ phrase: String, _ term: String, _ similarity: Float) async -> Bool {
            await ParakeetVocabularyBooster.rewritesEverydayWord(
                phrase, into: term, similarity: similarity, isEverydayWord: isEverydayWord)
        }

        #expect(await rewrites("code", "Codex", 0.8))
        #expect(await rewrites("code.", "Codex", 0.8))
        #expect(await rewrites("coded", "Codex", 0.8))
        #expect(await rewrites("model.", "Codex", 0.6))
        #expect(await rewrites("Include", "Claude", 0.6))
        // Still corrected: a different spelling of the same sound, a non-word, and phrases.
        #expect(!(await rewrites("grok,", "Groq", 0.75)))
        #expect(!(await rewrites("Astro", "Astra", 0.8)))
        #expect(!(await rewrites("GRO", "Groq", 0.75)))
        #expect(!(await rewrites("voice sync", "VoiceInk", 0.7)))
    }

    // MARK: Own voice filter

    /// A unit vector along `axis`, nudged toward `toward` by `blend`.
    private func voice(_ axis: Int, toward other: Int? = nil, blend: Float = 0) -> [Float] {
        var v = [Float](repeating: 0, count: 8)
        v[axis] = 1 - blend
        if let other { v[other] = blend }
        return OwnVoiceAnalysis.normalized(v)
    }

    /// A speaker talking from `start` to `end` seconds inside window `windowID` starting at 0.
    private func speaker(_ windowID: Int, _ start: Double, _ end: Double, _ embedding: [Float]) -> OwnVoiceLocalSpeaker {
        let step = OwnVoiceAnalysis.frameStep
        let frames = (0..<Int(10 / step)).map { f -> Float in
            let t = Double(f) * step
            return t >= start && t < end ? 1 : 0
        }
        return OwnVoiceLocalSpeaker(windowID: windowID, offset: 0, frames: frames, cleanSeconds: end - start, embedding: embedding)
    }

    private func isKept(_ decision: OwnVoiceAnalysis.Decision, at seconds: Double) -> Bool {
        decision.keep[min(decision.keep.count - 1, Int(seconds / OwnVoiceAnalysis.frameStep))]
    }

    @Test func ownVoiceFilterLeavesASingleVoiceAlone() {
        let profile = voice(0)
        let decision = OwnVoiceAnalysis.decide(
            speakers: [speaker(0, 0.5, 9, voice(0, toward: 1, blend: 0.3))],
            stretches: [], profile: profile, totalSamples: 160_000)
        #expect(!decision.mutesAnything)
    }

    @Test func ownVoiceFilterMutesSomeoneTalkingAfterYou() {
        let profile = voice(0)
        let decision = OwnVoiceAnalysis.decide(
            speakers: [speaker(0, 0, 5, voice(0)), speaker(0, 5.3, 9.5, voice(3))],
            stretches: [], profile: profile, totalSamples: 160_000)
        #expect(isKept(decision, at: 2))
        #expect(isKept(decision, at: 5.1))  // the cushion after your last word
        #expect(!isKept(decision, at: 7))
        #expect(decision.voices.filter(\.kept).count == 1)
    }

    @Test func ownVoiceFilterKeepsYourVoiceWhenTheSegmenterSplitsIt() {
        // Your voice as two speakers in one window: one sounds less like the profile than the
        // margin allows, but it matches your main voice in this recording.
        let profile = voice(0)
        let main = voice(0, toward: 2, blend: 0.5)
        let split = voice(2, toward: 0, blend: 0.24)
        let decision = OwnVoiceAnalysis.decide(
            speakers: [speaker(0, 0, 6, main), speaker(0, 6.5, 8, split)],
            stretches: [], profile: profile, totalSamples: 160_000)
        #expect(OwnVoiceAnalysis.dot(split, profile) < 0.45)
        #expect(OwnVoiceAnalysis.dot(split, main) >= 0.5)
        #expect(!decision.mutesAnything)
    }

    @Test func ownVoiceFilterMutesAStretchThatDoesNotSoundLikeYou() {
        // The segmenter lumped someone else's sentence (6–8 s) into your speaker.
        let profile = voice(0)
        let you = speaker(0, 0, 8, voice(0))
        let step = OwnVoiceAnalysis.frameStep
        func frames(_ start: Double, _ end: Double) -> [Int] { Array(Int(start / step)..<Int(end / step)) }
        let stretches = [
            OwnVoiceStretchScore(group: 0, frames: frames(0, 1.5), score: 0.7),
            OwnVoiceStretchScore(group: 0, frames: frames(3, 4.5), score: 0.65),
            OwnVoiceStretchScore(group: 0, frames: frames(6, 7.5), score: 0.05),
            OwnVoiceStretchScore(group: 0, frames: frames(6.5, 8), score: 0.02),
        ]
        let decision = OwnVoiceAnalysis.decide(speakers: [you], stretches: stretches, profile: profile, totalSamples: 160_000)
        #expect(isKept(decision, at: 1))
        #expect(isKept(decision, at: 4))
        #expect(!isKept(decision, at: 7))
        #expect(decision.mutedStretches == 1)
    }

    @Test func ownVoiceFilterNeverMutesOverlappingSpeechOnAStretch() {
        // Someone talks over you (4–6 s); a low stretch score there may have measured them.
        let profile = voice(0)
        let step = OwnVoiceAnalysis.frameStep
        let stretches = [
            OwnVoiceStretchScore(group: 1, frames: Array(Int(4 / step)..<Int(5.5 / step)), score: 0.0)
        ]
        let decision = OwnVoiceAnalysis.decide(
            speakers: [speaker(0, 0, 8, voice(0)), speaker(0, 4, 6, voice(3))],
            stretches: stretches, profile: profile, totalSamples: 160_000)
        #expect(isKept(decision, at: 5))
    }

    @Test func ownVoiceFilterRepeatsShortAudioInsteadOfPaddingWithSilence() {
        let samples = [Float](repeating: 0.5, count: 48_000)
        let (window, real) = OwnVoiceAnalysis.analysisWindow(samples, begin: 0)
        #expect(window.count == OwnVoiceAnalysis.windowSamples)
        #expect(real == 48_000)
        #expect(window[60_000] == 0.5)
        #expect(window.suffix(1_000).contains(0.5))
    }

    @Test func voiceIsolationDelaysAudioAndReturnsTheTailOnFlush() throws {
        let processor = try #require(VoiceIsolationProcessor())
        #expect(processor.latencyFrames > 0)
        var samples = (0..<16_000).map { Int16(8_000 * sin(Double($0) * 0.05)) }
        samples.withUnsafeMutableBufferPointer { processor.process($0.baseAddress!, count: $0.count) }
        let tail = processor.flush()
        #expect(tail.count == processor.latencyFrames)
    }

    @MainActor
    @Test func autoLearnTellsMisheardNamesFromEverydayWords() {
        // Misheard names seen in real runs; automatic language detection accepted them as words.
        for misheard in ["Versal", "Alama", "Gracki", "superbass"] {
            #expect(!AutoLearnEverydayWordGuard.isEverydayWord(misheard), "\(misheard)")
        }
        for everyday in ["print", "grok"] {
            #expect(AutoLearnEverydayWordGuard.isEverydayWord(everyday), "\(everyday)")
        }
        #expect(!AutoLearnEverydayWordGuard.isEverydayWord("super base"))
    }

    @Test func macOSSoundsPlayFromTheSystemAndFallBackWhenMissing() {
        for sound in CustomSoundManager.BuiltInSound.system {
            let path = sound.systemPath!
            let url = sound.fileURL
            if FileManager.default.fileExists(atPath: path) {
                #expect(url?.path == path, "\(sound)")
            } else {
                #expect(url == sound.fallback.fileURL, "\(sound)")
            }
        }
        #expect(CustomSoundManager.BuiltInSound.dictationStart.fallback == .sound5)
        #expect(CustomSoundManager.BuiltInSound.dictationStop.fallback == .sound6)
        #expect(Set(CustomSoundManager.BuiltInSound.bundled + CustomSoundManager.BuiltInSound.system) == Set(CustomSoundManager.BuiltInSound.allCases))
    }
}
