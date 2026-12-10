import SwiftUI
import ByStoreDomain

struct IdentityView: View {
    @StateObject private var model: IdentityPresentationModel

    init(
        dependencies: IdentityPresentationDependencies,
        request: IdentityPresentationRequest
    ) {
        _model = StateObject(
            wrappedValue: IdentityPresentationModel(dependencies: dependencies, request: request)
        )
    }

    var body: some View {
        let refreshAction = model.refreshAction()
        Form {
            Section("Signing identities") {
                Text(model.statusMessage)
                    .font(.footnote)
                    .accessibilityIdentifier("identity-inventory-status")

                if model.inventory.isEmpty && model.isLoading {
                    ProgressView("Loading identities")
                        .accessibilityIdentifier("identity-inventory-progress")
                }

                ForEach(model.inventory.indices, id: \.self) { index in
                    let reference = model.inventory[index]
                    Button("Inspect identity \(index + 1)") {
                        _ = model.inspectAction(for: reference)()
                    }
                    .disabled(model.isLoading || !model.canSelectFromInventory)
                    .accessibilityHint("Loads the exact identity revision from the current owner inventory.")
                    .accessibilityIdentifier("identity-inventory-select-\(index)")
                }

                if model.canLoadMore {
                    Button("Load next identity page") {
                        Task { await model.loadNextPage() }
                    }
                    .accessibilityIdentifier("identity-inventory-next-page")
                }

                Button("Refresh identity inventory", action: { _ = refreshAction() })
                    .disabled(model.isLoading)
                    .accessibilityIdentifier("identity-inventory-refresh")
            }

            Section("Identity report") {
                Text(model.statusMessage)
                    .font(.footnote)
                    .accessibilityIdentifier("identity-inspection-status")

                if let report = model.report {
                    certificateSection(report)
                    keySection(report)
                    trustSection(report)

                    Button(
                        "Select for a later operation",
                        action: model.selectionAction(for: report)
                    )
                    .disabled(!model.isCurrentReportSelectable)
                    .accessibilityHint(
                        "Creates a local exact selection candidate only. M06 must revalidate before any key use."
                    )
                    .accessibilityIdentifier("identity-select-candidate")

                    if let message = model.selectionMessage {
                        Text(message)
                            .font(.footnote)
                            .accessibilityIdentifier("identity-selection-status")
                    }
                } else if model.isLoading {
                    ProgressView("Inspecting identity")
                        .accessibilityIdentifier("identity-inspection-progress")
                }

                if let selected = model.selectedReference {
                    Text("Selected owner revision \(selected.identityRevision.rawValue)")
                        .font(.caption)
                        .accessibilityIdentifier("identity-selected-revision")
                }
            }

            Section("Protected operations") {
                Text("Private key material is never displayed, copied, logged, or placed in accessibility text by this screen.")
                    .font(.footnote)

                unavailableAction(
                    title: "Revoke identity",
                    identifier: "identity-revoke-unavailable",
                    reason: "Unavailable: no accepted exact revocation precondition source is composed into this screen."
                )
                unavailableAction(
                    title: "Import protected identity",
                    identifier: "identity-import-unavailable",
                    reason: "Unavailable: a protected file-input issuer and M06 import authorization path are not composed."
                )
                unavailableAction(
                    title: "Export protected identity",
                    identifier: "identity-export-unavailable",
                    reason: "Unavailable: protected export consent and the owner-controlled handoff path are not composed."
                )
                unavailableAction(
                    title: "Copy private key",
                    identifier: "identity-key-copy-unavailable",
                    reason: "Unavailable: no accepted key-copy operation or exact consent boundary exists."
                )
            }
        }
        .navigationTitle("Signing identity")
        .navigationBarTitleDisplayMode(.inline)
        .task { await model.appear() }
        .onDisappear { model.disappear() }
        .accessibilityIdentifier("identity-detail-screen")
    }

