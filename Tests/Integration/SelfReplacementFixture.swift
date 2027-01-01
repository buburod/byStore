@_spi(PrivateStore) @_spi(PortalTransport) import ByStoreDomain
@_spi(PrivateStore) @testable import ByStoreInfrastructure
@_spi(PrivateStore) @testable import ByStoreWorkflows
import CryptoKit
import Foundation
import XCTest

typealias SelfFlow = SelfInstallAndSelfUpdate

func withSelfReplacement(_ mode: SelfReplacementFixture.Mode = .success, kind: OperationKind = .selfUpdate,
    _ body: (SelfReplacementFixture) async throws -> Void) async throws {
    try await withSourcePipeline(kind:kind,useCatalogRelease:kind == .selfUpdate) { f in
        let fixture=try SelfReplacementFixture(f,mode:mode)
        try await body(fixture)
    }
}

final class SelfReplacementFixture: @unchecked Sendable, MonotonicClock {
    enum Mode {case success, oldBinary, identityChanged, storageChanged, metadataSaveFailure, metadataUnknownSave,
        corruptMetadata, incomplete, cancelAfterPin, changedLaunchDuringSuspend, wrongReferences,
        commitRollback, commitUnknown, withoutRecoveryApproval, deadlineAfterPin, staleAtCommit}
    let f: SourcePipelineFixture
    let mode: Mode
    let rootID: UUID
    let source = SelfMetadataSource()
    let files: ProtectedFileStore
    let request: SelfFlow.Request
    private let lock=NSLock()
    private var launchValue: SelfFlow.Launch
    private var tick: UInt64=10
    private var notes: [String]=[]
    var events:[String]{lock.withLock{notes}}
    func note(_ s:String){lock.withLock{notes.append(s)}}
    func now()->MonotonicInstant{lock.withLock{.init(uptimeNanoseconds:tick)}}
    func expireOriginal(){lock.withLock{tick=f.material.deadline.instant.uptimeNanoseconds+1}}
    var freshDeadline:MonotonicDeadline{.init(instant:.init(uptimeNanoseconds:now().uptimeNanoseconds+10_000_000_000))}
    var launch:SelfFlow.Launch{lock.withLock{launchValue}}

    init(_ f:SourcePipelineFixture,mode:Mode) throws {
        self.f=f;self.mode=mode;rootID=UUID()
        files=ProtectedFileStore(rootURL:f.material.base.root.appendingPathComponent("self-handoff"),
            installationID:f.material.base.installation,sourceAccess:source,clock:f.material.clock)
        let location=try Self.digest("private-running-bundle-location")
        let storage=try Self.digest(f.material.base.installation.rawValue.uuidString+f.material.schema.id.rawValue.uuidString)
        let launch=SelfFlow.Launch(incarnation:UUID(),application:f.material.installed,bundleLocation:location,storageBinding:storage)
        launchValue=launch
        let full=try FullInstallation.Request(command:f.plan.kind == .selfUpdate ? .selfUpdate : .install,
            selection:f.selection,operation:f.plan,attempt:f.material.operation.attemptID,acquisition:f.acquisition,
            journal:f.initial,originalBundleID:f.material.manifest.originalMainBundleID)
        request=try .init(installation:full,prior:f.before,launch:launch)
    }

    func newLaunch(changedPath:Bool=true) throws {
        let old=launch
        let value=try SelfFlow.Launch(incarnation:UUID(),application:old.application,
            bundleLocation:changedPath ? Self.digest("private-new-bundle-location") : old.bundleLocation,
            storageBinding:mode == .storageChanged ? Self.digest("different-private-store") : old.storageBinding)
        lock.withLock{launchValue=value}
    }

