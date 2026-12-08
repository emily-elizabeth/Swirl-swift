#if canImport(SwiftUI)
import AppKit
import SwiftUI
import UniformTypeIdentifiers
import SwirlKit

struct FilesView: View {
    @ObservedObject var model: SessionModel

    @State private var path = "/"
    @State private var history: [String] = []
    @State private var selection = Set<FileItem.ID>()
    @State private var sortOrder = [KeyPathComparator(\FileItem.name)]
    @State private var searchText = ""

    @State private var newFolderShown = false
    @State private var newFolderName = ""
    @State private var renaming: FileItem?
    @State private var renameText = ""
    @State private var deleting: [FileItem] = []
    @State private var importing = false
    @State private var infoItem: FileItem?
    @State private var dropTargeted = false

    private var session: WiredSession { model.session }
    private var listing: DirectoryListing? { session.listings[path] }
    private var showingSearch: Bool { session.searchResults != nil || session.searching }

    private var items: [FileItem] {
        let source = showingSearch ? (session.searchResults ?? []) : (listing?.items ?? [])
        return source.sorted(using: sortOrder)
    }

    private var selectedItems: [FileItem] { items.filter { selection.contains($0.id) } }

    var body: some View {
        VStack(spacing: 0) {
            pathBar
            Divider()
            table
            Divider()
            footer
        }
        .searchable(text: $searchText, prompt: "Search files")
        .onSubmit(of: .search) { session.search(searchText) }
        .onChange(of: searchText) { text in
            if text.isEmpty { session.clearSearch() }
        }
        .onAppear { if listing == nil { session.list(path) } }
        .toolbar { toolbarContent }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.item, .folder], allowsMultipleSelection: true) { result in
            if case .success(let urls) = result { upload(urls) }
        }
        .alert("New Folder", isPresented: $newFolderShown) {
            TextField("Name", text: $newFolderName)
            Button("Create") {
                let name = newFolderName.trimmingCharacters(in: .whitespaces)
                if !name.isEmpty { session.createFolder(WiredPath.join(path, name)) }
                newFolderName = ""
            }
            Button("Cancel", role: .cancel) { newFolderName = "" }
        }
        .alert("Rename", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } }),
               presenting: renaming) { item in
            TextField("Name", text: $renameText)
            Button("Rename") {
                let name = renameText.trimmingCharacters(in: .whitespaces)
                if !name.isEmpty && name != item.name {
                    session.move(item.path, to: WiredPath.join(WiredPath.parent(item.path), name))
                }
            }
            Button("Cancel", role: .cancel) {}
        }
        .confirmationDialog(deleteTitle, isPresented: Binding(get: { !deleting.isEmpty }, set: { if !$0 { deleting = [] } })) {
            Button("Delete", role: .destructive) {
                for item in deleting { session.delete(item.path) }
                deleting = []
            }
        } message: {
            Text("Folders are deleted with everything in them. This can't be undone.")
        }
        .sheet(item: $infoItem) { item in
            FileInfoView(model: model, item: item)
        }
    }

    // MARK: Pieces

    private var pathBar: some View {
        HStack(spacing: 4) {
            if showingSearch {
                Image(systemName: "magnifyingglass").foregroundColor(.secondary)
                Text(session.searching ? "Searching…" : "Search results for \"\(searchText)\"")
                Spacer()
                Button("Done") {
                    searchText = ""
                    session.clearSearch()
                }
            } else {
                let parts = WiredPath.components(path)
                Button("Files") { go(to: "/") }.buttonStyle(.link)
                ForEach(parts.indices, id: \.self) { i in
                    Image(systemName: "chevron.right").font(.caption).foregroundColor(.secondary)
                    Button(parts[i]) { go(to: "/" + parts[0...i].joined(separator: "/")) }
                        .buttonStyle(.link)
                }
                Spacer()
                if listing?.loading ?? true { ProgressView().controlSize(.small) }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
    }

    private var table: some View {
        Table(items, selection: $selection, sortOrder: $sortOrder) {
            TableColumn("Name", value: \.name) { item in
                Label {
                    Text(item.name)
                        .foregroundColor(item.name.hasSuffix(Wired.partialSuffix) ? .secondary : .primary)
                } icon: {
                    Image(systemName: item.symbolName)
                        .foregroundColor(item.kind.isFolder ? .accentColor : .secondary)
                }
                .help(showingSearch ? item.path : item.name)
            }
            TableColumn("Size", value: \.size) { item in
                Text(item.sizeText).foregroundColor(.secondary).monospacedDigit()
            }
            .width(min: 70, ideal: 90, max: 130)
            TableColumn("Modified", value: \.modifiedSort) { item in
                Text(Format.date(item.modified)).foregroundColor(.secondary)
            }
            .width(min: 120, ideal: 160, max: 220)
        }
        .contextMenu(forSelectionType: FileItem.ID.self) { ids in
            contextMenu(for: items.filter { ids.contains($0.id) })
        } primaryAction: { ids in
            if let item = items.first(where: { ids.contains($0.id) }) { open(item) }
        }
        .dropDestination(for: URL.self) { urls, _ in
            guard canUpload else { return false }
            upload(urls)
            return true
        } isTargeted: { dropTargeted = $0 }
        .overlay {
            if dropTargeted {
                RoundedRectangle(cornerRadius: 8)
                    .stroke(Color.accentColor, lineWidth: 3)
                    .padding(4)
            }
        }
    }

    private var footer: some View {
        HStack {
            Text("\(items.count) item\(items.count == 1 ? "" : "s")")
            if !showingSearch, let free = listing?.freeSpace, free > 0 {
                Text("· \(Format.bytes(free)) available")
            }
            Spacer()
            if !canUpload && !showingSearch {
                Text("You can't upload here").foregroundColor(.secondary)
            }
        }
        .font(.caption)
        .foregroundColor(.secondary)
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
    }

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItemGroup(placement: .navigation) {
            Button {
                if let previous = history.popLast() { navigate(previous) }
            } label: {
                Label("Back", systemImage: "chevron.left")
            }
            .disabled(history.isEmpty || showingSearch)
            Button {
                go(to: WiredPath.parent(path))
            } label: {
                Label("Enclosing Folder", systemImage: "arrow.up")
            }
            .disabled(path == "/" || showingSearch)
        }
        ToolbarItemGroup {
            Button {
                session.list(path)
            } label: {
                Label("Reload", systemImage: "arrow.clockwise")
            }
            Button {
                newFolderShown = true
            } label: {
                Label("New Folder", systemImage: "folder.badge.plus")
            }
            .disabled(!canCreateFolder || showingSearch)
            Button {
                importing = true
            } label: {
                Label("Upload", systemImage: "arrow.up.doc")
            }
            .disabled(!canUpload || showingSearch)
            Button {
                for item in selectedItems { session.download(item) }
            } label: {
                Label("Download", systemImage: "arrow.down.circle")
            }
            .disabled(selectedItems.isEmpty || !session.privileges.has(.download))
            Button {
                infoItem = selectedItems.first
            } label: {
                Label("Get Info", systemImage: "info.circle")
            }
            .disabled(selectedItems.count != 1)
        }
    }

    @ViewBuilder
    private func contextMenu(for targets: [FileItem]) -> some View {
        if targets.count == 1, let item = targets.first, item.kind.isFolder {
            Button("Open") { open(item) }
        }
        if !targets.isEmpty {
            Button("Download") { for item in targets { session.download(item) } }
                .disabled(!session.privileges.has(.download))
        }
        if targets.count == 1, let item = targets.first {
            Button("Get Info") { infoItem = item }
            Button("Rename…") {
                renameText = item.name
                renaming = item
            }
            .disabled(!session.privileges.has(.alterFiles))
            if showingSearch {
                Button("Show in Folder") {
                    searchText = ""
                    session.clearSearch()
                    go(to: WiredPath.parent(item.path))
                    selection = [item.id]
                }
            }
        }
        if !targets.isEmpty {
            Divider()
            Button("Delete…", role: .destructive) { deleting = targets }
                .disabled(!session.privileges.has(.deleteFiles))
        }
        if targets.isEmpty {
            Button("New Folder…") { newFolderShown = true }
                .disabled(!canCreateFolder)
            Button("Upload…") { importing = true }
                .disabled(!canUpload)
        }
    }

    // MARK: Behaviour

    private var currentFolderKind: FileKind {
        if path == "/" { return .directory }
        let parent = session.listings[WiredPath.parent(path)]
        return parent?.items.first { $0.path == path }?.kind ?? .directory
    }

    /// Mirrors the server's rule: "upload" works in uploads folders and drop
    /// boxes, "upload anywhere" everywhere. The server reports free space only
    /// where we may upload, which settles it once the listing has arrived.
    private var canUpload: Bool {
        let p = session.privileges
        if p.has(.uploadAnywhere) { return true }
        guard p.has(.upload) else { return false }
        if let free = listing?.freeSpace, free > 0 { return true }
        return currentFolderKind == .uploads || currentFolderKind == .dropBox
    }

    private var canCreateFolder: Bool {
        session.privileges.has(.createFolders) || canUpload
    }

    private var deleteTitle: String {
        deleting.count == 1 ? "Delete \"\(deleting[0].name)\"?" : "Delete \(deleting.count) items?"
    }

    private func open(_ item: FileItem) {
        if item.kind.isFolder {
            if showingSearch {
                searchText = ""
                session.clearSearch()
            }
            go(to: item.path)
        } else if session.privileges.has(.download) {
            session.download(item)
            model.selection = .transfers
        }
    }

    private func go(to newPath: String) {
        guard newPath != path else { return }
        history.append(path)
        navigate(newPath)
    }

    private func navigate(_ newPath: String) {
        path = newPath
        selection = []
        session.list(newPath)
    }

    private func upload(_ urls: [URL]) {
        for url in urls { session.upload(url, to: path) }
    }
}

