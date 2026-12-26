import AppKit
import Combine
import OSLog
import SwiftUI
import UniformTypeIdentifiers

enum SettingsDestination: Hashable {
    case apiKey, model, readingSource

    var actionTitle: LocalizedStringResource {
        switch self {
        case .apiKey: "Change Key"
        case .model: "Open Model Settings"
        case .readingSource: "Open Reading Settings"
        }
    }
}

@MainActor
final class Reader: ObservableObject {
    enum SetupStep: Int, CaseIterable {
        case connection = 1, permission, sample
    }

    enum PreviewKind {
        case setup, voice, model
    }

    enum PreviewState {
        case generating, playing, finished, stopped, failed(Notice)
    }

    enum Phase: Equatable {
        case idle, connecting, generating, playing, finished, stopped, interrupted

        var isActive: Bool {
            switch self {
            case .connecting, .generating, .playing: true
            case .idle, .finished, .stopped, .interrupted: false
            }
        }

        var title: LocalizedStringResource {
            switch self {
            case .idle: "Select text in another app to start reading."
            case .connecting: "Connecting to OpenAI…"
            case .generating: "Generating the first audio segment…"
            case .playing: "Reading aloud"
            case .finished: "Reading complete"
            case .stopped: "Stopped"
            case .interrupted: "Reading interrupted"
            }
        }
    }

    struct ReadingRequest {
        let text: String
        let sourceName: String?
        let origin: WordHighlightOrigin?

        init(text: String, sourceName: String?, origin: WordHighlightOrigin? = nil) {
            self.text = text
            self.sourceName = sourceName
            self.origin = origin
        }
    }

    private enum SpeechRoute {
        case openAI(String, SpeechConfiguration)
        case local(LocalSpeechProvider, Int, LocalSpeechModel, LocalSpeechVoice)

        var voice: String {
            switch self {
            case let .openAI(_, configuration): configuration.voice
            case let .local(_, _, _, voice): voice.id
            }
        }

        var voiceboxModel: LocalSpeechModel? {
            if case let .local(.voicebox, _, model, _) = self { return model }
            return nil
        }

        var streamsWithMLXAudio: Bool {
            if case let .local(.mlxAudio, _, model, _) = self { return model.streamsWithMLXAudio }
            return false
        }
    }

    enum ExportResult {
        case saved(URL)
        case failed(MP3ExportError)
    }

    struct Notice {
        let message: LocalizedStringResource
        let destination: SettingsDestination?
        private(set) var outputFailed = false

        init(_ message: LocalizedStringResource) {
            self.message = message
            destination = nil
        }

        init(_ error: Error) {
            outputFailed = error is SpeechPlayer.OutputFailure
            message = .init(describing: error)
            if let local = error as? LocalSpeechError, case .invalidAudio = local {
                destination = nil
                return
            }
            if error is LocalSpeechError {
                destination = .readingSource
                return
            }
            switch error as? SpeechConfigurationError {
            case .missingKey, .invalidKey: destination = .apiKey
            case .modelUnavailable: destination = .model
            case nil: destination = nil
            }
        }
    }

    private static let setupPreference = "completedSetup"
    private static let sourcePreference = "speechSource"
    static let appDisplayName = Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "Read Text"

    @Published private(set) var phase = Phase.idle {
        didSet { wordHighlight?.setVisibleDuringPlayback(phase == .playing) }
    }
    @Published private(set) var notice: Notice?
    @Published private(set) var hasSelectionPermission = false
    @Published private(set) var requestedSelectionAccess = false
    @Published private(set) var permissionError: LocalizedStringResource?
    @Published private(set) var excerpt = ""
    @Published private(set) var sourceName: String?
    @Published private(set) var paused = false
    @Published private(set) var capturing = false
    @Published private var recording: Recording?
    @Published private var exportingRecording: Recording?
    @Published private(set) var exportResult: ExportResult?
    @Published var hasKey = false
    @Published var shortcutLabels: [GlobalShortcuts.Action: String] = [:]
    @Published private var setupCompleted = false
    @Published private(set) var needsSpeechSourceChoice = false
    @Published private var retryRequest: ReadingRequest?
    // Keep the original selection only while this generation can still fail.
    private var generatingRequest: ReadingRequest?
    @Published private(set) var previewStates: [PreviewKind: PreviewState] = [:]

    var setupStep: SetupStep? {
        if needsSpeechSourceChoice { return nil }
        if speechSource == .openAI && !hasKey { return .connection }
        if !hasSelectionPermission { return .permission }
        if speechSource == .local { return nil }
        return setupCompleted ? nil : .sample
    }

    var hasSpeechSource: Bool { !needsSpeechSourceChoice && (speechSource == .local || hasKey) }
    var canRetryReading: Bool { hasSpeechSource && retryRequest != nil }
    var phaseTitle: LocalizedStringResource {
        if speechSource == .local {
            if phase == .connecting { return "Connecting to \(localProvider.label)…" }
            if phase == .generating { return "Preparing the model and first audio…" }
        }
        return phase.title
    }
    var busy: Bool { phase.isActive }
    var pollsPlaybackProgress: Bool { busy && !player.atEnd && (!player.paused || !player.sealed) }
    var canSave: Bool { recording != nil }
    var canReplay: Bool { canSave && player.hasAudio }
    var exporting: Bool { exportingRecording != nil }
    var exportingCurrentRecording: Bool {
        guard let recording else { return false }
        return exportingRecording === recording
    }
    var savedFile: URL? {
        guard case let .saved(file) = exportResult else { return nil }
        return file
    }
    var previewing: Bool { activePreview != nil }
    var setupSampleVerified: Bool {
        switch previewStates[.setup] {
        case .playing, .finished: true
        default: false
        }
    }
    var setupSample: String { text("Hello, this is a quick Read Text sample.") }

    var setupNotice: Notice? {
        switch previewStates[.setup] {
        case .generating: Notice("Generating preview audio…")
        case .failed(let notice): notice
        default: nil
        }
    }

    @Published var language = AppLanguage.saved() {
        didSet { language.save() }
    }
    @Published private var speechChoice = (
        source: UserDefaults.standard.string(forKey: Reader.sourcePreference).flatMap(SpeechSource.init(rawValue:)) ?? .openAI,
        local: UserDefaults.standard.string(forKey: "localSpeechProvider").flatMap(LocalSpeechProvider.init(rawValue:)) ?? .mlxAudio
    )
    var speechSource: SpeechSource { speechChoice.source }
    var localProvider: LocalSpeechProvider { speechChoice.local }
    func hasSavedProvider(_ local: LocalSpeechProvider?) -> Bool {
        let defaults = UserDefaults.standard
        if speechSource == .local && local == localProvider && isLocalChoiceValid { return true }
        switch local {
        case nil: return hasKey || setupCompleted
        case .mlxAudio: return defaults.string(forKey: "mlxSpeechModel") != nil
        case .voicebox: return defaults.string(forKey: "voiceboxSpeechModel") != nil ||
            defaults.string(forKey: "localSpeechVoice") != nil
        }
    }

    var canSwitchProvider: Bool { installer == nil && !capturing && (!busy || player.sealed) }

    func selectProvider(_ source: SpeechSource, local: LocalSpeechProvider? = nil) {
        let target = source == .local ? local ?? localProvider : localProvider
        guard canSwitchProvider, needsSpeechSourceChoice || source != speechSource || target != localProvider else { return }
        idleRealtime.discard()
        cancelPendingReading()
        selectionVersion = UUID()
        stopPreview()
        previewStates = [:]
        generatingRequest = nil
        retryRequest = nil
        if notice?.outputFailed != true { notice = nil }
        let defaults = UserDefaults.standard
        if source == .local { defaults.set(target.rawValue, forKey: "localSpeechProvider") }
        defaults.set(source.rawValue, forKey: Self.sourcePreference)
        installError = nil
        installationCancelled = false
        speechChoice = (source, target)
        needsSpeechSourceChoice = false
        prepareSelectedService()
        if source == .openAI {
            refreshKey()
            prepareCloudReading()
        }
    }

    private let localServices: LocalServiceManager
    private var modelWork: AnyCancellable?
    private var accelerationCheck: Task<Void, Never>?
    var launchingLocalService: Bool { localServices.state == .starting }
    @Published private(set) var startingLocalService = false
    @Published private(set) var localStartupError: LocalizedStringResource?
    @Published var autoManageLocalServices = UserDefaults.standard.object(forKey: "autoManageLocalServices") as? Bool ?? true {
        didSet {
            guard oldValue != autoManageLocalServices else { return }
            cancelPendingReading()
            UserDefaults.standard.set(autoManageLocalServices, forKey: "autoManageLocalServices")
            prepareSelectedService(force: true)
        }
    }

    private func prepareSelectedService(force: Bool = false) {
        guard !needsSpeechSourceChoice, speechSource == .local else {
            localServices.deactivate()
            return
        }
        localServices.activate(localProvider, port: localPort, automatic: autoManageLocalServices, force: force)
    }

    @Published private(set) var installation: InstallProgress?
    @Published private(set) var installationCancelled = false
    var installStep: LocalizedStringResource? {
        if stoppingInstaller, installation != nil { return "Cancelling…" }
        return installation?.title
    }
    @Published private(set) var installError: LocalizedStringResource?
    private var installer: Process?
    private var pendingUpdate: Task<Void, Never>?

    var canUpdateRuntime: Bool {
        speechSource == .local && canSwitchProvider && !busy && !preparingReading && !previewing &&
            modelTask == nil && mlxModels.operation == nil && voiceboxModels.operation == nil && localServices.canUpdate
    }
    @Published private(set) var stoppingInstaller = false

    var canOfferInstallation: Bool {
        speechSource == .local && autoManageLocalServices && localServices.needsInstallation
    }

    var canOfferRepair: Bool {
        speechSource == .local && autoManageLocalServices && localServices.canRepair &&
            LocalRuntime.hasComponents(localProvider)
    }

    struct InstallProgress {
        let title: LocalizedStringResource
        let stage: Int
        let stages: Int
        private(set) var received: Int64?
        private(set) var total: Int64?
        private(set) var installed: Int?
        var fraction: Double? {
            guard let received, let total else { return nil }
            return Double(received) / Double(total)
        }

