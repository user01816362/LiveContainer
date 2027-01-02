//
//  LCSelfSignerCellularGuideView.swift
//  LiveContainerSwiftUI
//
//  What to do when the device is on cellular only. iOS blocks the local
//  pairing tunnel without Wi-Fi, and this app cannot toggle radios or the
//  user's proxy itself.
//

import SwiftUI

struct LCSelfSignerCellularGuideView: View {
    var body: some View {
        List {
            Section {
                guideRow(
                    number: 1,
                    title: "Join a Wi-Fi network",
                    detail: "The pairing tunnel cannot come up on cellular alone. Control Center or Settings is the only way to join Wi-Fi."
                )
                guideRow(
                    number: 2,
                    title: "Pause a full-tunnel proxy",
                    detail: "If Clash, Stash, Surge, Loon or Karing carries all traffic, disconnect it or install the pairing bypass so 10.7.0.0/24 goes direct."
                )
                guideRow(
                    number: 3,
                    title: "Refresh from Shortcuts",
                    detail: "Add the built-in Refresh All Apps shortcut. It runs in the background and reports a failure instead of refreshing again on its own."
                )
            } header: {
                Text("On Cellular")
            } footer: {
                Text("LiveContainer cannot switch Airplane Mode, Wi-Fi or another app's VPN. Those steps stay in Shortcuts and Settings, where iOS allows them.")
            }

            Section {
                Text("A shortcut that should run before a refresh looks like this.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                shortcutStep("Set Wi-Fi", detail: "On. Skip this if you are already on Wi-Fi.")
                shortcutStep("Set VPN", detail: "Disconnect the proxy app's VPN, or leave it connected with the pairing bypass installed.")
                shortcutStep("Wait", detail: "2 seconds, so the route settles.")
                shortcutStep("Refresh All Apps", detail: "The LiveContainer shortcut. It refuses to run while a guest app is open.")
            } header: {
                Text("Shortcut Order")
            }

            Section {
                Text("Airplane Mode does not work with LiveContainer's built-in WireGuard loopback: WireGuard pauses while the iPhone is offline, so the tunnel stops. The Airplane Mode trick needs LocalDevVPN, which keeps running offline and is no longer on the App Store. Joining Wi-Fi is the working route on cellular.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } header: {
                Text("Why Not Airplane Mode")
            }
        }
        .navigationTitle("Cellular Refresh")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func guideRow(number: Int, title: String, detail: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Text("\(number)")
                .font(.caption.monospacedDigit().weight(.bold))
                .foregroundStyle(.blue)
                .frame(width: 24, height: 24)
                .background(Color.blue.opacity(0.14), in: Circle())
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.subheadline.weight(.semibold))
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
    }

    private func shortcutStep(_ title: String, detail: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.subheadline.monospaced())
            Text(detail).font(.caption).foregroundStyle(.secondary)
        }
    }
}