    func workflow(current: (@Sendable () async throws -> SelfFlow.Launch)? = nil,
                  reader: SelfFlow.ReadHandoff? = nil, observer: SelfFlow.Observe? = nil,
                  committer: SelfFlow.Commit? = nil)->SelfFlow {
        SelfFlow(pipeline:f.pipeline(),currentLaunch:current ?? {[self] in note("launch-read");return launch},
            references:{[self] q,r in try await references(q,r)},
            persist:{[self] h,s in try await persist(h,s)},
            read:reader ?? {[self] op,scope,deadline in try await read(op,scope,deadline)},
            suspend:{[self] _ in
                note("suspend")
                if mode == .cancelAfterPin {withUnsafeCurrentTask{$0?.cancel()}}
                if mode == .deadlineAfterPin {expireOriginal()}
                if mode == .changedLaunchDuringSuspend {try newLaunch()}
            },
            observe:observer ?? {[self] s,l,d in try await observe(s,l,d)},
            commit:committer ?? {[self] s,r,l,d in try await commit(s,r,l,d)},clock:self)
    }

    func references(_ q:SelfFlow.Request,_ r:FullInstallation.Resources) async throws -> SelfFlow.References {
        note("references")
        let m=f.material
        let original=try XCTUnwrap(r.original)
        let req=try OriginalPayloadRequest(artifactID:original.artifact.id,byteCount:original.artifact.byteCount,
            operation:m.operation,scope:m.scope.scope,generations:m.scope.generations,deadline:m.deadline)
        let borrow=try await f.artifacts.retainOriginal(req)
        let originalResource=try XCTUnwrap(borrow).resource
        if let borrow {await f.artifacts.releaseOriginal(borrow)}
        let packaged=try XCTUnwrap(r.packaged)
        let payload=FullInstallation.payload(packaged).artifact
        source.put(payload,bytes:InstallMaterialFixture.originalBytes,owner:.artifacts,
            operation:m.operation,scope:m.scope.scope,generations:m.scope.generations)
        let replacement=try await stage(payload,owner:.artifacts,family:.artifactFiles,deadline:m.deadline)
        let prepared=try XCTUnwrap(r.prepared)
        let acceptedKey=prepared.identity.keyReference
        let key = mode == .wrongReferences ? SecretRef(id:UUID(),owner:acceptedKey.owner,purpose:acceptedKey.purpose,
            scope:acceptedKey.scope,generations:acceptedKey.generations,protectionClass:acceptedKey.protectionClass) : acceptedKey
        let keyResource=try RecoveryResource(partition:.init(family:.signingKeys,scope:key.scope,storage:.vault),
            reference:.vault(key,namespaceDigest:Self.digest("private-M06-namespace")))
        var profiles:[RecoveryResource]=[]
        for assignment in try XCTUnwrap(prepared.plan.profileSet).assignments {
            let key=StoreRecordKey.provisioningProfile(scope:m.scope.scope,generations:m.scope.generations,profile:assignment.profile.profileID)
            let read=try await f.store.readHistorical(owner:.provisioning,key:key,scope:m.scope.scope,generations:m.scope.generations)
            guard case .provisioningProfile(let record)=read?.historicalRecord else{throw CocoaError(.fileReadUnknown)}
            let resource=try RecoveryResource(partition:.init(family:.provisioningFiles,scope:record.file.scope,
                storage:.files(rootID:record.file.rootID)),reference:.file(record.file))
            if !profiles.contains(resource){profiles.append(resource)}
        }
        let revision=try await f.store.recoveryStoreRevision(schema:m.schema)
        return .init(original:originalResource,replacement:replacement,rollback:q.prior == nil ? nil : originalResource,
            key:keyResource,profiles:profiles,store:revision)
    }

