//
//  LCAgentExtendedDevTools+DumpsManage.swift
//  LiveContainerSwiftUI
//
//  Binary dump header listing, cache pruning, retention, ZIP export,
//  and cancellation handlers for `dumps_manage`.
//

import Foundation

extension LCAgentExtendedDevTools {
    // MARK: - 2. dumps_manage

    @MainActor
    static func executeDumpsManage(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
        let action = trimmedArg(args, "action").lowercased()
        guard !action.isEmpty else {
            return errorOutcome("Missing required parameter 'action'.")
        }

        switch action {
        case "list_headers":
            return await dumpsListHeaders(args: args)
        case "prune_caches":
            return await dumpsPruneCaches(args: args)
        case "keep_latest":
            return await dumpsKeepLatest(args: args)
        case "delete_older_than":
            return await dumpsDeleteOlderThan(args: args)
        case "export_zip":
            return await dumpsExportZip(args: args)
        case "cancel":
            return dumpsCancel()
        default:
            return errorOutcome("Unknown dumps_manage action '\(action)'.")
        }
    }

    @MainActor
    private static func dumpsListHeaders(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
        let dumpId = trimmedArg(args, "dump_id")
        guard isSafeSingleComponent(dumpId) else {
            return errorOutcome("Missing or invalid required parameter 'dump_id'.")
        }

        let requestedSlug = trimmedArg(args, "target_slug")
        if !requestedSlug.isEmpty && !isSafeSingleComponent(requestedSlug) {
            return errorOutcome("Invalid 'target_slug' value '\(requestedSlug)'.")
        }

        let filter = trimmedArg(args, "filter")
        let limit = min(max(1, args["limit"]?.intValue ?? 100), 500)
        let offset = max(0, args["offset"]?.intValue ?? 0)

        let store = LCDumpStore.shared
        do {
            let manifest = try await store.loadManifest(dumpId: dumpId)
            let resolvedSlug: String
            if !requestedSlug.isEmpty {
                resolvedSlug = requestedSlug
            } else if let first = manifest.targets.first?.slug {
                resolvedSlug = first
            } else {
                return LCAgentToolExecutionOutcome(content: "Dump '\(dumpId)' contains no targets.")
            }

            let allHeaders = try await store.listHeaders(dumpId: dumpId, targetSlug: resolvedSlug)
            let filtered: [LCDumpHeaderListItem]
            if filter.isEmpty {
                filtered = allHeaders
            } else {
                filtered = allHeaders.filter { item in
                    item.name.localizedCaseInsensitiveContains(filter)
                        || item.kind.localizedCaseInsensitiveContains(filter)
                        || item.subtitle.localizedCaseInsensitiveContains(filter)
                        || item.relativePath.localizedCaseInsensitiveContains(filter)
                }
            }

            if filtered.isEmpty {
                let targetNote = manifest.targets.count > 1
                    ? " (targets: \(manifest.targets.map(\.slug).joined(separator: ", ")))"
                    : ""
                return LCAgentToolExecutionOutcome(
                    content: "No matching headers in dump '\(dumpId)' target '\(resolvedSlug)' (total=\(allHeaders.count))\(targetNote)."
                )
            }

            let page = offset < filtered.count ? Array(filtered[offset..<min(filtered.count, offset + limit)]) : []
            var lines: [String] = [
                "Headers for dump '\(dumpId)' target '\(resolvedSlug)' (showing \(page.count) of \(filtered.count) matched, total=\(allHeaders.count), offset=\(offset)):"
            ]
            if manifest.targets.count > 1 {
                lines.append("Available target slugs: \(manifest.targets.map(\.slug).joined(separator: ", "))")
            }
            for item in page {
                let addr = item.vmAddress.map { " @ \($0)" } ?? ""
                let sub = item.subtitle.isEmpty ? "" : " | \(item.subtitle)"
                lines.append("- [\(item.kind)] \(item.name)\(addr)\(sub) | \(item.relativePath)")
            }
            if offset + page.count < filtered.count {
                lines.append("… (\(filtered.count - offset - page.count) more; pass offset=\(offset + page.count))")
            }
            return scrubbedCappedOutcome(lines.joined(separator: "\n"))
        } catch {
            return errorOutcome(LCAgentKeychain.scrubSecrets(from: error.localizedDescription))
        }
    }

    @MainActor
    private static func dumpsPruneCaches(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
        guard isConfirmed(args) else {
            return confirmRequiredOutcome("prune_caches")
        }
        let store = LCDumpStore.shared
        do {
            let freed = try await store.pruneCaches()
            return LCAgentToolExecutionOutcome(
                content: "Pruned binary dump caches and orphaned staging folders (freed \(formatBytes(freed)), dumps=\(store.entries.count))."
            )
        } catch {
            return errorOutcome(LCAgentKeychain.scrubSecrets(from: error.localizedDescription))
        }
    }

