//
//  LCLinuxProjectRunner.swift
//  LiveContainerSwiftUI
//
//  Runs Python (.venv + PEP 668 safe) and Web / Node.js / Static HTML Builder
//  projects inside LiveContainer's on-device Linux OS, handling container
//  selection, runtime auto-install, distro/libc-stamped dependency caching,
//  TCP port forwarding, live terminal session launch, and workspace routing.
//

import Foundation
import SwiptermKernel
import SwiptermKit

@MainActor
enum LCLinuxProjectRunner {

    static func runProject(
        project: LCStudioProjectInfo,
        projectDir: URL,
        settings: LCStudioBuildSettings,
        onProgress: ((Double, String) -> Void)?
    ) async -> LCStudioBuildResult {
        let startedAt = Date()
        var logLines: [String] = []
        var timings: [LCStudioPhaseTiming] = []

        func appendLog(_ text: String) {
            let trimmed = text.trimmingCharacters(in: .newlines)
            if !trimmed.isEmpty {
                logLines.append(trimmed)
            }
        }

        func makeFailure(
            backend: String = "Linux Runtime",
            distroLabel: String = "Linux OS",
            message: String,
            extraDiagnostics: [LCStudioDiagnostic] = []
        ) -> LCStudioBuildResult {
            appendLog("ERROR: \(message)")
            let rawLog = logLines.joined(separator: "\n")
            var diags = LCDiagnosticsParser.parse(rawLog, projectRootPath: projectDir.path)
            diags.append(contentsOf: extraDiagnostics)
            if !diags.contains(where: { $0.severity == .error }) {
                diags.insert(
                    LCStudioDiagnostic(
                        severity: .error,
                        message: message,
                        source: .build
                    ),
                    at: 0
                )
            }
            return LCStudioBuildResult(
                projectId: project.id,
                succeeded: false,
                durationSeconds: max(0, Date().timeIntervalSince(startedAt)),
                backendUsed: backend,
                sdkVersion: distroLabel,
                minimumIOSVersion: "",
                diagnostics: diags,
                rawLog: rawLog,
                phaseTimings: timings
            )
        }

        let manager = LCLinuxWorkspaceManager.shared
        manager.ensureLoaded()

        onProgress?(0.05, "Selecting Linux container…")
        guard let container = selectBestContainer(preferredId: settings.linuxContainerId, manager: manager) else {
            return makeFailure(
                message: "No Linux OS container is installed yet. Open CLI → Systems to install Debian (recommended for Python wheels & Next.js/Vite) or Alpine (lightweight scripts), then run again."
            )
        }

        let backendLabel = "Linux (\(container.name))"
        let distroLabel = container.distro.displayName
        appendLog("[Builder Linux Runner] Project: \(project.name) (\(settings.targetType.displayName))")
        appendLog("[Builder Linux Runner] Container: \(container.name) (\(distroLabel))")

        // 1. Boot selected container if stopped or switching containers
        let bootStart = Date()
        if !manager.isRunning || manager.activeContainerId != container.id {
            onProgress?(0.12, "Booting \(container.name)…")
            appendLog("Booting Linux container '\(container.name)'…")
            do {
                try await manager.startOS(containerId: container.id)
            } catch {
                return makeFailure(
                    backend: backendLabel,
                    distroLabel: distroLabel,
                    message: "Failed to boot \(container.name): \(error.localizedDescription)"
                )
            }
        }
        timings.append(LCStudioPhaseTiming(name: "Boot Container", durationSeconds: Date().timeIntervalSince(bootStart)))

        let guestProjectDir = "/mnt/projects/\(project.id)"
        let quotedGuestDir = shellSingleQuote(guestProjectDir)

        // Verify /mnt/projects mount exposes this project
        do {
            let checkDir = try await manager.exec(
                command: "[ -d \(quotedGuestDir) ] && echo OK || echo MISSING",
                workingDirectory: "/",
                timeoutSeconds: 15,
                containerId: container.id
            )
            if !checkDir.stdout.contains("OK") {
                return makeFailure(
                    backend: backendLabel,
                    distroLabel: distroLabel,
                    message: "Project directory \(guestProjectDir) is not mounted inside \(container.name). Enable the 'Builder Projects (/mnt/projects)' host mount in CLI → Systems."
                )
            }
        } catch {
            return makeFailure(
                backend: backendLabel,
                distroLabel: distroLabel,
                message: "Unable to inspect project mount \(guestProjectDir): \(error.localizedDescription)"
            )
        }

        // 2. Prepare runtime & dependencies based on target type
        let launchPlan: LaunchPlan
        switch settings.targetType {
        case .python:
            let prepResult = await preparePythonProject(
                project: project,
                projectDir: projectDir,
                guestProjectDir: guestProjectDir,
                container: container,
                settings: settings,
                manager: manager,
                onProgress: onProgress,
                appendLog: appendLog,
                timings: &timings
            )
            switch prepResult {
            case .success(let plan):
                launchPlan = plan
            case .failure(let err):
                return makeFailure(backend: backendLabel, distroLabel: distroLabel, message: err.message)
            }

        case .webApp:
            let prepResult = await prepareWebAppProject(
                project: project,
                projectDir: projectDir,
                guestProjectDir: guestProjectDir,
                container: container,
                settings: settings,
                manager: manager,
                onProgress: onProgress,
                appendLog: appendLog,
                timings: &timings
            )
            switch prepResult {
            case .success(let plan):
                launchPlan = plan
            case .failure(let err):
                return makeFailure(backend: backendLabel, distroLabel: distroLabel, message: err.message)
            }

        default:
            return makeFailure(
                backend: backendLabel,
                distroLabel: distroLabel,
                message: "Target type '\(settings.targetType.displayName)' does not use the Linux project runner."
            )
        }

        // 3. Configure TCP port forwarding for web servers
        if let port = launchPlan.port, (1...65535).contains(port) {
            onProgress?(0.80, "Forwarding TCP port \(port)…")
            do {
                try manager.setPortForwarding(port: UInt16(port), proto: .tcp, enabled: true)
                appendLog("Forwarded TCP port 127.0.0.1:\(port) -> guest:\(port)")
            } catch {
                appendLog("Warning: could not register port forwarding for \(port): \(error.localizedDescription)")
            }
        }

        // 4. Launch live streaming Linux Terminal session
        let launchStart = Date()
        let sessionTitle = "Dev · \(project.name)"
        let sessionTag = "dev:\(project.id)"
        let existingSessions = manager.sessions.filter { $0.tag == sessionTag }
        if !existingSessions.isEmpty {
            for oldSession in existingSessions {
                oldSession.sendInput(Data([0x03]))
            }
            try? await Task.sleep(for: .milliseconds(120))
            for oldSession in existingSessions {
                manager.closeSession(id: oldSession.id)
            }
            try? await Task.sleep(for: .milliseconds(150))
        }

        if !manager.isRunning || manager.activeContainerId != container.id {
            do {
                try await manager.startOS(containerId: container.id)
            } catch {
                return makeFailure(
                    backend: backendLabel,
                    distroLabel: distroLabel,
                    message: "Linux container '\(container.name)' stopped before launching dev session: \(error.localizedDescription)"
                )
            }
        }
        guard manager.activeContainerId == container.id else {
            return makeFailure(
                backend: backendLabel,
                distroLabel: distroLabel,
                message: "Active Linux container changed before launching dev session for '\(project.name)'."
            )
        }

        onProgress?(0.85, "Launching in Linux terminal…")
        appendLog("Launching session '\(sessionTitle)' in \(guestProjectDir)")
        appendLog("$ \(launchPlan.command)")

        do {
            _ = try await manager.createSession(
                title: sessionTitle,
                workingDirectory: guestProjectDir,
                initialCommand: launchPlan.command,
                tag: sessionTag
            )
        } catch {
            return makeFailure(
                backend: backendLabel,
                distroLabel: distroLabel,
                message: "Failed to start Linux terminal session: \(error.localizedDescription)"
            )
        }
        timings.append(LCStudioPhaseTiming(name: "Launch Session", durationSeconds: Date().timeIntervalSince(launchStart)))

        // 5. Wait for web server listener (if applicable) & route Linux workspace UI
        if let port = launchPlan.port, (1...65535).contains(port) {
            let waitStart = Date()
            onProgress?(0.92, "Waiting for server on port \(port)…")
            let ready = await waitForPortListening(port: port, containerId: container.id, manager: manager)
            timings.append(LCStudioPhaseTiming(name: "Wait For Server", durationSeconds: Date().timeIntervalSince(waitStart)))

            let previewURL = "http://127.0.0.1:\(port)"
            if ready {
                appendLog("Server is listening at \(previewURL)")
            } else {
                appendLog("Server startup is still warming up; opening \(previewURL) (check '\(sessionTitle)' terminal for live output).")
            }
            DataManager.shared.model.openLinuxWorkspace(tab: .browser, url: previewURL)
        } else {
            appendLog("Opened Linux Terminal for '\(sessionTitle)'.")
            DataManager.shared.model.openLinuxWorkspace(tab: .terminal)
        }

        onProgress?(1.0, "Running in \(container.name)")
        let rawLog = logLines.joined(separator: "\n")
        return LCStudioBuildResult(
            projectId: project.id,
            succeeded: true,
            durationSeconds: max(0, Date().timeIntervalSince(startedAt)),
            backendUsed: backendLabel,
            sdkVersion: distroLabel,
            minimumIOSVersion: "",
            diagnostics: [],
            rawLog: rawLog,
            phaseTimings: timings
        )
    }

