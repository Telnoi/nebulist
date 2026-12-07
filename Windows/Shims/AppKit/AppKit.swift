// Stand-in for the few AppKit calls the engine makes (recent files, showing a file in the file manager).
@_exported import Foundation

public final class NSDocumentController {
    public static let shared = NSDocumentController()
    public func noteNewRecentDocumentURL(_ url: URL) {}
    public func clearRecentDocuments(_ sender: Any?) {}
}

public final class NSWorkspace {
    public static let shared = NSWorkspace()

    /// Shows the file (selected) in File Explorer, or the folder on Linux.
    public func activateFileViewerSelecting(_ urls: [URL]) {
        guard let u = urls.first else { return }
        let p = Process()
        #if os(Windows)
        p.executableURL = URL(fileURLWithPath: (ProcessInfo.processInfo.environment["SystemRoot"] ?? "C:\\Windows") + "\\explorer.exe")
        p.arguments = ["/select," + u.path.replacingOccurrences(of: "/", with: "\\")]
        #else
        p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        p.arguments = ["xdg-open", u.hasDirectoryPath ? u.path : u.deletingLastPathComponent().path]
        #endif
        try? p.run()
    }

    @discardableResult
    public func open(_ url: URL) -> Bool {
        let p = Process()
        #if os(Windows)
        p.executableURL = URL(fileURLWithPath: (ProcessInfo.processInfo.environment["ComSpec"] ?? "C:\\Windows\\System32\\cmd.exe"))
        p.arguments = ["/c", "start", "", url.isFileURL ? url.path : url.absoluteString]
        #else
        p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        p.arguments = ["xdg-open", url.isFileURL ? url.path : url.absoluteString]
        #endif
        return (try? p.run()) != nil
    }
}
