// Fills the few gaps between Foundation on macOS and on Windows / Linux, for the engine files.
// sync.sh / sync.ps1 add `import NebulistPortable` to each engine file as they copy it.
@_exported import Foundation
#if canImport(FoundationNetworking)
@_exported import FoundationNetworking      // URLSession and URLRequest live here outside Apple systems
#endif

/// Work files of later steps go to the Trash on the Mac; here they are removed (they are made again).
extension FileManager {
    public func trashItem(at url: URL, resultingItemURL: UnsafeMutablePointer<NSURL?>?) throws {
        try removeItem(at: url)
    }
}

/// Telling a JSON true/false from the numbers 1/0 (Core Foundation type IDs on the Mac).
public func CFBooleanGetTypeID() -> Int { 1 }
public func CFGetTypeID(_ n: NSNumber) -> Int {
    String(cString: n.objCType) == "c" || String(cString: n.objCType) == "B" ? 1 : 2
}
