import Foundation

@MainActor
final class VoiceboxModelService {
    enum DownloadResult { case completed, cancelled }
    enum Acceleration: String, Decodable {
        case warming, ready, unavailable
        case modelMissing = "model_missing"
    }

    private struct StreamingState: Decodable {
        let model: String
        let state: Acceleration
    }

    struct Entry {
        let model: LocalSpeechModel
        let repoID: String?
        let downloaded: Bool
        let downloading: Bool
    }

    private struct ModelStatus: Decodable {
        let modelName: String
        let displayName: String
        let hfRepoId: String?
        let engine: String?
        let downloaded: Bool
        let downloading: Bool
        let available: Bool
        let sizeMb: Double?
    }

    private struct Models: Decodable {
        let models: [ModelStatus]
    }

    private struct Voice: Decodable {
        let id: String
        let name: String
        let language: String?
        let engine: String
        let kind: String
        let source: String
    }

    private struct Voices: Decodable {
        let data: [Voice]
    }

    private struct Readiness: Decodable {
        struct Capability: Decodable {
            let id: String
            let state: String
            let modelName: String?
            let sizeMb: Double?
            let reason: String?
        }
        let capabilities: [Capability]
    }

    private struct Event: Decodable {
        let modelName: String
        let current: Int64
        let total: Int64
        let status: String
        let filename: String?
        let error: String?
        let cancellable: Bool?
    }

    private struct Cancellation: Decodable {
        let stopped: Bool
    }

    private let port: Int
    private let session: URLSession

    init(port: Int, configuration: URLSessionConfiguration? = nil) {
        self.port = port
        session = LocalTrust.session(.voicebox, management: true, configuration: configuration, timeout: 12, total: 3600)
    }

    deinit { session.invalidateAndCancel() }

    func catalog() async throws -> [Entry] {
        async let statuses = read(Models.self, path: "/models/status")
        async let voices = read(Voices.self, path: "/v1/audio/voices")
        let (models, availableVoices) = try await (statuses.models, voices.data)
        guard models.count <= 1024, availableVoices.count <= 4096 else { throw LocalSpeechError.invalidResponse }
        let presets = Dictionary(grouping: availableVoices.filter {
            $0.kind == "preset" && $0.source == "engine" && $0.id.utf8.count <= 256
        }, by: \.engine)
        return models.compactMap { status in
            guard status.available, status.modelName.range(of: #"^[A-Za-z0-9_-][A-Za-z0-9_.-]*$"#,
                                                             options: .regularExpression) != nil,
                  let engine = status.engine, let voices = presets[engine], !voices.isEmpty, voices.count <= 1024 else { return nil }
            // Kokoro opens in a Chinese preset, like the MLX Audio preview.
            let first = ["kokoro:zf_xiaobei", "kokoro:af_heart", "qwen_custom_voice:Vivian", "qwen_custom_voice:Ryan"]
            let preferred = first.compactMap { id in voices.first { $0.id == id } }
            let ordered = preferred + voices.filter { !first.contains($0.id) }
            let model = LocalSpeechModel(
                id: status.modelName, kind: engine, bytes: Self.bytes(status.sizeMb, multiplier: 1_048_576) ?? 0,
                voices: ordered.map { LocalSpeechVoice(id: $0.id, language: $0.language, serviceName: $0.name) },
                serviceName: status.displayName
            )
            return Entry(model: model, repoID: status.hfRepoId, downloaded: status.downloaded,
                         downloading: status.downloading)
        }
    }

    func acceleration() async -> Acceleration? {
        guard let status = try? await read(StreamingState.self, path: "/readtext/stream"),
              status.model == LocalSpeechModel.voiceboxQwen.id else { return nil }
        return status.state
    }

    struct SharedQwen: Decodable {
        let repaired: Bool
        let missingBytes: Int64?
        var cacheReady: Bool?
        var busy: Bool?
    }

    func checkSharedQwen(resume: Bool = false) async throws -> SharedQwen? {
        let request = try request("/readtext/shared-qwen", method: "POST",
                                  query: resume ? [URLQueryItem(name: "resume", value: "true")] : [])
        let (data, response) = try await LocalInput.reply(request, from: session)
        // Running services started by an older app have no local verification route.
        if let http = response as? HTTPURLResponse {
            if [403, 404].contains(http.statusCode) { return nil }
            // A concurrent writer can win the race after catalog discovery.
            // Keep other voices usable and withhold a stale download estimate.
            if http.statusCode == 409 { return SharedQwen(repaired: false, missingBytes: nil, busy: true) }
        }
        try validate(response)
        let result = try Self.decoder().decode(SharedQwen.self, from: data)
        if let bytes = result.missingBytes, bytes < 0 { throw LocalSpeechError.invalidResponse }
        return result
    }

    func estimatedBytes(for id: String) async throws -> Int64? {
        Self.bytes(try await readiness(id).sizeMb, multiplier: 1_000_000)
    }

    func cacheDirectory() async throws -> URL {
        struct Cache: Decodable { let path: String }
        let path = try await read(Cache.self, path: "/models/cache-dir").path
        guard path.hasPrefix("/") else { throw ReadError("Voicebox could not identify its model folder.") }
        return URL(fileURLWithPath: path, isDirectory: true).resolvingSymlinksInPath().standardizedFileURL
    }

