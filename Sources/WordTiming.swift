import AVFoundation
import CoreMedia
import Foundation
import NaturalLanguage
import Speech

struct TimedWord: Equatable, Sendable {
    let range: NSRange
    let start: TimeInterval
    let end: TimeInterval
}

extension Array where Element == TimedWord {
    func word(at time: TimeInterval, holdingPrevious: Bool = false,
              opening: TimedWord? = nil, keepingOpening: Bool = false) -> TimedWord? {
        if let opening, time < opening.start || time == 0 { return nil }
        var lower = 0
        var upper = count
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if self[middle].start <= time { lower = middle + 1 } else { upper = middle }
        }
        if lower > 0 {
            let previous = self[lower - 1]
            if holdingPrevious || time < previous.end { return previous }
            if previous.range != opening?.range { return nil }
        }
        guard let opening, opening.start <= time else { return nil }
        // A visible opening wash can wait briefly for its next recognized word.
        let end = opening.end + (keepingOpening ? 0.35 : 0)
        return time < end ? opening : nil
    }
}

struct SentenceRanges: Sendable {
    let ranges: [NSRange]

    init(text: String, paragraphEnds: [Int] = []) {
        let length = text.utf16.count
        let ends = Set(paragraphEnds.filter { $0 > 0 && $0 < length }).sorted() + [length]
        let tokenizer = NLTokenizer(unit: .sentence)
        if let language = NLLanguageRecognizer.dominantLanguage(for: text) { tokenizer.setLanguage(language) }
        var start = 0
        var sentences: [NSRange] = []
        for end in ends {
            defer { start = end }
            let span = NSRange(location: start, length: end - start)
            guard let section = Range(span, in: text) else { continue }
            let paragraph = String(text[section])
            tokenizer.string = paragraph
            for token in tokenizer.tokens(for: paragraph.startIndex..<paragraph.endIndex) {
                let content = paragraph[token]
                guard let first = content.firstIndex(where: { !$0.isWhitespace }),
                      let last = content.lastIndex(where: { !$0.isWhitespace }) else { continue }
                let sentence = NSRange(first..<paragraph.index(after: last), in: paragraph)
                sentences.append(NSRange(location: start + sentence.location, length: sentence.length))
            }
        }
        ranges = sentences
    }

    func sentence(at time: TimeInterval, segments: [(time: TimeInterval, offset: Int)],
                  words: [Int: [TimedWord]], keeping previous: NSRange? = nil) -> NSRange? {
        guard let index = segments.lastIndex(where: { $0.time <= time }) else { return previous }
        let segment = segments[index]
        let current = words[segment.offset]
        if let word = current?.word(at: time, holdingPrevious: true) {
            guard let sentence = containing(word.range.location) else { return previous }
            // Provisional speech timings can briefly lose a sentence that already began.
            if let previous, sentence.location < previous.location { return previous }
            return sentence
        }
        if let previous { return previous }
        // After a seek, derive the sentence from the timings around the new playhead.
        guard index > 0, let precedingWord = words[segments[index - 1].offset]?.last,
              let sentence = containing(precedingWord.range.location),
              current?.first != nil || NSLocationInRange(segment.offset, sentence) else { return nil }
        return sentence
    }

    private func containing(_ offset: Int) -> NSRange? {
        var lower = 0
        var upper = ranges.count
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if NSMaxRange(ranges[middle]) <= offset { lower = middle + 1 } else { upper = middle }
        }
        guard lower < ranges.count, NSLocationInRange(offset, ranges[lower]) else { return nil }
        return ranges[lower]
    }
}

struct SpeechWordRun {
    let text: String
    let start: TimeInterval
    let end: TimeInterval
}

struct WordMatcher {
    private struct Letter {
        let value: String
        let range: NSRange
    }

    private struct RecognizedRun {
        let timing: SpeechWordRun
        let letters: [String]

        var hasTiming: Bool {
            timing.start.isFinite && timing.end.isFinite && timing.end > timing.start
        }
    }

    private let letters: [Letter]
    fileprivate let words: [NSRange]
    private let wordStarts: Set<Int>
    private let wordEnds: Set<Int>
    private let allowsPartialWords: Bool

