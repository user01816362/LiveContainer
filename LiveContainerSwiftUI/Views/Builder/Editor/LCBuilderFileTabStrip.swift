//
//  LCBuilderFileTabStrip.swift
//  LiveContainerSwiftUI
//
//  Draggable open-file tab strip, hairline build progress + contextual notice
//  header, and bottom collapsible mini-issues bar for the Builder Editor tab.
//

import SwiftUI

struct LCBuilderFileTabStrip: View {
    let openFiles: [String]
    let activeFilePath: String?
    let dirtyFiles: Set<String>
    let diagnosticSeverityByFile: [String: LCStudioDiagnosticSeverity]
    let onSelectFile: (String) -> Void
    let onCloseFile: (String) -> Void
    let onReorderTabs: ([String]) -> Void
    let onSaveFile: (String) -> Void
    let onRevertFile: (String) -> Void
    let onAskAgent: (String) -> Void
    let onCreateFile: () -> Void

    var body: some View {
        HStack(spacing: 0) {
            ScrollView(.horizontal) {
                HStack(spacing: 6) {
                    ForEach(openFiles, id: \.self) { path in
                        tabChip(for: path)
                    }
                    .reorderable()
                }
                .reorderContainer(for: String.self, itemID: \.self) { difference in
                    applyReorder(difference)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
            }
            .scrollIndicators(.hidden)

            Divider().frame(height: 20)

            Button(action: onCreateFile) {
                Image(systemName: "plus")
                    .font(.subheadline.weight(.semibold))
                    .frame(width: 36, height: 34)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .accessibilityLabel("New File")
        }
        .background(Color(uiColor: .secondarySystemBackground))
    }

    private func tabChip(for path: String) -> some View {
        let isActive = path == activeFilePath
        let isDirty = dirtyFiles.contains(path)
        let severity = diagnosticSeverityByFile[path]
        let displayName = (path as NSString).lastPathComponent

        return HStack(spacing: 5) {
            Button { onSelectFile(path) } label: {
                HStack(spacing: 5) {
                    Image(systemName: Self.iconName(for: path))
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(isActive ? Color.accentColor : Color.secondary)
                        .accessibilityHidden(true)
                    Text(displayName)
                        .font(.caption.weight(isActive ? .semibold : .regular))
                        .foregroundStyle(isActive ? .primary : .secondary)
                        .lineLimit(1)
                    if isDirty {
                        Circle().fill(Color.accentColor).frame(width: 5, height: 5).accessibilityLabel("Unsaved changes")
                    }
                    if let severity, severity != .note {
                        Circle().fill(severity == .error ? Color.red : Color.orange).frame(width: 6, height: 6)
                            .accessibilityLabel(severity.displayName)
                    }
                }
            }
            .buttonStyle(.plain)

            if isActive && openFiles.count > 1 {
                Button { onCloseFile(path) } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.secondary)
                        .padding(6)
                        .frame(minWidth: 28, minHeight: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Close \(displayName)")
            }
        }
        .padding(.leading, 10)
        .padding(.trailing, (isActive && openFiles.count > 1) ? 4 : 10)
        .padding(.vertical, (isActive && openFiles.count > 1) ? 2 : 6)
        .background {
            Capsule().fill(isActive ? Color(uiColor: .systemBackground) : Color(uiColor: .tertiarySystemFill).opacity(0.65))
        }
        .overlay {
            if isActive { Capsule().strokeBorder(Color(uiColor: .separator).opacity(0.45), lineWidth: 0.5) }
        }
        .contextMenu {
            if isDirty {
                Button { onSaveFile(path) } label: { Label("Save", systemImage: "square.and.arrow.down") }
                Button { onRevertFile(path) } label: { Label("Revert Changes", systemImage: "arrow.uturn.backward") }
            }
            Button { onAskAgent(path) } label: { Label("Ask Agent about File", systemImage: "sparkles") }
            if openFiles.count > 1 {
                Divider()
                Button(role: .destructive) { onCloseFile(path) } label: { Label("Close Tab", systemImage: "xmark") }
            }
        }
    }

    private func applyReorder(_ difference: ReorderDifference<String, ReorderableSingleCollectionIdentifier>) {
        let moving = Set(difference.sources)
        guard !moving.isEmpty else { return }
        var updated = openFiles
        var moved: [String] = []
        updated.removeAll { item in
            guard moving.contains(item) else { return false }
            moved.append(item)
            return true
        }
        switch difference.destination.position {
        case .before(let target):
            updated.insert(contentsOf: moved, at: updated.firstIndex(of: target) ?? updated.endIndex)
        case .end:
            updated.append(contentsOf: moved)
        }
        onReorderTabs(updated)
    }

    private static func iconName(for path: String) -> String {
        switch (path as NSString).pathExtension.lowercased() {
        case "swift": return "swift"
        case "m", "mm", "c", "cpp", "h": return "doc.text"
        case "json", "plist": return "curlybraces"
        case "md": return "doc.richtext"
        default: return "doc"
        }
    }
}

// MARK: - Hairline Progress Bar & Contextual Notice Strip

struct LCBuilderEditorNoticeStrip: View {
    let isBuilding: Bool
    let progress: Double
    let isAgentRunning: Bool
    let isMissingSDK: Bool
    let targetType: LCStudioTargetType
    let lastBuildResult: LCStudioBuildResult?
    let onOpenSDKs: () -> Void
    let onOpenConsole: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            if isBuilding {
                let clamped = max(0.05, min(1.0, progress))
                GeometryReader { proxy in
                    ZStack(alignment: .leading) {
                        Color.accentColor.opacity(0.18)
                        Color.accentColor
                            .frame(width: proxy.size.width * clamped)
                            .animation(.easeInOut(duration: 0.25), value: clamped)
                    }
                }
                .frame(height: 2)
            }

            if isAgentRunning {
                noticeRow(icon: "lock.fill", text: "Agent Editing — Read Only", tint: .orange, actionTitle: nil, action: nil)
            } else if isMissingSDK {
                noticeRow(icon: "shippingbox", text: "No iOS SDK installed", tint: .orange, actionTitle: "Install SDK", action: onOpenSDKs)
            } else if let result = lastBuildResult, !result.succeeded {
                noticeRow(
                    icon: "xmark.octagon.fill",
                    text: "\(max(1, result.errorCount)) build error\(result.errorCount == 1 ? "" : "s")",
                    tint: .red,
                    actionTitle: "Console",
                    action: onOpenConsole
                )
            } else if let result = lastBuildResult, result.succeeded, targetType == .moduleDylib, result.outputDylibPath != nil {
                noticeRow(icon: "checkmark.circle.fill", text: "Module Installed", tint: .green, actionTitle: nil, action: nil)
            }
        }
    }

