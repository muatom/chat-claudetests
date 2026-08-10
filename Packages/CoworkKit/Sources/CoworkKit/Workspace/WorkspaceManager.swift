import Foundation
import Observation

/// A folder the agent is allowed to work in.
public struct WorkspaceRoot: Codable, Sendable, Hashable, Identifiable {
    public enum Kind: String, Codable, Sendable {
        /// `Documents/Workspace` inside the app container. Always available,
        /// visible in the Files app, needs no security scope.
        case builtIn
        /// A folder the user picked elsewhere (iCloud Drive, On My iPhone, an
        /// external drive). Reached through a security-scoped bookmark.
        case external
    }

    public var id: UUID
    public var displayName: String
    public var kind: Kind
    /// Bookmark data for `external` roots. `nil` for the built-in workspace.
    public var bookmark: Data?

    public init(id: UUID = UUID(), displayName: String, kind: Kind, bookmark: Data? = nil) {
        self.id = id
        self.displayName = displayName
        self.kind = kind
        self.bookmark = bookmark
    }

    public static let builtInID = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!

    public static let builtIn = WorkspaceRoot(
        id: builtInID,
        displayName: "On My iPhone",
        kind: .builtIn
    )
}

/// An open workspace, holding its security scope for as long as it lives.
///
/// `end()` is idempotent and also runs from `deinit`, so a forgotten call leaks
/// the scope only until the object is released rather than for the app's
/// lifetime. Callers should still `defer { access.end() }` — deinit timing is
/// not something to depend on.
public final class WorkspaceAccess {
    public let path: WorkspacePath
    private let scopedURL: URL?
    private var hasEnded = false

    init(path: WorkspacePath, scopedURL: URL?) {
        self.path = path
        self.scopedURL = scopedURL
    }

    public func end() {
        guard !hasEnded else { return }
        hasEnded = true
        scopedURL?.stopAccessingSecurityScopedResource()
    }

    deinit { end() }
}

/// Owns the set of workspaces and hands out sandboxed access to the active one.
@Observable
public final class WorkspaceManager {
    private static let rootsKey = "cowork.workspace.roots"
    private static let activeKey = "cowork.workspace.active"

    public private(set) var roots: [WorkspaceRoot]
    public private(set) var activeRootID: UUID

    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults

        var stored: [WorkspaceRoot] = []
        if let data = defaults.data(forKey: Self.rootsKey),
           let decoded = try? JSONDecoder().decode([WorkspaceRoot].self, from: data) {
            stored = decoded
        }
        // The built-in workspace is never removable, so it is synthesised rather
        // than persisted — that also keeps a corrupted defaults blob from
        // leaving the app with nowhere to work.
        if !stored.contains(where: { $0.kind == .builtIn }) {
            stored.insert(.builtIn, at: 0)
        }
        self.roots = stored

        if let storedActive = defaults.string(forKey: Self.activeKey).flatMap(UUID.init(uuidString:)),
           stored.contains(where: { $0.id == storedActive }) {
            self.activeRootID = storedActive
        } else {
            self.activeRootID = WorkspaceRoot.builtInID
        }
    }

    public var activeRoot: WorkspaceRoot? {
        roots.first { $0.id == activeRootID }
    }

    public func setActiveRoot(_ id: UUID) {
        guard roots.contains(where: { $0.id == id }) else { return }
        activeRootID = id
        defaults.set(id.uuidString, forKey: Self.activeKey)
    }

    /// Registers a folder the user picked. `url` must still be inside the
    /// document picker's access scope when this is called.
    public func addExternalRoot(url: URL, displayName: String? = nil) throws {
        // On iOS, a plain bookmark of a picked URL already resolves back to a
        // security-scoped URL. `.withSecurityScope` is macOS-only and throws here.
        let bookmark = try url.bookmarkData()
        let root = WorkspaceRoot(
            displayName: displayName ?? url.lastPathComponent,
            kind: .external,
            bookmark: bookmark
        )
        roots.append(root)
        persistRoots()
        setActiveRoot(root.id)
    }

    public func removeRoot(_ id: UUID) {
        guard id != WorkspaceRoot.builtInID else { return }
        roots.removeAll { $0.id == id }
        persistRoots()
        if activeRootID == id {
            setActiveRoot(WorkspaceRoot.builtInID)
        }
    }

    /// The URL of the built-in workspace, created on first access.
    public func builtInWorkspaceURL() throws -> URL {
        let documents = try FileManager.default.url(
            for: .documentDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        let workspace = documents.appendingPathComponent("Workspace", isDirectory: true)
        if !FileManager.default.fileExists(atPath: WorkspacePath.fsPath(workspace)) {
            try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        }
        return workspace
    }

    /// Opens the active workspace and holds its security scope until `end()`.
    ///
    /// The scope is held across an entire agent run rather than per tool call —
    /// dropping and re-taking it between tools would leave a window where a
    /// half-finished multi-file edit loses access.
    public func beginAccess() throws -> WorkspaceAccess {
        guard let root = activeRoot else { throw WorkspaceError.noWorkspaceSelected }

        switch root.kind {
        case .builtIn:
            return WorkspaceAccess(
                path: WorkspacePath(root: try builtInWorkspaceURL()),
                scopedURL: nil
            )

        case .external:
            guard let bookmark = root.bookmark else { throw WorkspaceError.noWorkspaceSelected }

            var isStale = false
            let url: URL
            do {
                url = try URL(
                    resolvingBookmarkData: bookmark,
                    options: [],
                    relativeTo: nil,
                    bookmarkDataIsStale: &isStale
                )
            } catch {
                throw WorkspaceError.accessDenied(root.displayName)
            }

            guard url.startAccessingSecurityScopedResource() else {
                throw WorkspaceError.accessDenied(WorkspacePath.fsPath(url))
            }

            // A stale bookmark still resolved, so refresh it while access is
            // open; otherwise it will eventually stop resolving at all.
            if isStale, let refreshed = try? url.bookmarkData() {
                refreshBookmark(refreshed, for: root.id)
            }

            return WorkspaceAccess(path: WorkspacePath(root: url), scopedURL: url)
        }
    }

    /// Scoped-closure convenience over `beginAccess()`.
    public func withActiveWorkspace<T>(_ body: (WorkspacePath) async throws -> T) async throws -> T {
        let access = try beginAccess()
        defer { access.end() }
        return try await body(access.path)
    }

    /// Non-throwing convenience for read-only UI (the file browser), which can
    /// tolerate a workspace that is momentarily unavailable.
    public func activeWorkspaceURL() -> URL? {
        guard let root = activeRoot else { return nil }
        switch root.kind {
        case .builtIn:
            return try? builtInWorkspaceURL()
        case .external:
            guard let bookmark = root.bookmark else { return nil }
            var isStale = false
            return try? URL(
                resolvingBookmarkData: bookmark,
                options: [],
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            )
        }
    }

    private func refreshBookmark(_ bookmark: Data, for id: UUID) {
        guard let index = roots.firstIndex(where: { $0.id == id }) else { return }
        roots[index].bookmark = bookmark
        persistRoots()
    }

    private func persistRoots() {
        // The built-in root is re-synthesised on load, so only external roots
        // need storing.
        let external = roots.filter { $0.kind == .external }
        guard let data = try? JSONEncoder().encode(external) else { return }
        defaults.set(data, forKey: Self.rootsKey)
    }
}