    @ViewBuilder
    private func certificateSection(_ report: IdentityReport) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Public certificate").font(.headline)
            if let subject = report.certificate.subject?.rawValue {
                valueRow("Subject", subject, identifier: "identity-certificate-subject")
            }
            if let issuer = report.certificate.issuer?.rawValue {
                valueRow("Issuer", issuer, identifier: "identity-certificate-issuer")
            }
            valueRow(
                "Valid until",
                report.certificate.validity.notAfter.formatted(date: .abbreviated, time: .omitted),
                identifier: "identity-certificate-expiry"
            )
            Text("A public certificate is not, by itself, a usable signing identity.")
                .font(.footnote)
                .foregroundColor(.secondary)
        }
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder
    private func keySection(_ report: IdentityReport) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Signing key").font(.headline)
            valueRow("Key availability", keyAvailability(report.keyAvailability), identifier: "identity-key-availability")
            valueRow("Certificate match", correspondence(report.keyCorrespondence), identifier: "identity-key-correspondence")
            valueRow("Lifecycle", lifecycle(report.lifecycleStatus), identifier: "identity-lifecycle")
            Text("The report does not expose a private key, key reference, or key fingerprint.")
                .font(.footnote)
                .foregroundColor(.secondary)
        }
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder
    private func trustSection(_ report: IdentityReport) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Trust and revocation").font(.headline)
            valueRow("Issuer trust", issuerTrust(report.certificate.issuerTrust), identifier: "identity-issuer-trust")
            valueRow("Revocation status", revocation(report.certificate.revocation.status), identifier: "identity-revocation-status")
            if let observedAt = report.certificate.revocation.observedAt {
                valueRow(
                    "Revocation evidence observed",
                    observedAt.formatted(date: .abbreviated, time: .shortened),
                    identifier: "identity-revocation-observed-at"
                )
            }
        }
        .accessibilityElement(children: .contain)
    }

    private func valueRow(_ title: String, _ value: String, identifier: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title)
            Spacer(minLength: 12)
            Text(value)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.trailing)
                .accessibilityIdentifier(identifier)
        }
    }

    private func unavailableAction(title: String, identifier: String, reason: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Button(title) {}
                .disabled(true)
                .accessibilityIdentifier(identifier)
            Text(reason)
                .font(.caption)
                .foregroundColor(.secondary)
                .accessibilityIdentifier("\(identifier)-reason")
        }
        .accessibilityElement(children: .contain)
    }

    private func keyAvailability(_ value: IdentityKeyAvailability) -> String {
        switch value {
        case .available: "Available according to the owner report"
        case .missing: "Missing; signing is unavailable"
        case .locked: "Locked; signing is unavailable"
        case .unknown: "Unknown; refresh the owner report"
        }
    }

    private func correspondence(_ value: IdentityKeyCorrespondence) -> String {
        switch value {
        case .verified: "Verified by the owner"
        case .mismatch: "Mismatch; signing is unavailable"
        case .unknown: "Unknown; signing is unavailable"
        }
    }

    private func lifecycle(_ value: IdentityLifecycleStatus) -> String {
        switch value {
        case .active: "Active"
        case .retainedLocalOnly: "Retained for local use only"
        case .unavailable: "Unavailable"
        case .revoked: "Revoked"
        case .expired: "Expired"
        case .deleted: "Deleted"
        case .unknown: "Unknown"
        }
    }

    private func issuerTrust(_ value: IdentityIssuerTrust) -> String {
        switch value {
        case .trusted: "Trusted according to the owner report"
        case .untrusted: "Untrusted; signing is unavailable"
        case .unknown: "Unknown; signing is unavailable"
        }
    }

    private func revocation(_ value: CertificateRevocationStatus) -> String {
        switch value {
        case .good: "Good according to available owner evidence"
        case .revoked: "Revoked; do not use"
        case .unknown: "Unknown; do not treat as clear"
        case .unavailable: "Unavailable; retry owner inspection"
        }
    }
}
