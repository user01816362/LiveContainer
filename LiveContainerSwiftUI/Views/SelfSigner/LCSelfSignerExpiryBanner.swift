//
//  LCSelfSignerExpiryBanner.swift
//  LiveContainerSwiftUI
//

import SwiftUI

/// Compact Liquid Glass expiry banner shown at the top of the app list only when
/// one or more sideloaded apps are within 48 hours of expiration.
struct LCSelfSignerExpiryBanner: View {
    private let signerManager = LCSelfSignerManager.shared
    @State private var isRefreshing = false

    var body: some View {
        let expiringApps = signerManager.expiringSoonApps
        if let soonestApp = expiringApps.min(by: { $0.expirationDate < $1.expirationDate }) {
            let accentColor: Color = soonestApp.isExpired ? .red : .orange
            HStack(spacing: 12) {
                Button {
                    signerManager.activeHubSection = .overview
                    signerManager.isHubPresented = true
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: soonestApp.isExpired ? "exclamationmark.triangle.fill" : "clock.badge.exclamationmark.fill")
                            .font(.title3)
                            .foregroundStyle(accentColor)
                            .frame(width: 28, height: 28)
                            .accessibilityHidden(true)

                        VStack(alignment: .leading, spacing: 2) {
                            Text(headline(for: soonestApp, totalCount: expiringApps.count))
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            Text(expirySubtitle(for: soonestApp))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }

                        Spacer(minLength: 4)
                    }
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityHint("Opens Account & Self-Signer Hub.")

                Button {
                    Task { await performQuickRefresh() }
                } label: {
                    if isRefreshing || signerManager.isBusy {
                        ProgressView()
                            .controlSize(.small)
                            .frame(minWidth: 72, minHeight: 28)
                    } else {
                        Text("Refresh Now")
                            .font(.subheadline.weight(.semibold))
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(accentColor)
                .controlSize(.small)
                .disabled(isRefreshing || signerManager.isBusy)
                .frame(minHeight: 44)
                .fixedSize()
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
            .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(accentColor.opacity(0.35), lineWidth: 0.75)
            }
            .padding(.horizontal)
            .padding(.top, 8)
        }
    }

    private func headline(for app: LCSideloadedAppRecord, totalCount: Int) -> String {
        if totalCount > 1 {
            return "\(app.displayName) & \(totalCount - 1) more"
        }
        return app.displayName
    }

    private func expirySubtitle(for app: LCSideloadedAppRecord) -> String {
        if app.isExpired {
            return "Expired — tap Refresh Now to re-sign"
        }
        let remaining = max(0, app.timeRemaining)
        let hours = Int(remaining / 3600)
        if hours >= 24 {
            let days = hours / 24
            let remHours = hours % 24
            return remHours > 0
                ? "Expires in \(days)d \(remHours)h"
                : "Expires in \(days)d"
        } else if hours >= 1 {
            return "Expires in \(hours)h"
        } else {
            let minutes = max(1, Int(remaining / 60))
            return "Expires in \(minutes)m"
        }
    }

    private func performQuickRefresh() async {
        guard !isRefreshing else { return }
        isRefreshing = true
        defer { isRefreshing = false }
        do {
            _ = try await signerManager.refreshAll()
        } catch {
            signerManager.activeHubSection = .overview
            signerManager.isHubPresented = true
        }
    }
}
