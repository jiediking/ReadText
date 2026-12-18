import AVFoundation
import Combine
import Foundation

@MainActor
final class SpeechPlayer {
    struct OutputFailure: AppLocalizedError {
        var message: LocalizedStringResource { "Could not resume playback. Check your system audio output." }
    }

    nonisolated static let sampleRate = 24_000.0
    private static let bufferBytes = 4_800
    private static let queueLimit = 12

    private let engine: AVAudioEngine
    private let node = AVAudioPlayerNode()
    private let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate,
                                       channels: 1, interleaved: false)!
    private var outputObservation: AnyCancellable?
    private var generation = UUID()
    private var outputRetry: Task<Void, Never>?
    private var retriedOutput = false
    var cloudTiming: RealtimeTiming?
    private var queued = 0
    private var setupError: Error?
    private var file: FileHandle?
    private var receivedBytes = 0
    private var nextByte = 0
    private var positionBase: TimeInterval = 0
    private var lastKnownPosition: TimeInterval = 0
    private var holdingInitialPlayback = false
    private(set) var recording: Recording?
    private(set) var paused = false
    private(set) var sealed = false
    private(set) var atEnd = false
    var onDrained: (() -> Void)?
    var onError: ((Error) -> Void)?

    #if READTEXT_CHECKS
    static var useOfflineRendering = false
    var beforeOutputStart: (() throws -> Void)?
    func simulateOutputChange() {
        engine.stop()
        NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: engine)
    }
    #endif

    init(engine: AVAudioEngine = AVAudioEngine()) {
        self.engine = engine
        #if READTEXT_CHECKS
        // Set the render mode before the mixer can open a hardware device.
        if Self.useOfflineRendering {
            do { try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 2_400) }
            catch { setupError = error; return }
        }
        #endif
        engine.attach(node)
        do { try engine.connectNode(node, to: engine.mainMixerNode, format: format) }
        catch { setupError = error }
        #if READTEXT_CHECKS || READTEXT_CANDIDATE
        if ProcessInfo.processInfo.environment["READTEXT_SILENT_QA"] == "1" {
            engine.mainMixerNode.outputVolume = 0
        }
        #endif
        outputObservation = NotificationCenter.default
            .publisher(for: .AVAudioEngineConfigurationChange, object: engine)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.restoreAfterOutputChange() }
    }

    var availableDuration: TimeInterval { Double(receivedBytes / 2) / Self.sampleRate }
    var hasAudio: Bool { receivedBytes >= 2 }
    var waitingForAudio: Bool { !sealed && queued == 0 }
    private var scheduledDuration: TimeInterval { Double(nextByte / 2) / Self.sampleRate }

    var elapsed: TimeInterval {
        if atEnd { return availableDuration }
        if queued > 0, let renderedPosition {
            if renderedPosition > lastKnownPosition { retriedOutput = false }
            lastKnownPosition = min(scheduledDuration, max(lastKnownPosition, renderedPosition))
            cloudTiming?.rendered(at: lastKnownPosition)
        }
        return lastKnownPosition
    }

    private var renderedPosition: TimeInterval? {
        #if READTEXT_CHECKS
        // Before the first offline render the node can expose an invalid timestamp.
        if engine.isInManualRenderingMode && engine.manualRenderingSampleTime == 0 { return nil }
        #endif
        // The node can have no player time while paused or just after resuming.
        guard !paused, let time = node.lastRenderTime, let player = node.playerTime(forNodeTime: time) else { return nil }
        return positionBase + max(0, Double(player.sampleTime) / player.sampleRate)
    }

    func append(_ data: Data) throws {
        guard !data.isEmpty else { return }
        if file == nil {
            let cache = try Recording()
            file = try FileHandle(forUpdating: cache.url)
            recording = cache
        }
        guard let file else { throw ReadError("Could not create the audio cache.") }
        try recording?.checkSpace(for: data.count)
        try file.seek(toOffset: UInt64(receivedBytes))
        try file.write(contentsOf: data)
        receivedBytes += data.count
        try fillQueue()
    }

    func prepareStreamingOutput() {
        // Start only the output engine. The node and its playhead still wait
        // for real PCM. beginPlayback retries if the device is changing.
        guard setupError == nil, !engine.isRunning, !hasAudio else { return }
        cloudTiming?.mark(.engine)
        try? engine.start()
        if engine.isRunning { cloudTiming?.mark(.running) }
    }

    func holdInitialPlayback() {
        holdingInitialPlayback = true
    }

    func releaseInitialPlayback() throws {
        holdingInitialPlayback = false
        try fillQueue()
    }

    func seal() throws {
        guard receivedBytes.isMultiple(of: 2) else { throw ReadError("The audio cache is incomplete.") }
        sealed = true
        try releaseInitialPlayback()
    }

    func seek(to seconds: TimeInterval) throws {
        guard hasAudio, seconds.isFinite else { return }
        cloudTiming = nil
        let lastSample = receivedBytes / 2
        let sample = Int(min(availableDuration, max(0, seconds)) * Self.sampleRate)
        let wasAtEnd = atEnd
        clearQueue()
        paused = paused || wasAtEnd
        nextByte = min(sample, lastSample) * 2
        positionBase = Double(nextByte / 2) / Self.sampleRate
        lastKnownPosition = positionBase
        atEnd = false
        try fillQueue()
    }

    func togglePause() throws {
        cancelOutputRetry()
        cloudTiming = nil
        if atEnd {
            paused = true
            try seek(to: 0)
        }
        if paused {
            paused = false
            do { try beginPlayback() }
            catch {
                paused = true
                throw error
            }
        } else {
            lastKnownPosition = elapsed
            paused = true
            node.pause()
        }
    }

    func stop(keepingCompleteAudio: Bool = false) {
        retriedOutput = false
        cloudTiming = nil
        clearQueue()
        engine.stop()
        nextByte = 0
        positionBase = 0
        lastKnownPosition = 0
        holdingInitialPlayback = false
        paused = false
        atEnd = false

        if keepingCompleteAudio && sealed { return }
        try? file?.close()
        file = nil
        recording = nil
        receivedBytes = 0
        sealed = false
    }

    private func restoreAfterOutputChange() {
        guard queued > 0, !engine.isRunning, outputRetry == nil else { return }
        // The old output stopped with scheduled audio pending. Rebuild it from the last render position.
        do { try seek(to: lastKnownPosition) }
        catch is OutputFailure where sealed && !paused && !retriedOutput {
            // Some devices send several configuration notifications before they accept audio.
            retriedOutput = true
            let token = generation
            outputRetry = Task { [weak self] in
                do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
                guard let self, self.generation == token, !Task.isCancelled else { return }
                self.outputRetry = nil
                do { try self.beginPlayback() }
                catch { self.onError?(error) }
            }
        }
        catch { onError?(error) }
    }

    func pauseAfterOutputFailure() {
        cancelOutputRetry()
        paused = true
        if node.isPlaying { node.pause() }
    }

    private func cancelOutputRetry() {
        outputRetry?.cancel()
        outputRetry = nil
    }

    private func clearQueue() {
        cancelOutputRetry()
        generation = UUID()
        node.stop()
        queued = 0
    }

    private func fillQueue() throws {
        guard !holdingInitialPlayback else { return }
        // If rendering has reached the end, let the playback callbacks drain before refilling.
        if queued > 0, let renderedPosition, renderedPosition >= scheduledDuration { return }

        while let file, queued < Self.queueLimit {
            let remaining = receivedBytes - nextByte
            let fullSamples = remaining - remaining % 2
            guard fullSamples >= Self.bufferBytes || (sealed && fullSamples > 0) else { break }
            cloudTiming?.mark(.buffered)
            let count = min(fullSamples, Self.bufferBytes)
            try file.seek(toOffset: UInt64(nextByte))
            guard let bytes = try file.read(upToCount: count), bytes.count == count else {
                throw ReadError("Could not read the audio cache.")
            }
            try schedule(bytes)
            cloudTiming?.mark(.queued)
            nextByte += count
        }

        if sealed, queued == 0, !atEnd {
            atEnd = true
            node.stop()
            engine.stop()
            onDrained?()
        } else {
            try beginPlayback()
        }
    }

    private func schedule(_ bytes: Data) throws {
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(bytes.count / 2)),
              let samples = buffer.floatChannelData?[0] else {
            throw ReadError("Could not buffer this audio segment.")
        }
        buffer.frameLength = buffer.frameCapacity
        bytes.withUnsafeBytes { raw in
            for index in 0..<Int(buffer.frameLength) {
                let value = raw.loadUnaligned(fromByteOffset: index * 2, as: UInt16.self)
                samples[index] = Float(Int16(bitPattern: UInt16(littleEndian: value))) / 32_768
            }
        }
        let token = generation
        queued += 1
        node.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            Task { @MainActor in
                // Stopping the engine can release buffers that never reached the output.
                guard let self, self.generation == token, self.engine.isRunning else { return }
                _ = self.elapsed
                self.queued -= 1
                if self.queued == 0, !self.sealed || self.nextByte < self.receivedBytes {
                    #if READTEXT_CANDIDATE
                    wordHighlightLog.debug("audio queue drained before end at=\(self.scheduledDuration, privacy: .public)")
                    #endif
                    self.cloudTiming = nil
                    // A player node's clock keeps running through silence. Rebase it at the last played sample.
                    self.node.stop()
                    self.positionBase = self.scheduledDuration
                    self.lastKnownPosition = self.positionBase
                }
                do { try self.fillQueue() }
                catch { self.onError?(error) }
            }
        }
    }

    private func beginPlayback() throws {
        guard !paused, queued > 0, !node.isPlaying else { return }
        do {
            if let setupError { throw setupError }
            #if READTEXT_CHECKS
            try beforeOutputStart?()
            #endif
            if !engine.isRunning {
                cloudTiming?.mark(.engine)
                try engine.start()
                cloudTiming?.mark(.running)
            }
            try node.playAudio()
        } catch {
            throw OutputFailure()
        }
    }
}

