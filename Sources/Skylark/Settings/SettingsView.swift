import AppKit
import SkylarkCore
import SwiftUI

/// Settings window — a sidebar (`NavigationSplitView`) of sections with grouped
/// "cards" in the detail pane, matching the modern macOS System-Settings look.
/// Dictionary/Modes are absent (not disabled) when persistence couldn't open,
/// matching the graceful degradation the rest of the app uses for a missing DB.
struct SettingsView: View {
    @Bindable var controller: AppController
    let client: OpenRouterClient
    /// Opens on General, unless headless QA asks for a specific pane by name
    /// (`SKYLARK_SETTINGS_PANE=models`, set via `open --env`) — a machine
    /// without Accessibility access cannot click the sidebar.
    @State private var selection: Pane? =
        Pane(rawValue: ProcessInfo.processInfo.environment["SKYLARK_SETTINGS_PANE"] ?? "") ?? .general

    enum Pane: String, Hashable, Identifiable, CaseIterable {
        case general, insights, models, audio, dictionary, snippets, modes, history, account
        var id: String { rawValue }

        var title: String {
            switch self {
            case .general: return "General"
            case .insights: return "Insights"
            case .models: return "Models"
            case .audio: return "Audio"
            case .dictionary: return "Dictionary"
            case .snippets: return "Snippets"
            case .modes: return "Modes"
            case .history: return "History"
            case .account: return "Account"
            }
        }

        var icon: String {
            switch self {
            case .general: return "gearshape.fill"
            case .insights: return "chart.bar.fill"
            case .models: return "cpu.fill"
            case .audio: return "waveform"
            case .dictionary: return "character.book.closed.fill"
            case .snippets: return "scissors"
            case .modes: return "switch.2"
            case .history: return "clock.fill"
            case .account: return "person.crop.circle.fill"
            }
        }

        /// System-Settings-style tile tint behind the sidebar icon.
        var tint: Color {
            switch self {
            case .general: return .gray
            case .insights: return .purple
            case .models: return .indigo
            case .audio: return .pink
            case .dictionary: return .brown
            case .snippets: return .teal
            case .modes: return .cyan
            case .history: return .orange
            case .account: return .blue
            }
        }
    }

    private var panes: [Pane] {
        Pane.allCases.filter { pane in
            switch pane {
            case .dictionary: return controller.dictionaryStore != nil
            case .snippets: return controller.snippetStore != nil
            case .modes: return controller.modeStore != nil
            case .insights: return controller.statsStore != nil
            default: return true
            }
        }
    }

    var body: some View {
        NavigationSplitView {
            List(selection: $selection) {
                ForEach(panes) { pane in
                    SidebarRow(pane: pane).tag(pane)
                }
            }
            .navigationSplitViewColumnWidth(min: 180, ideal: 196, max: 220)
            .safeAreaInset(edge: .bottom) { sidebarFooter }
            // The sidebar is fixed — there's no reason to collapse it, so drop
            // the automatic toggle button from the toolbar.
            .toolbar(removing: .sidebarToggle)
        } detail: {
            detail(for: selection ?? .general)
                .navigationTitle((selection ?? .general).title)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(width: 760, height: 600)
        .onChange(of: controller.requestedSettingsPane, initial: true) { _, requested in
            guard let requested, let pane = Pane(rawValue: requested) else { return }
            selection = pane
            controller.clearSettingsPaneRequest()
        }
    }

    private var sidebarFooter: some View {
        HStack(spacing: 6) {
            Image(nsImage: SkylarkMark.sized(height: 13))
                .renderingMode(.template)
                .foregroundStyle(.secondary)
            Text("Skylark \(Bundle.main.shortVersion)")
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }

    @ViewBuilder
    private func detail(for pane: Pane) -> some View {
        switch pane {
        case .general:
            GeneralPane(controller: controller)
        case .insights:
            InsightsView(controller: controller)
        case .models:
            ModelsPane(controller: controller)
        case .audio:
            AudioPane(controller: controller)
        case .dictionary:
            if let store = controller.dictionaryStore {
                ScrollView {
                    DictionaryView(
                        store: store,
                        learnFromCorrections: Binding(
                            get: { controller.learnFromCorrectionsEnabled },
                            set: { controller.setLearnFromCorrections($0) }
                        ),
                        shareWithCloudSpeech: Binding(
                            get: { controller.shareDictionaryWithCloudSpeech },
                            set: { controller.setShareDictionaryWithCloudSpeech($0) }
                        ),
                        deepVocabMatching: Binding(
                            get: { controller.deepVocabEnabled },
                            set: { controller.setDeepVocabEnabled($0) }
                        )
                    )
                    .padding(20)
                }
            }
        case .snippets:
            if let store = controller.snippetStore {
                ScrollView { SnippetsView(store: store).padding(20) }
            }
        case .modes:
            if let store = controller.modeStore {
                ScrollView { ModesView(store: store, cleanupModels: controller.cleanupModels).padding(20) }
            }
        case .history:
            HistoryPane(controller: controller)
        case .account:
            AccountPane(controller: controller, client: client)
        }
    }
}

/// Sidebar entry with a System-Settings-style colored icon tile.
private struct SidebarRow: View {
    let pane: SettingsView.Pane

    var body: some View {
        HStack(spacing: 8) {
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .fill(pane.tint.gradient)
                .frame(width: 22, height: 22)
                .overlay(
                    Image(systemName: pane.icon)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.white)
                )
            Text(pane.title)
        }
        .padding(.vertical, 1)
    }
}

// MARK: - General

private struct GeneralPane: View {
    @Bindable var controller: AppController

