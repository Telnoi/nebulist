// Stand-in for the part of SwiftUI (Combine) the engine uses: observable models with published values.
// The command-line tool has no views, so publishing only stores the value.
@_exported import Foundation

public protocol ObservableObject: AnyObject {}

@propertyWrapper
public struct Published<Value> {
    public var wrappedValue: Value
    public init(wrappedValue: Value) { self.wrappedValue = wrappedValue }
}
