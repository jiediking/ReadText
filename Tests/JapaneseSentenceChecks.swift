import Foundation
import Speech

// Experiment on the paired fixtures only. Keep sentence evidence out of the word timeline.
struct JapaneseSentenceChecks {
    struct Head: Equatable {
        let range: NSRange
        let start: Double
    }

    let ranges: [NSRange]
    private let keys: [(tail: [Character], prefix: [Character])]

    // Preserve kana voicing, long vowels and the original UTF-16 ranges.
    private static func letters(_ text: String) -> [Character] {
        Array(text.folding(options: [.widthInsensitive], locale: nil).lowercased().filter { $0.isLetter || $0.isNumber })
    }

    private static func positions(_ prefix: [Character], in text: [Character]) -> [Int] {
        text.indices.filter { text[$0...].starts(with: prefix) }
    }

    init(_ text: String, ranges: [NSRange]) {
        self.ranges = ranges
        let sentences = ranges.map { Self.letters((text as NSString).substring(with: $0)) }
        let all = sentences.flatMap { $0 }
        // Include the opening so that a common ending such as です cannot stand
        // in for a missing first sentence. Stop at the first ambiguous boundary.
        var keys = [(tail: [Character], prefix: [Character])]()
        var tail = [Character]()
        for next in sentences {
            guard let length = (3...6).first(where: {
                next.count >= $0 && Self.positions(Array(next.prefix($0)), in: all).count == 1
            }) else { break }
            let prefix = next.prefix(length)
            guard String(prefix).range(of: #"[\p{Han}\p{Hiragana}\p{Katakana}]"#, options: .regularExpression) != nil else { break }
            keys.append((tail, Array(prefix)))
            tail = Array(next.suffix(2))
        }
        self.keys = keys
    }

    // A segment starting inside a sentence is a continuation, not a new onset.
    func opening(offset: Int, time: Double) -> Head? {
        guard time.isFinite, time >= 0, let sentence = ranges.first(where: { $0.location == offset }) else { return nil }
        return Head(range: sentence, start: time)
    }

    // A retrospective check only. Quiet never selects a sentence or moves a timestamp.
    func timingConflict(_ head: Head, runs: [SpeechWordRun], quiet: [Range<Double>]) -> Bool {
        func beyondTolerance(_ delta: Double) -> Bool {
            (delta * SpeechPlayer.sampleRate).rounded() > 0.15 * SpeechPlayer.sampleRate
        }
        let opening = head.range == ranges.first
        let words = runs.filter { $0.text.contains { $0.isLetter || $0.isNumber } }
        guard let index = words.firstIndex(where: { opening || $0.start == head.start }) else { return true }
        let run = words[index]
        guard run.start >= 0, run.end > run.start else { return true }
        if opening {
            guard let key = keys.first, Self.positions(key.prefix, in: Self.letters(runs.map(\.text).joined())) == [0],
                  !beyondTolerance(abs(run.start - head.start)) else { return true }
        }
        return quiet.contains { pause in
            if pause.contains(run.start) && pause.upperBound >= run.end { return true }
            let resume = pause.upperBound
            if resume >= run.end { return false }
            // A resumption belonging to the previous word is not evidence for this one.
            if index > 0 && resume < words[index - 1].end { return false }
            return beyondTolerance(abs(resume - run.start))
        }
    }

    func following(_ runs: [SpeechWordRun], duration: Double) -> [Head] {
        guard JapaneseTimingChecks.validTimeline(runs, duration: duration) else { return [] }
        var heard = [Character]()
        var starts = [Int: Double]()
        for run in runs {
            starts[heard.count] = run.start
            heard += Self.letters(run.text)
        }
        // A voicing mark in a separate run can disappear when filtered in isolation.
        // Reject the mapping if those per-run offsets change the normalized text.
        guard heard == Self.letters(runs.map(\.text).joined()) else { return [] }
        let matches = keys.map { Self.positions($0.prefix, in: heard) }
        guard let first = keys.first, matches[0] == [0] else { return [] }
        var result = [Head]()
        var cursor = first.prefix.count
        for i in keys.indices.dropFirst() {
            let key = keys[i]
            guard matches[i].count == 1, let match = matches[i].first, match >= cursor,
                  !matches.dropFirst(i + 1).contains(where: { ($0.first ?? Int.max) < match }),
                  heard[..<match].suffix(key.tail.count).elementsEqual(key.tail),
                  let start = starts[match] else { break }
            result.append(Head(range: ranges[i], start: start))
            cursor = match + key.prefix.count
        }
        return result
    }

    // Seconds relative to the request. The player queues 100 ms blocks until seal.
    // Count stalls only before the requested sample, never while audio is buffered.
    struct Playback {
        private var blocks = [(end: Double, delay: Double)]()
        private var arrivals = [(time: Double, seconds: Double)]()
        private var sealed = false

        mutating func append(bytes: Int, at arrival: Double, sealed: Bool = false) {
            self.sealed = sealed
            arrivals.append((arrival, Double(bytes) / (2 * SpeechPlayer.sampleRate)))
            let end = Double(sealed ? bytes : bytes / 4800 * 4800) / (2 * SpeechPlayer.sampleRate)
            let previous = blocks.last ?? (end: 0, delay: 0)
            guard end > previous.end else { return }
            blocks.append((end, max(previous.delay, arrival - previous.end)))
        }

        func due(_ sample: Double) -> Double {
            sample + (blocks.first { sample < $0.end }?.delay ?? blocks.last?.delay ?? 0)
        }

        func received(at time: Double) -> Double {
            arrivals.last { $0.time <= time }?.seconds ?? 0
        }

        func expired(at time: Double, end: Double?) -> Bool? {
            if let end { return time >= due(end) }
            // Even an unknown sentence boundary cannot extend past the sealed audio.
            if sealed, let last = blocks.last, time >= last.end + last.delay { return true }
            return nil
        }
    }

    struct Update {
        let at: Double
        let heads: [Head]
        let end: Double
        let final: Bool
    }

    struct Trace {
        var final = [SpeechWordRun]()
        var updates = [Update]()
    }

    func listen(_ audio: AsyncStream<Data>, sent: ContinuousClock.Instant) async throws -> Trace {
        try await JapaneseTimingChecks.recognize("live") { pcm, feed, _ in
            for await bytes in audio {
                try Task.checkCancellation()
                try pcm.yield(bytes, to: feed)
            }
        } receive: { transcriber, _ in
            var trace = Trace()
            for try await result in transcriber.results {
                try Task.checkCancellation()
                let runs = JapaneseTimingChecks.runs(result)
                let current = trace.final + runs
                if result.isFinal { trace.final = current }
                let heads = following(current, duration: .greatestFiniteMagnitude)
                let end = current.map(\.end).filter(\.isFinite).max() ?? 0
                trace.updates.append(Update(at: sent.duration(to: .now) / .seconds(1), heads: heads,
                                            end: end, final: result.isFinal))
            }
            return trace
        }
    }

    // A provisional match becomes eligible on its second observation. Remember
    // withdrawals even if the same result is eventually reinstated.
    struct Evidence {
        let onset: Double
        var previous = [Head]()
        var ready = [(head: Head, at: Double)]()
        var revisions = 0
        var withdrawn = Set<NSRange>()

        mutating func observe(_ update: Update, playback: Playback) {
            let current = update.end <= playback.received(at: update.at) &&
                (update.heads.first?.start ?? 0) > onset ? update.heads : []
            let stable = update.final ? current : zip(previous, current).prefix { $0 == $1 }.map(\.1)
            if !current.starts(with: previous) { revisions += 1 }
            for old in ready where !stable.contains(old.head) && playback.due(old.head.start) <= update.at {
                withdrawn.insert(old.head.range)
            }
            ready = stable.map { head in (head, ready.first { $0.head == head }?.at ?? update.at) }
            previous = current
        }
    }

    func report(_ trace: Trace, playback: Playback, duration: Double, onset: Double?, detected: Double?,
                quiet: [Range<Double>]) throws {
        guard let onset, let detected, let first = opening(offset: 0, time: onset),
              trace.updates.last?.final == true, JapaneseTimingChecks.validTimeline(trace.final, duration: duration) else {
            throw ReadError("Missing onset or invalid final Japanese speech timings")
        }
        var evidence = Evidence(onset: onset)
        for update in trace.updates { evidence.observe(update, playback: playback) }
        let heads = [(head: first, at: detected)] + evidence.ready
        let conflicts = heads.map { timingConflict($0.head, runs: trace.final, quiet: quiet) }
        print("live final", trace.final.map { "\($0.text)@\($0.start)-\($0.end)" }.joined(separator: " "))
        print("updates \(trace.updates.count) provisional with heads \(trace.updates.filter { !$0.final && !$0.heads.isEmpty }.count) revisions \(evidence.revisions) withdrawn at or after due \(evidence.withdrawn.count)")
        for (i, range) in ranges.enumerated() {
            let withdrawn = evidence.withdrawn.contains(range)
            guard i < heads.count, heads[i].head.range == range else {
                print("sentence \(i+1) missing withdrawn \(withdrawn)")
                continue
            }
            let item = heads[i]
            var next: Double? = i + 1 == ranges.count ? duration : nil
            if i + 1 < heads.count, !conflicts[i+1], !evidence.withdrawn.contains(ranges[i+1]) {
                next = heads[i+1].head.start
            }
            let due = playback.due(item.head.start)
            let seen = trace.updates.first { $0.heads.contains(item.head) }?.at ?? item.at
            let lag = max(0, item.at - due)
            let expired = playback.expired(at: item.at, end: next).map(String.init) ?? "unknown"
            print("sentence \(i+1) offset \(range.location) onset \(item.head.start) due \(due) seen \(seen) ready \(item.at) lag \(lag) expired \(expired) conflict \(conflicts[i]) withdrawn \(withdrawn)")
        }
    }
}
