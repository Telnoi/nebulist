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

/// Stopped by the user (Esc in the Mac app).
struct AbortError: LocalizedError {
    var errorDescription: String? { "Stopped with Esc." }
}

/// Running jobs are shown in the Mac app's status bar; here they simply run.
final class Jobs {
    static let shared = Jobs()
    static func run<T: Sendable>(_ name: String, _ work: @escaping @Sendable () async throws -> T) async throws -> T {
        try await Task.detached(priority: .userInitiated, operation: work).value
    }
    final class Token {
        let name: String
        fileprivate(set) var cancelled = false
        fileprivate var onCancel: [() -> Void] = []
        init(_ name: String) { self.name = name }
        func addCancel(_ f: @escaping () -> Void) { if cancelled { f() } else { onCancel.append(f) } }
    }
    private let lock = NSLock()
    private var active: [Token] = []
    func begin(_ name: String, onCancel: (() -> Void)? = nil) -> Token {
        let t = Token(name)
        if let onCancel { t.onCancel.append(onCancel) }
        lock.lock(); active.append(t); lock.unlock()
        return t
    }
    func end(_ t: Token) { lock.lock(); active.removeAll { $0 === t }; lock.unlock() }
    /// Stop: cancels every running job.
    func cancelAll() {
        lock.lock(); let jobs = active; active = []; lock.unlock()
        for t in jobs { t.cancelled = true; let h = t.onCancel; t.onCancel = []; h.forEach { $0() } }
    }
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
