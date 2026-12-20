//
//  LCAgentExtendedDevTools+DebugRuntime.swift
//  LiveContainerSwiftUI
//
//  Debug Studio loaded dylibs, ObjC runtime inspection, method tracing,
//  memory peek, and runtime diagnostics handlers for `debug_inspect`.
//

import Foundation

extension LCAgentExtendedDevTools {
    @MainActor
    static func debugDylibs(
        manager: LCDebugStudioManager,
        args: [String: LCJSONValue]
    ) async -> LCAgentToolExecutionOutcome {
        guard await ensureDebugConnected(manager) else { return notConnectedOutcome }

        let filter = trimmedArg(args, "filter")
        let includeSystem = args["include_system"]?.boolValue ?? !filter.isEmpty
        let limit = min(max(1, args["limit"]?.intValue ?? 100), 500)

        if let richAll = try? await manager.fetchDylibsRich() {
            let filtered = richAll.filter { img in
                if !includeSystem && img.isSystem { return false }
                guard !filter.isEmpty else { return true }
                return img.name.localizedCaseInsensitiveContains(filter)
                    || img.path.localizedCaseInsensitiveContains(filter)
                    || (img.uuid?.localizedCaseInsensitiveContains(filter) ?? false)
            }
            let slice = Array(filtered.prefix(limit))
            let systemCount = richAll.reduce(into: 0) { if $1.isSystem { $0 += 1 } }
            var lines: [String] = [
                "Loaded Dylibs/Images (showing \(slice.count) of \(filtered.count) matched; total=\(richAll.count), app=\(richAll.count - systemCount), system=\(systemCount), include_system=\(includeSystem)):"
            ]
            if slice.isEmpty {
                lines.append("(none matched)")
            } else {
                for img in slice {
                    let slidePart = (img.slide?.isEmpty == false) ? " slide=\(img.slide!)" : ""
                    let uuidPart = (img.uuid?.isEmpty == false) ? " uuid=\(img.uuid!)" : ""
                    lines.append("- [\(img.index)] \(img.name) @ \(img.base)\(slidePart)\(uuidPart) | \(img.path) [\(img.isSystem ? "system" : "app")]")
                }
                if filtered.count > slice.count {
                    lines.append("… (\(filtered.count - slice.count) more omitted)")
                }
            }
            return scrubbedCappedOutcome(lines.joined(separator: "\n"))
        }

        await manager.loadDylibs()
        let all = manager.inspectorStore.dylibs
        let filtered = all.filter { img in
            if !includeSystem && img.isSystem { return false }
            guard !filter.isEmpty else { return true }
            return img.name.localizedCaseInsensitiveContains(filter)
                || img.path.localizedCaseInsensitiveContains(filter)
        }

        let slice = Array(filtered.prefix(limit))
        let systemCount = all.reduce(into: 0) { if $1.isSystem { $0 += 1 } }
        var lines: [String] = [
            "Loaded Dylibs/Images (showing \(slice.count) of \(filtered.count) matched; total=\(all.count), app=\(all.count - systemCount), system=\(systemCount), include_system=\(includeSystem)):"
        ]
        if slice.isEmpty {
            lines.append("(none matched)")
        } else {
            for img in slice {
                lines.append("- [\(img.index)] \(img.name) @ \(img.base) | \(img.path) [\(img.isSystem ? "system" : "app")]")
            }
            if filtered.count > slice.count {
                lines.append("… (\(filtered.count - slice.count) more omitted)")
            }
        }
        return scrubbedCappedOutcome(lines.joined(separator: "\n"))
    }

