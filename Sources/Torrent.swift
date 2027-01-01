import Foundation
import CryptoKit

indirect enum Ben { case int(Int), str(Data), list([Ben]), dict([Data: Ben]) }

struct Torrent {
    struct File { let parts: [String]; let length: Int; var path: String { parts.joined(separator: "/") } }
    var name = "", infoHash = "", pieceLength = 0, multi = false
    var pieces: [Data] = [], files: [File] = [], info: [String] = []
    var total: Int { files.reduce(0) { $0 + $1.length } }

    struct Result { var status: [String] = [], log: [String] = [], errors = 0 }

    init(data: Data) throws {
        let b = [UInt8](data)
        var i = 0
        var span: Range<Int>?
        let bad = Failure("Not a valid .torrent file.")
        func number(_ end: Character) throws -> Int {
            guard let e = b[i...].firstIndex(of: end.asciiValue!),
                  let n = Int(String(decoding: b[i..<e], as: UTF8.self)) else { throw bad }
            i = e + 1
            return n
        }
        func parse(_ depth: Int) throws -> Ben {
            guard depth < 64, i < b.count else { throw bad }
            switch Character(UnicodeScalar(b[i])) {
            case "i": i += 1; return .int(try number("e"))
            case "l":
                i += 1; var a: [Ben] = []
                while i < b.count, b[i] != 101 { a.append(try parse(depth + 1)) }
                guard i < b.count else { throw bad }
                i += 1; return .list(a)
            case "d":
                i += 1; var d: [Data: Ben] = [:]
                while i < b.count, b[i] != 101 {
                    guard case .str(let k) = try parse(depth + 1) else { throw bad }
                    let start = i
                    d[k] = try parse(depth + 1)
                    if depth == 0, k == Data("info".utf8) { span = start..<i }
                }
                guard i < b.count else { throw bad }
                i += 1; return .dict(d)
            default:
                let n = try number(":")
                guard n >= 0, n <= b.count - i else { throw bad }
                i += n; return .str(Data(b[(i - n)..<i]))
            }
        }
        func get(_ d: [Data: Ben], _ k: String) -> Ben? { d[Data(k.utf8)] }
        func text(_ v: Ben?) -> String? { if case .str(let s)? = v { return String(decoding: s, as: UTF8.self) }; return nil }
        guard case .dict(let root) = try parse(0), case .dict(let inf)? = get(root, "info"), let r = span,
              let n = text(get(inf, "name.utf-8") ?? get(inf, "name")),
              case .int(let pl)? = get(inf, "piece length"), pl > 0,
              case .str(let p)? = get(inf, "pieces"), p.count % 20 == 0 else { throw bad }
        name = n; pieceLength = pl
        pieces = stride(from: 0, to: p.count, by: 20).map { p.subdata(in: $0..<($0 + 20)) }
        infoHash = Self.hex(Insecure.SHA1.hash(data: Data(b[r])))
        if case .int(let len)? = get(inf, "length") {
            files = [File(parts: [n], length: len)]
        } else {
            guard case .list(let list)? = get(inf, "files") else { throw bad }
            multi = true
            files = try list.map { item in
                guard case .dict(let f) = item, case .int(let len)? = get(f, "length"),
                      case .list(let parts)? = get(f, "path.utf-8") ?? get(f, "path") else { throw bad }
                return File(parts: parts.compactMap { text($0) }, length: len)
            }
        }
        var sum = 0
        for f in files {
            guard f.length >= 0, f.length <= 1 << 50 else { throw bad }
            sum += f.length
        }
        info = ["Name: \(name)", "Size: \(sum) bytes in \(files.count) file(s)",
                "Pieces: \(pieces.count) × \(pieceLength) bytes", "Info hash: \(infoHash)"]
        for (key, label) in [("announce", "Announce"), ("comment", "Comment"), ("created by", "Created by")] {
            if let v = text(get(root, key)) { info.append("\(label): \(v)") }
        }
        if case .int(1)? = get(inf, "private") { info.append("Private torrent") }
    }

    static func hex<S: Sequence>(_ s: S) -> String where S.Element == UInt8 { s.map { String(format: "%02x", $0) }.joined() }

    func locate(_ f: File, in roots: [URL]) -> URL? {
        guard f.parts.allSatisfy({ !["", ".", ".."].contains($0) && !$0.contains("/") && !$0.contains("\\") }) else { return nil }
        var candidates: [URL] = []
        for root in roots {
            let tail = f.parts.joined(separator: "/")
            if multi { candidates.append(root.appendingPathComponent(name + "/" + tail)) }
            candidates.append(root.appendingPathComponent(tail))
            if !multi || root.lastPathComponent == f.parts.last { candidates.append(root) }
        }
        return candidates.first {
            var dir: ObjCBool = false
            return FileManager.default.fileExists(atPath: $0.path, isDirectory: &dir) && !dir.boolValue
        }
    }

    func verify(roots: [URL], detail: Bool, progress: (Double) -> Void = { _ in }) throws -> Result {
        var res = Result()
        var bad = Set<Int>(), missing = Set<Int>(), inPiece: [Int] = []
        var hasher = Insecure.SHA1(), filled = 0, index = 0, hole = false, done = 0, shown = 0
        func fail(_ s: String) { res.errors += 1; res.log.append(s) }
        func finish() {
            let digest = Data(hasher.finalize())
            let ok = !hole && index < pieces.count && digest == pieces[index]
            if !ok { fail("Piece \(index) bad"); bad.formUnion(inPiece) }
            if detail { res.log.append("Piece \(index) SHA1 \(Self.hex(digest))") }
            index += 1; filled = 0; hole = false; inPiece = []
            hasher = Insecure.SHA1()
        }
        for (fi, f) in files.enumerated() {
            var handle: FileHandle?
            if let url = locate(f, in: roots), let h = try? FileHandle(forReadingFrom: url) {
                handle = h
                let size = (try? h.seekToEnd()) ?? 0
                try h.seek(toOffset: 0)
                if size != UInt64(f.length) { fail("Length mismatch: \(f.path)"); bad.insert(fi) }
            } else {
                missing.insert(fi); fail("Missing: \(f.path)")
            }
            defer { try? handle?.close() }
            var left = f.length
            while left > 0 {
                try Task.checkCancellation()
                let n = min(left, pieceLength - filled, 4 << 20)
                var got = 0
                autoreleasepool {
                    while got < n, let c = try? handle?.read(upToCount: n - got), !c.isEmpty {
                        hasher.update(data: c); got += c.count
                    }
                }
                if got < n { hole = true; bad.insert(fi) }
                if inPiece.last != fi { inPiece.append(fi) }
                filled += n; left -= n; done += n
                if filled == pieceLength { finish() }
                let pct = Int(Double(done) / Double(max(total, 1)) * 100)
                if pct != shown { shown = pct; progress(Double(pct) / 100) }
            }
        }
        if filled > 0 { finish() }
        if index != pieces.count { fail("Torrent lists \(pieces.count) pieces, content gives \(index)") }
        res.status = files.indices.map { missing.contains($0) ? "MISSING" : bad.contains($0) ? "BAD" : "ok" }
        return res
    }
}