    func stage(_ artifact:ArtifactRef,owner:ProtectedValueOwner,family:RecoveryResourceFamily,
               deadline:MonotonicDeadline) async throws -> RecoveryResource {
        let m=f.material
        let grant=try FileScope(rootID:rootID,owner:owner,operation:m.operation,scope:m.scope.scope,
            generations:m.scope.generations,allowedActions:[.write,.rename,.read],deadline:deadline)
        let stage=try ProtectedFileStage(id:artifact.storageReferenceID,source:.artifact(artifact),operation:m.operation,
            scope:m.scope.scope,generations:m.scope.generations,digest:artifact.id.digest.digest,
            byteCount:artifact.byteCount,deadline:deadline)
        guard case .staged(let temporary)=try await files.files(.stage(stage),authorization:grant).outcome,
              case .promoted(let file)=try await files.files(.promote(temporary,expectedRevision:1),authorization:grant).outcome else {
            throw CocoaError(.fileWriteUnknown)
        }
        return try .init(partition:.init(family:family,scope:file.scope,storage:.files(rootID:rootID)),reference:.file(file))
    }

    func persist(_ h:SelfFlow.Handoff,_ before:OperationSnapshot) async throws -> SelfFlow.Stored {
        note("persist")
        let bytes=try JSONEncoder().encode(SelfHandoffArchive(h))
        let reconstructed = try JSONDecoder().decode(SelfHandoffArchive.self, from: bytes).value()
        XCTAssertEqual(reconstructed, h)

        let artifact=try ArtifactRef(id:.init(digest:.init(digest:Self.hash(bytes)),kind:.init("private-self-handoff-v1")),
            byteCount:UInt64(bytes.count),storageReferenceID:UUID())
        source.put(artifact,bytes:bytes,owner:.appManagement,operation:h.operation,scope:h.scope,generations:h.generations)
        let file=try await stage(artifact,owner:.appManagement,family:.selfUpdateHandoff,deadline:f.material.deadline)
        let progress=try OperationProgress(completedUnits:before.progress.completedUnits,totalUnits:before.progress.totalUnits,
            sequence:before.progress.sequence.successor(),estimatedWeight:before.progress.estimatedWeight)
        let event=OperationEvent(operationID:before.operationID,attemptID:before.attemptID,expectedRevision:before.revision,
            payload:.progressUpdated(progress))
        let next=try OperationReducer().reduce(before,event)
        let metadata=try h.binding(file:file,before:before,event:event,after:next)
        if mode == .metadataSaveFailure {await f.store.armFaultForTesting(.saveFailedBeforeCommit)}
        if mode == .metadataUnknownSave {await f.store.armFaultForTesting(.unknownAfterSave)}
        let receipt=try await f.repository.persist(.transition(before:before,event:event,committedSnapshot:next),
            recovery:metadata)
        if case .unknown(let failure)=receipt.outcome{throw failure}
        guard case .transitioned(let committed)=receipt.outcome,committed.terminalSnapshot == nil else{throw CocoaError(.fileWriteUnknown)}
        note("bound")
        let reread = try await f.repository.recoverySnapshot(h.operation.operationID,scope:h.scope,generations:h.generations,deadline:f.material.deadline)
        XCTAssertEqual(reread, next)
        return try .init(handoff:h,file:file,boundRevision:next.revision,snapshot:next,record:try await f.record())
    }

    func journalHolds(_ operation:OperationIdentity,scope:Scope,deadline:MonotonicDeadline,
                      family:RecoveryResourceFamily = .selfUpdateHandoff,root:UUID?=nil) async throws -> ([RecoveryJournalEntry],RecoveryInventoryPageEnd) {
        let recovery=try ResourceRecoveryStore(store:f.store,schema:f.material.schema,clock:f.material.clock)
        let view=try await recovery.beginRecovery(.init(installationID:scope.installationID,deadline:deadline))
        do {
            let partition=try RecoveryPartition(family:family,scope:scope,storage:.files(rootID:root ?? rootID))
            let query=try RecoveryInventoryQuery(view:view,target:.journal(partition))
            var request=try RecoveryInventoryRequest(query:query)
            var all:[RecoveryJournalEntry]=[]
            while true {
                let page=try await recovery.journalInventory(request)
                all += page.entries
                if case .next(let cursor)=page.end {request=try .init(query:query,after:cursor);continue}
                await recovery.endRecovery(view);return(all,page.end)
            }
        } catch {await recovery.endRecovery(view);throw error}
    }

