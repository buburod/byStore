import SwiftUI
import UniformTypeIdentifiers
import ByStoreDomain

struct DeviceSetupView: View {
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var model: DeviceSetupModel
    @State private var picker: DeviceSetupRequest?
    @State private var routeEditor: RouteEditorIdentity?

    init(access: DeviceSetupAccess, scene: @escaping @MainActor () -> IdentityDecisionScene?) {
        _model = StateObject(wrappedValue: DeviceSetupModel(access: access, scene: scene))
    }

    var body: some View {
        List {
            if let issue = model.issue {
                Text(issue.guidance).accessibilityAddTraits(.updatesFrequently)
            }
            if let notice = model.notice {
                Text(notice.rawValue).accessibilityAddTraits(.updatesFrequently)
            }
            if model.pending != nil {
                Button("Verify Earlier Change") { model.reconcile() }
                    .disabled(model.busy)
                    .accessibilityIdentifier("device-setup-reconcile")
            } else {
                if let target = model.target {
                    connectionSettings(target)
                    TimelineView(.periodic(from: .now, by: 1)) { _ in
                        observations(target)
                        pairingTools(target)
                    }
                }
                Button("Refresh Device Checks") { model.refresh() }
                    .disabled(model.busy)
                    .accessibilityIdentifier("device-setup-refresh")
            }
            if let prompts = model.pairingPrompts {
                DeviceSetupPINFields(prompts: prompts) { model.stop() }
            }
            if model.busy { ProgressView("Waiting for the device owner") }
        }
        .navigationTitle("Device Setup")
        .accessibilityIdentifier("device-setup")
        .background {
            if let picker {
                DeviceSetupFilePicker(ticket: picker) { result in
                    guard self.picker == picker else { return }
                    switch result {
                    case .success(let url): model.inspectFile(url, for: picker)
                    case .failure(let error):
                        model.cancelFileSelection(picker)
                        if (error as? CocoaError)?.code != .userCancelled { model.report(.invalidPairingFile) }
                    }
                    self.picker = nil
                }
                .id(picker.context.operation.operationID)
            }
        }
        .sheet(item: $routeEditor) { item in
            DeviceSetupRouteEditor(target: item.target) { path in
                model.applyRoute(path, expected: item.target)
                routeEditor = nil
            }
        }
        .task(id: scenePhase) {
            if scenePhase == .active { model.refresh() }
            else { stop() }
        }
        .onDisappear { stop() }
    }

    private func stop() {
        routeEditor = nil
        picker = nil
        model.stop()
    }

    private func connectionSettings(_ target: DeviceSetupTarget) -> some View {
        Section("Selected Connection") {
            row("Route", routeTitle(target.path.kind))
            row("Backend", backendTitle(target.path.backend))
            row("Protocol", protocolTitle(target.path.protocolKind))
            row("Endpoint", target.path.addressOverride == nil ? "Owner default" : "Explicit address override")
            if target.path.protocolKind == .remotePairing {
                row("Remote Pairing port", target.path.remotePairingPort == nil ? "Owner-selected port" : "Explicit port override")
            }
            Button("Edit Route and Backend") { routeEditor = RouteEditorIdentity(target: target) }
                .disabled(model.busy)
        }
    }