    init(text: String, locale: Locale) {
        let tokenizer = NLTokenizer(unit: .word)
        allowsPartialWords = locale.language.languageCode?.identifier == "zh"
        tokenizer.setLanguage(allowsPartialWords ? .simplifiedChinese : .english)
        tokenizer.string = text
        if allowsPartialWords && WordAudioSegment.containsEnglish(text) {
            // NLTokenizer can skip a whole Mandarin clause next to a Latin span.
            // Keep UTF-16 offsets by tokenizing each script in its original slice.
            let blocks = try! NSRegularExpression(pattern: #"[\p{Han}]+|[^\p{Han}]+"#)
            words = blocks.matches(in: text, range: NSRange(location: 0, length: text.utf16.count)).flatMap { match in
                let part = (text as NSString).substring(with: match.range)
                tokenizer.string = part
                return tokenizer.tokens(for: part.startIndex..<part.endIndex).map { token in
                    let local = NSRange(token, in: part)
                    return NSRange(location: local.location + match.range.location, length: local.length)
                }
            }
        } else {
            words = tokenizer.tokens(for: text.startIndex..<text.endIndex).map { NSRange($0, in: text) }
        }
        wordStarts = Set(words.map(\.location))
        wordEnds = Set(words.map(NSMaxRange))
        letters = Self.letters(in: text)
    }

    func match(_ runs: [SpeechWordRun], final: Bool = true, excerpt: Bool = false) -> [TimedWord] {
        let recognized = runs.compactMap { run -> RecognizedRun? in
            let key = Self.letters(in: run.text).map(\.value)
            return key.isEmpty ? nil : RecognizedRun(timing: run, letters: key)
        }
        var nextIndex = 0
        var matched: [TimedWord] = []
        var previousRun: Int?
        for (index, run) in recognized.enumerated() {
            guard run.hasTiming else { continue }
            let key = run.letters
            let searchEnd = min(letters.count - key.count, nextIndex + 36)
            guard nextIndex <= searchEnd else { continue }
            var matches: [Int] = []
            for start in nextIndex...searchEnd {
                let end = start + key.count
                guard allowsPartialWords || (wordStarts.contains(letters[start].range.location) &&
                                             wordEnds.contains(NSMaxRange(letters[end - 1].range))) else { continue }
                guard letters[start..<end].lazy.map(\.value).elementsEqual(key) else { continue }
                matches.append(start)
                if start == nextIndex || matches.count > 1 { break }
            }
            guard matches.count == 1, let start = matches.first else { continue }
            let end = start + key.count
            if allowsPartialWords, let previousRun, nextIndex < start {
                matched.append(contentsOf: recoverHomophones(
                    in: nextIndex..<start, from: recognized[(previousRun + 1)..<index],
                    after: recognized[previousRun].timing.end, before: run.timing.start
                ))
            }
            // A finalized short Han run can span several tokenizer words.
            // Split only contiguous matched characters, never the live recognizer's
            // single moving time range for a whole utterance.
            let span = start..<end
            let stamp = mark(span, timing: run.timing)
            if final, allowsPartialWords, (2...6).contains(key.count),
               wordStarts.contains(stamp.range.location), wordEnds.contains(NSMaxRange(stamp.range)),
               span.dropFirst().contains(where: { wordStarts.contains(letters[$0].range.location) }),
               span.allSatisfy({ letters[$0].value.unicodeScalars.allSatisfy { $0.properties.isIdeographic } }),
               span.dropFirst().allSatisfy({ NSMaxRange(letters[$0-1].range) == letters[$0].range.location }) {
                let step = (stamp.end - stamp.start) / Double(span.count)
                for i in span {
                    let onset = stamp.start + Double(i - start) * step
                    matched.append(TimedWord(range: letters[i].range, start: onset,
                                             end: i == end - 1 ? stamp.end : onset + step))
                }
            } else {
                matched.append(stamp)
            }
            previousRun = index
            nextIndex = end
        }

        // A finalized excerpt can end before the next word arrives. Require
        // an exact prefix of the same word and a timed final syllable.
        if final, allowsPartialWords, let previousRun, previousRun + 2 == recognized.count,
           nextIndex > 0, nextIndex < letters.count, excerpt || nextIndex + 1 == letters.count,
           let tail = recognized.last, tail.letters.count == 1, tail.hasTiming, let prefix = matched.last,
           let word = words.first(where: { NSLocationInRange(prefix.range.location, $0) }),
           NSMaxRange(prefix.range) == letters[nextIndex].range.location,
           NSMaxRange(word) == NSMaxRange(letters[nextIndex].range),
           tail.timing.start >= prefix.end - 0.001, tail.timing.start <= prefix.end + 0.06,
           Self.sameMandarinSound(letters[nextIndex].value, tail.letters[0]) {
            matched.append(mark(nextIndex..<(nextIndex + 1), timing: tail.timing))
        }

        var firstPiece = 0
        return words.compactMap { word in
            while firstPiece < matched.count, NSMaxRange(matched[firstPiece].range) <= word.location { firstPiece += 1 }
            guard firstPiece < matched.count, matched[firstPiece].range.location == word.location else { return nil }
            var covered = word.location
            var piece = firstPiece
            while piece < matched.count, matched[piece].range.location == covered {
                covered = NSMaxRange(matched[piece].range)
                if covered == NSMaxRange(word) {
                    return TimedWord(range: word, start: matched[firstPiece].start, end: matched[piece].end)
                }
                if covered > NSMaxRange(word) { break }
                piece += 1
            }
            return nil
        }
    }

    private func recoverHomophones(in gap: Range<Int>, from heard: ArraySlice<RecognizedRun>,
                                   after precedingEnd: TimeInterval, before followingStart: TimeInterval) -> [TimedWord] {
        // Both exact matches must be adjacent to a short gap in the original passage.
        // In particular, a period or a line break is insufficient evidence to bridge it.
        guard gap.count <= 4, !heard.isEmpty else { return [] }
        let context = letters[(gap.lowerBound - 1)...gap.upperBound]
        guard zip(context, context.dropFirst()).allSatisfy({ NSMaxRange($0.range) == $1.range.location }),
              heard.reduce(0, { $0 + $1.letters.count }) == gap.count else { return [] }

        var offset = gap.lowerBound
        var lastEnd = precedingEnd
        var inferred: [TimedWord] = []
        for run in heard {
            let end = offset + run.letters.count
            guard run.hasTiming, run.timing.start >= lastEnd - 0.001,
                  run.timing.end <= followingStart + 0.001,
                  zip(letters[offset..<end], run.letters).allSatisfy({ Self.sameMandarinSound($0.value, $1) }) else {
                return []
            }
            inferred.append(mark(offset..<end, timing: run.timing))
            offset = end
            lastEnd = run.timing.end
        }
        return inferred
    }

    private func mark(_ span: Range<Int>, timing: SpeechWordRun) -> TimedWord {
        TimedWord(range: NSUnionRange(letters[span.lowerBound].range, letters[span.upperBound - 1].range),
                  start: timing.start, end: timing.end)
    }

    private static func sameMandarinSound(_ original: String, _ heard: String) -> Bool {
        guard original.unicodeScalars.count == 1, heard.unicodeScalars.count == 1,
              original.unicodeScalars.first?.properties.isIdeographic == true,
              heard.unicodeScalars.first?.properties.isIdeographic == true else { return false }
        if original == heard { return true }
        guard let pronunciation = original.applyingTransform(.mandarinToLatin, reverse: false),
              pronunciation != original else { return false }
        // Retain tone marks: 油 and 邮 agree, while 又 and 邮 do not.
        return pronunciation == heard.applyingTransform(.mandarinToLatin, reverse: false)
    }

    private static func letters(in text: String) -> [Letter] {
        text.indices.compactMap { index in
            let char = text[index]
            guard char.isLetter || char.isNumber else { return nil }
            let value = String(char).folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
            return Letter(value: value, range: NSRange(index..<text.index(after: index), in: text))
        }
    }
}

// Display-only support while local transcription catches up. No estimated times
// are inserted into the transcript, the sentence timeline or the recording.
final class WordFollow {
    private let ranges: [NSRange]
    private let durations: [Double]
    private let start: Double
    private var voiced = [0]
    private var samples = 0
    private var power = 0.0
    private var lastExact: TimedWord?