        init?(_ event: String, provider: LocalSpeechProvider) {
            stages = provider == .voicebox ? 4 : 3
            let fields = event.split(separator: " ")
            guard let name = fields.first else { return nil }
            if name == "backend" && provider != .voicebox { return nil }
            switch event {
            case "updating": stage = 1; title = "Updating the local runtime…"
            case "repairing": stage = 1; title = "Repairing the local runtime…"
            case "preparing": stage = 1; title = "Preparing the runtime…"
            case "verifying-runtime": stage = 1; title = "Verifying the runtime…"
            case "dependencies": stage = 2; title = "Installing speech components…"
            case "backend": stage = 3; title = "Installing Voicebox…"
            case "checking": stage = stages; title = "Checking speech components before first use…"
            default:
                guard (2...3).contains(fields.count), let count = Int64(fields[1]), count >= 0 else { return nil }
                if name == "installed" {
                    guard fields.count == 2, count > 0 else { return nil }
                    stage = 2
                    title = "Installing speech components…"
                    installed = Int(count)
                    return
                }
                switch name {
                case "runtime": stage = 1; title = "Downloading the runtime…"
                case "component": stage = 2; title = "Downloading a speech component…"
                case "backend": stage = 3; title = "Downloading Voicebox…"
                default: return nil
                }
                received = count
                if fields.count == 3 {
                    guard let length = Int64(fields[2]), length == 0 || length >= count else { return nil }
                    if length > 0 { total = length }
                }
            }
        }
    }

    static func installationFailure(_ code: Int32) -> LocalizedStringResource {
        switch code {
        case 10: "Another installation is in progress. Try again shortly."
        case 11: "The service download failed. Check your connection and retry."
        case 12: "Download verification failed. Retry the installation."
        case 13: "Could not prepare the runtime. Check the installation folder and retry."
        case 14: "The Voicebox component is missing. Reinstall Read Text."
        case 15: "Could not install speech components. Check your connection and free space, then retry."
        case 16: "Speech components failed their final check. Retry the installation."
        case 17: "Move saved MP3 files out of the service folder and retry."
        default: "Installation failed. Check your connection and free space, then retry."
        }
    }

    func installLocalService() {
        beginInstallation(.prepare)
    }

    func repairLocalService() {
        beginInstallation(.repair)
    }

    func updateLocalService() {
        beginInstallation(.update)
    }

    private enum InstallationAction: String { case prepare, repair, update }

    static func containsAudioFolder(_ folder: URL?, in directory: URL) -> Bool {
        guard let folder else { return false }
        let path = folder.resolvingSymlinksInPath().path.lowercased()
        let parent = directory.resolvingSymlinksInPath().path.lowercased()
        return path == parent || path.hasPrefix(parent + "/")
    }

    private func beginInstallation(_ action: InstallationAction) {
        switch action {
        case .prepare: guard canOfferInstallation && !canOfferRepair else { return }
        case .repair: guard canOfferRepair else { return }
        case .update: guard canUpdateRuntime else { return }
        }
        guard installer == nil,
              localModels.operation == nil, canSwitchProvider, !previewing, !busy, !preparingReading,
              let launcher = Bundle.main.url(forResource: "read-text-local", withExtension: "sh",
                                              subdirectory: "LocalSpeech") else { return }
        let provider = localProvider
        installationCancelled = false
        let runtime = LocalRuntime.directory(provider)
        guard !exporting, !Self.containsAudioFolder(folder, in: runtime) else {
            installError = "Finish any export and choose an audio folder outside the service folder."
            return
        }
        guard let available = LocalModelLibrary.availableBytes(at: runtime) else {
            installError = "Could not check free space. Check the installation folder and retry."
            return
        }
        if available < 6_000_000_000 {
            installError = "Free at least 6 GB before installing the service."
            return
        }
        let child = Process()
        child.executableURL = URL(filePath: "/bin/zsh")
        child.arguments = ["-f", launcher.path, action.rawValue, provider.launcherArgument, String(localPort)]
        var env = LocalRuntime.childEnvironment
        if let root = LocalRuntime.isolatedRoot { env["READTEXT_LOCAL_ROOT"] = root.path }
        child.environment = env
        child.standardInput = FileHandle.nullDevice
        child.standardError = FileHandle.nullDevice
        let progress = Pipe()
        child.standardOutput = progress
        installError = nil
        stoppingInstaller = false
        installer = child
        let initial: String = switch action {
        case .prepare: "preparing"
        case .repair: "repairing"
        case .update: "updating"
        }
        installation = InstallProgress(initial, provider: provider)
        child.terminationHandler = { [weak self] process in
            Task { @MainActor in
                guard let self, self.installer === process else { return }
                self.installer = nil
                self.installation = nil
                let cancelled = self.stoppingInstaller
                self.stoppingInstaller = false
                // A late cancellation can race the final atomic receipt.
                if process.terminationStatus == 0 && !self.localModels.needsLocalSetup {
                    if action != .update { self.localServices.retry(afterInstallation: true) }
                } else if cancelled && (process.terminationStatus == 130 || process.terminationReason == .uncaughtSignal) {
                    self.installationCancelled = true
                } else {
                    self.installError = Self.installationFailure(process.terminationStatus)
                }
                if action == .update { self.localServices.finishUpdate() }
            }
        }
        if action == .update {
            pendingUpdate = Task {
                defer { pendingUpdate = nil }
                do {
                    try Task.checkCancellation()
                    try await localServices.stopForUpdate()
                    try Task.checkCancellation()
                } catch {
                    installer = nil
                    installation = nil
                    stoppingInstaller = false
                    if Task.isCancelled { installationCancelled = true }
                    else { installError = "Service in use. Close other clients and try again." }
                    localServices.finishUpdate()
                    return
                }
                launchInstaller(child, progress: progress, provider: provider)
            }
        } else {
            launchInstaller(child, progress: progress, provider: provider)
        }
    }

    private func launchInstaller(_ child: Process, progress: Pipe, provider: LocalSpeechProvider) {
        do {
            try child.run()
            Task { [weak self] in
                do {
                    for try await line in progress.fileHandleForReading.bytes.lines {
                        guard let self, installer === child, !stoppingInstaller else { return }
                        if let step = InstallProgress(line, provider: provider), step.stage >= (installation?.stage ?? 1) {
                            installation = step
                        }
                    }
                } catch {
                    // Progress is advisory. Only the child exit status commits an installation.
                }
            }
        } catch {
            installer = nil
            installation = nil
            localServices.finishUpdate()
            installError = "Installation failed. Check your connection and free space, then retry."
        }
    }

    func cancelInstallation() {
        if let pendingUpdate {
            stoppingInstaller = true
            pendingUpdate.cancel()
            return
        }
        guard let installer, installer.isRunning, !stoppingInstaller else { return }
        stoppingInstaller = true
        installer.terminate()
    }

    func retryLocalService() {
        guard installer == nil, !startingLocalService, speechSource == .local else { return }
        installError = nil
        installationCancelled = false
        localServices.retry()
    }

    enum ModelPreparation { case idle, preparing, ready, failed }
    @Published private(set) var modelPreparation = ModelPreparation.idle
    private var catalogChanges: AnyCancellable?
    private var preparedModelID: String?
    private var modelTask: Task<Void, Never>?

    private func resetModelPreparation() {
        modelTask?.cancel()
        modelTask = nil
        preparedModelID = nil
        if modelPreparation != .idle { modelPreparation = .idle }
    }

    private func prepareActiveModel() {
        guard speechSource == .local, autoManageLocalServices, localServices.state == .ready,
              localModels.catalogState == .ready else { return }
        guard isLocalChoiceValid, let model = activeLocalModel, let voice = localVoice(for: model),
              !(localProvider == .voicebox && model.id == LocalSpeechModel.voiceboxQwen.id) else {
            resetModelPreparation()
            return
        }
        guard preparedModelID != model.id else { return }
        resetModelPreparation()
        // A user request that got here first will load the model itself.
        guard !preparingReading, !previewing, !busy else { return }
        let provider = localProvider, port = localPort
        #if READTEXT_CHECKS
        guard let makeLocalSpeech else { return }
        let client = makeLocalSpeech(provider, port, model)
        #else
        let client = LocalSpeech(provider: provider, port: port, model: model, preparing: true)
        #endif
        preparedModelID = model.id
        modelPreparation = .preparing
        modelTask = Task { [weak self] in
            let result: ModelPreparation
            do {
                try await LocalSpeech.prepare(client, model: model, voice: voice)
                result = .ready
            } catch { result = .failed }
            guard !Task.isCancelled, let self else { return }
            modelTask = nil
            modelPreparation = result
        }
    }

    private func markPrepared(_ route: SpeechRoute) {
        guard case let .local(provider, port, model, _) = route,
              speechSource == .local, autoManageLocalServices, provider == localProvider,
              localPort == port, activeLocalModel?.id == model.id,
              !(provider == .voicebox && model.id == LocalSpeechModel.voiceboxQwen.id),
              modelPreparation != .ready else { return }
        preparedModelID = model.id
        modelPreparation = .ready
    }

    private var serviceRevision = 0

    private func serviceChanged(_ state: LocalServiceManager.State) {
        serviceRevision &+= 1
        if state != .ready { resetModelPreparation() }
        accelerationCheck?.cancel()
        localStartupError = nil
        switch state {
        case .idle: startingLocalService = false
        case .checking, .starting:
            startingLocalService = true
            localModels.applyConnection(.checking)
        case .failed(let reason):
            startingLocalService = false
            localStartupError = reason
            localModels.applyConnection(localServices.connection)
        case .ready:
            startingLocalService = false
            let library = localModels
            library.applyConnection(.connected)
            prepareActiveModel()
            guard library.provider == .voicebox else { return }
            // Bound the extra updates to Voicebox's own warm-up, even with Settings closed.
            accelerationCheck = Task { [weak self] in
                // A recovered snapshot starts warming only after catalog verification.
                if library.catalogState == .loading {
                    try? await library.ensureCatalog(while: { !Task.isCancelled })
                }
                for _ in 0..<45 {
                    guard !Task.isCancelled else { return }
                    // An active request checks the same state at a shorter interval.
                    if self?.preparingReading != true && self?.previewing != true {
                        await library.refreshAcceleration()
                        guard library.voiceboxAcceleration == .warming else { return }
                    }
                    do { try await Task.sleep(for: .seconds(2)) } catch { return }
                }
            }
        }
    }