    @MainActor
    static func debugObjCSearch(
        manager: LCDebugStudioManager,
        args: [String: LCJSONValue]
    ) async -> LCAgentToolExecutionOutcome {
        guard await ensureDebugConnected(manager) else { return notConnectedOutcome }
        let query = trimmedArg(args, "query")
        let imageFilter = trimmedArg(args, "image")
        let limit = min(max(1, args["limit"]?.intValue ?? 100), 500)

        let matches = await manager.searchObjCClasses(
            query: query,
            image: imageFilter.isEmpty ? nil : imageFilter,
            limit: limit
        )
        let slice = Array(matches.prefix(limit))

        let imageNote = imageFilter.isEmpty ? "" : ", image='\(imageFilter)'"
        var lines: [String] = ["ObjC classes matching '\(query)'\(imageNote) (showing \(slice.count) of \(matches.count)):"]
        if slice.isEmpty {
            lines.append("(none)")
        } else {
            lines.append(contentsOf: slice.map { "- \($0)" })
            if matches.count > slice.count {
                lines.append("… (\(matches.count - slice.count) more omitted)")
            }
        }
        return scrubbedCappedOutcome(lines.joined(separator: "\n"))
    }

    @MainActor
    static func debugObjCInspect(
        manager: LCDebugStudioManager,
        args: [String: LCJSONValue]
    ) async -> LCAgentToolExecutionOutcome {
        guard await ensureDebugConnected(manager) else { return notConnectedOutcome }
        let className = trimmedArg(args, "class_name")
        guard !className.isEmpty else {
            return errorOutcome("Missing required parameter 'class_name' for objc_inspect.")
        }

        if let rich = try? await manager.fetchObjCClassDetailRich(className) {
            if let err = rich.error, !err.isEmpty {
                return errorOutcome("ObjC class '\(className)': \(err)")
            }
            let resolvedName = (rich.className?.isEmpty == false) ? rich.className! : className
            let superName = (rich.superclassName?.isEmpty == false) ? rich.superclassName! : "(none)"
            var lines: [String] = [
                "ObjC Class: \(resolvedName)",
                "- superclass: \(superName)"
            ]
            if let img = rich.image, !img.isEmpty {
                lines.append("- image: \(img)")
            }
            if let sz = rich.instanceSize {
                lines.append("- instance_size: \(sz) bytes")
            }
            if let protos = rich.protocols, !protos.isEmpty {
                lines.append("- protocols (\(protos.count)): \(protos.joined(separator: ", "))")
            }

            if let propDetails = rich.propertyDetails, !propDetails.isEmpty {
                lines.append("- properties (\(propDetails.count)):")
                for p in propDetails.prefix(150) {
                    let attrs = (p.attributes?.isEmpty == false) ? " [\(p.attributes!)]" : ""
                    lines.append("  - \(p.name)\(attrs)")
                }
            } else if let props = rich.properties {
                lines.append("- properties (\(props.count)):")
                lines.append(contentsOf: props.prefix(150).map { "  - \($0)" })
            }

            if let ivarDetails = rich.ivarDetails, !ivarDetails.isEmpty {
                lines.append("- ivars (\(ivarDetails.count)):")
                for iv in ivarDetails.prefix(150) {
                    let enc = (iv.typeEncoding?.isEmpty == false) ? " (\(iv.typeEncoding!))" : ""
                    let off = (iv.offsetHex?.isEmpty == false) ? " @ \(iv.offsetHex!)" : ""
                    lines.append("  - \(iv.name)\(enc)\(off)")
                }
            } else if let ivars = rich.ivars {
                lines.append("- ivars (\(ivars.count)):")
                lines.append(contentsOf: ivars.prefix(150).map { "  - \($0)" })
            }

            let cMethods = rich.classMethods ?? []
            if !cMethods.isEmpty {
                lines.append("- class methods + (\(cMethods.count)):")
                for m in cMethods.prefix(150) {
                    lines.append("  - \(formatMethodDetailLine(m, defaultPrefix: "+"))")
                }
            }

            let iMethods = rich.instanceMethods ?? []
            if !iMethods.isEmpty {
                lines.append("- instance methods - (\(iMethods.count)):")
                for m in iMethods.prefix(200) {
                    lines.append("  - \(formatMethodDetailLine(m, defaultPrefix: "-"))")
                }
            } else if cMethods.isEmpty, let methods = rich.methods {
                lines.append("- methods (\(methods.count)):")
                lines.append(contentsOf: methods.prefix(250).map { "  - \($0)" })
            }

            return scrubbedCappedOutcome(lines.joined(separator: "\n"))
        }

        guard let detail = await manager.inspectObjCClass(className),
              !(detail.className.isEmpty && detail.methods.isEmpty && detail.properties.isEmpty && detail.ivars.isEmpty) else {
            return errorOutcome("ObjC class '\(className)' was not found or could not be inspected.")
        }

        var lines: [String] = [
            "ObjC Class: \(detail.className.isEmpty ? className : detail.className)",
            "- superclass: \(detail.superclassName.isEmpty ? "(none)" : detail.superclassName)"
        ]
        if !detail.image.isEmpty {
            lines.append("- image: \(detail.image)")
        }
        lines.append("- properties (\(detail.properties.count)):")
        lines.append(contentsOf: detail.properties.prefix(200).map { "  - \($0)" })
        lines.append("- ivars (\(detail.ivars.count)):")
        lines.append(contentsOf: detail.ivars.prefix(200).map { "  - \($0)" })
        lines.append("- methods (\(detail.methods.count)):")
        lines.append(contentsOf: detail.methods.prefix(300).map { "  - \($0)" })
        if detail.methods.count > 300 {
            lines.append("  … (\(detail.methods.count - 300) more methods omitted)")
        }
        return scrubbedCappedOutcome(lines.joined(separator: "\n"))
    }

