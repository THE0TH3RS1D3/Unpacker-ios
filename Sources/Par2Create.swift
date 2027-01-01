import Foundation
import CryptoKit
import zlib

enum Par2Create {
    static func le(_ v: Int, _ n: Int) -> Data { Data((0..<n).map { UInt8((v >> (8 * $0)) & 255) }) }
    static func md5(_ d: Data) -> Data { Data(Insecure.MD5.hash(data: d)) }
    static func pad(_ d: Data) -> Data { d + Data(count: (4 - d.count % 4) % 4) }

    static func create(files: [URL], base: URL, percent: Int) throws {
        struct Input { let url: URL; let name: Data; let length: Int; let short: Data; let id: Data }
        var inputs = try files.map { url -> Input in
            let h = try FileHandle(forReadingFrom: url); defer { try? h.close() }
            let short = md5(try h.read(upToCount: 16384) ?? Data())
            let length = Int(try h.seekToEnd())
            let name = Data(url.lastPathComponent.utf8)
            return Input(url: url, name: name, length: length, short: short, id: md5(short + le(length, 8) + name))
        }
        // The spec orders file IDs as little-endian 128-bit numbers
        inputs.sort { $0.id.reversed().lexicographicallyPrecedes($1.id.reversed()) }
        let total = inputs.reduce(0) { $0 + $1.length }
        let size = max(4096, (total / 1000 + 4) / 4 * 4)
        let slices = inputs.reduce(0) { $0 + ($1.length + size - 1) / size }
        guard slices > 0, slices <= 32768 else { throw Failure("Nothing to protect, or too many files.") }
        let count = max(1, (slices * percent + 99) / 100)
        let main = le(size, 8) + le(inputs.count, 4) + inputs.reduce(Data()) { $0 + $1.id }
        let set = md5(main)
        func packet(_ type: String, _ body: Data) -> Data {
            var t = Data(type.utf8); t.append(Data(count: 16 - t.count))
            let hashed = set + t + body
            return Data("PAR2\0PKT".utf8) + le(64 + body.count, 8) + md5(hashed) + hashed
        }
        var meta = packet("PAR 2.0\0Main", main) + packet("PAR 2.0\0Creator", pad(Data("Unpacker".utf8)))

        let vol = base.appendingPathExtension("vol0+\(count).par2")
        FileManager.default.createFile(atPath: vol.path, contents: nil)
        let out = try FileHandle(forWritingTo: vol); defer { try? out.close() }

        // Several passes keep recovery buffers near 200 MB
        let batch = max(1, 200_000_000 / size)
        for first in stride(from: 0, to: count, by: batch) {
            let exps = Array(first..<min(count, first + batch))
            var rec = exps.map { _ in [UInt16](repeating: 0, count: size / 2) }
            var n = 0
            for f in inputs {
                let h = try FileHandle(forReadingFrom: f.url); defer { try? h.close() }
                var full = Insecure.MD5()
                var checks = Data()
                for _ in 0..<((f.length + size - 1) / size) {
                    try autoreleasepool {
                        var d = try h.read(upToCount: size) ?? Data()
                        full.update(data: d)
                        d.append(Data(count: size - d.count))
                        if first == 0 {
                            let crc = d.withUnsafeBytes { crc32(0, $0.bindMemory(to: Bytef.self).baseAddress, uInt($0.count)) }
                            checks += md5(d) + le(Int(crc), 4)
                        }
                        repeat { n += 1 } while n % 3 == 0 || n % 5 == 0 || n % 17 == 0 || n % 257 == 0
                        let words = d.withUnsafeBytes { Array($0.bindMemory(to: UInt16.self)) }
                        let base = n
                        rec.withUnsafeMutableBufferPointer { p in
                            DispatchQueue.concurrentPerform(iterations: p.count) { j in
                                GF.mulAdd(&p[j], words, GF.pow(base * exps[j]))
                            }
                        }
                    }
                }
                if first == 0 {
                    meta += packet("PAR 2.0\0FileDesc", f.id + Data(full.finalize()) + f.short + le(f.length, 8) + pad(f.name))
                    meta += packet("PAR 2.0\0IFSC", f.id + checks)
                }
            }
            if first == 0 {
                try out.write(contentsOf: meta)
                try meta.write(to: base.appendingPathExtension("par2"))
            }
            for (j, e) in exps.enumerated() {
                let data = rec[j].withUnsafeBufferPointer { Data(buffer: $0) }
                try out.write(contentsOf: packet("PAR 2.0\0RecvSlic", le(e, 4) + data))
            }
        }
    }
}
