import SwiftUI
import AppKit

enum SettingsChrome {
    static let versionString: String = {
        let short = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "—"
        return short == build ? short : "\(short) (\(build))"
    }()

    /// A bare `Text` in a grouped-Form footer gets the narrow label column and centers; the HStack with a
    /// trailing Spacer is offered the full row and pins the text leading.
    static func footer(_ text: String) -> some View {
        HStack(alignment: .top, spacing: 0) {
            Text(text)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
    }
}

/// Enumerated with CoreText, whose font APIs are thread-safe (NSFontManager is not documented as such),
/// so `prewarm()` can run it off the main thread.
enum MonospaceFontFamilies {
    static let all: [String] = compute()

    static func prewarm() {
        DispatchQueue.global(qos: .utility).async { _ = all }
    }

    static func compute() -> [String] {
        let names = (CTFontManagerCopyAvailableFontFamilyNames() as? [String]) ?? []
        return names
            .filter { name in
                // NSFontManager hides the dot-prefixed system families.
                guard !name.hasPrefix(".") else { return false }
                let font = CTFontCreateWithName(name as CFString, 12, nil)
                // CTFontCreateWithName substitutes a default font for an unresolvable name.
                guard CTFontCopyFamilyName(font) as String == name else { return false }
                return CTFontGetSymbolicTraits(font).contains(.traitMonoSpace)
            }
            .sorted()
    }
}

public struct SettingsView: View {
    @ObservedObject private var prefs = Preferences.shared
    @ObservedObject private var notifications = NotificationPresenter.shared

    private enum Pane: String, CaseIterable, Identifiable {
        case appearance = "Appearance"
        case behavior = "Behavior"
        case updates = "Updates"
        case diagnostics = "Diagnostics"

        var id: String { rawValue }
    }

    @State private var pane: Pane = .appearance

    public init() {}

    public var body: some View {
        sections.frame(minWidth: 520, minHeight: 520)
    }

