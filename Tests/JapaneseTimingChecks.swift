import AVFoundation
import Foundation
import NaturalLanguage
import Speech

// Only fixed paired fixtures reach this diagnostic. Never request assets here.
enum JapaneseTimingChecks {
    typealias Packet = (at: ContinuousClock.Instant, pcm: Data)

    // Only count uninterrupted availability of the same original range and timestamps.
    struct Availability {
        private var current = [NSRange: (word: TimedWord, since: Double)]()

        mutating func update(_ words: [TimedWord], at elapsed: Double) {
            var next = [NSRange: (word: TimedWord, since: Double)]()
            for word in words { next[word.range] = (word, since(word) ?? elapsed) }
            current = next
        }

        func since(_ word: TimedWord) -> Double? {
            guard let entry = current[word.range], entry.word == word else { return nil }
            return entry.since
        }
    }

    static func transcriber() async throws -> SpeechTranscriber {
        // Module status can be .supported for a different executable's installed asset.
        guard SpeechTranscriber.isAvailable,
              let locale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: "ja-JP")),
              locale.language.languageCode?.identifier == "ja", locale.region?.identifier == "JP",
              await SpeechTranscriber.installedLocales.contains(locale) else {
            throw ReadError("Japanese timing requires an already installed ja-JP speech resource")
        }
        return SpeechTranscriber(locale: locale, transcriptionOptions: [],
                                 reportingOptions: [.volatileResults, .fastResults], attributeOptions: [.audioTimeRange])
    }

    static func measure(_ text: String, packets: [Packet], finished: ContinuousClock.Instant) async throws {
        guard let first = packets.first else { throw LocalSpeechError.invalidAudio }
        let duration = Double(packets.reduce(0) { $0 + $1.pcm.count }) / (2 * SpeechPlayer.sampleRate)
        for paced in [true, false] {
            _ = try await recognize(paced ? "paced" : "batch") { pcm, feed, start in
                for packet in packets {
                    if paced { try await Task.sleep(until: start + first.at.duration(to: packet.at), clock: .continuous) }
                    try pcm.yield(packet.pcm, to: feed)
                }
                if paced { try await Task.sleep(until: start + first.at.duration(to: finished), clock: .continuous) }
            } receive: { transcriber, start in
                try await collect(transcriber, text: text, start: start, duration: duration)
            }
        }
    }

    static func recognize<T>(_ label: String, pauses: AsyncStream<CMTime>? = nil,
                             send: (AnalysisPCM, AsyncStream<AnalyzerInput>.Continuation, ContinuousClock.Instant) async throws -> Void,
                             receive: (SpeechTranscriber, ContinuousClock.Instant) async throws -> T)
        async throws -> (result: T, requested: [ContinuousClock.Instant]) {
        let transcriber = try await transcriber()
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        guard let native = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: SpeechPlayer.sampleRate,
                                         channels: 1, interleaved: false),
              let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber], considering: native),
              let pcm = AnalysisPCM(source: native, output: format) else { throw LocalSpeechError.invalidAudio }
        let (input, feed) = AsyncStream<AnalyzerInput>.makeStream()
        let setup = ContinuousClock.now
        try await analyzer.prepareToAnalyze(in: format)
        try await analyzer.start(inputSequence: input)
        print("ja-JP \(label) setup \(setup.duration(to: .now))")
        let start = ContinuousClock.now
        async let report = receive(transcriber, start)
        // Never wait for the analyzer on the packet delivery path.
        async let confirmations = confirm(pauses, with: analyzer)
        do {
            try await send(pcm, feed, start)
            try Task.checkCancellation()
            try pcm.finish(feed)
            feed.finish()
            let requested = try await confirmations
            try await analyzer.finalizeAndFinishThroughEndOfInput()
            return (try await report, requested)
        } catch {
            feed.finish()
            await analyzer.cancelAndFinishNow()
            throw error
        }
    }

    private static func confirm(_ pauses: AsyncStream<CMTime>?, with analyzer: SpeechAnalyzer) async throws -> [ContinuousClock.Instant] {
        guard let pauses else { return [] }
        var requested = [ContinuousClock.Instant]()
        for await time in pauses {
            try Task.checkCancellation()
            requested.append(.now)
            try await analyzer.finalize(through: time)
        }
        return requested
    }

    static func runs(_ result: SpeechTranscriber.Result, keepUntimed: Bool = true) -> [SpeechWordRun] {
        result.text.runs.compactMap { run in
            let time = run.audioTimeRange
            if time == nil && !keepUntimed { return nil }
            return SpeechWordRun(text: String(result.text[run.range].characters),
                                 start: time?.start.seconds ?? .nan, end: time?.end.seconds ?? .nan)
        }
    }

    static func validTimeline(_ runs: [SpeechWordRun], duration: Double) -> Bool {
        var end = 0.0
        for run in runs where run.text.contains(where: { $0.isLetter || $0.isNumber }) {
            guard run.start >= end, run.end > run.start, run.end <= duration else { return false }
            end = run.end
        }
        return end > 0 && runs.contains { $0.text.contains(where: \.isLetter) }
    }

    private static func collect(_ transcriber: SpeechTranscriber, text: String, start: ContinuousClock.Instant,
                                duration: Double) async throws {
        let matcher = WordMatcher(text: text, locale: Locale(identifier: "ja-JP"))
        let tokenizer = NLTokenizer(unit: .word)
        tokenizer.setLanguage(.japanese)
        tokenizer.string = text
        let tokens = tokenizer.tokens(for: text.startIndex..<text.endIndex).map { NSRange($0, in: text) }
        let heads = SentenceRanges(text: text).ranges.compactMap { sentence in
            tokens.first { NSLocationInRange($0.location, sentence) }
        }
        var final = [SpeechWordRun]()
        var availability = Availability()
        var provisional = 0
        for try await result in transcriber.results {
            try Task.checkCancellation()
            let runs = Self.runs(result, keepUntimed: result.isFinal)
            if result.isFinal { final += runs } else { provisional += 1 }
            let words = matcher.match(result.isFinal ? final : final + runs, final: result.isFinal)
            let elapsed = start.duration(to: .now) / .seconds(1)
            availability.update(words, at: elapsed)
            if result.isFinal {
                print("final \(elapsed)s, \(runs.count) runs, \(String(result.text.characters))")
                print("ranges", runs.map { "\($0.text)@\($0.start)-\($0.end)" }.joined(separator: " "))
            }
        }
        guard validTimeline(final, duration: duration) else {
            throw ReadError("Missing, overlapping or out-of-bounds Japanese speech timings")
        }
        // Identical characters in different words can produce plausible but misplaced matches.
        let words = matcher.match(final).filter { tokens.contains($0.range) }
        let headCount = words.filter { heads.contains($0.range) }.count
        print("provisional \(provisional), word candidates \(words.count)/\(tokens.count), sentence head candidates \(headCount)/\(heads.count)")
        for word in words {
            let since = availability.since(word) ?? .infinity
            print("word \(word.range.location) \(word.range.length) \(word.start) \(word.end) \(since) \(heads.contains(word.range))")
        }
    }
}
