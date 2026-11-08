/// Transient, non-secret decision rendezvous shared by account and device workflows.
/// Implementations bind the wait to the request's monotonic deadline and foreground interaction policy.
/// The requesting owner validates and atomically consumes the answer against its live attempt after this call.
public protocol DecisionPort: Sendable {
    func request(_ request: DecisionRequest, interaction: InteractionPolicy) async throws -> DecisionAnswer
}
