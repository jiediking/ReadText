import Foundation

@MainActor
enum RealtimeChecks {
    static func check() async throws {
        let config = SpeechConfiguration(model: SpeechConfiguration.defaultModel, voice: "marin")
        let pool = IdleRealtime()
        let client = RealtimeSpeech(key: "fixture", configuration: config)
        let initial = pool.version
        pool.discard()
        try LocalChecks.expect(!pool.keep(client, version: initial), "Old task returned after invalidation")
        try LocalChecks.expect(client.directVoice == "marin", "Default voice missing in direct request")
        let custom = RealtimeSpeech(key: "fixture", configuration: SpeechConfiguration(model: "custom", voice: "marin"))
        defer { client.close(); custom.close() }
        try LocalChecks.expect(custom.directVoice == nil, "Custom protocol was changed")
        try LocalChecks.expect(pool.keep(client, version: pool.version), "Could not retain completed reading")
        try LocalChecks.expect(pool.take(config, key: "changed") == nil, "Reused a closed or mismatched connection")
        try LocalChecks.expect(!pool.keep(custom, version: pool.version), "Retained a custom session")
        // Opening the menu twice cannot start two sessions. An in-flight
        // preparation must not be adopted after the user leaves OpenAI.
        var starts = 0
        pool.prepare {
            starts += 1
            try await Task.sleep(for: .seconds(2))
            return client
        }
        pool.prepare { starts += 1; return custom }
        for _ in 0..<100 where starts == 0 {
            try await Task.sleep(for: .milliseconds(10))
        }
        try LocalChecks.expect(starts == 1 && pool.preparing, "Repeated menu open started extra work")
        pool.discard()
        await pool.waitForPreparation()
        try LocalChecks.expect(!pool.preparing && pool.empty, "Cancelled preparation survived")
        pool.prepare { throw RetryableSpeechError.connectionInterrupted }
        await pool.waitForPreparation()
        try LocalChecks.expect(pool.empty, "Failed preconnect blocked normal reading")
        let pending = RealtimeSpeech(key: "fixture", configuration: config)
        let before = pool.version
        pool.prepare {
            try? await Task.sleep(for: .seconds(3))
            return pending
        }
        await Task.yield()
        try LocalChecks.expect(pool.take(config, key: "fixture") == nil && pool.empty && pool.version != before,
                               "A user-triggered read stayed behind an unfinished menu preconnect")
        await Task.yield()
        try LocalChecks.expect(pool.empty, "An obsolete preconnect returned during a reading")
        print("PASS explicit reads cancel unfinished menu preparation")
        let expiring = RealtimeSpeech(key: "fixture", configuration: config)
        try LocalChecks.expect(pool.keep(expiring, version: pool.version, idleFor: .milliseconds(10)),
                               "Could not retain short-lived preparation")
        for _ in 0..<100 where !pool.empty {
            try await Task.sleep(for: .milliseconds(10))
        }
        try LocalChecks.expect(pool.empty, "Unused preparation outlived its deadline")
        let timing = RealtimeTiming()
        timing.mark(.request, at: 10)
        timing.mark(.packet, at: 11)
        timing.mark(.packet, at: 12)
        try LocalChecks.expect(timing.elapsed(.request, .packet) == 1 && timing.elapsed(.packet, .render) == nil, "Missing or overwritten first event")
        let quiet = Data(repeating: 0, count: 4800)
        timing.consume(quiet.prefix(1))
        timing.consume(Data(quiet.dropFirst()))
        try LocalChecks.expect(timing.onset == nil, "Silence counted as speech")
        timing.consume(Data(repeating: 12, count: 1920))
        try LocalChecks.expect(timing.onset == 0.1, "Incorrect split-frame onset")
        var response = SegmentResponse(token: "new")
        _ = try response.consume(["type":"response.created", "response":["metadata":["segment":"new"], "id":"current"]])
        for id in ["previous", "current"] {
            let result = try response.consume(["type":"response.output_audio.delta", "response_id":id, "delta":"AAE="])
            switch result {
            case .ignore where id == "previous", .audio where id == "current": break
            default: throw ReadError("Wrong segment received audio.")
            }
        }
        let done: [String:Any] = ["type":"response.done", "response":["id":"current", "status":"completed"]]
        guard case .completed = try response.consume(done), case .ignore = try response.consume(done) else {
            throw ReadError("Duplicate completion.")
        }
    }
}

