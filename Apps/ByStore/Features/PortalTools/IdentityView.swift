import SwiftUI
import UniformTypeIdentifiers
import ByStoreDomain
import ByStoreWorkflows

struct IdentityView: View {
    @StateObject private var model: IdentityPresentationModel
    @Environment(\.scenePhase) private var scenePhase
    private let request: IdentityPresentationRequest

    init(
        dependencies: IdentityPresentationDependencies,
        request: IdentityPresentationRequest
    ) {
        self.request = request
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

                if model.inventory.isEmpty && model.phase == .listed {
                    Text("No signing identities in this scope.").foregroundColor(.secondary)
                }

                ForEach(Array(model.inventory.enumerated()), id: \.element.identityID) { index, reference in
                    let inspect = model.inspectAction(for: reference)
                    Button {
                        _ = inspect()
                    } label: {
                        HStack {
                            Text("Inspect identity \(index + 1)")
                            if reference == model.selectedReference {
                                Spacer()
                                Image(systemName: "checkmark").accessibilityLabel("Selected")
                            }
                        }
                    }
                    .disabled(model.isLoading || !model.canSelectFromInventory)
                    .accessibilityHint("Loads the exact identity revision from the owner inventory.")
                    .accessibilityIdentifier("identity-inventory-select-\(index)")
                }

                if model.canLoadMore {
                    Button("Load next identity page", action: model.paginationAction())
                        .accessibilityIdentifier("identity-inventory-next-page")
                }

                Button("Refresh identity inventory", action: { _ = refreshAction() })
                    .disabled(model.isLoading)
                    .accessibilityIdentifier("identity-inventory-refresh")
            }

            if !model.discoveredCertificates.isEmpty {
                Section("Public certificates observed by the Portal") {
                    ForEach(model.discoveredCertificates, id: \.portalCertificate.key) { certificate in
                        VStack(alignment: .leading) {
                            if let id = certificate.portalCertificate.certificateID {
                                Text("Fingerprint ending in " + identityCertificateLabel(id))
                            } else {
                                Text("Public certificate")
                            }
                            Text(certificate.exactIdentityIDs.isEmpty ? "No linked signing identity" : "Linked to an identity in this scope")
                                .font(.footnote).foregroundColor(.secondary)
                        }
                    }
                }
            }

            Section("Identity report") {
                Text(model.statusMessage)
                    .font(.footnote)
                    .accessibilityIdentifier("identity-inspection-status")

                if let report = model.report {
                    if !model.isCurrentReport {
                        Text("Previous owner report").font(.caption).foregroundColor(.secondary)
                    }
                    certificateSection(report)
                    keySection(report)
                    trustSection(report)
                    if let checked = model.currentCertificateStatus {
                        currentStatus(checked)
                    } else if let previous = model.certificateStatus, previous.revocation.identity.identityID == report.identityID {
                        Text("Previous certificate status check").font(.caption).foregroundColor(.secondary)
                        currentStatus(previous)
                    }
                    if let failure = model.statusReadFailure {
                        Text(failure == .unavailable ? "Current revocation evidence is unavailable." : failure.message)
                            .font(.footnote).foregroundColor(.secondary)
                    }
                    if let transfer = model.keyTransfer { keyPolicy(transfer) }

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

            if let presentation = model.inputPresentation {
                IdentityProtectedInputView(presentation: presentation, onImport: { file, password in
                    model.submitImport(presentation, file: file, password: password)
                }, onTransfer: { password in
                    model.submitTransfer(presentation, password: password)
                }, onFileFailure: {
                    model.rejectFileSelection(presentation)
                }, onCancel: {
                    model.cancelInput(presentation)
                })
                .id(presentation.id)
            }

            Section("Protected operations") {
                operationButton(.revoke)
                if model.canReconcileRevocation {
                    if let certificate = model.pendingRevocationCertificateLabel {
                        Text("Original revocation · fingerprint ending in " + certificate)
                            .font(.footnote).foregroundColor(.secondary)
                    }
                    operationButton(.reconcileRevocation)
                }
                operationButton(.importIdentity)
                operationButton(.export)
                operationButton(.keyCopy)
                if model.keyTransfer?.policy == .exportable { operationButton(.disableExport) }
                else if model.keyTransfer != nil { operationButton(.enableExport) }

                if let action = model.action, let status = model.actionStatus {
                    VStack(alignment: .leading, spacing: 4) {
                        if model.isActing && status != .awaitingInput { ProgressView() }
                        Text(action.title).font(.headline)
                        Text(status.message).font(.footnote)
                        if status == .unavailable && action == .revoke {
                            Text("Certificate reads remain available when the Portal cannot establish revocation eligibility.")
                                .font(.footnote).foregroundColor(.secondary)
                        }
                    }
                    .accessibilityIdentifier("identity-operation-status")
                }
            }
        }
        .navigationTitle("Signing identity")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: request) {
            model.updateRequest(request)
            if scenePhase == .active { await model.appear() }
        }
        .onChange(of: scenePhase) { phase in
            if phase == .active {
                Task { await model.appear() }
            } else {
                model.disappear()
            }
        }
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
            valueRow("Fingerprint suffix", identityCertificateLabel(report.certificate.certificateID),
                     identifier: "identity-certificate-fingerprint")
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

