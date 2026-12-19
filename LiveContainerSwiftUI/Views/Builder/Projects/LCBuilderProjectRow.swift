//
//  LCBuilderProjectRow.swift
//  LiveContainerSwiftUI
//
//  Appwright-style inset-grouped project row with 42pt target-colored icon tile,
//  target/language badge, relative last-build summary, result status icon, and
//  shared target presentation helpers for Builder's Projects & Editor tabs.
//

import SwiftUI

enum LCBuilderTargetPresentation {
    static func quickLaunchMode(for targetType: LCStudioTargetType) -> LCStudioLaunchMode {
        switch targetType {
        case .app: return .installAndStage
        case .moduleDylib: return .installOnly
        case .framework, .swiftTests: return .buildOnly
        case .python, .webApp: return .runInLinux
        }
    }

    static func buildActionTitle(for targetType: LCStudioTargetType) -> String {
        switch targetType {
        case .app: return "Build & Run"
        case .moduleDylib: return "Build & Install"
        case .framework: return "Build Framework"
        case .swiftTests: return "Build Tests"
        case .python: return "Run Python"
        case .webApp: return "Run Web App"
        }
    }

    static func buildActionIcon(for targetType: LCStudioTargetType) -> String {
        switch targetType {
        case .app: return "play.fill"
        case .moduleDylib: return "arrow.down.circle.fill"
        case .framework: return "hammer.fill"
        case .swiftTests: return "checkmark.diamond.fill"
        case .python: return "play.fill"
        case .webApp: return "globe"
        }
    }

    static func exportArtifactTitle(for targetType: LCStudioTargetType) -> String {
        switch targetType {
        case .app, .swiftTests: return "Export .ipa"
        case .moduleDylib: return "Export .dylib"
        case .framework: return "Export .framework"
        case .python, .webApp: return "Export Project (.zip)"
        }
    }

    static func artifactKind(for targetType: LCStudioTargetType) -> String {
        switch targetType {
        case .app, .swiftTests: return "ipa"
        case .moduleDylib: return "dylib"
        case .framework: return "framework"
        case .python, .webApp: return "project_zip"
        }
    }

    static func badgeLabel(for projectId: String, targetType: LCStudioTargetType) -> String {
        let files = LCStudioProjectStore.listRelativeFiles(projectId: projectId)
        switch targetType {
        case .python:
            let hasRequirements = files.contains("requirements.txt")
            if hasRequirements,
               let reqURL = try? LCStudioProjectStore.resolveSafePath(projectId: projectId, relativePath: "requirements.txt"),
               let content = try? String(contentsOf: reqURL, encoding: .utf8).lowercased() {
                if content.contains("fastapi") { return "Python · FastAPI" }
                if content.contains("flask") { return "Python · Flask" }
            }
            return "Python · .venv"
        case .webApp:
            if files.contains(where: { $0 == "next.config.mjs" || $0 == "next.config.js" || $0 == "next.config.ts" }) {
                return "Web · Next.js"
            }
            if files.contains(where: { $0 == "vite.config.ts" || $0 == "vite.config.js" || $0 == "vite.config.mjs" }) {
                return "Web · React+Vite"
            }
            if files.contains("tsconfig.json") {
                return "Node · TS"
            }
            if files.contains("package.json") {
                return "Node.js"
            }
            return "Web · Static"
        case .app, .moduleDylib, .framework, .swiftTests:
            let hasSwift = files.contains { $0.hasSuffix(".swift") }
            let hasObjC = files.contains { $0.hasSuffix(".m") || $0.hasSuffix(".mm") }
            let hasC = files.contains { $0.hasSuffix(".c") }
            let lang = hasSwift ? "Swift" : (hasObjC ? "ObjC" : (hasC ? "C" : "Swift"))
            switch targetType {
            case .app: return "App · \(lang)"
            case .moduleDylib: return "Module · \(lang)"
            case .framework: return "Framework · \(lang)"
            case .swiftTests: return "Tests · \(lang)"
            case .python, .webApp: return targetType.displayName
            }
        }
    }
}

struct LCBuilderProjectContextActions: View {
    let targetType: LCStudioTargetType
    let isBuilding: Bool
    let onOpen: () -> Void
    let onBuild: () -> Void
    let onDuplicate: () -> Void
    let onRename: () -> Void
    let onExportZip: () -> Void
    let onExportArtifact: () -> Void
    let onDelete: () -> Void

    var body: some View {
        Button(action: onOpen) { Label("Open in Editor", systemImage: "chevron.left.forwardslash.chevron.right") }
        Button(action: onBuild) {
            Label(LCBuilderTargetPresentation.buildActionTitle(for: targetType), systemImage: LCBuilderTargetPresentation.buildActionIcon(for: targetType))
        }
        .disabled(isBuilding)
        Divider()
        Button(action: onDuplicate) { Label("Duplicate", systemImage: "doc.on.doc") }
        Button(action: onRename) { Label("Rename…", systemImage: "pencil") }
        Divider()
        Button(action: onExportZip) { Label("Export Project (.zip)", systemImage: "doc.zipper") }
        Button(action: onExportArtifact) {
            Label(LCBuilderTargetPresentation.exportArtifactTitle(for: targetType), systemImage: "square.and.arrow.up")
        }
        Divider()
        Button(role: .destructive, action: onDelete) { Label("Delete", systemImage: "trash") }
            .disabled(isBuilding)
    }
}