    @ViewBuilder
    private func observations(_ target: DeviceSetupTarget) -> some View {
        let report = model.currentObservation
        Section("Pairing Record") {
            row("Availability", recordTitle(report))
            if report?.record?.status == .unverified {
                Text("Verify the live device before using this record.").font(.footnote)
            }
        }
        Section("Connection and Operation Checks") {
            ForEach(ReadinessFactName.allCases, id: \.self) { name in
                let value = report?.fact(name, at: model.now) ?? (model.observation == nil ? .unknown : .stale)
                row(factTitle(name), factStatus(value))
            }
            if report?.operationChecksSatisfied(at: model.now) == true {
                Text("Current checks are satisfied for the requested operation. The owner checks again at admission.")
                    .accessibilityIdentifier("device-setup-operation-observed")
            }
        }
        Section("Backend Capability") {
            row(capabilityTitle(target.primaryCapability), capabilityStatus(report?.capability(target.primaryCapability, at: model.now)))
            ForEach([DeviceCapability.recordImport, .pairActive, .pairPassive].filter { $0 != target.primaryCapability },
                    id: \.self) { capability in
                row(capabilityTitle(capability), capabilityStatus(report?.capability(capability, at: model.now)))
            }
        }
        Section("VPN and Proxy Diagnostics") {
            Text((report?.vpn ?? .unobserved).title)
            Text(report?.proxy.title ?? "Proxy status is unknown")
            if target.path.kind == .localNetwork {
                if report?.vpn == .canOpenSetup {
                    Button("Open LocalDevVPN Setup") { model.openVPNSetup() }
                        .disabled(model.busy)
                }
                Text("Keep using LocalDevVPN if you already have it. For WireGuard, connect to Wi-Fi and enable the compatibility proxy in byStore.")
                Text("Create a tunnel from scratch in WireGuard and generate its key pair. Copy its Public Key for byStore setup, then add a peer in WireGuard with byStore’s public key and local settings.")
                    .font(.footnote)
                Text("Activate the WireGuard tunnel and return here to check pairing and the requested service.")
                    .font(.footnote)
            }
            Text("Return here to check the selected device service after changing the connection.")
                .font(.footnote)
        }
    }

    @ViewBuilder
    private func pairingTools(_ target: DeviceSetupTarget) -> some View {
        Section("Import Pairing File") {
            Button("Choose Pairing File") { picker = model.chooseFile() }
                .disabled(!model.canUse(.recordImport))
            if let review = model.fileReview {
                Text("The file passed the owner’s input checks. Save it for the selected device?")
                Button("Save Pairing File") { model.confirmImport(review) }.disabled(!model.canUse(.recordImport))
                Button("Cancel Import", role: .cancel) { model.clearReviews() }
            }
        }
        if target.path.protocolKind == .remotePairing {
            Section("Wireless Pairing Client") {
                Button("Find Devices with Bonjour") { model.discover() }
                    .disabled(target.path.kind != .localNetwork || !model.canUse(.discovery))
                ForEach(model.currentObservation == nil ? [] : model.discoveries, id: \.id) { candidate in
                    Button { model.reviewWireless(candidate, role: .active) } label: {
                        Text(verbatim: candidate.displayName ?? "Discovered device")
                    }
                    .disabled(!model.canUse(.pairActive))
                }
            }
            Section("Wireless Pairing Listener") {
                ForEach(model.currentObservation?.listeners ?? [], id: \.id) { listener in
                    Button { model.reviewWireless(listener, role: .passive) } label: {
                        Text(verbatim: listener.displayName ?? "Owner-selected interface")
                    }
                    .disabled(!model.canUse(.pairPassive))
                }
            }
        }
        if let review = model.wirelessReview {
            Section("Confirm Wireless Pairing") {
                Text(verbatim: review.candidate.displayName ?? "Selected endpoint")
                Text(review.role == .active ? "Connect to the selected device" : "Listen on the selected interface")
                Button("Continue Pairing") { model.confirmWireless(review) }
                    .disabled(!model.canUse(review.role == .active ? .pairActive : .pairPassive))
                Button("Cancel Pairing", role: .cancel) { model.clearReviews() }
            }
        }
    }