    /// Sentinel for the mouse-trigger picker's "None" row (no binding).
    private static let mouseOffTag = "off"

    /// Whether macOS itself has the Fn key bound to Change Input Source / Show
    /// Emoji & Symbols / Start Dictation (`System Settings ▸ Keyboard`) — that
    /// system action fights Skylark's Fn trigger for the same key-down. This
    /// is system state, not a Skylark setting, so it stays a plain view-local
    /// `@State` refreshed on appear rather than an `AppController`-observed
    /// property (see CLAUDE.md's computed-UserDefaults-in-@Observable trap).
    @State private var systemFnActionConfigured = false

    /// True only when the conflict is actually relevant: macOS owns the Fn
    /// key AND one of Skylark's own hotkey bindings is also Fn.
    private var fnConflictBannerVisible: Bool {
        guard systemFnActionConfigured else { return false }
        return controller.hotkeyKeyboard == .fn || controller.hotkeyCommand == .fn
    }

    /// Reads `com.apple.HIToolbox AppleFnUsageType` via `CFPreferencesCopyAppValue`
    /// (never shells out to `defaults`). Non-zero means macOS has the Fn key
    /// assigned to one of its own actions.
    private static func isSystemFnActionConfigured() -> Bool {
        guard let value = CFPreferencesCopyAppValue(
            "AppleFnUsageType" as CFString,
            "com.apple.HIToolbox" as CFString
        ) as? Int else {
            return false
        }
        return value != 0
    }

    /// Whether the current configuration routes anything through OpenRouter.
    private var usesCloud: Bool {
        if controller.cleanupOverride == "cloud" { return true }
        if case .cloud = controller.currentSTT { return true }
        return false
    }

