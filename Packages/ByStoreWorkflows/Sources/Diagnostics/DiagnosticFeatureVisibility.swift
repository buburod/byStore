import ByStoreDomain

/// Runtime visibility of ordinary developer options from the admitted M18 configuration.
/// Build capabilities and permission to perform an operation are independent owner decisions.
public struct DiagnosticFeatureVisibility: Sendable {
    public let showsDeveloperOptions: Bool

    public init(configuration: M18GlobalConfiguration) {
        showsDeveloperOptions = configuration.isDebugModeEnabled
    }

    /// Three upward swipes, each within 400 ms of the preceding swipe, request a settings review.
    /// The caller recognizes the native three-finger gesture and owns the scene lifetime.
    public struct Gesture: Sendable {
        private static let maximumGapNanoseconds: UInt64 = 400_000_000
        private var previousSwipe: MonotonicInstant?
        private var swipeCount = 0

        public init() {}

        public mutating func recordSwipe(at instant: MonotonicInstant) -> Bool {
            if let previousSwipe, instant >= previousSwipe,
               instant.uptimeNanoseconds - previousSwipe.uptimeNanoseconds < Self.maximumGapNanoseconds {
                swipeCount += 1
            } else {
                swipeCount = 1
            }
            if swipeCount == 3 {
                self = Self()
                return true
            }
            previousSwipe = instant
            return false
        }
    }
}
