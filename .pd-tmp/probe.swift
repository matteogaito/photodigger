import Foundation
let t = FileManager.default.temporaryDirectory
print("temp:", t.path)
print("resolved:", t.resolvingSymlinksInPath().path)
let p = t.appendingPathComponent("probe-does-not-exist")
print("resolved nested (absent):", p.resolvingSymlinksInPath().path)
try? FileManager.default.createDirectory(at: p, withIntermediateDirectories: true)
print("resolved nested (present):", p.resolvingSymlinksInPath().path)
let f = p.appendingPathComponent("x.raw")
try? Data([1]).write(to: f)
print("resolved file:", f.resolvingSymlinksInPath().path)