enum MP3ExportError: AppLocalizedError {
    case encoderUnavailable, destinationUnavailable, fileAlreadyExists, encodingFailed, savedFileMissing

    var message: LocalizedStringResource {
        switch self {
        case .encoderUnavailable: "FFmpeg was not found. Install it before saving."
        case .destinationUnavailable: "Could not write to the save location. Choose another folder."
        case .fileAlreadyExists: "A file with that name already exists. Save it with a different name."
        case .encodingFailed: "Could not encode the MP3. Check that FFmpeg supports MP3 encoding."
        case .savedFileMissing: "The file could not be found in its original location."
        }
    }
}

final class Recording: @unchecked Sendable {
    private static let pcmFormat = ["-f", "s16le", "-ar", "24000", "-ac", "1"]
    private static let mp3Codec = ["-codec:a", "libmp3lame", "-q:a", "3"]

    let url: URL
    private let directory: URL

    private let lock: Int32
    private var spaceBudget = 0
    static let reserve: Int64 = 64 * 1024 * 1024
    static let root = FileManager.default.temporaryDirectory.appendingPathComponent("ReadText-Recordings", isDirectory: true)

    static func canWrite(_ bytes: Int, available: Int64) -> Bool {
        bytes >= 0 && available >= reserve && bytes <= available - reserve
    }

