import Foundation
import CryptoKit
let fm = FileManager.default
let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
try fm.createDirectory(at: dir, withIntermediateDirectories: true)
let files = ["a.bin", "b.bin"].map { dir.appendingPathComponent($0) }
for f in files { try Data((0..<300_000).map { _ in UInt8.random(in: 0...255) }).write(to: f) }
try Par2Create.create(files: files, base: dir.appendingPathComponent("t"), percent: 10)
let fresh = try Par2Set(folder: dir).verify()
precondition(fresh.isComplete)
var d = try Data(contentsOf: files[0]); d[1000] ^= 1; try d.write(to: files[0])
let set = try Par2Set(folder: dir)
let bad = try set.verify()
precondition(!bad.isComplete && bad.canRepair)
try set.repair(bad) { _ in }
let after = try set.verify()
precondition(after.isComplete)
print("PAR2 OK")

let blob = try Data(contentsOf: files[1])
var meta = Data("d4:infod6:lengthi300000e4:name5:b.bin12:piece lengthi300000e6:pieces20:".utf8)
meta += Data(Insecure.SHA1.hash(data: blob))
meta += Data("ee".utf8)
let checked = try Torrent(data: meta).verify(roots: [dir], detail: false)
precondition(checked.errors == 0)
print("Torrent OK")