    @MainActor
    private static func dumpsKeepLatest(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
        guard isConfirmed(args) else {
            return confirmRequiredOutcome("keep_latest")
        }
        let count = args["count"]?.intValue ?? 1
        guard count >= 1 else {
            return errorOutcome("Parameter 'count' must be an integer >= 1.")
        }
        let bundleId = trimmedArg(args, "bundle_id")

        let store = LCDumpStore.shared
        do {
            if count == 1 && bundleId.isEmpty {
                let deleted = try await store.keepOnlyLatestPerBundle()
                return LCAgentToolExecutionOutcome(
                    content: "Kept latest dump per bundle. Deleted \(deleted) older dump(s); remaining=\(store.entries.count)."
                )
            }

            await store.reloadIndex()
            let matchingEntries: [LCDumpIndexEntry]
            if bundleId.isEmpty {
                matchingEntries = store.entries
            } else {
                matchingEntries = store.entries.filter {
                    $0.bundleIdentifier.caseInsensitiveCompare(bundleId) == .orderedSame
                }
            }

            var grouped: [String: [LCDumpIndexEntry]] = [:]
            for entry in matchingEntries {
                let key = entry.bundleIdentifier.isEmpty
                    ? entry.displayName.lowercased()
                    : entry.bundleIdentifier.lowercased()
                grouped[key, default: []].append(entry)
            }

            var toDelete: [LCDumpIndexEntry] = []
            for group in grouped.values {
                let sorted = group.sorted {
                    if $0.createdAt != $1.createdAt {
                        return $0.createdAt > $1.createdAt
                    }
                    return $0.dumpId > $1.dumpId
                }
                if sorted.count > count {
                    toDelete.append(contentsOf: sorted.dropFirst(count))
                }
            }

            var deleted = 0
            for stale in toDelete {
                try Task.checkCancellation()
                try await store.deleteDump(dumpId: stale.dumpId)
                deleted += 1
            }
            let scope = bundleId.isEmpty ? "per bundle" : "for '\(bundleId)'"
            return LCAgentToolExecutionOutcome(
                content: "Kept latest \(count) dump(s) \(scope). Deleted \(deleted) older dump(s); remaining=\(store.entries.count)."
            )
        } catch {
            return errorOutcome(LCAgentKeychain.scrubSecrets(from: error.localizedDescription))
        }
    }

    @MainActor
    private static func dumpsDeleteOlderThan(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
        guard isConfirmed(args) else {
            return confirmRequiredOutcome("delete_older_than")
        }
        guard let days = args["days"]?.intValue, days >= 1 else {
            return errorOutcome("Missing or invalid required parameter 'days' (must be integer >= 1).")
        }
        let bundleId = trimmedArg(args, "bundle_id")

        let store = LCDumpStore.shared
        do {
            if bundleId.isEmpty {
                let deleted = try await store.deleteDumpsOlderThan(days: days)
                return LCAgentToolExecutionOutcome(
                    content: "Deleted \(deleted) dump(s) older than \(days) day(s); remaining=\(store.entries.count)."
                )
            }

            await store.reloadIndex()
            let cutoff = Date().addingTimeInterval(-Double(days) * 86_400)
            let stale = store.entries.filter {
                $0.bundleIdentifier.caseInsensitiveCompare(bundleId) == .orderedSame && $0.createdAt < cutoff
            }
            var deleted = 0
            for entry in stale {
                try Task.checkCancellation()
                try await store.deleteDump(dumpId: entry.dumpId)
                deleted += 1
            }
            return LCAgentToolExecutionOutcome(
                content: "Deleted \(deleted) dump(s) for '\(bundleId)' older than \(days) day(s); remaining=\(store.entries.count)."
            )
        } catch {
            return errorOutcome(LCAgentKeychain.scrubSecrets(from: error.localizedDescription))
        }
    }

    @MainActor
    private static func dumpsExportZip(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
        let dumpId = trimmedArg(args, "dump_id")
        guard isSafeSingleComponent(dumpId) else {
            return errorOutcome("Missing or invalid required parameter 'dump_id'.")
        }
        let excludeCaches = args["exclude_caches"]?.boolValue ?? true

        do {
            let zipURL = try await LCDumpStore.shared.exportDumpZip(dumpId: dumpId, excludeCaches: excludeCaches)
            let size = formatBytes(fileByteSize(at: zipURL))
            return LCAgentToolExecutionOutcome(
                content: "Exported dump '\(dumpId)' ZIP:\n- path: \(zipURL.path)\n- size: \(size)\n- exclude_caches: \(excludeCaches)"
            )
        } catch {
            return errorOutcome(LCAgentKeychain.scrubSecrets(from: error.localizedDescription))
        }
    }

    @MainActor
    private static func dumpsCancel() -> LCAgentToolExecutionOutcome {
        let store = LCDumpStore.shared
        guard store.isDumping else {
            return LCAgentToolExecutionOutcome(content: "No binary dump is currently in progress.")
        }
        store.cancelActiveDump()
        return LCAgentToolExecutionOutcome(content: "Requested cancellation of the active binary dump.")
    }
}