    func refreshLocalStatus() async {
        guard speechSource == .local, installer == nil, !startingLocalService, modelTask == nil,
              !busy, !previewing, !preparingReading else { return }
        let library = localModels, version = selectionVersion, port = localPort
        let revision = serviceRevision
        let result = await LocalSpeech.probe(library.provider, port: port)
        guard !Task.isCancelled, version == selectionVersion, revision == serviceRevision,
              installer == nil, !startingLocalService, modelTask == nil, !busy, !previewing, !preparingReading else { return }
        localServices.observe(result, provider: library.provider, port: port)
        if result == .connected { await library.refreshAcceleration() }
    }

    @Published private(set) var mlxModelID = UserDefaults.standard.string(forKey: "mlxSpeechModel") ?? LocalSpeechModel.qwenID
    @Published private(set) var mlxVoiceID = UserDefaults.standard.string(forKey: "mlxSpeechVoice") ?? "vivian"
    @Published private(set) var voiceboxModelID = UserDefaults.standard.string(forKey: "voiceboxSpeechModel") ?? LocalSpeechModel.voiceboxQwen.id
    @Published private(set) var voiceboxVoiceID = UserDefaults.standard.string(forKey: "voiceboxSpeechVoice")
        ?? "qwen_custom_voice:\(UserDefaults.standard.string(forKey: "localSpeechVoice") ?? "Vivian")"
    let mlxModels: LocalModelLibrary
    let voiceboxModels: LocalModelLibrary

    var localModels: LocalModelLibrary { localProvider == .mlxAudio ? mlxModels : voiceboxModels }

    var activeLocalModel: LocalSpeechModel? {
        localModels.model(localProvider == .mlxAudio ? mlxModelID : voiceboxModelID)
    }

    var isLocalChoiceValid: Bool {
        guard let model = activeLocalModel, !deletingLocalModel(model.id, in: localModels) else { return false }
        let saved = localProvider == .mlxAudio ? mlxVoiceID : voiceboxVoiceID
        return model.voices.contains { $0.id.caseInsensitiveCompare(saved) == .orderedSame }
    }

    // For shared deletion, also protect the default model when a saved choice disappeared.

    private func activeLocalModel(in library: LocalModelLibrary) -> LocalSpeechModel? {
        switch library.provider {
        case .mlxAudio: library.model(mlxModelID) ?? library.model(LocalSpeechModel.qwenID)
        case .voicebox: library.model(voiceboxModelID) ?? library.model(LocalSpeechModel.voiceboxQwen.id)
        }
    }

    var canChangeLocalModel: Bool {
        installer == nil && speechSource == .local && !busy && !capturing && !previewing
    }

    func localVoice(for model: LocalSpeechModel) -> LocalSpeechVoice? {
        let saved = model.id == activeLocalModel?.id ? (localProvider == .mlxAudio ? mlxVoiceID : voiceboxVoiceID) : ""
        return model.voices.first { $0.id.caseInsensitiveCompare(saved) == .orderedSame }
            ?? model.voices.first
    }

    func applyLocalModel(_ model: LocalSpeechModel, voice: LocalSpeechVoice) -> Bool {
        guard canChangeLocalModel, !deletingLocalModel(model.id, in: localModels),
              localModels.model(model.id) == model, model.voices.contains(voice) else { return false }
        cancelPendingReading()
        selectionVersion = UUID()
        if localProvider == .mlxAudio {
            mlxModelID = model.id
            mlxVoiceID = voice.id
            UserDefaults.standard.set(model.id, forKey: "mlxSpeechModel")
            UserDefaults.standard.set(voice.id, forKey: "mlxSpeechVoice")
        } else {
            voiceboxModelID = model.id
            voiceboxVoiceID = voice.id
            UserDefaults.standard.set(model.id, forKey: "voiceboxSpeechModel")
            UserDefaults.standard.set(voice.id, forKey: "voiceboxSpeechVoice")
        }
        prepareActiveModel()
        clearPreviewFeedback(.voice)
        return true
    }

    func deleteLocalModel(_ review: ModelRemoval, in library: LocalModelLibrary) {
        let model = review.model
        guard canChangeLocalModel, !preparingReading, library === localModels else { return }
        library.delete(review, sharingWith: sharingLibrary(for: model, in: library)) { [weak self] peer in
            guard let self, self.canChangeLocalModel, !self.preparingReading, self.localModels === library else {
                throw ReadError("Stop reading or previewing before deleting local model files.")
            }
            if self.exporting || Self.containsAudioFolder(self.folder, in: review.directory) {
                throw ReadError("Finish any export and choose an audio folder outside this model folder.")
            }
            let repo = library.repository(for: model.id)
            if let active = self.activeLocalModel(in: library),
               active.id == model.id || (repo != nil && library.repository(for: active.id) == repo) {
                throw ReadError("Select another model in \(library.provider.label) before deleting these files.")
            }
            if let peer, let repo {
                guard peer.catalogState == .ready else {
                    throw ReadError("Could not confirm whether Voicebox is using the shared model. Check the service and try again.")
                }
                // A service can temporarily omit its selected model from the downloaded list.
                let saved = peer.provider == .mlxAudio ? self.mlxModelID : self.voiceboxModelID
                let choice = self.activeLocalModel(in: peer)?.id
                if peer.repository(for: saved) == repo || choice.flatMap(peer.repository(for:)) == repo {
                    throw ReadError("Select another model in \(peer.provider.label) before deleting these files.")
                }
                if peer.changingFiles(for: repo) {
                    throw ReadError("Wait for \(peer.provider.label) to finish managing this model before deleting it.")
                }
            }
        }
    }

    func sharingLibrary(for model: LocalSpeechModel, in library: LocalModelLibrary) -> LocalModelLibrary? {
        guard let repo = library.repository(for: model.id) else { return nil }
        let peer = library === mlxModels ? voiceboxModels : mlxModels
        return repo == LocalSpeechModel.qwenID || peer.repositoryMatch(repo) ? peer : nil
    }

    func deletingLocalModel(_ id: String, in library: LocalModelLibrary) -> Bool {
        if library.operation == .delete(id) { return true }
        let peer = library === mlxModels ? voiceboxModels : mlxModels
        guard case let .delete(otherID) = peer.operation, let repo = library.repository(for: id) else { return false }
        return peer.repository(for: otherID) == repo
    }

    func downloadLocalModel(in library: LocalModelLibrary) {
        guard installer == nil, let id = library.inspection?.id, !deletingLocalModel(id, in: library) else { return }
        library.downloadInspectedModel(peer: library === mlxModels ? voiceboxModels : mlxModels)
    }

    @Published private var localPorts: [String: Int] = UserDefaults.standard
        .dictionary(forKey: "localSpeechPorts") as? [String: Int] ?? [:]
    var localPort: Int {
        get { localModels.port }
        set {
            guard (1...65_535).contains(newValue), newValue != localPort, canSwitchProvider, localModels.operation == nil else { return }
            cancelPendingReading()
            stopPreview()
            selectionVersion = UUID()
            if speechSource == .local {
                generatingRequest = nil
                retryRequest = nil
            }
            localPorts[localProvider.rawValue] = newValue
            UserDefaults.standard.set(localPorts, forKey: "localSpeechPorts")
            clearPreviewFeedback(.voice)
            localModels.setPort(newValue)
            prepareSelectedService()
        }
    }
    var localAddress: String { "https://127.0.0.1:\(localPort)/v1" }
    @Published var model = UserDefaults.standard.string(forKey: "model") ?? SpeechConfiguration.defaultModel {
        didSet { if model != oldValue { idleRealtime.discard() } }
    }
    @Published var voice = UserDefaults.standard.string(forKey: "voice") ?? SpeechConfiguration.defaultVoice {
        didSet {
            if oldValue != voice { idleRealtime.discard() }
            UserDefaults.standard.set(voice, forKey: "voice")
            clearPreviewFeedback(.voice)
            clearPreviewFeedback(.model)
        }
    }
    @Published var highlightMode = HighlightMode.saved() {
        didSet {
            highlightMode.save()
            wordHighlight?.setMode(highlightMode)
        }
    }
    @Published var folder = UserDefaults.standard.string(forKey: "audioFolder").map {
        URL(fileURLWithPath: $0, isDirectory: true)
    }

    let shortcuts = GlobalShortcuts()
    let player = SpeechPlayer()
    private let samplePlayer = SpeechPlayer()
    private let makeSpeech: @MainActor (String, SpeechConfiguration) -> any SpeechConnection
    private let readKey: () throws -> String?
    private let locateEncoder: () -> URL?
    private var job: Task<Void, Never>?
    private var wordHighlight: WordHighlight?
    private var previewJob: Task<Void, Never>?
    private(set) var activePreview: PreviewKind?
    private let idleRealtime = IdleRealtime()
    private var sleepObserver: NSObjectProtocol?
    private var wakeObserver: NSObjectProtocol?
    private var generation = UUID()
    private var selectionVersion = UUID()
    private var previewGeneration = UUID()
    private var previousApp: NSRunningApplication?
    private let braveLayout = BraveTextLayout()
    private var appObserver: NSObjectProtocol?
    private var launchObserver: NSObjectProtocol?
    private let selectionAuthorized: @MainActor () -> Bool
    var promptForSelectionAccess: () -> Void = { Selection.promptForAccess() }
    var openAccessibilitySettings: () -> Bool = { Selection.openPermissionSettings() }
    private var permissionWatch: Task<Void, Never>?
    var onReadingError: (() -> Void)?
    var onOpeningPermission: (() -> Void)?
    var onExportFeedback: (() -> Void)?
    var onRecordingShortcut: ((Shortcut) -> Bool)?

