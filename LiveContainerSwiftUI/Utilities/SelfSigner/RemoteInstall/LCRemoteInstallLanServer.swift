//  LCRemoteInstallLanServer.swift
//  LiveContainerSwiftUI
//
//  Foreground-only, read-only LAN confirmation page for the other iPhone.
//  It never collects Apple credentials and carries no pairing secret: the
//  actual trust root is Apple's 6-digit Remote Pairing PIN.
//
//  The listener uses NWListener(using:on:) with a fixed port, because the
//  parameterless TCP initializer fails and the page then never exists. A
//  connection is accepted by setting its handler and starting it. The reply
//  is one message marked final, so TCP sends a FIN and the browser finishes
//  loading instead of waiting on an open stream.

import Foundation
import Network

final class LCRemoteInstallLanServer: @unchecked Sendable {
    /// Fixed so the QR can be shown before the listener reports ready, and so
    /// a failure names the port instead of failing silently.
    static let port: UInt16 = 9_782

    private let lock = NSLock()
    private var listener: NWListener?
    private var connections: [NWConnection] = []
    let token: String
    private var sessionToken: String { token }
    private let appName: String

    var onURL: (@Sendable (URL) -> Void)?
    var onVisit: (@Sendable () -> Void)?
    var onStop: (@Sendable (String?) -> Void)?

    init(appName: String) {
        self.token = UUID().uuidString.replacingOccurrences(of: "-", with: "")
        self.appName = appName
    }

    func start(lanHost: String) {
        stop()
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(
            host: .ipv4(.any),
            port: .init(integerLiteral: Self.port)
        )
        parameters.allowLocalEndpointReuse = true
        guard let listener = try? NWListener(using: parameters, on: .init(integerLiteral: Self.port)) else {
            DispatchQueue.main.async { self.onStop?("Could not open port \(Self.port).") }
            return
        }
        self.lock.lock()
        self.listener = listener
        self.lock.unlock()

        listener.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                guard let self else { return }
                let url = URL(string: "http://\(lanHost):\(Self.port)/\(self.sessionToken)")
                DispatchQueue.main.async { if let url { self.onURL?(url) } }
            case .failed(let error):
                self?.release(listener)
                DispatchQueue.main.async { self?.onStop?(error.localizedDescription) }
            case .cancelled:
                self?.release(listener)
                DispatchQueue.main.async { self?.onStop?(nil) }
            default:
                break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            self?.accept(connection)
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
        release(listener)
        connections.forEach(close)
    }

    private func release(_ listener: NWListener?) {
        listener?.stateUpdateHandler = nil
        listener?.newConnectionHandler = nil
        listener?.cancel()
    }

    private func accept(_ connection: NWConnection) {
        lock.lock()
        connections.append(connection)
        lock.unlock()
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                // .ready can fire again. Read once; keep watching for the close.
                connection.stateUpdateHandler = { [weak self] state in
                    self?.dropIfClosed(connection, state)
                }
                self.read(connection)
            default:
                self.dropIfClosed(connection, state)
            }
        }
        connection.start(queue: .global(qos: .userInitiated))
    }

    private func dropIfClosed(_ connection: NWConnection, _ state: NWConnection.State) {
        switch state {
        case .cancelled, .failed:
            close(connection)
            lock.lock()
            connections.removeAll { $0 === connection }
            lock.unlock()
        default:
            break
        }
    }

    private func close(_ connection: NWConnection) {
        connection.stateUpdateHandler = nil
        connection.cancel()
    }

    private func read(_ connection: NWConnection) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { [weak self] data, _, _, error in
            guard let self, error == nil, let data,
                  let request = String(data: data, encoding: .utf8) else {
                self?.close(connection)
                return
            }
            let firstLine = request.split(separator: "\r\n", omittingEmptySubsequences: false).first ?? ""
            let parts = firstLine.split(separator: " ")
            let method = parts.first.map(String.init) ?? ""
            let path = parts.count >= 2 ? String(parts[1]) : ""
            let response: String
            if method == "GET", path == "/\(self.sessionToken)" {
                let body = self.page()
                response = Self.header(status: "200 OK", type: "text/html; charset=utf-8",
                                        length: body.utf8.count) + body
                DispatchQueue.main.async { self.onVisit?() }
            } else {
                response = Self.header(status: "404 Not Found", type: "text/plain", length: 0)
            }
            self.reply(response, on: connection)
        }
    }

    /// `finalMessage` plus `isComplete` is the documented TCP write-close: the
    /// stack sends a FIN once it has the bytes, so the browser finishes the page.
    private func reply(_ text: String, on connection: NWConnection) {
        connection.send(content: Data(text.utf8), contentContext: .finalMessage, isComplete: true,
                        completion: .contentProcessed { [weak self] _ in
            self?.close(connection)
        })
    }

    private static func header(status: String, type: String, length: Int) -> String {
        """
        HTTP/1.1 \(status)\r
        Content-Type: \(type)\r
        Content-Length: \(length)\r
        Cache-Control: no-store\r
        X-Content-Type-Options: nosniff\r
        Content-Security-Policy: default-src 'none'; style-src 'unsafe-inline'\r
        Connection: close\r
        \r

        """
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
