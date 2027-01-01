import SwiftUI
import UniformTypeIdentifiers

@main struct UnpackerApp: App {
    var body: some Scene { WindowGroup { RootView() }
    }
}

// 7-Zip has global state, so the actor runs one job at a time.
actor Engine {
    static let shared = Engine()
    // Returns nil on success, otherwise the reason
    func extract(_ archive: String, to out: String, password: String) -> String? {
        guard archive.lowercased().hasSuffix(".rar"), !UserDefaults.standard.bool(forKey: "rar7z") else {
            let code = run(["x", "-y", "-bd", "-p\(password)", "-o\(out)", "--", archive])
            return code == 0 ? nil : "7-Zip error \(code): password, missing part or damaged"
        }
        let wide = password.unicodeScalars.map { Int32($0.value) } + [0]
        let code = run_unrar(archive, out + "/", wide)
        let reasons: [Int32: String] = [11: "not enough memory (dictionary too large)", 12: "bad data or wrong password",
            15: "cannot open a volume (missing part?)", 16: "cannot create a file (name too long?)",
            19: "write error (storage full?)", 22: "password required", 24: "wrong password"]
        return code == 0 ? nil : "UnRAR error \(code): \(reasons[code] ?? "extraction failed")"
    }

    func needsPassword(_ path: String) -> Bool {
        if path.lowercased().hasSuffix(".rar") { return unrar_encrypted(path) != 0 }
        let log = FileManager.default.temporaryDirectory.appendingPathComponent("list.txt").path
        fflush(stdout)
        let saved = dup(1), file = creat(log, 0o600)
        dup2(file, 1)
        let code = run(["l", "-slt", "-p", "--", path])
        fflush(stdout)
        dup2(saved, 1); close(file); close(saved)
        let text = (try? String(decoding: Data(contentsOf: URL(fileURLWithPath: log)), as: UTF8.self)) ?? ""
        return code != 0 || text.contains("Encrypted = +")
    }

    func run(_ args: [String]) -> Int32 {
        var argv: [UnsafeMutablePointer<CChar>?] = (["7zz"] + args).map { strdup($0) }
        defer { argv.forEach { free($0) } }
        return argv.withUnsafeMutableBufferPointer { run7z(Int32($0.count), $0.baseAddress) }
    }
}

struct ContentView: View {
    @State private var files: [URL] = []
    @State private var mode = 1  // 0 extract, 1 create, 2 PAR2
    private var creating: Bool { mode == 1 }
    @State private var parity = false
    @State private var percent = 10
    @State private var repair = true
    @State private var picking = false
    @State private var busy = false
    @State private var password = ""
    @State private var format = "7z"
    @State private var split = ""
    @State private var name = "Archive"
    @State private var status = ""

    var body: some View {
        NavigationStack {
            Form {
                Picker("Mode", selection: $mode) {
                    Text("Create").tag(1)
                    Text("PAR2").tag(2)
                }.pickerStyle(.segmented)
                Section {
                    Button("Choose files") { picking = true }
                    ForEach(files, id: \.self) { Text($0.lastPathComponent) }
                } footer: {
                    if !creating { Text("Select ALL parts, plus the .par2 files for PAR2.") }
                }
                Section {
                    if mode == 2 {
                        Toggle("Repair if damaged", isOn: $repair)
                    } else {
                        SecureField("Password (optional)", text: $password)
                    }
                    if creating {
                        TextField("Archive name", text: $name)
                        Picker("Format", selection: $format) {
                            Text("7z").tag("7z")
                            Text("zip").tag("zip")
                        }
                        TextField("Split size in MB (empty = no split)", text: $split)
                            .keyboardType(.numberPad)
                        Toggle("Add PAR2 recovery files", isOn: $parity)
                        if parity { Stepper("Redundancy: \(percent)%", value: $percent, in: 1...50) }
                    }
                }
                Button(["Extract", "Create archive", "Verify"][mode]) { Task { await start() } }
                    .disabled(files.isEmpty || busy)
                if busy { ProgressView("Working… keep the app open") }
                Text(status)
            }
            .navigationTitle("Unpacker")
            .disabled(busy)
            .onChange(of: mode) { _ in files = []; status = "" }
            .sheet(isPresented: $picking) {
                PickSheet { urls in files = urls; status = "" }
            }
        }
    }