    private func operationButton(_ action: IdentityAction) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Button(action.title, role: action == .revoke ? .destructive : nil, action: model.actionHandler(action))
                .disabled(!model.canStart(action))
                .accessibilityIdentifier("identity-operation-" + action.id)
            if let reason = model.actionUnavailableReason(action) {
                Text(reason).font(.caption).foregroundColor(.secondary)
            }
        }
    }

    private func currentStatus(_ snapshot: CertificateStatusSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            valueRow("Certificate validity", temporalValidity(snapshot.expiration.result), identifier: "identity-checked-validity")
            valueRow("Checked revocation status", revocation(snapshot.revocation.status), identifier: "identity-checked-revocation")
            if let action = snapshot.revocation.nextAction {
                Text(statusGuidance(action)).font(.footnote).foregroundColor(.secondary)
            }
        }
    }

    private func keyPolicy(_ report: IdentityKeyTransferReport) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if let local = report.localLifecycle {
                valueRow("Local owner lifecycle", lifecycle(local), identifier: "identity-local-lifecycle")
            }
            valueRow("Owner export policy", exportPolicy(report.policy), identifier: "identity-export-policy")
            valueRow("Protected transfer", keyState(report.keyState), identifier: "identity-export-key-state")
        }
    }

    private func temporalValidity(_ value: CertificateTemporalValidity) -> String {
        switch value {
        case .valid: "Within the certificate validity period"
        case .notYetValid: "Not yet valid"
        case .expired: "Expired"
        }
    }

    private func statusGuidance(_ value: CertificateStatusNextAction) -> String {
        switch value {
        case .inspectIdentity: "Inspect this identity for current key and certificate evidence."
        case .replaceCertificate: "Ask the identity owner to replace the certificate."
        case .retryWhenAvailable: "Check again when revocation evidence is available."
        }
    }

    private func exportPolicy(_ value: IdentityKeyExportability) -> String {
        switch value {
        case .unestablished: "Owner has not authorized export"
        case .nonExportable: "Owner has disallowed export"
        case .exportable: "Owner allows export with separate consent"
        }
    }

    private func keyState(_ value: IdentityKeyTransferReport.KeyState) -> String {
        switch value {
        case .transferable: "Supported by the owner’s protected transfer mechanism"
        case .intrinsicallyUnsupported: "This key cannot be exported by the protected transfer mechanism"
        case .missing: "Private key missing"
        case .unavailable: "Current key capability could not be established"
        case .ineligibleLifecycle: "The current identity lifecycle does not permit transfer"
        }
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


/// Password state is scoped to one input and removed before the scene presents owner consent.
private struct IdentityProtectedInputView: View {
    let presentation: IdentityInputPresentation
    let onImport: (URL, String?) -> Void
    let onTransfer: (String) -> Void
    let onFileFailure: () -> Void
    let onCancel: () -> Void

    @State private var password = ""
    @State private var file: URL?
    @State private var choosingFile = false

    private var importing: Bool { presentation.action == .importIdentity }

    var body: some View {
        Section(presentation.action.title) {
            if importing {
                Button(file == nil ? "Select PKCS#12 file" : "Choose another PKCS#12 file") {
                    file = nil
                    password = ""
                    choosingFile = true
                }
                .accessibilityIdentifier("identity-import-file")
                if file != nil { Text("File selected").foregroundColor(.secondary) }
            }
            SecureField(importing ? "File password" : "Protection password", text: $password)
                .textContentType(.password)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled(true)
                .disabled(importing && file == nil)
                .accessibilityIdentifier("identity-protected-password")
            Button(importing ? "Continue with password" : "Continue to owner approval") {
                let submitted = password
                password = ""
                if importing, let file {
                    self.file = nil
                    onImport(file, submitted)
                } else if !importing {
                    onTransfer(submitted)
                }
            }
            .disabled(password.isEmpty || (importing && file == nil))
            if importing {
                Button("Import without a password") {
                    guard let file else { return }
                    self.file = nil
                    password = ""
                    onImport(file, nil)
                }
                .disabled(file == nil)
            }
            Button("Cancel", role: .cancel, action: onCancel)
        }
        .fileImporter(isPresented: $choosingFile, allowedContentTypes: [.pkcs12]) { result in
            switch result {
            case .success(let url): file = url
            case .failure(let error):
                if (error as? CocoaError)?.code == .userCancelled { onCancel() }
                else { onFileFailure() }
            }
        }
        .onDisappear {
            password = ""
            file = nil
        }
        .accessibilityIdentifier("identity-protected-input")
    }
}
