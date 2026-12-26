import CoreMedia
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
        private(set) var arrivals = [(time: Double, seconds: Double)]()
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

        func arrival(through sample: Double) -> Double? {
            let frame = (sample * SpeechPlayer.sampleRate).rounded()
            return arrivals.first { ($0.seconds * SpeechPlayer.sampleRate).rounded() >= frame }?.time
        }

        func expired(at time: Double, end: Double?) -> Bool? {
            if let end { return time >= due(end) }
            // Even an unknown sentence boundary cannot extend past the sealed audio.
            if sealed, let last = blocks.last, time >= last.end + last.delay { return true }
            return nil
        }
    }

    typealias Resumption = (pause: Range<Double>, energy: Double?)

    // Share exactly the same acoustic observations across all three traces.
    struct Signal {
        let onset: Double
        let energy: Double?
        let quiet: [Range<Double>]
        let completed: [Resumption]

        static func agrees(_ start: Double, _ energy: Double?) -> Bool {
            guard let energy else { return false }
            let rate = SpeechPlayer.sampleRate
            return (abs(energy - start) * rate).rounded() <= 0.15 * rate
        }

        // Keep detector uncertainty separate from raw ASR conflicts. A
        // missing pause by itself says nothing about a smoothly spoken head.
        func uncertain(_ head: Head, opening: Bool, runs: [SpeechWordRun]) -> Bool {
            if opening { return !Self.agrees(onset, energy) }
            let words = runs.filter { $0.text.contains { $0.isLetter || $0.isNumber } }
            guard let i = words.firstIndex(where: { $0.start == head.start }), i > 0 else { return true }
            return completed.contains {
                let resume = $0.pause.upperBound
                return resume >= words[i - 1].end && resume < words[i].end && !Self.agrees(resume, $0.energy)
            }
        }
    }

    // Cross-check completed pauses using the player's energy threshold. Keep
    // disagreements in the list so they cannot hide an ambiguous resumption.
    static func resumptions(_ pauses: [Range<Double>], packets: [JapaneseTimingChecks.Packet]) -> [Resumption] {
        guard !pauses.isEmpty else { return [] }
        let pcm = packets.reduce(into: Data()) { $0.append($1.pcm) }
        let rate = SpeechPlayer.sampleRate
        return pauses.map { pause in
            let from = Int(((pause.lowerBound + 0.10) * rate).rounded())
            let to = min(pcm.count / 2, Int(((pause.upperBound + 0.20) * rate).rounded()))
            var check = SpeechPauses(onsetWindows: 2)
            _ = check.append(pcm.subdata(in: (2 * from)..<(2 * to)))
            let estimate = Double(from) / rate + check.leadingSilence
            print("resume", pause.upperBound, "energy", check.reachedSpeech ? String(estimate) : "missing")
            return (pause, check.reachedSpeech ? estimate : nil)
        }
    }

    // Only suggest moving a confirmed later start out of one completed pause.
    // Never interpolate inside an untimed phrase, or use an end-of-stream silence.
    static func correction(for head: Head, in runs: [SpeechWordRun], completed: [Resumption],
                           finalized: Double, playback: Playback) -> (start: Double, ready: Double)? {
        let words = runs.filter { $0.text.contains { $0.isLetter || $0.isNumber } }
        guard let i = words.firstIndex(where: { $0.start == head.start }), i > 0,
              words[i - 1].end <= head.start, head.start < words[i].end else { return nil }
        let interval = words[i - 1].end..<words[i].end
        let nearby = completed.filter { interval.contains($0.pause.upperBound) }
        guard nearby.count == 1, let (pause, estimate) = nearby.first, pause.contains(head.start),
              let energy = estimate, interval.contains(energy),
              ((pause.upperBound - pause.lowerBound) * 1000).rounded() >= 360 else { return nil }
        let resume = pause.upperBound
        let rate = SpeechPlayer.sampleRate
        let shift = ((resume - head.start) * rate).rounded()
        let through = max(resume, energy) + 0.04
        guard shift > 0.15 * rate, shift <= 0.60 * rate,
              Signal.agrees(resume, energy),
              (through * rate).rounded() <= (words[i].end * rate).rounded(),
              let confirmed = playback.arrival(through: through) else { return nil }
        return (resume, max(finalized, confirmed))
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

        func confirmation(of head: Head, since ready: Double, playback: Playback) -> Double? {
            updates.first {
                $0.final && $0.at >= ready && $0.heads.contains(head) && $0.end <= playback.received(at: $0.at)
            }?.at
        }
    }

    struct Cut {
        let packet: Int
        let frame: Int

        // Classify only after replay. The sender cannot know whether silence
        // will end, or whether a queued request will miss the pause.
        func phase(received: Double, completed: [Resumption]) -> String {
            let target = Double(frame) / SpeechPlayer.sampleRate
            guard let match = completed.first(where: { $0.pause.contains(target) }) else { return "open" }
            return received > match.pause.upperBound ? "resumed" : "quiet"
        }
    }

    func listen(_ audio: AsyncStream<Data>, sent: ContinuousClock.Instant) async throws -> Trace {
        let (trace, _) = try await JapaneseTimingChecks.recognize("live") { pcm, feed, _ in
            for await bytes in audio {
                try Task.checkCancellation()
                try pcm.yield(bytes, to: feed)
            }
        } receive: { transcriber, _ in
            try await collect(transcriber, sent: sent)
        }
        return trace
    }

    private func collect(_ transcriber: SpeechTranscriber, sent: ContinuousClock.Instant) async throws -> Trace {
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

    // Pace delivery at the analyzer input. An extra queue can hide a slow
    // setup or delayed consumer even when the producer wakes up on time.
    func replay(_ packets: [JapaneseTimingChecks.Packet], sent: ContinuousClock.Instant,
                finished: ContinuousClock.Instant, early: Bool, cuts: [Cut], signal: Signal) async throws {
        let (pauses, trigger) = AsyncStream<CMTime>.makeStream()
        var playback = Playback()
        var bytes = 0
        var drift = 0.0
        var end = 0.0
        let start = ContinuousClock.now
        let (trace, requested) = try await JapaneseTimingChecks.recognize(
            early ? "pause" : "control", pauses: early ? pauses : nil
        ) { pcm, feed, _ in
            defer { trigger.finish() }
            for (index, packet) in packets.enumerated() {
                let target = start + sent.duration(to: packet.at)
                try await Task.sleep(until: target, tolerance: .zero, clock: .continuous)
                bytes += packet.pcm.count
                playback.append(bytes: bytes, at: start.duration(to: .now) / .seconds(1))
                try pcm.yield(packet.pcm, to: feed)
                drift = max(drift, abs(target.duration(to: .now) / .seconds(1)))
                if early, let cut = cuts.first(where: { $0.packet == index + 1 }) {
                    trigger.yield(CMTime(value: Int64(cut.frame), timescale: Int32(SpeechPlayer.sampleRate)))
                }
            }
            let finish = start + sent.duration(to: finished)
            try await Task.sleep(until: finish, tolerance: .zero, clock: .continuous)
            end = start.duration(to: .now) / .seconds(1)
            drift = max(drift, abs(end - sent.duration(to: finished) / .seconds(1)))
            playback.append(bytes: bytes, at: end, sealed: true)
        } receive: { transcriber, _ in
            try await collect(transcriber, sent: start)
        }
        guard requested.count == (early ? cuts.count : 0) else { throw ReadError("Missing pause request") }
        if drift > 0.020 { print("Exclude replay pair from latency comparisons (drift over 20 ms)") }
        print("replay end \(end) max packet drift \(drift) cuts \(early ? cuts.map(\.frame) : [])")
        for (cut, instant) in zip(cuts, requested) {
            let at = start.duration(to: instant) / .seconds(1)
            let received = playback.received(at: at)
            let phase = cut.phase(received: received, completed: signal.completed)
            print("cut \(cut.frame) packet \(cut.packet) requested \(at) received \(received) phase \(phase)")
        }
        try report(trace, playback: playback, duration: Double(bytes) / (2 * SpeechPlayer.sampleRate),
                   signal: signal, detected: playback.arrival(through: signal.onset + 0.04))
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

    func report(_ trace: Trace, playback: Playback, duration: Double, signal: Signal, detected: Double?) throws {
        guard let detected, let first = opening(offset: 0, time: signal.onset),
              trace.updates.last?.final == true, JapaneseTimingChecks.validTimeline(trace.final, duration: duration) else {
            throw ReadError("Missing onset or invalid final Japanese speech timings")
        }
        var evidence = Evidence(onset: signal.onset)
        for update in trace.updates { evidence.observe(update, playback: playback) }
        let heads = [(head: first, at: detected)] + evidence.ready
        let conflicts = heads.map { timingConflict($0.head, runs: trace.final, quiet: signal.quiet) }
        let uncertain = heads.map { signal.uncertain($0.head, opening: $0.head == first, runs: trace.final) }
        let reliable = heads.indices.map { !conflicts[$0] && !uncertain[$0] && !evidence.withdrawn.contains(heads[$0].head.range) }
        // The repeated final length is the seal. These timings let us verify
        // deadlines, stalls and cut phases later without retaining PCM.
        print("arrivals", playback.arrivals.map { "\($0.seconds)@\($0.time)" }.joined(separator: " "))
        print("live final", trace.final.map { "\($0.text)@\($0.start)-\($0.end)" }.joined(separator: " "))
        print("final updates", trace.updates.filter(\.final).map { "\($0.end)@\($0.at)" }.joined(separator: " "))
        print("updates \(trace.updates.count) provisional with heads \(trace.updates.filter { !$0.final && !$0.heads.isEmpty }.count) revisions \(evidence.revisions) withdrawn at or after due \(evidence.withdrawn.count)")
        for (i, range) in ranges.enumerated() {
            let withdrawn = evidence.withdrawn.contains(range)
            guard i < heads.count, heads[i].head.range == range else {
                print("sentence \(i+1) missing withdrawn \(withdrawn)")
                continue
            }
            let item = heads[i]
            var next: Double? = i + 1 == ranges.count ? duration : nil
            if i + 1 < heads.count, reliable[i+1] {
                next = heads[i+1].head.start
            }
            let due = playback.due(item.head.start)
            let seen = trace.updates.first { $0.heads.contains(item.head) }?.at ?? item.at
            let lag = max(0, item.at - due)
            let expired = playback.expired(at: item.at, end: next).map(String.init) ?? "unknown"
            let priorOK = !reliable.prefix(i).contains(false)
            print("sentence \(i+1) offset \(range.location) onset \(item.head.start) due \(due) seen \(seen) ready \(item.at) lag \(lag) expired \(expired) conflict \(conflicts[i]) withdrawn \(withdrawn) uncertain \(uncertain[i]) priorOK \(priorOK)")

            guard i > 0, let final = trace.confirmation(of: item.head, since: item.at, playback: playback) else { continue }
            let finalLag = max(0, final - due)
            let finalExpiry = playback.expired(at: final, end: next)
            let candidate = priorOK && reliable[i] && finalExpiry == false && final <= due + 0.300
            print("confirmation \(i+1) ready \(final) lag \(finalLag) expired \(finalExpiry.map(String.init) ?? "unknown") candidate \(candidate)")

            // Do not chain corrections or revive a revoked result.
            guard conflicts[i], priorOK, !uncertain[i], !withdrawn,
                  let proposed = Self.correction(for: item.head, in: trace.final, completed: signal.completed,
                                                 finalized: final, playback: playback),
                  playback.expired(at: proposed.ready, end: next) == false else { continue }
            let adjustedLag = max(0, proposed.ready - playback.due(proposed.start))
            print("proposal \(i+1) onset \(proposed.start) ready \(proposed.ready) lag \(adjustedLag)")
        }
    }
}
