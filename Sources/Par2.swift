import Foundation
import CryptoKit

struct Failure: LocalizedError { let errorDescription: String?; init(_ s: String) { errorDescription = s } }

enum GF {
    static let tables: (exp: [UInt16], log: [Int]) = {
        var e = [UInt16](repeating: 0, count: 65535), l = [Int](repeating: 0, count: 65536), x = 1
        for i in 0..<65535 {
            e[i] = UInt16(x); l[x] = i
            x <<= 1; if x > 0xFFFF { x ^= 0x1100B }
        }
        return (e, l)
    }()
    static func pow(_ n: Int) -> UInt16 { tables.exp[n % 65535] }
    static func mul(_ a: UInt16, _ b: UInt16) -> UInt16 {
        a == 0 || b == 0 ? 0 : pow(tables.log[Int(a)] + tables.log[Int(b)])
    }
    static func inv(_ a: UInt16) -> UInt16 { pow(65535 - tables.log[Int(a)]) }
    static func mulAdd(_ d: inout [UInt16], _ s: [UInt16], _ c: UInt16) {
        if c == 0 { return }
        let lo = (0..<256).map { mul(c, UInt16($0)) }, hi = (0..<256).map { mul(c, UInt16($0 << 8)) }
        for i in 0..<d.count { d[i] ^= lo[Int(s[i] & 255)] ^ hi[Int(s[i] >> 8)] }
    }
}

struct FileState: Identifiable {
    let id: Data; let name: String; let length: Int; let md5: Data
    var hashes: [Data] = []
    var good: [Bool] = []
    var intact = false, exists = false
    var found: String?  // other file name holding this data
    var missing: Int { good.filter { !$0 }.count }
}

struct Status {
    var files: [FileState]; let recovery: Int
    var missing: Int { files.reduce(0) { $0 + $1.missing } }
    var isComplete: Bool { files.allSatisfy { $0.intact } }
    var canRepair: Bool { !isComplete && missing <= recovery }
}

struct Par2Set {
    let folder: URL
    var sliceSize = 0
    var files: [FileState] = []
    var recovery: [Int: Data] = [:]

