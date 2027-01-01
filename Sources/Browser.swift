import SwiftUI
import UniformTypeIdentifiers

let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]

// asCopy: iOS hands the app its own copy, which also works in sideloaded builds
struct CopyPicker: UIViewControllerRepresentable {
    let done: ([URL]) -> Void
    func makeCoordinator() -> Coordinator { Coordinator(done) }
    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let p = UIDocumentPickerViewController(forOpeningContentTypes: [.item], asCopy: true)
        p.allowsMultipleSelection = true
        p.delegate = context.coordinator
        return p
    }
    func updateUIViewController(_ c: UIDocumentPickerViewController, context: Context) {}
    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let done: ([URL]) -> Void
        init(_ done: @escaping ([URL]) -> Void) { self.done = done }
        func documentPicker(_ c: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) { done(urls) }
    }
}

struct FolderList: View {
    let folder: URL
    @Binding var selection: Set<URL>
    let reload: Int
    @State private var items: [URL] = []
    @Environment(\.scenePhase) private var phase

    var body: some View {
        List {
            if items.isEmpty { Text("Empty. Tap Import, or paste files in Files → On My iPhone → Unpacker.") }
            ForEach(items, id: \.self) { url in
                HStack {
                    Button { if selection.remove(url) == nil { selection.insert(url) } } label: {
                        Image(systemName: selection.contains(url) ? "checkmark.circle.fill" : "circle")
                    }.buttonStyle(.borderless)
                    if url.hasDirectoryPath {
                        NavigationLink { FolderList(folder: url, selection: $selection, reload: reload) } label: {
                            Label(url.lastPathComponent, systemImage: "folder")
                        }
                    } else {
                        Text(url.lastPathComponent)
                    }
                }
            }
        }
        .navigationTitle(folder == documents ? "Files" : folder.lastPathComponent)
        .onAppear(perform: load)
        .refreshable { load() }
        .onChange(of: reload) { _ in load() }
        .onChange(of: phase) { _ in load() }
    }

    func load() {
        let found = (try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)) ?? []
        items = found.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
    }
}

struct Browser: View {
    @Binding var selection: Set<URL>
    var reload = 0
    var gear = false
    @State private var importing = false
    @State private var imports = 0
    @State private var error = ""

    var body: some View {
        NavigationStack {
            FolderList(folder: documents, selection: $selection, reload: reload + imports)
                .toolbar {
                    Button("Import") { importing = true }
                    if gear { SettingsMenu() }
                }
        }
        .sheet(isPresented: $importing) { CopyPicker(done: add) }
        if !error.isEmpty { Text(error).foregroundColor(.red) }
    }

    func add(_ urls: [URL]) {
        let fm = FileManager.default
        var target = documents
        // Never overwrite; split parts must keep their names, so use a new folder
        if urls.contains(where: { fm.fileExists(atPath: documents.appendingPathComponent($0.lastPathComponent).path) }) {
            target = documents.appendingPathComponent("Import-\(Int(Date().timeIntervalSince1970))")
        }
        do {
            try fm.createDirectory(at: target, withIntermediateDirectories: true)
            for u in urls { try fm.moveItem(at: u, to: target.appendingPathComponent(u.lastPathComponent)) }
            error = ""
        } catch let e {
            error = e.localizedDescription
        }
        imports += 1
    }
}

struct PickSheet: View {
    let done: ([URL]) -> Void
    @State private var selection: Set<URL> = []
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack {
            Browser(selection: $selection)
            Button("Use \(selection.count) selected") {
                done(selection.sorted { $0.path < $1.path })
                dismiss()
            }.disabled(selection.isEmpty).padding()
        }
    }
}

struct ExplorerView: View {
    @State private var selection: Set<URL> = []
    @State private var password = ""
    @State private var status = ""
    @State private var busy = false
    @State private var reload = 0
    @AppStorage("detect") private var detect = false

    var body: some View {
        VStack(spacing: 8) {
            Browser(selection: $selection, reload: reload, gear: true)
            SecureField("Password (optional)", text: $password).textFieldStyle(.roundedBorder).padding(.horizontal)
            Button(busy ? "Extracting…" : "Extract selected") { Task { await extract() } }
                .buttonStyle(.borderedProminent).disabled(selection.isEmpty || busy)
            if !status.isEmpty { Text(status).font(.caption).lineLimit(5) }
        }
        .padding(.bottom, 8)
    }

    func matches(_ s: String, _ pattern: String) -> Bool {
        s.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
    }

    // Any part of a split set leads to its first volume
    func firstPart(_ url: URL) -> URL {
        let name = url.lastPathComponent
        if matches(name, #"\.\d{3}$"#) { return url.deletingPathExtension().appendingPathExtension("001") }
        if matches(name, #"\.r\d\d$"#) { return url.deletingPathExtension().appendingPathExtension("rar") }
        if let r = name.range(of: #"\.part\d+\.rar$"#, options: [.regularExpression, .caseInsensitive]) {
            let width = name[r].filter(\.isNumber).count
            let first = name[..<r.lowerBound] + ".part" + String(format: "%0*d", Int32(width), 1) + ".rar"
            return url.deletingLastPathComponent().appendingPathComponent(String(first))
        }
        return url
    }

    func extract() async {
        busy = true
        UIApplication.shared.isIdleTimerDisabled = true
        defer { busy = false; reload += 1; UIApplication.shared.isIdleTimerDisabled = false }
        let fm = FileManager.default
        var archives: Set<URL> = []
        for url in selection {
            let inside = url.hasDirectoryPath
                ? (fm.enumerator(at: url, includingPropertiesForKeys: nil)?.allObjects as? [URL] ?? [])
                : [url]
            for f in inside where matches(f.lastPathComponent, #"\.(zip|7z|rar|tar|gz|tgz|bz2|xz|iso|001|r\d\d|\d{3})$"#) {
                archives.insert(firstPart(f))
            }
        }
        var ok = 0
        var failed: [String] = []
        for (i, archive) in archives.sorted(by: { $0.path < $1.path }).enumerated() {
            status = "Extracting \(archive.lastPathComponent)…"
            let out = archive.deletingLastPathComponent().appendingPathComponent(
                "\(archive.deletingPathExtension().lastPathComponent)-\(Int(Date().timeIntervalSince1970))-\(i)")
            if detect, password.isEmpty, await Engine.shared.needsPassword(archive.path) {
                failed.append("\(archive.lastPathComponent): enter the password")
                continue
            }
            let problem = await Engine.shared.extract(archive.path, to: out.path, password: password)
            if let problem {
                try? fm.removeItem(at: out)
                failed.append("\(archive.lastPathComponent): \(problem)")
            } else {
                ok += 1
            }
        }
        selection = []
        status = archives.isEmpty ? "No archives in the selection."
            : "Extracted \(ok)." + (failed.isEmpty ? "" : " Failed: \(failed.joined(separator: "; "))")
    }
}
