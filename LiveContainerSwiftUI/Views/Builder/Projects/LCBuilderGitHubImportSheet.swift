//
//  LCBuilderGitHubImportSheet.swift
//  LiveContainerSwiftUI
//
//  Sheet for importing a GitHub repository directly into LiveContainer Builder.
//

import SwiftUI

struct LCBuilderGitHubImportSheet: View {
    @Environment(\.dismiss) private var dismiss
    let onImported: (LCStudioProjectInfo) -> Void

    @State private var repoURL = ""
    @State private var branch = ""
    @State private var isImporting = false
    @State private var errorMessage: String?

    private var trimmedRepoURL: String {
        repoURL.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("https://github.com/owner/repo", text: $repoURL)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.subheadline.monospaced())
                        .accessibilityLabel("GitHub Repository URL")

                    TextField("Branch (optional, default main)", text: $branch)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.subheadline.monospaced())
                        .accessibilityLabel("Git Branch")
                } header: {
                    Text("Repository")
                } footer: {
                    Text("Downloads the repository archive directly into StudioProjects for on-device editing and builds.")
                }

                if isImporting {
                    Section {
                        HStack(spacing: 10) {
                            ProgressView()
                            Text("Downloading and importing repository…")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .navigationTitle("Import from GitHub")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Cancel") { dismiss() }
                        .disabled(isImporting)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Import") {
                        Task { await runImport() }
                    }
                    .fontWeight(.semibold)
                    .disabled(isImporting || trimmedRepoURL.isEmpty)
                }
            }
            .alert("GitHub Import Failed", item: $errorMessage) { _ in
                Button("OK", role: .cancel) {}
            } message: { message in
                Text(message)
            }
        }
    }

    private func runImport() async {
        guard !trimmedRepoURL.isEmpty else { return }
        let trimmedBranch = branch.trimmingCharacters(in: .whitespacesAndNewlines)

        isImporting = true
        defer { isImporting = false }

        do {
            let project = try await LCStudioBuildManager.shared.importProjectFromGitHub(
                repoURLString: trimmedRepoURL,
                branch: trimmedBranch.isEmpty ? nil : trimmedBranch
            )
            onImported(project)
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
