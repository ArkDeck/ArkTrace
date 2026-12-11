import ArkTraceCore
import Darwin
import Foundation
import UniformTypeIdentifiers

/// Reviewed 0.1 distribution candidate. The app is intended for Developer-ID distribution
/// without App Sandbox because it must execute the pinned child parser and
/// open traces selected through Finder/Open With. It still persists only
/// security-scoped file grants when the OS supplies them; bookmark storage is
/// implemented by P3-T05.
public enum ArkTraceAppDistribution {
    public static let bundleIdentifier = "com.arktrace.ArkTrace"
    public static let minimumSystemVersion = "26.0"
    public static let appleSiliconOnly = true
    public static let appSandboxEnabled = false
    public static let signingCandidate = "Developer ID Application"
    public static let permitsNetworkUpload = false
    /// The GUI's explicit Capture window may invoke a user-selected or
    /// discovered OpenHarmony SDK `hdc`. Core, CLI and the ArkDeck analyzer do
    /// not link ArkTraceCapture and retain zero device authority.
    public static let permitsDeviceAccess = true

    /// Reviewed file-picker and Finder hint extensions (SPEC 2.3). The format
    /// is decided by the parser and schema validation, never by the extension;
    /// this list only drives `CFBundleDocumentTypes` and the Open panel, and
    /// `AppDistributionTests` fails closed when the two drift apart.
    public static let supportedTraceExtensions = ["htrace", "ftrace", "systrace", "trace"]

    /// Uniform types for the Open panel, derived from the same reviewed list.
    /// Extensions the system does not know become dynamic types, which is the
    /// documented way to filter on an app-specific extension.
    public static var supportedTraceContentTypes: [UTType] {
        supportedTraceExtensions.compactMap { UTType(filenameExtension: $0) }
    }
}

package enum TraceProductPrivateStorage {
    /// Foundation shortens `/private/tmp`, `/private/var`, and `/private/etc`
    /// when standardizing URLs. Restore only the verified root-owned OS prefix
    /// for held no-follow traversal while preserving every product path
    /// component without resolving user symlinks.
    static func physicalSystemPath(_ url: URL) throws -> URL {
        guard url.isFileURL, url.path.hasPrefix("/") else {
            throw storageUnavailable()
        }
        let standardized = url.standardizedFileURL
        let path = standardized.path
        for alias in ["/tmp", "/var", "/etc"] where path == alias || path.hasPrefix(alias + "/") {
            var info = stat()
            guard alias.withCString({ unsafe Darwin.lstat($0, &info) }) == 0,
                info.st_uid == 0,
                (info.st_mode & S_IFMT) == S_IFLNK
            else {
                throw storageUnavailable()
            }
            let target = try FileManager.default.destinationOfSymbolicLink(atPath: alias)
            guard target == "/private" + alias || target == "private" + alias else {
                throw storageUnavailable()
            }
            return URL(filePath: "/private" + path, directoryHint: .isDirectory)
        }
        return standardized
    }

    /// Creates only missing components through held, no-follow parents with
    /// owner-private `0700` permissions. Never repairs or widens permissions
    /// of an existing directory.
    static func preparePrivateDirectory(_ requestedURL: URL) throws {
        let url = try physicalSystemPath(requestedURL)
        guard url.isFileURL,
            url.path.hasPrefix("/"),
            url.path != "/",
            !url.pathComponents.contains("..")
        else {
            throw storageUnavailable()
        }
        let uid = Darwin.geteuid()
        var descriptor = unsafe Darwin.open("/", O_SEARCH | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw storageUnavailable() }
        defer { _ = Darwin.close(descriptor) }
        let components = url.pathComponents.dropFirst()
        for (index, component) in components.enumerated() {
            try Task.checkCancellation()
            var parent = stat()
            guard unsafe Darwin.fstat(descriptor, &parent) == 0,
                parent.st_uid == 0 || parent.st_uid == uid,
                (parent.st_mode & 0o022) == 0
                    || (parent.st_uid == 0 && (parent.st_mode & 0o1000) != 0)
            else {
                throw storageUnavailable()
            }
            let access = index == components.count - 1 ? O_RDONLY : O_SEARCH
            let opened = component.withCString {
                let result = unsafe Darwin.openat(
                    descriptor, $0, access | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
                )
                return (result, result < 0 ? errno : 0)
            }
            var child = opened
            if child.0 < 0, opened.1 == ENOENT {
                let made = component.withCString {
                    let result = unsafe Darwin.mkdirat(descriptor, $0, 0o700)
                    return (result, result < 0 ? errno : 0)
                }
                guard made.0 == 0 || made.1 == EEXIST else {
                    throw storageUnavailable()
                }
                child = component.withCString {
                    let result = unsafe Darwin.openat(
                        descriptor, $0, access | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
                    )
                    return (result, result < 0 ? errno : 0)
                }
            }
            guard child.0 >= 0 else { throw storageUnavailable() }
            _ = Darwin.close(descriptor)
            descriptor = child.0
            if index == components.count - 1 {
                var final = stat()
                guard unsafe Darwin.fstat(descriptor, &final) == 0,
                    final.st_uid == uid,
                    (final.st_mode & 0o077) == 0
                else {
                    throw storageUnavailable()
                }
            }
        }
    }

    static func storageUnavailable() -> ArkTraceError {
        ArkTraceError(
            code: .traceCacheCorrupt,
            stage: .preparing,
            message: "Private trace product storage is unavailable",
            retryable: true
        )
    }
}