    // First volume of a set: .001, .part1.rar, .rar, otherwise the file itself
    func firstVolume(_ urls: [URL]) -> URL {
        let sorted = urls.sorted { $0.lastPathComponent < $1.lastPathComponent }
        for pattern in [#"\.001$"#, #"\.part0*1\.rar$"#, #"\.(rar|zip|7z)$"#] {
            if let hit = sorted.first(where: {
                $0.lastPathComponent.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
            }) { return hit }
        }
        return sorted[0]
    }

    func verify(_ work: URL) async throws -> String {
        let fix = repair
        return try await Task.detached { () throws -> String in
            let set = try Par2Set(folder: work)
            let st = try set.verify()
            if st.isComplete { return "All files are OK." }
            let report = st.files.filter { !$0.intact }
                .map { "\($0.name): \($0.missing) bad blocks" + ($0.exists ? "" : " (not found by name)") }
                .joined(separator: "\n")
            let summary = "\(report)\nNeed \(st.missing) recovery blocks, have \(st.recovery)."
            guard fix, st.canRepair else { return "Damaged.\n" + summary }
            try set.repair(st) { _ in }
            guard try set.verify().isComplete else { return "Repair failed.\n" + summary }
            let fm = FileManager.default
            let out = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("Repaired-\(Int(Date().timeIntervalSince1970))")
            for f in st.files {
                let dest = out.appendingPathComponent(f.name)
                try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
                try fm.copyItem(at: work.appendingPathComponent(f.name), to: dest)
            }
            return "Repaired. Saved in \(out.lastPathComponent)."
        }.value
    }

    func start() async {
        busy = true
        UIApplication.shared.isIdleTimerDisabled = true
        defer { busy = false; UIApplication.shared.isIdleTimerDisabled = false }
        let fm = FileManager.default
        let work = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: work) }
        do {
            try fm.createDirectory(at: work, withIntermediateDirectories: true)
            var local: [URL] = []
            for url in files {
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                let copy = work.appendingPathComponent(url.lastPathComponent)
                try fm.copyItem(at: url, to: copy)
                local.append(copy)
            }
            if mode == 2 {
                status = try await verify(work)
                return
            }
            let docs = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
            let stamp = Int(Date().timeIntervalSince1970)
            let base = creating ? name : firstVolume(local).deletingPathExtension().lastPathComponent
            let out = docs.appendingPathComponent("\(base)-\(stamp)")
            try fm.createDirectory(at: out, withIntermediateDirectories: true)

            var args: [String]
            if creating {
                args = ["a", "-t\(format)", "-y", "-bd"]
                if !password.isEmpty {
                    args.append("-p\(password)")
                    args.append(format == "7z" ? "-mhe=on" : "-mem=AES256")
                }
                if let mb = Int(split), mb > 0 { args.append("-v\(mb)m") }
                args += ["--", out.appendingPathComponent("\(name).\(format)").path]
                args += local.map(\.path)
            } else {
                // -p is always passed so 7-Zip never waits for keyboard input
                args = ["x", "-y", "-bd", "-p\(password)", "-o\(out.path)", "--", firstVolume(local).path]
            }
            let code = await Engine.shared.run(args)
            if code == 0 && creating && parity {
                let made = try fm.contentsOfDirectory(at: out, includingPropertiesForKeys: nil)
                let base = out.appendingPathComponent("\(name).\(format)")
                let pct = percent
                try await Task.detached { try Par2Create.create(files: made, base: base, percent: pct) }.value
            }
            if code == 0 {
                status = "Done. Files app → On My iPhone → Unpacker → \(out.lastPathComponent)"
            } else {
                try? fm.removeItem(at: out)
                status = "Failed (code \(code)). Check password and that all parts are selected."
            }
        } catch {
            status = error.localizedDescription
        }
    }
}