    private static func formatMethodDetailLine(_ m: LCDebugMethodDetail, defaultPrefix: String) -> String {
        let sig = (m.signature?.isEmpty == false) ? m.signature! : "\(defaultPrefix)\(m.selector)"
        var parts: [String] = [sig]
        if let enc = m.typeEncoding, !enc.isEmpty {
            parts.append("enc=\(enc)")
        }
        if let imp = m.imp, !imp.isEmpty {
            parts.append("imp=\(imp)")
        }
        if let img = m.image, !img.isEmpty {
            let shortImg = URL(fileURLWithPath: img).lastPathComponent
            let offPart = (m.offset?.isEmpty == false) ? "+\(m.offset!)" : ""
            parts.append("\(shortImg)\(offPart)")
        }
        return parts.joined(separator: " | ")
    }

    @MainActor
    static func debugTraceStart(
        manager: LCDebugStudioManager,
        args: [String: LCJSONValue]
    ) async -> LCAgentToolExecutionOutcome {
        guard await ensureDebugConnected(manager) else { return notConnectedOutcome }
        let className = trimmedArg(args, "class_name")
        let selector = trimmedArg(args, "selector")
        guard !className.isEmpty, !selector.isEmpty else {
            return errorOutcome("Missing required parameters 'class_name' and 'selector' for trace_start.")
        }

        do {
            let res = try await manager.startMethodTrace(className: className, selectorName: selector)
            if !res.ok {
                return errorOutcome("Failed to start method trace on \(className).\(selector): \(res.error ?? "unknown error")")
            }
            var lines: [String] = []
            if let hook = res.trace {
                lines.append("Started JIT-less read-only method trace: \(hook.signature)")
                lines.append("- type_encoding: \(hook.typeEncoding)")
                lines.append("- hit_count: \(hook.hitCount)")
            } else {
                lines.append("Started JIT-less read-only method trace on \(className) \(selector).")
            }
            let activeCount = res.activeTraces?.count ?? 0
            lines.append("- active_traces (\(activeCount)/16): \((res.activeTraces ?? []).map(\.signature).joined(separator: ", "))")
            return scrubbedCappedOutcome(lines.joined(separator: "\n"))
        } catch {
            return errorOutcome("Failed to start method trace: \(error.localizedDescription)")
        }
    }