    func next(after range: NSRange) -> NSRange? {
        guard let i = ranges.firstIndex(of: range), i + 1 < ranges.count else { return nil }
        return ranges[i + 1]
    }

    func reset() { lastExact = nil }

    func display(at time: Double, words: [TimedWord], opening: TimedWord?, keepingOpening: Bool) -> TimedWord? {
        if let current = words.word(at: time, opening: opening, keepingOpening: keepingOpening) {
            lastExact = current
            return current
        }
        // A volatile update can temporarily retract the word being spoken.
        if let lastExact, time >= lastExact.start, time < lastExact.end,
           time - lastExact.start < 0.7 { return lastExact }
        return bridge(at: time, words: words, opening: opening)
    }

    init(text: String, offset: Int, start: Double) {
        self.start = start
        let locale = WordAudioSegment.locale(for: text) ?? Locale(identifier: "en-US")
        let tokens = WordMatcher(text: text, locale: locale).words
        ranges = tokens.map { NSRange(location: offset + $0.location, length: $0.length) }
        let original = text as NSString
        durations = tokens.map {
            let token = original.substring(with: $0)
            return token.unicodeScalars.allSatisfy { $0.properties.isIdeographic }
                ? 0.20 * Double(token.count) : min(0.55, 0.15 + 0.04 * Double(token.count))
        }
    }

    // One cumulative count per 20 ms. Quiet windows do not advance a word.
    func append(_ pcm: Data) {
        let frames = Int(SpeechPlayer.sampleRate) / 50
        pcm.withUnsafeBytes { data in
            for i in stride(from: 0, to: data.count - 1, by: 2) {
                let sample = Double(Int16(littleEndian: data.loadUnaligned(fromByteOffset: i, as: Int16.self)))
                power += sample * sample
                samples += 1
                if samples == frames {
                    voiced.append(voiced.last! + (power > Double(frames) * 328 * 328 ? 1 : 0))
                    samples = 0
                    power = 0
                }
            }
        }
    }

