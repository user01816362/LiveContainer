//  LCRemoteInstallQRCode.swift
//  LiveContainerSwiftUI
//
//  Crisp native QR rendering using Core Image, integer module scaling and the
//  ISO/IEC 18004 four-module quiet zone. No third-party dependency.

import CoreImage
import UIKit

enum LCRemoteInstallQRCode {
    /// Encodes only an opaque, short-lived pairing URL — never credentials.
    @MainActor
    static func image(from url: URL, pointSize: CGFloat = 220) -> UIImage? {
        guard let data = url.absoluteString.data(using: .utf8),
              let filter = CIFilter(name: "CIQRCodeGenerator") else { return nil }
        filter.setValue(data, forKey: "message")
        filter.setValue("M", forKey: "correctionLevel")
        guard let output = filter.outputImage else { return nil }
        let context = CIContext()
        guard let bitmap = context.createCGImage(output, from: output.extent) else { return nil }

        let modules = bitmap.width
        guard modules > 0, bitmap.height == modules else { return nil }
        let bytesPerRow = bitmap.bytesPerRow
        guard let raw = bitmap.dataProvider?.data else { return nil }
        guard let pointer = CFDataGetBytePtr(raw), bitmap.bitsPerPixel / 8 >= 3 else { return nil }
        let bytesPerPixel = bitmap.bitsPerPixel / 8

        let quiet = 4
        let total = modules + quiet * 2
        let scale = max(1, Int(ceil(pointSize * UIScreen.main.scale / CGFloat(total))))
        let pixelSize = total * scale
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let cg = CGContext(
            data: nil, width: pixelSize, height: pixelSize,
            bitsPerComponent: 8, bytesPerRow: 0, space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        cg.setFillColor(UIColor.white.cgColor)
        cg.fill(CGRect(x: 0, y: 0, width: pixelSize, height: pixelSize))
        cg.setFillColor(UIColor.black.cgColor)

        let isDarkChannel = { (x: Int, y: Int) -> Bool in
            // CIImage origin is bottom-left; CGContext bitmap is top-left.
            let offset = (modules - 1 - y) * bytesPerRow + x * bytesPerPixel
            guard offset >= 0, offset + 2 < CFDataGetLength(raw) else { return false }
            return pointer[offset] < 128
        }
        for y in 0..<modules {
            for x in 0..<modules where isDarkChannel(x, y) {
                cg.fill(CGRect(
                    x: (x + quiet) * scale,
                    y: (y + quiet) * scale,
                    width: scale, height: scale
                ))
            }
        }
        guard let image = cg.makeImage() else { return nil }
        return UIImage(cgImage: image, scale: UIScreen.main.scale, orientation: .up)
    }
}