    init(makeSpeech: @escaping @MainActor (String, SpeechConfiguration) -> any SpeechConnection = {
        RealtimeSpeech(key: $0, configuration: $1)
    }, readKey: @escaping () throws -> String? = ProjectKey.read,
       selectionAuthorized: @escaping @MainActor () -> Bool = {
           #if READTEXT_CHECKS
           // Synthetic requests use explicit fixtures for permission changes.
           true
           #else
           Selection.isAuthorized
           #endif
       },
       locateEncoder: @escaping () -> URL? = Recording.mp3Encoder,
       mlxModels: LocalModelLibrary? = nil,
       voiceboxModels: LocalModelLibrary? = nil,
       localServices: LocalServiceManager? = nil) {
        self.localServices = localServices ?? LocalServiceManager()
        self.makeSpeech = makeSpeech
        self.selectionAuthorized = selectionAuthorized
        self.readKey = readKey
        self.locateEncoder = locateEncoder
        let ports = UserDefaults.standard.dictionary(forKey: "localSpeechPorts") as? [String: Int]
        self.mlxModels = mlxModels ?? LocalModelLibrary(port: ports?["mlxAudio"])
        self.voiceboxModels = voiceboxModels ?? LocalModelLibrary(provider: .voicebox, port: ports?["voicebox"])
        modelWork = self.mlxModels.$operation.combineLatest(self.voiceboxModels.$operation)
            .sink { [weak self] mlx, voicebox in
                // Shared-model deletion can involve both endpoints, including a cold peer.
                var busy: Set<LocalSpeechProvider> = []
                if mlx != nil { busy.insert(.mlxAudio) }
                if voicebox != nil { busy.insert(.voicebox) }
                if case .delete = mlx { busy.insert(.voicebox) }
                if case .delete = voicebox { busy.insert(.mlxAudio) }
                self?.localServices.setBusy(busy)
            }
        catalogChanges = self.mlxModels.$catalogState.combineLatest(self.voiceboxModels.$catalogState)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.prepareActiveModel() }
        self.localServices.onStateChange = { [weak self] in self?.serviceChanged($0) }
        player.onDrained = { [weak self] in
            guard let self else { return }
            self.paused = false
            self.phase = .finished
        }
        player.onError = { [weak self] error in self?.readingFailed(error) }
        samplePlayer.onError = { [weak self] error in self?.finishPreview(.failed(Notice(error))) }
        samplePlayer.onDrained = { [weak self] in self?.finishPreview(.finished) }
    }

    func text(_ resource: LocalizedStringResource) -> String { language.text(resource) }

    func restoreSpeechSetup() {
        let defaults = UserDefaults.standard
        setupCompleted = defaults.bool(forKey: Self.setupPreference)
        needsSpeechSourceChoice = !setupCompleted && defaults.string(forKey: Self.sourcePreference)
            .flatMap(SpeechSource.init(rawValue:)) == nil
        guard !needsSpeechSourceChoice else { return }
        if speechSource == .local { prepareSelectedService() }
        else { refreshKey() }
    }

    func install(onRead: @escaping () -> Void) {
        Task.detached(priority: .utility) { Recording.reclaim() }
        refreshSelectionPermission()
        restoreSpeechSetup()
        remember(NSWorkspace.shared.frontmostApplication)
        sleepObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willSleepNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.idleRealtime.discard() }
        }
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.prepareSelectedService(force: true) }
        }
        appObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] notification in
            MainActor.assumeIsolated {
                guard let self else { return }
                let active = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                let returning = self.previousApp?.bundleIdentifier == "com.apple.systempreferences"
                self.remember(active)
                if returning || self.permissionWatch != nil || active?.processIdentifier == ProcessInfo.processInfo.processIdentifier {
                    self.refreshSelectionPermission()
                }
            }
        }
        launchObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main
        ) { [weak self] notification in
            MainActor.assumeIsolated {
                guard let self, self.hasSelectionPermission else { return }
                self.braveLayout.follow(notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)
            }
        }
        if hasSelectionPermission { braveLayout.prepareRunningBrowser() }
        shortcuts.onAction = { [weak self] action in
            guard let self else { return }
            if let shortcut = self.shortcuts.active(action), self.onRecordingShortcut?(shortcut) == true { return }
            switch action {
            case .read: onRead()
            case .pause: self.togglePause()
            }
        }
        shortcuts.install()
        for action in GlobalShortcuts.Action.allCases {
            do { try shortcuts.apply(shortcuts.configured(action), for: action) }
            catch { notice = Notice("Some default shortcuts are unavailable. You can assign new ones in Settings.") }
        }
        updateShortcutLabels()
    }

    func tearDown() {
        braveLayout.stop()
        idleRealtime.discard()
        modelWork = nil
        catalogChanges = nil
        resetModelPreparation()
        cancelInstallation()
        localServices.shutdown()
        accelerationCheck?.cancel()
        if let wakeObserver { NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver) }
        if let sleepObserver { NSWorkspace.shared.notificationCenter.removeObserver(sleepObserver) }
        stop()
        stopPreview()
        mlxModels.cancelDownload()
        permissionWatch?.cancel()
        recording = nil
        if let appObserver { NSWorkspace.shared.notificationCenter.removeObserver(appObserver) }
        if let launchObserver { NSWorkspace.shared.notificationCenter.removeObserver(launchObserver) }
        appObserver = nil
        launchObserver = nil
    }

    private func remember(_ app: NSRunningApplication?) {
        if let app, app.processIdentifier != ProcessInfo.processInfo.processIdentifier {
            braveLayout.follow(app)
            previousApp = app
        }
    }

    func selectionSource() -> NSRunningApplication? {
        if let app = NSWorkspace.shared.frontmostApplication,
           app.processIdentifier != ProcessInfo.processInfo.processIdentifier {
            return app
        }
        return previousApp
    }

    func updateShortcut(_ shortcut: Shortcut, action: GlobalShortcuts.Action) throws {
        try shortcuts.apply(shortcut, for: action)
        updateShortcutLabels()
        if notice?.destination == nil, GlobalShortcuts.Action.allCases.allSatisfy({ shortcuts.active($0) != nil }) {
            notice = nil
        }
    }

    func hasCustomShortcut(_ action: GlobalShortcuts.Action) -> Bool {
        !shortcuts.configured(action).matches(action.initial)
    }

    private func updateShortcutLabels() {
        for action in GlobalShortcuts.Action.allCases {
            shortcutLabels[action] = shortcuts.active(action)?.label
        }
    }

    @discardableResult
    func refreshSelectionPermission() -> Bool {
        let authorized = selectionAuthorized()
        if hasSelectionPermission != authorized {
            hasSelectionPermission = authorized
            if authorized, launchObserver != nil { braveLayout.prepareRunningBrowser() }
        }
        if authorized {
            if requestedSelectionAccess { requestedSelectionAccess = false }
            if permissionError != nil { permissionError = nil }
            permissionWatch?.cancel()
            permissionWatch = nil
        } else {
            discardUnauthorizedSelection()
        }
        return authorized
    }

    private func discardUnauthorizedSelection() {
        braveLayout.stop()
        if capturing { selectionVersion = UUID() }
        cancelPendingReading()
        if generatingRequest != nil || retryRequest != nil {
            if generatingRequest != nil { stop() }
            else { retryRequest = nil }
            if !canSave {
                excerpt = ""
                sourceName = nil
                phase = .idle
            }
        }
        // Sealed audio remains playable and exportable without access to the source app.
        wordHighlight?.cancel()
        wordHighlight = nil
    }

    func requestSelectionPermission() {
        guard !refreshSelectionPermission() else { return }
        permissionError = nil
        if !requestedSelectionAccess {
            // The OS prompt is asynchronous. Keep the Settings link available if it is suppressed.
            requestedSelectionAccess = true
            promptForSelectionAccess()
        } else {
            guard openAccessibilitySettings() else {
                permissionError = "Could not open System Settings. Under Privacy & Security, open Device Control and Data Access or Accessibility. Turn on \(Self.appDisplayName)."
                return
            }
            onOpeningPermission?()
        }
        watchSelectionPermission()
    }

    func recheckSelectionPermission() {
        guard !refreshSelectionPermission() else { return }
        permissionError = "Check that Accessibility is enabled for \(Bundle.main.bundlePath). If the app is missing, click + to add it. If it’s already enabled, save any audio you need, then quit and reopen this copy."
        watchSelectionPermission()
    }

    private func watchSelectionPermission() {
        permissionWatch?.cancel()
        permissionWatch = Task { [weak self] in
            // Allow three minutes for authentication without polling for the lifetime of the app.
            for _ in 0..<360 {
                do { try await Task.sleep(for: .milliseconds(500)) }
                catch { return }
                guard !Task.isCancelled, let self, !self.refreshSelectionPermission() else { return }
            }
            self?.permissionWatch = nil
        }
    }

    func readSelection(from source: NSRunningApplication?, onCaptured: @escaping () -> Void) {
        guard installer == nil, !capturing else { return }
        guard hasSpeechSource, refreshSelectionPermission() else {
            notice = nil
            onReadingError?()
            return
        }
        guard let app = source, !app.isTerminated else {
            notice = Notice("Select text in another app first.")
            onReadingError?()
            return
        }
        #if READTEXT_CANDIDATE
        let timing = speechSource == .openAI ? RealtimeTiming() : nil
        #else
        let timing: RealtimeTiming? = nil
        #endif
        timing?.mark(.trigger)
        cancelPendingReading()
        capturing = true
        let version = selectionVersion
        Task {
            defer { capturing = false }
            do {
                if NSWorkspace.shared.frontmostApplication?.processIdentifier == ProcessInfo.processInfo.processIdentifier {
                    app.activate()
                    for _ in 0..<15 {
                        if NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier { break }
                        try await Task.sleep(for: .milliseconds(20))
                    }
                }
                guard version == selectionVersion, refreshSelectionPermission() else { return }
                let captureStarted = ProcessInfo.processInfo.systemUptime
                let selection = try Selection.capture(from: app)
                timing?.mark(.selection)
                wordHighlightLog.debug("selection ready=\(ProcessInfo.processInfo.systemUptime - captureStarted, privacy: .public) origin=\(selection.origin != nil, privacy: .public)")
                guard version == selectionVersion else { return }
                let request = ReadingRequest(text: selection.text, sourceName: app.localizedName, origin: selection.origin)
                if speechSource == .local {
                    onCaptured()
                    startLocalSample(request)
                    return
                }
                let route = try speechRoute(model: model)
                timing?.mark(.key)
                onCaptured()
                start(request, route: route, timing: timing)
            } catch is CancellationError { return }
            catch is Selection.PermissionRequired {
                hasSelectionPermission = false
                discardUnauthorizedSelection()
                onReadingError?()
            } catch {
                notice = Notice(error)
                onReadingError?()
            }
        }
    }

    func prepareCloudReading() {
        guard speechSource == .openAI, setupStep == nil, hasKey, !busy, !capturing,
              !previewing, model == SpeechConfiguration.defaultModel else { return }
        let config = SpeechConfiguration(model: model, voice: voice)
        idleRealtime.prepare {
            // Never open a Keychain prompt as a side effect of showing the menu.
            let stored = try await Task.detached(priority: .userInitiated) {
                try ProjectKey.read(allowInteraction: false)
            }.value
            try Task.checkCancellation()
            guard let key = stored, !key.isEmpty else {
                throw SpeechConfigurationError.missingKey
            }
            let client = RealtimeSpeech(key: key, configuration: config)
            do {
                try await client.open(voice: config.voice, timeout: 3)
                return client
            } catch {
                client.close()
                throw error
            }
        }
    }

    private func keyForReading() throws -> String {
        guard let key = try readKey() else {
            hasKey = false
            generatingRequest = nil
            retryRequest = nil
            throw SpeechConfigurationError.missingKey
        }
        return key
    }

    private func speechRoute(model: String) throws -> SpeechRoute {
        switch speechSource {
        case .openAI:
            return .openAI(try keyForReading(), SpeechConfiguration(model: model, voice: voice))
        case .local:
            guard let model = activeLocalModel, let voice = localVoice(for: model) else {
                if localModels.connection == .unreachable || localModels.connection == .unexpectedResponse {
                    throw LocalSpeechError.unavailable(localProvider.label, localPort)
                }
                throw LocalSpeechError.missingModel
            }
            guard !deletingLocalModel(model.id, in: localModels) else {
                throw ReadError("Wait for the local model files to finish being deleted.")
            }
            guard isLocalChoiceValid else { throw LocalSpeechError.missingModel }
            return .local(localProvider, localPort, model, voice)
        }
    }

    #if READTEXT_CHECKS
    var makeLocalSpeech: ((LocalSpeechProvider, Int, LocalSpeechModel) -> any SpeechConnection)?
    #endif

    private func speechConnection(for route: SpeechRoute) -> any SpeechConnection {
        switch route {
        case let .openAI(key, configuration): return makeSpeech(key, configuration)
        case let .local(provider, port, model, _):
            #if READTEXT_CHECKS
            if let makeLocalSpeech { return makeLocalSpeech(provider, port, model) }
            #endif
            return LocalSpeech(provider: provider, port: port, model: model, manager: localServices)
        }
    }

    func retryReading() {
        guard installer == nil, !capturing, (!busy || player.sealed), !preparingReading, let request = retryRequest, refreshSelectionPermission() else { return }
        if speechSource == .local {
            startLocalSample(request, retry: true)
            return
        }
        do {
            start(request, route: try speechRoute(model: model))
        } catch {
            notice = Notice(error)
            onReadingError?()
        }
    }

    // Also used by the playback regressions to inject a cloud connection.
    func start(_ request: ReadingRequest, key: String) {
        start(request, route: .openAI(key, SpeechConfiguration(model: model, voice: voice)))
    }

    @Published private(set) var preparingReading = false
    private var pendingReading: ReadingRequest?
    private var preparation: Task<Void, Never>?

    func cancelPendingReading() {
        guard preparation != nil else { return }
        preparation?.cancel()
        preparation = nil
        pendingReading = nil
        preparingReading = false
    }

    // Capture is already finished. A cancelled waiter releases its text immediately,
    // even when a shared startup is still in progress.
    func startLocalSample(_ request: ReadingRequest, retry: Bool = false) {
        guard installer == nil, speechSource == .local else { return }
        cancelPendingReading()
        stopPreview()
        if busy && !player.sealed { stop() }
        retryRequest = nil
        notice = nil
        let library = localModels, port = localPort, version = selectionVersion
        let started = ProcessInfo.processInfo.systemUptime
        prepareSelectedService()
        pendingReading = request
        preparingReading = true
        preparation = Task {
            var connection: (any SpeechConnection)?
            defer {
                connection?.close()
                if !Task.isCancelled {
                    pendingReading = nil
                    preparation = nil
                    preparingReading = false
                }
            }
            do {
                try await localServices.ensure(library.provider, port: port, retry: retry && localStartupError != nil)
                try Task.checkCancellation()
                try await library.ensureCatalog(for: library.provider == .voicebox ? voiceboxModelID : mlxModelID) {
                    self.selectionVersion == version && !Task.isCancelled
                }
                guard !Task.isCancelled, selectionVersion == version else { return }
                let route = try speechRoute(model: model)
                if let modelTask {
                    await modelTask.value
                    try Task.checkCancellation()
                }
                let client = speechConnection(for: route)
                connection = client
                try await client.start(voice: route.voice)
                try Task.checkCancellation()
                // Recovery may have invalidated the catalog while authenticating.
                try await library.ensureCatalog(for: route.voiceboxModel?.id)
                if let voiceboxModel = route.voiceboxModel {
                    try await library.waitForVoicebox(modelID: voiceboxModel.id)
                }
                guard !Task.isCancelled, version == selectionVersion, let current = pendingReading else { return }
                guard refreshSelectionPermission() else {
                    onReadingError?()
                    return
                }
                guard case let .local(_, _, selected, voice) = route,
                      isLocalChoiceValid, activeLocalModel == selected, localVoice(for: selected) == voice else {
                    throw LocalSpeechError.missingModel
                }
                connection = nil
                preparation = nil
                start(current, route: route, prepared: client, started: started)
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, version == selectionVersion else { return }
                if !refreshSelectionPermission() {
                    onReadingError?()
                    return
                }
                if let failure = error as? LocalSpeechError {
                    switch failure {
                    case .unavailable, .voiceboxNotReady: retryRequest = pendingReading
                    default: break
                    }
                }
                notice = Notice(error)
                onReadingError?()
            }
        }
    }

    static func voiceboxHighlightLead(after firstPacketDelay: TimeInterval,
                                      leadingSilence: TimeInterval = 0, anchoredOpening: Bool = false) -> TimeInterval {
        // Streaming Qwen follows PCM onset directly, even if the first packet was slow.
        if anchoredOpening { return 0 }
        // Leave room for the quiet audio before the first spoken word and for output scheduling.
        return max(0, min(0.75, 1.18 - firstPacketDelay, 1.78 - leadingSilence - firstPacketDelay))
    }

    private func start(_ request: ReadingRequest, route: SpeechRoute, timing: RealtimeTiming? = nil,
                       prepared: (any SpeechConnection)? = nil, started: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        stopPreview()
        stop()
        recording = nil
        exportResult = nil
        notice = nil
        generatingRequest = request
        excerpt = request.text.drop(while: \.isWhitespace).prefix(140)
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
        sourceName = request.sourceName
        let streamingVoiceboxQwen = route.voiceboxModel?.id == LocalSpeechModel.voiceboxQwen.id
        // Realtime can withdraw its first provisional word before the next
        // timestamp arrives. Anchor the opening to the PCM already playing.
        let anchorFromPCM: Bool
        switch route {
        case .openAI: anchorFromPCM = true
        case .local: anchorFromPCM = route.streamsWithMLXAudio
        }
        wordHighlight = request.origin.map {
            WordHighlight(origin: $0, player: player, mode: highlightMode,
                          finalizeDuringPauses: route.voiceboxModel != nil,
                          fastOpening: streamingVoiceboxQwen || anchorFromPCM)
        }
        let usesHighlightLead = route.voiceboxModel != nil && wordHighlight != nil &&
            WordAudioSegment.locale(for: String(request.text.prefix(420)))?.language.languageCode?.identifier == "zh"
        let openingRange = streamingVoiceboxQwen && usesHighlightLead ? WordTiming.firstMandarinWord(in: request.text) : nil
        phase = .connecting
        let token = generation
        let reused: RealtimeSpeech?
        if case let .openAI(key, config) = route {
            reused = idleRealtime.take(config, key: key)
        } else {
            reused = nil
        }
        let version = idleRealtime.version
        job = Task {
            @MainActor func currentRequest() -> Bool {
                guard generation == token, !Task.isCancelled else { return false }
                if case .openAI = route, speechSource != .openAI || version != idleRealtime.version {
                    stop()
                    return false
                }
                return true
            }
            guard currentRequest() else { reused?.close(); prepared?.close(); return }
            let connection: any SpeechConnection = prepared ?? reused ?? speechConnection(for: route)
            var returned = false
            if let cloud = connection as? RealtimeSpeech {
                cloud.timing = timing
                player.cloudTiming = timing
            }
            var releasePlayback: Task<Void, Never>?
            defer {
                releasePlayback?.cancel()
                if !returned { connection.close() }
            }
            var firstPCM: TimeInterval?
            var queuedFirstAudio = false
            var initialSilence: SpeechPauses? = usesHighlightLead ? SpeechPauses(onsetWindows: 2) : nil
            var pcmOpening: OpeningWordTiming?
            var releaseAt = Double.infinity

            @MainActor func reportPlayback() {
                guard !player.waitingForAudio, !player.atEnd else { return }
                if phase != .playing { phase = .playing }
                if !queuedFirstAudio, let firstPCM {
                    queuedFirstAudio = true
                    let now = ProcessInfo.processInfo.systemUptime
                    wordHighlightLog.debug("first playback connection_to_pcm=\(firstPCM - started, privacy: .public) pcm_to_queue=\(now - firstPCM, privacy: .public)")
                }
            }

            @MainActor func scheduleVoiceboxStart(for bytes: Data, firstPCM: TimeInterval) {
                guard var initial = initialSilence else { return }
                _ = initial.append(bytes)
                initialSilence = initial.reachedSpeech ? nil : initial
                if let openingRange, initial.reachedSpeech {
                    let onset = initial.leadingSilence
                    wordHighlight?.setOpeningWord(TimedWord(range: openingRange, start: onset, end: onset + 0.45), keepForHandoff: true)
                }
                let deadline = firstPCM + Self.voiceboxHighlightLead(after: firstPCM - started,
                                                                    leadingSilence: initial.leadingSilence,
                                                                    anchoredOpening: openingRange != nil)
                guard deadline < releaseAt else { return }
                releaseAt = deadline
                let delay = deadline - ProcessInfo.processInfo.systemUptime
                // A silent first packet can play immediately. Keep listening for the first voiced frame.
                if releasePlayback == nil && delay <= 0 { return }
                player.holdInitialPlayback()
                releasePlayback?.cancel()
                releasePlayback = Task {
                    do {
                        if delay > 0 { try await Task.sleep(for: .seconds(delay)) }
                        try Task.checkCancellation()
                        guard generation == token else { return }
                        initialSilence = nil
                        try player.releaseInitialPlayback()
                        reportPlayback()
                    } catch is CancellationError {
                        return
                    } catch {
                        guard generation == token else { return }
                        readingFailed(error)
                    }
                }
            }

            do {
                if reused == nil && prepared == nil { try await connection.start(voice: route.voice) }
                guard currentRequest() else { return }
                phase = .generating
                // Once the service is verified, overlap output setup with the first request.
                if openingRange != nil || connection is RealtimeSpeech {
                    Task { @MainActor in
                        guard generation == token, phase == .generating else { return }
                        player.prepareStreamingOutput()
                    }
                }
                var offset = 0
                for segment in ReadingText.segments(request.text) {
                    // Authentication and earlier segments may have suspended for seconds.
                    guard currentRequest(), refreshSelectionPermission() else { return }
                    let textOffset = offset
                    offset += segment.utf16.count
                    guard segment.contains(where: { !$0.isWhitespace }) else { continue }
                    let input = wordHighlight?.input(for: segment, offset: textOffset, playhead: player.availableDuration)
                    defer { input?.finish() }
                    try await connection.speak(segment) { bytes in
                        guard self.generation == token else { throw CancellationError() }
                        input?.yield(bytes)
                        let firstPacket = firstPCM == nil && !bytes.isEmpty
                        if !bytes.isEmpty {
                            if firstPacket { firstPCM = ProcessInfo.processInfo.systemUptime }
                            if let firstPCM { scheduleVoiceboxStart(for: bytes, firstPCM: firstPCM) }
                        }
                        try self.player.append(bytes)
                        // Use the start of the audio already queued for playback.
                        if firstPacket, anchorFromPCM, wordHighlight != nil {
                            pcmOpening = OpeningWordTiming(text: request.text)
                        }
                        if let opening = pcmOpening?.append(bytes) {
                            wordHighlight?.setOpeningWord(opening, keepForHandoff: true)
                            pcmOpening = nil
                        }
                        reportPlayback()
                    }
                }
                guard currentRequest(), refreshSelectionPermission() else { return }
                markPrepared(route)
                wordHighlight?.finishInput()
                try player.seal()
                reportPlayback()
                updatePlaybackStatus()
                recording = player.recording
                generatingRequest = nil
                if canSave, case .openAI = route {
                    completeSetup()
                    if let cloud = connection as? RealtimeSpeech, !Task.isCancelled {
                        returned = idleRealtime.keep(cloud, version: version)
                    }
                }
            } catch {
                guard currentRequest(), refreshSelectionPermission() else { return }
                timing?.reportFailure()
                readingFailed(error)
            }
        }
    }

    private func readingFailed(_ error: Error) {
        if case LocalSpeechError.voiceboxNotReady = error { voiceboxModels.invalidateReadiness() }
        let outputFailed = error is SpeechPlayer.OutputFailure
        if outputFailed, player.sealed, player.hasAudio {
            // seal() can fail starting the device after validating the last buffer.
            recording = player.recording
            generatingRequest = nil
            player.pauseAfterOutputFailure()
            updatePlaybackStatus()
            notice = Notice(error)
            onReadingError?()
            return
        }
        let request = generatingRequest
        if player.sealed { recording = nil }
        stop()
        if outputFailed || error is RetryableSpeechError && speechSource == .openAI ||
            error is LocalSpeechError && speechSource == .local { retryRequest = request }
        phase = .interrupted
        notice = Notice(error)
        onReadingError?()
    }

    func seek(to seconds: TimeInterval) {
        guard player.hasAudio else { return }
        if !player.paused && !player.atEnd && seconds.isFinite && seconds < player.availableDuration {
            stopPreview()
        }
        if seconds.isFinite { wordHighlight?.playbackJumped() }
        do {
            try player.seek(to: seconds)
            updatePlaybackStatus()
        } catch { readingFailed(error) }
    }

    func togglePause() {
        guard busy || player.atEnd else { return }
        if player.paused || player.atEnd { stopPreview() }
        if player.atEnd { wordHighlight?.playbackJumped(fromStart: true) }
        do {
            try player.togglePause()
            updatePlaybackStatus()
        } catch { readingFailed(error) }
    }

    func replayFromStart() {
        guard player.hasAudio else { return }
        cancelPendingReading()
        stopPreview()
        wordHighlight?.playbackJumped(fromStart: true)
        do {
            try player.seek(to: 0)
            if player.paused { try player.togglePause() }
            updatePlaybackStatus()
        } catch { readingFailed(error) }
    }

    private func updatePlaybackStatus() {
        if !player.paused && notice?.outputFailed == true { notice = nil }
        if player.atEnd { phase = .finished }
        else if player.hasAudio { phase = .playing }
        paused = busy && player.paused
    }

    func stop(keepingCompleteAudio: Bool = false) {
        cancelPendingReading()
        selectionVersion = UUID()
        generation = UUID()
        job?.cancel()
        job = nil
        generatingRequest = nil
        if notice?.outputFailed == true { notice = nil }
        retryRequest = nil
        if !keepingCompleteAudio || !player.sealed {
            wordHighlight?.cancel()
            wordHighlight = nil
        }
        player.stop(keepingCompleteAudio: keepingCompleteAudio)
        paused = false
        phase = excerpt.isEmpty ? .idle : .stopped
    }

    func refreshKey() {
        guard speechSource == .openAI, !needsSpeechSourceChoice else { return }
        do { hasKey = try readKey() != nil }
        catch {
            hasKey = false
            notice = Notice(error)
        }
    }

    func storeKey(_ input: String) throws {
        let key = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty, key.utf8.allSatisfy({ (33...126).contains($0) }) else {
            throw ReadError("Enter a valid API key without spaces or line breaks.")
        }
        try ProjectKey.save(key)
        idleRealtime.discard()
        stopPreview()
        previewStates = [:]
        hasKey = true
        if notice?.destination == .apiKey { notice = nil }
    }

    func removeKey() throws {
        try ProjectKey.remove()
        idleRealtime.discard()
        hasKey = false
        stopPreview()
        previewStates = [:]
        retryRequest = nil
        if notice?.destination == .apiKey { notice = nil }
        if busy { stop() }
    }

    func playSetupSample() {
        guard setupStep == .sample else { return }
        preview(.setup, model: model, sampleText: setupSample)
    }

    func completeSetup() {
        guard setupStep == .sample else { return }
        setupCompleted = true
        UserDefaults.standard.set(true, forKey: Self.setupPreference)
    }

    func preview(_ kind: PreviewKind, model candidate: String, sampleText: String? = nil) {
        guard installer == nil, !busy, !previewing else { return }
        let candidate = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
        guard speechSource == .local || !candidate.isEmpty else {
            previewStates[kind] = .failed(Notice("Enter a model ID."))
            return
        }
        let route: SpeechRoute
        do {
            route = try speechRoute(model: candidate)
        } catch {
            previewStates[kind] = .failed(Notice(error))
            return
        }
        startPreview(kind, route: route, cloudModel: speechSource == .openAI ? candidate : nil, sampleText: sampleText)
    }

    func previewLocalModel(_ model: LocalSpeechModel, voice: LocalSpeechVoice) {
        guard canChangeLocalModel, !deletingLocalModel(model.id, in: localModels),
              localModels.model(model.id) == model, model.voices.contains(voice) else { return }
        startPreview(.voice, route: .local(localProvider, localPort, model, voice))
    }

    private func startPreview(_ kind: PreviewKind, route: SpeechRoute, cloudModel: String? = nil,
                              sampleText: String? = nil) {
        cancelPendingReading()
        previewGeneration = UUID()
        activePreview = kind
        previewStates[kind] = .generating
        let token = previewGeneration
        let passage = sampleText ?? previewText(for: route)
        previewJob = Task {
            do {
                if case let .local(provider, port, model, voice) = route {
                    try await localServices.ensure(provider, port: port)
                    try await localModels.ensureCatalog(for: model.id)
                    guard previewGeneration == token, localModels.model(model.id) == model,
                          model.voices.contains(voice) else { throw LocalSpeechError.missingModel }
                    await modelTask?.value
                    try Task.checkCancellation()
                }
                let connection = speechConnection(for: route)
                defer { connection.close() }
                try await connection.start(voice: route.voice)
                guard previewGeneration == token else { return }
                if case let .local(_, _, model, voice) = route {
                    try await localModels.ensureCatalog(for: model.id)
                    try await localModels.waitForVoicebox(modelID: model.id)
                    guard previewGeneration == token, localModels.model(model.id) == model,
                          model.voices.contains(voice) else { throw LocalSpeechError.missingModel }
                }
                // A failed or incomplete preview never replaces the working model.
                var sample = Data()
                try await connection.speak(passage) { bytes in
                    guard bytes.count <= 2_880_000 - sample.count else { throw LocalSpeechError.invalidAudio }
                    sample.append(bytes)
                }
                guard previewGeneration == token else { return }
                markPrepared(route)
                try samplePlayer.append(sample)
                try samplePlayer.seal()
                if kind == .model, let candidate = cloudModel {
                    model = candidate
                    UserDefaults.standard.set(candidate, forKey: "model")
                    clearPreviewFeedback(.voice)
                    if notice?.destination == .model { notice = nil }
                }
                previewStates[kind] = .playing
            } catch {
                guard previewGeneration == token else { return }
                if case LocalSpeechError.voiceboxNotReady = error { voiceboxModels.invalidateReadiness() }
                finishPreview(.failed(Notice(error)))
            }
        }
    }

    private func previewText(for route: SpeechRoute) -> String {
        switch route {
        case .openAI: "This is a short voice preview. 这是朗读试听。日本語の音声サンプルです。"
        case let .local(_, _, model, voice): model.previewText(for: voice)
        }
    }

    func restoreDefaultModel() {
        model = SpeechConfiguration.defaultModel
        UserDefaults.standard.removeObject(forKey: "model")
        clearPreviewFeedback(.model)
        clearPreviewFeedback(.voice)
        if notice?.destination == .model { notice = nil }
    }

    func canResetModel(_ draft: String) -> Bool {
        let defaultModel = SpeechConfiguration.defaultModel
        return model != defaultModel || draft.trimmingCharacters(in: .whitespacesAndNewlines) != defaultModel
    }

    func stopPreview() {
        finishPreview(.stopped)
    }

    func clearPreviewFeedback(_ kind: PreviewKind) {
        if activePreview != kind, previewStates[kind] != nil { previewStates[kind] = nil }
    }

    func closeSettingsPreview() {
        if activePreview != .setup { stopPreview() }
        clearPreviewFeedback(.voice)
        clearPreviewFeedback(.model)
    }

    private func finishPreview(_ result: PreviewState) {
        guard let kind = activePreview else { return }
        activePreview = nil
        previewGeneration = UUID()
        previewJob?.cancel()
        previewJob = nil
        samplePlayer.stop()
        previewStates[kind] = result
    }

    func chooseFolder() {
        let panel = NSOpenPanel()
        panel.title = text("Choose Audio Folder")
        panel.prompt = text("Choose")
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.directoryURL = folder
        NSApp.activate()
        if panel.runModal() == .OK, let url = panel.url {
            setFolder(url)
        }
    }

    private func setFolder(_ url: URL) {
        folder = url
        UserDefaults.standard.set(url.path, forKey: "audioFolder")
    }

    func openFolder(onError: (LocalizedStringResource) -> Void) {
        if folder == nil { chooseFolder() }
        guard let folder else { return }
        guard !NSWorkspace.shared.open(folder) else { return }
        onError("Could not open the audio folder. Choose another folder.")
    }

    func probeMP3Encoder() async -> MP3ExportError? {
        let encoder = locateEncoder()
        return await Task.detached(priority: .utility) {
            Recording.probeMP3Encoder(encoder)
        }.value
    }

    func export(choosingLocation: Bool = false) {
        guard !exporting, let recording else { return }
        guard let encoder = locateEncoder() else {
            exportResult = .failed(.encoderUnavailable)
            onExportFeedback?()
            return
        }
        exportingRecording = recording
        let name = Recording.suggestedMP3Name(prefix: text("Reading"))
        let target: (file: URL, rememberFolder: Bool, replacingExisting: Bool)
        if !choosingLocation, let folder {
            target = (folder.appendingPathComponent(name), false, false)
        } else {
            let panel = NSSavePanel()
            panel.title = text("Save MP3")
            panel.prompt = text("Save")
            panel.allowedContentTypes = [.mp3]
            panel.canCreateDirectories = true
            panel.isExtensionHidden = false
            panel.directoryURL = folder
            panel.nameFieldStringValue = name
            let remember = NSButton(checkboxWithTitle: text("Use as the default save location"), target: nil, action: nil)
            remember.state = folder == nil ? .on : .off
            remember.sizeToFit()
            panel.accessoryView = remember
            NSApp.activate()
            guard panel.runModal() == .OK, let file = panel.url else {
                exportingRecording = nil
                if self.recording === recording { onExportFeedback?() }
                return
            }
            // The save panel asks before replacing an existing file.
            target = (file, remember.state == .on, FileManager.default.fileExists(atPath: file.path))
        }
        if self.recording === recording { exportResult = nil }
        Task {
            defer {
                exportingRecording = nil
                if self.recording === recording { onExportFeedback?() }
            }
            let result: ExportResult
            do {
                if installer != nil, Self.containsAudioFolder(target.file.deletingLastPathComponent(),
                                                               in: LocalRuntime.directory(localProvider)) {
                    throw MP3ExportError.destinationUnavailable
                }
                let file = try await Task.detached(priority: .utility) {
                    try recording.export(to: target.file, replacingExisting: target.replacingExisting, encoder: encoder)
                }.value
                if target.rememberFolder { setFolder(file.deletingLastPathComponent()) }
                result = .saved(file)
            } catch let error as MP3ExportError {
                result = .failed(error)
            } catch {
                result = .failed(.encodingFailed)
            }
            if self.recording === recording { exportResult = result }
        }
    }

    func revealSavedFile() {
        guard let file = savedFile else { return }
        guard FileManager.default.fileExists(atPath: file.path) else {
            exportResult = .failed(.savedFileMissing)
            return
        }
        NSWorkspace.shared.activateFileViewerSelecting([file])
    }
}

