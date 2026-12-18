import AVFoundation
import Foundation

@MainActor
enum LocalSpeechTimingChecks {
    nonisolated private static let text = "今天早上，蓝色的邮车经过安静的河岸。我们停在木桥旁边，看见一只白鹭从水面飞过。"

    static func checkMerge() throws {
        func word(_ offset: Int, _ start: Double, _ end: Double) -> TimedWord {
            TimedWord(range: NSRange(location: offset, length: 2), start: start, end: end)
        }
        let first = word(0, 0.2, 0.5)
        let missing = word(2, 0.6, 0.8)
        let last = word(4, 0.9, 1.2)
        let candidates = [word(0, 0.1, 0.4), missing, word(6, 1.0, 1.3)]
        try LocalChecks.expect(WordTiming.fillingGaps(in: [first, last], with: candidates) == [first, missing, last],
                               "The opening pass displaced an existing word or produced an overlapping timestamp")
        print("PASS opening timestamps fill only gaps confirmed in both text and time")
    }

    static func checkFastOpening() throws {
        // The two slower TextEdit packets in build 25 triggered a second wait.
        for delay in [0.20, 0.458, 0.693] {
            try LocalChecks.expect(Reader.voiceboxHighlightLead(after: delay, anchoredOpening: true) == 0 &&
                                   Reader.voiceboxHighlightLead(after: delay) > 0,
                                   "Only an anchored Qwen opening should skip the highlight wait")
        }
        guard let range = WordTiming.firstMandarinWord(in: " 「今天早上，蓝色的邮车经过河岸。」") else {
            throw ReadError("The original opening word was missing")
        }
        try LocalChecks.expect(range == NSRange(location: 2, length: 2) &&
            WordTiming.firstMandarinWord(in: "12 辆邮车") == nil &&
            WordTiming.firstMandarinWord(in: "AI 和邮车") == nil, "A non-Mandarin opening was skipped or misidentified")
        let opening = TimedWord(range: range, start: 0.22, end: 0.42)
        let early = TimedWord(range: range, start: 0, end: 0.12)
        let next = TimedWord(range: NSRange(location: 4, length: 2), start: 0.35, end: 0.38)
        let words = [early, next]
        let immediate = TimedWord(range: range, start: 0, end: 0.30)
        try LocalChecks.expect(words.word(at: 0.10, opening: opening) == nil &&
            words.word(at: 0.22, opening: opening) == opening &&
            words.word(at: 0.36, opening: opening) == next &&
            words.word(at: 0.39, opening: opening) == nil &&
            [TimedWord]().word(at: 0.43, opening: opening) == nil &&
            [TimedWord]().word(at: 0.43, opening: opening, keepingOpening: true) == opening &&
            [TimedWord]().word(at: 0.78, opening: opening, keepingOpening: true) == nil &&
            [TimedWord]().word(at: 0, opening: immediate) == nil &&
            [TimedWord]().word(at: 0.01, opening: immediate) == immediate &&
            OpeningWordTiming(text: "12 辆邮车") == nil && OpeningWordTiming(text: "AI 和邮车") == nil,
            "The opening highlight crossed leading silence, overrode another word or outlived its short window")
        print("PASS warm Qwen starts immediately and anchors the opening word to voiced audio")
        try checkMarinHandoff()
    }

    private static func checkMarinHandoff() throws {
        // OpenAI A0: a provisional word was withdrawn before the short excerpt
        // confirmed the first pair. Playhead seconds, relative to the same PCM.
        let first = NSRange(location: 0, length: 2)
        let second = NSRange(location: 2, length: 2)
        var detector = OpeningWordTiming(text: text)
        var packet = Data(count: 960) // 20 ms of silence at 24 kHz, mono 16-bit
        packet.append(Data(repeating: 8, count: 1_920))
        guard let anchor = detector?.append(packet) else { throw ReadError("No Mandarin onset") }
        let partial = TimedWord(range: first, start: 0, end: 1.088)
        let pair = [TimedWord(range: first, start: 0, end: 0.36),
                    TimedWord(range: second, start: 0.36, end: 0.84)]
        var shown: TimedWord?
        for tick in 0...500 {
            let time = Double(tick) / 1000
            let available = tick >= 164 ? pair : (148..<153).contains(tick) ? [partial] : []
            shown = available.word(at: time, opening: anchor, keepingOpening: shown?.range == first)
            let expected: NSRange? = tick < 20 ? nil : tick < 360 ? first : second
            try LocalChecks.expect(shown?.range == expected, "Marin handoff missing or early at \(tick) ms")
        }
        print("PASS Marin opening remains visible across withdrawn provisional timings")
    }

