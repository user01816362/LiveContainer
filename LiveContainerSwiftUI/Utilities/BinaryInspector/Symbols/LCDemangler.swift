//
//  LCDemangler.swift
//  LiveContainerSwiftUI
//
//  Runtime Swift/C++ demangler via `dlsym(RTLD_DEFAULT, ...)`.
//

import Darwin
import Foundation

// MARK: - Runtime Swift & C++ Demangler

/// Zero-dependency runtime symbol demangler using the host iOS Swift and C++ ABI runtimes.
enum LCDemangler {
    private typealias SwiftDemangleFn = @convention(c) (
        UnsafePointer<CChar>?,
        Int,
        UnsafeMutablePointer<CChar>?,
        UnsafeMutablePointer<Int>?,
        UInt32
    ) -> UnsafeMutablePointer<CChar>?

    private typealias CxaDemangleFn = @convention(c) (
        UnsafePointer<CChar>?,
        UnsafeMutablePointer<CChar>?,
        UnsafeMutablePointer<Int>?,
        UnsafeMutablePointer<Int32>?
    ) -> UnsafeMutablePointer<CChar>?

    /// Equivalent to C macro `RTLD_DEFAULT` (`(void *)-2`), which Swift cannot import directly.
    private static var rtldDefault: UnsafeMutableRawPointer? {
        UnsafeMutableRawPointer(bitPattern: -2)
    }

    private static let swiftDemangleSym: SwiftDemangleFn? = {
        guard let ptr = dlsym(rtldDefault, "swift_demangle") else { return nil }
        return unsafeBitCast(ptr, to: SwiftDemangleFn.self)
    }()

    private static let cxaDemangleSym: CxaDemangleFn? = {
        guard let ptr = dlsym(rtldDefault, "__cxa_demangle") else { return nil }
        return unsafeBitCast(ptr, to: CxaDemangleFn.self)
    }()

    /// Demangles Swift (`$s`, `_$s`, `_T`, `$S`) or Itanium C++ (`_Z`, `__Z`) symbols when possible.
    static func demangleIfNeeded(_ symbol: String) -> String {
        guard !symbol.isEmpty else { return symbol }

        if isSwiftMangled(symbol), let fn = swiftDemangleSym {
            let input = symbol.hasPrefix("_$s") || symbol.hasPrefix("_$S")
                ? String(symbol.dropFirst())
                : symbol
            if let demangled = input.withCString({ cstr -> String? in
                guard let out = fn(cstr, strlen(cstr), nil, nil, 0) else { return nil }
                defer { free(out) }
                return String(cString: out)
            }), !demangled.isEmpty {
                return demangled
            }
        }

        if isCxxMangled(symbol), let fn = cxaDemangleSym {
            let input = symbol.hasPrefix("__Z") ? String(symbol.dropFirst()) : symbol
            if let demangled = input.withCString({ cstr -> String? in
                var status: Int32 = 0
                guard let out = fn(cstr, nil, nil, &status) else { return nil }
                defer { free(out) }
                return status == 0 ? String(cString: out) : nil
            }), !demangled.isEmpty {
                return demangled
            }
        }

        return symbol
    }

    static func isSwiftMangled(_ symbol: String) -> Bool {
        symbol.hasPrefix("$s") || symbol.hasPrefix("_$s")
            || symbol.hasPrefix("$S") || symbol.hasPrefix("_$S")
            || symbol.hasPrefix("_T0") || symbol.hasPrefix("_Tt")
            || symbol.hasPrefix("$e") || symbol.hasPrefix("_$e")
    }

    static func isCxxMangled(_ symbol: String) -> Bool {
        symbol.hasPrefix("_Z") || symbol.hasPrefix("__Z")
    }
}
