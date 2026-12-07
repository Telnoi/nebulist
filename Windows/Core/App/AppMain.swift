// Nebulist for Windows — app mode: starts the engine server and opens the window (Microsoft Edge in app
// mode, which every Windows 10/11 PC has); quits when the window is closed.
// Copyright (C) 2026 Bernd Zweverink
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
#if os(Windows)
import WinSDK
#endif

enum AppMode {
    /// Runs the app until its window closes. `openWindow: false` only serves (for tests).
    @MainActor
    static func run(version: String, port: UInt16, openWindow: Bool) async {
        hideOwnConsole()
        let pipe = Pipeline()
        applyFirstStartDefaults(pipe)
        let app = AppServer(pipe: pipe, version: version)
        let server = HTTPServer { app.handle($0) }
        let p: UInt16
        do { p = try server.start(port: port) }
        catch { print("Nebulist: cannot start: \(error)"); exit(1) }
        let url = "http://127.0.0.1:\(p)/"
        print("Nebulist \(version) is running at \(url)")

        var window: Process?
        if openWindow { window = openAppWindow(url) }

        // stay until the window is closed: the window's process ends, or (in a normal browser) the page
        // stops asking for updates for a while, as long as no step is running
        while true {
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard openWindow else { continue }
            if let w = window, !w.isRunning, !pipe.running {
                // Edge can hand the window to a process that was already running; then the heartbeat decides
                if Date().timeIntervalSince(app.lastContact) > 8 { break }
            } else if window == nil, app.everConnected, !pipe.running,
                      Date().timeIntervalSince(app.lastContact) > 45 {
                break
            }
        }
        exit(0)
    }

    /// The Windows defaults: built-in methods, since the outside tools (GraXpert, RC Astro, SyQon…) are set up
    /// for the Mac. Once only; later choices are kept.
    @MainActor
    static func applyFirstStartDefaults(_ pipe: Pipeline) {
        let key = "nebulistWindowsDefaultsApplied"
        guard !UserDefaults.standard.bool(forKey: key) else { return }
        var s = pipe.settings
        s.backgroundMethod = .native
        s.bxtEnabled = false
        s.nxtEnabled = false
        s.starMethod = .keep
        pipe.settings = s
        UserDefaults.standard.set(true, forKey: key)
    }

    /// Opens the interface in a window of its own: Edge (or Chrome) in app mode with a profile of its own,
    /// else the default browser.
    static func openAppWindow(_ url: String) -> Process? {
        #if os(Windows)
        let env = ProcessInfo.processInfo.environment
        let local = env["LOCALAPPDATA"] ?? ""
        let candidates = [
            (env["ProgramFiles(x86)"] ?? "C:\\Program Files (x86)") + "\\Microsoft\\Edge\\Application\\msedge.exe",
            (env["ProgramFiles"] ?? "C:\\Program Files") + "\\Microsoft\\Edge\\Application\\msedge.exe",
            local + "\\Microsoft\\Edge\\Application\\msedge.exe",
            (env["ProgramFiles"] ?? "C:\\Program Files") + "\\Google\\Chrome\\Application\\chrome.exe",
            local + "\\Google\\Chrome\\Application\\chrome.exe",
        ]
        let profile = local + "\\Nebulist\\Window"
        try? FileManager.default.createDirectory(atPath: profile, withIntermediateDirectories: true)
        for exe in candidates where FileManager.default.fileExists(atPath: exe) {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: exe)
            p.arguments = ["--app=\(url)", "--user-data-dir=\(profile)", "--window-size=1500,950",
                           "--no-first-run", "--no-default-browser-check", "--disable-features=Translate"]
            if (try? p.run()) != nil { return p }
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: (env["ComSpec"] ?? "C:\\Windows\\System32\\cmd.exe"))
        p.arguments = ["/c", "start", "", url]
        try? p.run()
        return nil
        #elseif os(macOS)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        p.arguments = [url]
        try? p.run()
        return nil
        #else
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        p.arguments = ["xdg-open", url]
        try? p.run()
        return nil
        #endif
    }

    /// Started by double-click, Windows gives the program a console window of its own: close it (the app
    /// has its window). Started from a terminal, the terminal is shared and stays.
    static func hideOwnConsole() {
        #if os(Windows)
        var ids = [DWORD](repeating: 0, count: 4)
        let n = GetConsoleProcessList(&ids, DWORD(ids.count))
        if n == 1 { FreeConsole() }
        #endif
    }
}
