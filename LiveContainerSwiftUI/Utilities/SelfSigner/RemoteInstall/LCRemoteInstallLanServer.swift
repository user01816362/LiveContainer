//  LCRemoteInstallLanServer.swift
//  LiveContainerSwiftUI
//
//  Foreground-only, read-only LAN confirmation page for the other iPhone.
//  It never collects Apple credentials and carries no pairing secret: the
//  actual trust root is Apple's 6-digit Remote Pairing PIN.

import Foundation
import Network

private final class LCRemoteInstallCloseBox: @unchecked Sendable {
    private let lock = NSLock()
    private var connection: NWConnection?
    init(_ connection: NWConnection) { self.connection = connection }
    func close() {
        lock.lock()
        let connection = self.connection
        self.connection = nil
        lock.unlock()
        connection?.cancel()
    }
}

final class LCRemoteInstallLanServer: @unchecked Sendable {
    private let lock = NSLock()
    private var listener: NWListener?
    private var connections: [NWConnection] = []
    private let sessionToken: String
    private let appName: String

    var onURL: (@Sendable (URL) -> Void)?
    var onVisit: (@Sendable () -> Void)?
    var onStop: (@Sendable () -> Void)?

    init(appName: String) {
        self.sessionToken = UUID().uuidString.replacingOccurrences(of: "-", with: "")
        self.appName = appName
    }

    func start(lanHost: String) {
        stop()
        guard let listener = try? NWListener(using: .tcp) else {
            DispatchQueue.main.async { self.onStop?() }
            return
        }
        self.lock.lock()
        self.listener = listener
        self.lock.unlock()

        listener.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                guard let self, let port = listener.port else { return }
                let url = URL(string: "http://\(lanHost):\(port.rawValue)/\(self.sessionToken)")
                DispatchQueue.main.async { if let url { self.onURL?(url) } }
            case .failed, .cancelled:
                listener.stateUpdateHandler = nil
                listener.newConnectionHandler = nil
                DispatchQueue.main.async { self?.onStop?() }
            default:
                break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            self?.handle(connection)
        }
        listener.start(queue: .global(qos: .userInitiated))
    }

    func stop() {
        lock.lock()
        let listener = self.listener
        let connections = self.connections
        self.listener = nil
        self.connections = []
        lock.unlock()
        listener?.stateUpdateHandler = nil
        listener?.newConnectionHandler = nil
        listener?.cancel()
        connections.forEach {
            $0.stateUpdateHandler = nil
            $0.cancel()
        }
    }

    private func handle(_ connection: NWConnection) {
        lock.lock()
        connections.append(connection)
        lock.unlock()

        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                // .ready can fire more than once. Read exactly once, but keep
                // watching so the connection is dropped when it closes.
                connection.stateUpdateHandler = { [weak self] state in
                    self?.dropIfClosed(connection, state)
                }
                self?.read(connection)
            default:
                self?.dropIfClosed(connection, state)
            }
        }
        connection.start(queue: .global(qos: .userInitiated))
    }

    private func dropIfClosed(_ connection: NWConnection, _ state: NWConnection.State) {
        if case .cancelled = state { drop(connection) }
        if case .failed = state { drop(connection) }
    }

    private func drop(_ connection: NWConnection) {
        // The handler retains the connection. Clear it or the object outlives the array.
        connection.stateUpdateHandler = nil
        lock.lock()
        connections.removeAll { $0 === connection }
        lock.unlock()
    }

    private func read(_ connection: NWConnection) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { [weak self] data, _, _, error in
            guard let self, error == nil, let data,
                  let request = String(data: data, encoding: .utf8) else {
                connection.cancel()
                return
            }
            let firstLine = request.split(separator: "\r\n", omittingEmptySubsequences: false).first ?? ""
            let parts = firstLine.split(separator: " ")
            let method = parts.first.map(String.init) ?? ""
            let path = parts.count >= 2 ? String(parts[1]) : ""
            guard method == "GET", path == "/\(self.sessionToken)" else {
                self.send("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
                          on: connection)
                return
            }
            let body = self.page()
            let header = """
            HTTP/1.1 200 OK\r
            Content-Type: text/html; charset=utf-8\r
            Content-Length: \(body.utf8.count)\r
            Cache-Control: no-store\r
            X-Content-Type-Options: nosniff\r
            Content-Security-Policy: default-src 'none'; style-src 'unsafe-inline'\r
            Connection: close\r
            \r
            """
            self.send(header + body, on: connection)
            DispatchQueue.main.async { self.onVisit?() }
        }
    }

    private func send(_ text: String, on connection: NWConnection) {
        // contentProcessed means the stack has the bytes. Cancel then, so the
        // response is flushed and the connection is released. If the peer never
        // acknowledges, the completion would hold the connection until stop();
        // close it ourselves after a few seconds instead.
        let box = LCRemoteInstallCloseBox(connection)
        connection.send(content: Data(text.utf8), completion: .contentProcessed { _ in
            box.close()
        })
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 5) {
            box.close()
        }
    }

    private func page() -> String {
        let title = Self.escape(appName)
        let light = "background:#fff;color:#111"
        let dark = "@media(prefers-color-scheme:dark){body{background:#111;color:#f5f5f7}a{color:#7ac7ff}}"
        return """
        <!doctype html><html lang="en"><meta charset="utf-8">
        <meta name="viewport" content="width=device-width,initial-scale=1">
        <title>\(title)</title>
        <style>body{font:-apple-system-body;padding:28px;max-width:38rem;margin:auto;line-height:1.5;\(light)}
        .card{border:1px solid #8884;padding:18px;border-radius:14px;margin-top:16px}
        ol{padding-left:20px}\(dark)</style>
        <body><h1>Install \(title)</h1>
        <p>Another iPhone is preparing an app for you. This page is read-only; no Apple Account information is requested here.</p>
        <div class="card"><ol>
        <li>Make sure both iPhones are on the same Wi-Fi and Developer Mode is enabled.</li>
        <li>On this iPhone open <b>Settings → Privacy &amp; Security → Developer Mode</b>.</li>
        <li>Tap <b>Pair with LiveContainer</b> and enter the 6-digit code shown on the other iPhone.</li>
        </ol></div>
        <p style="opacity:.7;font-size:.85em">Never enter an Apple Account password or verification code into a web page.</p>
        </body></html>
        """
    }

    private static func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&#39;")
    }
}