    @MainActor
    static func debugTraceStop(
        manager: LCDebugStudioManager,
        args: [String: LCJSONValue]
    ) async -> LCAgentToolExecutionOutcome {
        guard await ensureDebugConnected(manager) else { return notConnectedOutcome }
        let className = trimmedArg(args, "class_name")
        let selector = trimmedArg(args, "selector")
        if (!className.isEmpty && selector.isEmpty) || (className.isEmpty && !selector.isEmpty) {
            return errorOutcome("Provide both 'class_name' and 'selector' to stop one trace, or omit both to stop all active traces.")
        }

        do {
            let res = try await manager.stopMethodTrace(
                className: className.isEmpty ? nil : className,
                selectorName: selector.isEmpty ? nil : selector
            )
            let stopped = res.stopped ?? 0
            let remaining = res.activeTraces ?? []
            let scope = className.isEmpty ? "all traces" : "\(className) \(selector)"
            let lines: [String] = [
                "Stopped \(stopped) method trace hook(s) for \(scope).",
                "- remaining_active_traces (\(remaining.count)): \(remaining.isEmpty ? "(none)" : remaining.map(\.signature).joined(separator: ", "))"
            ]
            return scrubbedCappedOutcome(lines.joined(separator: "\n"))
        } catch {
            return errorOutcome("Failed to stop method trace: \(error.localizedDescription)")
        }
    }

    @MainActor
    static func debugTraceRead(
        manager: LCDebugStudioManager,
        args: [String: LCJSONValue]
    ) async -> LCAgentToolExecutionOutcome {
        guard await ensureDebugConnected(manager) else { return notConnectedOutcome }
        let query = trimmedArg(args, "query")
        let limit = min(max(1, args["limit"]?.intValue ?? 50), 250)

        do {
            let snap = try await manager.fetchTraceSnapshot()
            let active = snap.activeTraces ?? []
            let allEvents = snap.events ?? []
            let filtered = allEvents.filter { ev in
                guard !query.isEmpty else { return true }
                return ev.signature.localizedCaseInsensitiveContains(query)
                    || ev.className.localizedCaseInsensitiveContains(query)
                    || ev.selector.localizedCaseInsensitiveContains(query)
                    || ev.returnValue.localizedCaseInsensitiveContains(query)
                    || ev.args.contains(where: { $0.localizedCaseInsensitiveContains(query) })
            }
            let recent = Array(filtered.suffix(limit).reversed())

            var lines: [String] = [
                "ObjC Method Tracer Snapshot (active_hooks=\(active.count), total_events=\(allEvents.count), showing=\(recent.count)):"
            ]
            if active.isEmpty {
                lines.append("Active Hooks: (none)")
            } else {
                lines.append("Active Hooks:")
                for hook in active {
                    lines.append("- \(hook.signature) | hits=\(hook.hitCount) | enc=\(hook.typeEncoding)")
                }
            }
            lines.append("")
            if recent.isEmpty {
                lines.append("Trace Events: (none matched)")
            } else {
                lines.append("Recent Trace Events (newest first):")
                for ev in recent {
                    let ts = LCDebugFormatting.formatTimestamp(ev.timestamp)
                    let tsPrefix = ts.isEmpty ? "" : "[\(ts)] "
                    let argsText = ev.args.isEmpty ? "" : " args=[\(ev.args.joined(separator: ", "))]"
                    let durText = String(format: "%.3fms", ev.durationMs)
                    lines.append("- \(tsPrefix)[\(ev.thread)] \(ev.signature)\(argsText) -> \(ev.returnValue) (\(durText))")
                    if !ev.backtrace.isEmpty {
                        for frame in ev.backtrace.prefix(3) {
                            lines.append("    \(frame)")
                        }
                    }
                }
            }
            return scrubbedCappedOutcome(lines.joined(separator: "\n"))
        } catch {
            return errorOutcome("Failed to read trace events: \(error.localizedDescription)")
        }
    }

