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
    @State private var manualToken = ""
    @State private var isImporting = false
    @State private var errorMessage: String?

    private var githubService: LCLinuxGitHubService {
        LCLinuxGitHubService.shared
    }

    private var trimmedRepoURL: String {
        repoURL.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var trimmedManualToken: String {
        manualToken.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    if githubService.isAuthenticated {
                        HStack(spacing: 8) {
                            HStack(spacing: 5) {
                                Image(systemName: "checkmark.circle.fill")
                                    .font(.caption.weight(.semibold))
                                if let login = githubService.profile?.login, !login.isEmpty {
                                    Text("@\(login)")
                                        .font(.caption.weight(.semibold))
                                } else {
                                    Text("GitHub Connected")
                                        .font(.caption.weight(.semibold))
                                }
                            }
                            .foregroundStyle(.green)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(Color.green.opacity(0.14), in: Capsule())

                            Spacer()

                            Text("Private repos enabled")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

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

                    SecureField(
                        githubService.isAuthenticated
                            ? "Override Token (optional, using saved GitHub auth)"
                            : "Personal Access Token (optional, for private repos)",
                        text: $manualToken
                    )
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .font(.subheadline.monospaced())
                    .accessibilityLabel("GitHub Access Token")
                } header: {
                    Text("Repository")
                } footer: {
                    if githubService.isAuthenticated {
                        Text("Downloads the repository archive directly into StudioProjects using your saved GitHub credentials unless a manual token is provided.")
                    } else {
                        Text("Downloads the repository archive directly into StudioProjects for on-device editing and builds.")
                    }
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
            .task {
                if githubService.currentToken() != nil,
                   githubService.profile == nil,
                   !githubService.isCheckingAuth {
                    await githubService.refreshAuthStatus()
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
        let effectiveToken: String? = trimmedManualToken.isEmpty
            ? githubService.currentToken()
            : trimmedManualToken

        isImporting = true
        defer { isImporting = false }

        do {
            let project = try await LCStudioBuildManager.shared.importProjectFromGitHub(
                repoURLString: trimmedRepoURL,
                branch: trimmedBranch.isEmpty ? nil : trimmedBranch,
                token: effectiveToken
            )
            onImported(project)
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