public extension TraceProductConfiguration {
    /// The standalone ArkTrace product profile. Other consumers construct
    /// their own fixed profile and keep product-specific values out of the
    /// shared trace modules.
    static func arkTrace(bundleURL: URL = Bundle.main.bundleURL) -> Self {
        let files = FileManager.default
        let productRoot = files.urls(
            for: .cachesDirectory, in: .userDomainMask
        )[0].appending(
            path: ArkTraceAppDistribution.bundleIdentifier,
            directoryHint: .isDirectory
        )
        let backupRoot = files.urls(
            for: .applicationSupportDirectory, in: .userDomainMask
        )[0].appending(
            path: ArkTraceAppDistribution.bundleIdentifier,
            directoryHint: .isDirectory
        ).appending(
            path: "view-state-backups",
            directoryHint: .isDirectory
        )
        return TraceProductConfiguration(
            reviewedBundleURL: bundleURL,
            reviewedCacheDirectory: productRoot.appending(
                path: "traces", directoryHint: .isDirectory
            ),
            reviewedStagingDirectory: productRoot.appending(
                path: "staging", directoryHint: .isDirectory
            ),
            reviewedRecentDocumentsKey: "ArkTrace.RecentTraceBookmarks.v1",
            reviewedSignpostSubsystem: ArkTraceAppDistribution.bundleIdentifier,
            reviewedBundledParser: .arkTrace,
            reviewedBundledParserExecutionPolicy: .immutableSnapshot,
            reviewedViewStateBackup: TraceProductViewStateBackupConfiguration(
                reviewedBackupDirectory: backupRoot
            )
        )
    }

    /// Validates the bundled parser location and prepares the product's
    /// private cache, staging, and backup directories off the MainActor.
    @concurrent
    func prepareForProductStartup() async throws {
        precondition(!Thread.isMainThread)
        try Task.checkCancellation()
        _ = try TraceBundledParserResolver(configuration: self).resolve()
        try Task.checkCancellation()
        let roots =
            [cacheDirectory, stagingDirectory]
            + (viewStateBackup.map { [$0.backupDirectory] } ?? [])
        for root in roots {
            try Task.checkCancellation()
            try TraceProductPrivateStorage.preparePrivateDirectory(root)
        }
    }

    /// Prepares the standalone ArkTrace profile off the MainActor before
    /// constructing `TraceDocumentController`.
    @concurrent
    static func prepareArkTraceForAppStartup(
        bundleURL: URL = Bundle.main.bundleURL
    ) async throws -> TraceProductConfiguration {
        precondition(!Thread.isMainThread)
        let physicalBundle = try TraceProductPrivateStorage.physicalSystemPath(bundleURL)
        let configuration = TraceProductConfiguration.arkTrace(bundleURL: physicalBundle)
        try await configuration.prepareForProductStartup()
        return configuration
    }
}