    func bridge(at time: Double, words: [TimedWord], opening: TimedWord?) -> TimedWord? {
        guard time.isFinite, time >= start, opening.map({time >= $0.start}) ?? true,
              let previous = words.word(at: time, holdingPrevious: true) ?? opening,
              time >= previous.end, time - previous.end < 1.15,
              let index = ranges.firstIndex(of: previous.range) else { return nil }
        let next = words.first { $0.start > time }
        if next?.range == previous.range { return previous }
        let limit = min(ranges.count, index + 4)
        func count(_ t: Double) -> Int {
            voiced[Int(min(Double(voiced.count-1), max(0, (t - start) * 50)))]
        }
        let now = count(time)
        var elapsed = Double(now - count(previous.end)) / 50
        // A short pause inside the same inferred word should freeze it, not
        // make it vanish and reappear. Never move forward on silence alone.
        if elapsed <= 0 { return time - previous.end < 0.12 ? previous : nil }
        if now == count(time - 0.48) { return nil }
        for i in (index+1)..<limit {
            if let next, ranges[i].location >= next.range.location {
                return time - previous.end < 0.12 ? previous : nil
            }
            if elapsed <= durations[i] + 0.04 {
                return TimedWord(range: ranges[i], start: previous.end, end: previous.end + 1.15)
            }
            elapsed -= durations[i]
        }
        return nil
    }
}

struct WordAudioSegment: Sendable {
    let text: String
    let textOffset: Int
    let timeOffset: TimeInterval
    let audio: AsyncStream<Data>

    var locale: Locale? { Self.locale(for: text) }

    static func containsEnglish(_ text: String) -> Bool {
        text.range(of: "[A-Za-z]{2}", options: .regularExpression) != nil
    }

    static func locale(for text: String) -> Locale? {
        switch NLLanguageRecognizer.dominantLanguage(for: text) {
        case .simplifiedChinese: Locale(identifier: "zh-CN")
        case .traditionalChinese: Locale(identifier: "zh-TW")
        case .english, nil: Locale(identifier: "en-US")
        default: text.unicodeScalars.allSatisfy(\.isASCII) ? Locale(identifier: "en-US") : nil
        }
    }
}

enum WordTiming {
    // Bound opening analysis so the full recognizer keeps its context across the cutoff.
    private static let openingSeconds = 3.6

    private enum OpeningExcerpt: Sendable {
        case streamed(AsyncStream<Data>)
        case buffered(Data)
    }

    static func firstMandarinWord(in text: String) -> NSRange? {
        let quotes = "「『“‘\"'"
        guard let start = text.firstIndex(where: { !$0.isWhitespace && !quotes.contains($0) }),
              text[start].unicodeScalars.allSatisfy({ $0.properties.isIdeographic }) else { return nil }
        let tokenizer = NLTokenizer(unit: .word)
        tokenizer.setLanguage(.simplifiedChinese)
        tokenizer.string = text
        let token = tokenizer.tokenRange(at: start)
        guard token.lowerBound == start, !token.isEmpty,
              text[token].unicodeScalars.allSatisfy({ $0.properties.isIdeographic }) else { return nil }
        return NSRange(token, in: text)
    }

    @MainActor
    private final class OpeningTimeline {
        var continuous: [TimedWord] = []
        var opening: [TimedWord] = []
        var needsSecondWordConfirmation = false
        let report: @MainActor ([TimedWord]) -> Void

        init(report: @escaping @MainActor ([TimedWord]) -> Void) { self.report = report }

        func publish(preferOpening: Bool) {
            // A provisional phrase can span a word already confirmed in a short excerpt.
            // Use the excerpt during fast playback and the full transcript for replay.
            report(preferOpening ? WordTiming.fillingGaps(in: opening, with: continuous)
                                 : WordTiming.fillingGaps(in: continuous, with: opening))
        }

        func publishExcerpt(_ words: [TimedWord], endingAt excerptEnd: TimeInterval,
                            firstMandarinRange: NSRange? = nil, preferOpening: Bool, flushed: Bool = false,
                            streamCheckpoint: Bool = false) {
            // The last syllable can be truncated by the end of an excerpt.
            let safeEnd = excerptEnd - (streamCheckpoint ? 0.12 : 0.18)
            var confirmed = words.filter { $0.end <= safeEnd }
            if let firstMandarinRange, let first = confirmed.first, first.range == firstMandarinRange,
               let next = words.dropFirst().first, next.range.location == NSMaxRange(first.range),
               next.start >= first.end {
                // Two exact, consecutive words can confirm the second onset before
                // the excerpt has enough trailing audio for a stable ending.
                if next.end > safeEnd, next.end <= excerptEnd - (flushed ? 0 : 0.020),
                   next.end - next.start >= 0.16 {
                    confirmed.append(next)
                }
                if confirmed.contains(next) {
                    needsSecondWordConfirmation = next.end > excerptEnd - 0.05
                }
            }
            opening = WordTiming.fillingGaps(in: confirmed, with: opening)
            publish(preferOpening: preferOpening)
        }
    }

    static func fillingGaps(in primary: [TimedWord], with supplementary: [TimedWord]) -> [TimedWord] {
        guard !supplementary.isEmpty else { return primary }
        let additions = supplementary.filter { word in
            primary.allSatisfy { other in
                if NSMaxRange(other.range) <= word.range.location { return other.end <= word.start }
                if NSMaxRange(word.range) <= other.range.location { return word.end <= other.start }
                return false
            }
        }
        return (primary + additions).sorted { $0.start < $1.start }
    }