    // MARK: - Internal Models

    private struct LaunchPlan {
        let command: String
        let port: Int?
    }

    private struct RunnerFailure: Error {
        let message: String
    }

    // MARK: - Container Selection

    private static func selectBestContainer(
        preferredId: String?,
        manager: LCLinuxWorkspaceManager
    ) -> LCLinuxContainerRecord? {
        let installed = manager.containers.filter { record in
            record.isInstalled || LinuxRootImage.isInstalled(at: manager.containerRootURL(for: record.id))
        }
        guard !installed.isEmpty else { return nil }

        if let preferred = preferredId?.trimmingCharacters(in: .whitespacesAndNewlines),
           !preferred.isEmpty,
           let match = installed.first(where: { $0.id == preferred }) {
            return match
        }
        if let debian = installed.first(where: { $0.distro == .debian }) {
            return debian
        }
        if let ubuntu = installed.first(where: { $0.distro == .ubuntu }) {
            return ubuntu
        }
        if let activeId = manager.activeContainerId,
           let active = installed.first(where: { $0.id == activeId }) {
            return active
        }
        if let selectedId = manager.selectedContainerId,
           let selected = installed.first(where: { $0.id == selectedId }) {
            return selected
        }
        return installed.first
    }

    // MARK: - Python Runtime & .venv

