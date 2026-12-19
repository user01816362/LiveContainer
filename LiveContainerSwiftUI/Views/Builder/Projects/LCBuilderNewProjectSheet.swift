//
//  LCBuilderNewProjectSheet.swift
//  LiveContainerSwiftUI
//
//  New Builder project creation sheet with auto-generated Bundle Identifier
//  and grouped visual template picker covering iOS/LiveContainer targets plus
//  Python (.venv) and Web / Node.js Linux-runtime templates.
//

import SwiftUI

struct LCBuilderNewProjectSheet: View {
    @Environment(\.dismiss) private var dismiss
    private let sdkManager = LCSDKManager.shared

    let onCreated: (LCStudioProjectInfo) -> Void

    @State private var projectName = ""
    @State private var bundleIdentifier = "com.livecontainer.builder.app"
    @State private var didManuallyEditBundleID = false
    @State private var selectedTemplate: LCBuilderTemplateOption = .swiftui
    @State private var sdkVersion: String = LCSDKManager.shared.defaultSDKVersion
    @State private var minimumIOSVersion = "17.0"
    @State private var errorMessage: String?

    private var trimmedName: String {
        projectName.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var availableSDKVersions: [String] {
        var versions = sdkManager.installedSDKs.map(\.version)
        if !versions.contains(sdkVersion) && !sdkVersion.isEmpty {
            versions.insert(sdkVersion, at: 0)
        }
        return versions.isEmpty ? ["27.2"] : versions
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Project Details") {
                    TextField(selectedTemplate.namePlaceholder, text: $projectName)
                        .autocorrectionDisabled()
                        .onChange(of: projectName) { _, newValue in
                            if !didManuallyEditBundleID {
                                bundleIdentifier = Self.autoBundleID(for: newValue)
                            }
                        }

                    if !selectedTemplate.isLinuxRuntime {
                        TextField("Bundle Identifier", text: $bundleIdentifier)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .font(.subheadline.monospaced())
                            .onChange(of: bundleIdentifier) { _, newValue in
                                let expected = Self.autoBundleID(for: projectName)
                                if newValue != expected {
                                    didManuallyEditBundleID = true
                                }
                            }
                    }
                }

                Section("iOS & LiveContainer Templates") {
                    ForEach(LCBuilderTemplateOption.iosTemplates) { option in
                        Button {
                            selectedTemplate = option
                        } label: {
                            templateRow(option)
                        }
                        .buttonStyle(.plain)
                    }
                }

                Section {
                    ForEach(LCBuilderTemplateOption.linuxTemplates) { option in
                        Button {
                            selectedTemplate = option
                        } label: {
                            templateRow(option)
                        }
                        .buttonStyle(.plain)
                    }
                } header: {
                    Text("Python & Web Apps (Linux OS)")
                } footer: {
                    Text("Runs on-device in Linux OS. Debian (glibc) is recommended for Python wheels and Next.js/Vite native binaries; Alpine is great for lightweight scripts.")
                }

                if !selectedTemplate.isLinuxRuntime {
                    Section("Target Environment") {
                        Picker("iOS SDK", selection: $sdkVersion) {
                            ForEach(availableSDKVersions, id: \.self) { ver in
                                Text("iOS \(ver)").tag(ver)
                            }
                        }

                        Picker("Minimum iOS", selection: $minimumIOSVersion) {
                            ForEach(["16.0", "17.0", "18.0", "26.0", "27.0"], id: \.self) { ver in
                                Text("iOS \(ver)").tag(ver)
                            }
                        }
                    }
                }
            }
            .navigationTitle("New Project")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Create") {
                        createProject()
                    }
                    .fontWeight(.semibold)
                    .disabled(trimmedName.isEmpty)
                }
            }
            .alert("Could Not Create Project", item: $errorMessage) { _ in
                Button("OK", role: .cancel) {}
            } message: { message in
                Text(message)
            }
        }
    }

    private func templateRow(_ option: LCBuilderTemplateOption) -> some View {
        HStack(spacing: 12) {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(option.tint.gradient)
                .frame(width: 34, height: 34)
                .overlay {
                    Image(systemName: option.systemImage)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .accessibilityHidden(true)
                }

            VStack(alignment: .leading, spacing: 2) {
                Text(option.title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                Text(option.subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }

            Spacer(minLength: 6)

            if selectedTemplate == option {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.tint)
            }
        }
        .contentShape(Rectangle())
    }

    private func createProject() {
        let trimmedBundleID = bundleIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
        let templateKey = selectedTemplate.rawValue
        do {
            let project = try LCStudioProjectStore.createProject(
                name: trimmedName,
                bundleIdentifier: selectedTemplate.isLinuxRuntime ? nil : (trimmedBundleID.isEmpty ? nil : trimmedBundleID),
                template: templateKey,
                sdkVersion: sdkVersion,
                minimumIOSVersion: minimumIOSVersion
            )

            // Ensure multi-language starter files & Linux build settings are scaffolded via LCStudioMultiLangTemplates
            if let multiTarget = LCStudioMultiLangTemplates.targetType(for: templateKey),
               let templateFiles = LCStudioMultiLangTemplates.files(for: templateKey, projectName: trimmedName) {
                let projectDir = LCStudioProjectStore.projectDirectory(id: project.id)
                let fm = FileManager.default
                var settings = LCStudioBuildManager.shared.loadSettings(for: project.id)

                if settings.targetType != multiTarget {
                    for dirName in ["Sources", "Resources", "Tests"] {
                        let dirURL = projectDir.appendingPathComponent(dirName, isDirectory: true)
                        if fm.fileExists(atPath: dirURL.path) {
                            try? fm.removeItem(at: dirURL)
                        }
                    }
                }

                for (relativePath, content) in templateFiles {
                    let fileURL = try LCStudioProjectStore.resolveSafePath(projectId: project.id, relativePath: relativePath)
                    if !fm.fileExists(atPath: fileURL.path) {
                        try fm.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                        try content.write(to: fileURL, atomically: true, encoding: .utf8)
                    }
                }

                settings.targetType = multiTarget
                if settings.linuxDevPort == nil {
                    settings.linuxDevPort = LCStudioMultiLangTemplates.defaultPort(for: templateKey)
                }
                LCStudioBuildManager.shared.saveSettings(settings, for: project.id)
            }

            onCreated(project)
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private static func autoBundleID(for name: String) -> String {
        let lowered = name.lowercased()
        var slug = ""
        var prevDash = false
        for scalar in lowered.unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) {
                slug.unicodeScalars.append(scalar)
                prevDash = false
            } else if !prevDash && !slug.isEmpty {
                slug.append("-")
                prevDash = true
            }
        }
        let cleaned = slug.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return "com.livecontainer.builder.\(cleaned.isEmpty ? "app" : String(cleaned.prefix(32)))"
    }
}

