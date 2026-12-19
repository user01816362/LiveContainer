//
//  LCLinuxURLActionSheet.swift
//  LiveContainerSwiftUI
//
//  Sleek URL action sheet with clipboard copy, In-App Safari preview, external
//  launch, and CoreImage QR code rendering for tapped terminal links.
//

import CoreImage
import CoreImage.CIFilterBuiltins
import SwiftUI
import UIKit

struct LCLinuxTappedURLItem: Identifiable {
    let id = UUID()
    let rawString: String
    let url: URL?
}

struct LCLinuxURLActionSheet: View {
    @Environment(\.dismiss) private var dismiss
    let item: LCLinuxTappedURLItem

    @State private var showInAppSafari = false
    @State private var copied = false

    private var canOpenInAppSafari: Bool {
        guard let scheme = item.url?.scheme?.lowercased() else { return false }
        return scheme == "http" || scheme == "https"
    }

    private var qrImage: UIImage? {
        LCLinuxQRCodeRenderer.generate(from: item.rawString)
    }

    var body: some View {
        NavigationStack {
            List {
                Section("Link") {
                    VStack(alignment: .leading, spacing: 6) {
                        if let host = item.url?.host, !host.isEmpty {
                            Text(host)
                                .font(.headline)
                        }
                        Text(item.rawString)
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                    .padding(.vertical, 2)
                }

                Section("Actions") {
                    Button {
                        UIPasteboard.general.string = item.rawString
                        copied = true
                    } label: {
                        Label(
                            copied ? "Copied to Clipboard" : "Copy Link",
                            systemImage: copied ? "checkmark.circle.fill" : "doc.on.doc"
                        )
                    }

                    if canOpenInAppSafari, item.url != nil {
                        Button {
                            showInAppSafari = true
                        } label: {
                            Label("Open in In-App Safari", systemImage: "safari")
                        }
                    }

                    if let url = item.url {
                        Button {
                            UIApplication.shared.open(url)
                            dismiss()
                        } label: {
                            Label("Open Externally", systemImage: "arrow.up.forward.app")
                        }
                    }
                }

                if let qrImage {
                    Section("QR Code") {
                        HStack {
                            Spacer()
                            Image(uiImage: qrImage)
                                .interpolation(.none)
                                .resizable()
                                .scaledToFit()
                                .frame(width: 180, height: 180)
                                .padding(12)
                                .background(Color.white, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                                .accessibilityLabel("QR code for \(item.rawString)")
                            Spacer()
                        }
                        .padding(.vertical, 6)
                    }
                }
            }
            .navigationTitle("Terminal Link")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .sheet(isPresented: $showInAppSafari) {
                if let url = item.url {
                    SafariView(url: .constant(url))
                        .ignoresSafeArea()
                }
            }
        }
    }
}

private enum LCLinuxQRCodeRenderer {
    private static let context = CIContext()

    static func generate(from string: String) -> UIImage? {
        guard let data = string.data(using: .utf8) else { return nil }
        let filter = CIFilter.qrCodeGenerator()
        filter.message = data
        filter.correctionLevel = "M"
        guard let outputImage = filter.outputImage else { return nil }
        let scaled = outputImage.transformed(by: CGAffineTransform(scaleX: 8, y: 8))
        guard let cgImage = context.createCGImage(scaled, from: scaled.extent) else { return nil }
        return UIImage(cgImage: cgImage)
    }
}
