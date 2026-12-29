//
//  LCLinuxSettingsTab.swift
//  LiveContainerSwiftUI
//
//  Settings tab for LiveContainer's Linux Workspace:
//  - GitHub Account & `gh` CLI Bridge (PAT + 1-tap Safari token creation OR
//    GitHub Device Flow with 8-char code copy/open + live polling).
//  - Appearance & Terminal (Light & Dark `GhosttyThemeCatalog` pickers with
//    color swatches, monospace font picker + `.ttf`/`.otf` custom font import,
//    font size stepper `8...28pt`, Multiline Paste Guard, Accessory Bar).
//  - Command Shortcuts (add / edit / delete quick terminal commands).
//

import GhosttyTheme
import SwiftUI
import UIKit
import UniformTypeIdentifiers

private enum LCLinuxGitHubAuthMode: String, CaseIterable, Identifiable {
    case pat = "Access Token"
    case deviceFlow = "Device Flow"
    var id: String { rawValue }
}

private struct LCLinuxSafariSheetURL: Identifiable {
    let id = UUID()
    let url: URL
}

struct LCLinuxSettingsTab: View {
    let onDismissHub: () -> Void

    private let linuxManager = LCLinuxWorkspaceManager.shared
    private let github = LCLinuxGitHubService.shared

    // GitHub auth UI state
    @State private var authMode: LCLinuxGitHubAuthMode = .pat
    @State private var patInput = ""
    @State private var isSubmittingPAT = false
    @State private var isStartingDeviceFlow = false
    @State private var devicePollTask: Task<Void, Never>?
    @State private var safariSheetURL: LCLinuxSafariSheetURL?

    // Font import & shortcut editor
    @State private var showFontImporter = false
    @State private var editingShortcut: LCLinuxCommandShortcut?
    @State private var isCreatingShortcut = false
    @State private var statusToast: String?
    @State private var keepAliveStatus = ""

    private var availableFontFamilies: [String] {
        var fonts = ["System Monospace", "SF Mono", "Menlo", "Courier New"]
        for custom in linuxManager.customFontFamilies where !fonts.contains(custom) {
            fonts.append(custom)
        }
        let current = linuxManager.preferences.fontFamily
        if !current.isEmpty && !fonts.contains(current) {
            fonts.append(current)
        }
        return fonts
    }