    static func checkRecordings() async throws {
        try await checkVoiceboxOpening()
        try await checkBuild24("build24-brave-1")
        try await checkBuild24("build24-textedit-3")
        try await checkBuild24("build24-brave-3")
        try await checkBuild25("build25-textedit-3")
        try await checkBuild25("build25-brave-2")
        try await checkBuild25("build25-brave-3")
        try await checkMixed()
        try checkOpeningRecording("opening-textedit", firstSound: 0.32, firstTiming: 0.704, nextTiming: 1.052)
        try checkOpeningRecording("opening-brave", firstSound: 0.30, firstTiming: 0.501, nextTiming: 0.813)
        // Live playback can omit a recognized first word and deliver the next word late.
        try checkOpeningRecording("opening-textedit", firstSound: 0.32, firstTiming: nil, nextTiming: 1.09)
        // Build 21's desktop recordings, replayed with their playback starts and warm MLX packet cadence.
        let openingWords = ["今天", "早上", "邮车", "白鹭"]
        let openingText = "今天早上蓝色的邮车经过"
        try await replay("build21-textedit", provider: .mlxAudio, firstPacket: 0.345, playbackStart: 0.393,
                         onsets: [0.24, 0.54, 1.98, 6.18], targetWords: openingWords,
                         packetInterval: 0.235, expectedPrefix: openingText, openingVoiceStart: 0.24)
        try await replay("build21-brave", provider: .mlxAudio, firstPacket: 0.338, playbackStart: 0.462,
                         onsets: [0.22, 0.54, 2.04, 6.36], targetWords: openingWords,
                         packetInterval: 0.235, expectedPrefix: openingText, openingVoiceStart: 0.22)
        // Serena sometimes extends the second word into the end margin of the first excerpt.
        try await replay("long-second-word", provider: .mlxAudio, firstPacket: 0.325, playbackStart: 0.421,
                         onsets: [0.22, 0.54], targetWords: ["今天", "早上"], packetInterval: 0.235,
                         expectedPrefix: "今天早上", openingVoiceStart: 0.22)
        // A longer opening can leave too little of the second word in the first excerpt.
        try await replay("long-opening", provider: .mlxAudio, firstPacket: 0.321, playbackStart: 0.445,
                         onsets: [0.40, 1.02], targetWords: ["今天", "早上"], packetInterval: 0.235,
                         expectedPrefix: "今天早上", openingVoiceStart: 0.40)
        // The packet crossing 1.20 seconds can already contain the rest of the second word.
        try await replay("buffered-opening", provider: .mlxAudio, firstPacket: 0.326, playbackStart: 0.465,
                         onsets: [0.22, 0.60], targetWords: ["今天", "早上"], packetInterval: 0.260,
                         expectedPrefix: "今天早上", openingVoiceStart: 0.22)
        try await checkSlowOpening()
        // The baseline transcript confirms the whole passage through 白鹭.
        try await replay("brave-qwen", provider: .mlxAudio, firstPacket: 0.34, playbackStart: 0.49,
                         onsets: [2.10, 7.14], packetInterval: 0.235,
                         expectedPrefix: "今天早上蓝色的邮车经过安静的河岸我们停在木桥旁边看见一只白鹭")
        try await replay("textedit", firstPacket: 0.807, playbackStart: 1.317, onsets: [2.46, 8.05])
        try await replay("brave", firstPacket: 0.734, playbackStart: 1.247, onsets: [2.79, 7.93])
        // First four seconds of a real warm Serena reading that lost 邮车.
        try await replay("serena-opening", firstPacket: 0.19, playbackStart: 0.34, onsets: [0.54, 1.02, 2.16],
                         targetWords: ["早上", "蓝色", "邮车"], packetInterval: 0.12,
                         expectedPrefix: "今天早上蓝色的邮车经过")
    }

