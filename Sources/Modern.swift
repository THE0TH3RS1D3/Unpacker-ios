import SwiftUI

let fileManager = FileManager.default
let archivePattern = #"\.(zip|7z|rar|tar|gz|tgz|bz2|xz|iso|r\d\d|\d{3})$"#

func listing(_ folder: URL) -> [URL] {
    ((try? fileManager.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)) ?? [])
        .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
}

// A path in folder that does not exist yet
func unused(_ folder: URL, _ name: String) -> URL {
    var url = folder.appendingPathComponent(name)
    var n = 2
    while fileManager.fileExists(atPath: url.path) || fileManager.fileExists(atPath: url.path + ".001") {
        let ext = (name as NSString).pathExtension
        url = folder.appendingPathComponent("\((name as NSString).deletingPathExtension) \(n)" + (ext.isEmpty ? "" : ".\(ext)"))
        n += 1
    }
    return url
}

struct SettingsMenu: View {
    @AppStorage("modern") private var modern = false
    @AppStorage("detect") private var detect = false
    @AppStorage("rar7z") private var rar7z = false
    var body: some View {
        Menu {
            Toggle("Explorer style UI", isOn: $modern)
            Toggle("Detect password before extracting", isOn: $detect)
            Picker("RAR extractor", selection: $rar7z) {
                Text("UnRAR").tag(false)
                Text("7-Zip").tag(true)
            }.pickerStyle(.menu)
        } label: { Image(systemName: "gearshape") }
    }
}

struct RootView: View {
    @AppStorage("modern") private var modern = false
    var body: some View {
        if modern {
            NavigationStack { FolderPage(folder: documents) }
        } else {
            TabView {
                ExplorerView().tabItem { Label("Files", systemImage: "folder") }
                ContentView().tabItem { Label("Archives", systemImage: "archivebox") }
                TorrentView().tabItem { Label("Torrent", systemImage: "checkmark.shield") }
                SHA1View().tabItem { Label("SHA1", systemImage: "number") }
            }
        }
    }
}

enum Panel: Identifiable {
    case extract(URL), torrent(URL), sha(URL), create, importFiles
    var id: String { "\(self)" }
}

struct FolderPage: View {
    let folder: URL
    @State private var items: [URL] = []
    @State private var search = ""
    @State private var selecting = false
    @State private var selection: Set<URL> = []
    @State private var panel: Panel?
    @State private var renaming: URL?
    @State private var newName = ""

    var body: some View {
        List(items.filter { search.isEmpty || $0.lastPathComponent.localizedCaseInsensitiveContains(search) }, id: \.self) { url in
            HStack {
                if selecting {
                    Button { if selection.remove(url) == nil { selection.insert(url) } } label: {
                        HStack { Image(systemName: selection.contains(url) ? "checkmark.circle.fill" : "circle"); row(url) }
                    }.buttonStyle(.plain)
                } else {
                    if url.hasDirectoryPath {
                        NavigationLink { FolderPage(folder: url) } label: { row(url) }
                    } else if url.pathExtension.lowercased() == "par2" {
                        NavigationLink { Par2Page(par: url) } label: { row(url) }
                    } else {
                        Button { open(url) } label: { row(url) }.buttonStyle(.plain)
                    }
                    Spacer()
                    Menu {
                        if !url.hasDirectoryPath { Button("SHA1") { panel = .sha(url) } }
                        Button("Rename") { newName = url.lastPathComponent; renaming = url }
                    } label: { Image(systemName: "info.circle").imageScale(.large) }
                    .buttonStyle(.borderless)
                }
            }
        }
        .listStyle(.plain)
        .searchable(text: $search)
        .navigationTitle(folder == documents ? "File List" : folder.lastPathComponent)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            Button(selecting ? "Done" : "Select") { selecting.toggle(); selection = [] }
            Button { panel = .importFiles } label: { Image(systemName: "square.and.arrow.down") }
            SettingsMenu()
        }
        .safeAreaInset(edge: .bottom) {
            if selecting {
                Button("Archive / PAR2 (\(selection.count))") { panel = .create }
                    .buttonStyle(.borderedProminent).disabled(selection.isEmpty).padding()
            }
        }
        .onAppear(perform: load)
        .refreshable { load() }
        .sheet(item: $panel, onDismiss: load) { p in
            switch p {
            case .extract(let u): ExtractSheet(archive: u).presentationDetents([.medium])
            case .torrent(let u): TorrentView(initial: u)
            case .sha(let u): SHA1View(initial: u)
            case .create: CreateSheet(folder: folder, sources: Array(selection))
            case .importFiles: CopyPicker { urls in
                for u in urls { try? fileManager.moveItem(at: u, to: unused(folder, u.lastPathComponent)) }
                load()
            }
            }
        }
        .alert("Rename", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("Name", text: $newName)
            Button("Cancel", role: .cancel) {}
            Button("Rename") {
                if let u = renaming, !newName.isEmpty, !newName.contains("/") {
                    try? fileManager.moveItem(at: u, to: folder.appendingPathComponent(newName))
                    load()
                }
            }
        }
    }

    func row(_ url: URL) -> some View {
        let a = try? fileManager.attributesOfItem(atPath: url.path)
        let detail = url.hasDirectoryPath ? "\(listing(url).count) items"
            : ByteCountFormatter.string(fromByteCount: (a?[.size] as? Int64) ?? 0, countStyle: .file)
        return HStack {
            Image(systemName: url.hasDirectoryPath ? "folder.fill" : "doc.fill").font(.title)
                .foregroundColor(url.hasDirectoryPath ? .blue : .gray)
            VStack(alignment: .leading) {
                Text(url.lastPathComponent)
                Text(detail).font(.caption).foregroundColor(.secondary)
            }
        }.contentShape(Rectangle())
    }

    func open(_ url: URL) {
        if url.pathExtension.lowercased() == "torrent" { panel = .torrent(url) }
        else if ExplorerView().matches(url.lastPathComponent, archivePattern) { panel = .extract(url) }
    }

    func load() { items = listing(folder) }
}