@MainActor
private final class MiniPlayerHost: NSHostingView<MiniPlayer> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

@MainActor
private final class MiniPlayerPanel: NSPanel {
    private let reader: Reader
    private var pointerX: CGFloat?

    init(reader: Reader) {
        self.reader = reader
        super.init(contentRect: NSRect(x: 0, y: 0, width: MiniPlayer.width, height: MiniPlayer.height),
                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        title = reader.text("Read Text Player")
        isFloatingPanel = true
        becomesKeyOnlyIfNeeded = true
        hidesOnDeactivate = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        animationBehavior = .none
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func orderOut(_ sender: Any?) {
        super.orderOut(sender)
        contentView = nil
        pointerX = nil
    }

    func show(below button: NSStatusBarButton) {
        guard let anchorWindow = button.window, let screen = anchorWindow.screen, anchorWindow.isVisible else {
            orderOut(nil)
            return
        }
        let anchor = anchorWindow.convertToScreen(button.convert(button.bounds, to: nil))
        let bounds = screen.visibleFrame
        let panelWidth = MiniPlayer.width
        let panelHeight = MiniPlayer.height
        let leadingWidth: CGFloat = 66
        let x = min(max(anchor.midX - leadingWidth, bounds.minX + 8), bounds.maxX - panelWidth - 8)
        let y = max(bounds.minY, min(anchor.minY, bounds.maxY) - panelHeight - 2)
        let tip = min(max(anchor.midX - x, 15), panelWidth - 15)
        if pointerX != tip {
            contentView = MiniPlayerHost(rootView: MiniPlayer(reader: reader, pointerX: tip))
            pointerX = tip
        }
        let placement = NSRect(x: x, y: y, width: panelWidth, height: panelHeight)
        if frame != placement { setFrame(placement, display: isVisible) }
        if !isVisible { orderFrontRegardless() }
    }
}

@MainActor
final class ReadTextDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, NSPopoverDelegate {
    private enum StatusHighlight { case none, working, reading }
    private static let waveformFrameCount = 32

    private let reader = Reader()
    private let popup = NSPopover()
    private let settingsNavigation = SettingsNavigation()
    private var item: NSStatusItem?
    private var settingsWindow: NSWindow?
    private var miniPlayer: MiniPlayerPanel?
    private var menuSelectionSource: NSRunningApplication?
    private var playbackObservation: AnyCancellable?
    private var languageObservation: AnyCancellable?
    private var displayOptionsObservation: AnyCancellable?
    private var waveformTimer: Timer?
    private var waveformFrame = 0
    private lazy var lightWaveformFrames = Self.waveformFrames(dark: false)
    private lazy var darkWaveformFrames = Self.waveformFrames(dark: true)
    private let hosting = NSHostingController(rootView: AnyView(EmptyView()))

    func applicationDidFinishLaunching(_ notification: Notification) {
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = item?.button {
            button.target = self
            button.action = #selector(toggleMenu)
            if let window = button.window {
                NotificationCenter.default.addObserver(self, selector: #selector(statusItemMoved(_:)),
                                                       name: NSWindow.didMoveNotification, object: window)
            }
        }
        popup.behavior = .transient
        popup.delegate = self
        hosting.sizingOptions = [.preferredContentSize]
        popup.contentViewController = hosting
        installMainMenu()
        reader.onReadingError = { [weak self] in
            guard let self, !self.popup.isShown else { return }
            self.toggleMenu()
        }
        reader.onOpeningPermission = { [weak self] in
            self?.popup.performClose(nil)
        }
        reader.onExportFeedback = { [weak self] in self?.showMenu() }
        reader.onRecordingShortcut = { [weak self] shortcut in
            guard let window = self?.settingsWindow, window.isKeyWindow, NSApp.isActive,
                  let recorder = window.firstResponder as? RecorderButton else { return false }
            return recorder.recordIfActive(shortcut)
        }
        reader.install { [weak self] in
            guard let self else { return }
            self.read(from: self.reader.selectionSource())
        }
        playbackObservation = reader.$phase.combineLatest(reader.$paused, reader.$capturing, reader.$preparingReading)
            .removeDuplicates { $0.0 == $1.0 && $0.1 == $1.1 && $0.2 == $1.2 && $0.3 == $1.3 }
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.updatePlaybackControls() }
        languageObservation = reader.$language.removeDuplicates().dropFirst()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.updateLanguage() }
        displayOptionsObservation = NSWorkspace.shared.notificationCenter
            .publisher(for: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.updatePlaybackControls() }
        updatePlaybackControls()
        if reader.needsSpeechSourceChoice { openSettings(at: .readingSource) }
        else if reader.setupStep != nil { showMenu() }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showMenu()
        return false
    }