    static func analyze(_ segment: WordAudioSegment, finalizeDuringPauses: Bool = false, fastOpening: Bool = false,
                        report: @escaping @MainActor ([TimedWord]) -> Void) async throws {
        guard WordAudioSegment.containsEnglish(segment.text),
              segment.locale?.language.languageCode?.identifier == "zh" else {
            try await analyzePrimary(segment, finalizeDuringPauses: finalizeDuringPauses, fastOpening: fastOpening, report: report)
            return
        }

        // A Mandarin recognizer can give an entire English phrase a single time.
        // Only mixed passages use a temporary second pass over the same PCM.
        let (audio, input) = AsyncStream<Data>.makeStream()
        let supplementary = WordAudioSegment(text: segment.text, textOffset: segment.textOffset,
                                             timeOffset: segment.timeOffset, audio: audio)
        let timeline = await OpeningTimeline(report: report)
        let english = Task {
            try? await recognize(supplementary, finalizeDuringPauses: true, englishOnly: true) { words in
                guard !words.isEmpty else { return }
                timeline.opening = words
                timeline.publish(preferOpening: false)
            }
        }
        defer { input.finish(); english.cancel() }
        try await analyzePrimary(segment, finalizeDuringPauses: finalizeDuringPauses, fastOpening: fastOpening,
                                 copyPCM: { input.yield($0) }) { words in
            timeline.continuous = words
            timeline.publish(preferOpening: false)
        }
        input.finish()
        await withTaskCancellationHandler { _ = await english.value } onCancel: { english.cancel() }
    }