    func read(_ operation:OperationIdentity,_ scope:Scope,_ deadline:MonotonicDeadline) async throws -> SelfFlow.Read {
        note("read")
        if mode == .incomplete{return .incomplete(.partial)}
        let (entries,end)=try await journalHolds(operation,scope:scope,deadline:deadline)

        guard case .complete=end else{return .incomplete(.partial)}
        let files=entries.compactMap {entry -> RecoveryResource? in
            guard case .operationHold(let hold)=entry,
                  hold.operation.operationID == operation.operationID, hold.operation.attemptID == operation.attemptID else{return nil}
            return hold.resource
        }
        guard let unique=Set(files).first,Set(files).count == 1,case .file(let physical)=unique.reference else {
            return .incomplete(.unavailable)
        }
        let grant=try FileScope(rootID:rootID,owner:.appManagement,operation:physical.operation,scope:physical.scope,
            generations:physical.generations,allowedActions:[.read],deadline:deadline)
        guard case .readLease(let lease)=try await self.files.files(.read(physical,leaseDeadline:deadline),authorization:grant).outcome else {
            throw CocoaError(.fileReadUnknown)
        }
        let box=SelfBytes()
        try await self.files.withBorrowedFile(lease,authorization:grant){box.set(Data($0))}
        var data=box.value
        if mode == .corruptMetadata {data=Data("invalid-private-handoff".utf8)}
        let header=try JSONDecoder().decode(SelfHandoffArchive.self,from:data)
        let handoff=try header.value()
        let current=try await f.repository.recoverySnapshot(operation.operationID,scope:scope,generations:handoff.generations,deadline:deadline)
        return .stored(try .init(handoff:handoff,file:unique,boundRevision:handoff.basedOnJournalRevision.successor(),
            snapshot:current,record:try await f.record()))
    }

    func observe(_ stored:SelfFlow.Stored,_ launch:SelfFlow.Launch,_ deadline:MonotonicDeadline) async throws -> InstallationProxyCompletion.Readback {
        note("observe-new-launch")
        let h=stored.handoff,m=f.material
        let state=try await f.repository.recoverySnapshot(h.operation.operationID,scope:h.scope,generations:h.generations,deadline:deadline)
        let effect=try XCTUnwrap(state.effects.last)
        let old=mode == .oldBinary
        let record:InstalledApplicationRecord
        if old {record=try XCTUnwrap(h.prior)}
        else {
            let key=StoreRecordKey.artifactOwner(scope:h.scope,generations:h.generations,subject:.manifest(h.manifest))
            let input=try await f.store.readHistorical(owner:.artifacts,key:key,scope:h.scope,generations:h.generations)
            guard case .artifactOwnership(let ownership)=input?.historicalRecord,
                  case .inspected(let manifest,_)=ownership.subject else{throw CocoaError(.fileReadUnknown)}
            let identity=mode == .identityChanged ? m.replacement : m.selection
            let targets=m.targets
            var bindings:[InstalledProfileBinding]=[]
            var extensionRows:[InstalledExtensionRecord]=[]
            var expiry:Date?
            for ref in h.profiles {
                let pkey=StoreRecordKey.provisioningProfile(scope:h.scope,generations:h.generations,profile:ref.id)
                let row=try await f.store.readHistorical(owner:.provisioning,key:pkey,scope:h.scope,generations:h.generations)
                guard case .provisioningProfile(let profile)=row?.historicalRecord else{throw CocoaError(.fileReadUnknown)}
                let target=try XCTUnwrap(targets.first{$0.path==ref.path})
                bindings.append(try .init(scope:m.scope,application:m.installed,device:m.device.identifier,target:target,
                    profileID:ref.id,profileUUID:ref.uuid,identity:identity,certificateID:identity.signingKey.certificateID,
                    revision:.init(rawValue:1)))
                if target.kind == .application {expiry=profile.profile.expiresAt}
                else {extensionRows.append(try .init(path:target.path,parentPath:targets[0].path,
                    originalBundleID:target.originalBundleID,effectiveBundleID:target.effectiveBundleID,profileID:ref.id))}
            }
            record=try .init(installedApplicationID:h.prior?.installedApplicationID ?? f.installedID,key:m.installed,
                revision:.init(rawValue:(h.prior?.revision.rawValue ?? 0)+1),scope:h.scope,mainBundlePath:targets[0].path,
                originalMainBundleID:manifest.originalMainBundleID,extensions:extensionRows,releaseID:f.acquisition.releaseID,
                artifactID:h.original.id,manifestID:h.manifest,signer:.init(identityID:identity.identityID,signingKey:identity.signingKey),
                profileBindings:bindings,version:h.targetVersion.version,build:h.targetVersion.build,
                installedAt:h.prior?.installedAt ?? InstallMaterialFixture.wall,expiresAt:expiry,activity:.active,
                evidence:.init(level:.independentlyObserved))
        }
        let observation=Observation(id:.init(UUID()),operationID:h.operation.operationID,effectID:effect.intent.effectID,
            scope:h.scope,generations:h.generations,serviceGeneration:effect.receipt?.serviceGeneration,
            subjectIDs:effect.intent.subjectIDs,observedAt:InstallMaterialFixture.wall,
            evidence:.init(level:.independentlyObserved,expectedDigest:h.replacement.id.digest.digest,
                actualDigest:old ? h.prior?.artifactID?.digest.digest : h.replacement.id.digest.digest))
        let installed=try AppInstalledStateSnapshot(operationID:h.operation.operationID,scope:h.scope,generations:h.generations,
            key:record.key,presence:.present,currentRecord:record,lastKnownGoodRecord:h.prior,
            observedAt:InstallMaterialFixture.wall,evidence:.init(level:.independentlyObserved))
        return .init(observation:observation,installed:installed,outcomeDigest:h.replacement.id.digest.digest)
    }