    func applicationWillTerminate(_ notification: Notification) {
        playbackObservation = nil
        languageObservation = nil
        displayOptionsObservation = nil
        stopWaveform()
        NotificationCenter.default.removeObserver(self, name: NSWindow.didMoveNotification, object: nil)
        miniPlayer?.orderOut(nil)
        reader.tearDown()
    }

    func applicationDidChangeScreenParameters(_ notification: Notification) {
        updateMiniPlayer()
    }

    @objc private func statusItemMoved(_ notification: Notification) {
        updateMiniPlayer()
    }

    func popoverDidClose(_ notification: Notification) {
        guard !popup.isShown else { return }
        hosting.rootView = AnyView(EmptyView())
        menuSelectionSource = nil
        updateMiniPlayer()
    }

    private func updatePlaybackControls() {
        guard let button = item?.button else { return }
        let label: String
        let highlight: StatusHighlight
        if reader.phase == .playing {
            label = reader.text(reader.paused ? "Read Text, paused" : "Read Text, reading")
            highlight = reader.paused ? .none : .reading
        } else if reader.capturing || reader.preparingReading || reader.phase == .connecting || reader.phase == .generating {
            let status = reader.text(reader.preparingReading ? "Preparing to read…" : reader.capturing ? "Reading the selection…" : reader.phaseTitle)
            label = reader.text("Read Text, \(status)")
            highlight = .working
        } else {
            label = "Read Text"
            highlight = .none
        }
        button.setAccessibilityLabel(label)
        button.toolTip = label
        updateStatusImage(on: button, highlight: highlight)
        updateMiniPlayer()
    }

