// Nebulist — narrowband astrophotography processing for macOS
// Copyright (C) 2026 Bernd Zweverink
// SPDX-License-Identifier: GPL-3.0-or-later
//
// This program is free software: you can redistribute it and/or modify it under the terms of the
// GNU General Public License as published by the Free Software Foundation, either version 3 of the
// License, or (at your option) any later version. This program is distributed WITHOUT ANY WARRANTY.
// See the LICENSE file or <https://www.gnu.org/licenses/>.

import SwiftUI
import AppKit

// MARK: - Esc stops what is running
//
// Every long job (a workflow run, a processing tool, the reference match, plate solving, rendering…)
// registers here. Esc stops all of them: their tasks are cancelled (external tools such as GraXpert or
// the rc-astro tools are terminated), the waiting code gets `AbortError` at once so the window is free
// again, and computations that check `Abort.requested` wind down. Esc with nothing running keeps its
// normal meaning (closing a sheet, leaving a text field…).

enum Abort {
    private static let flag = LockedValue(false)
    /// Number of running jobs, readable from any thread (the key monitor is not on the main actor).
    static let running = LockedValue(0)
    /// True after Esc, until the next job starts.
    static var requested: Bool { flag.update { ($0, $0) } }
    static func set(_ v: Bool) { flag.update { _ in (v, ()) } }
    static var isBusy: Bool { running.update { ($0, $0 > 0) } }
}

struct AbortError: LocalizedError {
    var errorDescription: String? { "Stopped with Esc." }
}

/// Resumes a continuation exactly once (the result or the stop, whichever comes first).
final class ResumeOnce<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var cont: CheckedContinuation<T, Error>?
    init(_ c: CheckedContinuation<T, Error>) { cont = c }
    func resume(_ r: Result<T, Error>) {
        lock.lock(); let c = cont; cont = nil; lock.unlock()
        c?.resume(with: r)
    }
}

@MainActor
final class Jobs: ObservableObject {
    static let shared = Jobs()

    final class Token {
        let name: String
        fileprivate(set) var cancelled = false
        fileprivate var onCancel: [() -> Void] = []
        init(_ name: String) { self.name = name }
        /// Runs `f` on Esc (at once if Esc was already pressed).
        func addCancel(_ f: @escaping () -> Void) {
            if cancelled { f() } else { onCancel.append(f) }
        }
    }

    @Published private(set) var active: [Token] = []
    /// Shown for a few seconds after Esc.
    @Published private(set) var stoppedMessage: String?
    private var hideTask: Task<Void, Never>?

    var isBusy: Bool { !active.isEmpty }
    /// Since when something has been running without a break (the shooting star comes when it ends).
    private var busySince: Date?
    /// Set by Esc, so a stopped run gets no shooting star.
    private var stoppedDuringRun = false
    var currentName: String? { active.last?.name }

    /// Registers a job; `onCancel` runs on Esc.
    func begin(_ name: String, onCancel: (() -> Void)? = nil) -> Token {
        if active.isEmpty {
            Abort.set(false)
            busySince = Date()
            stoppedDuringRun = false
        }
        let t = Token(name)
        if let onCancel { t.onCancel.append(onCancel) }
        active.append(t)
        Abort.running.update { _ in (active.count, ()) }
        return t
    }

    func end(_ t: Token) {
        active.removeAll { $0 === t }
        Abort.running.update { _ in (active.count, ()) }
        if active.isEmpty, busySince != nil {
            busySince = nil
            // a process that finished (not stopped): one faint shooting star in the title bar
            if !stoppedDuringRun && !t.cancelled {
                NotificationCenter.default.post(name: .nebulistLongRunDone, object: nil)
            }
        }
    }

    /// Esc: stops every running job.
    func cancelAll() {
        guard !active.isEmpty else { return }
        Abort.set(true)
        let jobs = active
        active = []
        busySince = nil
        stoppedDuringRun = true
        Abort.running.update { _ in (0, ()) }
        var names: [String] = []
        for t in jobs {
            t.cancelled = true
            if !names.contains(t.name) { names.append(t.name) }
            let handlers = t.onCancel
            t.onCancel = []
            for h in handlers { h() }
        }
        stoppedMessage = "Stopped: " + names.joined(separator: ", ")
        hideTask?.cancel()
        hideTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            if !Task.isCancelled { self?.stoppedMessage = nil }
        }
    }

    /// Runs `work` off the main thread as a job Esc can stop. On Esc the work's task is cancelled
    /// (external tools are terminated) and this throws `AbortError` at once.
    static func run<T: Sendable>(_ name: String, _ work: @escaping @Sendable () async throws -> T) async throws -> T {
        let task = Task.detached(priority: .userInitiated, operation: work)
        let token = shared.begin(name)
        defer { shared.end(token) }
        return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<T, Error>) in
            let once = ResumeOnce(cont)
            token.onCancel.append {
                task.cancel()
                once.resume(.failure(AbortError()))
            }
            Task {
                do { once.resume(.success(try await task.value)) } catch { once.resume(.failure(error)) }
            }
        }
    }
}

/// Watches the keyboard for Esc in every window of the app.
enum EscapeMonitor {
    private static let installed = LockedValue(false)

    static func install() {
        let first = installed.update { ($0 || true, !$0) }
        guard first else { return }
        _ = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard event.keyCode == 53,                                    // Esc
                  event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty,
                  Abort.isBusy else { return event }
            DispatchQueue.main.async { Task { @MainActor in Jobs.shared.cancelAll() } }
            return nil
        }
    }
}

/// "Running … — press Esc to stop" while a job runs, "Stopped: …" just after Esc.
struct JobStatusBar: View {
    @ObservedObject private var jobs = Jobs.shared

    var body: some View {
        ZStack {
            if let name = jobs.currentName {
                pill {
                    ProgressView().controlSize(.small)
                    Text(name).lineLimit(1)
                    Text(LS("— press Esc to stop")).foregroundStyle(.secondary)
                }
            } else if let m = jobs.stoppedMessage {
                pill {
                    Image(systemName: "stop.circle.fill").foregroundStyle(.orange)
                    Text(m).lineLimit(1)
                }
            }
        }
        .allowsHitTesting(false)
        .animation(.easeInOut(duration: 0.2), value: jobs.currentName)
        .animation(.easeInOut(duration: 0.2), value: jobs.stoppedMessage)
    }

    private func pill<C: View>(@ViewBuilder _ c: () -> C) -> some View {
        HStack(spacing: 8) { c() }
            .font(.caption)
            .padding(.horizontal, 12).padding(.vertical, 6)
            .background(.regularMaterial, in: Capsule())
            .padding(.bottom, 10)
    }
}

extension View {
    /// Adds the job status bar (and installs the Esc key handling).
    func jobStatus() -> some View {
        overlay(alignment: .bottom) { JobStatusBar() }
            .onAppear { EscapeMonitor.install() }
    }
}

extension Notification.Name {
    /// A process finished or a tool was applied (the title bar shows a shooting star, unless turned off).
    static let nebulistLongRunDone = Notification.Name("nebulistLongRunDone")
}