struct FileInfoView: View {
    @ObservedObject var model: SessionModel
    let item: FileItem
    @Environment(\.dismiss) private var dismiss

    @State private var info: FileInfo?
    @State private var error: String?
    @State private var comment = ""
    @State private var kind: FileKind = .directory

    private var session: WiredSession { model.session }
    private var canEdit: Bool { session.privileges.has(.alterFiles) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: item.symbolName)
                    .font(.system(size: 30))
                    .foregroundColor(.accentColor)
                VStack(alignment: .leading) {
                    Text(item.name).font(.headline)
                    Text(item.path).font(.caption).foregroundColor(.secondary).textSelection(.enabled)
                }
            }

            if let info {
                Form {
                    LabeledContent("Kind", value: info.kind.label)
                    LabeledContent("Size", value: info.kind.isFolder ? "\(info.size) items" : "\(Format.bytes(info.size)) (\(info.size) bytes)")
                    LabeledContent("Created", value: Format.date(info.created))
                    LabeledContent("Modified", value: Format.date(info.modified))
                    if !info.checksum.isEmpty {
                        LabeledContent("Checksum") {
                            Text(info.checksum).font(.caption.monospaced()).textSelection(.enabled)
                        }
                    }
                    if info.kind.isFolder {
                        Picker("Folder type", selection: $kind) {
                            Text("Folder").tag(FileKind.directory)
                            Text("Uploads Folder").tag(FileKind.uploads)
                            Text("Drop Box").tag(FileKind.dropBox)
                        }
                        .disabled(!canEdit)
                    }
                    TextField("Comment", text: $comment, axis: .vertical)
                        .spellChecked()
                        .lineLimit(2...6)
                        .disabled(!canEdit)
                }
            } else if let error {
                Text(error).foregroundColor(.red)
            } else {
                ProgressView().frame(maxWidth: .infinity)
            }

            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Save") {
                    save()
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(info == nil || !canEdit)
            }
        }
        .padding(20)
        .frame(width: 460)
        .onAppear {
            session.stat(item.path) { result in
                switch result {
                case .success(let i):
                    info = i
                    comment = i.comment
                    kind = i.kind
                case .failure(let e):
                    error = "\(e)"
                }
            }
        }
    }

    private func save() {
        guard let info else { return }
        if comment != info.comment { session.setComment(comment, for: info.path) }
        if info.kind.isFolder && kind != info.kind { session.setFolderType(kind, for: info.path) }
    }
}
#endif