    func checkSpace(for count: Int) throws {
        // Recheck at most every MiB, retaining 64 MiB for the rest of the system.
        if count > spaceBudget {
            let available = try directory.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity ?? 0
            guard Self.canWrite(count, available: Int64(available)) else {
                throw ReadError("Not enough disk space for the recording. Free some space and retry.")
            }
            spaceBudget = max(count, min(1_048_576, available - Int(Self.reserve)))
        }
        spaceBudget -= count
    }

    init(root: URL = Recording.root) throws {
        let files = FileManager.default
        try files.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard Self.privateFolder(root) else { throw ReadError("Could not create the audio cache.") }
        directory = root.appendingPathComponent("ReadText-\(UUID())", isDirectory: true)
        url = directory.appendingPathComponent("speech.pcm")
        try files.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let descriptor = open(directory.appendingPathComponent(".inuse").path,
                              O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW | O_EXLOCK | O_NONBLOCK, 0o600)
        do {
            guard descriptor >= 0 else { throw ReadError("Could not create the audio cache.") }
            try Data().write(to: url, options: .withoutOverwriting)
            lock = descriptor
        } catch {
            if descriptor >= 0 { close(descriptor) }
            try? files.removeItem(at: directory)
            throw error
        }
    }

    deinit {
        try? FileManager.default.removeItem(at: directory)
        close(lock)
    }

    private static func privateFolder(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0 && info.st_uid == getuid()
            && info.st_mode & S_IFMT == S_IFDIR && info.st_mode & 0o077 == 0
    }

    // A live recording holds the marker lock throughout playback and export.
    // On the next launch, reclaim only abandoned recordings with the exact private layout.
    static func reclaim(in root: URL = root) {
        let files = FileManager.default
        guard privateFolder(root), let folders = try? files.contentsOfDirectory(at: root,
            includingPropertiesForKeys: nil) else { return }
        for folder in folders {
            let name = folder.lastPathComponent
            guard name.hasPrefix("ReadText-"), UUID(uuidString: String(name.dropFirst(9))) != nil,
                  privateFolder(folder),
                  let contents = try? files.contentsOfDirectory(atPath: folder.path),
                  Set(contents) == [".inuse", "speech.pcm"] else { continue }
            let descriptor = open(folder.appendingPathComponent(".inuse").path,
                                  O_RDWR | O_NOFOLLOW | O_CLOEXEC | O_EXLOCK | O_NONBLOCK)
            guard descriptor >= 0 else { continue }
            defer { close(descriptor) }
            var marker = stat()
            var audio = stat()
            let pcm = folder.appendingPathComponent("speech.pcm")
            guard fstat(descriptor, &marker) == 0, marker.st_mode & S_IFMT == S_IFREG, marker.st_uid == getuid(),
                  lstat(pcm.path, &audio) == 0, audio.st_mode & S_IFMT == S_IFREG, audio.st_uid == getuid() else { continue }
            if unlink(pcm.path) == 0 {
                _ = unlink(folder.appendingPathComponent(".inuse").path)
                _ = rmdir(folder.path)
            }
        }
    }