    static func checkMixed() async throws {
        let phrase = "今天早上，我们读到 Frontier earlier，然后看见一只白鹭。"
        let original = phrase as NSString
        let reference = ["早上": 0.48, "Frontier": 1.74, "earlier": 2.28, "白鹭": 3.96]
        let audio = try recording("mixed-build23", provider: .mlxAudio)
        let (stream, input) = AsyncStream<Data>.makeStream()
        let supply = Task {
            defer { input.finish() }
            for offset in stride(from: 0, to: audio.count, by: 23_040) {
                input.yield(audio.subdata(in: offset..<min(audio.count, offset + 23_040)))
                try await Task.sleep(for: .milliseconds(140))
            }
        }
        defer { supply.cancel() }
        var latest: [TimedWord] = []
        try await WordTiming.analyze(.init(text: phrase, textOffset: 0, timeOffset: 0, audio: stream),
                                     fastOpening: true) { latest = $0 }
        for key in reference.keys.sorted() {
            guard let word = latest.first(where: { $0.range == original.range(of: key) }),
                  abs(word.start - reference[key]!) <= 0.100 else {
                throw ReadError("Missing or mistimed original word in mixed recording: \(key)")
            }
        }
        print("PASS mixed recording aligns both languages and the final homophone")

        // A pause after the opening Mandarin phrase split the English recognizer's
        // context. Check the live handoff as well as the final cached timeline.
        let targets = ["早上", "Frontier", "earlier", "白鹭"]
        let prefix = "今天早上我们读到Frontierearlier然后看见一只白鹭"
        try await replay("mixed-build29", provider: .mlxAudio, firstPacket: 0.261, playbackStart: 0.31,
                         onsets: [0.60, 2.16, 2.76, 4.50], targetWords: targets, packetInterval: 0.212,
                         expectedPrefix: prefix, checkReplay: true, text: phrase)
        try await replay("mixed-build29", firstPacket: 0.172, playbackStart: 0.22,
                         onsets: [0.54, 2.10, 2.70, 4.32], targetWords: targets, packetInterval: 0.142,
                         expectedPrefix: prefix, checkReplay: true, text: phrase)
    }

    static func checkBuild24(_ sample: String) async throws {
        // First packet, playback start and average interval to the fourth packet
        // from the candidate trace. The offline reference uses the entire recording.
        let first: Double, playback: Double, interval: Double, reference: [Double]
        switch sample {
        case "build24-brave-1":
            (first, playback, interval, reference) = (0.554, 1.290, 0.235, [0.22, 0.54, 1.98, 6.96])
        case "build24-textedit-3":
            (first, playback, interval, reference) = (0.227, 0.294, 0.167, [0.24, 0.54, 1.98, 6.78])
        case "build24-brave-3":
            (first, playback, interval, reference) = (0.299, 0.395, 0.258, [0.24, 0.60, 1.98, 6.48])
        default: throw ReadError("Unknown recording")
        }
        try await replay(sample, firstPacket: first, playbackStart: playback, onsets: reference,
                         targetWords: ["今天","早上","邮车","白鹭"], packetInterval: interval,
                         expectedPrefix: "今天早上蓝色的邮车经过", openingVoiceStart: reference[0])
    }

    static func checkBuild25(_ sample: String) async throws {
        // Real PCM and first-render offsets. The trace did not timestamp every
        // packet, so approximate steady delivery at the measured stream rate.
        let first: Double, playback: Double, interval: Double, reference: [Double]
        switch sample {
        case "build25-textedit-3":
            (first, playback, interval, reference) = (0.382, 0.449, 0.280, [0.24, 0.60, 2.34, 8.22])
        case "build25-brave-2":
            (first, playback, interval, reference) = (0.329, 0.457, 0.284, [0.22, 0.54, 1.98, 6.78])
        case "build25-brave-3":
            (first, playback, interval, reference) = (0.346, 0.387, 0.280, [0.24, 0.54, 2.22, 6.96])
        default: throw ReadError("Unknown recording")
        }
        try await replay(sample, firstPacket: first, playbackStart: playback, onsets: reference,
                         targetWords: ["今天", "早上", "邮车", "白鹭"], packetInterval: interval,
                         expectedPrefix: "今天早上蓝色的邮车经过", openingVoiceStart: reference[0],
                         checkReplay: true)
    }