    private static func preparePythonProject(
        project: LCStudioProjectInfo,
        projectDir: URL,
        guestProjectDir: String,
        container: LCLinuxContainerRecord,
        settings: LCStudioBuildSettings,
        manager: LCLinuxWorkspaceManager,
        onProgress: ((Double, String) -> Void)?,
        appendLog: (String) -> Void,
        timings: inout [LCStudioPhaseTiming]
    ) async -> Result<LaunchPlan, RunnerFailure> {
        // Ensure python3 + venv + pip exist in container
        let toolStart = Date()
        onProgress?(0.22, "Checking Python 3 runtime…")
        let checkScript = """
        command -v python3 >/dev/null 2>&1 && python3 -m venv --help >/dev/null 2>&1 && (python3 -m pip --version >/dev/null 2>&1 || python3 -m ensurepip --version >/dev/null 2>&1) && echo READY || echo MISSING
        """
        do {
            let check = try await manager.exec(
                command: checkScript,
                workingDirectory: guestProjectDir,
                timeoutSeconds: 20,
                containerId: container.id
            )
            if !check.stdout.contains("READY") {
                onProgress?(0.28, "Installing Python 3 & venv in \(container.name)…")
                appendLog("Python 3 / venv / pip missing in \(container.name) — installing automatically…")
                let installCmd = pythonInstallCommand(for: container.distro)
                let installRes = try await manager.exec(
                    command: installCmd,
                    workingDirectory: "/",
                    timeoutSeconds: 300,
                    containerId: container.id
                )
                appendLog(installRes.stdout)
                appendLog(installRes.stderr)
                guard installRes.succeeded else {
                    return .failure(RunnerFailure(message: "Failed to install Python 3 / venv in \(container.name) (exit \(installRes.exitCode))."))
                }
            }
        } catch {
            return .failure(RunnerFailure(message: "Failed checking Python 3 runtime: \(error.localizedDescription)"))
        }
        timings.append(LCStudioPhaseTiming(name: "Python Runtime", durationSeconds: Date().timeIntervalSince(toolStart)))

        // Create / verify distro-stamped .venv (avoids PEP 668 externally-managed-environment)
        let venvStart = Date()
        onProgress?(0.45, "Preparing Python .venv…")
        let venvScript = """
        set -e
        distro_id=$(grep '^ID=' /etc/os-release 2>/dev/null | head -n1 | cut -d= -f2 | tr -d '"' || echo linux)
        py_ver=$(python3 -c 'import sys; print(f"{sys.version_info.major}.{sys.version_info.minor}")')
        arch=$(uname -m)
        stamp="${distro_id}:${py_ver}:${arch}"
        need_venv=0
        if [ ! -x .venv/bin/python ] || [ ! -f .venv/.lc_env_stamp ]; then
          need_venv=1
        else
          existing=$(cat .venv/.lc_env_stamp 2>/dev/null || true)
          if [ "$existing" != "$stamp" ]; then
            need_venv=1
          fi
        fi
        if [ "$need_venv" = "1" ]; then
          echo "Creating isolated .venv ($stamp)..."
          rm -rf .venv
          python3 -m venv .venv || python3 -m venv --copies .venv
          printf '%s' "$stamp" > .venv/.lc_env_stamp
        else
          echo "Reusing .venv ($stamp)"
        fi
        """
        do {
            let venvRes = try await manager.exec(
                command: venvScript,
                workingDirectory: guestProjectDir,
                timeoutSeconds: 180,
                containerId: container.id
            )
            appendLog(venvRes.stdout)
            appendLog(venvRes.stderr)
            guard venvRes.succeeded else {
                return .failure(RunnerFailure(message: "Failed to create Python .venv (exit \(venvRes.exitCode))."))
            }
        } catch {
            return .failure(RunnerFailure(message: "Failed to prepare Python .venv: \(error.localizedDescription)"))
        }
        timings.append(LCStudioPhaseTiming(name: "Python .venv", durationSeconds: Date().timeIntervalSince(venvStart)))

        // Sync requirements.txt only when hash changes
        let reqURL = projectDir.appendingPathComponent("requirements.txt")
        if hasActiveRequirements(at: reqURL) {
            let pipStart = Date()
            onProgress?(0.62, "Checking Python dependencies…")
            let pipScript = """
            set -e
            if command -v sha256sum >/dev/null 2>&1; then
              req_hash=$(sha256sum requirements.txt | awk '{print $1}')
            elif command -v md5sum >/dev/null 2>&1; then
              req_hash=$(md5sum requirements.txt | awk '{print $1}')
            else
              req_hash=$(cksum requirements.txt | awk '{print $1"-"$2}')
            fi
            old_hash=$(cat .venv/.lc_req_hash 2>/dev/null || true)
            if [ "$req_hash" != "$old_hash" ]; then
              echo "Installing requirements.txt into .venv..."
              .venv/bin/python -m pip install --disable-pip-version-check -r requirements.txt
              printf '%s' "$req_hash" > .venv/.lc_req_hash
            else
              echo "requirements.txt unchanged (cached)"
            fi
            """
            do {
                let pipRes = try await manager.exec(
                    command: pipScript,
                    workingDirectory: guestProjectDir,
                    timeoutSeconds: 300,
                    containerId: container.id
                )
                appendLog(pipRes.stdout)
                appendLog(pipRes.stderr)
                guard pipRes.succeeded else {
                    return .failure(RunnerFailure(message: "pip install failed (exit \(pipRes.exitCode)). Check build log for details."))
                }
            } catch {
                return .failure(RunnerFailure(message: "Failed installing requirements.txt: \(error.localizedDescription)"))
            }
            timings.append(LCStudioPhaseTiming(name: "pip install", durationSeconds: Date().timeIntervalSince(pipStart)))
        }

        // Determine launch command & port
        let plan = detectPythonLaunchPlan(projectDir: projectDir, settings: settings)
        return .success(plan)
    }

