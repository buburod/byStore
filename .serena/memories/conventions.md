# byStore Domain and test conventions

- Domain contracts are pure, immutable, strongly typed and Sendable; avoid infrastructure, UI, database, Security.framework and native imports.
- Reuse established Scope/ContextGenerations, IDs, Failure, monotonic deadlines, cancellation, SessionLease, protected references/leases and OperationEffectIntent. Do not introduce parallel shared contracts.
- Validate untrusted IDs, strings, collections, revisions and scope at constructors/boundaries; return deterministic typed failures.
- Keep credentials and private key bytes out of ordinary Domain DTOs, Codable payloads, logs, descriptions and observation snapshots. Carry opaque protected references/leases; redact diagnostic representations.
- Owner and generation binding must remain explicit; mutation intent is attempt/effect-bound, stale revisions fail before effect, and partial/unknown outcomes require observation/reconciliation.
- Use synthetic XCTest fixtures and independently conforming fakes. Tests establish contract behavior only, not live Apple services, devices, Keychain, or native signing.