    private func updateStatusImage(on button: NSStatusBarButton, highlight: StatusHighlight) {
        if highlight == .reading && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            guard waveformTimer == nil else { return }
            button.image = waveformImage(for: button)
            let timer = Timer(timeInterval: 1.0 / 14.0, repeats: true) { [weak self, weak button] _ in
                MainActor.assumeIsolated {
                    guard let self, let button, self.reader.phase == .playing, !self.reader.paused,
                          !self.reader.player.waitingForAudio else { return }
                    self.waveformFrame = (self.waveformFrame + 1) % Self.waveformFrameCount
                    button.image = self.waveformImage(for: button)
                }
            }
            waveformTimer = timer
            RunLoop.main.add(timer, forMode: .common)
        } else {
            stopWaveform()
            if highlight == .none {
                let icon = NSImage(systemSymbolName: "waveform", accessibilityDescription: nil)
                icon?.isTemplate = true
                button.image = icon
            } else {
                let dark = button.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                button.image = Self.highlightedStatusImage(highlight: highlight, dark: dark)
            }
        }
    }

    private func stopWaveform() {
        waveformTimer?.invalidate()
        waveformTimer = nil
        waveformFrame = 0
    }

    private func waveformImage(for button: NSStatusBarButton) -> NSImage {
        let dark = button.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let frames = dark ? darkWaveformFrames : lightWaveformFrames
        return frames[waveformFrame]
    }

    private static func waveformFrames(dark: Bool) -> [NSImage] {
        (0..<waveformFrameCount).map { highlightedStatusImage(highlight: .reading, dark: dark, frame: $0) }
    }

    private static func highlightedStatusImage(highlight: StatusHighlight, dark: Bool, frame: Int? = nil) -> NSImage {
        let fill = dark ? NSColor(srgbRed: 0.125, green: 0.29, blue: 0.47, alpha: 1)
                        : NSColor(srgbRed: 0.85, green: 0.92, blue: 1, alpha: 1)
        let ink = dark ? NSColor(srgbRed: 0.61, green: 0.8, blue: 1, alpha: 1)
                       : NSColor(srgbRed: 0.075, green: 0.35, blue: 0.71, alpha: 1)
        let configuration = NSImage.SymbolConfiguration(pointSize: 14, weight: .medium)
            .applying(NSImage.SymbolConfiguration(paletteColors: [ink]))
        let icon = frame == nil ? NSImage(systemSymbolName: "waveform", accessibilityDescription: nil)?
            .withSymbolConfiguration(configuration) : nil
        icon?.isTemplate = false
        return NSImage(size: NSSize(width: 28, height: 23), flipped: false) { rect in
            fill.withAlphaComponent(highlight == .working ? 0.55 : 1).setFill()
            NSBezierPath(roundedRect: rect, xRadius: 5, yRadius: 5).fill()
            if let frame {
                ink.setStroke()
                waveformPath(in: rect, frame: frame).stroke()
            } else if let icon {
                let origin = NSPoint(x: rect.midX - icon.size.width / 2, y: rect.midY - icon.size.height / 2)
                icon.draw(at: origin, from: .zero, operation: .sourceOver, fraction: 1)
            }
            if highlight == .working {
                ink.setFill()
                NSBezierPath(ovalIn: NSRect(x: rect.maxX - 7, y: rect.maxY - 7, width: 4, height: 4)).fill()
            }
            return true
        }
    }

    private static func waveformPath(in rect: NSRect, frame: Int) -> NSBezierPath {
        let bars: [(height: CGFloat, travel: CGFloat)] = [
            (3.1, 1.4), (8.4, 2.2), (13.2, 2.4), (5.4, 2.1), (9.6, 2.2), (3.1, 1.4)
        ]
        let phase = 2 * Double.pi * Double(frame) / Double(waveformFrameCount)
        let path = NSBezierPath()
        path.lineWidth = 1.5
        path.lineCapStyle = .round
        for (index, bar) in bars.enumerated() {
            let offset = Double(index)
            let wave = sin(3 * phase + 1.31 * offset) * 0.68 + sin(2 * phase - 0.86 * offset) * 0.32
            let halfHeight = (bar.height + bar.travel * CGFloat(wave)) / 2
            let x = rect.midX + (CGFloat(index) - 2.5) * 3
            path.move(to: NSPoint(x: x, y: rect.midY - halfHeight))
            path.line(to: NSPoint(x: x, y: rect.midY + halfHeight))
        }
        return path
    }

    private func updateMiniPlayer() {
        guard reader.phase == .playing, !popup.isShown, let button = item?.button else {
            miniPlayer?.orderOut(nil)
            return
        }
        if miniPlayer == nil { miniPlayer = MiniPlayerPanel(reader: reader) }
        miniPlayer?.show(below: button)
    }

    @objc private func toggleMenu() {
        if popup.isShown {
            popup.performClose(nil)
        } else {
            showMenu()
            reader.prepareCloudReading()
        }
    }

    private func showMenu() {
        guard !popup.isShown, let button = item?.button else { return }
        menuSelectionSource = reader.selectionSource()
        miniPlayer?.orderOut(nil)
        reader.refreshSelectionPermission()
        hosting.rootView = menuView()
        popup.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        if reader.setupStep == .connection { enablePanelInput() }
    }

    private func read(from source: NSRunningApplication?) {
        reader.readSelection(from: source) { [weak self] in self?.popup.performClose(nil) }
    }

    private func menuView() -> AnyView {
        AnyView(MenuPanel(reader: reader, read: { [weak self] in
            guard let self else { return }
            self.read(from: self.menuSelectionSource)
        }, settings: { [weak self] destination in
            self?.openSettings(at: destination)
        }))
    }

    @objc private func showSettings() {
        openSettings(at: nil)
    }

    private func openSettings(at destination: SettingsDestination?) {
        popup.performClose(nil)
        reader.refreshSelectionPermission()
        let window: NSWindow
        if let existing = settingsWindow {
            window = existing
        } else {
            let controller = NSHostingController(rootView: SettingsPanel(reader: reader, navigation: settingsNavigation,
                                                                        mlxModels: reader.mlxModels,
                                                                        voiceboxModels: reader.voiceboxModels))
            controller.sizingOptions = []
            window = NSWindow(contentViewController: controller)
            window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            window.title = reader.text("Read Text Settings")
            window.isReleasedWhenClosed = false
            window.delegate = self
            window.contentMinSize = NSSize(width: 450, height: 340)
            let screenHeight = item?.button?.window?.screen?.visibleFrame.height ?? 670
            window.setContentSize(NSSize(width: 570, height: min(620, max(340, screenHeight - 50))))
            if !window.setFrameUsingName("ReadTextSettings") { window.center() }
            window.setFrameAutosaveName("ReadTextSettings")
            settingsWindow = window
        }
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
        settingsNavigation.destination = destination
    }

    func windowDidBecomeKey(_ notification: Notification) {
        reader.refreshSelectionPermission()
    }

    func windowDidResignKey(_ notification: Notification) {
        (settingsWindow?.firstResponder as? RecorderButton)?.endRecording()
    }

    func windowWillClose(_ notification: Notification) {
        reader.closeSettingsPreview()
        settingsNavigation.destination = nil
        settingsWindow = nil
    }

    private func enablePanelInput() {
        // Keep the status-item anchor while allowing the panel to receive keyboard input.
        NSApp.activate()
        hosting.view.window?.makeKey()
        Task { @MainActor [weak self] in
            guard let self, self.popup.isShown else { return }
            self.hosting.view.window?.makeKey()
        }
    }

    private func updateLanguage() {
        settingsWindow?.title = reader.text("Read Text Settings")
        miniPlayer?.title = reader.text("Read Text Player")
        installMainMenu()
        updatePlaybackControls()
    }

    private func installMainMenu() {
        let main = NSMenu()
        let appItem = NSMenuItem(title: "Read Text", action: nil, keyEquivalent: "")
        let appMenu = NSMenu(title: "Read Text")
        let settings = appMenu.addItem(withTitle: reader.text("Settings…"), action: #selector(showSettings), keyEquivalent: ",")
        settings.target = self
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: reader.text("Quit Read Text"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        main.addItem(appItem)
        main.setSubmenu(appMenu, for: appItem)
        let fileTitle = reader.text("File")
        let fileItem = NSMenuItem(title: fileTitle, action: nil, keyEquivalent: "")
        let file = NSMenu(title: fileTitle)
        file.addItem(withTitle: reader.text("Close Window"), action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        main.addItem(fileItem)
        main.setSubmenu(file, for: fileItem)
        let editTitle = reader.text("Edit")
        let editItem = NSMenuItem(title: editTitle, action: nil, keyEquivalent: "")
        let edit = NSMenu(title: editTitle)
        edit.addItem(withTitle: reader.text("Cut"), action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: reader.text("Copy"), action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: reader.text("Paste"), action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: reader.text("Select All"), action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        main.addItem(editItem)
        main.setSubmenu(edit, for: editItem)
        NSApp.mainMenu = main
    }
}

#if !READTEXT_CHECKS
@main
#endif
enum ReadTextMain {
    @MainActor
    static func main() {
        let app = NSApplication.shared
        let delegate = ReadTextDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        withExtendedLifetime(delegate) { app.run() }
    }
}