    static func suggestedMP3Name(prefix: String) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .autoupdatingCurrent
        formatter.dateFormat = "yyyy-MM-dd HHmmss"
        return "\(prefix) \(formatter.string(from: Date()))-\(UUID().uuidString.prefix(4)).mp3"
    }

    static func mp3Encoder() -> URL? {
        let paths = ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg"]
        return paths.first { FileManager.default.isExecutableFile(atPath: $0) }
            .map { URL(fileURLWithPath: $0) }
    }

    static func probeMP3Encoder(_ encoder: URL?) -> MP3ExportError? {
        guard let encoder, FileManager.default.isExecutableFile(atPath: encoder.path) else {
            return .encoderUnavailable
        }
        let finished = DispatchSemaphore(value: 0)
        let process = Process()
        process.executableURL = encoder
        process.environment = LocalRuntime.childEnvironment
        process.arguments = ["-nostdin", "-v", "error"] + pcmFormat +
            ["-i", "/dev/zero", "-t", "0.05"] + mp3Codec + ["-f", "mp3", "pipe:1"]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.terminationHandler = { _ in finished.signal() }
        do { try process.run() }
        catch { return .encodingFailed }
        guard finished.wait(timeout: .now() + .seconds(3)) == .success else {
            if process.isRunning { process.terminate() }
            return .encodingFailed
        }
        return process.terminationStatus == 0 ? nil : .encodingFailed
    }

    func export(to destination: URL, replacingExisting: Bool = false,
                encoder: URL? = Recording.mp3Encoder()) throws -> URL {
        let files = FileManager.default
        guard let encoder, files.isExecutableFile(atPath: encoder.path) else {
            throw MP3ExportError.encoderUnavailable
        }
        guard destination.isFileURL, destination.pathExtension.lowercased() == "mp3" else {
            throw MP3ExportError.destinationUnavailable
        }
        if !replacingExisting && files.fileExists(atPath: destination.path) {
            throw MP3ExportError.fileAlreadyExists
        }
        let inputAttributes = try? files.attributesOfItem(atPath: url.path)
        guard let inputSize = (inputAttributes?[.size] as? NSNumber)?.int64Value,
              inputSize > 0, inputSize.isMultiple(of: 2) else { throw MP3ExportError.encodingFailed }

        let stagingDirectory = destination.deletingLastPathComponent()
            .appendingPathComponent(".readtext-\(UUID())", isDirectory: true)
        do {
            try files.createDirectory(at: stagingDirectory, withIntermediateDirectories: false,
                                      attributes: [.posixPermissions: 0o700])
        } catch { throw MP3ExportError.destinationUnavailable }
        defer { try? files.removeItem(at: stagingDirectory) }
        let staging = stagingDirectory.appendingPathComponent("audio.mp3")
        let process = Process()
        process.executableURL = encoder
        process.environment = LocalRuntime.childEnvironment
        process.arguments = ["-nostdin", "-v", "error"] + Self.pcmFormat +
            ["-i", url.path] + Self.mp3Codec + [staging.path]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do { try process.run() }
        catch { throw MP3ExportError.encodingFailed }
        process.waitUntilExit()
        let outputAttributes = try? files.attributesOfItem(atPath: staging.path)
        guard process.terminationStatus == 0,
              (outputAttributes?[.size] as? NSNumber)?.int64Value ?? 0 > 0 else {
            throw MP3ExportError.encodingFailed
        }

        do {
            if replacingExisting && files.fileExists(atPath: destination.path) {
                guard try destination.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
                    throw MP3ExportError.destinationUnavailable
                }
                _ = try files.replaceItemAt(destination, withItemAt: staging)
            } else {
                try files.moveItem(at: staging, to: destination)
            }
        } catch let error as CocoaError where error.code == .fileWriteFileExists {
            throw MP3ExportError.fileAlreadyExists
        } catch {
            throw MP3ExportError.destinationUnavailable
        }
        return destination
    }
}