private enum LCBuilderTemplateOption: String, CaseIterable, Identifiable {
    case swiftui = "swiftui"
    case tabbed = "tabbed"
    case uikit = "uikit"
    case moduleDylib = "module_dylib"
    case moduleDylibObjC = "module_dylib_objc"
    case moduleDylibC = "module_dylib_c"
    case framework = "framework"
    case multiTarget = "multi_target"
    case pythonApp = "python_app"
    case pythonFastAPI = "python_fastapi"
    case nodeTS = "node_ts"
    case reactVite = "react_vite"
    case nextJS = "nextjs"
    case webAppStatic = "webapp_static"

    var id: String { rawValue }

    static var iosTemplates: [LCBuilderTemplateOption] {
        [.swiftui, .tabbed, .uikit, .moduleDylib, .moduleDylibObjC, .moduleDylibC, .framework, .multiTarget]
    }

    static var linuxTemplates: [LCBuilderTemplateOption] {
        [.pythonApp, .pythonFastAPI, .nodeTS, .reactVite, .nextJS, .webAppStatic]
    }

    var isLinuxRuntime: Bool {
        LCStudioMultiLangTemplates.targetType(for: rawValue)?.isLinuxRuntimeTarget == true
    }

    var namePlaceholder: String {
        switch self {
        case .pythonApp: return "Project Name (e.g. DataScraper)"
        case .pythonFastAPI: return "Project Name (e.g. NotesAPI)"
        case .nodeTS: return "Project Name (e.g. SyncServer)"
        case .reactVite: return "Project Name (e.g. DashboardUI)"
        case .nextJS: return "Project Name (e.g. PortfolioSite)"
        case .webAppStatic: return "Project Name (e.g. QuickPad)"
        default: return "Project Name (e.g. GlassTimer)"
        }
    }