    private static func detectPythonLaunchPlan(
        projectDir: URL,
        settings: LCStudioBuildSettings
    ) -> LaunchPlan {
        let venvPrefix = "export PATH=\"$PWD/.venv/bin:$PATH\" && "
        let customCmd = settings.linuxEntryCommand?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !customCmd.isEmpty {
            let inferredPort: Int? = {
                if let explicit = settings.linuxDevPort, (1...65535).contains(explicit) {
                    return explicit
                }
                let lower = customCmd.lowercased()
                if lower.contains("uvicorn") || lower.contains("fastapi") { return 8000 }
                if lower.contains("flask") { return 5000 }
                if lower.contains("http.server") { return 8080 }
                return nil
            }()
            return LaunchPlan(command: "\(venvPrefix)\(customCmd)", port: inferredPort)
        }

        let fm = FileManager.default
        let reqText = (try? String(contentsOf: projectDir.appendingPathComponent("requirements.txt"), encoding: .utf8))?.lowercased() ?? ""
        let mainURL = projectDir.appendingPathComponent("main.py")
        let appURL = projectDir.appendingPathComponent("app.py")
        let mainText = (try? String(contentsOf: mainURL, encoding: .utf8)) ?? ""
        let appText = (try? String(contentsOf: appURL, encoding: .utf8)) ?? ""
        let combinedSource = (mainText + "\n" + appText).lowercased()

        let hasFastAPI = reqText.contains("fastapi")
            || reqText.contains("uvicorn")
            || combinedSource.contains("from fastapi")
            || combinedSource.contains("import fastapi")
            || combinedSource.contains("fastapi(")

        if hasFastAPI {
            let moduleTarget = fm.fileExists(atPath: mainURL.path) ? "main:app" : "app:app"
            let port = validPort(settings.linuxDevPort) ?? 8000
            let cmd = "\(venvPrefix).venv/bin/python -m uvicorn \(moduleTarget) --host 0.0.0.0 --port \(port) --reload"
            return LaunchPlan(command: cmd, port: port)
        }

        let hasFlask = reqText.contains("flask")
            || combinedSource.contains("from flask")
            || combinedSource.contains("import flask")
            || combinedSource.contains("flask(")

        if hasFlask {
            let entryFile = fm.fileExists(atPath: appURL.path) ? "app.py" : "main.py"
            let port = validPort(settings.linuxDevPort) ?? 5000
            let cmd = "\(venvPrefix)FLASK_APP=\(entryFile) .venv/bin/python -m flask run --host=0.0.0.0 --port=\(port)"
            return LaunchPlan(command: cmd, port: port)
        }

        // Standard CLI Python script
        let entryFile: String = {
            for candidate in ["main.py", "app.py", "run.py"] {
                if fm.fileExists(atPath: projectDir.appendingPathComponent(candidate).path) {
                    return candidate
                }
            }
            if let entries = try? fm.contentsOfDirectory(atPath: projectDir.path),
               let firstPy = entries.sorted().first(where: { $0.hasSuffix(".py") }) {
                return firstPy
            }
            return "main.py"
        }()

        let cmd = "\(venvPrefix).venv/bin/python \(shellSingleQuote(entryFile))"
        return LaunchPlan(command: cmd, port: validPort(settings.linuxDevPort))
    }