    init(folder: URL) throws {
        self.folder = folder
        let pars = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension.lowercased() == "par2" }.sorted { $0.path < $1.path }
        var setID: Data?, main: Data?
        var desc: [Data: Data] = [:], ifsc: [Data: Data] = [:]
        var slices: [(Data, Data)] = []
        let magic = Data("PAR2\0PKT".utf8)
        for url in pars {
            let d = try Data(contentsOf: url, options: .alwaysMapped)
            var pos = 0
            while let r = d.range(of: magic, in: pos..<d.count) {
                let p = r.lowerBound
                pos = p + 1
                if p + 64 > d.count { break }
                let len = Self.int(d, p + 8, 8)
                guard len >= 64, len % 4 == 0, len <= d.count - p,
                      Data(Insecure.MD5.hash(data: d[(p+32)..<(p+len)])) == d[(p+16)..<(p+32)] else { continue }
                pos = p + len
                let sid = Data(d[(p+32)..<(p+48)])
                let type = String(decoding: d[(p+48)..<(p+64)], as: UTF8.self)
                let body = d[(p+64)..<(p+len)]
                if type.hasPrefix("PAR 2.0\0Main"), setID == nil, body.count >= 12 { setID = sid; main = Data(body) }
                else if type.hasPrefix("PAR 2.0\0FileDesc"), body.count > 56 { desc[sid + body.prefix(16)] = Data(body) }
                else if type.hasPrefix("PAR 2.0\0IFSC"), body.count >= 16 { ifsc[sid + body.prefix(16)] = Data(body) }
                else if type.hasPrefix("PAR 2.0\0RecvSlic"), body.count > 4 { slices.append((sid, body)) }
            }
        }
        guard let sid = setID, let m = main else { throw Failure("No valid PAR2 set found in this folder.") }
        sliceSize = Self.int(m, 0, 8)
        let count = Self.int(m, 8, 4)
        guard sliceSize > 0, sliceSize % 4 == 0, sliceSize <= 1 << 28,
              count <= 32768, m.count >= 12 + count * 16 else { throw Failure("Invalid or unsupported main packet.") }
        var total = 0
        for i in 0..<count {
            let id = Data(m[(12 + i*16)..<(28 + i*16)])
            guard let f = desc[sid + id], let h = ifsc[sid + id] else { throw Failure("PAR2 file information is incomplete.") }
            let length = Self.int(f, 48, 8)
            let name = String(decoding: f.dropFirst(56).prefix { $0 != 0 }, as: UTF8.self).replacingOccurrences(of: "\\", with: "/")
            guard !name.isEmpty, !name.hasPrefix("/"), !name.split(separator: "/").contains("..") else { throw Failure("Unsafe file name in PAR2.") }
            guard length >= 0, length <= 1 << 40 else { throw Failure("Invalid file length.") }
            let n = length / sliceSize + (length % sliceSize == 0 ? 0 : 1)
            total += n
            guard total <= 32768, h.count >= 16 + n * 20 else { throw Failure("Invalid slice checksums.") }
            var file = FileState(id: id, name: name, length: length, md5: Data(f[16..<32]))
            file.hashes = (0..<n).map { Data(h[(16 + $0*20)..<(32 + $0*20)]) }
            files.append(file)
        }
        for (s, body) in slices where s == sid && body.count == sliceSize + 4 {
            recovery[Self.int(Data(body.prefix(4)), 0, 4)] = Data(body.dropFirst(4))
        }
    }

    static func int(_ d: Data, _ at: Int, _ n: Int) -> Int {
        var v: UInt64 = 0
        for i in 0..<n { v |= UInt64(d[d.startIndex + at + i]) << (8 * i) }
        return Int(truncatingIfNeeded: v)
    }

    // Zero-padded read
    func read(_ url: URL, _ offset: Int, _ count: Int) throws -> Data {
        let h = try FileHandle(forReadingFrom: url)
        defer { try? h.close() }
        try h.seek(toOffset: UInt64(offset))
        var d = try h.read(upToCount: count) ?? Data()
        d.append(Data(count: count - d.count))
        return d
    }

    typealias Scan = (hashes: [Data], md5: Data, size: Int)

    func scan(_ url: URL, size: Int) throws -> Scan {
        let h = try FileHandle(forReadingFrom: url)
        defer { try? h.close() }
        var hashes: [Data] = [], whole = Insecure.MD5()
        while try autoreleasepool(invoking: { () -> Bool in
            guard var d = try h.read(upToCount: sliceSize), !d.isEmpty else { return false }
            whole.update(data: d)
            d.append(Data(count: sliceSize - d.count))
            hashes.append(Data(Insecure.MD5.hash(data: d)))
            return true
        }) {}
        return (hashes, Data(whole.finalize()), size)
    }

    func verify(progress: (String) -> Void = { _ in }) throws -> Status {
        var sizes: [String: Int] = [:]
        for u in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey], options: .skipsHiddenFiles) {
            let v = try u.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
            if v.isRegularFile == true, !["par2", "repairing"].contains(u.pathExtension.lowercased()) { sizes[u.lastPathComponent] = v.fileSize ?? 0 }
        }
        var cache: [String: Scan] = [:]
        func info(_ name: String) throws -> Scan? {
            if let c = cache[name] { return c }
            let url = folder.appendingPathComponent(name)
            guard FileManager.default.fileExists(atPath: url.path) else { return nil }
            progress("Checking \(name)")
            let c = try scan(url, size: url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
            cache[name] = c
            return c
        }
        let targets = Set(files.map { $0.name })
        var out = files
        for i in out.indices {
            var f = out[i]
            func matches(_ c: Scan) -> [Bool] { f.hashes.indices.map { $0 < c.hashes.count && c.hashes[$0] == f.hashes[$0] } }
            f.good = Array(repeating: false, count: f.hashes.count)
            if let c = try info(f.name) {
                f.exists = true
                f.good = matches(c)
                f.intact = c.size == f.length && c.md5 == f.md5
            }
            if !f.intact {
                // Exact renamed copy first
                for name in sizes.keys.sorted() where name != f.name && sizes[name] == f.length {
                    if let c = try info(name), c.md5 == f.md5 {
                        f.found = name
                        f.good = Array(repeating: true, count: f.hashes.count)
                        break
                    }
                }
                // Otherwise a renamed and damaged file with more good blocks
                if f.found == nil {
                    for name in sizes.keys.sorted() where !targets.contains(name) {
                        if let c = try info(name) {
                            let g = matches(c)
                            if g.filter({ $0 }).count > f.good.filter({ $0 }).count { f.found = name; f.good = g }
                        }
                    }
                }
            }
            out[i] = f
        }
        return Status(files: out, recovery: recovery.count)
    }

    func repair(_ st: Status, progress: (String) -> Void) throws {
        guard st.canRepair else { throw Failure("Not enough recovery blocks.") }
        // every input slice: file, index, log of its constant
        var all: [(file: Int, slice: Int, n: Int)] = []
        var n = 0
        for (fi, f) in st.files.enumerated() {
            for s in f.hashes.indices {
                repeat { n += 1 } while n % 3 == 0 || n % 5 == 0 || n % 17 == 0 || n % 257 == 0
                all.append((fi, s, n))
            }
        }
        let lost = all.filter { !st.files[$0.file].good[$0.slice] }
        let m = lost.count

        // Gauss-Jordan, picking only independent recovery blocks
        var basis: [(col: Int, v: [UInt16], t: [UInt16])] = []
        var used: [Int] = []
        for e in recovery.keys.sorted() where used.count < m {
            var v = lost.map { GF.pow($0.n * e) }
            var t = [UInt16](repeating: 0, count: m); t[used.count] = 1
            for b in basis { let c = v[b.col]; GF.mulAdd(&v, b.v, c); GF.mulAdd(&t, b.t, c) }
            guard let col = v.firstIndex(where: { $0 != 0 }) else { continue }
            let k = GF.inv(v[col])
            v = v.map { GF.mul($0, k) }; t = t.map { GF.mul($0, k) }
            for i in basis.indices {
                let c = basis[i].v[col]
                GF.mulAdd(&basis[i].v, v, c); GF.mulAdd(&basis[i].t, t, c)
            }
            basis.append((col, v, t)); used.append(e)
        }
        guard used.count == m else { throw Failure("Recovery blocks are not independent.") }

        let fm = FileManager.default
        let broken = st.files.indices.filter { !st.files[$0].intact }
        let temps = Dictionary(uniqueKeysWithValues: broken.map { ($0, folder.appendingPathComponent(st.files[$0].name + ".repairing")) })
        defer { temps.values.forEach { try? fm.removeItem(at: $0) } }
        func write(_ fi: Int, _ offset: Int, _ data: Data) throws {
            let h = try FileHandle(forWritingTo: temps[fi]!)
            defer { try? h.close() }
            try h.seek(toOffset: UInt64(offset))
            try h.write(contentsOf: data)
        }
        func words(_ d: Data) -> [UInt16] {
            var w = [UInt16](repeating: 0, count: d.count / 2)
            _ = w.withUnsafeMutableBytes { d.copyBytes(to: $0) }
            return w
        }
        func source(_ fi: Int) -> URL { folder.appendingPathComponent(st.files[fi].found ?? st.files[fi].name) }

        for fi in broken {
            progress("Copying good blocks of \(st.files[fi].name)")
            try fm.createDirectory(at: temps[fi]!.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: temps[fi]!)
            for (s, ok) in st.files[fi].good.enumerated() where ok {
                try autoreleasepool { try write(fi, s * sliceSize, read(source(fi), s * sliceSize, sliceSize)) }
            }
        }

        // Work in column chunks to bound memory (about 64 MB)
        let chunk = max(4, min(sliceSize, ((64 << 20) / max(m, 1)) & ~3))
        for off in stride(from: 0, to: m == 0 ? 0 : sliceSize, by: chunk) {
            progress("Repairing \(off * 100 / sliceSize)%")
            let len = min(chunk, sliceSize - off)
            var rhs = used.map { e -> [UInt16] in
                let d = recovery[e]!
                return words(d.subdata(in: (d.startIndex + off)..<(d.startIndex + off + len)))
            }
            for s in all where st.files[s.file].good[s.slice] {
                try autoreleasepool {
                    let w = words(try read(source(s.file), s.slice * sliceSize + off, len))
                    for j in 0..<m { GF.mulAdd(&rhs[j], w, GF.pow(s.n * used[j])) }
                }
            }
            for b in basis {
                var x = [UInt16](repeating: 0, count: len / 2)
                for j in 0..<m { GF.mulAdd(&x, rhs[j], b.t[j]) }
                let s = lost[b.col]
                try write(s.file, s.slice * sliceSize + off, x.withUnsafeBytes { Data($0) })
            }
        }

        // Check everything before touching the originals
        for fi in broken {
            let f = st.files[fi]
            let h = try FileHandle(forWritingTo: temps[fi]!)
            try h.truncate(atOffset: UInt64(f.length)); try h.close()
            let r = try FileHandle(forReadingFrom: temps[fi]!)
            defer { try? r.close() }
            var md = Insecure.MD5()
            while try autoreleasepool(invoking: { () -> Bool in
                guard let d = try r.read(upToCount: 1 << 20), !d.isEmpty else { return false }
                md.update(data: d); return true
            }) {}
            guard Data(md.finalize()) == f.md5 else { throw Failure("Repaired data failed its checksum: \(f.name)") }
        }
        for fi in broken {
            let dst = folder.appendingPathComponent(st.files[fi].name)
            if fm.fileExists(atPath: dst.path) {
                var old = dst.path + ".old", k = 2
                while fm.fileExists(atPath: old) { old = dst.path + ".old\(k)"; k += 1 }
                try fm.moveItem(atPath: dst.path, toPath: old)
            }
            try fm.moveItem(at: temps[fi]!, to: dst)
        }
        // Exact renamed copies are now restored under the right name, so remove the misnamed ones
        let targets = Set(st.files.map { $0.name })
        for fi in broken {
            let f = st.files[fi]
            guard let name = f.found, !targets.contains(name) else { continue }
            let url = folder.appendingPathComponent(name)
            if fm.fileExists(atPath: url.path), try scan(url, size: 0).md5 == f.md5 { try fm.removeItem(at: url) }
        }
    }
}