extension RealtimeChecks {
    static func compare() async throws {
        guard let key = try ProjectKey.read(), !key.isEmpty else { throw SpeechConfigurationError.missingKey }
        let config = SpeechConfiguration(model: SpeechConfiguration.defaultModel, voice: "marin")
        let sample = "今天早上，蓝色的邮车经过安静的河岸。我们停在木桥旁边，看见一只白鹭从水面飞过。"
        var rejected = Set<Character>()
        for (round, order) in ["ABCD","DCBA","BCDA","ADCB","CADB"].enumerated() {
            for group in order where !rejected.contains(group) {
                let client = RealtimeSpeech(key: key, configuration: config)
                defer { client.close() }
                client.minimal = group == "B"
                client.directVoice = group == "C" ? config.voice : nil
                let timing = RealtimeTiming()
                do {
                    if group == "D" {
                        try await client.start(voice: config.voice)
                        try await client.speak("绿色的邮车到了。") { _ in }
                    }
                    client.timing = timing
                    timing.mark(.trigger)
                    if group != "D" { try await client.start(voice: config.voice) }
                    var count = 0
                    try await client.speak(sample) { count += $0.count }
                    guard let onset = timing.onset else { throw RetryableSpeechError.incompleteResponse }
                    let events = RealtimeTiming.Point.allCases.compactMap { point in
                        timing.elapsed(.trigger, point).map { "\(point.rawValue)=\(Int($0 * 1000))" }
                    }
                    print("round=\(round+1) group=\(group) bytes=\(count) onsetMs=\(Int(onset*1000))", events.joined(separator: " "))
                } catch {
                    print("FAILED round=\(round+1) group=\(group) error=\(error.localizedDescription)")
                    guard (group == "B" || group == "C"), error is ReadError else { throw error }
                    rejected.insert(group)
                }
            }
        }
    }
}

extension RealtimeChecks {
    static func playback() async throws {
        guard let key = try ProjectKey.read() else { throw SpeechConfigurationError.missingKey }
        let config = SpeechConfiguration(model: SpeechConfiguration.defaultModel, voice: "marin")
        let pool = IdleRealtime()
        defer { pool.discard() }
        let player = SpeechPlayer()
        let texts = ["今天早上，蓝色的邮车经过安静的河岸。我们停在木桥旁边，看见一只白鹭从水面飞过。",
                     "今天早上，绿色的邮车经过清静的河岸。我们停在石桥旁边，看见一只白鹭从水面飞起。"]
        for n in 0..<5 {
            for trial in 0...1 {
                let timing = RealtimeTiming()
                timing.mark(.trigger)
                let reused = pool.take(config, key: key)
                let client = reused ?? RealtimeSpeech(key: key, configuration: config)
                var saved = false
                defer { if !saved { client.close() }; player.stop() }
                try LocalChecks.expect((reused != nil) == (trial == 1), "Unexpected connection state")
                client.timing = timing
                player.cloudTiming = timing
                if reused == nil { try await client.start(voice: config.voice) }
                let prepare = (n + trial).isMultiple(of: 2)
                if prepare { player.prepareStreamingOutput() }
                try await client.speak(texts[(n/2 + trial) % 2]) { bytes in
                    try player.append(bytes)
                    _ = player.elapsed
                }
                try player.seal()
                let deadline = ContinuousClock.now.advanced(by: .seconds(20))
                while !player.atEnd && ContinuousClock.now < deadline {
                    _ = player.elapsed
                    try await Task.sleep(for: .milliseconds(10))
                }
                guard player.atEnd, let render = timing.elapsed(.trigger, .render),
                      let onset = timing.onset else { throw RetryableSpeechError.incompleteResponse }
                func ms(_ a: RealtimeTiming.Point, _ b: RealtimeTiming.Point) -> Int {
                    Int((timing.elapsed(a, b) ?? -1) * 1000)
                }
                print("pair=\(n+1) reused=\(trial) prepare=\(prepare) packet=\(ms(.trigger,.packet)) buffered=\(ms(.packet,.buffered)) engine=\(ms(.engine,.running)) renderGap=\(ms(.packet,.render)) voice=\(Int((render+onset)*1000))")
                if trial == 0 { saved = pool.keep(client, version: pool.version) }
            }
        }
    }
}