    func commit(_ stored:SelfFlow.Stored,_ readback:InstallationProxyCompletion.Readback,_ launch:SelfFlow.Launch,
                _ deadline:MonotonicDeadline) async throws -> JournalReceipt {
        note("commit-new-launch")
        let h=stored.handoff
        let fence = ConfigurationGenerationFenceCoordinator(initial:[h.scope:h.generations],clock:self)
        let repository = try AppManagementRepository(store:f.store,schema:f.material.schema,
            installationID:h.scope.installationID,generations:fence,clock:self)
        if stored.snapshot.state == .succeeded {
            let journal=OperationJournalStore(store:f.store,schema:f.material.schema)
            let replay=CommittedEventReplayRequest(operationID:h.operation.operationID,owner:.appManagement,scope:h.scope,
                generations:h.generations,after:.init(rawValue:0))
            guard case .events(let page)=try await CommittedEventOutbox(journal:journal).replay(replay),
                  !page.hasMore,let event=page.events.last,
                  let receipt=try await repository.reconcileOutcome(event,installedState:readback.installed,deadline:deadline) else {
                throw CocoaError(.fileReadUnknown)
            }
            return receipt
        }
        if mode != .withoutRecoveryApproval {
            let flow=ForegroundReconciliation(journal:repository,decisions:SelfDecisions(),clock:self,
                wallTime:{InstallMaterialFixture.wall})
            let plan=try await flow.reconcile(h.operation.operationID,scope:h.scope,generations:h.generations,deadline:deadline)
            let approval=try await flow.authorize(plan,interaction:.foreground)
            _=try await flow.recover(plan,authorization:approval)
        }
        var state=try await repository.recoverySnapshot(h.operation.operationID,scope:h.scope,generations:h.generations,deadline:deadline)
        state=try await SourcePipelineFixture.advance(.effectObserved(readback.observation,attemptID:h.operation.attemptID),
            state:state,repo:repository)
        let complete=OperationCommitReceipt(operationID:state.operationID,attemptID:state.attemptID,planVersion:state.plan.version,
            observedEffectIDs:Set(state.effects.filter{$0.status == .observed}.map{$0.intent.effectID}),
            outcomeDigest:readback.outcomeDigest,committedAt:InstallMaterialFixture.wall)
        let event=OperationEvent(operationID:state.operationID,attemptID:state.attemptID,expectedRevision:state.revision,
            payload:.transition(to:.succeeded,evidence:.committed(complete,at:now())))
        let envelope=try CommittedOperationEvent(before:state,event:event,committedSnapshot:OperationReducer().reduce(state,event))
        guard case .file(let original)=h.references.original.reference else{throw CocoaError(.fileReadUnknown)}
        let hold=InstalledArtifactHold(ownerKey:.manifest(h.manifest),artifactID:h.original.id,manifestID:h.manifest,file:original)
        if mode == .staleAtCommit {
            let old=h.generations
            try await fence.replace(.init(account:old.account.map{.init(rawValue:$0.rawValue+1)},
                session:old.session,team:old.team,device:old.device,pairing:old.pairing),for:h.scope)
        }
        if mode == .commitRollback {await f.store.armFaultForTesting(.saveFailedBeforeCommit)}
        if mode == .commitUnknown {await f.store.armFaultForTesting(.unknownAfterSave)}
        return try await repository.commitObservedOutcome(envelope,installedState:readback.installed,holds:[hold],
            recovery:.init(operationResources:.unchanged,eventResources:.resourceFree),deadline:deadline)
    }

