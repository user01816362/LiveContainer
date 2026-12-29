//  LCLinuxHTTPStatusError.swift
//  LiveContainerSwiftUI
//
//  Typed HTTP failure for Linux catalog and registry requests.

import Foundation

struct LCLinuxHTTPStatusError: LocalizedError {
    let url: URL
    let statusCode: Int

    var errorDescription: String? {
        "\(url.deletingLastPathComponent().lastPathComponent): HTTP \(statusCode) \(HTTPURLResponse.localizedString(forStatusCode: statusCode))"
    }
}

extension HTTPURLResponse {
    func lcRequireSuccess() throws {
        guard (200...299).contains(statusCode) else {
            throw LCLinuxHTTPStatusError(url: url ?? URL(fileURLWithPath: "/"), statusCode: statusCode)
        }
    }
}
