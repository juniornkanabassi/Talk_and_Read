// First run: welcome, one permission per step (live ticks), model downloads with progress and retry, a try-it step and
// the default shortcuts. Owned by WP6.
import AppKit
import SwiftUI
import TalkReadCore

/// Root for the onboarding window. `onFinish` closes it (the lead's window code).
struct OnboardingView: View {
    @ObservedObject var model: AppModel
    var onFinish: () -> Void = {}

    var body: some View {
        // Live permission ticks: AppDelegate's 2 s poll while a window is open, and at once when the app is activated
        // again (coming back from System Settings).
        OnboardingContent(model: model, data: model.viewData, onFinish: onFinish)
            .onAppear { if Self.autoDownloads(model.settings, data: model.viewData) { model.downloadModels() } }
    }

    /// First run only: the models start downloading while the permission steps are shown. Never during a self-test, and
    /// never when onboarding is reopened from the menu (an existing user chose their own engine and downloads).
    static func autoDownloads(_ s: TalkReadCore.Settings, data: ViewData, checks: Bool = TalkReadMain.invisibleChecks) -> Bool {
        !s.onboardingDone && !checks && (data.voiceModel != .ready || data.dictationModel != .ready)
    }
}

struct OnboardingContent: View {
    @ObservedObject var model: AppModel
    let data: ViewData
    var onFinish: () -> Void
    @State var step = 0
    @State private var tryText = ""

    enum Step: Int, CaseIterable { case welcome, accessibility, microphone, screenRecording, models, tryReading, tryDictation, shortcuts }
    enum Action: Equatable { case next, allow(PermissionKind), download, finish }
    static let count = Step.allCases.count

    static let sample = "Talk & Read follows along as it reads. Each word lights up as you hear it, so your eyes and ears stay together."

