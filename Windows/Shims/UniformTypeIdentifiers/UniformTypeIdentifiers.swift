// Stand-in for UTType (only used for the Mac open panels).
public struct UTType: Hashable {
    public let identifier: String
    public init?(filenameExtension: String) { identifier = "public." + filenameExtension }
}