    private func row(_ title: String, _ detail: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
            Text(detail).font(.footnote).foregroundColor(.secondary)
        }
        .accessibilityElement(children: .combine)
    }

    private func recordTitle(_ report: DeviceSetupDiagnostics?) -> String {
        guard let report else { return "Unknown" }
        switch report.record?.status {
        case .unverified: return "Stored. Live authentication is pending."
        case .authenticated: return "Stored and previously authenticated"
        case .inactive: return "Stored but inactive"
        case .invalid: return "Invalid. Choose the correct file for this device."
        case nil: return "No record reported for this protocol"
        }
    }

    private func factStatus(_ value: DeviceSetupFactDisplay) -> String {
        switch value {
        case .unknown: return "Unknown"
        case .stale: return "Expired. Refresh device checks."
        case .observed: return "Observed"
        case .notApplicable(.remoteRoute): return "Not required for the remote route"
        case .notApplicable(.externalConfiguration): return "Managed outside byStore"
        case .notApplicable(.featureNotRequired): return "Not required for this check"
        case .unavailable(.staleGeneration): return "The connection changed. Refresh device checks."
        case .unavailable(.deadlineExceeded): return "The check timed out. Verify the device route and refresh."
        case .unavailable(.integrityFailure): return "The expected device could not be verified. Check its pairing record."
        case .unavailable: return "Unavailable. Check the selected route and service."
        }
    }

    private func capabilityStatus(_ status: CapabilityStatus?) -> String {
        switch status {
        case .qualified: return "Qualified for this backend, protocol and route"
        case .sourceAvailable: return "Adapter source available. Device qualification is pending."
        case .qualificationPending(let gates):
            return "Qualification pending. " + gates.sorted { $0.rawValue < $1.rawValue }.map(gateTitle).joined(separator: ", ")
        case .unsupported(.unsupportedProtocol): return "Unsupported protocol. Choose an approved protocol."
        case .unsupported(.unsupportedOS): return "Unsupported device OS for this capability."
        case .unsupported(.missingService): return "Required service is unavailable on this route."
        case .unsupported(.staleEvidence): return "Qualification evidence expired. Refresh device checks."
        case .unsupported(.noAdapter): return "Adapter unavailable for the selected backend."
        case .unsupported(.notQualified): return "Backend qualification is required for this capability."
        case .temporarilyUnavailable: return "Temporarily unavailable. Verify the route and service."
        case nil: return "Unknown or expired"
        }
    }

    private func capabilityTitle(_ capability: DeviceCapability) -> String {
        switch capability {
        case .recordImport: "Pairing file import"
        case .pairActive: "Wireless client"
        case .pairPassive: "Wireless listener"
        case .diagnostics: "Device diagnostics"
        case .heartbeat: "Device heartbeat"
        case .ipaInstall, .bundleInstall: "App installation"
        case .profileInstall: "Profile installation"
        case .debugLaunch, .debugAttach: "Debug service"
        default: "Requested capability"
        }
    }

    private func gateTitle(_ gate: CapabilityQualificationGate) -> String {
        switch gate {
        case .sourceReview: "source review"
        case .artifactProvenance: "artifact provenance"
        case .abiOwnership: "adapter ownership"
        case .peerAuthentication: "peer authentication"
        case .serviceCompletion: "service completion"
        case .readback: "readback"
        case .deviceRuntime: "device execution"
        }
    }

    private func factTitle(_ name: ReadinessFactName) -> String {
        switch name {
        case .vpnConfigured: "VPN configuration"
        case .vpnConnected: "VPN connection"
        case .deviceRoute: "Device route"
        case .pairingRecord: "Pairing record"
        case .authenticatedProtocol: "Live device authentication"
        case .requiredService: "Required service"
        case .operationPrerequisites: "Operation prerequisites"
        }
    }
}

private struct RouteEditorIdentity: Identifiable {
    let target: DeviceSetupTarget
    var id: DeviceSetupTarget { target }
}

private struct DeviceSetupRouteEditor: View {
    @Environment(\.dismiss) private var dismiss
    let target: DeviceSetupTarget
    let save: (DeviceSetupPath) -> Void
    @State private var route: DeviceRouteKind
    @State private var backend: M10GatewayBackendPreference
    @State private var protocolKind: PairingProtocol
    @State private var address: String
    @State private var port: String
    @State private var invalid = false

    init(target: DeviceSetupTarget, save: @escaping (DeviceSetupPath) -> Void) {
        self.target = target
        self.save = save
        _route = State(initialValue: target.path.kind == .usb ? .localNetwork : target.path.kind)
        _backend = State(initialValue: target.path.backend)
        _protocolKind = State(initialValue: target.path.protocolKind)
        _address = State(initialValue: target.path.addressOverride?.value ?? "")
        _port = State(initialValue: target.path.remotePairingPort.map(String.init) ?? "")
    }