    private static func analyzePrimary(_ segment: WordAudioSegment, finalizeDuringPauses: Bool, fastOpening: Bool,
                                       copyPCM: ((Data) -> Void)? = nil,
                                       report: @escaping @MainActor ([TimedWord]) -> Void) async throws {
        guard finalizeDuringPauses || fastOpening, segment.textOffset == 0,
              segment.locale?.language.languageCode?.identifier == "zh" else {
            try await recognize(segment, finalizeDuringPauses: finalizeDuringPauses, observePCM: copyPCM, report: report)
            return
        }
        let timeline = await OpeningTimeline(report: report)
        // Streaming Qwen can finalize early words while the longer excerpt is still being synthesized.
        let bufferedOpeningCutoff = 1.44
        let followupCutoff = 1.92
        let firstMandarinRange = fastOpening ? firstMandarinWord(in: segment.text) : nil
        let voiceboxOpening = finalizeDuringPauses && firstMandarinRange != nil
        var cutoffs = fastOpening ? [2.88, openingSeconds] : [openingSeconds]
        if voiceboxOpening {
            cutoffs.insert(2.56, at: 0)
            // A volatile result can give the entire passage one range. Use
            // independent checkpoints every two 320 ms packets, capped at
            // 40 packets so a long passage cannot grow this work indefinitely.
            // The 12th packet already triggers the 3.6 s excerpt.
            cutoffs += stride(from: 14, through: 40, by: 2).map { Double($0) * 0.32 }
        }
        if firstMandarinRange != nil { cutoffs.insert(contentsOf: [bufferedOpeningCutoff, followupCutoff], at: 0) }
        let bytesPerSecond = SpeechPlayer.sampleRate * Double(MemoryLayout<Int16>.size)
        let firstExcerptBytes = Int((firstMandarinRange == nil ? 1.20 : 0.96) * bytesPerSecond)
        // At a packet boundary SpeechAnalyzer can give the last syllable zero duration.
        // Flush the short analysis only. Never feed this tail to playback or the timeline.
        let analysisTail = voiceboxOpening ? Int(0.28 * bytesPerSecond) : 0
        let firstExcerptLimit = Int(bufferedOpeningCutoff * bytesPerSecond)
        let followupExcerptBytes = Int(followupCutoff * bytesPerSecond)
        var remaining = cutoffs.map { Int(($0 * bytesPerSecond).rounded()) }[...]
        let limit = remaining.last ?? firstExcerptBytes
        let (snapshots, sink) = AsyncStream<OpeningExcerpt>.makeStream()
        let (firstAudio, firstInput) = AsyncStream<Data>.makeStream()
        let started = ProcessInfo.processInfo.systemUptime
        if fastOpening { sink.yield(.streamed(firstAudio)) }
        var prefix = Data()
        var firstPacketTime: TimeInterval?
        var firstBytesSent = 0
        let openingTask = Task { @MainActor in
            for await excerpt in snapshots {
                guard !Task.isCancelled else { break }
                switch excerpt {
                case .streamed(let audio):
                    let opening = WordAudioSegment(text: segment.text, textOffset: segment.textOffset,
                                                   timeOffset: segment.timeOffset, audio: audio)
                    var bytesReceived = 0
                    var words: [TimedWord] = []
                    do {
                        try await recognize(opening, finalizeDuringPauses: false, finalOnly: true,
                                            onReady: {
                                                wordHighlightLog.debug("opening recognizer ready=\(ProcessInfo.processInfo.systemUptime - started, privacy: .public)")
                                            },
                                            observePCM: { bytesReceived += $0.count }) { words = $0 }
                    } catch { continue }
                    guard !Task.isCancelled, bytesReceived >= firstExcerptBytes + analysisTail else { continue }
                    let end = segment.timeOffset + Double(bytesReceived - analysisTail) / bytesPerSecond
                    if analysisTail > 0 {
                        words = words.compactMap { word in
                            guard word.start < end else { return nil }
                            return TimedWord(range: word.range, start: word.start, end: min(word.end, end))
                        }
                    }
                    wordHighlightLog.debug("opening result ready=\(ProcessInfo.processInfo.systemUptime - started, privacy: .public)")
                    timeline.publishExcerpt(words, endingAt: end, firstMandarinRange: firstMandarinRange,
                                            preferOpening: fastOpening, flushed: analysisTail > 0)
                case .buffered(let samples):
                    // A long first word can leave too little of the second word in the first excerpt.
                    if samples.count <= followupExcerptBytes, !timeline.needsSecondWordConfirmation, let firstMandarinRange,
                       timeline.opening.contains(where: { $0.range.location == NSMaxRange(firstMandarinRange) }) {
                        continue
                    }
                    let audio = AsyncStream<Data> { input in
                        input.yield(samples)
                        input.finish()
                    }
                    let opening = WordAudioSegment(text: segment.text, textOffset: segment.textOffset,
                                                   timeOffset: segment.timeOffset, audio: audio)
                    let end = segment.timeOffset + Double(samples.count) / bytesPerSecond
                    let checkpoint = voiceboxOpening && samples.count > followupExcerptBytes
                    try? await recognize(opening, finalizeDuringPauses: false, finalOnly: true,
                                         excerpt: checkpoint) { words in
                        guard !Task.isCancelled else { return }
                        timeline.publishExcerpt(words, endingAt: end, firstMandarinRange: firstMandarinRange,
                                                preferOpening: fastOpening, streamCheckpoint: checkpoint)
                    }
                }
            }
        }
        defer { firstInput.finish(); sink.finish(); openingTask.cancel() }
        // Do not split the continuous Qwen transcript at short in-word pauses.
        try await recognize(segment, finalizeDuringPauses: finalizeDuringPauses && !voiceboxOpening, observePCM: { bytes in
            copyPCM?(bytes)
            guard !remaining.isEmpty else { return }
            let now = ProcessInfo.processInfo.systemUptime
            if firstPacketTime == nil { firstPacketTime = now }
            prefix.append(bytes.prefix(limit - prefix.count))
            // The first few Qwen packets can cover both opening words. Use the longer
            // excerpts if the short recognition cannot confirm the second word.
            if fastOpening, firstBytesSent < firstExcerptBytes, prefix.count > firstBytesSent {
                let end = min(prefix.count, firstExcerptLimit)
                firstInput.yield(prefix.subdata(in: firstBytesSent..<end))
                firstBytesSent = end
                if end >= firstExcerptBytes {
                    wordHighlightLog.debug("opening excerpt ready=\(ProcessInfo.processInfo.systemUptime - started, privacy: .public)")
                    if analysisTail > 0 { firstInput.yield(Data(count: analysisTail)) }
                    firstInput.finish()
                }
            }
            while let count = remaining.first, prefix.count >= count {
                remaining = remaining.dropFirst()
                let duration = Double(count) / bytesPerSecond
                if duration > openingSeconds, let firstPacketTime {
                    // Estimate the minimum lead from arrival time, not the request
                    // start. Thin checkpoints as the buffer grows, then stop them.
                    let lead = duration - (now - firstPacketTime)
                    if lead > 3 { remaining = []; break }
                    if lead > 1.6, !remaining.count.isMultiple(of: 2) { continue }
                }
                if count > firstBytesSent { sink.yield(.buffered(prefix.prefix(count))) }
            }
            if remaining.isEmpty { prefix = Data(); sink.finish() }
        }) { words in
            timeline.continuous = words
            timeline.publish(preferOpening: fastOpening)
        }
        firstInput.finish()
        sink.finish()
        await withTaskCancellationHandler {
            await openingTask.value
        } onCancel: {
            openingTask.cancel()
        }
        if fastOpening, !Task.isCancelled { await timeline.publish(preferOpening: false) }
    }

