#if os(iOS)
import UIKit
#endif

/// Access to the hosting application's idle timer on the main actor.
@MainActor
public struct IdleTimerAdapter: Sendable {
    private let read: @MainActor @Sendable () throws -> Bool
    private let write: @MainActor @Sendable (Bool) throws -> Void

    public init(read: @escaping @MainActor @Sendable () throws -> Bool,
                write: @escaping @MainActor @Sendable (Bool) throws -> Void) {
        self.read = read
        self.write = write
    }

    #if os(iOS)
    public init(application: UIApplication) {
        self.init(read: { application.isIdleTimerDisabled }, write: { application.isIdleTimerDisabled = $0 })
    }
    #endif

    public func isDisabled() throws -> Bool { try read() }
    public func setDisabled(_ disabled: Bool) throws { try write(disabled) }
}