    static func checkVoiceboxOpening() async throws {
        // The original drawing log hid the opening at 0.441 s. Feed the same
        // recording at a conservative packet cadence, independent of that log.
        try await replay("warm-build23", firstPacket: 0.267, playbackStart: 0.382,
                         onsets: [0.22, 0.54, 2.10, 6.60], targetWords: ["今天", "早上", "邮车", "白鹭"],
                         packetInterval: 0.18, expectedPrefix: "今天早上蓝色的邮车经过", openingVoiceStart: 0.22)
    }

    static func checkSlowOpening(repetitions: Int = 1) async throws {
        for _ in 0..<repetitions {
            // Playback can start while the next packets are still in flight.
            try await replay("build21-textedit", provider: .mlxAudio, firstPacket: 0.315, playbackStart: 0.335,
                             onsets: [0.24, 0.54], targetWords: ["今天", "早上"], packetInterval: 0.290,
                             expectedPrefix: "今天早上蓝色的邮车经过", openingVoiceStart: 0.24)
        }
    }

    private static func checkOpeningRecording(_ fixture: String, firstSound: Double,
                                              firstTiming: Double?, nextTiming: Double) throws {
        let pcm = try recording(fixture, provider: .mlxAudio)
        let first = TimedWord(range: (text as NSString).range(of: "今天"), start: 0, end: nextTiming)
        let next = TimedWord(range: (text as NSString).range(of: "早上"), start: 0.66, end: nextTiming + 0.10)
        // Reproduce the times at which the formal app could first use these results.
        let end = Int((nextTiming + 0.05) * 100)
        try LocalChecks.expect(Double(pcm.count) / (2 * SpeechPlayer.sampleRate) > next.end,
                               "The opening fixture is too short")
        guard var detector = OpeningWordTiming(text: text) else { throw ReadError("The opening is not eligible") }
        var opening: TimedWord?
        var deliveredBytes = 0
        let bufferBytes = Int(SpeechPlayer.sampleRate) / 10 * MemoryLayout<Int16>.size
        var shownAt: TimeInterval?
        var reachedNextWord = false
        var previousRange: NSRange?
        for tick in 0...end {
            let time = Double(tick) / 100
            let received = min(pcm.count, (tick / 10 + 1) * bufferBytes)
            if received > deliveredBytes {
                opening = detector.append(pcm[deliveredBytes..<received]) ?? opening
                deliveredBytes = received
            }
            let available: [TimedWord]
            if time >= nextTiming {
                available = firstTiming == nil ? [next] : [first, next]
            } else if let firstTiming, time >= firstTiming {
                available = [first]
            } else {
                available = []
            }
            let shown = available.word(at: time, opening: opening, keepingOpening: previousRange == first.range)
            if time < firstSound {
                try LocalChecks.expect(shown == nil, "The first word lit during leading silence in \(fixture)")
            }
            if shown?.range == first.range, shownAt == nil { shownAt = time }
            if shownAt != nil {
                let expected = time < nextTiming ? first.range : next.range
                try LocalChecks.expect(shown?.range == expected, "The opening wash disappeared or skipped a word in \(fixture)")
            }
            reachedNextWord = reachedNextWord || shown?.range == next.range
            previousRange = shown?.range
        }
        guard let shownAt, shownAt - firstSound <= 0.100, reachedNextWord else {
            throw ReadError("First word was late in \(fixture): \(shownAt ?? -1) s, voice at \(firstSound) s")
        }
        if firstTiming == nil {
            print("PASS \(fixture) stays visible until a late next word when recognition omits the first")
        } else {
            print("PASS \(fixture) lights the first word within 100 ms and hands off without a gap")
        }
    }