struct ExtractSheet: View {
    let archive: URL
    @AppStorage("detect") private var detect = false
    @State private var needs: Bool?
    @State private var password = ""
    @State private var status = ""
    @State private var busy = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        Form {
            Text(archive.lastPathComponent).font(.headline)
            if detect && needs == nil { ProgressView("Checking for password…") }
            if !detect || needs == true { SecureField("Password", text: $password) }
            if detect && needs == false { Text("No password needed.") }
            Button("Extract here") { Task { await run(newFolder: false) } }.disabled(busy)
            Button("Extract to new folder") { Task { await run(newFolder: true) } }.disabled(busy)
            if busy { ProgressView("Extracting…") }
            if !status.isEmpty { Text(status) }
            Button("Cancel", role: .cancel) { dismiss() }.disabled(busy)
        }
        .interactiveDismissDisabled(busy)
        .task { if detect { needs = await Engine.shared.needsPassword(ExplorerView().firstPart(archive).path) } }
    }

    func run(newFolder: Bool) async {
        busy = true
        UIApplication.shared.isIdleTimerDisabled = true
        defer { busy = false; UIApplication.shared.isIdleTimerDisabled = false }
        let first = ExplorerView().firstPart(archive)
        let folder = archive.deletingLastPathComponent()
        let base = first.lastPathComponent.replacingOccurrences(
            of: #"(\.part\d+)?(\.(zip|7z|rar))?(\.\w+)?$"#, with: "", options: .regularExpression)
        // "Here" goes through a hidden folder so nothing gets overwritten
        let out = newFolder ? unused(folder, base.isEmpty ? "Extracted" : base)
            : folder.appendingPathComponent(".tmp-\(UUID().uuidString)")
        if let problem = await Engine.shared.extract(first.path, to: out.path, password: password) {
            try? fileManager.removeItem(at: out)
            status = problem
            return
        }
        if !newFolder {
            for item in (try? fileManager.contentsOfDirectory(at: out, includingPropertiesForKeys: nil)) ?? [] {
                try? fileManager.moveItem(at: item, to: unused(folder, item.lastPathComponent))
            }
            if (try? fileManager.contentsOfDirectory(atPath: out.path))?.isEmpty == true { try? fileManager.removeItem(at: out) }
        }
        dismiss()
    }
}

struct Par2Page: View {
    let par: URL
    @State private var result: Status?
    @State private var message = ""
    @State private var busy = false

    var body: some View {
        List {
            Button("Verify") { run(repair: false) }.disabled(busy)
            Button("Repair") { run(repair: true) }.disabled(busy || result?.canRepair != true)
            if busy { ProgressView("Working…") }
            if !message.isEmpty { Text(message) }
            ForEach(result?.files ?? []) { f in
                HStack {
                    Text(f.name)
                    Spacer()
                    Text(f.intact ? "OK" : f.exists ? "Corrupt (\(f.missing))" : "Missing")
                        .foregroundColor(f.intact ? .green : .red)
                }
            }
        }
        .navigationTitle(par.lastPathComponent)
    }

