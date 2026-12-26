import AppKit
import Carbon
import SwiftUI

struct MenuPanel: View {
    @ObservedObject var reader: Reader
    let read: () -> Void
    let settings: (SettingsDestination?) -> Void
    @State private var update = AppUpdate.idle

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label(reader.text(showsReadingResult ? reader.phaseTitle : "Reading"), systemImage: "waveform")
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
                if !reader.needsSpeechSourceChoice {
                    Spacer(minLength: 8)
                    ProviderMenu(reader: reader, mlx: reader.mlxModels, voicebox: reader.voiceboxModels,
                                 settings: settings)
                        .fixedSize()
                        .task {
                            if !reader.preparingReading { await reader.refreshLocalStatus() }
                        }
                }
            }

            if reader.preparingReading {
                HStack {
                    ProgressView().controlSize(.small).accessibilityHidden(true)
                    Text(reader.text("Preparing to read…")).font(.callout)
                    Spacer()
                    Button(reader.text("Cancel"), action: reader.cancelPendingReading)
                }
            }

            if reader.needsSpeechSourceChoice {
                Button(reader.text("Choose a Reading Source")) { settings(.readingSource) }
                    .buttonStyle(.borderedProminent)
            } else if let step = reader.setupStep, !showsPlayer, !reader.canRetryReading {
                SetupPanel(reader: reader, step: step, changeKey: { settings(.apiKey) })
            } else {
                playerPanel
            }
            if let notice = reader.notice {
                Text(reader.text(notice.message))
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if let destination = notice.destination {
                    Button(reader.text(destination.actionTitle)) { settings(destination) }
                        .buttonStyle(.borderedProminent)
                }
            }
            if reader.canRetryReading {
                Button(reader.text("Retry This Passage"), systemImage: "arrow.clockwise", action: reader.retryReading)
                    .buttonStyle(.borderedProminent)
                Text(reader.text("Start reading again from the beginning of the selection."))
                    .font(.callout).foregroundStyle(.secondary)
            }
            if !showsReadingResult && offersReadAction {
                if showsPlayer || reader.canRetryReading || reader.notice?.destination != nil {
                    readButton.buttonStyle(.plain)
                } else {
                    readButton.buttonStyle(.borderedProminent)
                }
            }
            if reader.busy || reader.canSave || reader.exporting || reader.exportResult != nil {
                Divider()
                MP3Panel(reader: reader)
            }
            Divider()
            updateRow
            HStack {
                Button(reader.text("Settings"), systemImage: "gearshape") { settings(nil) }
                Spacer()
                Button(reader.text("Quit Read Text"), systemImage: "power") { NSApp.terminate(nil) }
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
        }
        .padding(16)
        .frame(width: 340)
    }

    @ViewBuilder
    private var updateRow: some View {
        switch update {
        case .idle:
            Button(reader.text("Check for Updates…"), systemImage: "arrow.triangle.2.circlepath") {
                update = .checking
            }
            .buttonStyle(.plain)
        case .checking:
            HStack {
                ProgressView().controlSize(.small).accessibilityHidden(true)
                Text(reader.text("Checking for updates…"))
            }
            .font(.callout)
            .task {
                let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
                let result = await AppUpdate.check(current: version)
                if !Task.isCancelled { update = result }
            }
        case .upToDate(let current):
            Label(reader.text("Read Text \(current) is up to date."), systemImage: "checkmark.circle")
                .font(.callout).foregroundStyle(.secondary)
        case .available(let current, let latest, let page):
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(reader.text("Read Text \(latest) is available.")).font(.callout.weight(.medium))
                    Text(reader.text("Installed version \(current)")).font(.caption).foregroundStyle(.secondary)
                }
                .fixedSize(horizontal: false, vertical: true)
                Spacer()
                Link(reader.text("View Release"), destination: page).fixedSize()
            }
        case .failed:
            HStack {
                // Keep retry away from the release link in case of a quick second click.
                Button(reader.text("Check Again")) { update = .checking }.fixedSize()
                Spacer()
                Text(reader.text("Could not check for updates.")).font(.callout)
            }
        }
    }

    private var showsReadingResult: Bool {
        reader.phase == .finished || (reader.phase == .stopped && reader.canReplay)
    }
    private var showsPlayer: Bool { reader.busy || showsReadingResult }
    private var offersReadAction: Bool {
        reader.installStep == nil && reader.hasSpeechSource && reader.hasSelectionPermission &&
        (reader.setupStep == nil || showsPlayer || reader.canRetryReading)
    }

    @ViewBuilder
    private var playerPanel: some View {
        if !reader.excerpt.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                if let source = reader.sourceName {
                    sourceLabel(source)
                }
                Text(reader.excerpt).lineLimit(2).fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        if reader.busy || reader.phase == .finished {
            PlaybackProgress(reader: reader)
        }
        if showsReadingResult {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) { resultActions }
                VStack(alignment: .leading, spacing: 6) { resultActions }
            }
        } else if reader.busy {
            HStack {
                if reader.phase == .playing || reader.paused {
                    Button(reader.text(reader.paused ? "Resume" : "Pause"), systemImage: reader.paused ? "play.fill" : "pause.fill",
                           action: reader.togglePause)
                        .buttonStyle(.borderedProminent)
                }
                if reader.paused && reader.canReplay && reader.notice?.outputFailed == true {
                    Button(reader.text("Replay"), systemImage: "arrow.counterclockwise", action: reader.replayFromStart)
                }
                Button(reader.text(reader.canReplay ? "Stop" : "Cancel Reading"), systemImage: "stop.fill") {
                    reader.stop(keepingCompleteAudio: true)
                }
            }
        } else if !reader.preparingReading {
            Text(reader.text(reader.phase.title)).font(.callout.weight(reader.phase == .idle ? .regular : .semibold))
                .foregroundStyle(reader.phase == .idle ? .secondary : .primary)
        }
    }

    @ViewBuilder
    private var resultActions: some View {
        if offersReadAction {
            if reader.savedFile != nil {
                readButton.buttonStyle(.bordered)
            } else {
                readButton.buttonStyle(.borderedProminent)
            }
        }
        if reader.canReplay {
            Button(reader.text("Replay"), systemImage: "play.fill", action: reader.replayFromStart)
                .buttonStyle(.plain)
                .fixedSize()
                .padding(.horizontal, 4)
        }
    }

    private func sourceLabel(_ source: String) -> some View {
        Text(source).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            .accessibilityLabel(reader.text("Source: \(source)"))
    }

    private var readButton: some View {
        let title: LocalizedStringResource = reader.phase == .idle ? "Read Selection" : "Read New Selection"
        return Button(action: read) {
            HStack {
                Label(reader.text(title), systemImage: "text.cursor")
                    .fixedSize(horizontal: false, vertical: true)
                Spacer()
                if let shortcut = reader.shortcutLabels[.read] {
                    Text(shortcut).fixedSize()
                }
            }
            .contentShape(Rectangle())
        }
    }
}

// Use native menu subtitles so the model and voice stay on one line below each provider.
struct ProviderMenu: NSViewRepresentable {
    @ObservedObject var reader: Reader
    @ObservedObject var mlx: LocalModelLibrary
    @ObservedObject var voicebox: LocalModelLibrary
    let settings: (SettingsDestination?) -> Void

    private static let choices: [LocalSpeechProvider?] = [nil, .mlxAudio, .voicebox]

    @MainActor
    final class Coordinator: NSObject {
        let reader: Reader
        let settings: (SettingsDestination?) -> Void

        init(reader: Reader, settings: @escaping (SettingsDestination?) -> Void) {
            self.reader = reader
            self.settings = settings
        }

        @objc func choose(_ item: NSMenuItem) {
            guard reader.canSwitchProvider, ProviderMenu.choices.indices.contains(item.tag) else { return }
            if let provider = ProviderMenu.choices[item.tag] {
                reader.selectProvider(.local, local: provider)
            } else {
                reader.selectProvider(.openAI)
                if !reader.hasKey { settings(.apiKey) }
            }
        }

        @objc func manage() { settings(.readingSource) }
    }

    func makeCoordinator() -> Coordinator { Coordinator(reader: reader, settings: settings) }