    var body: some View {
        Form {
            Section {
                ShortcutRecorderRow(controller: controller)
                Picker("Mouse (optional)", selection: Binding(
                    get: { controller.hotkeyMouse?.rawValue ?? Self.mouseOffTag },
                    set: { raw in
                        controller.setHotkeyMouse(raw == Self.mouseOffTag ? nil : HotkeyBinding(rawValue: raw))
                    }
                )) {
                    Text("None").tag(Self.mouseOffTag)
                    ForEach(HotkeyBinding.mouseOptions, id: \.rawValue) { option in
                        Text(option.displayName).tag(option.rawValue)
                    }
                }
                if fnConflictBannerVisible {
                    VStack(alignment: .leading, spacing: 6) {
                        Label(
                            "macOS is also using the Fn key (Change Input Source, Emoji & Symbols, or Dictation) — the two can fight over the same key press.",
                            systemImage: "exclamationmark.triangle.fill"
                        )
                        .font(.caption)
                        .foregroundStyle(.orange)
                        Button("Open Keyboard Settings…") {
                            if let url = URL(string: "x-apple.systempreferences:com.apple.Keyboard-Settings.extension") {
                                NSWorkspace.shared.open(url)
                            }
                        }
                        .font(.caption)
                    }
                }
                Picker("Hands-free stops after", selection: Binding(
                    get: { controller.handsFreeSilenceSeconds },
                    set: { controller.setHandsFreeSilenceSeconds($0) }
                )) {
                    Text("1 second").tag(1)
                    Text("2 seconds").tag(2)
                    Text("3 seconds").tag(3)
                }
                .pickerStyle(.segmented)
                Text("How long a pause ends a hands-free dictation. Push-to-talk is not affected.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } header: {
                Text("Dictation shortcut")
            } footer: {
                Text("Hold to talk; double-tap to lock hands-free; Esc cancels. Keyboard and mouse triggers are interchangeable.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section {
                ShortcutRecorderRow(
                    controller: controller,
                    label: "Command key",
                    currentDisplayName: controller.hotkeyCommand?.displayName ?? "None",
                    onCapture: { controller.setHotkeyCommand($0) },
                    onClear: { controller.setHotkeyCommand(nil) }
                )
                if controller.hotkeyCommand == nil {
                    Text("Not set. Assign a key to rewrite selected text by voice: select text, hold the key, say what to change.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text("Voice command shortcut")
            } footer: {
                Text("Hold and speak an instruction to rewrite selected text or generate text at the cursor. With a cloud cleanup model, the selected text and your instruction are sent to that model; with local cleanup they stay on this Mac.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section {
                ShortcutRecorderRow(
                    controller: controller,
                    label: "Cycle cleanup",
                    currentDisplayName: controller.hotkeyCycleCleanup?.displayName ?? "None",
                    onCapture: { controller.setHotkeyCycleCleanup($0) },
                    onClear: { controller.setHotkeyCycleCleanup(nil) }
                )
            } header: {
                Text("Cleanup model shortcut")
            } footer: {
                Text("Optional. Each press moves the active cleanup one step through the same list as the Cleanup picker: Match app mode, Off, each on-device model, then your cloud models when an OpenRouter key is stored. It names the new choice in the menu bar. If it collides with the dictation or voice-command shortcut, those win.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Recording indicator") {
                Picker("Style", selection: Binding(
                    get: { controller.hud.style },
                    set: { controller.setHUDStyle($0) }
                )) {
                    ForEach(HUDStyle.allCases) { style in
                        Text(style.label).tag(style)
                    }
                }
                .pickerStyle(.segmented)
                Toggle("Show idle pill between dictations", isOn: Binding(
                    get: { controller.hud.showIdlePill },
                    set: { controller.setHUDShowIdlePill($0) }
                ))
                .disabled(controller.hud.style == .hidden)
                if controller.hud.style == .hidden {
                    Text("The idle pill is drawn in the recording indicator, so it is off while the indicator is hidden.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section {
                Toggle("Spoken “press enter” command", isOn: Binding(
                    get: { controller.pressEnterEnabled },
                    set: { controller.setPressEnterEnabled($0) }
                ))
                Toggle("Pause music while dictating", isOn: Binding(
                    get: { controller.pauseMediaEnabled },
                    set: { controller.setPauseMediaEnabled($0) }
                ))
            } header: {
                Text("Behavior")
            } footer: {
                Text("End a dictation with “press enter” to send it as a message. Music pause covers Music and Spotify and asks for an Automation permission the first time.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section {
                Picker("Speech engine", selection: Binding(
                    get: { controller.currentSTT },
                    set: { controller.selectSTT($0) }
                )) {
                    // Grouped, not prefixed: the section header carries "local
                    // vs cloud" once instead of every row repeating it. The
                    // Groq row keeps a "— Groq" tail because a collapsed picker
                    // shows only the row label, and without it the two
                    // Whisper turbo rows would be indistinguishable once closed.
                    // Only engines that can run are offered (`SpeechEngineOptions`).
                    let options = controller.speechEngineOptions
                    Section("On this Mac") {
                        ForEach(options.onDevice, id: \.self) { choice in
                            Text(SpeechEngineOptions.onDeviceLabel(choice)).tag(choice)
                        }
                    }
                    if options.groqDirect {
                        Section("Cloud · Groq direct") {
                            Text("Whisper large-v3-turbo — Groq").tag(STTChoice.groqDirect)
                        }
                    }
                    Section("Cloud · OpenRouter") {
                        ForEach(options.openRouter) { entry in
                            Text(entry.label).tag(STTChoice.cloud(slug: entry.slug))
                        }
                    }
                }
                if controller.speechEngineOptions.needsOpenRouterKey {
                    Text("Cloud speech engines appear here once you add an OpenRouter key in Account.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text("Speech")
            }

            Section("Cleanup") {
                // One picker, one meaning: this replaced a tier picker plus a
                // separate model picker that silently rewrote each other. Same
                // options, order and availability rules as the menu bar.
                Picker("Cleanup", selection: Binding(
                    get: { controller.selectedCleanupOption },
                    set: { controller.selectCleanupOption($0) }
                )) {
                    let options = controller.cleanupPickerOptions
                    Text(CleanupCycleOption.raw.menuLabel).tag(CleanupCycleOption.raw)
                    Text(CleanupCycleOption.auto.menuLabel).tag(CleanupCycleOption.auto)
                    Section("On this Mac") {
                        ForEach(options.filter(\.isOnDevice)) { option in
                            Text(option.menuLabel).tag(option)
                        }
                    }
                    if controller.hasAPIKey {
                        Section("Cloud · OpenRouter") {
                            ForEach(options.filter(\.isCloud)) { option in
                                Text(option.menuLabel).tag(option)
                            }
                        }
                    }
                }
                if !controller.hasAPIKey {
                    Text("Cloud cleanup models appear here once you add an OpenRouter key in Account.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if usesCloud, !controller.hasAPIKey {
                    Label(
                        "No API key stored — cloud selections fall back to local. Add a key in Account.",
                        systemImage: "exclamationmark.triangle.fill"
                    )
                    .font(.caption)
                    .foregroundStyle(.orange)
                }
                if controller.cleanupOverride == "auto" {
                    // Auto resolves to the frontmost app's MODE, and every mode
                    // ships set to on-device. A user who picks a cloud model in
                    // "Speech & cleanup" and leaves this on Auto gets on-device
                    // cleanup forever while Settings shows them a cloud model —
                    // the silent mismatch this note exists to end.
                    Label(
                        "Match app mode uses each app's mode (Settings → Modes), and modes ship set to on-device cleanup. "
                            + "Pick a model here to use it everywhere.",
                        systemImage: "info.circle"
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
                Picker("Cleanup intensity", selection: Binding(
                    get: { controller.cleanupIntensity },
                    set: { controller.setCleanupIntensity($0) }
                )) {
                    Text("Light").tag(CleanupIntensity.light)
                    Text("Standard").tag(CleanupIntensity.standard)
                    Text("High").tag(CleanupIntensity.high)
                }
                .pickerStyle(.segmented)
                .disabled(controller.cleanupOverride == "raw")
                Text(controller.cleanupIntensity.caption)
                if controller.cleanupOverride != "raw", controller.cleanupIntensity != .light {
                    // Cleanup resolves a self-correction only when a cue word
                    // marks it; a pause and a restated phrase read as intended
                    // text. Teach the cue words where cleanup is configured.
                    Label(
                        "To correct yourself, say “I mean”, “actually”, “scratch that” or “correction”, then the right words. "
                            + "Pausing and repeating the phrase isn't recognized as a correction.",
                        systemImage: "lightbulb"
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
                Picker("Cleanup timeout", selection: Binding(
                    get: { controller.cleanupTimeoutSeconds },
                    set: { controller.setCleanupTimeout(seconds: $0) }
                )) {
                    Text("1 second").tag(1)
                    Text("2 seconds").tag(2)
                    Text("3 seconds").tag(3)
                    Text("5 seconds").tag(5)
                    Text("10 seconds").tag(10)
                    Text("30 seconds").tag(30)
                    Text("Off — wait for cleanup").tag(0)
                }
                .disabled(controller.cleanupOverride == "raw")
                Text("The longest a paste waits for cleanup, in total. If cleanup runs out of time your words are pasted as spoken; if it fails quickly, another engine gets the time that is left. Before anything is on screen the wait is always capped at 10 seconds; “30 seconds” and “Off” apply in full only after raw text is already visible.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Toggle("Use local cleanup when the cloud is slow", isOn: Binding(
                    get: { controller.parallelLocalCleanupEnabled },
                    set: { controller.setParallelLocalCleanupEnabled($0) }
                ))
                .disabled(controller.cleanupOverride == "raw" || controller.cleanupOverride == "local")
                Text("If a cloud cleanup takes longer than about a second, your Mac starts cleaning the same words and whichever finishes first is pasted. The cleanup timeout still applies.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Toggle("Use on-screen context", isOn: Binding(
                    get: { controller.contextAwareCleanupEnabled },
                    set: { controller.setContextAwareCleanupEnabled($0) }
                ))
                Text("Reads the text around your cursor (via Accessibility) so dictation continues sentences naturally and matches spellings already in the field. The context is used only for this cleanup pass — never stored. With a cloud cleanup model it is sent to that model.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section {
                Toggle("Translate dictation", isOn: Binding(
                    get: { controller.translateEnabled },
                    set: { controller.setTranslateEnabled($0) }
                ))
                Picker("Target language", selection: Binding(
                    get: { controller.translateTargetLanguage },
                    set: { controller.setTranslateTargetLanguage($0) }
                )) {
                    ForEach(TranslationLanguage.codes, id: \.self) { code in
                        Text(TranslationLanguage.displayName(code)).tag(code)
                    }
                }
                .disabled(!controller.translateEnabled)
            } header: {
                Text("Translation")
            } footer: {
                Text("Cleans up your dictation and translates it to the target language before typing it. Uses your selected cleanup model — with a Local tier this runs fully on-device. Cloud models translate best; on-device translation is usable for European languages but unreliable for Japanese, Chinese, and Korean (failed translations fall back to your original words).")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Feedback") {
                Toggle("Play start/stop sounds", isOn: Binding(
                    get: { controller.soundEffectsEnabled },
                    set: { controller.setSoundEffectsEnabled($0) }
                ))
                Picker("Start sound", selection: Binding(
                    get: { controller.soundStartID },
                    set: { controller.setSoundStart($0) }
                )) {
                    ForEach(SoundEffects.catalog) { cue in Text(cue.label).tag(cue.id) }
                }
                .disabled(!controller.soundEffectsEnabled)
                Picker("Stop sound", selection: Binding(
                    get: { controller.soundStopID },
                    set: { controller.setSoundStop($0) }
                )) {
                    ForEach(SoundEffects.catalog) { cue in Text(cue.label).tag(cue.id) }
                }
                .disabled(!controller.soundEffectsEnabled)
                HStack {
                    Text("Volume")
                    Slider(
                        value: Binding(
                            get: { controller.soundVolume },
                            set: { controller.setSoundVolume($0) }
                        ),
                        in: 0...1
                    ) { editing in
                        // Audition on release, not on every tick.
                        if !editing { controller.previewSoundVolume() }
                    }
                    Image(systemName: "speaker.wave.2")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .disabled(!controller.soundEffectsEnabled)
            }

            Section("Launch") {
                Toggle("Launch Skylark at login", isOn: Binding(
                    get: { controller.launchAtLoginStatus == .enabled },
                    set: { controller.setLaunchAtLogin($0) }
                ))
                if let footnote = controller.launchAtLoginFootnote {
                    Text(footnote)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
        .onAppear {
            systemFnActionConfigured = Self.isSystemFnActionConfigured()
        }
    }
}

// MARK: - History

private struct HistoryPane: View {
    @Bindable var controller: AppController
    @State private var confirmDeleteAudio = false
    @State private var recent: [HistoryRecord] = []

    var body: some View {
        Form {
            Section {
                if recent.isEmpty {
                    Text("No dictations yet.")
                        .font(.callout)
                        .foregroundStyle(.tertiary)
                } else {
                    ForEach(recent) { record in
                        RecentDictationRow(record: record)
                    }
                }
                Button("Open Full History…") { controller.showHistory() }
            } header: {
                Text("Recent dictations")
            } footer: {
                Text("Speech and cleanup show the engines that actually ran — a fallback here means the selected model didn't. The full history window adds search, playback, and editing.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section {
                Picker("Keep history for", selection: Binding(
                    get: { controller.retentionDays },
                    set: { controller.setRetentionDays($0) }
                )) {
                    Text("Forever").tag(0)
                    Text("90 days").tag(90)
                    Text("30 days").tag(30)
                    Text("7 days").tag(7)
                }
            } header: {
                Text("Retention")
            } footer: {
                Text("Older dictations (and any retained audio) are deleted automatically.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section {
                Toggle("Learn corrections automatically", isOn: Binding(
                    get: { controller.dictionaryAutoLearn },
                    set: { controller.setDictionaryAutoLearn($0) }
                ))
            } header: {
                Text("Dictionary learning")
            } footer: {
                Text("When you fix a word while editing a transcript in History, add the correction to the Dictionary without asking.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Audio retention") {
                Toggle("Keep audio recordings", isOn: Binding(
                    get: { controller.audioRetentionEnabled },
                    set: { controller.setAudioRetentionEnabled($0) }
                ))
                Text("Stores each dictation's audio on this Mac (Application Support/Skylark/Audio) so you can replay or re-transcribe it from History. Deleted automatically after the retention period. Nothing is uploaded.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Picker("Delete audio after", selection: Binding(
                    get: { controller.audioRetentionDays },
                    set: { controller.setAudioRetentionDays($0) }
                )) {
                    Text("7 days").tag(7)
                    Text("30 days").tag(30)
                    Text("90 days").tag(90)
                }
                .disabled(!controller.audioRetentionEnabled)
                Text("Turning this off deletes all stored audio (your text history stays).")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button("Delete all stored audio…", role: .destructive) { confirmDeleteAudio = true }
                    .confirmationDialog(
                        "Delete all stored audio?",
                        isPresented: $confirmDeleteAudio,
                        titleVisibility: .visible
                    ) {
                        Button("Delete", role: .destructive) { controller.deleteAllStoredAudio() }
                        Button("Cancel", role: .cancel) {}
                    } message: {
                        Text("History entries stay; only the audio files are removed.")
                    }
            }
        }
        .formStyle(.grouped)
        .task {
            recent = (try? await controller.historyStore?.recent(limit: 8)) ?? []
        }
    }
}

/// One recent dictation with engine/cleanup provenance badges.
private struct RecentDictationRow: View {
    let record: HistoryRecord

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(record.cleanText ?? record.rawText)
                .font(.system(size: 12))
                .lineLimit(1)
            HStack(spacing: 6) {
                Text(record.timestamp, format: .relative(presentation: .named))
                if let app = record.appName {
                    Text("·")
                    Text(app)
                }
                badge("waveform", Self.engineLabel(record.engine))
                badge("sparkles", Self.cleanupLabel(record.cleanupEngine))
            }
            .font(.caption2)
            .foregroundStyle(.secondary)
        }
        .padding(.vertical, 1)
    }

    private func badge(_ icon: String, _ text: String) -> some View {
        HStack(spacing: 3) {
            Image(systemName: icon).font(.system(size: 8))
            Text(text)
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 1.5)
        .background(Capsule().fill(.secondary.opacity(0.15)))
    }

    /// Friendly label for the STT engine string stored on the row.
    static func engineLabel(_ engine: String) -> String {
        switch engine {
        case "parakeet": return "Parakeet · local"
        case "whisperkit": return "Whisper · local"
        case "appleSpeech": return "Apple Speech · local"
        case "stub": return "stub"
        default: return shortSlug(engine) + " · cloud"
        }
    }

    /// Friendly label for the cleanup engine ("raw"/"local[:engine]"/slug/"snippet").
    static func cleanupLabel(_ engine: String?) -> String {
        switch engine {
        case nil: return "no cleanup"
        case "raw": return "raw"
        // Rows written before per-engine provenance existed only say "local".
        // They genuinely could have been any on-device engine, so name the tier
        // rather than guessing Apple Intelligence and telling the reader — under
        // a caption that says a fallback means the selected model didn't run —
        // that their Qwen model was skipped when it wasn't.
        case "local": return "on-device"
        case "local:apple": return "Apple Intelligence"
        case let .some(id) where id.hasPrefix("local:"):
            let modelID = String(id.dropFirst("local:".count))
            return LocalCleanupModel.model(id: modelID)?.displayName ?? modelID
        case "snippet": return "snippet"
        case let .some(slug): return shortSlug(slug) + " · cloud"
        }
    }

    private static func shortSlug(_ slug: String) -> String {
        slug.split(separator: "/").last.map(String.init) ?? slug
    }
}

// MARK: - Models

private struct ModelsPane: View {
    @Bindable var controller: AppController

    private static let costCaption = "Estimated cost assumes ~10 min of dictation/day (~5 hrs/month)."

    var body: some View {
        Form {
            Section {
                ModelRow(controller: controller, model: .parakeet)
                ModelRow(controller: controller, model: .whisper)
                AppleSpeechRow(controller: controller)
            } header: {
                Text("Speech engines · on device")
            } footer: {
                Text("Downloaded once and stored locally under Application Support/Skylark. Runs fully offline. Apple Speech's language asset is managed by macOS instead.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section {
                Text(Self.costCaption)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                ForEach(controller.sttModels) { entry in
                    InfoModelRow(label: entry.label, info: ModelInfo.cloudSTT[entry.slug], requiresAPIKey: true)
                }
            } header: {
                Text("Speech engines · cloud")
            } footer: {
                Text("Cloud speech runs on OpenRouter, not on this Mac. Add an API key in Account to use it.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section {
                AppleCleanupEngineRow(controller: controller)
                ForEach(LocalCleanupModel.all) { model in
                    QwenCleanupModelRow(controller: controller, model: model)
                }
                if controller.localCleanupEngine.model != nil {
                    Toggle("Keep selected cleanup model ready", isOn: Binding(
                        get: { controller.keepLocalCleanupLoaded },
                        set: { controller.setKeepLocalCleanupLoaded($0) }
                    ))
                }
                LocalCleanupComparisonGrid()
            } header: {
                Text("Cleanup · on device")
            } footer: {
                Text(controller.keepLocalCleanupLoaded
                     ? "Downloaded models run fully offline. The selected model loads when Skylark opens and stays in memory until you switch models or quit."
                     : "Downloaded models run fully offline. The selected model unloads after 5 minutes idle. When cold, cleanup uses Apple Intelligence immediately while the model loads for next time. If Fn is your dictation key, tap it once to load the model without dictating.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section {
                Text(Self.costCaption)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                ForEach(controller.cleanupModels) { entry in
                    InfoModelRow(label: entry.label, info: ModelInfo.cloudCleanup[entry.slug], requiresAPIKey: true)
                }
            } header: {
                Text("Cleanup · cloud")
            } footer: {
                Text("Cloud cleanup runs on OpenRouter, not on this Mac. Add an API key in Account to use it.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section {
                ModelRow(controller: controller, model: .vad)
                ModelRow(controller: controller, model: .deepVocab)
            } header: {
                Text("Utility")
            } footer: {
                Text("Deep Vocabulary is downloaded only when you turn on deep vocabulary matching in Dictionary. Deleting it turns that feature off.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}

private struct ModelRow: View {
    @Bindable var controller: AppController
    let model: AppController.ManagedModel

    private var state: AppController.ManagedModelState {
        controller.modelStates[model] ?? .notDownloaded
    }

    private var info: ModelInfo.Entry? { ModelInfo.onDevice[model] }

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(model.label).font(.system(size: 13, weight: .medium))
                Text(statusText).font(.caption).foregroundStyle(.secondary)
                if let info {
                    Text(info.description).font(.caption).foregroundStyle(.secondary)
                    ScoreRow(info: info)
                }
                if canUpgrade {
                    Text("Parakeet Ultra makes fewer mistakes at the same speed. It downloads in the background and then replaces this version.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 8)
            if canUpgrade {
                if let progress = controller.parakeetUpgradeProgress {
                    Text("\(Int((progress * 100).rounded()))%").font(.caption).foregroundStyle(.secondary)
                    ProgressView().controlSize(.small)
                } else {
                    Button("Upgrade (\(model.approxSize))") { controller.upgradeParakeet() }
                }
            }
            actions
        }
        .padding(.vertical, 2)
    }

    /// An older Parakeet is installed and Ultra isn't.
    private var canUpgrade: Bool {
        guard model == .parakeet, case .ready = state else { return false }
        return controller.parakeetVariant == .v3
    }

    private var statusText: String {
        if model == .parakeet, case let .ready(bytes) = state {
            return "Ready · \(controller.parakeetVariant.label) · \(SettingsFormat.bytes(bytes))"
        }
        switch state {
        case .notDownloaded:
            return "Not downloaded · \(model.approxSize)"
        case let .downloading(progress):
            return "Downloading \(Int((progress * 100).rounded()))%"
        case .preparing:
            return "Preparing…"
        case let .ready(bytes):
            // Some engines (FluidAudio Parakeet) install to a path we can't
            // measure precisely; fall back to the approximate size rather than
            // showing a misleading "Zero KB".
            return bytes > 0 ? "Ready · \(SettingsFormat.bytes(bytes))" : "Ready · \(model.approxSize)"
        }
    }

    @ViewBuilder
    private var actions: some View {
        switch state {
        case .notDownloaded:
            Button("Download") { controller.downloadModel(model) }
        case .downloading, .preparing:
            ProgressView().controlSize(.small)
        case .ready:
            Button("Delete") { controller.deleteModel(model) }
                .disabled(controller.isModelInUse(model))
                .help(controller.isModelInUse(model) ? "In use by the current speech engine" : "")
        }
    }
}

/// Row for the macOS-managed Apple Speech engine. Like `ModelRow` it offers a
/// Download action (which installs the OS language asset) and shows progress,
/// but there's no size or delete — the asset is system-managed and removed in
/// System Settings, not here. Shows the resolved locale.
private struct AppleSpeechRow: View {
    @Bindable var controller: AppController

    private var state: AppController.ManagedModelState {
        controller.modelStates[.appleSpeech] ?? .notDownloaded
    }

    private let info = ModelInfo.appleSpeech

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Apple Speech").font(.system(size: 13, weight: .medium))
                Text(statusText).font(.caption).foregroundStyle(.secondary)
                Text(info.description).font(.caption).foregroundStyle(.secondary)
                ScoreRow(info: info)
            }
            Spacer(minLength: 8)
            actions
        }
        .padding(.vertical, 2)
    }

    private var statusText: String {
        switch state {
        case .notDownloaded:
            return "Not installed · language \(controller.appleSpeechLocale) · system-managed"
        case let .downloading(progress):
            return "Downloading \(Int((progress * 100).rounded()))%"
        case .preparing:
            return "Preparing…"
        case .ready:
            return "Installed · language \(controller.appleSpeechLocale) · system-managed"
        }
    }

    @ViewBuilder
    private var actions: some View {
        switch state {
        case .notDownloaded:
            Button("Download") { controller.downloadModel(.appleSpeech) }
        case .downloading, .preparing:
            ProgressView().controlSize(.small)
        case .ready:
            // No delete: the asset belongs to macOS.
            EmptyView()
        }
    }
}

/// Apple Foundation Models row in "Cleanup · on device" — always selectable
/// (no download; unavailable is a supported runtime state the backend itself
/// reports, exactly like Apple Intelligence being off elsewhere in the app).
private struct AppleCleanupEngineRow: View {
    @Bindable var controller: AppController

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Apple Intelligence").font(.system(size: 13, weight: .medium))
                Text(ModelInfo.appleIntelligence.description).font(.caption).foregroundStyle(.secondary)
                ScoreRow(info: ModelInfo.appleIntelligence)
            }
            Spacer(minLength: 8)
        }
        .padding(.vertical, 2)
    }
}

/// A downloadable GGUF row in "Cleanup · on device" — download/progress/cancel/delete
/// mirrors `ModelRow`. Selection happens in General → Cleanup, like every
/// other model; this pane only describes, downloads and deletes.
private struct QwenCleanupModelRow: View {
    @Bindable var controller: AppController
    let model: LocalCleanupModel

    private var state: AppController.ManagedModelState {
        controller.cleanupModelStates[model.id] ?? .notDownloaded
    }
    private var info: ModelInfo.Entry? { ModelInfo.qwenLocal[model.id] }

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(model.displayName).font(.system(size: 13, weight: .medium))
                Text(statusText).font(.caption).foregroundStyle(.secondary)
                if let info {
                    Text(info.description).font(.caption).foregroundStyle(.secondary)
                    ScoreRow(info: info)
                }
            }
            Spacer(minLength: 8)
            actions
        }
        .padding(.vertical, 2)
    }

    private var statusText: String {
        switch state {
        case .notDownloaded:
            return "Not downloaded · \(SettingsFormat.bytes(model.downloadBytes))"
        case let .downloading(progress):
            return "Downloading \(Int((progress * 100).rounded()))%"
        case .preparing:
            return "Preparing…"
        case let .ready(bytes):
            return "Downloaded · \(SettingsFormat.bytes(bytes > 0 ? bytes : model.downloadBytes))"
        }
    }

    @ViewBuilder
    private var actions: some View {
        switch state {
        case .notDownloaded:
            Button("Download") { controller.downloadCleanupModel(model) }
        case .downloading:
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Button("Cancel") { controller.cancelCleanupModelDownload(model) }
            }
        case .preparing:
            ProgressView().controlSize(.small)
        case .ready:
            Button("Delete") { controller.deleteCleanupModel(model) }
                .help(controller.isCleanupModelInUse(model) ? "In use. Deleting switches local cleanup back to Apple Intelligence." : "")
        }
    }
}

/// Compact quality/latency/footprint table for the local cleanup
/// tiers, shown under the "Cleanup · on device" rows so a user can see why
/// they might download one. Numbers come
/// from `ModelInfo.LocalCleanupComparison` (measured, not guessed).
private struct LocalCleanupComparisonGrid: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 4) {
                GridRow {
                    Text("Model").font(.caption).foregroundStyle(.secondary)
                    Text("Accuracy").font(.caption).foregroundStyle(.secondary)
                    Text("Speed").font(.caption).foregroundStyle(.secondary)
                    Text("Download").font(.caption).foregroundStyle(.secondary)
                    Text("Memory").font(.caption).foregroundStyle(.secondary)
                }
                ForEach(ModelInfo.LocalCleanupComparison.rows, id: \.name) { row in
                    GridRow {
                        Text(row.name).font(.caption)
                        Text("\(row.exactMatches) / \(ModelInfo.LocalCleanupComparison.corpusSize)")
                            .font(.caption).monospacedDigit()
                        Text("~\(row.avgLatencySeconds, specifier: "%.1f") s")
                            .font(.caption).monospacedDigit()
                        Text(row.downloadBytes.map(SettingsFormat.bytes) ?? "none")
                            .font(.caption).monospacedDigit()
                        Text(row.residentMemoryGB > 0 ? "~\(row.residentMemoryGB, specifier: "%.1f") GB" : "shared")
                            .font(.caption).monospacedDigit()
                    }
                }
            }
            Text("Accuracy is exact matches on Skylark's 29-case cleanup test set; speed is the average per cleanup. Apple Intelligence needs no download and is the default; S1-mini is the fastest. Qwen3 4B is the most accurate but uses about 3 GB of memory while loaded.")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Read-only informational row for a model that isn't downloadable/deletable
/// here — either a cloud (OpenRouter) model or an OS-provided one like Apple
/// Intelligence. No download/delete affordances.
private struct InfoModelRow: View {
    let label: String
    let info: ModelInfo.Entry?
    var requiresAPIKey: Bool = false

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(label).font(.system(size: 13, weight: .medium))
                if let info {
                    Text(info.description).font(.caption).foregroundStyle(.secondary)
                    ScoreRow(info: info)
                }
            }
            Spacer(minLength: 8)
            VStack(alignment: .trailing, spacing: 2) {
                if let cost = info?.costPerMonth {
                    Text(cost).font(.caption).foregroundStyle(.secondary)
                }
                if requiresAPIKey {
                    Text("Requires API key").font(.caption2).foregroundStyle(.secondary)
                }
            }
        }
        .padding(.vertical, 2)
    }
}

/// Compact "Label 4.5/5" pair for a model's two scores (Accuracy/Latency or
/// Quality/Speed), rendered as filled/half/empty dots.
private struct ScoreRow: View {
    let info: ModelInfo.Entry

    var body: some View {
        HStack(spacing: 14) {
            if let score = info.primaryScore {
                ScoreDots(label: info.primaryLabel, score: score)
            }
            if let score = info.secondaryScore {
                ScoreDots(label: info.secondaryLabel, score: score)
            }
        }
    }
}

private struct ScoreDots: View {
    let label: String
    let score: Double

    var body: some View {
        HStack(spacing: 3) {
            Text("\(label):")
                .font(.caption2)
                .foregroundStyle(.secondary)
            HStack(spacing: 1) {
                ForEach(0..<5, id: \.self) { index in
                    Image(systemName: symbolName(forDotAt: index))
                        .font(.system(size: 7))
                        .foregroundStyle(.secondary)
                }
            }
            Text(String(format: "%.1f", score))
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }
    }

    private func symbolName(forDotAt index: Int) -> String {
        let fill = score - Double(index)
        if fill >= 1 { return "circle.fill" }
        if fill >= 0.5 { return "circle.lefthalf.filled" }
        return "circle"
    }
}

// MARK: - Audio

private struct AudioPane: View {
    @Bindable var controller: AppController

    private var selectedDevice: AudioInputDevice? {
        controller.inputDevices.first { $0.uid == controller.selectedDeviceUID }
    }

    /// UID of a chosen-but-missing mic. The Picker needs an explicit row for it:
    /// a selection matching no tag renders BLANK, which would silently erase the
    /// user's choice from the UI while we're still holding on to it.
    private var missingDeviceUID: String? {
        guard let uid = controller.selectedDeviceUID, !uid.isEmpty,
              !controller.selectedDeviceAvailable
        else { return nil }
        return uid
    }

    var body: some View {
        Form {
            Section("Input device") {
                Picker("Microphone", selection: Binding(
                    get: { controller.selectedDeviceUID ?? "" },
                    set: { controller.selectInputDevice($0.isEmpty ? nil : $0) }
                )) {
                    Text("System default").tag("")
                    ForEach(controller.inputDevices) { device in
                        Text(device.isBluetooth ? "\(device.name) (Bluetooth)" : device.name)
                            .tag(device.uid)
                    }
                    if let uid = missingDeviceUID {
                        Text("\(controller.selectedDeviceName ?? uid) (unavailable)")
                            .tag(uid)
                    }
                }

                if missingDeviceUID != nil {
                    Label(
                        "This microphone is not connected. Skylark is recording from the system default until it returns.",
                        systemImage: "exclamationmark.triangle"
                    )
                    .font(.caption)
                    .foregroundStyle(.orange)
                }

                if let device = selectedDevice, device.isBluetooth {
                    Label(
                        "Bluetooth mics reduce recognition quality (HFP). Consider the built-in mic.",
                        systemImage: "exclamationmark.triangle"
                    )
                    .font(.caption)
                    .foregroundStyle(.orange)
                }
            }

            Section("Whisper Mode") {
                Toggle("Whisper Mode (boosts quiet speech)", isOn: Binding(
                    get: { controller.whisperModeOn },
                    set: { _ in controller.toggleWhisperMode() }
                ))
                Text("Boosts gain and tunes endpointing for quiet or whispered speech — useful in shared spaces where you don't want to talk at normal volume.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Silence trimming") {
                Toggle("Trim silence from recordings", isOn: Binding(
                    get: { controller.vadClipTrimEnabled },
                    set: { controller.setVadClipTrimEnabled($0) }
                ))
                Text("Removes quiet lead-in and trailing air from each recording before transcription (voice-activity detection) — improves accuracy and speed. Turn off if it ever clips the start or end of your speech.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}

// MARK: - Account

private struct AccountPane: View {
    @Bindable var controller: AppController
    let client: OpenRouterClient

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                APIKeyCard(client: client, showRemove: true) {
                    controller.apiKeyDidChange()
                }
                GroqKeyCard(showRemove: true) {
                    controller.apiKeyDidChange()
                }
                updatesCard
                diagnosticsCard
            }
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .padding(20)
        }
    }

    private var updatesCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("About & updates", systemImage: "arrow.triangle.2.circlepath")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.secondary)

            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Skylark \(Bundle.main.shortVersion)")
                        .font(.system(size: 13, weight: .medium))
                    if let info = controller.buildInfo, let commit = info.commit {
                        Text("Build \(String(commit.prefix(7)))\(buildDateSuffix)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        Text("Development build (not installed via install.sh)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                switch controller.updateState {
                case .checking:
                    ProgressView().controlSize(.small)
                case .available:
                    Button("Update Now") { controller.runUpdate() }
                        .buttonStyle(.borderedProminent)
                default:
                    Button("Check for Updates") { controller.checkForUpdates() }
                }
            }

            switch controller.updateState {
            case .upToDate:
                Label("Skylark is up to date.", systemImage: "checkmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(.green)
            case let .available(summary):
                Label(summary.map { "Update available: \($0)" } ?? "An update is available.",
                      systemImage: "arrow.down.circle.fill")
                    .font(.caption)
                    .foregroundStyle(.blue)
                Text("Updating opens Terminal, pulls the latest code, and rebuilds — about two minutes. Skylark quits and relaunches itself at the end, and the Terminal window closes on its own. If something goes wrong it stays open showing the error.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            case let .failed(reason):
                Label(reason, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.orange)
            default:
                EmptyView()
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10).fill(.quaternary.opacity(0.5)))
    }

    private var buildDateSuffix: String {
        guard let date = controller.buildInfo?.date else { return "" }
        return " · " + date.formatted(date: .abbreviated, time: .omitted)
    }

    private var diagnosticsCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("Diagnostics", systemImage: "stethoscope")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.secondary)

            HStack {
                Text("Share a diagnostics file")
                    .font(.system(size: 13, weight: .medium))
                Spacer()
                Button("Export Diagnostics…") { controller.exportDiagnostics() }
            }

            Text("Saves a text file of app version, settings, recent-dictation metadata, and logs — no audio or transcript text — to share for debugging.")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10).fill(.quaternary.opacity(0.5)))
    }
}

// MARK: - Formatting

private enum SettingsFormat {
    static func bytes(_ count: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter.string(fromByteCount: count)
    }
}

private extension Bundle {
    var shortVersion: String {
        (infoDictionary?["CFBundleShortVersionString"] as? String) ?? "—"
    }
}