    @MainActor
    static func debugMemPeek(
        manager: LCDebugStudioManager,
        args: [String: LCJSONValue]
    ) async -> LCAgentToolExecutionOutcome {
        guard await ensureDebugConnected(manager) else { return notConnectedOutcome }
        let addrArg = trimmedArg(args, "address")
        let imageArg = trimmedArg(args, "image")
        let offsetArg = trimmedArg(args, "unslid_offset")
        let length = min(max(1, args["length"]?.intValue ?? 64), 4096)

        guard !addrArg.isEmpty || !imageArg.isEmpty else {
            return errorOutcome("Provide either 'address' (hex/decimal) or 'image' (with optional 'unslid_offset') for mempeek.")
        }

        do {
            let res = try await manager.peekMemory(
                address: addrArg.isEmpty ? nil : addrArg,
                image: imageArg.isEmpty ? nil : imageArg,
                unslidOffset: offsetArg.isEmpty ? nil : offsetArg,
                length: length
            )
            guard res.ok else {
                return errorOutcome("Memory peek failed: \(res.error ?? "unreadable address")")
            }
            var lines: [String] = [
                "Read-Only Memory Peek:",
                "- address: \(res.address ?? "?") | bytes_read: \(res.bytesRead ?? 0)/\(res.length ?? length)"
            ]
            if let slide = res.slide, !slide.isEmpty {
                lines.append("- aslr_slide: \(slide)")
            }
            if let img = res.image, !img.isEmpty {
                let offPart = (res.imageOffset?.isEmpty == false) ? " +\(res.imageOffset!)" : ""
                let basePart = (res.imageBase?.isEmpty == false) ? " (base=\(res.imageBase!))" : ""
                lines.append("- image: \(img)\(offPart)\(basePart)")
            }
            if let sym = res.symbol, !sym.isEmpty {
                let offPart = (res.symbolOffset?.isEmpty == false) ? " +\(res.symbolOffset!)" : ""
                lines.append("- symbol: \(sym)\(offPart)")
            }
            if let dump = res.hexdump, !dump.isEmpty {
                lines.append("")
                lines.append(dump)
            } else if let hex = res.hex, !hex.isEmpty {
                lines.append("- hex: \(hex)")
                if let ascii = res.ascii, !ascii.isEmpty {
                    lines.append("- ascii: \(ascii)")
                }
            }
            return scrubbedCappedOutcome(lines.joined(separator: "\n"))
        } catch {
            return errorOutcome("Memory peek failed: \(error.localizedDescription)")
        }
    }