    var body: some View {
        NavigationView {
            Form {
                Picker("Route", selection: $route) {
                    ForEach([DeviceRouteKind.localNetwork, .remote], id: \.self) { Text(routeTitle($0)).tag($0) }
                }
                Picker("Backend", selection: $backend) {
                    ForEach(M10GatewayBackendPreference.allCases, id: \.self) { Text(backendTitle($0)).tag($0) }
                }
                Picker("Protocol", selection: $protocolKind) {
                    ForEach(PairingProtocol.allCases, id: \.self) { Text(protocolTitle($0)).tag($0) }
                }
                TextField("Optional IP address override", text: $address)
                    .textInputAutocapitalization(.never).disableAutocorrection(true).privacySensitive()
                if protocolKind == .remotePairing {
                    TextField("Optional Remote Pairing port", text: $port).keyboardType(.numberPad)
                }
                Text("The device owner checks the selected route and backend when applying these settings.")
                    .font(.footnote)
                if invalid { Text(DeviceSetupIssue.invalidRoute.guidance) }
                Button("Apply Selection") {
                    do {
                        let path = try DeviceSetupPath(kind: route, backend: backend, protocolKind: protocolKind,
                                                       address: address,
                                                       remotePairingPort: protocolKind == .remotePairing ? port : "",
                                                       allowsIPv6: target.acceptsIPv6)
                        if path == target.path { dismiss() }
                        else { save(path) }
                    } catch { invalid = true }
                }
            }
            .navigationTitle("Route and Backend")
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
        }
        .navigationViewStyle(.stack)
    }
}

private struct DeviceSetupFilePicker: View {
    let ticket: DeviceSetupRequest
    let completion: (Result<URL, any Error>) -> Void
    @State private var choosing = false

    var body: some View {
        Color.clear.frame(width: 0, height: 0)
            .fileImporter(isPresented: $choosing, allowedContentTypes: [.data], onCompletion: completion)
            .task(id: ticket.context.operation.operationID) { choosing = true }
            .accessibilityHidden(true)
    }
}

private struct DeviceSetupPINFields: View {
    @ObservedObject var prompts: DeviceSetupPairingPrompts
    let cancel: () -> Void
    @State private var digits = ""

    var body: some View {
        if let prompt = prompts.prompt {
            Section(prompt.passive ? "Pairing Listener PIN" : "Enter Device PIN") {
                if prompt.passive {
                    TimelineView(.periodic(from: .now, by: 1)) { _ in
                        if let pin = prompts.passiveCode(for: prompt.id) {
                            Text(verbatim: pin).font(.title2.monospaced()).privacySensitive()
                        }
                    }
                } else {
                    SecureField("Six-digit pairing PIN", text: Binding(
                        get: { digits }, set: { if $0.utf8.count <= 6, prompts.prompt?.id == prompt.id { digits = $0 } }
                    ))
                    .keyboardType(.numberPad).privacySensitive()
                    if prompts.problem != nil { Text("Enter the six digits displayed on the selected device.") }
                    Button("Send PIN") {
                        let submitted = digits
                        digits = ""
                        prompts.submit(submitted, promptID: prompt.id)
                    }
                    .disabled(digits.isEmpty)
                }
                Button("Cancel Wireless Pairing", role: .cancel) {
                    digits = ""
                    cancel()
                }
            }
            .onChange(of: prompts.prompt?.id) { _ in digits = "" }
            .onDisappear { digits = "" }
        }
    }
}

private func routeTitle(_ route: DeviceRouteKind) -> String {
    switch route {
    case .usb: "USB"
    case .localNetwork: "Local network"
    case .remote: "Remote server"
    }
}

private func backendTitle(_ backend: M10GatewayBackendPreference) -> String {
    switch backend {
    case .idevice: "IDevice"
    case .libimobiledevice: "libimobiledevice"
    }
}

private func protocolTitle(_ kind: PairingProtocol) -> String {
    switch kind {
    case .lockdown: "Lockdown"
    case .remotePairing: "Remote Pairing"
    }
}