    // A segmented `Picker`, not `TabView`: on macOS 27 the AppKit-backed `TabView` leaves its
    // `NSTabViewSegmentedControl` at 0×0 until the window is resized.
    @ViewBuilder
    private var sections: some View {
        let base = VStack(spacing: 0) {
            Picker("Section", selection: $pane) {
                ForEach(Pane.allCases) { pane in
                    Text(pane.rawValue).tag(pane)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            .padding(.top, 4)
            .padding(.bottom, 8)

            paneContent
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        if #available(macOS 15.0, *) {
            base.containerBackground(.clear, for: .window)
        } else {
            base
        }
    }

    @ViewBuilder
    private var paneContent: some View {
        switch pane {
        case .appearance: appearanceTab
        case .behavior: behaviorTab
        case .updates: updatesTab
        case .diagnostics: DiagnosticsView()
        }
    }

    // MARK: - Appearance

    private var appearanceTab: some View {
        Form {
            Section("Theme") {
                Picker("Mode", selection: $prefs.themeModeRaw) {
                    ForEach(Preferences.ThemeMode.allCases) { m in
                        Text(m.displayName).tag(m.rawValue)
                    }
                }
                Picker("Palette", selection: $prefs.themeRaw) {
                    ForEach(Theme.allCases) { t in
                        Text(t.displayName).tag(t.rawValue)
                    }
                }
            }

            Section("Font") {
                Picker("Family", selection: $prefs.fontName) {
                    ForEach(MonospaceFontFamilies.all, id: \.self) { name in
                        Text(name).tag(name)
                    }
                }
                LabeledContent("Size") {
                    HStack(spacing: 8) {
                        Slider(value: $prefs.fontSize, in: Preferences.fontSizeRange, step: 1)
                        Text("\(Int(prefs.fontSize)) pt")
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .frame(width: 44, alignment: .trailing)
                    }
                }
            }

            Section("Cursor") {
                Picker("Shape", selection: $prefs.cursorShapeRaw) {
                    ForEach(Preferences.CursorShape.allCases) { s in
                        Text(s.rawValue).tag(s.rawValue)
                    }
                }
                Toggle("Blink cursor", isOn: $prefs.cursorBlink)
            }

            Section {
                LabeledContent("Translucency") {
                    HStack(spacing: 10) {
                        Text("Solid")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Slider(value: $prefs.translucency, in: Preferences.translucencyRange, step: 1)
                        Text("Ghost")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            } header: {
                Text("Window")
            } footer: {
                SettingsChrome.footer("Higher values make the window background more translucent and apply a stronger blur.")
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
    }

    static func shellPathProblem(_ raw: String) -> String? {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.isEmpty { return nil }
        if !value.hasPrefix("/") {
            return "Enter an absolute path (for example /opt/homebrew/bin/fish). \"\(value)\" will be ignored and the login shell used."
        }
        if !ShellResolver.isExecutableFile(value) {
            return "\(value) is not an executable file; the login shell will be used."
        }
        return nil
    }

    // MARK: - Behavior

    private var behaviorTab: some View {
        Form {
            Section {
                Picker("Bell", selection: $prefs.bellRaw) {
                    ForEach(Preferences.BellStyle.allCases) { s in
                        Text(s.rawValue).tag(s.rawValue)
                    }
                }
                Picker("Option Key", selection: $prefs.optionKeyRaw) {
                    ForEach(Preferences.OptionKey.allCases) { o in
                        Text(o.rawValue).tag(o.rawValue)
                    }
                }
                Picker("Scrollback lines", selection: $prefs.scrollbackLines) {
                    Text("10,000").tag(10_000.0)
                    Text("50,000").tag(50_000.0)
                    Text("100,000").tag(100_000.0)
                    Text("200,000").tag(200_000.0)
                }
                Toggle("Copy selected text automatically", isOn: $prefs.copyOnSelect)
                Toggle("Confirm closing a tab or quitting while processes are running", isOn: $prefs.confirmClose)
            } header: {
                Text("Terminal")
            } footer: {
                SettingsChrome.footer("Scrollback size applies to new tabs.")
            }

            Section {
                Picker("Move window with", selection: $prefs.windowDragModifierRaw) {
                    ForEach(Preferences.WindowGestureModifier.allCases) { m in
                        Text(m.rawValue).tag(m.rawValue)
                    }
                }
                Picker("Resize window with", selection: $prefs.windowResizeModifierRaw) {
                    ForEach(Preferences.WindowGestureModifier.allCases) { m in
                        Text(m.rawValue).tag(m.rawValue)
                    }
                }
            } header: {
                Text("Window")
            } footer: {
                SettingsChrome.footer("Hold the key and drag anywhere to move, or right-drag to resize. Dragging a tab without it reorders tabs.")
            }

            Section {
                TextField("Shell", text: $prefs.shellPath, prompt: Text("Login shell (or an absolute path)"))
                    .textFieldStyle(.roundedBorder)
                    .autocorrectionDisabled()
                if let problem = Self.shellPathProblem(prefs.shellPath) {
                    Text(problem)
                        .font(.footnote)
                        .foregroundStyle(.red)
                }
                Self.toggle(
                    "Automatic shell integration",
                    caption: "Adds prompt marks and fixes ssh for zsh and fish. Your rc files are not changed.",
                    isOn: $prefs.automaticShellIntegration
                )
                Toggle("Set locale environment variables (LANG)", isOn: $prefs.setLocaleEnvironment)
            } header: {
                Text("Shell")
            } footer: {
                SettingsChrome.footer("Applies to new tabs.")
            }

            Section {
                Toggle("Show notifications from programs", isOn: $prefs.programNotifications)
                if prefs.programNotifications, notifications.isBlockedByMacOS {
                    notificationsBlockedRow
                }
            } header: {
                Text("Notifications")
            } footer: {
                SettingsChrome.footer("While you are in another tab or app, a notification or a bell puts a dot on its tab. In another app, a bell also bounces the Dock icon. Bells do neither if Bell and this setting are both off.")
            }

            Section("Security") {
                Self.toggle(
                    "Reply to color queries (OSC 10/11/12)",
                    caption: "Lets programs detect a light or dark theme.",
                    isOn: $prefs.colorQueryEnabled
                )
                Self.toggle(
                    "Allow programs to write the clipboard (OSC 52)",
                    caption: "Lets Neovim, tmux and ssh sessions copy for you, but any program can then replace your clipboard. Reading it is never allowed.",
                    isOn: $prefs.osc52Enabled
                )
                Self.toggle(
                    "Confirm multi-line pastes at a shell prompt",
                    caption: "For shells that run each pasted line at once, such as macOS's own bash. zsh and fish already wait for Return.",
                    isOn: $prefs.confirmMultiLinePaste
                )
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .onAppear { notifications.refreshPermission() }
        // The Settings window is cached, so a re-show never re-fires `.onAppear`; the second covers
        // coming back from System Settings.
        .onReceive(NotificationCenter.default.publisher(for: SettingsWindowController.didShow)) { _ in
            notifications.refreshPermission()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            notifications.refreshPermission()
        }
    }

    private var notificationsBlockedRow: some View {
        LabeledContent {
            Button("Open System Settings…") { NSWorkspace.shared.open(NotificationPresenter.systemSettingsURL) }
        } label: {
            Label("macOS is blocking notifications from Blackbird.", systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.secondary)
        }
    }

    /// A grouped Form styles a second `Text` in the label as the row's caption.
    private static func toggle(_ title: String, caption: String, isOn: Binding<Bool>) -> some View {
        Toggle(isOn: isOn) {
            Text(title)
            Text(caption)
        }
    }

    // MARK: - Updates

    private var updatesTab: some View {
        Form {
            Section("About") {
                LabeledContent("Version") {
                    Text(SettingsChrome.versionString)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                        .textSelection(.enabled)
                }
            }

            Section {
                Toggle("Check for updates automatically", isOn: $prefs.autoUpdateChecks)
            } header: {
                Text("Automatic updates")
            } footer: {
                SettingsChrome.footer("Check the release feed at launch and notify when a new version is available.")
            }

            if AppDelegate.isUpdaterConfigured {
                Section {
                    Button {
                        NSApp.sendAction(
                            #selector(AppDelegate.checkForUpdatesFromUI(_:)),
                            to: nil,
                            from: nil
                        )
                    } label: {
                        Text("Check for Updates Now")
                            .frame(maxWidth: .infinity)
                    }
                    .controlSize(.large)
                }
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
    }
}