    private static func recognize(_ segment: WordAudioSegment, finalizeDuringPauses: Bool,
                                  englishOnly: Bool = false, finalOnly: Bool = false, excerpt: Bool = false,
                                  onReady: (() -> Void)? = nil,
                                  observePCM: ((Data) -> Void)? = nil,
                                  report: @escaping @MainActor ([TimedWord]) -> Void) async throws {
        guard let locale = englishOnly ? Locale(identifier: "en-US") : segment.locale,
              let supported = await SpeechTranscriber.supportedLocale(equivalentTo: locale) else { return }
        let transcriber = SpeechTranscriber(locale: supported, transcriptionOptions: [],
                                            reportingOptions: [.volatileResults, .fastResults],
                                            attributeOptions: [.audioTimeRange])
        if englishOnly {
            guard await SpeechTranscriber.installedLocales.contains(supported) else { return }
        } else if await AssetInventory.status(forModules: [transcriber]) != .installed,
           let install = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
            try await install.downloadAndInstall()
        }
        try Task.checkCancellation()
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        let native = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: SpeechPlayer.sampleRate,
                                   channels: 1, interleaved: false)!
        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber], considering: native),
              let pcm = AnalysisPCM(source: native, output: format) else { throw WordTimingError.format }
        let (input, continuation) = AsyncStream<AnalyzerInput>.makeStream()
        let (pauses, pauseInput) = AsyncStream<CMTime>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let matcher = WordMatcher(text: segment.text, locale: supported)
        try await withTaskCancellationHandler {
            try await analyzer.prepareToAnalyze(in: format)
            try await analyzer.start(inputSequence: input)
            onReady?()
            // Start both consumers before feeding any PCM. Volatile results replace only unfinalized results.
            async let receiving: Void = collect(transcriber, matcher: matcher, segment: segment, finalOnly: finalOnly,
                                                 englishOnly: englishOnly, excerpt: excerpt, report: report)
            // Volatile results can carry one range for an entire phrase. Finalize inside
            // measured silence to get word times while playback continues independently.
            async let finalizing: Void = finalize(analyzer, at: pauses)
            do {
                var buffered = Data()
                var silence = englishOnly ? SpeechPauses(silentWindows: 8) :
                    (finalizeDuringPauses && supported.language.languageCode?.identifier == "zh" ? SpeechPauses() : nil)
                for await bytes in segment.audio {
                    try Task.checkCancellation()
                    observePCM?(bytes)
                    buffered.append(bytes)
                    let even = buffered.count - buffered.count % 2
                    if even >= 4_800 {
                        let block = buffered.prefix(even)
                        try pcm.yield(block, to: continuation)
                        if let pause = silence?.append(block) {
                            // Finalizing a short Mandarin lead-in can leave the supplemental
                            // recognizer with only punctuation for the next English phrase.
                            // Keep that context without holding back audio or live results.
                            if !englishOnly || pause.seconds >= 2 { pauseInput.yield(pause) }
                        }
                        buffered.removeFirst(even)
                    }
                }
                try Task.checkCancellation()
                if !buffered.isEmpty { try pcm.yield(buffered, to: continuation) }
                try pcm.finish(continuation)
                pauseInput.finish()
                continuation.finish()
                try await finalizing
                try await analyzer.finalizeAndFinishThroughEndOfInput()
                try await receiving
            } catch {
                pauseInput.finish()
                continuation.finish()
                await analyzer.cancelAndFinishNow()
                throw error
            }
        } onCancel: {
            pauseInput.finish()
            continuation.finish()
            Task { await analyzer.cancelAndFinishNow() }
        }
    }

    private static func finalize(_ analyzer: SpeechAnalyzer, at pauses: AsyncStream<CMTime>) async throws {
        for await time in pauses {
            try Task.checkCancellation()
            try await analyzer.finalize(through: time)
        }
    }

    private static func collect(_ transcriber: SpeechTranscriber, matcher: WordMatcher, segment: WordAudioSegment,
                                finalOnly: Bool, englishOnly: Bool, excerpt: Bool,
                                report: @escaping @MainActor ([TimedWord]) -> Void) async throws {
        var final: [SpeechWordRun] = []
        for try await result in transcriber.results {
            try Task.checkCancellation()
            if finalOnly && !result.isFinal { continue }
            let runs = result.text.runs.compactMap { run -> SpeechWordRun? in
                guard let time = run.audioTimeRange else { return nil }
                return SpeechWordRun(text: String(result.text[run.range].characters), start: time.start.seconds,
                                     end: time.end.seconds)
            }
            if result.isFinal { final.append(contentsOf: runs) }
            let words = matcher.match(result.isFinal ? final : final + runs, final: result.isFinal, excerpt: excerpt).filter {
                !englishOnly || WordAudioSegment.containsEnglish((segment.text as NSString).substring(with: $0.range))
            }.map {
                TimedWord(range: NSRange(location: $0.range.location + segment.textOffset, length: $0.range.length),
                          start: $0.start + segment.timeOffset, end: $0.end + segment.timeOffset)
            }
            await report(words)
        }
    }

    fileprivate enum WordTimingError: Error { case format }
}

struct OpeningWordTiming {
    private let range: NSRange
    private var silence = SpeechPauses(onsetWindows: 2)
    private var bytesRemaining = Int(SpeechPlayer.sampleRate) * MemoryLayout<Int16>.size

