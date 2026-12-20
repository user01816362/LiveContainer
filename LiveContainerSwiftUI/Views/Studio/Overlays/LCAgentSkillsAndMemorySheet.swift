//
//  LCAgentSkillsAndMemorySheet.swift
//  LiveContainerSwiftUI
//
//  Native NavigationStack sheet for managing `SKILL.md` workflows and `MEMORY.md` entries.
//

import SwiftUI
import UIKit

// MARK: - Skills (SKILL.md) & Memory (MEMORY.md) Management Sheet

enum LCAgentSkillsAndMemoryTab: String, CaseIterable, Identifiable, Hashable, Sendable {
    case skills
    case memory

    var id: String { rawValue }

    var title: String {
        switch self {
        case .skills: return "Skills"
        case .memory: return "Memory"
        }
    }
}

struct LCAgentSkillsAndMemorySheet: View {
    let initialTab: LCAgentSkillsAndMemoryTab
    let projectRoot: URL?
    let activeProjectId: String?
    let isIncognito: Bool
    let onInvokeSkill: (LCAgentSkillMetadata) -> Void

    @Environment(\.dismiss) private var dismiss
    private let skillManager = LCAgentSkillManager.shared
    private let memoryManager = LCAgentMemoryManager.shared

    @State private var selectedTab: LCAgentSkillsAndMemoryTab = .skills
    @State private var didApplyInitialTab = false
    @State private var showNewSkillSheet = false
    @State private var showNewMemorySheet = false
    @State private var showMemoryMarkdownPreview = false
    @State private var feedbackMessage: String?

    private var projectSkills: [LCAgentSkillMetadata] {
        skillManager.skills.filter { $0.scope == .project }
    }

    private var globalSkills: [LCAgentSkillMetadata] {
        skillManager.skills.filter { $0.scope == .global }
    }

