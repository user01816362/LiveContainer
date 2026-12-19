//
//  LCBuilderNewProjectSheet.swift
//  LiveContainerSwiftUI
//
//  New Builder project creation sheet with auto-generated Bundle Identifier
//  and visual template picker covering all 8 supported Builder templates.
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
                    TextField("Project Name (e.g. GlassTimer)", text: $projectName)
                        .autocorrectionDisabled()
                        .onChange(of: projectName) { _, newValue in
                            if !didManuallyEditBundleID {
                                bundleIdentifier = Self.autoBundleID(for: newValue)
                            }
                        }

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

                Section("Template") {
                    ForEach(LCBuilderTemplateOption.allCases) { option in
                        Button {
                            selectedTemplate = option
                        } label: {
                            templateRow(option)
                        }
                        .buttonStyle(.plain)
                    }
                }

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
        do {
            let project = try LCStudioProjectStore.createProject(
                name: trimmedName,
                bundleIdentifier: trimmedBundleID.isEmpty ? nil : trimmedBundleID,
                template: selectedTemplate.rawValue,
                sdkVersion: sdkVersion,
                minimumIOSVersion: minimumIOSVersion
            )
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

    var id: String { rawValue }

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
        }
    }

    var tint: Color {
        switch self {
        case .swiftui, .tabbed, .uikit: return .orange
        case .moduleDylib, .moduleDylibObjC, .moduleDylibC: return .indigo
        case .framework: return .teal
        case .multiTarget: return .purple
        }
    }
}
