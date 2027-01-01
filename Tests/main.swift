import Foundation
let fm = FileManager.default
let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
try fm.createDirectory(at: dir, withIntermediateDirectories: true)
let files = ["a.bin", "b.bin"].map { dir.appendingPathComponent($0) }
for f in files { try Data((0..<300_000).map { _ in UInt8.random(in: 0...255) }).write(to: f) }
try Par2Create.create(files: files, base: dir.appendingPathComponent("t"), percent: 10)
precondition(try Par2Set(folder: dir).verify().isComplete)
var d = try Data(contentsOf: files[0]); d[1000] ^= 1; try d.write(to: files[0])
let set = try Par2Set(folder: dir)
let bad = try set.verify()
precondition(!bad.isComplete && bad.canRepair)
try set.repair(bad) { _ in }
precondition(try set.verify().isComplete)
print("PAR2 OK")