    static func digest(_ value:String) throws -> ByStoreDomain.SHA256Digest{try hash(Data(value.utf8))}
    static func hash(_ data:Data) throws -> ByStoreDomain.SHA256Digest{try .init(bytes:Data(SHA256.hash(data:data)))}
}

final class SelfMetadataSource: ProtectedFileSourceAccess, @unchecked Sendable {
    private struct Entry {let artifact:ArtifactRef;let bytes:Data;let owner:ProtectedValueOwner;let operation:OperationIdentity;let scope:Scope;let generations:ContextGenerations}
    private let lock=NSLock()
    private var entries:[ArtifactID:Entry]=[:]
    func put(_ artifact:ArtifactRef,bytes:Data,owner:ProtectedValueOwner,operation:OperationIdentity,scope:Scope,generations:ContextGenerations) {
        lock.withLock{entries[artifact.id]=Entry(artifact:artifact,bytes:bytes,owner:owner,operation:operation,scope:scope,generations:generations)}
    }
    func withProtectedFileSource(_ source:ProtectedFileSource,authorization:FileScope,
        using body:(UnsafeRawBufferPointer)throws->Void)throws {
        guard case .artifact(let artifact)=source,let entry=lock.withLock({entries[artifact.id]}),
              entry.artifact==artifact,entry.owner==authorization.owner,entry.operation==authorization.operation,
              entry.scope==authorization.scope,entry.generations==authorization.generations else{throw CocoaError(.fileReadNoPermission)}
        try entry.bytes.withUnsafeBytes(body)
    }
}
private final class SelfBytes:@unchecked Sendable {
    private let lock=NSLock();private var data=Data()
    func set(_ d:Data){lock.withLock{data=d}}
    var value:Data{lock.withLock{data}}
}
private struct SelfDecisions:DecisionPort {
    func request(_ q:DecisionRequest,interaction:InteractionPolicy) async throws -> DecisionAnswer {
        .init(requestID:q.id,operationID:q.operationID,attemptID:q.attemptID,generations:q.generations,choice:.approve)
    }
}

