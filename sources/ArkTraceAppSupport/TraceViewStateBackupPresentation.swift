import Foundation

/// Presentation of a bounded local view-state backup receipt. Disk location is
/// derived only from the product's fixed private backup profile.
public struct TraceViewStateBackupPresentation: Hashable, Sendable {
    public enum Status: String, Hashable, Sendable {
        case notConfigured, sessionScoped, missing, preserved, backedUp, alreadyBackedUp
    }
    public struct Receipt: Hashable, Sendable {
        public let backupIdentifier: String
        public let documentSHA256: String
        public let documentByteCount: UInt64
        public let flagCount: Int
        public let persistentMarkCount: Int
        public let favoriteTrackCount: Int?
        public init(
            backupIdentifier: String, documentSHA256: String, documentByteCount: UInt64,
            flagCount: Int, persistentMarkCount: Int, favoriteTrackCount: Int?
        ) {
            self.backupIdentifier = backupIdentifier
            self.documentSHA256 = documentSHA256
            self.documentByteCount = documentByteCount
            self.flagCount = flagCount
            self.persistentMarkCount = persistentMarkCount
            self.favoriteTrackCount = favoriteTrackCount
        }
    }
    public let status: Status
    public let receipt: Receipt?
    public let directory: URL?
    public init(status: Status, receipt: Receipt? = nil, directory: URL? = nil) {
        self.status = status
        self.receipt = receipt
        self.directory = directory
    }
}