    var body: some View {
        NavigationStack {
            Form {
                githubSection
                appearanceSection
                backgroundKeepAliveSection
                shortcutsSection
            }
            .task {
                keepAliveStatus = linuxManager.setBackgroundKeepAlive(LCLinuxBackgroundKeepAlive.shared.method)
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(action: onDismissHub) {
                        Image(systemName: "xmark")
                    }
                    .accessibilityLabel("Close Linux Workspace")
                }
            }
            .lcToast(message: $statusToast, duration: .seconds(2.2))
            .sheet(item: $safariSheetURL) { item in
                SafariView(url: .constant(item.url))
                    .ignoresSafeArea()
            }
            .sheet(item: $editingShortcut) { shortcut in
                LCLinuxShortcutEditorSheet(shortcut: shortcut, isNew: false) { updated in
                    upsertShortcut(updated)
                }
            }
            .sheet(isPresented: $isCreatingShortcut) {
                LCLinuxShortcutEditorSheet(
                    shortcut: LCLinuxCommandShortcut(
                        id: UUID().uuidString,
                        name: "",
                        systemImage: "terminal",
                        workingDirectory: "",
                        command: ""
                    ),
                    isNew: true
                ) { created in
                    upsertShortcut(created)
                }
            }
            .fileImporter(
                isPresented: $showFontImporter,
                allowedContentTypes: [.font]
            ) { result in
                handleFontImport(result)
            }
            .onDisappear {
                devicePollTask?.cancel()
            }
        }
    }

    // MARK: - GitHub Account & `gh` CLI Bridge

    private var githubSection: some View {
        Section {
            if github.isAuthenticated, let profile = github.profile {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 12) {
                        ZStack {
                            Circle()
                                .fill(Color.accentColor.opacity(0.16))
                                .frame(width: 42, height: 42)
                            Text(String(profile.login.prefix(2)).uppercased())
                                .font(.headline.weight(.bold))
                                .foregroundStyle(Color.accentColor)
                        }

                        VStack(alignment: .leading, spacing: 2) {
                            Text(profile.name ?? profile.login)
                                .font(.headline)
                            Text("@\(profile.login) · \(github.authMethod)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }

                        Spacer()

                        if github.isCheckingAuth {
                            ProgressView()
                                .controlSize(.small)
                        }
                    }

                    HStack(spacing: 6) {
                        Image(systemName: "checkmark.seal.fill")
                            .foregroundStyle(.green)
                        Text("GH_TOKEN + git auto-bridge active")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.green)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Color.green.opacity(0.12), in: Capsule())

                    if !github.tokenScopes.isEmpty {
                        ScrollView(.horizontal) {
                            HStack(spacing: 6) {
                                ForEach(github.tokenScopes, id: \.self) { scope in
                                    Text(scope)
                                        .font(.system(.caption2, design: .monospaced))
                                        .padding(.horizontal, 7)
                                        .padding(.vertical, 3)
                                        .background(Color.secondary.opacity(0.14), in: Capsule())
                                }
                            }
                        }
                        .scrollIndicators(.hidden)
                    }

                    HStack(spacing: 10) {
                        Button("Refresh") {
                            Task { await github.refreshAuthStatus() }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)

                        Spacer()

                        Button("Sign Out", role: .destructive) {
                            github.signOut()
                            statusToast = "Signed out of GitHub"
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
                .padding(.vertical, 4)
            } else {
                Picker("Sign-In Method", selection: $authMode) {
                    ForEach(LCLinuxGitHubAuthMode.allCases) { item in
                        Text(item.rawValue).tag(item)
                    }
                }
                .pickerStyle(.segmented)

                switch authMode {
                case .pat:
                    SecureField("ghp_… or github_pat_…", text: $patInput)
                        .font(.system(.body, design: .monospaced))
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()

                    Button {
                        connectWithPAT()
                    } label: {
                        HStack {
                            Label("Connect with Token", systemImage: "key.fill")
                            Spacer()
                            if isSubmittingPAT {
                                ProgressView().controlSize(.small)
                            }
                        }
                    }
                    .disabled(patInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isSubmittingPAT)

                    Button {
                        safariSheetURL = LCLinuxSafariSheetURL(url: LCLinuxGitHubService.tokenCreationSafariURL)
                    } label: {
                        Label("Generate Token on GitHub", systemImage: "safari")
                    }

                case .deviceFlow:
                    TextField("GitHub OAuth App Client ID", text: Binding(
                        get: { github.customOAuthClientID },
                        set: { github.customOAuthClientID = $0 }
                    ))
                    .font(.system(.body, design: .monospaced))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()

                    if let challenge = github.activeDeviceChallenge {
                        VStack(alignment: .leading, spacing: 10) {
                            Text("Enter this code on GitHub:")
                                .font(.caption)
                                .foregroundStyle(.secondary)

                            Text(challenge.userCode)
                                .font(.system(.title2, design: .monospaced).weight(.bold))
                                .tracking(2)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 10)
                                .background(Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                                .textSelection(.enabled)

                            ViewThatFits(in: .horizontal) {
                                HStack(spacing: 8) {
                                    Button {
                                        UIPasteboard.general.string = challenge.userCode
                                        statusToast = "Copied code \(challenge.userCode)"
                                        if let url = URL(string: challenge.verificationURI) {
                                            safariSheetURL = LCLinuxSafariSheetURL(url: url)
                                        }
                                    } label: {
                                        Label("Copy & Open GitHub", systemImage: "safari")
                                            .lineLimit(1)
                                            .fixedSize(horizontal: true, vertical: false)
                                            .frame(maxWidth: .infinity)
                                    }
                                    .buttonStyle(.borderedProminent)
                                    .controlSize(.small)

                                    Button(role: .destructive) {
                                        devicePollTask?.cancel()
                                        github.cancelDeviceFlow()
                                    } label: {
                                        Text("Cancel")
                                            .lineLimit(1)
                                            .fixedSize(horizontal: true, vertical: false)
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                }

                                VStack(spacing: 8) {
                                    Button {
                                        UIPasteboard.general.string = challenge.userCode
                                        statusToast = "Copied code \(challenge.userCode)"
                                        if let url = URL(string: challenge.verificationURI) {
                                            safariSheetURL = LCLinuxSafariSheetURL(url: url)
                                        }
                                    } label: {
                                        Label("Copy & Open GitHub", systemImage: "safari")
                                            .lineLimit(1)
                                            .frame(maxWidth: .infinity)
                                    }
                                    .buttonStyle(.borderedProminent)
                                    .controlSize(.small)

                                    Button(role: .destructive) {
                                        devicePollTask?.cancel()
                                        github.cancelDeviceFlow()
                                    } label: {
                                        Text("Cancel")
                                            .lineLimit(1)
                                            .frame(maxWidth: .infinity)
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                }
                            }

                            if let status = github.deviceFlowStatus, !status.isEmpty {
                                HStack(spacing: 6) {
                                    ProgressView().controlSize(.small)
                                    Text(status)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                        .padding(.vertical, 4)
                    } else {
                        Button {
                            beginDeviceFlow()
                        } label: {
                            HStack {
                                Label("Start GitHub Device Flow", systemImage: "person.badge.key.fill")
                                Spacer()
                                if isStartingDeviceFlow {
                                    ProgressView().controlSize(.small)
                                }
                            }
                        }
                        .disabled(github.customOAuthClientID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isStartingDeviceFlow)
                    }
                }
            }

            if let lastError = github.lastError, !lastError.isEmpty {
                Text(lastError)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        } header: {
            Text("GitHub Account & gh CLI Bridge")
        } footer: {
            Text("Connecting GitHub securely stores your token in Keychain and automatically exports GH_TOKEN and git HTTPS credentials inside Linux sessions.")
        }
    }

    // MARK: - Appearance & Terminal

    private var appearanceSection: some View {
        Section {
            NavigationLink {
                LCLinuxThemePickerView(
                    title: "Light Theme",
                    preferDark: false,
                    selectedThemeName: Binding(
                        get: { linuxManager.preferences.lightThemeName },
                        set: {
                            linuxManager.preferences.lightThemeName = $0
                            linuxManager.savePreferences()
                        }
                    )
                )
            } label: {
                themeRowLabel(title: "Light Theme", themeName: linuxManager.preferences.lightThemeName)
            }

            NavigationLink {
                LCLinuxThemePickerView(
                    title: "Dark Theme",
                    preferDark: true,
                    selectedThemeName: Binding(
                        get: { linuxManager.preferences.darkThemeName },
                        set: {
                            linuxManager.preferences.darkThemeName = $0
                            linuxManager.savePreferences()
                        }
                    )
                )
            } label: {
                themeRowLabel(title: "Dark Theme", themeName: linuxManager.preferences.darkThemeName)
            }

            Picker("Monospace Font", selection: Binding(
                get: { linuxManager.preferences.fontFamily },
                set: {
                    linuxManager.preferences.fontFamily = $0
                    linuxManager.savePreferences()
                }
            )) {
                ForEach(availableFontFamilies, id: \.self) { family in
                    Text(family).tag(family)
                }
            }

            Button {
                showFontImporter = true
            } label: {
                Label("Import Custom Font (.ttf / .otf)", systemImage: "textformat.badge.plus")
            }

            Stepper(
                value: Binding(
                    get: { Int(linuxManager.preferences.fontSize.rounded()) },
                    set: {
                        linuxManager.preferences.fontSize = Double($0)
                        linuxManager.savePreferences()
                    }
                ),
                in: 8...28,
                step: 1
            ) {
                LabeledContent("Font Size", value: "\(Int(linuxManager.preferences.fontSize.rounded())) pt")
            }

            Toggle("Multiline Paste Guard", isOn: Binding(
                get: { linuxManager.preferences.confirmMultilinePaste },
                set: {
                    linuxManager.preferences.confirmMultilinePaste = $0
                    linuxManager.savePreferences()
                }
            ))

            Toggle("Terminal Accessory Bar", isOn: Binding(
                get: { linuxManager.preferences.showAccessoryBar },
                set: {
                    linuxManager.preferences.showAccessoryBar = $0
                    linuxManager.savePreferences()
                }
            ))
        } header: {
            Text("Appearance & Terminal")
        } footer: {
            Text("Accessory bar hides automatically whenever an external hardware keyboard is connected.")
        }
    }

    private func themeRowLabel(title: String, themeName: String) -> some View {
        HStack {
            Text(title)
            Spacer()
            if let def = GhosttyThemeCatalog.theme(named: themeName) {
                LCLinuxThemeSwatchMini(theme: def)
            }
            Text(themeName)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
    }

    // MARK: - Command Shortcuts

    private var keepAliveBinding: Binding<LCLinuxBackgroundKeepAlive.Method> {
        Binding(
            get: { LCLinuxBackgroundKeepAlive.shared.method },
            set: { newValue in
                keepAliveStatus = linuxManager.setBackgroundKeepAlive(newValue)
            }
        )
    }

    private var backgroundKeepAliveSection: some View {
        Section {
            Picker("Keep Linux Running in Background", selection: keepAliveBinding) {
                ForEach(LCLinuxBackgroundKeepAlive.Method.allCases) { method in
                    Text(method.displayName).tag(method)
                }
            }
            if !keepAliveStatus.isEmpty {
                Text(keepAliveStatus)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("Background Container")
        } footer: {
            Text("iOS has no supported background server mode. Low-precision location (3 km, no GPS, needs Always authorization) or a zero-volume silent audio loop keeps a running Linux OS and its forwarded ports alive while you use Safari or other apps.")
        }
    }

    private var shortcutsSection: some View {
        Section {
            if linuxManager.preferences.shortcuts.isEmpty {
                Text("No quick command shortcuts yet.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(linuxManager.preferences.shortcuts) { shortcut in
                    Button {
                        editingShortcut = shortcut
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: shortcut.systemImage.isEmpty ? "terminal" : shortcut.systemImage)
                                .foregroundStyle(Color.accentColor)
                                .frame(width: 22)

                            VStack(alignment: .leading, spacing: 2) {
                                Text(shortcut.name)
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(.primary)
                                Text(shortcut.command)
                                    .font(.system(.caption, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                if !shortcut.workingDirectory.isEmpty {
                                    Text(shortcut.workingDirectory)
                                        .font(.caption2)
                                        .foregroundStyle(.tertiary)
                                }
                            }
                            Spacer()
                        }
                    }
                }
                .onDelete { offsets in
                    linuxManager.preferences.shortcuts.remove(atOffsets: offsets)
                    linuxManager.savePreferences()
                }
            }

            Button {
                isCreatingShortcut = true
            } label: {
                Label("Add Command Shortcut", systemImage: "plus.circle.fill")
            }
        } header: {
            Text("Command Shortcuts")
        } footer: {
            Text("Shortcuts appear in the Terminal toolbar's quick-actions menu.")
        }
    }

    // MARK: - Actions

    private func connectWithPAT() {
        let token = patInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else { return }
        isSubmittingPAT = true
        Task {
            do {
                let profile = try await github.savePersonalAccessToken(token)
                patInput = ""
                statusToast = "Connected as @\(profile.login)"
            } catch {
                LCLinuxAlertPresenter.shared.report(error, title: "Linux Settings")
            }
            isSubmittingPAT = false
        }
    }

    private func beginDeviceFlow() {
        let clientID = github.customOAuthClientID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clientID.isEmpty else { return }
        isStartingDeviceFlow = true
        Task {
            do {
                let challenge = try await github.startDeviceFlow(clientID: clientID)
                isStartingDeviceFlow = false
                devicePollTask?.cancel()
                devicePollTask = Task {
                    do {
                        let profile = try await github.pollDeviceFlowCompletion(clientID: clientID, challenge: challenge)
                        statusToast = "Connected as @\(profile.login)"
                    } catch {
                        if !Task.isCancelled {
                            LCLinuxAlertPresenter.shared.report(error, title: "Linux Settings")
                        }
                    }
                }
            } catch {
                isStartingDeviceFlow = false
                LCLinuxAlertPresenter.shared.report(error, title: "Linux Settings")
            }
        }
    }

    private func handleFontImport(_ result: Result<URL, Error>) {
        switch result {
        case .success(let url):
            let scoped = url.startAccessingSecurityScopedResource()
            defer {
                if scoped { url.stopAccessingSecurityScopedResource() }
            }
            do {
                let family = try linuxManager.registerImportedFont(from: url)
                linuxManager.preferences.fontFamily = family
                linuxManager.savePreferences()
                statusToast = "Imported font \(family)"
            } catch {
                LCLinuxAlertPresenter.shared.report(error, title: "Linux Settings")
            }
        case .failure(let error):
            LCLinuxAlertPresenter.shared.report(error, title: "Linux Settings")
        }
    }

    private func upsertShortcut(_ shortcut: LCLinuxCommandShortcut) {
        if let idx = linuxManager.preferences.shortcuts.firstIndex(where: { $0.id == shortcut.id }) {
            linuxManager.preferences.shortcuts[idx] = shortcut
        } else {
            linuxManager.preferences.shortcuts.append(shortcut)
        }
        linuxManager.savePreferences()
    }
}

// MARK: - Ghostty Theme Picker with Color Swatches

private enum LCLinuxThemeBrightnessFilter: String, CaseIterable, Identifiable {
    case all = "All"
    case dark = "Dark"
    case light = "Light"

    var id: String { rawValue }
}

private struct LCLinuxThemePickerView: View {
    @Environment(\.dismiss) private var dismiss

    let title: String
    let preferDark: Bool
    @Binding var selectedThemeName: String

    @State private var searchText = ""
    @State private var brightnessFilter: LCLinuxThemeBrightnessFilter

    init(
        title: String,
        preferDark: Bool,
        selectedThemeName: Binding<String>
    ) {
        self.title = title
        self.preferDark = preferDark
        _selectedThemeName = selectedThemeName
        _brightnessFilter = State(initialValue: preferDark ? .dark : .light)
    }

    private var themes: [GhosttyThemeDefinition] {
        let trimmed = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let base = trimmed.isEmpty
            ? GhosttyThemeCatalog.allThemes
            : GhosttyThemeCatalog.search(trimmed)
        switch brightnessFilter {
        case .all:
            return base
        case .dark:
            return base.filter { $0.isDark }
        case .light:
            return base.filter { !$0.isDark }
        }
    }

    var body: some View {
        List {
            Section {
                Picker("Theme Brightness", selection: $brightnessFilter) {
                    ForEach(LCLinuxThemeBrightnessFilter.allCases) { option in
                        Text(option.rawValue).tag(option)
                    }
                }
                .pickerStyle(.segmented)
            }

            Section {
                if themes.isEmpty {
                    ContentUnavailableView {
                        Label("No Matching Themes", systemImage: "paintpalette")
                    } description: {
                        Text(
                            brightnessFilter == .all
                                ? "No Ghostty themes match \"\(searchText)\"."
                                : "No \(brightnessFilter.rawValue.lowercased()) Ghostty themes match your current filter."
                        )
                    } actions: {
                        if brightnessFilter != .all {
                            Button("Show All Themes") {
                                brightnessFilter = .all
                            }
                            .buttonStyle(.bordered)
                        }
                    }
                    .listRowBackground(Color.clear)
                } else {
                    ForEach(themes) { theme in
                        Button {
                            selectedThemeName = theme.name
                            dismiss()
                        } label: {
                            HStack(spacing: 12) {
                                LCLinuxThemeSwatchPreview(theme: theme)

                                VStack(alignment: .leading, spacing: 3) {
                                    Text(theme.name)
                                        .font(.subheadline.weight(.medium))
                                        .foregroundStyle(.primary)
                                    Text("#\(theme.background.uppercased()) · #\(theme.foreground.uppercased())")
                                        .font(.system(.caption2, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                }

                                Spacer()

                                if theme.name == selectedThemeName {
                                    Image(systemName: "checkmark")
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(Color.accentColor)
                                }
                            }
                        }
                    }
                }
            } footer: {
                Text("\(themes.count) Ghostty themes available")
            }
        }
        .listStyle(.insetGrouped)
        .searchable(text: $searchText, prompt: "Search Ghostty themes")
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct LCLinuxThemeSwatchMini: View {
    let theme: GhosttyThemeDefinition

    var body: some View {
        HStack(spacing: 2) {
            Circle()
                .fill(Color(lcHex: theme.background))
                .frame(width: 12, height: 12)
                .overlay {
                    Circle().strokeBorder(Color.secondary.opacity(0.35), lineWidth: 0.75)
                }
            Circle()
                .fill(Color(lcHex: theme.foreground))
                .frame(width: 12, height: 12)
                .overlay {
                    Circle().strokeBorder(Color.secondary.opacity(0.35), lineWidth: 0.75)
                }
        }
    }
}

private struct LCLinuxThemeSwatchPreview: View {
    let theme: GhosttyThemeDefinition

    private var paletteColors: [Color] {
        [1, 2, 3, 4, 5, 6].compactMap { idx in
            theme.palette[idx].map { Color(lcHex: $0) }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("$ ls")
                .font(.system(size: 10, weight: .bold, design: .monospaced))
                .foregroundStyle(Color(lcHex: theme.foreground))
            HStack(spacing: 2.5) {
                ForEach(Array(paletteColors.enumerated()), id: \.offset) { _, color in
                    Circle()
                        .fill(color)
                        .frame(width: 5, height: 5)
                }
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .frame(width: 56, alignment: .leading)
        .background(Color(lcHex: theme.background), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(Color.secondary.opacity(0.3), lineWidth: 0.75)
        }
    }
}

// MARK: - Command Shortcut Editor Sheet

private struct LCLinuxShortcutEditorSheet: View {
    @Environment(\.dismiss) private var dismiss

    @State private var draft: LCLinuxCommandShortcut
    @State private var suggestions: [LCLinuxCommandShortcut] = []
    @State private var suggestionsFailed = false
    let isNew: Bool
    let onSave: (LCLinuxCommandShortcut) -> Void

    private let suggestedSymbols = [
        "terminal", "bolt.fill", "hammer", "arrow.triangle.branch",
        "shippingbox", "network", "doc.text", "magnifyingglass",
        "play.fill", "wrench.and.screwdriver"
    ]

    init(
        shortcut: LCLinuxCommandShortcut,
        isNew: Bool,
        onSave: @escaping (LCLinuxCommandShortcut) -> Void
    ) {
        self.isNew = isNew
        self.onSave = onSave
        _draft = State(initialValue: shortcut)
    }

    private var canSave: Bool {
        !draft.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        !draft.command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func loadSuggestions() async {
        suggestionsFailed = false
        suggestions = await LCLinuxShortcutSuggestions.suggestions()
        if suggestions.isEmpty {
            suggestionsFailed = true
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Details") {
                    TextField("Shortcut Name", text: $draft.name)
                    TextField("Working Directory (optional, e.g. /root)", text: $draft.workingDirectory)
                        .font(.system(.body, design: .monospaced))
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField("Command (e.g. git status)", text: $draft.command)
                        .font(.system(.body, design: .monospaced))
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }

                Section("Icon") {
                    TextField("SF Symbol Name", text: $draft.systemImage)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()

                    ScrollView(.horizontal) {
                        HStack(spacing: 8) {
                            ForEach(suggestedSymbols, id: \.self) { symbol in
                                Button {
                                    draft.systemImage = symbol
                                } label: {
                                    Image(systemName: symbol)
                                        .font(.body)
                                        .frame(width: 34, height: 34)
                                        .foregroundStyle(draft.systemImage == symbol ? Color.accentColor : Color.primary)
                                        .background(
                                            (draft.systemImage == symbol ? Color.accentColor.opacity(0.18) : Color.secondary.opacity(0.12)),
                                            in: Circle()
                                        )
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                    .scrollIndicators(.hidden)
                }

                if isNew && (!suggestions.isEmpty || suggestionsFailed) {
                    Section("Suggested") {
                        if suggestions.isEmpty {
                            Button("Retry") { Task { await loadSuggestions() } }
                            Text("No SSH hosts or coding agents detected in the running Linux OS.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        } else {
                            ForEach(suggestions) { item in
                                Button {
                                    draft.name = item.name
                                    draft.command = item.command
                                    draft.systemImage = item.systemImage
                                    draft.workingDirectory = item.workingDirectory
                                } label: {
                                    Label("\(item.name) — \(item.command)", systemImage: item.systemImage)
                                }
                            }
                        }
                    }
                }
            }
            .task {
                guard isNew else { return }
                await loadSuggestions()
            }
            .navigationTitle(isNew ? "New Shortcut" : "Edit Shortcut")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        var cleaned = draft
                        cleaned.name = cleaned.name.trimmingCharacters(in: .whitespacesAndNewlines)
                        cleaned.workingDirectory = cleaned.workingDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
                        cleaned.command = cleaned.command.trimmingCharacters(in: .whitespacesAndNewlines)
                        cleaned.systemImage = cleaned.systemImage.trimmingCharacters(in: .whitespacesAndNewlines)
                        if cleaned.systemImage.isEmpty {
                            cleaned.systemImage = "terminal"
                        }
                        onSave(cleaned)
                        dismiss()
                    }
                    .disabled(!canSave)
                }
            }
        }
    }
}