    // MARK: - Web / Node.js / Static Runtime

    private static func prepareWebAppProject(
        project: LCStudioProjectInfo,
        projectDir: URL,
        guestProjectDir: String,
        container: LCLinuxContainerRecord,
        settings: LCStudioBuildSettings,
        manager: LCLinuxWorkspaceManager,
        onProgress: ((Double, String) -> Void)?,
        appendLog: (String) -> Void,
        timings: inout [LCStudioPhaseTiming]
    ) async -> Result<LaunchPlan, RunnerFailure> {
        let packageJSONURL = projectDir.appendingPathComponent("package.json")
        let hasPackageJSON = FileManager.default.fileExists(atPath: packageJSONURL.path)

        // Static HTML WebApp — zero npm install!
        if !hasPackageJSON {
            let runtimeStart = Date()
            onProgress?(0.30, "Preparing static HTTP server…")
            let port = validPort(settings.linuxDevPort) ?? 8080
            let customCmd = settings.linuxEntryCommand?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

            if !customCmd.isEmpty {
                return .success(LaunchPlan(
                    command: "CHOKIDAR_USEPOLLING=1 WATCHPACK_POLLING=true PORT=\(port) \(customCmd)",
                    port: port
                ))
            }

            do {
                let check = try await manager.exec(
                    command: "command -v python3 >/dev/null 2>&1 && echo READY || echo MISSING",
                    workingDirectory: guestProjectDir,
                    timeoutSeconds: 15,
                    containerId: container.id
                )
                if !check.stdout.contains("READY") {
                    onProgress?(0.40, "Installing Python 3 for static server…")
                    appendLog("Installing python3 for zero-dependency static HTTP server…")
                    let installRes = try await manager.exec(
                        command: pythonInstallCommand(for: container.distro),
                        workingDirectory: "/",
                        timeoutSeconds: 240,
                        containerId: container.id
                    )
                    appendLog(installRes.stdout)
                    appendLog(installRes.stderr)
                    guard installRes.succeeded else {
                        return .failure(RunnerFailure(message: "Failed to install python3 for static web server (exit \(installRes.exitCode))."))
                    }
                }
            } catch {
                return .failure(RunnerFailure(message: "Failed checking static server runtime: \(error.localizedDescription)"))
            }
            timings.append(LCStudioPhaseTiming(name: "Static Runtime", durationSeconds: Date().timeIntervalSince(runtimeStart)))

            appendLog("Detected static web app (zero npm install).")
            return .success(LaunchPlan(
                command: "python3 -m http.server \(port) --bind 0.0.0.0",
                port: port
            ))
        }

        // Node.js / TS / React+Vite / Next.js project
        let nodeStart = Date()
        onProgress?(0.24, "Checking Node.js & npm…")
        do {
            let check = try await manager.exec(
                command: "command -v node >/dev/null 2>&1 && command -v npm >/dev/null 2>&1 && echo READY || echo MISSING",
                workingDirectory: guestProjectDir,
                timeoutSeconds: 15,
                containerId: container.id
            )
            if !check.stdout.contains("READY") {
                onProgress?(0.30, "Installing Node.js & npm in \(container.name)…")
                appendLog("Node.js / npm missing in \(container.name) — installing automatically…")
                let installRes = try await manager.exec(
                    command: nodeInstallCommand(for: container.distro),
                    workingDirectory: "/",
                    timeoutSeconds: 300,
                    containerId: container.id
                )
                appendLog(installRes.stdout)
                appendLog(installRes.stderr)
                guard installRes.succeeded else {
                    return .failure(RunnerFailure(message: "Failed to install Node.js & npm in \(container.name) (exit \(installRes.exitCode))."))
                }
            }
        } catch {
            return .failure(RunnerFailure(message: "Failed checking Node.js runtime: \(error.localizedDescription)"))
        }
        timings.append(LCStudioPhaseTiming(name: "Node.js Runtime", durationSeconds: Date().timeIntervalSince(nodeStart)))

        // Libc-stamp-safe npm install when package.json hash changed
        let npmStart = Date()
        onProgress?(0.55, "Syncing npm dependencies…")
        let npmSyncScript = """
        set -e
        if ldd --version 2>&1 | grep -qi musl; then
          libc="musl"
        else
          libc="glibc"
        fi
        node_ver=$(node -v 2>/dev/null || echo unknown)
        arch=$(uname -m)
        libc_stamp="${libc}:${node_ver}:${arch}"
        if command -v sha256sum >/dev/null 2>&1; then
          pkg_hash=$(cat package.json package-lock.json 2>/dev/null | sha256sum | awk '{print $1}')
        elif command -v md5sum >/dev/null 2>&1; then
          pkg_hash=$(cat package.json package-lock.json 2>/dev/null | md5sum | awk '{print $1}')
        else
          pkg_hash=$(cat package.json package-lock.json 2>/dev/null | cksum | awk '{print $1"-"$2}')
        fi
        old_libc=$(cat node_modules/.lc_libc_stamp 2>/dev/null || true)
        old_hash=$(cat node_modules/.lc_pkg_hash 2>/dev/null || true)
        if [ ! -d node_modules ] || [ "$libc_stamp" != "$old_libc" ]; then
          if [ -d node_modules ] && [ -n "$old_libc" ] && [ "$libc_stamp" != "$old_libc" ]; then
            echo "Container libc/Node changed ($old_libc -> $libc_stamp); rebuilding node_modules..."
            rm -rf node_modules
          fi
          echo "Running npm install ($libc_stamp)..."
          npm install --no-audit --no-fund
          mkdir -p node_modules
          printf '%s' "$libc_stamp" > node_modules/.lc_libc_stamp
          printf '%s' "$pkg_hash" > node_modules/.lc_pkg_hash
        elif [ "$pkg_hash" != "$old_hash" ]; then
          echo "package.json changed — running npm install..."
          npm install --no-audit --no-fund
          mkdir -p node_modules
          printf '%s' "$libc_stamp" > node_modules/.lc_libc_stamp
          printf '%s' "$pkg_hash" > node_modules/.lc_pkg_hash
        else
          echo "node_modules up to date ($libc_stamp)"
        fi
        """
        do {
            let npmRes = try await manager.exec(
                command: npmSyncScript,
                workingDirectory: guestProjectDir,
                timeoutSeconds: 360,
                containerId: container.id
            )
            appendLog(npmRes.stdout)
            appendLog(npmRes.stderr)
            guard npmRes.succeeded else {
                return .failure(RunnerFailure(message: "npm install failed (exit \(npmRes.exitCode)). If a native module requires glibc, try running in a Debian container."))
            }
        } catch {
            return .failure(RunnerFailure(message: "Failed running npm install: \(error.localizedDescription)"))
        }
        timings.append(LCStudioPhaseTiming(name: "npm install", durationSeconds: Date().timeIntervalSince(npmStart)))

        let plan = detectNodeLaunchPlan(projectDir: projectDir, packageJSONURL: packageJSONURL, settings: settings)
        return .success(plan)
    }

