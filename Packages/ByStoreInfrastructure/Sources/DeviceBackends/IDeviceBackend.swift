import ByStoreDomain

/// The selected product's identity comes from M10's admitted native assembly.
/// Local link evidence alone never supplies a qualified capability.
struct IDeviceBackend: Sendable {
    let selection: MinimuxerSelection

    init(
        revision: DeviceBackendRevision,
        artifact: SHA256Digest,
        session: NativeSessionBinding,
        generations: ContextGenerations,
        servicePort: any DeviceConnectivityPort,
        current: @escaping MinimuxerSelection.ReadOwner,
        qualification: @escaping MinimuxerSelection.ReadQualification,
        drain: @escaping MinimuxerSelection.Drain
    ) throws {
        self.selection = try MinimuxerSelection(
            preference: .idevice, revision: revision, artifact: artifact,
            session: session, generations: generations, servicePort: servicePort,
            current: current, qualification: qualification, drain: drain
        )
    }
}