struct SelfHandoffArchive:Codable {
    struct Artifact:Codable {
        let id:ArtifactID;let bytes:UInt64;let manifest:ManifestID?;let storage:UUID
        init(_ value:ArtifactRef){id=value.id;bytes=value.byteCount;manifest=value.manifestID;storage=value.storageReferenceID}
        func value()throws->ArtifactRef{try .init(id:id,byteCount:bytes,manifestID:manifest,storageReferenceID:storage)}
    }
    struct Profile:Codable {let path:String;let id:ProfileID;let uuid:UUID}
    let version:UInt8
    let operation:OperationIdentity
    let scope:Scope
    let generations:ContextGenerations
    let planRevision:UInt64
    let planDigest:ByStoreDomain.SHA256Digest
    let journalRevision:UInt64
    let prior:JournalInstalledStateArchive?
    let original:Artifact
    let manifest:ManifestID
    let replacement:Artifact
    let signerID:IdentityID
    let signingKey:SigningIdentityKey
    let profiles:[Profile]
    let targetVersion:String
    let targetBuild:String?
    let incarnation:UUID
    let application:InstalledApplicationKey
    let bundleLocation:ByStoreDomain.SHA256Digest
    let storageBinding:ByStoreDomain.SHA256Digest
    let originalResource:JournalRecoveryResourceArchive
    let replacementResource:JournalRecoveryResourceArchive
    let rollback:JournalRecoveryResourceArchive?
    let key:JournalRecoveryResourceArchive
    let profileResources:[JournalRecoveryResourceArchive]
    let schemaID:UUID
    let schemaVersion:UInt32
    let storeValue:UInt64

    init(_ h:SelfFlow.Handoff)throws {
        version=h.version;operation=h.operation;scope=h.scope;generations=h.generations
        planRevision=h.planVersion.revision;planDigest=h.planVersion.digest;journalRevision=h.basedOnJournalRevision.rawValue
        prior=try h.prior.map {try JournalInstalledStateArchive(.init(operationID:h.operation.operationID,scope:h.scope,
            generations:h.generations,key:$0.key,presence:.present,currentRecord:$0,lastKnownGoodRecord:nil,
            observedAt:InstallMaterialFixture.wall,evidence:.init(level:.independentlyObserved)))}
        original=Artifact(h.original);manifest=h.manifest;replacement=Artifact(h.replacement)
        signerID=h.signer.identityID;signingKey=h.signer.signingKey
        profiles=h.profiles.map{.init(path:$0.path.rawValue,id:$0.id,uuid:$0.uuid)}
        targetVersion=h.targetVersion.version;targetBuild=h.targetVersion.build
        incarnation=h.launch.incarnation;application=h.launch.application;bundleLocation=h.launch.bundleLocation;storageBinding=h.launch.storageBinding
        originalResource = .init(h.references.original);replacementResource = .init(h.references.replacement)
        rollback=h.references.rollback.map(JournalRecoveryResourceArchive.init);key = .init(h.references.key)
        profileResources=h.references.profiles.map(JournalRecoveryResourceArchive.init)
        schemaID=h.references.store.schemaID.rawValue;schemaVersion=h.references.store.schemaVersion;storeValue=h.references.store.value
    }
    func value()throws->SelfFlow.Handoff {
        try .init(version:version,operation:operation,scope:scope,generations:generations,
            planVersion:.init(revision:planRevision,digest:planDigest),basedOnJournalRevision:.init(rawValue:journalRevision),
            prior:prior?.reconstruct().currentRecord,original:original.value(),manifest:manifest,replacement:replacement.value(),
            signer:.init(identityID:signerID,signingKey:signingKey),
            profiles:profiles.map{.init(path:try .init(rawValue:$0.path),id:$0.id,uuid:$0.uuid)},
            targetVersion:.init(version:targetVersion,build:targetBuild),
            launch:.init(incarnation:incarnation,application:application,bundleLocation:bundleLocation,storageBinding:storageBinding),
            references:.init(original:originalResource.value(),replacement:replacementResource.value(),rollback:rollback?.value(),
                key:key.value(),profiles:profileResources.map{try $0.value()},
                store:.init(schemaID:.init(rawValue:schemaID),schemaVersion:schemaVersion,
                    scope:.init(installationID:scope.installationID),generations:.init(),value:storeValue)))
    }
}
