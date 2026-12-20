//
//  LCSelfSignerAccountsView.swift
//  LiveContainerSwiftUI
//

import SwiftUI

/// Manages signed-in Apple Accounts and their associated Developer Teams.
struct LCSelfSignerAccountsView: View {
    private let signerManager = LCSelfSignerManager.shared
    @State private var accountToRemove: LCSignerAccountRecord?
    @State private var localError: String?

    var body: some View {
        List {
            if let localError {
                Section {
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.red)
                            .accessibilityHidden(true)
                        Text(localError)
                            .font(.footnote)
                            .foregroundStyle(.red)
                        Spacer(minLength: 6)
                        Button {
                            self.localError = nil
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Dismiss error")
                    }
                }
            }

            if signerManager.accounts.isEmpty {
                Section {
                    ContentUnavailableView {
                        Label("No Apple Accounts", systemImage: "person.crop.circle.badge.plus")
                    } description: {
                        Text("Sign in with an Apple Account to sign LiveContainer, sync your JIT-less certificate, and sideload IPAs.")
                    } actions: {
                        Button {
                            signerManager.isSignInSheetPresented = true
                        } label: {
                            LCGlassButtonLabel(
                                title: "Add Apple Account",
                                systemImage: "person.crop.circle.badge.plus",
                                prominent: true
                            )
                        }
                        .buttonStyle(.glassProminent)
                        .tint(.blue)
                        .controlSize(.large)
                    }
                    .listRowBackground(Color.clear)
                }
            } else {
                Section {
                    ForEach(signerManager.accounts) { account in
                        AccountRow(
                            account: account,
                            isActive: account.id == signerManager.activeAccountID,
                            onSelect: {
                                signerManager.switchAccount(id: account.id)
                            },
                            onSelectTeam: { teamID in
                                signerManager.selectTeam(teamID: teamID, forAccountID: account.id)
                            }
                        )
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            Button(role: .destructive) {
                                accountToRemove = account
                            } label: {
                                Label("Remove", systemImage: "trash")
                            }
                        }
                    }
                } header: {
                    Text("Signed-In Accounts")
                } footer: {
                    Text("Tap an account to make it active for signing and certificate sync. Multi-team accounts can switch teams inline.")
                }

                Section {
                    Button {
                        signerManager.isSignInSheetPresented = true
                    } label: {
                        Label("Add Apple Account", systemImage: "plus.circle.fill")
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Accounts & Teams")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    signerManager.isSignInSheetPresented = true
                } label: {
                    Image(systemName: "plus")
                }
                .accessibilityLabel("Add Apple Account")
            }
        }
        .refreshable {
            await reloadMetadata()
        }
        .confirmationDialog("Remove Apple Account?", item: $accountToRemove, titleVisibility: .visible) { account in
            Button("Remove \(account.appleID)", role: .destructive) {
                signerManager.removeAccount(id: account.id)
            }
        } message: { account in
            Text("Local authentication tokens and cached credentials for \(account.appleID) will be deleted from this device.")
        }
    }

    private func reloadMetadata() async {
        localError = nil
        do {
            try await signerManager.reloadPortalMetadata()
        } catch {
            localError = error.localizedDescription
        }
    }
}

private struct AccountRow: View {
    let account: LCSignerAccountRecord
    let isActive: Bool
    let onSelect: () -> Void
    let onSelectTeam: (String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button(action: onSelect) {
                HStack(alignment: .center, spacing: 12) {
                    Image(systemName: isActive ? "checkmark.circle.fill" : "circle")
                        .font(.title3)
                        .foregroundStyle(isActive ? Color.accentColor : Color.secondary)
                        .accessibilityHidden(true)

                    VStack(alignment: .leading, spacing: 3) {
                        Text(account.appleID)
                            .font(.headline)
                            .foregroundStyle(.primary)
                            .lineLimit(1)

                        if !account.displayName.isEmpty, account.displayName != account.appleID {
                            Text(account.displayName)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }

                        HStack(spacing: 6) {
                            LCStatusPill(
                                text: account.isPaidTeam ? "Paid (1 yr)" : "Free (7 days)",
                                tint: account.isPaidTeam ? .blue : .orange
                            )
                            if let expiry = account.activeCertificateExpiry {
                                Text("Cert exp \(expiry.formatted(date: .abbreviated, time: .omitted))")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }

                    Spacer(minLength: 4)
                }
                .contentShape(Rectangle())
            }
            .foregroundStyle(.primary)
            .accessibilityAddTraits(isActive ? .isSelected : [])

            if account.teams.count > 1 {
                Picker("Developer Team", selection: teamSelectionBinding) {
                    ForEach(account.teams) { team in
                        Text("\(team.name) — \(team.kind.displayName)")
                            .tag(team.teamID)
                    }
                }
                .pickerStyle(.menu)
                .font(.subheadline)
            } else if let team = account.selectedTeam {
                HStack {
                    Text("Team")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text("\(team.name) (\(team.teamID))")
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        }
        .padding(.vertical, 4)
    }

    private var teamSelectionBinding: Binding<String> {
        Binding(
            get: { account.selectedTeamID },
            set: { onSelectTeam($0) }
        )
    }
}
