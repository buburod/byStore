@preconcurrency import CoreData
import ByStoreDomain
import Foundation

extension StoreMigrator {
    /// Reconcile preservation evidence for the stored writer before advancing its marker.
    /// The private store owns the retained M16 projection. Widget and helper files have
    /// independent lifecycles and are outside the migration authority.
    static func reconcilePreservationSnapshotBeforeUpgrade(
        storeURL: URL,
        migrationDirectoryURL: URL,
        schema: StoreSchema,
        storedVersion: UInt32,
        installationID: InstallationID,
        model: NSManagedObjectModel,
        authority: StoreMigrationAuthority
    ) throws -> StoreMigrationStartupRecovery {
        guard let attempt = try readAttempt(under: migrationDirectoryURL),
              attempt.phase == .snapshotPrepared,
              attempt.sourceVersion == storedVersion, attempt.destinationVersion == storedVersion else {
            return .noAttempt
        }
        let source = try StoreSchema(
            id: schema.id, version: storedVersion, minimumReadableVersion: schema.minimumReadableVersion
        )
        return try recoverInterruptedAttempt(
            storeURL: storeURL, migrationDirectoryURL: migrationDirectoryURL, schema: source,
            installationID: installationID, model: model, authority: authority
        )
    }
}
