// Nebulist for Windows — the system's own dialogs to choose stacks and folders (Windows: the standard
// Open and Browse for Folder dialogs; Linux: zenity; macOS: AppleScript), shown over the app's window.
// Copyright (C) 2026 Bernd Zweverink
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
#if os(Windows)
import WinSDK
#endif

enum FileDialog {
    /// Lets the user pick one or more stacks; empty when cancelled.
    static func openStacks() -> [String] {
        #if os(Windows)
        return onDialogThread { openWindows() }
        #else
        return runTool(macScript: "set fs to choose file with prompt \"Choose stacks\" with multiple selections allowed\nset out to \"\"\nrepeat with f in fs\nset out to out & POSIX path of f & linefeed\nend repeat\nreturn out",
                       zenity: ["--file-selection", "--multiple", "--separator=\n", "--title=Choose stacks",
                                "--file-filter=Stacks | *.fits *.fit *.fts *.tif *.tiff *.FITS *.FIT *.TIF *.TIFF"])
        #endif
    }

    /// Lets the user pick a folder; nil when cancelled.
    static func chooseFolder() -> String? {
        #if os(Windows)
        return onDialogThread { folderWindows() }.first
        #else
        return runTool(macScript: "return POSIX path of (choose folder with prompt \"Output folder\")",
                       zenity: ["--file-selection", "--directory", "--title=Output folder"]).first
        #endif
    }

    #if os(Windows)
    /// Dialogs need a thread of their own with COM set up for a window.
    private static func onDialogThread(_ work: @escaping () -> [String]) -> [String] {
        let done = DispatchSemaphore(value: 0)
        var result: [String] = []
        let t = Thread {
            _ = CoInitializeEx(nil, DWORD(COINIT_APARTMENTTHREADED.rawValue))
            result = work()
            CoUninitialize()
            done.signal()
        }
        t.start()
        done.wait()
        return result
    }

    private static func wide(_ s: String) -> [WCHAR] { Array(s.utf16) + [0] }

    private static func string(_ p: UnsafePointer<WCHAR>) -> String {
        var n = 0
        while p[n] != 0 { n += 1 }
        return String(decoding: UnsafeBufferPointer(start: p, count: n), as: UTF16.self)
    }

    private static func openWindows() -> [String] {
        let filter = wide("Stacks (FITS, TIFF)\u{0}*.fits;*.fit;*.fts;*.tif;*.tiff\u{0}All files\u{0}*.*\u{0}")
        let title = wide("Choose stacks")
        var buffer = [WCHAR](repeating: 0, count: 1 << 16)
        var ofn = OPENFILENAMEW()
        ofn.lStructSize = DWORD(MemoryLayout<OPENFILENAMEW>.size)
        ofn.hwndOwner = GetForegroundWindow()
        let flags = OFN_ALLOWMULTISELECT | OFN_EXPLORER | OFN_FILEMUSTEXIST | OFN_PATHMUSTEXIST | OFN_HIDEREADONLY
        ofn.Flags = DWORD(flags)
        let ok: Bool = filter.withUnsafeBufferPointer { f in
            title.withUnsafeBufferPointer { t in
                buffer.withUnsafeMutableBufferPointer { b in
                    ofn.lpstrFilter = f.baseAddress
                    ofn.lpstrTitle = t.baseAddress
                    ofn.lpstrFile = b.baseAddress
                    ofn.nMaxFile = DWORD(b.count)
                    return GetOpenFileNameW(&ofn) == true
                }
            }
        }
        guard ok else { return [] }
        // one file: its path; several: the folder, then the names, each ending in 0, then another 0
        var parts: [String] = []
        buffer.withUnsafeBufferPointer { b in
            var i = 0
            while i < b.count, b[i] != 0 {
                let s = string(b.baseAddress! + i)
                parts.append(s)
                i += s.utf16.count + 1
            }
        }
        guard let first = parts.first else { return [] }
        if parts.count == 1 { return [first] }
        return parts.dropFirst().map { first + "\\" + $0 }
    }

    private static func folderWindows() -> [String] {
        let title = wide("Choose the output folder")
        var info = BROWSEINFOW()
        info.hwndOwner = GetForegroundWindow()
        info.ulFlags = UINT(BIF_RETURNONLYFSDIRS | BIF_NEWDIALOGSTYLE)
        // the item list's type is a C macro (PIDLIST_ABSOLUTE) that Swift does not see: let it be inferred
        let pidl = title.withUnsafeBufferPointer { t in
            info.lpszTitle = t.baseAddress
            return SHBrowseForFolderW(&info)
        }
        guard let pidl else { return [] }
        defer { CoTaskMemFree(UnsafeMutableRawPointer(pidl)) }
        var path = [WCHAR](repeating: 0, count: Int(MAX_PATH) + 1)
        let ok: Bool = path.withUnsafeMutableBufferPointer { SHGetPathFromIDListW(pidl, $0.baseAddress) == true }
        return ok ? [path.withUnsafeBufferPointer { string($0.baseAddress!) }] : []
    }
    #else
    private static func runTool(macScript: String, zenity: [String]) -> [String] {
        let p = Process()
        #if os(macOS)
        p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        p.arguments = ["-e", macScript]
        #else
        p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        p.arguments = ["zenity"] + zenity
        #endif
        let out = Pipe()
        p.standardOutput = out
        do { try p.run() } catch { return [] }
        p.waitUntilExit()
        let text = String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        return text.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }
    #endif
}