    func makeNSView(context: Context) -> NSPopUpButton {
        let button = NSPopUpButton(frame: .zero, pullsDown: true)
        button.usesItemFromMenu = true
        button.autoenablesItems = false
        button.imagePosition = .imageLeading
        let menu = NSMenu()
        menu.autoenablesItems = false
        // Pull-down buttons reserve the first item for the closed button.
        menu.addItem(withTitle: "", action: nil, keyEquivalent: "")
        for (index, provider) in Self.choices.enumerated() {
            let item = menu.addItem(withTitle: provider?.label ?? "OpenAI", action: #selector(Coordinator.choose(_:)), keyEquivalent: "")
            item.tag = index
            item.target = context.coordinator
        }
        menu.addItem(.separator())
        menu.addItem(withTitle: "", action: #selector(Coordinator.manage), keyEquivalent: "").target = context.coordinator
        button.menu = menu
        return button
    }

    func updateNSView(_ button: NSPopUpButton, context: Context) {
        let selected = reader.speechSource == .local ? reader.localProvider : nil
        let name = selected?.label ?? "OpenAI"
        let (color, state) = status
        let detail = reader.text(state)
        let hint = !reader.canSwitchProvider && reader.busy ? reader.text("Switch when generation finishes.") : nil
        let dot = NSImage.SymbolConfiguration(pointSize: 7, weight: .regular).applying(.init(paletteColors: [color]))
        let title = button.itemArray.first
        title?.title = name
        title?.image = NSImage(systemSymbolName: "circle.fill", accessibilityDescription: nil)?.withSymbolConfiguration(dot)
        button.synchronizeTitleAndSelectedItem()
        button.toolTip = hint ?? detail
        button.setAccessibilityLabel(reader.text("Reading Service"))
        button.setAccessibilityValue("\(name) · \(detail)")
        for (provider, item) in zip(Self.choices, button.itemArray.dropFirst()) {
            item.state = selected == provider ? .on : .off
            item.isEnabled = reader.canSwitchProvider
            item.subtitle = summary(for: provider)
        }
        button.lastItem?.title = reader.text("Manage Reading Services…")
        button.lastItem?.subtitle = hint ?? detail
    }

    private func summary(for provider: LocalSpeechProvider?) -> String {
        guard reader.hasSavedProvider(provider) else { return reader.text("Not Configured") }
        guard let provider else { return "\(reader.model) · \(reader.voice.capitalized)" }
        let library = provider == .mlxAudio ? mlx : voicebox
        let modelID = provider == .mlxAudio ? reader.mlxModelID : reader.voiceboxModelID
        let voiceID = provider == .mlxAudio ? reader.mlxVoiceID : reader.voiceboxVoiceID
        let model = library.model(modelID)
        let voice = model?.voices.first { $0.id.caseInsensitiveCompare(voiceID) == .orderedSame }
            ?? LocalSpeechVoice(id: voiceID, language: nil)
        return "\(model?.name ?? library.name(for: modelID)) · \(reader.text(voice.name))"
    }

    var status: (NSColor, LocalizedStringResource) {
        let ready: (NSColor, LocalizedStringResource) = (.systemGreen, "Ready to Read")
        guard reader.speechSource == .local else {
            guard reader.hasKey else { return (.systemRed, "Save your OpenAI API key first.") }
            if reader.phase == .connecting { return (.systemOrange, reader.phaseTitle) }
            if let notice = reader.notice {
                if notice.destination == .apiKey || notice.destination == .model ||
                    (reader.canRetryReading && !notice.outputFailed) {
                    return (.systemRed, notice.message)
                }
            }
            for (kind, state) in reader.previewStates {
                // A failed preview of an unsaved model doesn't affect the current model.
                if case .failed(let notice) = state,
                   notice.destination == .apiKey || (kind != .model && notice.destination == .model) {
                    return (.systemRed, notice.message)
                }
            }
            return ready
        }
        let library = reader.localModels
        if let step = reader.installStep { return (.systemOrange, step) }
        if reader.launchingLocalService { return (.systemOrange, "Starting \(reader.localProvider.label)…") }
        switch library.connection {
        case .checking: return (.systemOrange, "Checking \(reader.localProvider.label)…")
        case .unexpectedResponse: return (.systemRed, "Check the service port in Advanced Settings.")
        case .unreachable:
            if reader.canOfferRepair { return (.systemRed, "Check or repair the runtime in Reading Settings.") }
            if library.needsLocalSetup { return (.systemRed, "Install the local service in Reading Settings.") }
            return (.systemRed, reader.autoManageLocalServices ? "Service offline. Retry in Settings." : "Start the service in Terminal.")
        case .connected:
            switch library.catalogState {
            case .loading, .unknown: return (.systemOrange, "Checking downloaded models…")
            case .failed: return (.systemRed, "Check downloaded models in Reading Settings.")
            case .ready: break
            }
            if library.installed.isEmpty {
                let peer = library === mlx ? voicebox : mlx
                if let id = library.downloadID { return (.systemOrange, "Downloading \(library.name(for: id))…") }
                if let id = peer.downloadID, peer.repository(for: id) == LocalSpeechModel.qwenID {
                    return (.systemOrange, "Downloading \(peer.name(for: id))…")
                }
                return (.systemRed, "Download and select a model in Reading Settings.")
            }
            guard reader.isLocalChoiceValid else { return (.systemRed, "Select a model and voice in Reading Settings.") }
            switch reader.modelPreparation {
            case .preparing: return (.systemOrange, "Preparing model…")
            case .failed: return (.systemOrange, "Model will load when you read.")
            case .ready, .idle: break
            }
            if reader.localProvider == .voicebox && reader.voiceboxModelID == LocalSpeechModel.voiceboxQwen.id {
                switch library.voiceboxAcceleration {
                case .warming: return (.systemOrange, "Preparing Voicebox…")
                case .unavailable: return (.systemRed, "Voicebox is not ready yet. Wait a moment and retry.")
                case .modelMissing: return (.systemRed, "Check the Qwen files in Manage Models.")
                case nil: return (.systemOrange, "Checking \(reader.localProvider.label)…")
                case .ready: break
                }
            }
            if !reader.hasSelectionPermission { return (.systemOrange, "Allow Selection Access") }
            return ready
        }
    }
}

private struct MP3Panel: View {
    @ObservedObject var reader: Reader

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let file = reader.savedFile {
                Label(reader.text("MP3 Saved"), systemImage: "checkmark.circle")
                    .font(.callout.weight(.semibold))
                Text(file.lastPathComponent)
                    .font(.caption).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle).help(file.path)
                HStack {
                    if reader.phase == .finished || !reader.busy {
                        finderButton.buttonStyle(.borderedProminent)
                    } else {
                        finderButton.buttonStyle(.bordered)
                    }
                    Menu(reader.text("Save")) {
                        if reader.folder != nil {
                            Button(reader.text("Save Another Copy")) { reader.export() }
                        }
                        saveAs
                    }
                    .menuStyle(.borderedButton)
                    .accessibilityLabel(reader.text("More Save Options"))
                    .fixedSize()
                    .disabled(reader.exporting)
                }
            } else {
                if reader.busy || reader.canSave || reader.exporting {
                    saveButton.disabled(!reader.canSave || reader.exporting)
                }
                if reader.busy && !reader.canSave {
                    Text(reader.text("You can save the audio when it finishes generating.")).font(.caption).foregroundStyle(.secondary)
                }
                if reader.exporting && !reader.exportingCurrentRecording {
                    Text(reader.text("Saving the previous passage…")).font(.caption).foregroundStyle(.secondary)
                }
                if case let .failed(error) = reader.exportResult {
                    Label(reader.text(error.message), systemImage: "exclamationmark.circle")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private var saveButton: some View {
        let title = reader.text(reader.exportingCurrentRecording ? "Saving…" : "Save MP3")
        HStack(spacing: 4) {
            Button(title, systemImage: "square.and.arrow.down") { reader.export() }
            if reader.canSave && reader.folder != nil {
                let more = reader.text("More Save Options")
                Menu {
                    saveAs
                } label: {
                    Image(systemName: "chevron.down")
                }
                .menuIndicator(.hidden)
                .menuStyle(.borderedButton)
                .accessibilityLabel(more)
                .help(more)
                .fixedSize()
            }
        }
    }

    private var saveAs: some View {
        Button(reader.text("Save As…")) { reader.export(choosingLocation: true) }
    }

    private var finderButton: some View {
        Button(action: reader.revealSavedFile) {
            Label(reader.text("Show in Finder"), systemImage: "folder")
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

@MainActor
private final class SetupDraft: ObservableObject {
    @Published var key = ""
    @Published var keyError: LocalizedStringResource?
}

private struct SelectionAccessControls: View {
    @ObservedObject var reader: Reader

    var body: some View {
        HStack {
            Button(reader.text(reader.requestedSelectionAccess ? "Open Accessibility Settings" : "Request Permission"),
                   action: reader.requestSelectionPermission)
                .buttonStyle(.borderedProminent)
            if reader.requestedSelectionAccess {
                Button(reader.text("Check Again"), action: reader.recheckSelectionPermission)
            }
        }
        if let error = reader.permissionError {
            Text(reader.text(error)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        } else if reader.requestedSelectionAccess {
            Text(reader.text("Turn on \(Reader.appDisplayName) in System Settings. The status updates automatically."))
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct SetupPanel: View {
    @ObservedObject var reader: Reader
    let step: Reader.SetupStep
    let changeKey: () -> Void
    @StateObject private var draft = SetupDraft()

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(reader.text("First-Time Setup")).font(.subheadline.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
            VStack(alignment: .leading, spacing: 7) {
                ForEach(setupItems, id: \.rawValue) { item in
                    let state = completedStatus(item)
                    HStack {
                        Label(reader.text(title(item)), systemImage: state == nil ? "\(item.rawValue).circle" : "checkmark.circle.fill")
                            .fontWeight(item == step ? .semibold : .regular)
                        Spacer()
                        if let status = state ?? (item == step ? "Current Step" : nil) {
                            Text(reader.text(status)).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .accessibilityElement(children: .combine)
                }
            }
            .padding(10)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
            stepContent
        }
        .font(.callout)
    }

    private var setupItems: [Reader.SetupStep] {
        reader.speechSource == .local ? [.permission] : Reader.SetupStep.allCases
    }

    @ViewBuilder
    private var stepContent: some View {
        switch step {
        case .connection:
            detail("Your key is stored in your Mac’s Keychain. Preview samples and selected text are sent to OpenAI to generate audio.")
            Link(destination: URL(string: "https://platform.openai.com/api-keys")!) {
                Text(reader.text("Get an OpenAI API Key")).underline()
            }
            .tint(.primary)
            SecureField(reader.text("Project API Key"), text: $draft.key)
                .textFieldStyle(.roundedBorder)
                .onSubmit(saveKey)
            Button(reader.text("Save and Continue"), action: saveKey)
                .buttonStyle(.borderedProminent)
                .disabled(draft.key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            if let keyError = draft.keyError { detail(keyError) }
        case .permission:
            detail("Allow Read Text to read selected text in other apps.")
            SelectionAccessControls(reader: reader)
        case .sample:
            Text(reader.setupSample)
            HStack {
                if reader.setupSampleVerified {
                    Button(reader.text("Get Started"), action: reader.completeSetup).buttonStyle(.borderedProminent)
                    Button(reader.text("Listen Again"), action: reader.playSetupSample)
                } else {
                    Button(reader.text("Play Sample"), action: reader.playSetupSample).buttonStyle(.borderedProminent)
                    Button(reader.text("Skip Sample"), action: reader.completeSetup)
                }
            }
            .disabled(reader.previewing)
            if let notice = reader.setupNotice {
                detail(notice.message)
                if notice.destination == .apiKey {
                    Button(reader.text("Change Key"), action: changeKey).buttonStyle(.borderedProminent)
                }
            }
            if let shortcut = reader.shortcutLabels[.read] {
                detail("Return to the original app, select text, and press \(shortcut) to read it.")
            } else {
                detail("Select text in another app, then click Read Selection in the menu bar.")
            }
        }
    }

    private func title(_ item: Reader.SetupStep) -> LocalizedStringResource {
        switch item {
        case .connection: "Connect to OpenAI"
        case .permission: "Allow Selection Access"
        case .sample: "Play a Sample"
        }
    }

    private func completedStatus(_ item: Reader.SetupStep) -> LocalizedStringResource? {
        switch item {
        case .connection: reader.hasKey ? (reader.setupSampleVerified ? "Connection Verified" : "Key Saved") : nil
        case .permission: reader.hasSelectionPermission ? "Enabled" : nil
        case .sample: reader.setupSampleVerified ? "Sample Verified" : nil
        }
    }

    private func detail(_ message: LocalizedStringResource) -> some View {
        Text(reader.text(message)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    private func saveKey() {
        guard !draft.key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        do {
            try reader.storeKey(draft.key)
            draft.key = ""
            draft.keyError = nil
        } catch { draft.keyError = .init(describing: error) }
    }
}

@MainActor
private final class ProgressDrag: ObservableObject {
    @Published var duration: TimeInterval?
    @Published var position: TimeInterval = 0
}

struct MiniPlayer: View {
    static let width: CGFloat = 248
    static let bodyHeight: CGFloat = 48
    static let pointerHeight: CGFloat = 6
    static let height = bodyHeight + pointerHeight

    @ObservedObject var reader: Reader
    let pointerX: CGFloat

    var body: some View {
        let background = Color(nsColor: .windowBackgroundColor)
        let border = Color(nsColor: .separatorColor)
        let pauseTitle: LocalizedStringResource = reader.paused ? "Resume" : "Pause"
        HStack(spacing: 7) {
            control(pauseTitle, icon: reader.paused ? "play.fill" : "pause.fill", action: reader.togglePause)
            control("Replay from Start", icon: "arrow.counterclockwise", action: reader.replayFromStart)
            PlaybackProgress(reader: reader, compact: true)
        }
        .padding(.horizontal, 11)
        .frame(width: Self.width, height: Self.bodyHeight)
        .background {
            RoundedRectangle(cornerRadius: 13).fill(background)
                .overlay { RoundedRectangle(cornerRadius: 13).strokeBorder(border, lineWidth: 1) }
        }
        .padding(.top, Self.pointerHeight)
        .overlay(alignment: .topLeading) {
            MiniPlayerPointer()
                .fill(background)
                .overlay { MiniPlayerPointer().stroke(border, lineWidth: 1) }
                .frame(width: 13, height: Self.pointerHeight + 1)
                .position(x: pointerX, y: (Self.pointerHeight + 1) / 2)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(reader.text("Read Text Player"))
    }

    private func control(_ title: LocalizedStringResource, icon: String, action: @escaping () -> Void) -> some View {
        let label = reader.text(title)
        return Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 14, weight: .medium))
                .frame(width: 29, height: 30)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .help(label)
    }
}

private struct MiniPlayerPointer: Shape {
    func path(in rect: CGRect) -> Path {
        Path { path in
            path.move(to: CGPoint(x: rect.minX, y: rect.maxY))
            path.addLine(to: CGPoint(x: rect.midX, y: rect.minY + 0.5))
            path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
        }
    }
}

private struct PlaybackProgress: View {
    private static let traceProgress = ProcessInfo.processInfo.environment["READTEXT_QA_PROGRESS"] == "1"
    @ObservedObject var reader: Reader
    var compact = false
    @StateObject private var drag = ProgressDrag()

    var body: some View {
        TimelineView(.animation(minimumInterval: 0.15, paused: !reader.pollsPlaybackProgress)) { tick in
            controls.onChange(of: tick.date) {
                if Self.traceProgress {
                    wordHighlightLog.debug("progress tick compact=\(compact, privacy: .public)")
                }
            }
        }
    }

    @ViewBuilder private var controls: some View {
        let available = reader.player.availableDuration
        let duration = drag.duration ?? available
        let elapsed = reader.player.elapsed
        let position = drag.duration == nil ? elapsed : drag.position
        let total = reader.text(reader.player.sealed ? "Duration \(time(available))" : "Generated \(time(available))")
        let slider = Slider(value: Binding(
            get: { min(position, duration) },
            set: { value in
                if drag.duration != nil { drag.position = value }
                else { reader.seek(to: value) }
            }
        ), in: 0...max(duration, 0.001), onEditingChanged: { editing in
            if editing, drag.duration == nil {
                drag.position = elapsed
                drag.duration = available
            } else if drag.duration != nil, !editing {
                let target = drag.position
                drag.duration = nil
                reader.seek(to: target)
            }
        })
        .accessibilityLabel(reader.text("Playback Progress"))
        .accessibilityValue(reader.text("\(time(position)), \(total)"))

        if compact {
            HStack(spacing: 7) {
                slider.controlSize(.small).disabled(available == 0)
                HStack(spacing: 0) {
                    Text(time(position))
                    Text(" / \(time(available))").foregroundStyle(.secondary)
                }
                .font(.system(size: 12).monospacedDigit())
                .fixedSize()
                .accessibilityHidden(true)
                .help(total)
            }
        } else {
            VStack(alignment: .leading, spacing: 6) {
                if reader.phase != .finished {
                    HStack(spacing: 6) {
                        if reader.busy && !reader.paused && reader.player.waitingForAudio {
                            ProgressView().controlSize(.small).accessibilityHidden(true)
                        }
                        Text(reader.text(status)).font(.callout.weight(.semibold))
                    }
                }
                if available > 0 {
                    slider
                    HStack {
                        Text(time(position))
                        Spacer()
                        Text(total)
                    }
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                }
            }
        }
    }

    private var status: LocalizedStringResource {
        if reader.paused { return "Paused" }
        if reader.phase == .playing && reader.player.waitingForAudio { return "Waiting for the next audio segment…" }
        return reader.phaseTitle
    }

    private func time(_ value: TimeInterval) -> String {
        let seconds = Int(value)
        return String(format: "%d:%02d", seconds / 60, seconds % 60)
    }
}

@MainActor
private final class SettingsDraft: ObservableObject {
    @Published var key = ""
    @Published var candidate = ""
    @Published var keyFeedback: SettingsFeedback?
    @Published var shortcutFeedback: [GlobalShortcuts.Action: SettingsFeedback] = [:]
    @Published var folderError: LocalizedStringResource?
    @Published var encoderError: MP3ExportError?
    @Published var editingKey = false
    @Published var expandedModel = false
    @Published var confirmingKeyRemoval = false
    @Published var advancedLocal = false
    @Published var portInput = ""
    @Published var invalidPort = false
    @Published var showRecommended = false
    @Published var managingModels = false
    @Published var switchedLocalModelID: String?
    @Published var copiedStartCommand: String?
}

private enum SettingsFeedback {
    case status(LocalizedStringResource)
    case error(LocalizedStringResource)
}

@MainActor
final class SettingsNavigation: ObservableObject {
    @Published var destination: SettingsDestination?
}

private struct RuntimeUpdate: View {
    @ObservedObject var reader: Reader
    let canUpdate: Bool
    @State private var inventory: LocalRuntime.Inventory?
    @State private var confirming = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if inventory == .outdated {
                Text(reader.text("An update is available for this local service."))
                if reader.autoManageLocalServices {
                    Button(reader.text("Update Runtime…")) { confirming = true }
                        .disabled(!canUpdate)
                        .alert(reader.text("Update the local service?"), isPresented: $confirming) {
                            Button(reader.text("Cancel"), role: .cancel) {}
                            Button(reader.text("Update Runtime"), action: reader.updateLocalService)
                        } message: {
                            Text(reader.text("The service will restart. Models, voices and settings are kept. Allow 6 GB of free space. If verification fails, the previous components are restored."))
                        }
                }
                if !canUpdate {
                    Text(reader.text("Updates require an idle service started by Read Text with automatic management on."))
                        .font(.callout).foregroundStyle(.secondary)
                }
            } else if inventory == .unknown && !reader.localModels.needsLocalSetup {
                Text(reader.text("Could not verify the installed component versions."))
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
        .task {
            let result = await LocalRuntime.inventory(reader.localProvider)
            if !Task.isCancelled { inventory = result }
        }
    }
}

struct SettingsPanel: View {
    @ObservedObject var reader: Reader
    @ObservedObject var navigation: SettingsNavigation
    @ObservedObject var mlxModels: LocalModelLibrary
    @ObservedObject var voiceboxModels: LocalModelLibrary
    @StateObject private var draft = SettingsDraft()
    @FocusState private var focusedSetting: SettingsDestination?

    private var localModels: LocalModelLibrary {
        reader.localProvider == .mlxAudio ? mlxModels : voiceboxModels
    }

    private var otherModels: LocalModelLibrary {
        reader.localProvider == .mlxAudio ? voiceboxModels : mlxModels
    }

    var body: some View {
        ScrollViewReader { scroll in
            settingsForm
                .onChange(of: navigation.destination, initial: true) {
                    guard let destination = navigation.destination else { return }
                    switch destination {
                    case .apiKey: draft.editingKey = true
                    case .model: draft.expandedModel = true
                    case .readingSource: break
                    }
                    navigation.destination = nil
                    Task { @MainActor in
                        await Task.yield()
                        scroll.scrollTo(destination, anchor: .center)
                        focusedSetting = destination
                    }
                }
                .alert(reader.text("Remove the OpenAI Key?"), isPresented: $draft.confirmingKeyRemoval) {
                    Button(reader.text("Cancel"), role: .cancel) {}
                        .keyboardShortcut(.defaultAction)
                    Button(reader.text("Remove Key"), role: .destructive, action: removeKey)
                } message: {
                    Text(reader.text("This stops any current reading. Save a key again before reading aloud."))
                }
                .sheet(isPresented: $draft.managingModels) {
                    LocalModelPanel(reader: reader, library: localModels, peer: otherModels, showRecommended: draft.showRecommended) { model in
                        if selectLocalModel(model.id) { draft.managingModels = false }
                    }
                }
        }
    }

    private var settingsForm: some View {
        Form {
            Section {
                LabeledContent(reader.text("App Language")) {
                    Picker(reader.text("App Language"), selection: $reader.language) {
                        ForEach(AppLanguage.allCases, id: \.self) { language in
                            Text(language.name).tag(language)
                        }
                    }
                    .labelsHidden()
                }
            }
            Section(reader.text("Reading")) {
                LabeledContent(reader.text("Voice Source")) {
                    Picker(reader.text("Voice Source"), selection: Binding(
                        get: { reader.needsSpeechSourceChoice ? nil : reader.speechSource },
                        set: { if let source = $0 { reader.selectProvider(source) } }
                    )) {
                        ForEach(SpeechSource.allCases, id: \.self) { source in
                            Text(reader.text(source.label)).tag(Optional(source))
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .disabled(!reader.canSwitchProvider)
                }
                .id(SettingsDestination.readingSource)
                if !reader.canSwitchProvider && reader.busy {
                    Text(reader.text("Switch when generation finishes.")).font(.callout).foregroundStyle(.secondary)
                }
                if reader.speechSource == .local {
                    Picker(reader.text("Local Service"), selection: Binding(
                        get: { reader.localProvider },
                        set: { reader.selectProvider(.local, local: $0) }
                    )) {
                        ForEach(LocalSpeechProvider.allCases, id: \.self) { provider in
                            Text(provider.label).tag(provider)
                        }
                    }
                    .disabled(!reader.canSwitchProvider)
                    Toggle(isOn: $reader.autoManageLocalServices) {
                        Text(reader.text("Automatically Manage Local Services"))
                        Text(reader.text("Start only the selected service. Close services started by Read Text after 60 seconds idle when switched away, or on quit. Shared services stay running."))
                    }
                    .disabled(reader.installStep != nil)
                    .onChange(of: reader.autoManageLocalServices) { draft.copiedStartCommand = nil }
                    ForEach([mlxModels, voiceboxModels], id: \.provider) { library in
                        if let id = library.downloadID {
                            ModelTransfer(reader: reader, library: library, name: library.provider.label + " · " + library.name(for: id))
                        } else if let note = library.cancellationNotice {
                            Text(library.provider.label + " · " + reader.text(note))
                                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    localServiceSettings
                }
                if reader.speechSource == .openAI && !reader.needsSpeechSourceChoice {
                    VStack(alignment: .leading, spacing: 8) {
                        LabeledContent(reader.text("Voice")) {
                            HStack {
                                Picker(reader.text("Voice"), selection: $reader.voice) {
                                    ForEach(SpeechConfiguration.voices, id: \.self) { Text($0.capitalized).tag($0) }
                                }
                                .labelsHidden()
                                .disabled(reader.previewing || !reader.canSwitchProvider)
                                previewButton(.voice, title: "Preview", model: reader.model)
                            }
                        }
                        previewFeedback(.voice)
                    }
                }
                Picker(reader.text("Reading Highlight"), selection: $reader.highlightMode) {
                    ForEach(HighlightMode.allCases, id: \.self) { mode in
                        Text(reader.text(mode.label)).tag(mode)
                    }
                }
            }
            Section(reader.text("Keyboard Shortcuts")) {
                ForEach(GlobalShortcuts.Action.allCases, id: \.rawValue) { action in
                    VStack(alignment: .leading, spacing: 8) {
                        LabeledContent(reader.text(action.title)) {
                            HStack {
                                ShortcutRecorder(label: reader.shortcutLabels[action] ?? reader.text("Disabled"),
                                                 actionName: action.title, language: reader.language) { shortcut in
                                    updateShortcut(shortcut, for: action)
                                }
                                .frame(width: 145, height: 26)
                                if reader.hasCustomShortcut(action) {
                                    Button(reader.text("Reset to Default")) { updateShortcut(action.initial, for: action) }
                                        .accessibilityLabel(reader.text("Reset the shortcut for \(action.title) to its default"))
                                }
                            }
                        }
                        feedback(draft.shortcutFeedback[action])
                    }
                }
            }
            Section(reader.text("Connection & Permissions")) {
                if reader.speechSource == .local {
                    localConnectionSettings
                } else if !reader.needsSpeechSourceChoice {
                    keySettings.id(SettingsDestination.apiKey)
                }
                VStack(alignment: .leading, spacing: 8) {
                    settingValue("Accessibility", reader.text(reader.hasSelectionPermission ? "Enabled" : "Off"))
                    if !reader.hasSelectionPermission {
                        SelectionAccessControls(reader: reader)
                    }
                }
                if reader.speechSource == .openAI && !reader.needsSpeechSourceChoice {
                    modelSettings.id(SettingsDestination.model)
                }
            }
            Section {
                VStack(alignment: .leading, spacing: 8) {
                    let defaultLocation = reader.text("Choose on first save")
                    settingValue("Save Location", reader.folder?.lastPathComponent ?? defaultLocation)
                        .help(reader.folder?.path ?? defaultLocation)
                    HStack {
                        Button(reader.text("Choose Folder…")) {
                            draft.folderError = nil
                            reader.chooseFolder()
                        }
                        if reader.folder != nil {
                            Button(reader.text("Open in Finder")) {
                                draft.folderError = nil
                                reader.openFolder { draft.folderError = $0 }
                            }
                        }
                    }
                    feedback(draft.folderError.map(SettingsFeedback.error))
                    feedback(draft.encoderError.map { .error($0.message) })
                }
            } header: {
                Text(reader.text("Audio Saving"))
            } footer: {
                if let versionLabel {
                    Text(reader.text(versionLabel))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .center)
                }
            }
        }
        .formStyle(.grouped)
        .onAppear { draft.candidate = reader.model }
        .onChange(of: reader.speechSource == .local ? reader.localProvider : nil) {
            draft.managingModels = false
            draft.switchedLocalModelID = nil
            draft.copiedStartCommand = nil
        }
        .task(id: reader.speechSource == .local ? "\(reader.localProvider.rawValue):\(reader.localPort)" : nil) {
            guard reader.speechSource == .local else { return }
            while !Task.isCancelled {
                reader.refreshSelectionPermission()
                if !reader.preparingReading { await reader.refreshLocalStatus() }
                try? await Task.sleep(for: .seconds(4))
            }
        }
        .task {
            let error = await reader.probeMP3Encoder()
            if !Task.isCancelled { draft.encoderError = error }
        }
    }

    private func selectLocalModel(_ id: String) -> Bool {
        guard let model = localModels.model(id), let voice = reader.localVoice(for: model),
              reader.applyLocalModel(model, voice: voice) else { return false }
        draft.switchedLocalModelID = model.id
        return true
    }

    @ViewBuilder
    private var localServiceSettings: some View {
        if let progress = reader.installation, let title = reader.installStep {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(reader.text(title))
                    Spacer()
                    Button(reader.text("Cancel"), action: reader.cancelInstallation)
                        .disabled(reader.stoppingInstaller)
                }
                if !reader.stoppingInstaller {
                    let step = reader.text("Step \(String(progress.stage)) of \(String(progress.stages))")
                    let completed = Double(progress.stage - 1) / Double(progress.stages)
                    ProgressView(value: progress.fraction ?? (progress.stage == 1 ? nil : completed))
                        .progressViewStyle(.linear)
                        .accessibilityLabel(Text(reader.text(title)))
                    HStack {
                        Text(step)
                        Spacer()
                        if let bytes = progress.received, let total = progress.total, let fraction = progress.fraction {
                            let amount = "\(sizeText(bytes)) / \(sizeText(total)) · \(Int(fraction * 100))%"
                            Text(reader.text("Current file · \(amount)"))
                        } else if let bytes = progress.received, bytes > 0 {
                            Text(reader.text("Downloaded so far \(sizeText(bytes))"))
                        } else if let count = progress.installed {
                            Text(reader.text("Installed components · \(String(count))"))
                        }
                    }
                    .font(.caption).monospacedDigit().foregroundStyle(.secondary)
                }
            }
        } else if reader.canOfferRepair {
            VStack(alignment: .leading, spacing: 8) {
                if reader.installationCancelled {
                    feedback(.status("Repair cancelled. Your previous setup was kept."))
                } else {
                    feedback(.error(reader.installError ?? "The local service could not start. Retry or repair its runtime."))
                }
                Text(reader.text("Repair reinstalls speech components. Models, voices and settings are kept. Allow 6 GB of free space."))
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button(reader.text("Repair Runtime"), action: reader.repairLocalService)
                        .buttonStyle(.borderedProminent)
                    Button(reader.text("Retry Startup"), action: reader.retryLocalService)
                }
                .disabled(reader.busy || reader.capturing || reader.previewing || reader.preparingReading || localModels.operation != nil)
            }
        } else if reader.canOfferInstallation {
            VStack(alignment: .leading, spacing: 8) {
                Text(reader.text("Install this service on your Mac. Allow 6 GB of free space. Choose a model after installation."))
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if reader.installationCancelled {
                    feedback(.status("Installation cancelled. Available cached components will be reused on retry."))
                }
                if let error = reader.installError { feedback(.error(error)) }
                HStack {
                    Button(reader.text(reader.installError == nil ? "Install \(reader.localProvider.label)" : "Retry Installation"),
                           action: reader.installLocalService)
                        .buttonStyle(.borderedProminent)
                        .disabled(reader.busy || reader.capturing || reader.previewing || reader.preparingReading)
                    checkLocalConnection
                }
            }
        } else {
            serviceDetails
        }
    }

    @ViewBuilder
    private var serviceDetails: some View {
        switch localModels.connection {
        case .checking:
            ProgressView(reader.text(reader.launchingLocalService
                                     ? "Starting \(reader.localProvider.label)…" : "Checking \(reader.localProvider.label)…"))
        case .unreachable, .unexpectedResponse:
            VStack(alignment: .leading, spacing: 8) {
                if let error = reader.localStartupError {
                    feedback(.error(error))
                } else if localModels.connection == .unexpectedResponse {
                    feedback(.error("Check the service port in Advanced Settings."))
                } else {
                    feedback(.error("Could not connect to \(reader.localProvider.label) on port \(String(reader.localPort))."))
                }
                if localModels.connection == .unexpectedResponse {
                    checkLocalConnection
                } else if reader.autoManageLocalServices && !localModels.needsLocalSetup {
                    Button(reader.text("Retry Startup"), action: reader.retryLocalService)
                } else if let command = localModels.startCommand {
                    Text(reader.text(localModels.needsLocalSetup
                                     ? "Copy the setup command, then run it in Terminal to install and start the service."
                                     : "Copy the start command, then run it in Terminal."))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    HStack {
                        Button(reader.text(draft.copiedStartCommand == command ? "Copied" :
                                           localModels.needsLocalSetup ? "Copy Setup Command" : "Copy Start Command")) {
                            let clipboard = NSPasteboard.general
                            clipboard.clearContents()
                            if clipboard.setString(command, forType: .string) { draft.copiedStartCommand = command }
                        }
                        checkLocalConnection
                    }
                } else {
                    Text(reader.text("Start \(reader.localProvider.label) and check its port in Advanced Settings."))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    checkLocalConnection
                }
            }
        case .connected:
            RuntimeUpdate(reader: reader, canUpdate: reader.canUpdateRuntime)
                .id(reader.localProvider.rawValue + reader.localAddress)
            if reader.installationCancelled { feedback(.status("Update cancelled. Your previous setup was kept.")) }
            if let error = reader.installError { feedback(.error(error)) }
            switch localModels.catalogState {
            case .loading, .unknown:
                ProgressView(reader.text("Verifying local models…"))
            case .failed:
                VStack(alignment: .leading, spacing: 8) {
                    if let failure = localModels.failure { feedback(.error(failure)) }
                    checkLocalConnection
                }
            case .ready where localModels.installed.isEmpty:
                VStack(alignment: .leading, spacing: 8) {
                    if let failure = localModels.failure { feedback(.error(failure)) }
                    else if localModels.downloadID == nil && !otherModels.changingFiles(for: LocalSpeechModel.qwenID) {
                        Text(reader.text("Connected. No downloaded models.")).foregroundStyle(.secondary)
                    }
                    HStack {
                        Button(reader.text("Review recommended model…")) {
                            draft.showRecommended = true
                            draft.managingModels = true
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(!reader.canChangeLocalModel || localModels.operation != nil ||
                                  otherModels.changingFiles(for: LocalSpeechModel.qwenID))
                        manageLocalModels
                    }
                }
            case .ready:
                localModelSettings
            }
        }
    }

    private var checkLocalConnection: some View {
        Button(reader.text("Check Again"), action: reader.retryLocalService)
    }

    private var manageLocalModels: some View {
        Button(reader.text("Manage Models…")) {
            draft.showRecommended = false
            draft.managingModels = true
        }
            .disabled(!reader.canChangeLocalModel)
    }

    @ViewBuilder
    private var localModelSettings: some View {
        let selected = reader.activeLocalModel
        LabeledContent(reader.text("Model")) {
            HStack {
                Picker(reader.text("Model"), selection: Binding(
                    get: { reader.activeLocalModel?.id ?? "" },
                    set: { _ = selectLocalModel($0) }
                )) {
                    if selected == nil {
                        Text(reader.text("Select a model")).tag("").disabled(true)
                    }
                    ForEach(localModels.installed) { model in
                        Text(model.name).tag(model.id)
                            .disabled(localModels.operation == .delete(model.id))
                    }
                }
                .labelsHidden()
                .disabled(!reader.canChangeLocalModel)
                manageLocalModels
            }
        }
        if let selected {
            let voice = reader.isLocalChoiceValid ? reader.localVoice(for: selected) : nil
            VStack(alignment: .leading, spacing: 8) {
                LabeledContent(reader.text("Voice")) {
                    HStack {
                        Picker(reader.text("Voice"), selection: Binding(
                            get: { voice?.id },
                            set: { id in
                                if let id, let chosen = selected.voices.first(where: { $0.id == id }) {
                                    _ = reader.applyLocalModel(selected, voice: chosen)
                                }
                            }
                        )) {
                            if voice == nil {
                                Text(reader.text("Select a voice")).tag(Optional<String>.none).disabled(true)
                            }
                            ForEach(selected.voices) { voice in
                                Text(selected.voiceLabel(voice, in: reader.language)).tag(Optional(voice.id))
                            }
                        }
                        .labelsHidden()
                        .disabled(!reader.canChangeLocalModel)
                        Button(reader.text(reader.activePreview == .voice ? "Stop Preview" : "Preview")) {
                            if reader.activePreview == .voice { reader.stopPreview() }
                            else if let voice { reader.previewLocalModel(selected, voice: voice) }
                        }
                        .disabled(voice == nil || reader.busy || (reader.previewing && reader.activePreview != .voice))
                    }
                }
                previewFeedback(.voice)
            }
            if let voice { localModelStatus(selected, voice: voice) }
        } else if let failure = localModels.failure {
            feedback(.error(failure))
        }
    }

    @ViewBuilder
    private func localModelStatus(_ model: LocalSpeechModel, voice: LocalSpeechVoice) -> some View {
        let name = model.name
        let voiceName = model.voiceLabel(voice, in: reader.language)
        let usesAcceleration = reader.localProvider == .voicebox && model.id == LocalSpeechModel.voiceboxQwen.id
        switch usesAcceleration ? localModels.voiceboxAcceleration : nil {
        case .warming:
            ProgressView(reader.text("Preparing Voicebox…")).font(.callout)
        case .unavailable:
            feedback(.error("Voicebox is not ready yet. Wait a moment and retry."))
            checkLocalConnection
        case .modelMissing:
            feedback(.error("Check the Qwen files in Manage Models."))
            checkLocalConnection
        case .ready:
            Label(reader.text("Fast streaming ready · \(name) · \(voiceName)"), systemImage: "checkmark.circle")
                .font(.callout).foregroundStyle(.secondary)
        case nil where usesAcceleration:
            HStack {
                Text(reader.text("Checking \(reader.localProvider.label)…")).font(.callout).foregroundStyle(.secondary)
                checkLocalConnection
            }
        case nil where reader.modelPreparation == .preparing:
            ProgressView(reader.text("Preparing model…")).font(.callout)
        case nil where reader.modelPreparation == .failed:
            Text(reader.text("Model will load when you read.")).font(.callout).foregroundStyle(.secondary)
        case nil:
            Label(reader.text(draft.switchedLocalModelID == model.id
                              ? "Now using \(name) · \(voiceName)" : "Ready · \(name) · \(voiceName)"),
                  systemImage: "checkmark.circle")
                .font(.callout).foregroundStyle(.secondary)
        }
    }

    private var localConnectionSettings: some View {
        DisclosureGroup(reader.text("Advanced Settings"), isExpanded: $draft.advancedLocal) {
            VStack(alignment: .leading, spacing: 8) {
                settingValue("Service Address", reader.localAddress)
                LabeledContent(reader.text("Port")) {
                    HStack {
                        TextField(reader.text("Port"), text: $draft.portInput)
                            .labelsHidden()
                            .frame(width: 74)
                            .onSubmit(applyPort)
                        Button(reader.text("Apply"), action: applyPort)
                            .disabled(draft.portInput == String(reader.localPort))
                    }
                    .disabled(reader.busy || reader.previewing || localModels.operation != nil)
                }
                if draft.invalidPort { feedback(.error("Enter a port from 1 to 65535.")) }
            }
            .padding(.vertical, 4)
            .onChange(of: reader.localProvider, initial: true) {
                draft.portInput = String(reader.localPort)
                draft.invalidPort = false
            }
        }
    }

    private func applyPort() {
        guard localModels.operation == nil else { return }
        guard let port = Int(draft.portInput), (1...65_535).contains(port) else {
            draft.invalidPort = true
            return
        }
        reader.localPort = port
        draft.portInput = String(port)
        draft.invalidPort = false
    }

    private var keySettings: some View {
        VStack(alignment: .leading, spacing: 8) {
            settingValue("OpenAI API Key", reader.text(reader.hasKey ? "Saved" : "Not Saved"))
            if !reader.hasKey || draft.editingKey {
                SecureField(reader.text(reader.hasKey ? "New API Key" : "Project API Key"), text: $draft.key)
                    .focused($focusedSetting, equals: .apiKey)
                    .onSubmit(saveKey)
                    .onChange(of: draft.key) { draft.keyFeedback = nil }
                HStack {
                    Button(reader.text("Save Key"), action: saveKey)
                        .disabled(draft.key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    if reader.hasKey {
                        Button(reader.text("Cancel")) {
                            draft.key = ""
                            draft.keyFeedback = nil
                            draft.editingKey = false
                            focusedSetting = nil
                        }
                    }
                }
                if reader.hasKey {
                    Divider()
                    Button(reader.text("Remove Key…")) {
                        draft.confirmingKeyRemoval = true
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.red)
                }
            } else {
                Button(reader.text("Change Key")) {
                    navigation.destination = .apiKey
                }
            }
            feedback(draft.keyFeedback)
        }
    }

    private var versionLabel: LocalizedStringResource? {
        guard let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
              let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String else { return nil }
        return "Version \(version) · Build \(build)"
    }

    private func removeKey() {
        do {
            try reader.removeKey()
            draft.key = ""
            draft.keyFeedback = nil
            draft.editingKey = false
            focusedSetting = .apiKey
        } catch {
            draft.keyFeedback = .error(.init(describing: error))
        }
    }

    private func saveKey() {
        guard !draft.key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        do {
            try reader.storeKey(draft.key)
            draft.key = ""
            draft.editingKey = false
            draft.keyFeedback = nil
            focusedSetting = nil
        } catch {
            draft.keyFeedback = .error(.init(describing: error))
        }
    }

    private var modelSettings: some View {
        DisclosureGroup(reader.text("Advanced Model Settings"), isExpanded: $draft.expandedModel) {
            VStack(alignment: .leading, spacing: 8) {
                settingValue("Current Model", reader.model)
                TextField(reader.text("Model ID"), text: $draft.candidate)
                    .focused($focusedSetting, equals: .model)
                    .disabled(reader.activePreview == .model)
                    .onChange(of: draft.candidate) { reader.clearPreviewFeedback(.model) }
                HStack {
                    previewButton(.model, title: "Preview and Apply", model: draft.candidate)
                    Button(reader.text("Reset to Default Model")) {
                        reader.restoreDefaultModel()
                        draft.candidate = reader.model
                    }
                    .disabled(reader.busy || reader.previewing || !reader.canResetModel(draft.candidate))
                }
                previewFeedback(.model)
            }
            .padding(.vertical, 4)
        }
    }

    private func previewButton(_ kind: Reader.PreviewKind, title: LocalizedStringResource, model: String) -> some View {
        let isActive = reader.activePreview == kind
        return Button(reader.text(isActive ? "Stop Preview" : title)) {
            if isActive { reader.stopPreview() }
            else { reader.preview(kind, model: model) }
        }
        .disabled(!isActive && (!reader.hasSpeechSource || reader.busy || reader.previewing
                               || (kind == .model && model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)))
    }

    private func settingValue(_ label: LocalizedStringResource, _ value: String) -> some View {
        LabeledContent(reader.text(label), value: value)
            // Refresh the accessibility value along with the displayed text.
            .id(value)
    }

    private func updateShortcut(_ shortcut: Shortcut, for action: GlobalShortcuts.Action) {
        do {
            try reader.updateShortcut(shortcut, action: action)
            draft.shortcutFeedback[action] = .status("Shortcut updated.")
        } catch {
            draft.shortcutFeedback[action] = .error(.init(describing: error))
        }
    }

    @ViewBuilder
    private func previewFeedback(_ kind: Reader.PreviewKind) -> some View {
        switch reader.previewStates[kind] {
        case .generating:
            feedback(.status(reader.speechSource == .local ? "Preparing the model and preview…" : "Generating preview audio…"))
        case .playing: feedback(.status("Playing preview…"))
        case .finished: feedback(.status(kind == .model ? "Preview succeeded and the model was applied." : "Preview complete."))
        case .stopped: feedback(.status("Preview stopped."))
        case .failed(let notice): feedback(.error(notice.message))
        case nil: EmptyView()
        }
    }

    @ViewBuilder
    private func feedback(_ result: SettingsFeedback?) -> some View {
        switch result {
        case .status(let message):
            Text(reader.text(message)).font(.callout).foregroundStyle(.secondary)
        case .error(let message):
            Label(reader.text(message), systemImage: "exclamationmark.circle")
                .font(.callout)
                .foregroundStyle(.red)
                .fixedSize(horizontal: false, vertical: true)
        case nil:
            EmptyView()
        }
    }
}

@MainActor
private final class LocalModelPanelDraft: ObservableObject {
    @Published var adding = false
    @Published var query = ""
    @Published var modelToDelete: ModelRemoval?
}

private struct LocalModelPanel: View {
    @ObservedObject var reader: Reader
    @ObservedObject var library: LocalModelLibrary
    @ObservedObject var peer: LocalModelLibrary
    @StateObject private var draft = LocalModelPanelDraft()
    @Environment(\.dismiss) private var dismiss
    @FocusState private var searchFocused: Bool
    let showRecommended: Bool
    let onUseModel: (LocalSpeechModel) -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(reader.text(draft.adding ? "Add Model" : "Manage Models")).font(.headline)
                Spacer()
            }
            .padding(13)
            Divider()
            Form {
                if draft.adding { searchField }
                else { downloadedModels }
                if let operation = library.operation {
                    Section { operationStatus(operation) }
                }
                if let notice = library.notice {
                    Text(reader.text(notice)).font(.callout).foregroundStyle(.secondary)
                }
                if let failure = library.failure {
                    Label(reader.text(failure), systemImage: "exclamationmark.circle")
                        .font(.callout).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                }
                if draft.adding, library.operation?.isSearching != true { modelResults }
            }
            .formStyle(.grouped)
            Divider()
            HStack {
                if draft.adding {
                    Button(reader.text("Back")) { draft.adding = false }
                        .disabled(library.operation != nil)
                }
                Spacer()
                Button(reader.text("Done")) { dismiss() }
                    .keyboardShortcut(draft.adding ? nil : .defaultAction)
            }
            .padding(13)
        }
        .frame(width: 548, height: 440)
        .onAppear {
            if showRecommended && library.installed.isEmpty && library.operation == nil {
                let id = library.provider == .mlxAudio ? LocalSpeechModel.qwenID : LocalSpeechModel.voiceboxQwen.id
                draft.adding = true
                draft.query = id
                library.clearLookup()
                library.inspect(id)
            } else if library.operation == nil { library.refresh() }
        }
        .alert(reader.text("Move Model Folder to Trash?"), isPresented: Binding(
            get: { draft.modelToDelete != nil }, set: { if !$0 { draft.modelToDelete = nil } }
        ), presenting: draft.modelToDelete) { review in
            Button(reader.text("Cancel"), role: .cancel) {}
            Button(reader.text("Move to Trash"), role: .destructive) {
                reader.deleteLocalModel(review, in: library)
            }
        } message: { review in
            Text(verbatim: removalMessage(review))
        }
    }

    private func removalMessage(_ review: ModelRemoval) -> String {
        var lines = [reader.text("Model: \(review.model.name) · \(sizeText(review.bytes))"), review.repository,
                     reader.text("This moves the whole model folder. Disk space is freed when you empty the Trash.")]
        if reader.sharingLibrary(for: review.model, in: library) != nil {
            lines.append(reader.text("If MLX Audio and Voicebox share these files, deleting them removes the model from both services."))
        }
        return lines.joined(separator: "\n")
    }

    private var downloadedModels: some View {
        Section(reader.text("Downloaded Models")) {
            if library.installed.isEmpty && library.catalogState != .failed && library.downloadID == nil {
                Text(reader.text(library.catalogState == .ready ? "No downloaded models" : "Checking downloaded models…"))
                    .foregroundStyle(.secondary)
            }
            ForEach(library.installed) { model in
                HStack(spacing: 12) {
                    modelDetails(model.name, bytes: model.bytes)
                    Spacer()
                    if model.id == reader.activeLocalModel?.id {
                        Text(reader.text("In Use")).font(.callout).foregroundStyle(.secondary)
                    } else {
                        Button(reader.text("Use Model")) { onUseModel(model) }
                            .disabled(!reader.canChangeLocalModel || reader.deletingLocalModel(model.id, in: library))
                    }
                    Button(reader.text("Remove Model…"), role: .destructive) {
                        library.reviewRemoval(model) { draft.modelToDelete = $0 }
                    }
                    .disabled(!reader.canChangeLocalModel || reader.preparingReading || reader.exporting ||
                              model.id == reader.activeLocalModel?.id)
                }
                .disabled(library.operation != nil)
            }
            ForEach(library.incompleteModels, id: \.self) { id in
                HStack {
                    Text(reader.text("\(library.name(for: id)) · Incomplete"))
                    Spacer()
                    Button(reader.text("Check Files")) {
                        draft.query = id
                        draft.adding = true
                        library.clearLookup()
                        library.inspect(id)
                    }.disabled(library.operation != nil)
                }
            }
            Button(reader.text("Add Model…")) {
                draft.query = ""
                library.clearLookup()
                draft.adding = true
            }
            .disabled(library.operation != nil)
        }
    }

    private var searchField: some View {
        Section {
            HStack {
                TextField(reader.text("Model name or Hugging Face link"), text: Binding(
                    get: { draft.query }, set: { newQuery in
                        draft.query = newQuery
                        library.clearLookup()
                    }
                ))
                    .focused($searchFocused)
                    .onSubmit { library.lookup(draft.query) }
                    .onAppear { searchFocused = true }
                Button(reader.text(draft.query.contains("/") ? "Check" : "Search")) {
                    library.lookup(draft.query)
                }
                .disabled(draft.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .disabled(library.operation != nil)
        }
    }

    @ViewBuilder
    private var modelResults: some View {
        if let model = library.inspection {
            Section {
                modelIdentity(model.id)
                if let source = ModelSource(library.repository(for: model.id), revision: model.revision) {
                    Link(reader.text("Model source and terms"), destination: source.url)
                    Text(reader.text(source.reviewed
                        ? "Model card · Apache-2.0. Voices and dictionaries may have separate terms."
                        : "License for this version not verified. Review model and voice terms before use."))
                        .font(.caption).foregroundStyle(.secondary)
                } else if model.passedCompatibility {
                    Text(reader.text("Source and license unavailable. Check with the provider before use."))
                        .font(.caption).foregroundStyle(.secondary)
                }
                if let issue = model.issue {
                    Label(reader.text(issue.message), systemImage: issue == .busy ? "clock" : "exclamationmark.circle")
                        .foregroundStyle(issue == .busy ? Color.secondary : Color.red)
                    if issue == .busy || issue == .unverifiedFiles || issue == .unknownSize {
                        Button(reader.text(issue == .unverifiedFiles ? "Check Files" : "Check Again")) {
                            library.inspect(model.id)
                        }
                        .disabled(library.operation != nil)
                    }
                } else if let installed = library.model(model.id) {
                    Label(reader.text("Already Downloaded"), systemImage: "checkmark.circle")
                    Text(reader.text("Local size \(sizeText(installed.bytes))")).foregroundStyle(.secondary)
                    voiceLanguages(installed.voiceLanguages)
                } else if let repo = library.repository(for: model.id), let id = peer.downloadID,
                          peer.repository(for: id) == repo {
                    ModelTransfer(reader: reader, library: peer, name: peer.provider.label + " · " + peer.name(for: id))
                } else if let bytes = model.bytes {
                    Label(reader.text(library.provider == .voicebox ? "Compatible with Voicebox" : "Compatible with MLX Audio"),
                          systemImage: "checkmark.circle")
                    Text(reader.text(bytes == 0 ? "Model files found in cache." : "Estimated download \(sizeText(bytes))")).foregroundStyle(.secondary)
                    voiceLanguages(model.voiceLanguages)
                    Button(reader.text(bytes == 0 ? "Finish Setup" : "Download")) { reader.downloadLocalModel(in: library) }
                        .buttonStyle(.borderedProminent)
                        .accessibilityLabel(reader.text(bytes == 0 ? "Finish setting up \(library.name(for: model.id))" : "Download \(library.name(for: model.id))"))
                        .disabled(library.operation != nil || reader.deletingLocalModel(model.id, in: library))
                }
                if library.searchResults != nil {
                    Button(reader.text("Show Search Results"), action: library.clearInspection)
                        .disabled(library.operation != nil)
                }
            }
        } else {
            let searched = library.searchResults != nil
            let candidates = library.searchResults?.map(\.id) ?? library.suggestions
            if searched || !candidates.isEmpty {
                Section(reader.text(searched ? "Search Results" : "Suggested Models")) {
                    if candidates.isEmpty, library.notice == nil {
                        Text(reader.text("No compatible models found.")).foregroundStyle(.secondary)
                    }
                    ForEach(candidates, id: \.self) { id in
                        HStack {
                            modelIdentity(id)
                            Spacer()
                            Button(reader.text(searched ? "Details" : "Check")) { library.inspect(id) }
                                .accessibilityLabel(reader.text(searched ? "Details for model \(id)" : "Check model \(id)"))
                        }
                        .disabled(library.operation != nil)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func voiceLanguages(_ summary: VoiceLanguageSummary?) -> some View {
        if let summary, let list = summary.list(in: reader.language) {
            LabeledContent(reader.text(VoiceLanguageSummary.recommendsLanguage(for: summary.kind)
                                       ? "Recommended voice languages" : "Voice languages")) {
                Text(list).fixedSize(horizontal: false, vertical: true)
            }
            .font(.callout)
            .foregroundStyle(.secondary)
        }
    }

    private func modelIdentity(_ id: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(library.name(for: id)).fontWeight(.medium)
            Text(id).font(.caption).foregroundStyle(.secondary)
        }
    }

    private func modelDetails(_ name: String, bytes: Int64) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(name).fontWeight(.medium)
            Text(sizeText(bytes))
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private func operationStatus(_ operation: LocalModelLibrary.Operation) -> some View {
        switch operation {
        case .refresh:
            ProgressView(reader.text("Verifying local models…"))
        case .search:
            ProgressView(reader.text("Finding compatible models…"))
        case .inspect(let id):
            ProgressView(reader.text("Checking \(library.name(for: id))…"))
        case .download(let id, _):
            ModelTransfer(reader: reader, library: library, name: library.name(for: id))
        case .delete(let id):
            ProgressView(reader.text("Moving \(library.name(for: id)) to the Trash…"))
        }
    }
}

private func sizeText(_ bytes: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
}

private struct ModelTransfer: View {
    @ObservedObject var reader: Reader
    @ObservedObject var library: LocalModelLibrary
    let name: String

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            if library.isCancellingDownload {
                ProgressView(reader.text("Cancelling download…"))
            } else {
                if library.inspection?.id == library.downloadID, library.inspection?.bytes == 0,
                   library.downloadProgress?.stage != .verifying,
                   (library.downloadProgress?.totalBytes ?? 0) == 0, (library.downloadProgress?.receivedBytes ?? 0) == 0 {
                    ProgressView(reader.text("Reusing cached files for \(name)…"))
                        .progressViewStyle(.linear)
                } else {
                    downloadProgress(name)
                }
                if library.canCancelDownload {
                    Button(reader.text("Cancel Download"), action: library.cancelDownload)
                        .disabled(library.downloadProgress?.stage == .verifying)
                }
            }
        }
    }

    @ViewBuilder
    private func downloadProgress(_ name: String) -> some View {
        switch library.downloadProgress?.stage {
        case .none:
            ProgressView(reader.text("Preparing \(name) for download…"))
                .progressViewStyle(.linear)
        case .transferring:
            if let progress = library.downloadProgress, progress.totalBytes > 0 {
                let percent = Int(progress.fraction * 100)
                ProgressView(value: progress.fraction) {
                    Text(reader.text("Downloading \(name)…"))
                } currentValueLabel: {
                    Text("\(sizeText(progress.receivedBytes)) / \(sizeText(progress.totalBytes)) · \(percent)%")
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
                .progressViewStyle(.linear)
                .accessibilityValue(Text("\(percent)%"))
            } else {
                VStack(alignment: .leading, spacing: 4) {
                    ProgressView(reader.text("Downloading \(name)…"))
                        .progressViewStyle(.linear)
                    if let progress = library.downloadProgress, progress.receivedBytes > 0 {
                        Text(reader.text("Downloaded so far \(sizeText(progress.receivedBytes))"))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        case .verifying:
            ProgressView(reader.text("Verifying \(name)…"))
                .progressViewStyle(.linear)
        }
    }
}

struct ShortcutRecorder: NSViewRepresentable {
    let label: String
    let actionName: LocalizedStringResource
    let language: AppLanguage
    let onRecord: (Shortcut) -> Void

    func makeNSView(context: Context) -> RecorderButton {
        RecorderButton()
    }

    func updateNSView(_ view: RecorderButton, context: Context) {
        view.current = label
        view.actionName = actionName
        view.language = language
        view.commit = onRecord
        view.updateLabel()
    }
}

@MainActor
final class RecorderButton: NSButton {
    var current = ""
    var actionName: LocalizedStringResource = ""
    var language = AppLanguage.english
    var commit: ((Shortcut) -> Void)?
    private var prompt: LocalizedStringResource?
    private var recording: Bool { prompt != nil }
    private static let shortcutModifiers: NSEvent.ModifierFlags = [.control, .option, .command]

    init() {
        super.init(frame: .zero)
        bezelStyle = .rounded
        target = self
        action = #selector(begin)
    }

    required init?(coder: NSCoder) { nil }
    override var acceptsFirstResponder: Bool { true }

    @objc func begin() {
        guard window?.makeFirstResponder(self) == true else { return }
        showPrompt("Recording (Esc)")
    }

    override func keyDown(with event: NSEvent) {
        if recording {
            handleRecordingKey(event)
        } else if !event.isARepeat,
                  event.modifierFlags.intersection([.control, .option, .command, .shift]).isEmpty,
                  [kVK_Space, kVK_Return, kVK_ANSI_KeypadEnter].contains(Int(event.keyCode)) {
            begin()
        } else {
            super.keyDown(with: event)
        }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard recording, window?.firstResponder === self else { return super.performKeyEquivalent(with: event) }
        handleRecordingKey(event)
        return true
    }

    override func resignFirstResponder() -> Bool {
        endRecording()
        return super.resignFirstResponder()
    }

    func recordIfActive(_ shortcut: Shortcut) -> Bool {
        guard recording else { return false }
        endRecording()
        commit?(shortcut)
        return true
    }

    func endRecording() {
        prompt = nil
        updateLabel()
    }

    func updateLabel() {
        if let prompt {
            title = language.text(prompt)
            setAccessibilityLabel(language.text("\(actionName) shortcut, \(prompt)"))
        } else {
            title = current
            setAccessibilityLabel(language.text("Change the shortcut for \(actionName), currently \(current)"))
        }
    }

    private func handleRecordingKey(_ event: NSEvent) {
        guard !event.isARepeat else { return }
        switch Int(event.keyCode) {
        case kVK_Escape:
            endRecording()
        case kVK_Tab where event.modifierFlags.intersection(Self.shortcutModifiers).isEmpty:
            endRecording()
            if event.modifierFlags.contains(.shift) {
                window?.selectKeyView(preceding: self)
            } else {
                window?.selectKeyView(following: self)
            }
        default:
            if let shortcut = Shortcut(event: event) {
                _ = recordIfActive(shortcut)
            } else {
                showPrompt("Press keys (Esc)")
            }
        }
    }

    private func showPrompt(_ prompt: LocalizedStringResource) {
        self.prompt = prompt
        updateLabel()
    }
}
