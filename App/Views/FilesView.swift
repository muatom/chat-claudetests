import SwiftUI
import UIKit
import CoworkKit

struct FileEntry: Identifiable, Hashable {
    var id: String { relativePath }
    let name: String
    let relativePath: String
    let isDirectory: Bool
    let size: Int
}

enum FileDestination: Hashable {
    case directory(String)
    case file(String)
}

/// Browses the same folder the agent works in, so the user can see what it did.
struct FilesView: View {
    @Environment(AppModel.self) private var app
    @State private var path: [FileDestination] = []

    var body: some View {
        NavigationStack(path: $path) {
            DirectoryListView(relativePath: ".", title: app.workspaceDisplayName)
                .navigationDestination(for: FileDestination.self) { destination in
                    switch destination {
                    case .directory(let relativePath):
                        DirectoryListView(
                            relativePath: relativePath,
                            title: (relativePath as NSString).lastPathComponent
                        )
                    case .file(let relativePath):
                        FileDetailView(relativePath: relativePath)
                    }
                }
        }
    }
}

struct DirectoryListView: View {
    let relativePath: String
    let title: String

    @Environment(AppModel.self) private var app
    @State private var entries: [FileEntry] = []
    @State private var loadError: String?

    var body: some View {
        Group {
            if let loadError {
                ContentUnavailableView("Can't read this folder", systemImage: "folder.badge.questionmark", description: Text(loadError))
            } else if entries.isEmpty {
                ContentUnavailableView {
                    Label("Empty", systemImage: "folder")
                } description: {
                    Text("Ask the agent to create something here.")
                }
            } else {
                List(entries) { entry in
                    NavigationLink(value: entry.isDirectory
                        ? FileDestination.directory(entry.relativePath)
                        : FileDestination.file(entry.relativePath)
                    ) {
                        HStack(spacing: 12) {
                            Image(systemName: entry.isDirectory ? "folder.fill" : "doc.text")
                                .foregroundStyle(entry.isDirectory ? Color.accentColor : .secondary)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(entry.name)
                                    .lineLimit(1)
                                if !entry.isDirectory {
                                    Text(ByteCountFormatter.string(fromByteCount: Int64(entry.size), countStyle: .file))
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }
                .listStyle(.plain)
            }
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { load() }
        .onAppear { load() }
    }

    private func load() {
        let result = app.withWorkspace { workspace -> [FileEntry] in
            let directory = try workspace.resolve(relativePath)
            let contents = try FileManager.default.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey],
                options: [.skipsHiddenFiles]
            )
            return contents
                .map { url in
                    let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey])
                    return FileEntry(
                        name: url.lastPathComponent,
                        relativePath: workspace.displayPath(for: url),
                        isDirectory: values?.isDirectory ?? false,
                        size: values?.fileSize ?? 0
                    )
                }
                .sorted { lhs, rhs in
                    if lhs.isDirectory != rhs.isDirectory { return lhs.isDirectory }
                    return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
                }
        }

        if let result {
            entries = result
            loadError = nil
        } else {
            entries = []
            loadError = "The workspace is unavailable. Re-select it in Settings."
        }
    }
}

struct FileDetailView: View {
    let relativePath: String

    @Environment(AppModel.self) private var app
    @State private var text: String = ""
    @State private var originalText: String = ""
    @State private var status: LoadStatus = .loading
    @State private var isSaving = false
    @State private var saveError: String?

    enum LoadStatus: Equatable {
        case loading
        case editable
        case unreadable(String)
    }

    private var hasChanges: Bool { text != originalText }

    var body: some View {
        Group {
            switch status {
            case .loading:
                ProgressView()
            case .unreadable(let reason):
                ContentUnavailableView("Can't show this file", systemImage: "doc.questionmark", description: Text(reason))
            case .editable:
                TextEditor(text: $text)
                    .font(.system(.footnote, design: .monospaced))
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
            }
        }
        .navigationTitle((relativePath as NSString).lastPathComponent)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                if hasChanges {
                    Button("Save") { save() }
                        .disabled(isSaving)
                }
            }
        }
        .alert("Couldn't save", isPresented: .constant(saveError != nil)) {
            Button("OK") { saveError = nil }
        } message: {
            Text(saveError ?? "")
        }
        .onAppear(perform: load)
    }

    private func load() {
        guard status == .loading else { return }
        let loaded = app.withWorkspace { workspace -> String in
            let url = try workspace.resolve(relativePath)
            return try FileToolSupportBridge.readText(at: url, displayPath: relativePath)
        }
        if let loaded {
            text = loaded
            originalText = loaded
            status = .editable
        } else {
            status = .unreadable("It's binary, too large, or the workspace is unavailable.")
        }
    }

    private func save() {
        isSaving = true
        defer { isSaving = false }

        let written = app.withWorkspace { workspace -> Bool in
            let url = try workspace.resolve(relativePath)
            try Data(text.utf8).write(to: url, options: .atomic)
            return true
        }
        if written == true {
            originalText = text
        } else {
            saveError = "The file could not be written. The workspace may be unavailable."
        }
    }
}

/// Small shim so the app target can reuse the kit's text-reading rules (size
/// cap, binary detection) without exporting the internal helper type.
enum FileToolSupportBridge {
    static func readText(at url: URL, displayPath: String) throws -> String {
        let data = try Data(contentsOf: url)
        guard data.count <= WorkspacePath.maxReadBytes else {
            throw WorkspaceError.fileTooLarge(
                path: displayPath,
                bytes: data.count,
                limit: WorkspacePath.maxReadBytes
            )
        }
        guard !data.prefix(8192).contains(0), let text = String(data: data, encoding: .utf8) else {
            throw WorkspaceError.notTextFile(displayPath)
        }
        return text
    }
}