    private static func detectNodeLaunchPlan(
        projectDir: URL,
        packageJSONURL: URL,
        settings: LCStudioBuildSettings
    ) -> LaunchPlan {
        let pkg = (try? Data(contentsOf: packageJSONURL))
            .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
        let deps = pkg["dependencies"] as? [String: Any] ?? [:]
        let devDeps = pkg["devDependencies"] as? [String: Any] ?? [:]
        let scripts = pkg["scripts"] as? [String: String] ?? [:]

        let isNext = deps["next"] != nil || devDeps["next"] != nil
        let isVite = deps["vite"] != nil || devDeps["vite"] != nil

        let defaultPort = isVite ? 5173 : 3000
        let port = validPort(settings.linuxDevPort) ?? defaultPort
        let envPrefix = "CHOKIDAR_USEPOLLING=1 WATCHPACK_POLLING=true PORT=\(port)"

        let customCmd = settings.linuxEntryCommand?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !customCmd.isEmpty {
            return LaunchPlan(command: "\(envPrefix) \(customCmd)", port: port)
        }

        if isNext {
            return LaunchPlan(
                command: "\(envPrefix) npx next dev -H 0.0.0.0 -p \(port)",
                port: port
            )
        }

        if isVite {
            if scripts["dev"] != nil {
                return LaunchPlan(
                    command: "\(envPrefix) npm run dev -- --host 0.0.0.0 --port \(port)",
                    port: port
                )
            }
            return LaunchPlan(
                command: "\(envPrefix) npx vite --host 0.0.0.0 --port \(port)",
                port: port
            )
        }

        if scripts["dev"] != nil {
            return LaunchPlan(command: "\(envPrefix) npm run dev", port: port)
        }
        if scripts["start"] != nil {
            return LaunchPlan(command: "\(envPrefix) npm start", port: port)
        }
        if FileManager.default.fileExists(atPath: projectDir.appendingPathComponent("src/index.ts").path) {
            return LaunchPlan(command: "\(envPrefix) npx tsx src/index.ts", port: port)
        }
        return LaunchPlan(command: "\(envPrefix) node index.js", port: port)
    }

