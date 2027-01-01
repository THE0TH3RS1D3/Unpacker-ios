import SwiftUI
import CryptoKit

struct TorrentView: View {
    @State private var torrent: Torrent?
    @State private var roots: [URL] = []
    @State private var result: Torrent.Result?
    @State private var target = 0  // 0 torrent, 1 folder, 2 files
    @State private var picking = false
    @State private var detail = false
    @State private var problemsFirst = false
    @State private var progress = 0.0
    @State private var job: Task<Void, Never>?
    @State private var message = ""

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Button("Choose .torrent") { pick(0) }
                    Button("Choose content folder") { pick(1) }
                    Button("Choose content file(s)") { pick(2) }
                    ForEach(roots, id: \.self) { Text($0.lastPathComponent) }
                    Toggle("Log every piece hash", isOn: $detail)
                }
                if let t = torrent {
                    Section("Info") { ForEach(t.info, id: \.self) { Text($0).textSelection(.enabled) } }
                    Section {
                        if job != nil {
                            ProgressView(value: progress)
                            Button("Cancel", role: .destructive) { job?.cancel() }
                        } else {
                            Button("Verify content") { verify(t) }.disabled(roots.isEmpty)
                        }
                        Text(message)
                        if result != nil { ShareLink("Share report", item: report(t)) }
                    }
                    Section("Files") {
                        Toggle("Problems first", isOn: $problemsFirst)
                        ForEach(order(t), id: \.self) { i in
                            HStack {
                                Text("\(t.files[i].path)\n\(t.files[i].length) bytes").font(.caption)
                                Spacer()
                                if let s = result?.status[i] { Text(s).foregroundColor(s == "ok" ? .green : .red) }
                            }
                        }
                    }
                    if let log = result?.log, !log.isEmpty {
                        Section("Log") {
                            Text("Files sharing a piece with a broken file can show BAD too.")
                            ForEach(Array(log.prefix(500).enumerated()), id: \.offset) { Text($0.element).font(.caption) }
                        }
                    }
                }
            }
            .navigationTitle("Torrent check")
            .fileImporter(isPresented: $picking, allowedContentTypes: target == 1 ? [.folder] : [.item],
                          allowsMultipleSelection: target == 2) { picked in
                guard let urls = try? picked.get(), let first = urls.first else { return }
                job?.cancel(); result = nil; message = ""
                if target != 0 { roots = urls; return }
                let scoped = first.startAccessingSecurityScopedResource()
                defer { if scoped { first.stopAccessingSecurityScopedResource() } }
                do { torrent = try Torrent(data: Data(contentsOf: first)) }
                catch { torrent = nil; message = error.localizedDescription }
            }
        }
    }

    func pick(_ t: Int) { target = t; picking = true }

    func order(_ t: Torrent) -> [Int] {
        guard problemsFirst, let s = result?.status else { return Array(t.files.indices) }
        return t.files.indices.filter { s[$0] != "ok" } + t.files.indices.filter { s[$0] == "ok" }
    }

    func report(_ t: Torrent) -> String {
        let r = result ?? Torrent.Result()
        let rows = t.files.indices.map { "\(r.status[$0])  \(t.files[$0].length)  \(t.files[$0].path)" }
        return (t.info + [""] + rows + [""] + r.log + [message]).joined(separator: "\n")
    }

    func verify(_ t: Torrent) {
        let urls = roots, all = detail
        result = nil; progress = 0; message = ""
        UIApplication.shared.isIdleTimerDisabled = true
        job = Task {
            let work = Task.detached { () throws -> Torrent.Result in
                let scoped = urls.filter { $0.startAccessingSecurityScopedResource() }
                defer { scoped.forEach { $0.stopAccessingSecurityScopedResource() } }
                return try t.verify(roots: urls, detail: all) { p in Task { @MainActor in progress = p } }
            }
            do {
                let r = try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
                result = r
                message = r.errors == 0 ? "Torrent is good." : "Torrent has errors (\(r.errors))."
            } catch {
                message = "Cancelled or failed."
            }
            job = nil
            UIApplication.shared.isIdleTimerDisabled = false
        }
    }
}

struct SHA1View: View {
    @State private var picking = false
    @State private var expected = ""
    @State private var hash = ""
    @State private var busy = false

    var body: some View {
        NavigationStack {
            Form {
                TextField("Compare with (optional)", text: $expected)
                    .autocorrectionDisabled().textInputAutocapitalization(.never)
                Button("Choose file to hash") { picking = true }.disabled(busy)
                if busy { ProgressView() }
                Text(hash).font(.system(.body, design: .monospaced)).textSelection(.enabled)
                let want = expected.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if !want.isEmpty && hash.count == 40 { Text(want == hash ? "MATCH" : "MISMATCH") }
            }
            .navigationTitle("SHA1")
            .fileImporter(isPresented: $picking, allowedContentTypes: [.item]) { picked in
                guard let url = try? picked.get() else { return }
                busy = true; hash = ""
                Task {
                    hash = await Task.detached { () -> String in
                        let scoped = url.startAccessingSecurityScopedResource()
                        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                        guard let h = try? FileHandle(forReadingFrom: url) else { return "Cannot open file" }
                        var sha = Insecure.SHA1()
                        while autoreleasepool(invoking: { () -> Bool in
                            guard let c = try? h.read(upToCount: 4 << 20), !c.isEmpty else { return false }
                            sha.update(data: c); return true
                        }) {}
                        return Torrent.hex(sha.finalize())
                    }.value
                    busy = false
                }
            }
        }
    }
}
