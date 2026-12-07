// Stand-in for the few AppKit calls the engine makes (recent files, showing a file in the file manager).
@_exported import Foundation

public final class NSDocumentController {
    public static let shared = NSDocumentController()
    public func noteNewRecentDocumentURL(_ url: URL) {}
    public func clearRecentDocuments(_ sender: Any?) {}
}

public final class NSWorkspace {
    public static let shared = NSWorkspace()
    public func activateFileViewerSelecting(_ urls: [URL]) {}
}