    private func noticeRow(icon: String, text: String, tint: Color, actionTitle: String?, action: (() -> Void)?) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon).font(.caption2.weight(.semibold)).foregroundStyle(tint)
            Text(text).font(.caption.weight(.medium)).foregroundStyle(.primary).lineLimit(1)
            Spacer(minLength: 6)
            if let actionTitle, let action {
                Button(actionTitle, action: action).font(.caption.weight(.semibold)).foregroundStyle(tint)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background { tint.opacity(0.10) }
    }
}

// MARK: - Bottom Collapsible Mini-Issues Bar

struct LCBuilderMiniIssuesBar: View {
    let diagnostics: [LCStudioDiagnostic]
    let errorCount: Int
    let warningCount: Int
    @Binding var isExpanded: Bool
    let onTapDiagnostic: (LCStudioDiagnostic) -> Void
    let onFixWithAgent: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: 10) {
                Button {
                    withAnimation(.snappy(duration: 0.2)) { isExpanded.toggle() }
                } label: {
                    HStack(spacing: 6) {
                        if errorCount > 0 { Label("\(errorCount)", systemImage: "xmark.octagon.fill").foregroundStyle(.red) }
                        if warningCount > 0 { Label("\(warningCount)", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange) }
                        if errorCount == 0 && warningCount == 0 {
                            Label("\(diagnostics.count) note(s)", systemImage: "info.circle.fill").foregroundStyle(.blue)
                        }
                        Spacer(minLength: 4)
                        Image(systemName: isExpanded ? "chevron.down" : "chevron.up").foregroundStyle(.secondary)
                    }
                    .font(.caption.weight(.semibold))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if errorCount > 0 {
                    Button(action: onFixWithAgent) {
                        Label("Fix with Agent", systemImage: "sparkles").font(.caption2.weight(.semibold))
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.mini)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)

            if isExpanded {
                Divider()
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        ForEach(diagnostics) { diag in
                            Button { onTapDiagnostic(diag) } label: {
                                HStack(alignment: .top, spacing: 8) {
                                    Image(systemName: diag.severity.systemImage)
                                        .font(.caption)
                                        .foregroundStyle(diag.severity == .error ? .red : (diag.severity == .warning ? .orange : .blue))
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(diag.message).font(.caption.monospaced()).foregroundStyle(.primary).lineLimit(2)
                                        if let loc = diag.locationText {
                                            Text(loc).font(.caption2.monospaced()).foregroundStyle(.secondary).lineLimit(1)
                                        }
                                    }
                                    Spacer(minLength: 4)
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(Color(uiColor: .tertiarySystemFill), in: RoundedRectangle(cornerRadius: 8))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(10)
                }
                .frame(maxHeight: 150)
            }
        }
        .background(Color(uiColor: .secondarySystemBackground))
    }
}