    func unload(_ id: String, repository: String) async throws {
        struct Unloaded: Decodable { let repository: String }
        let request = try request("/readtext/loaded-models/\(id)", method: "DELETE",
                                  query: [URLQueryItem(name: "repository", value: repository)])
        let (data, response) = try await LocalInput.reply(request, from: session)
        if let http = response as? HTTPURLResponse, [403, 404].contains(http.statusCode) {
            throw ReadError("Restart Voicebox with this version of Read Text before removing model files.")
        }
        if (response as? HTTPURLResponse)?.statusCode == 409 {
            throw ReadError("The local service is busy or shared. Wait for reading or downloads to finish, then restart the service if needed.")
        }
        try validate(response)
        guard try JSONDecoder().decode(Unloaded.self, from: data).repository == repository else {
            throw LocalSpeechError.invalidResponse
        }
    }

    func cancelDownload(_ id: String) async throws -> Bool {
        let data = try await postModel(id, path: "/models/download/cancel")
        return try Self.decoder().decode(Cancellation.self, from: data).stopped
    }

    private func downloadFailure(_ detail: String?) -> ReadError {
        LocalModelLibrary.transferError(detail, fallback: "Voicebox could not download the model. \(detail ?? "")")
    }

    func download(_ id: String, onProgress: (LocalModelLibrary.DownloadProgress) -> Void) async throws -> DownloadResult {
        let initial = try await readiness(id)
        if initial.state == "ready" { return .completed }

        let (stream, response) = try await session.bytes(for: request("/models/progress/\(id)"), delegate: session.delegate as? LocalTrust)
        try validate(response)
        // Subscribe before starting the task so a quick completion is still observed.
        if initial.state != "downloading" && initial.state != "loading" {
            _ = try await postModel(id, path: "/models/download")
        }

        var lastCheck = ContinuousClock.now
        var lines = LocalInput.Line(limit: 64 * 1024)
        defer { stream.task.cancel() }
        for try await byte in stream {
            guard let line = try lines.append(byte) else { continue }
            if line.hasPrefix("data:"),
               let event = try? Self.decoder().decode(Event.self, from: Data(line.dropFirst(5).utf8)),
               event.modelName == id {
                if event.status == "cancelled" { return .cancelled }
                if event.status == "error" {
                    throw downloadFailure(event.error)
                }
                let verifying = event.status == "complete" || event.status == "extracting"
                let unfinishedTotal = event.filename?.localizedCaseInsensitiveContains("incomplete total") == true
                onProgress(.init(stage: verifying ? .verifying : .transferring,
                                 receivedBytes: max(0, event.current), totalBytes: unfinishedTotal ? 0 : max(0, event.total),
                                 cancellable: event.cancellable))
                if event.status == "complete" { break }
            }
            // The server sends heartbeats and can omit an already finished task's final event.
            if lastCheck.duration(to: .now) >= .seconds(3) {
                let status = try await readiness(id)
                if status.state == "ready" { return .completed }
                if status.state == "error" { throw downloadFailure(status.reason) }
                lastCheck = .now
            }
        }
        try Task.checkCancellation()
        let deadline = ContinuousClock.now + .seconds(15)
        repeat {
            let status = try await readiness(id)
            if status.state == "ready" { return .completed }
            if status.state == "error" { throw downloadFailure(status.reason) }
            try await Task.sleep(for: .milliseconds(400))
        } while ContinuousClock.now < deadline
        throw ReadError("Voicebox has not confirmed that the model is ready. Reopen Manage Models to check again.")
    }

    private func postModel(_ id: String, path: String) async throws -> Data {
        var post = try request(path, method: "POST")
        post.setValue("application/json", forHTTPHeaderField: "Content-Type")
        post.httpBody = try JSONEncoder().encode(["model_name": id])
        let (data, response) = try await LocalInput.reply(post, from: session)
        try validate(response)
        return data
    }

    private func readiness(_ modelID: String) async throws -> Readiness.Capability {
        let report = try await read(Readiness.self, path: "/system/readiness",
                                    query: [URLQueryItem(name: "speech_model", value: modelID)])
        guard let speech = report.capabilities.first(where: { $0.id == "speech" && $0.modelName == modelID }) else {
            throw ReadError("Voicebox could not check the model.")
        }
        return speech
    }

    private func read<T: Decodable>(_ type: T.Type, path: String, query: [URLQueryItem] = []) async throws -> T {
        let (data, response) = try await LocalInput.reply(request(path, query: query), from: session)
        try validate(response)
        return try Self.decoder().decode(type, from: data)
    }

    private func request(_ path: String, method: String = "GET", query: [URLQueryItem] = []) throws -> URLRequest {
        var components = URLComponents()
        components.scheme = "https"
        components.host = "127.0.0.1"
        components.port = port
        components.path = path
        components.queryItems = query.isEmpty ? nil : query
        guard (1...65_535).contains(port), let url = components.url else {
            throw LocalSpeechError.unavailable("Voicebox", port)
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        return request
    }

    private func validate(_ response: URLResponse) throws {
        guard let http = response as? HTTPURLResponse else { throw LocalSpeechError.unavailable("Voicebox", port) }
        if http.statusCode == 401 { throw URLError(.userAuthenticationRequired) }
        guard (200..<300).contains(http.statusCode) else {
            throw ReadError("Voicebox returned HTTP \(http.statusCode).")
        }
    }

    private static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return decoder
    }

    private static func bytes(_ size: Double?, multiplier: Double) -> Int64? {
        guard let size, size.isFinite, size > 0, size < Double(Int64.max) / multiplier else { return nil }
        return Int64((size * multiplier).rounded())
    }
}