    // MARK: - Helpers

    private static func waitForPortListening(
        port: Int,
        containerId: String,
        manager: LCLinuxWorkspaceManager
    ) async -> Bool {
        let probeScript = """
        i=0
        while [ $i -lt 25 ]; do
          if (command -v nc >/dev/null 2>&1 && nc -z 127.0.0.1 \(port) >/dev/null 2>&1) || \
             (command -v curl >/dev/null 2>&1 && curl -s --max-time 1 http://127.0.0.1:\(port) >/dev/null 2>&1) || \
             (command -v python3 >/dev/null 2>&1 && python3 -c "import socket; s=socket.create_connection(('127.0.0.1', \(port)), 0.3); s.close()" >/dev/null 2>&1) || \
             (command -v node >/dev/null 2>&1 && node -e "const n=require('net');const s=n.createConnection({host:'127.0.0.1',port:\(port)});s.setTimeout(300);s.on('connect',()=>{s.destroy();process.exit(0)});s.on('error',()=>process.exit(1));s.on('timeout',()=>{s.destroy();process.exit(1)})" >/dev/null 2>&1); then
            echo READY
            exit 0
          fi
          sleep 0.4
          i=$((i + 1))
        done
        echo TIMEOUT
        """
        guard let res = try? await manager.exec(
            command: probeScript,
            workingDirectory: "/",
            timeoutSeconds: 18,
            containerId: containerId
        ) else {
            return false
        }
        return res.stdout.contains("READY")
    }