    @MainActor
    static func debugRuntimeDiagnostics(
        manager: LCDebugStudioManager,
        args: [String: LCJSONValue]
    ) async -> LCAgentToolExecutionOutcome {
        guard await ensureDebugConnected(manager) else { return notConnectedOutcome }
        let redact = args["redact"]?.boolValue ?? true
        let section = trimmedArg(args, "section").lowercased()
        let allowedSections: Set<String> = ["", "all", "keychain", "cookies", "cache", "pasteboard", "bundle", "process"]
        guard allowedSections.contains(section) else {
            return errorOutcome("Invalid section '\(section)' for runtime_diag. Allowed: all, keychain, cookies, cache, pasteboard, bundle, process.")
        }
        let limit = min(max(1, args["limit"]?.intValue ?? 80), 200)

        do {
            let diag = try await manager.fetchRuntimeDiagnostics(redact: redact)
            let showAll = section.isEmpty || section == "all"
            var lines: [String] = [
                "Runtime Diagnostics (redacted=\(diag.redacted ?? redact), home=\(diag.sandboxHome ?? ""), userDefaultsKeys=\(diag.userDefaultsCount ?? 0)):"
            ]

            if showAll || section == "process", let p = diag.processInfo {
                lines.append("")
                lines.append("Process Info:")
                lines.append("- name: \(p.processName ?? "?") | pid: \(p.processIdentifier.map(String.init) ?? "?")")
                lines.append("- os: \(p.operatingSystemVersionString ?? "?")")
                lines.append("- thermal: \(p.thermalState ?? "?") | low_power: \(p.lowPowerModeEnabled.map(String.init) ?? "?")")
                if let memMB = p.physicalMemoryMB {
                    lines.append("- physical_memory: \(String(format: "%.1f MB", memMB)) | active_cpus: \(p.activeProcessorCount ?? 0)/\(p.processorCount ?? 0)")
                }
            }

            if showAll || section == "bundle", let b = diag.bundleInfo {
                lines.append("")
                lines.append("Bundle Info:")
                lines.append("- bundle_id: \(b.bundleIdentifier ?? "") | name: \(b.displayName?.isEmpty == false ? b.displayName! : (b.bundleName ?? ""))")
                lines.append("- version: \(b.shortVersion ?? "") (\(b.bundleVersion ?? "")) | min_os: \(b.minimumOSVersion ?? "") | sdk: \(b.sdkName ?? "")")
                if let schemes = b.urlSchemes, !schemes.isEmpty {
                    lines.append("- url_schemes: \(schemes.joined(separator: ", "))")
                }
                if let total = b.totalKeyCount {
                    lines.append("- info_plist_keys (\(total)): \((b.keys ?? []).prefix(40).joined(separator: ", "))")
                }
            }

            if showAll || section == "keychain" {
                let items = diag.keychainItems ?? []
                let countsDesc = (diag.keychainCountsByClass ?? [:]).keys.sorted().map { k in
                    "\(k)=\(diag.keychainCountsByClass?[k] ?? 0)"
                }.joined(separator: ", ")
                lines.append("")
                lines.append("Keychain (all 5 classes; \(countsDesc.isEmpty ? "empty" : countsDesc); showing \(min(items.count, limit)) of \(items.count)):")
                if items.isEmpty {
                    lines.append("  (none)")
                } else {
                    for item in items.prefix(limit) {
                        var parts: [String] = ["[\(item.secClass ?? "item")]"]
                        if let svc = item.service, !svc.isEmpty { parts.append("service=\(svc)") }
                        if let acct = item.account, !acct.isEmpty { parts.append("account=\(acct)") }
                        if let lbl = item.label, !lbl.isEmpty { parts.append("label=\(lbl)") }
                        if let acc = item.accessible, !acc.isEmpty { parts.append("accessible=\(acc)") }
                        if let sync = item.synchronizable, sync { parts.append("sync=true") }
                        if let created = item.creationDate, !created.isEmpty { parts.append("created=\(created)") }
                        if let val = item.value, !val.isEmpty {
                            parts.append("value=\(redact ? "[REDACTED]" : val)")
                        }
                        lines.append("  - \(parts.joined(separator: " | "))")
                    }
                }
            }

            if showAll || section == "cookies" {
                let cookies = diag.cookies ?? []
                lines.append("")
                lines.append("HTTP Cookies (showing \(min(cookies.count, limit)) of \(cookies.count)):")
                if cookies.isEmpty {
                    lines.append("  (none)")
                } else {
                    for c in cookies.prefix(limit) {
                        let flags = "\(c.isSecure ? "Secure" : "Plain")/\(c.isHTTPOnly ? "HttpOnly" : "JS")"
                        let exp = (c.expiresDate?.isEmpty == false) ? " exp=\(c.expiresDate!)" : " session"
                        let valPart = redact ? "" : " val=\(c.value ?? "")"
                        lines.append("  - \(c.domain)\(c.path) \(c.name) [\(flags)]\(exp)\(valPart)")
                    }
                }
            }

            if showAll || section == "cache", let cache = diag.urlCache {
                lines.append("")
                lines.append("URLCache:")
                lines.append("- memory: \(formatBytes(cache.memoryUsage)) / \(formatBytes(cache.memoryCapacity))")
                lines.append("- disk: \(formatBytes(cache.diskUsage)) / \(formatBytes(cache.diskCapacity))")
            }

            if showAll || section == "pasteboard", let pb = diag.pasteboard {
                lines.append("")
                lines.append("Pasteboard Metadata (read-only metadata; content not accessed):")
                lines.append("- items: \(pb.numberOfItems) | hasStrings=\(pb.hasStrings) | hasURLs=\(pb.hasURLs) | hasImages=\(pb.hasImages)")
            }

            return scrubbedCappedOutcome(lines.joined(separator: "\n"))
        } catch {
            return errorOutcome("Failed to load runtime diagnostics: \(error.localizedDescription)")
        }
    }
}