    var body: some View {
        VStack(spacing: 0) {
            Group {
                switch Step(rawValue: step) ?? .shortcuts {
                case .welcome: welcome
                case .accessibility:
                    permission(.accessibility, "accessibility", "Allow Accessibility",
                               "Talk & Read needs this to read the text you select, highlight each word and type your dictation.",
                               granted: data.permissions.accessibility)
                case .microphone:
                    permission(.microphone, "mic", "Allow the microphone", "Needed for dictation. Your voice stays on this Mac.",
                               granted: data.permissions.microphone)
                case .screenRecording:
                    permission(.screenRecording, "rectangle.dashed.badge.record", "Screen Recording (optional)",
                               "Only for apps that hide their text, so the highlight can still find each word. You can skip this.",
                               granted: data.permissions.screenRecording)
                case .models: voices
                case .tryReading: tryReading
                case .tryDictation: tryDictation
                case .shortcuts: shortcuts
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .padding(.horizontal, 40).padding(.top, 36)
            // The first-run download starts on the welcome step: its progress (or failure) shows before the models step.
            if step < Step.models.rawValue, let note = Self.downloadNote(data) {
                HStack(spacing: Space.md) {
                    Text(note.text).font(.callout).foregroundStyle(.secondary)
                    if let p = note.progress { ThinBar(value: p).frame(width: 160) }
                }
                .padding(.bottom, Space.md)
            }
            Divider()
            HStack(spacing: Space.md) {
                HStack(spacing: Space.sm) {
                    ForEach(0..<Self.count, id: \.self) { i in
                        Capsule().fill(i == step ? Theme.accent : Color.primary.opacity(0.15)).frame(width: i == step ? 18 : 7, height: 7)
                    }
                }
                .accessibilityElement().accessibilityLabel("Step \(step + 1) of \(Self.count)")
                Spacer()
                if step > 0 { Button("Back") { step -= 1 } }
                if let skip = Self.skip(step: step, data: data) { Button(skip.title) { step = skip.to } }
                let primary = Self.primary(step: step, data: data)
                Button(primary.title) { perform(primary.action) }
                    .buttonStyle(AccentButtonStyle())
                    .keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, Space.xxl).padding(.vertical, Space.lg)
        }
        .frame(width: 600, height: 540)
        .background(Theme.surface)
        .tint(Theme.accent)
    }

    /// The one primary button of each step. A permission asks until it is allowed; the models step downloads, or tries
    /// again after a failure, only while nothing is downloading (`downloadModels` ignores a second call).
    static func primary(step: Int, data: ViewData) -> (title: String, action: Action) {
        let models = [data.voiceModel, data.dictationModel]
        switch Step(rawValue: step) ?? .shortcuts {
        case .welcome: return ("Get started", .next)
        case .accessibility: return data.permissions.accessibility ? ("Continue", .next) : ("Allow Accessibility…", .allow(.accessibility))
        case .microphone: return data.permissions.microphone ? ("Continue", .next) : ("Allow Microphone…", .allow(.microphone))
        case .screenRecording: return data.permissions.screenRecording ? ("Continue", .next) : ("Allow Screen Recording…", .allow(.screenRecording))
        case .models:
            if models.contains(where: { if case .downloading = $0 { true } else { false } }) || models.allSatisfy({ $0 == .ready }) {
                return ("Continue", .next)
            }
            if models.contains(where: { if case .failed = $0 { true } else { false } }) { return ("Try again", .download) }
            let left = ModelStatusRow.megabytes(.voice, data.voiceModel) * (data.voiceModel == .ready ? 0 : 1)
                + ModelStatusRow.megabytes(.dictation, data.dictationModel) * (data.dictationModel == .ready ? 0 : 1)
            return ("Download, \(Theme.size(left))", .download)
        case .tryReading, .tryDictation: return ("Continue", .next)
        case .shortcuts: return ("Start using Talk & Read", .finish)
        }
    }

    /// The way past a step whose primary action is still waiting on the user (a refused permission, a skipped download),
    /// and out of the hands-on demo straight to the shortcuts.
    static func skip(step: Int, data: ViewData) -> (title: String, to: Int)? {
        if step == Step.tryReading.rawValue || step == Step.tryDictation.rawValue { return ("Skip demo", Step.shortcuts.rawValue) }
        switch primary(step: step, data: data).action {
        case .allow(.screenRecording): return ("Skip", step + 1)
        case .allow: return ("Not now", step + 1)
        case .download: return ("Skip for now", step + 1)
        default: return nil
        }
    }

    /// The models' download as one line for the steps before the models step: nil when nothing is downloading or failed.
    static func downloadNote(_ data: ViewData) -> (text: String, progress: Double?)? {
        let rows = [(data.voiceModel, ModelStatusRow.megabytes(.voice, data.voiceModel)),
                    (data.dictationModel, ModelStatusRow.megabytes(.dictation, data.dictationModel))]
        if rows.contains(where: { if case .downloading = $0.0 { true } else { false } }) {
            let total = Double(rows.reduce(0) { $0 + $1.1 })
            let done = rows.reduce(0.0) { sum, r in
                if r.0 == .ready { return sum + Double(r.1) }
                if case .downloading(let p) = r.0 { return sum + p * Double(r.1) }
                return sum
            }
            let p = total > 0 ? done / total : 0
            return ("Downloading the voice and dictation models, \(Int((p * 100).rounded()))%", p)
        }
        if rows.contains(where: { if case .failed = $0.0 { true } else { false } }) {
            return ("A model download failed. You can try again in a moment.", nil)
        }
        return nil
    }

    /// The explicit hold-to-talk instruction for the configured key.
    static func dictationHowTo(_ s: TalkReadCore.Settings) -> String {
        switch s.dictationHoldKey {
        case .rightOption: "Click in the box. Hold the right Option key, speak, then let go."
        case .fn: "Click in the box. Hold Fn, speak, then let go."
        case .rightCommand: "Click in the box. Hold the right Command key, speak, then let go."
        case .off: s.dictationToggleShortcut.isOff ? "Dictation has no shortcut yet. Set one in Settings, Shortcuts."
            : "Click in the box. Press \(s.dictationToggleShortcut.display), speak, then press it again."
        }
    }

    private func perform(_ action: Action) {
        switch action {
        case .next: step += 1
        case .allow(let p): model.request(p)
        case .download: model.downloadModels()
        case .finish:
            model.settings.onboardingDone = true
            onFinish()
        }
    }

    private var welcome: some View {
        VStack(spacing: Space.xl) {
            Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 116, height: 116).accessibilityHidden(true)
            Text("Welcome to Talk & Read").font(.largeTitle.weight(.semibold))
            VStack(spacing: Space.sm) {
                Text("Select text anywhere and hear it read aloud, each word highlighted as it is spoken.")
                Text("Hold a key, speak, and your words are typed where your cursor is.")
            }
            .font(.title3).foregroundStyle(.secondary).multilineTextAlignment(.center)
            Label("Everything runs on this Mac. Nothing you read or say leaves it.", systemImage: "lock")
                .font(.callout).foregroundStyle(.secondary).padding(.top, Space.sm)
        }
        .padding(.top, Space.md)
    }

    private func header(_ title: String, _ detail: String) -> some View {
        VStack(alignment: .leading, spacing: Space.sm) {
            Text(title).font(.title.weight(.semibold))
            Text(detail).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func permission(_ kind: PermissionKind, _ symbol: String, _ title: String, _ detail: String, granted: Bool) -> some View {
        VStack(alignment: .leading, spacing: Space.xl) {
            header(title, "macOS asks once. The tick appears as soon as you allow it.")
            HStack(spacing: Space.lg) {
                IconTile(symbol: symbol)
                Text(detail).font(.callout).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: Space.md)
                if granted {
                    Label { Text("Allowed") } icon: { Tick() }.font(.callout).foregroundStyle(.secondary)
                } else {
                    Text("Not allowed yet").font(.callout).foregroundStyle(.secondary)
                }
            }
            .padding(Space.lg)
            .card(padding: 0)
            .accessibilityElement(children: .combine)
            .accessibilityLabel("\(title), \(granted ? "allowed" : "not allowed yet")")
        }
    }

    private var voices: some View {
        let busy = [data.voiceModel, data.dictationModel].contains { if case .downloading = $0 { true } else { false } }
        let failed = [data.voiceModel, data.dictationModel].contains { if case .failed = $0 { true } else { false } }
        let done = data.voiceModel == .ready && data.dictationModel == .ready
        return VStack(alignment: .leading, spacing: Space.xl) {
            header("The voice and dictation models", "They download once, then work offline.")
            VStack(spacing: 0) {
                ModelStatusRow(kind: .voice, state: data.voiceModel, cancel: { model.cancelModelDownload() })
                Divider().padding(.leading, 64)
                ModelStatusRow(kind: .dictation, state: data.dictationModel, cancel: { model.cancelModelDownload() })
            }
            .card(padding: 0)
            Text(done ? "Both are ready."
                 : busy ? "You can carry on while they download. The built-in Apple voices work in the meantime."
                 : failed ? "Check your internet connection, then try again. The built-in Apple voices work in the meantime."
                 : "The built-in Apple voices work straight away. Dictation needs its model.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func changeShortcuts() -> some View {
        Button("Change shortcuts…") { WindowRouter.shared.openSettings(.shortcuts) }.buttonStyle(.link).font(.callout)
    }

    private var tryReading: some View {
        let read = model.settings.readShortcut
        return VStack(alignment: .leading, spacing: Space.xl) {
            header("Try reading", "Select some of the paragraph below, then press the read shortcut. Or press play.")
            HStack(alignment: .top, spacing: Space.lg) {
                DemoParagraph(text: Self.sample).frame(height: 66)
                PlayButton(size: 44) { try? model.speak(Self.sample, title: "Welcome", caller: "user") }
            }
            .card()
            HStack(spacing: Space.sm) {
                if read.isOff {
                    Text("Reading has no shortcut yet.").foregroundStyle(.secondary)
                } else {
                    Text("Select text in any app and press").foregroundStyle(.secondary)
                    KeyCaps(display: read.display)
                }
                Spacer(minLength: Space.md)
                changeShortcuts()
            }
            .font(.callout)
        }
    }

    private var tryDictation: some View {
        VStack(alignment: .leading, spacing: Space.xl) {
            header("Try dictation", Self.dictationHowTo(model.settings))
            TextField("Dictation test", text: $tryText, prompt: Text("Your words appear here"), axis: .vertical)
                .lineLimit(4...6)
                .textFieldStyle(.roundedBorder)
            HStack {
                Text("It types wherever your cursor is, in any app.").font(.callout).foregroundStyle(.secondary)
                Spacer(minLength: Space.md)
                changeShortcuts()
            }
        }
    }

    private var shortcuts: some View {
        let s = model.settings
        let hold: String? = switch s.dictationHoldKey {
        case .rightOption: "Right Option"
        case .fn: "Fn"
        case .rightCommand: "Right Command"
        case .off: nil
        }
        let rows: [(symbol: String, title: String, keys: String?, held: Bool)] = [
            ("text.cursor", "Read the selected text", s.readShortcut.isOff ? nil : s.readShortcut.display, false),
            ("pause", "Pause or resume", s.pauseShortcut.isOff ? nil : s.pauseShortcut.display, false),
            ("mic", "Dictate while holding", hold, true),
            ("mic.circle", "Hands-free dictation on or off", s.dictationToggleShortcut.isOff ? nil : s.dictationToggleShortcut.display, false),
        ]
        return VStack(alignment: .leading, spacing: Space.xl) {
            header("Your shortcuts", "They work in any app. You can change them any time in Settings.")
            VStack(spacing: 0) {
                ForEach(Array(rows.enumerated()), id: \.offset) { i, row in
                    if i > 0 { Divider().padding(.leading, 64) }
                    HStack(spacing: Space.lg) {
                        IconTile(symbol: row.symbol)
                        Text(row.title)
                        Spacer(minLength: Space.md)
                        if let keys = row.keys {
                            if row.held { Text(keys).font(.callout.weight(.medium)) } else { KeyCaps(display: keys) }
                        } else {
                            Text("Off").font(.callout).foregroundStyle(.secondary)
                        }
                    }
                    .padding(.horizontal, Space.lg).padding(.vertical, Space.md)
                }
            }
            .card(padding: 0)
            changeShortcuts()
        }
    }
}

/// The try-reading paragraph: selectable, read only. The read shortcut skips our own windows (`TextCapture`), so while
/// this view is in the key window the shortcut reads its selection here instead (`AppDelegate.perform(.read)`).
struct DemoParagraph: NSViewRepresentable {
    let text: String
    @MainActor static weak var live: NSTextView?

    /// The selected words, or the whole paragraph when none are selected; nil unless the demo is in our key window.
    @MainActor static func pendingRead() -> String? {
        guard let view = live, NSApp.isActive, view.window?.isKeyWindow == true else { return nil }
        let range = view.selectedRange()
        let picked = range.length > 0 ? (view.string as NSString).substring(with: range) : view.string
        return picked.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? view.string : picked
    }

    func makeNSView(context: Context) -> NSTextView {
        let view = NSTextView()
        view.isEditable = false
        view.isSelectable = true
        view.drawsBackground = false
        view.font = .preferredFont(forTextStyle: .body)
        view.textContainerInset = .zero
        view.textContainer?.lineFragmentPadding = 0
        view.string = text
        view.setAccessibilityLabel("Sample paragraph to select and read")
        Self.live = view
        return view
    }

    func updateNSView(_ view: NSTextView, context: Context) {
        if view.string != text { view.string = text }
        Self.live = view
    }

    static func dismantleNSView(_ view: NSTextView, coordinator: ()) {
        if live === view { live = nil }
    }
}