    private static func pythonInstallCommand(for distro: LCLinuxDistroID) -> String {
        switch distro {
        case .alpine:
            return "apk update && apk add --no-cache python3 py3-pip ca-certificates"
        case .debian, .ubuntu, .kali:
            return "apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends python3 python3-venv python3-pip ca-certificates && rm -rf /var/lib/apt/lists/*"
        case .arch:
            return "pacman -Sy --noconfirm python python-pip ca-certificates"
        case .fedora:
            return "dnf install -y python3 python3-pip ca-certificates && dnf clean all"
        case .voidLinux:
            return "xbps-install -Sy python3 python3-pip ca-certificates"
        case .nixos:
            return "nix-env -iA nixpkgs.python3 nixpkgs.python3Packages.pip"
        case .customOCI, .customArchive:
            return """
            if command -v apk >/dev/null 2>&1; then
              apk update && apk add --no-cache python3 py3-pip ca-certificates
            elif command -v apt-get >/dev/null 2>&1; then
              apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends python3 python3-venv python3-pip ca-certificates && rm -rf /var/lib/apt/lists/*
            elif command -v dnf >/dev/null 2>&1; then
              dnf install -y python3 python3-pip ca-certificates && dnf clean all
            elif command -v pacman >/dev/null 2>&1; then
              pacman -Sy --noconfirm python python-pip ca-certificates
            elif command -v xbps-install >/dev/null 2>&1; then
              xbps-install -Sy python3 python3-pip ca-certificates
            fi
            """
        }
    }

    private static func nodeInstallCommand(for distro: LCLinuxDistroID) -> String {
        switch distro {
        case .alpine:
            return "apk update && apk add --no-cache nodejs npm ca-certificates"
        case .debian, .ubuntu, .kali:
            return "apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends nodejs npm ca-certificates && rm -rf /var/lib/apt/lists/*"
        case .arch:
            return "pacman -Sy --noconfirm nodejs npm ca-certificates"
        case .fedora:
            return "dnf install -y nodejs npm ca-certificates && dnf clean all"
        case .voidLinux:
            return "xbps-install -Sy nodejs ca-certificates"
        case .nixos:
            return "nix-env -iA nixpkgs.nodejs"
        case .customOCI, .customArchive:
            return """
            if command -v apk >/dev/null 2>&1; then
              apk update && apk add --no-cache nodejs npm ca-certificates
            elif command -v apt-get >/dev/null 2>&1; then
              apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends nodejs npm ca-certificates && rm -rf /var/lib/apt/lists/*
            elif command -v dnf >/dev/null 2>&1; then
              dnf install -y nodejs npm ca-certificates && dnf clean all
            elif command -v pacman >/dev/null 2>&1; then
              pacman -Sy --noconfirm nodejs npm ca-certificates
            elif command -v xbps-install >/dev/null 2>&1; then
              xbps-install -Sy nodejs ca-certificates
            fi
            """
        }
    }

    private static func hasActiveRequirements(at url: URL) -> Bool {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return false }
        return text
            .components(separatedBy: .newlines)
            .contains { line in
                let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                return !trimmed.isEmpty && !trimmed.hasPrefix("#")
            }
    }

    private static func validPort(_ port: Int?) -> Int? {
        guard let port, (1...65535).contains(port) else { return nil }
        return port
    }

    private static func shellSingleQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