    init?(text: String) {
        let prefix = String(text.prefix(420))
        guard WordAudioSegment.locale(for: prefix)?.language.languageCode?.identifier == "zh",
              let range = WordTiming.firstMandarinWord(in: prefix) else { return nil }
        self.range = range
    }

    mutating func append(_ pcm: Data) -> TimedWord? {
        let count = min(pcm.count, bytesRemaining)
        guard count > 0 else { return nil }
        _ = silence.append(pcm.prefix(count))
        bytesRemaining -= count
        guard silence.reachedSpeech else { return nil }
        bytesRemaining = 0
        let onset = silence.leadingSilence
        return TimedWord(range: range, start: onset, end: onset + 0.45)
    }
}

struct SpeechPauses {
    private static let sampleRate = Int32(SpeechPlayer.sampleRate)
    private static let windowFrames = Int(sampleRate) / 50
    private static let silencePower = Double(windowFrames) * 328 * 328
    private let silentWindows: Int
    private static let framesAfterPause = Int64(windowFrames * 5)
    private let onsetWindows: Int
    private var frames: Int64 = 0
    private var power: Double = 0
    private var quietWindows = 0
    private var heardSpeech = false
    private var firstSpeechFrame: Int64?
    private var voicedWindows = 0

    init(onsetWindows: Int = 1, silentWindows: Int = 18) {
        self.onsetWindows = onsetWindows
        self.silentWindows = silentWindows
    }

    var leadingSilence: TimeInterval { Double(firstSpeechFrame ?? frames) / Double(Self.sampleRate) }
    var reachedSpeech: Bool { firstSpeechFrame != nil }

    mutating func append(_ pcm: Data) -> CMTime? {
        guard pcm.count.isMultiple(of: 2) else { return nil }
        var cut: Int64?
        pcm.withUnsafeBytes { data in
            for index in stride(from: 0, to: data.count, by: 2) {
                let sample = Double(Int16(littleEndian: data.loadUnaligned(fromByteOffset: index, as: Int16.self)))
                power += sample * sample
                frames += 1
                guard frames.isMultiple(of: Int64(Self.windowFrames)) else { continue }
                if power > Self.silencePower {
                    if firstSpeechFrame == nil {
                        voicedWindows += 1
                        if voicedWindows == onsetWindows {
                            firstSpeechFrame = frames - Int64(Self.windowFrames * onsetWindows)
                        }
                    }
                    quietWindows = 0
                    heardSpeech = true
                } else {
                    voicedWindows = 0
                    quietWindows += 1
                    if heardSpeech, quietWindows == silentWindows {
                        cut = frames - Int64(Self.windowFrames * silentWindows) + Self.framesAfterPause
                        heardSpeech = false
                    }
                }
                power = 0
            }
        }
        return cut.map { CMTime(value: $0, timescale: Self.sampleRate) }
    }
}

private struct AnalysisPCM {
    let source: AVAudioFormat
    let output: AVAudioFormat
    let converter: AVAudioConverter?

    init?(source: AVAudioFormat, output: AVAudioFormat) {
        self.source = source
        self.output = output
        if source == output { converter = nil }
        else {
            guard let converter = AVAudioConverter(from: source, to: output) else { return nil }
            converter.primeMethod = .none
            self.converter = converter
        }
    }

    func yield(_ bytes: Data, to continuation: AsyncStream<AnalyzerInput>.Continuation) throws {
        guard bytes.count.isMultiple(of: 2), !bytes.isEmpty,
              let buffer = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: AVAudioFrameCount(bytes.count / 2)),
              let samples = buffer.int16ChannelData?[0] else { throw WordTiming.WordTimingError.format }
        bytes.copyBytes(to: UnsafeMutableRawBufferPointer(start: samples, count: bytes.count))
        buffer.frameLength = buffer.frameCapacity
        if converter == nil { continuation.yield(AnalyzerInput(buffer: buffer)) }
        else { try convert(buffer, to: continuation) }
    }

    func finish(_ continuation: AsyncStream<AnalyzerInput>.Continuation) throws {
        if converter != nil { try convert(nil, to: continuation) }
    }

    private func convert(_ buffer: AVAudioPCMBuffer?, to continuation: AsyncStream<AnalyzerInput>.Continuation) throws {
        let frames = Double(buffer?.frameLength ?? 0) * output.sampleRate / source.sampleRate
        guard let converter, let rendered = AVAudioPCMBuffer(pcmFormat: output,
                                                              frameCapacity: AVAudioFrameCount(ceil(frames)) + 256) else {
            throw WordTiming.WordTimingError.format
        }
        var offered = false
        var error: NSError?
        let status = converter.convert(to: rendered, error: &error) { _, state in
            if let buffer, !offered {
                offered = true
                state.pointee = .haveData
                return buffer
            }
            state.pointee = buffer == nil ? .endOfStream : .noDataNow
            return nil
        }
        if status == .error { throw error ?? WordTiming.WordTimingError.format as NSError }
        if rendered.frameLength > 0 { continuation.yield(AnalyzerInput(buffer: rendered)) }
    }
}