    var title: String {
        switch self {
        case .swiftui: return "SwiftUI App"
        case .tabbed: return "Tabbed App"
        case .uikit: return "UIKit App"
        case .moduleDylib: return "Module (.dylib) — Swift"
        case .moduleDylibObjC: return "Module (.dylib) — ObjC"
        case .moduleDylibC: return "Module (.dylib) — C"
        case .framework: return "Dynamic Framework"
        case .multiTarget: return "Multi-Target"
        case .pythonApp: return "Python App (.venv)"
        case .pythonFastAPI: return "Python FastAPI"
        case .nodeTS: return "Node.js + TypeScript"
        case .reactVite: return "React + Vite"
        case .nextJS: return "Next.js App Router"
        case .webAppStatic: return "Static WebApp"
        }
    }

    var subtitle: String {
        switch self {
        case .swiftui: return "Single-window SwiftUI app with Liquid Glass starter view."
        case .tabbed: return "Multi-tab SwiftUI app with NavigationStack per tab."
        case .uikit: return "UIKit SceneDelegate & UIViewController starter app."
        case .moduleDylib: return "Swift LiveContainer module (.dylib) with constructor hook."
        case .moduleDylibObjC: return "Objective-C module (.dylib) with +load & swizzling scaffold."
        case .moduleDylibC: return "Pure C module (.dylib) with __attribute__((constructor))."
        case .framework: return "Reusable arm64 .framework bundle with public Swift API."
        case .multiTarget: return "Combined app + shared framework / module multi-target layout."
        case .pythonApp: return "Python 3 CLI script with automatic isolated .venv & requirements.txt."
        case .pythonFastAPI: return "FastAPI + Uvicorn server on :8000 with HTML landing & /api/health."
        case .nodeTS: return "TypeScript HTTP server (tsx) binding 0.0.0.0:3000 with live reload."
        case .reactVite: return "React 18 + Vite dev server on :5173 with polling hot reload."
        case .nextJS: return "Next.js App Router starter listening on 0.0.0.0:3000."
        case .webAppStatic: return "Zero-npm HTML/CSS/JS app served instantly on :8080."
        }
    }

    var systemImage: String {
        switch self {
        case .swiftui: return "sparkles.rectangle.stack"
        case .tabbed: return "rectangle.split.3x1"
        case .uikit: return "uiwindow.split.2x1"
        case .moduleDylib: return "puzzlepiece.extension.fill"
        case .moduleDylibObjC: return "wrench.and.screwdriver.fill"
        case .moduleDylibC: return "cpu.fill"
        case .framework: return "shippingbox.fill"
        case .multiTarget: return "square.stack.3d.up.fill"
        case .pythonApp: return "terminal.fill"
        case .pythonFastAPI: return "bolt.horizontal.circle.fill"
        case .nodeTS: return "server.rack"
        case .reactVite: return "atom"
        case .nextJS: return "globe.americas.fill"
        case .webAppStatic: return "safari.fill"
        }
    }

    var tint: Color {
        switch self {
        case .swiftui, .tabbed, .uikit: return .orange
        case .moduleDylib, .moduleDylibObjC, .moduleDylibC: return .indigo
        case .framework: return .teal
        case .multiTarget: return .purple
        case .pythonApp, .pythonFastAPI: return .blue
        case .nodeTS: return .green
        case .reactVite: return .cyan
        case .nextJS: return .purple
        case .webAppStatic: return .pink
        }
    }
}