    func run(repair: Bool) {
        busy = true; message = ""
        UIApplication.shared.isIdleTimerDisabled = true
        let par = par
        Task {
            do {
                let st = try await Task.detached { () throws -> Status in
                    let folder = par.deletingLastPathComponent()
                    let stage = fileManager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                    try fileManager.createDirectory(at: stage, withIntermediateDirectories: true)
                    defer { try? fileManager.removeItem(at: stage) }
                    func base(_ u: URL) -> String {
                        u.lastPathComponent.lowercased().replacingOccurrences(
                            of: #"(\.vol\d+\+\d+)?\.par2$"#, with: "", options: .regularExpression)
                    }
                    // Hard links: only this PAR2 set, and no extra space used
                    for u in listing(folder) where u.pathExtension.lowercased() != "par2" || base(u) == base(par) {
                        try fileManager.linkItem(at: u, to: stage.appendingPathComponent(u.lastPathComponent))
                    }
                    let set = try Par2Set(folder: stage)
                    let before = try set.verify()
                    guard repair, before.canRepair else { return before }
                    try set.repair(before) { _ in }
                    let after = try set.verify()
                    if after.isComplete {
                        for f in before.files where !f.intact {
                            let dest = folder.appendingPathComponent(f.name)
                            try? fileManager.removeItem(at: dest)
                            try fileManager.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
                            try fileManager.moveItem(at: stage.appendingPathComponent(f.name), to: dest)
                        }
                    }
                    return after
                }.value
                result = st
                message = st.isComplete ? "All files are OK."
                    : "Damaged: need \(st.missing) blocks, have \(st.recovery)."
            } catch {
                message = error.localizedDescription
            }
            busy = false
            UIApplication.shared.isIdleTimerDisabled = false
        }
    }
}

struct CreateSheet: View {
    let folder: URL
    let sources: [URL]
    @State private var name = "Archive"
    @State private var format = "7z"
    @State private var password = ""
    @State private var split = ""
    @State private var parity = false
    @State private var percent = 10
    @State private var status = ""
    @State private var busy = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        Form {
            TextField("Name", text: $name)
            Picker("Type", selection: $format) {
                Text("7z").tag("7z"); Text("zip").tag("zip"); Text("PAR2 only").tag("par2")
            }.pickerStyle(.segmented)
            if format != "par2" {
                SecureField("Password (optional)", text: $password)
                TextField("Split size in MB (optional)", text: $split).keyboardType(.numberPad)
                Toggle("Add PAR2 recovery files", isOn: $parity)
            }
            if parity || format == "par2" { Stepper("Redundancy: \(percent)%", value: $percent, in: 1...50) }
            Button("Create") { Task { await create() } }.disabled(busy || name.isEmpty || name.contains("/"))
            if busy { ProgressView("Working…") }
            if !status.isEmpty { Text(status) }
            Button("Cancel", role: .cancel) { dismiss() }.disabled(busy)
        }
        .interactiveDismissDisabled(busy)
    }

    func create() async {
        busy = true
        UIApplication.shared.isIdleTimerDisabled = true
        defer { busy = false; UIApplication.shared.isIdleTimerDisabled = false }
        var protect = sources
        var base = unused(folder, "\(name).\(format)")
        if format == "par2" {
            if sources.contains(where: { $0.hasDirectoryPath }) { status = "PAR2 only works on files, not folders."; return }
            base = unused(folder, "\(name).par2").deletingPathExtension()
        } else {
            var args = ["a", "-t\(format)", "-y", "-bd"]
            if !password.isEmpty { args += ["-p\(password)", format == "7z" ? "-mhe=on" : "-mem=AES256"] }
            if let mb = Int(split), mb > 0 { args.append("-v\(mb)m") }
            args += ["--", base.path] + sources.map(\.path)
            let code = await Engine.shared.run(args)
            if code != 0 { status = "Failed (code \(code))."; return }
            protect = listing(folder).filter { $0.lastPathComponent.hasPrefix(base.lastPathComponent) }
        }
        if parity || format == "par2" {
            let files = protect, target = base, pct = percent
            do { try await Task.detached { try Par2Create.create(files: files, base: target, percent: pct) }.value }
            catch { status = error.localizedDescription; return }
        }
        dismiss()
    }
}