struct LCBuilderProjectRow: View {
    let project: LCStudioProjectInfo
    let targetType: LCStudioTargetType
    let languageBadge: String
    let lastBuild: LCStudioBuildResult?
    let isBuilding: Bool
    let isSelected: Bool

    var body: some View {
        HStack(spacing: 12) {
            targetIconTile

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(project.name).font(.body.weight(.semibold)).foregroundStyle(.primary).lineLimit(1)
                    if isSelected {
                        Circle().fill(Color.accentColor).frame(width: 6, height: 6).accessibilityHidden(true)
                    }
                }

                HStack(spacing: 6) {
                    Text(languageBadge)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(badgeTint)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(badgeTint.opacity(0.14), in: Capsule())
                    Text(targetType.isLinuxRuntimeTarget ? "Linux OS" : "iOS \(project.sdkVersion)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                lastBuildSubtitle
            }

            Spacer(minLength: 8)
            resultIcon
        }
        .padding(.vertical, 3)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilitySummary)
    }

    private var targetIconTile: some View {
        RoundedRectangle(cornerRadius: 10, style: .continuous)
            .fill(LinearGradient(colors: tileGradientColors, startPoint: .topLeading, endPoint: .bottomTrailing))
            .frame(width: 42, height: 42)
            .overlay {
                Image(systemName: tileSystemImage)
                    .font(.system(size: 19, weight: .semibold))
                    .foregroundStyle(.white)
                    .accessibilityHidden(true)
            }
            .shadow(color: tileGradientColors.first?.opacity(0.22) ?? .clear, radius: 4, y: 2)
    }

    @ViewBuilder
    private var lastBuildSubtitle: some View {
        if isBuilding {
            Text("Building…").font(.caption).foregroundStyle(.tint).lineLimit(1)
        } else if let lastBuild {
            HStack(spacing: 4) {
                if lastBuild.succeeded {
                    Text(String(format: "Built in %.1fs", max(0, lastBuild.durationSeconds))).foregroundStyle(.secondary)
                } else {
                    Text("\(max(1, lastBuild.errorCount)) error\(lastBuild.errorCount == 1 ? "" : "s")").foregroundStyle(.red)
                }
                Text("•").foregroundStyle(.tertiary)
                Text(lastBuild.timestamp, style: .relative).foregroundStyle(.secondary)
            }
            .font(.caption)
            .lineLimit(1)
        } else {
            Text(targetType.isLinuxRuntimeTarget ? targetType.displayName : project.bundleIdentifier)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
    }

    @ViewBuilder
    private var resultIcon: some View {
        if isBuilding {
            ProgressView().controlSize(.small)
        } else if let lastBuild {
            Image(systemName: lastBuild.succeeded ? "checkmark.circle.fill" : "xmark.circle.fill")
                .font(.title3)
                .foregroundStyle(lastBuild.succeeded ? Color.green : Color.red)
                .accessibilityHidden(true)
        } else {
            Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary).accessibilityHidden(true)
        }
    }

    private var tileGradientColors: [Color] {
        switch targetType {
        case .app: return [.orange, .red]
        case .moduleDylib: return [.indigo, .purple]
        case .framework: return [.teal, .cyan]
        case .swiftTests: return [.green, .mint]
        case .python: return [.blue, .teal]
        case .webApp: return [.purple, .pink]
        }
    }

    private var badgeTint: Color {
        switch targetType {
        case .app: return .orange
        case .moduleDylib: return .indigo
        case .framework: return .teal
        case .swiftTests: return .green
        case .python: return .blue
        case .webApp: return .pink
        }
    }

    private var tileSystemImage: String {
        switch targetType {
        case .app: return "app.fill"
        case .moduleDylib: return "puzzlepiece.extension.fill"
        case .framework: return "shippingbox.fill"
        case .swiftTests: return "checkmark.diamond.fill"
        case .python: return "terminal.fill"
        case .webApp: return "globe"
        }
    }

    private var accessibilitySummary: String {
        let runtimeText = targetType.isLinuxRuntimeTarget ? "Linux OS" : "SDK iOS \(project.sdkVersion)"
        var parts = [project.name, languageBadge, runtimeText]
        if isBuilding { parts.append("Building") }
        else if let lastBuild {
            parts.append(lastBuild.succeeded ? "Last build succeeded" : "Last build failed with \(lastBuild.errorCount) errors")
        }
        return parts.joined(separator: ", ")
    }
}
