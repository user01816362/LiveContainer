//
//  LCSelfSignerExpiryBanner.swift
//  LiveContainerSwiftUI
//

import SwiftUI

/// Adaptive Liquid Glass signing status strip shown at the top of the app list
/// only when an Apple Account is configured in Self-Signer.
struct LCSelfSignerExpiryBanner: View {
    private let signerManager = LCSelfSignerManager.shared
    @State private var isRefreshing = false

    var body: some View {
        if signerManager.activeAccount != nil {
            let urgentApps = signerManager.sideloadedApps
                .filter { $0.isExpired || $0.isExpiringSoon }
                .sorted { $0.expirationDate < $1.expirationDate }

            if let soonestApp = urgentApps.first {
                urgentBanner(soonestApp: soonestApp, totalCount: urgentApps.count)
            } else {
                healthyStatusStrip
            }
        }
    }

    private func urgentBanner(soonestApp: LCSideloadedAppRecord, totalCount: Int) -> some View {
        let iconColor: Color = soonestApp.isExpired ? .red : .orange
        let ctaTint: Color = soonestApp.isExpired ? .red : .blue
        return HStack(spacing: 12) {
            Button {
                openSelfSignerHub()
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: soonestApp.isExpired ? "exclamationmark.triangle.fill" : "clock.badge.exclamationmark.fill")
                        .font(.title3)
                        .foregroundStyle(iconColor)
                        .frame(width: 28, height: 28)
                        .accessibilityHidden(true)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(headline(for: soonestApp, totalCount: totalCount))
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                            .fixedSize(horizontal: false, vertical: true)
                        Text(expirySubtitle(for: soonestApp))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    Spacer(minLength: 4)
                }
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
                        .tint(Color.white)
                        .frame(minWidth: 68)
                } else {
                    Text("Refresh Now")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Color.white)
                }
            }
            .buttonStyle(.glassProminent)
            .tint(ctaTint)
            .controlSize(.small)
            .disabled(isRefreshing || signerManager.isBusy)
            .fixedSize()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .padding(.horizontal)
        .padding(.top, 8)
    }

    private var healthyStatusStrip: some View {
        let isPaired = signerManager.pairingStatus.isPaired
        let iconName = isPaired ? "checkmark.shield.fill" : "exclamationmark.shield.fill"
        let iconColor: Color = isPaired ? .green : .orange

        return HStack(spacing: 8) {
            Button {
                openSelfSignerHub()
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: iconName)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(iconColor)
                        .accessibilityHidden(true)

                    Text(healthySummaryText(isPaired: isPaired))
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)

                    Spacer(minLength: 4)
                }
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
                } else {
                    Image(systemName: "arrow.clockwise")
                        .font(.footnote.weight(.semibold))
                }
            }
            .buttonStyle(.glass)
            .buttonBorderShape(.circle)
            .controlSize(.small)
            .disabled(isRefreshing || signerManager.isBusy)
            .accessibilityLabel("Refresh signed apps")
        }
        .padding(.leading, 14)
        .padding(.trailing, 6)
        .padding(.vertical, 6)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .padding(.horizontal)
        .padding(.top, 8)
    }

    private func openSelfSignerHub() {
        signerManager.activeHubSection = .overview
        signerManager.isHubPresented = true
    }

    private func healthySummaryText(isPaired: Bool) -> String {
        guard isPaired else {
            return "Setup Device Pairing"
        }
        let apps = signerManager.sideloadedApps
        guard !apps.isEmpty else {
            return "Self-Signer Ready"
        }
        let daysLeft = apps.map(\.daysRemaining).min() ?? 0
        if apps.count == 1 {
            return "Signed · \(daysLeft)d left"
        }
        return "\(apps.count) Signed Apps · \(daysLeft)d left"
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