    private var nonEmptyMemoryCategories: [LCAgentMemoryCategory] {
        LCAgentMemoryCategory.allCases.filter { category in
            memoryManager.entries.contains { $0.category == category }
        }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker("Workspace Section", selection: $selectedTab) {
                    ForEach(LCAgentSkillsAndMemoryTab.allCases) { tab in
                        Text(tab.title).tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)

                if let feedbackMessage {
                    HStack(spacing: 8) {
                        Image(systemName: "info.circle.fill")
                            .font(.caption)
                            .foregroundStyle(.orange)
                        Text(feedbackMessage)
                            .font(.caption)
                            .foregroundStyle(.primary)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer()
                        Button {
                            self.feedbackMessage = nil
                        } label: {
                            Image(systemName: "xmark")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .frame(minWidth: 36, minHeight: 36)
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .padding(.horizontal, 16)
                    .padding(.bottom, 8)
                }

                switch selectedTab {
                case .skills:
                    skillsTabContent
                case .memory:
                    memoryTabContent
                }
            }
            .navigationTitle(selectedTab == .skills ? "Agent Skills" : "Agent Memory")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Done") {
                        dismiss()
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    if selectedTab == .skills {
                        Button {
                            showNewSkillSheet = true
                        } label: {
                            Label("New Skill", systemImage: "plus")
                        }
                        .accessibilityLabel("Create New Skill")
                    } else {
                        Button {
                            showNewMemorySheet = true
                        } label: {
                            Label("Add Memory", systemImage: "plus")
                        }
                        .disabled(isIncognito)
                        .accessibilityLabel("Add New Memory")
                    }
                }
            }
            .onAppear {
                if !didApplyInitialTab {
                    selectedTab = initialTab
                    didApplyInitialTab = true
                }
                _ = skillManager.discoverSkills(projectRoot: projectRoot)
                memoryManager.ensureLoaded()
            }
            .sheet(isPresented: $showNewSkillSheet) {
                LCAgentNewSkillEditorSheet(projectRoot: projectRoot) { createdSkill in
                    feedbackMessage = "Saved /\(createdSkill.name) (\(createdSkill.scope.displayName) Skill)."
                }
            }
            .sheet(isPresented: $showNewMemorySheet) {
                LCAgentNewMemoryEditorSheet(activeProjectId: activeProjectId) { savedEntry in
                    feedbackMessage = "Saved memory \"\(savedEntry.title)\"."
                }
            }
        }
    }

    // MARK: - Skills Tab

    private var skillsTabContent: some View {
        List {
            if skillManager.skills.isEmpty {
                ContentUnavailableView {
                    Label("No SKILL.md Workflows Yet", systemImage: "wand.and.stars")
                } description: {
                    Text("Create reusable agentskills.io SKILL.md instructions for this project or globally across all chats.")
                } actions: {
                    Button {
                        showNewSkillSheet = true
                    } label: {
                        Label("New Skill", systemImage: "plus")
                    }
                    .buttonStyle(.borderedProminent)
                }
                .listRowBackground(Color.clear)
            } else {
                if !projectSkills.isEmpty {
                    Section("Project Skills (.agents/skills)") {
                        ForEach(projectSkills) { skill in
                            skillRow(skill)
                        }
                        .onDelete { offsets in
                            deleteSkills(from: projectSkills, at: offsets)
                        }
                    }
                }

                if !globalSkills.isEmpty {
                    Section("Global Skills") {
                        ForEach(globalSkills) { skill in
                            skillRow(skill)
                        }
                        .onDelete { offsets in
                            deleteSkills(from: globalSkills, at: offsets)
                        }
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .refreshable {
            _ = skillManager.discoverSkills(projectRoot: projectRoot)
        }
    }

    private func skillRow(_ skill: LCAgentSkillMetadata) -> some View {
        let scopeTint: Color = skill.scope == .project ? .purple : .indigo

        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 8) {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text("/\(skill.name)")
                            .font(.subheadline.monospaced().weight(.semibold))
                            .foregroundStyle(.primary)

                        Text("\(skill.scope.displayName) Skill")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(scopeTint)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(scopeTint.opacity(0.14), in: Capsule())
                    }

                    Text(skill.description)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }

                Spacer(minLength: 6)

                Button {
                    onInvokeSkill(skill)
                    dismiss()
                } label: {
                    Text("Use /\(skill.name)")
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                }
                .buttonStyle(.borderedProminent)
                .tint(scopeTint)
                .controlSize(.small)
                .frame(minHeight: 36)
            }

            if skill.hasScripts || skill.hasReferences || skill.hasAssets {
                HStack(spacing: 6) {
                    if skill.hasScripts {
                        skillResourcePill("scripts/", systemImage: "terminal")
                    }
                    if skill.hasReferences {
                        skillResourcePill("references/", systemImage: "book.closed")
                    }
                    if skill.hasAssets {
                        skillResourcePill("assets/", systemImage: "photo.on.rectangle")
                    }
                }
            }
        }
        .padding(.vertical, 4)
        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
            Button(role: .destructive) {
                deleteSkill(skill)
            } label: {
                Label("Delete", systemImage: "trash")
            }
        }
    }

    private func skillResourcePill(_ label: String, systemImage: String) -> some View {
        Label(label, systemImage: systemImage)
            .font(.caption2.monospaced().weight(.medium))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(Color.primary.opacity(0.06), in: Capsule())
    }

    private func deleteSkills(from list: [LCAgentSkillMetadata], at offsets: IndexSet) {
        for idx in offsets where list.indices.contains(idx) {
            deleteSkill(list[idx])
        }
    }

    private func deleteSkill(_ skill: LCAgentSkillMetadata) {
        do {
            try skillManager.deleteSkill(name: skill.name, scope: skill.scope, projectRoot: projectRoot)
        } catch {
            feedbackMessage = error.localizedDescription
        }
    }

    // MARK: - Memory Tab

    private var memoryTabContent: some View {
        List {
            if isIncognito {
                Section {
                    HStack(alignment: .top, spacing: 10) {
                        LCAgentIncognitoHatIcon(size: 18)
                            .foregroundStyle(.indigo)
                            .padding(.top, 2)

                        VStack(alignment: .leading, spacing: 3) {
                            Text("Incognito Mode Active")
                                .font(.subheadline.weight(.semibold))
                            Text("Persistent memory writes are disabled while Incognito Mode is active. Exit Incognito to add, pin, or delete memories.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .padding(.vertical, 4)
                }
            }

            Section {
                DisclosureGroup(isExpanded: $showMemoryMarkdownPreview) {
                    VStack(alignment: .leading, spacing: 8) {
                        let markdownText = memoryManager.readMemoryMarkdown()
                        ScrollView(.horizontal) {
                            Text(markdownText)
                                .font(.caption.monospaced())
                                .foregroundStyle(.primary)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .scrollIndicators(.visible)
                        .frame(maxHeight: 220)
                        .padding(10)
                        .background(Color(uiColor: .tertiarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 10, style: .continuous))

                        Button {
                            UIPasteboard.general.string = markdownText
                            feedbackMessage = "Copied MEMORY.md to clipboard."
                        } label: {
                            Label("Copy MEMORY.md", systemImage: "doc.on.doc")
                                .font(.caption.weight(.semibold))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                    .padding(.top, 6)
                } label: {
                    Label {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("MEMORY.md Preview")
                                .font(.subheadline.weight(.semibold))
                            Text("\(memoryManager.entries.count) saved entr\(memoryManager.entries.count == 1 ? "y" : "ies")")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    } icon: {
                        Image(systemName: "doc.plaintext")
                            .foregroundStyle(.purple)
                    }
                }
            }

            if memoryManager.entries.isEmpty {
                ContentUnavailableView {
                    Label("No Saved Memories Yet", systemImage: "brain")
                } description: {
                    Text("Save durable preferences, project architecture notes, or workflows so the agent remembers them across chats.")
                } actions: {
                    if !isIncognito {
                        Button {
                            showNewMemorySheet = true
                        } label: {
                            Label("Add Memory", systemImage: "plus")
                        }
                        .buttonStyle(.borderedProminent)
                    }
                }
                .listRowBackground(Color.clear)
            } else {
                ForEach(nonEmptyMemoryCategories) { category in
                    let items = memoryManager.entries.filter { $0.category == category }
                    Section {
                        ForEach(items) { entry in
                            memoryRow(entry)
                        }
                    } header: {
                        Label(category.displayName, systemImage: category.iconName)
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .refreshable {
            memoryManager.reloadFromDisk()
        }
    }

    private func memoryRow(_ entry: LCAgentMemoryEntry) -> some View {
        HStack(alignment: .top, spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(entry.title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)

                    Text(entry.projectId == nil ? "Global" : "Project")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(entry.projectId == nil ? Color.secondary : Color.purple)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(
                            (entry.projectId == nil ? Color.primary : Color.purple).opacity(0.10),
                            in: Capsule()
                        )
                }

                Text(entry.content)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(3)
            }

            Spacer(minLength: 4)

            Button {
                guard !isIncognito else { return }
                do {
                    _ = try memoryManager.updateMemory(id: entry.id, pinned: !entry.pinned)
                } catch {
                    feedbackMessage = error.localizedDescription
                }
            } label: {
                Image(systemName: entry.pinned ? "pin.fill" : "pin")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(entry.pinned ? Color.orange : Color.secondary)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(isIncognito)
            .accessibilityLabel(entry.pinned ? "Unpin \(entry.title)" : "Pin \(entry.title)")
        }
        .padding(.vertical, 2)
        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
            if !isIncognito {
                Button(role: .destructive) {
                    _ = memoryManager.deleteMemory(id: entry.id)
                } label: {
                    Label("Delete", systemImage: "trash")
                }
            }
        }
    }
}

// MARK: - Create New Skill Inline Sheet

private struct LCAgentNewSkillEditorSheet: View {
    let projectRoot: URL?
    let onSaved: (LCAgentSkillMetadata) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var description = ""
    @State private var scope: LCAgentSkillScope = .global
    @State private var instructions = ""
    @State private var errorMessage: String?

    private var normalizedName: String {
        name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private var isNameValid: Bool {
        LCAgentSkillManager.isValidSkillName(normalizedName)
    }

    private var canSave: Bool {
        isNameValid && !description.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        NavigationStack {
            Form {
                if let errorMessage {
                    Section {
                        Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                }

                Section("Skill Identity") {
                    TextField("name (e.g. swift-review)", text: $name)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.body.monospaced())

                    if !name.isEmpty && !isNameValid {
                        Text("Use 1–64 lowercase letters, digits, or single hyphens (no leading/trailing '-' or '--').")
                            .font(.caption2)
                            .foregroundStyle(.orange)
                    }

                    TextField("Short description (what it does & when to use it)", text: $description, axis: .vertical)
                        .lineLimit(2...4)

                    Picker("Scope", selection: $scope) {
                        Text("Global").tag(LCAgentSkillScope.global)
                        if projectRoot != nil {
                            Text("Current Project (.agents/skills)").tag(LCAgentSkillScope.project)
                        }
                    }
                }

                Section("Instructions (SKILL.md Markdown)") {
                    TextEditor(text: $instructions)
                        .font(.body.monospaced())
                        .frame(minHeight: 180)
                }
            }
            .navigationTitle("New Skill")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Save") {
                        saveSkill()
                    }
                    .fontWeight(.semibold)
                    .disabled(!canSave)
                }
            }
        }
    }

    private func saveSkill() {
        do {
            let saved = try LCAgentSkillManager.shared.createOrUpdateSkill(
                name: normalizedName,
                description: description,
                body: instructions,
                scope: scope,
                projectRoot: projectRoot,
                overwrite: true
            )
            onSaved(saved)
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

// MARK: - Create New Memory Inline Sheet

private struct LCAgentNewMemoryEditorSheet: View {
    let activeProjectId: String?
    let onSaved: (LCAgentMemoryEntry) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var title = ""
    @State private var content = ""
    @State private var category: LCAgentMemoryCategory = .fact
    @State private var scopeToProject = false
    @State private var pinned = false
    @State private var errorMessage: String?

    private var canSave: Bool {
        !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        NavigationStack {
            Form {
                if let errorMessage {
                    Section {
                        Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                }

                Section("Memory Details") {
                    TextField("Short title", text: $title)

                    Picker("Category", selection: $category) {
                        ForEach(LCAgentMemoryCategory.allCases) { item in
                            Label(item.displayName, systemImage: item.iconName)
                                .tag(item)
                        }
                    }

                    if activeProjectId != nil {
                        Toggle("Scope to Active Project", isOn: $scopeToProject)
                    }

                    Toggle("Pin in New Chats", isOn: $pinned)
                }

                Section("Content") {
                    TextEditor(text: $content)
                        .frame(minHeight: 140)
                }
            }
            .navigationTitle("Add Memory")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Save") {
                        saveMemory()
                    }
                    .fontWeight(.semibold)
                    .disabled(!canSave)
                }
            }
        }
    }

    private func saveMemory() {
        do {
            let entry = try LCAgentMemoryManager.shared.saveMemory(
                title: title,
                content: content,
                category: category,
                projectId: scopeToProject ? activeProjectId : nil,
                pinned: pinned
            )
            onSaved(entry)
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
