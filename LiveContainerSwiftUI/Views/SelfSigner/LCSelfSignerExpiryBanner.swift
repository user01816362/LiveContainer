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
        let accentColor: Color = soonestApp.isExpired ? .red : .orange
        return HStack(spacing: 12) {
            Button {
                openSelfSignerHub()
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: soonestApp.isExpired ? "exclamationmark.triangle.fill" : "clock.badge.exclamationmark.fill")
                        .font(.title3)
                        .foregroundStyle(accentColor)
                        .frame(width: 28, height: 28)
                        .accessibilityHidden(true)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(headline(for: soonestApp, totalCount: totalCount))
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
                        .lineLimit(1)

                    Spacer(minLength: 4)
                }
                .frame(minHeight: 36)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint("Opens Account & Self-Signer Hub.")

            Button {
                Task { await performQuickRefresh() }
            } label: {
                Group {
                    if isRefreshing || signerManager.isBusy {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Image(systemName: "arrow.clockwise")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(.primary)
                    }
                }
                .frame(width: 36, height: 36)
                .background(Color(uiColor: .quaternarySystemFill), in: Circle())
                .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .disabled(isRefreshing || signerManager.isBusy)
            .accessibilityLabel("Refresh signed apps")
        }
        .padding(.leading, 14)
        .padding(.trailing, 4)
        .padding(.vertical, 4)
        .frame(minHeight: 44)
        .glassEffect(.regular, in: Capsule())
        .overlay {
            Capsule()
                .strokeBorder(
                    isPaired ? Color(uiColor: .separator).opacity(0.28) : Color.orange.opacity(0.35),
                    lineWidth: 0.75
                )
        }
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