    static func recording(_ fixture: String, provider: LocalSpeechProvider) throws -> Data {
        let directory = provider == .voicebox ? "Voicebox" : "MLXAudio"
        let url = URL(fileURLWithPath: "Tests/Fixtures/\(directory)/\(fixture).flac")
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatInt16, interleaved: false)
        let format = file.processingFormat
        guard format.sampleRate == SpeechPlayer.sampleRate, format.channelCount == 1,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(file.length))
        else { throw ReadError("Invalid timing fixture format") }
        try file.read(into: buffer)
        guard let samples = buffer.int16ChannelData?[0] else { throw ReadError("Missing timing fixture audio") }
        return Data(bytes: samples, count: Int(buffer.frameLength) * 2)
    }

    private static func replay(_ fixture: String, provider: LocalSpeechProvider = .voicebox,
                               firstPacket: Double, playbackStart: Double,
                               onsets: [Double], targetWords: [String] = ["邮车", "白鹭"],
                               packetInterval: Double = 0.24, expectedPrefix: String? = nil,
                               openingVoiceStart: TimeInterval? = nil, checkReplay: Bool = false,
                               text: String = LocalSpeechTimingChecks.text) async throws {
        let pcm = try recording(fixture, provider: provider)
        let (stream, input) = AsyncStream<Data>.makeStream()
        let segment = WordAudioSegment(text: text, textOffset: 0, timeOffset: 0, audio: stream)
        let clock = ContinuousClock()
        let began = clock.now
        var latest: [TimedWord] = []
        var opening: TimedWord?
        let analysis = Task {
            try await WordTiming.analyze(segment, finalizeDuringPauses: provider == .voicebox,
                                         fastOpening: true) { latest = $0 }
        }
        let producer = Task {
            let packetBytes = provider == .voicebox ? 15_360 : 23_040
            var detector = openingVoiceStart == nil ? nil : OpeningWordTiming(text: text)
            for (index, offset) in stride(from: 0, to: pcm.count, by: packetBytes).enumerated() {
                try await clock.sleep(until: began + .seconds(firstPacket + Double(index) * packetInterval))
                let packet = pcm.subdata(in: offset..<min(offset + packetBytes, pcm.count))
                input.yield(packet)
                if let word = detector?.append(packet) {
                    opening = word
                    detector = nil
                }
            }
            input.finish()
        }
        defer { input.finish(); producer.cancel(); analysis.cancel() }
        let ranges = targetWords.map { (text as NSString).range(of: $0) }
        var displayed: [NSRange: Double] = [:]
        var previousRange: NSRange?
        let duration = Double(pcm.count) / (2 * SpeechPlayer.sampleRate)
        while clock.now < began + .seconds(playbackStart + duration) {
            let elapsed = began.duration(to: clock.now).components
            let position = Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18 - playbackStart
            let mark = latest.word(at: position, opening: opening, keepingOpening: previousRange == opening?.range)
            if let openingVoiceStart {
                if position < openingVoiceStart {
                    try LocalChecks.expect(mark == nil, "A word lit during leading silence in \(fixture)")
                }
                if displayed[ranges[0]] != nil, displayed[ranges[1]] == nil {
                    try LocalChecks.expect(mark?.range == ranges[0] || mark?.range == ranges[1],
                                           "The opening wash blinked or skipped the second word in \(fixture)")
                }
            }
            if let mark, ranges.contains(mark.range), displayed[mark.range] == nil {
                displayed[mark.range] = position
            }
            previousRange = mark?.range
            try await Task.sleep(for: .milliseconds(10))
        }
        try await producer.value
        try await analysis.value
        if checkReplay {
            for (i, range) in ranges.enumerated() {
                let cached = latest.word(at: onsets[i] + 0.050, opening: opening)
                try LocalChecks.expect(cached?.range == range, "Replay missed \(targetWords[i]) in \(fixture)")
            }
            print("Replay aligned in \(fixture), live offsets (ms): " + ranges.enumerated().map { i, range in
                displayed[range].map { String(format: "%.0f", ($0 - onsets[i]) * 1000) } ?? "missing"
            }.joined(separator: ", "))
        }
        for (index, range) in ranges.enumerated() {
            guard let time = displayed[range], abs(time - onsets[index]) <= 0.100,
                  openingVoiceStart == nil || index >= 2 || time >= onsets[index] else {
                let actual = displayed[range].map { String(format: "%.3f s", $0) } ?? "missing"
                throw ReadError("Word timing missed its 100 ms window in \(fixture) for \(targetWords[index]): \(actual), expected near \(onsets[index]) s")
            }
        }
        let aligned = latest.map { (text as NSString).substring(with: $0.range) }.joined()
        let complete = expectedPrefix.map { aligned.hasPrefix($0) } ?? (aligned == text.filter { !$0.isPunctuation })
        try LocalChecks.expect(complete,
                               "A neighbouring word disappeared from the final alignment in \(fixture)")
        print("PASS \(fixture) recording preserves word alignment and highlights its targets within 100 ms")
    }
}
