// Nebulist for Windows — what the engine expects from the parts of the Mac app that are not part of it.
// Copyright (C) 2026 Bernd Zweverink
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

/// The text to show (English, in American spelling), with {0}, {1} … filled in.
func LS(_ s: String, _ args: Any...) -> String {
    var t = American.spelling(s)
    for (i, a) in args.enumerated() { t = t.replacingOccurrences(of: "{\(i)}", with: "\(a)") }
    return t
}

/// The language (the Windows version is English for now).
enum Lang { static let isGerman = false }

/// The Signature builder and Social Media steps are not part of the command-line tool.
final class SignatureModel {
    static let shared = SignatureModel()
    func reset() {}
}

final class SocialModel {
    static let shared = SocialModel()
    func reset() {}
}

/// Running jobs are shown in the Mac app's status bar; the command-line tool prints the log instead.
final class Jobs {
    static let shared = Jobs()
    struct Token: Hashable { let id = UUID() }
    func begin(_ name: String, onCancel: (() -> Void)? = nil) -> Token { Token() }
    func end(_ t: Token) {}
}

/// The Mac app marks its work folders so "Clear Cache" finds them.
enum WorkCache {
    static let marker = ".nebulist-work"
    static func register(_ url: URL) {
        let m = url.appendingPathComponent(marker)
        if !FileManager.default.fileExists(atPath: m.path) {
            FileManager.default.createFile(atPath: m.path, contents: Data("Nebulist work files".utf8))
        }
    }
}
