//
//  LCSelfSignerProxyBypass.swift
//  LiveContainerSwiftUI
//
//  Bypass snippets so a full-tunnel proxy leaves the pairing subnet alone.
//  Each file only adds a direct rule for 10.7.0.0/24. It never replaces the
//  user's subscription, proxies, or existing rules.
//

import Foundation

enum LCSelfSignerProxyBypass {

    struct Snippet: Identifiable, Hashable {
        let id: String
        let appName: String
        let fileName: String
        let summary: String
        let text: String
    }

    /// The pairing subnet, not a single host, so a future address inside it is
    /// covered without a new snippet.
    static let pairingSubnet = "10.7.0.0/24"

    static let snippets: [Snippet] = [
        Snippet(
            id: "mihomo",
            appName: "Clash Mi / Mihomo",
            fileName: "LiveContainer-Pairing-Bypass.js",
            summary: "Add as a JavaScript overwrite. Clash Mi has no prepend-rules key, and appending a rule lands after MATCH where it never matches.",
            text: """
            // LiveContainer pairing bypass for Clash Mi and other Mihomo clients.
            // Add as a JavaScript overwrite. It inserts one rule ahead of the
            // subscription rules and leaves proxies, groups and every other
            // rule untouched.
            function main(config) {
              config.rules = ["IP-CIDR,\(pairingSubnet),DIRECT,no-resolve"].concat(config.rules || []);
              return config;
            }
            """
        ),
        Snippet(
            id: "stash",
            appName: "Stash",
            fileName: "LiveContainer-Pairing-Bypass.stoverride",
            summary: "Import as an override. Stash inserts rules ahead of the profile, so this wins over the subscription.",
            text: """
            # LiveContainer pairing bypass for Stash.
            name: LiveContainer Pairing Bypass
            desc: Send the LiveContainer pairing subnet direct.
            rules:
              - IP-CIDR,\(pairingSubnet),DIRECT,no-resolve
            """
        ),
        Snippet(
            id: "surge",
            appName: "Surge",
            fileName: "LiveContainer-Pairing-Bypass.sgmodule",
            summary: "Install as a module. The rule is added to the configuration and matched before later rules.",
            text: """
            #!name=LiveContainer Pairing Bypass
            #!desc=Send the LiveContainer pairing subnet direct without changing other rules.

            [Rule]
            IP-CIDR,\(pairingSubnet),DIRECT,no-resolve
            """
        ),
        Snippet(
            id: "loon",
            appName: "Loon",
            fileName: "LiveContainer-Pairing-Bypass.plugin",
            summary: "Install as a plugin. Place it above any rule that would otherwise capture the pairing subnet.",
            text: """
            #!name=LiveContainer Pairing Bypass
            #!desc=Send the LiveContainer pairing subnet direct without changing other rules.

            [Rule]
            IP-CIDR,\(pairingSubnet),DIRECT,no-resolve
            """
        ),
        Snippet(
            id: "karing",
            appName: "Karing",
            fileName: "LiveContainer-Pairing-Bypass.json",
            summary: "Import from Diversion rules. Karing reads a rules document, not a single rule, and matches groups from top to bottom.",
            text: """
            {
              "rules": [
                {
                  "outbound": "direct",
                  "name": "LiveContainer Pairing",
                  "switch": true,
                  "or": true,
                  "ip_cidr": ["\(pairingSubnet)"]
                }
              ]
            }
            """
        )
    ]

    static func write(_ snippet: Snippet) throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ProxyBypass", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent(snippet.fileName)
        try snippet.text.write(to: url, atomically: true, encoding: .utf8)
        return url
    }
}
