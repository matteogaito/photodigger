import Foundation
let t = FileManager.default.temporaryDirectory
let p = t.appendingPathComponent("probe2-xyz")
try? FileManager.default.createDirectory(at: p, withIntermediateDirectories: true)
let f = p.appendingPathComponent("x.raw")
try! Data([1]).write(to: f)
print("file /var path:        ", f.path)
print("fileExists /var:       ", FileManager.default.fileExists(atPath: f.path))
print("fileExists /private:   ", FileManager.default.fileExists(atPath: f.resolvingSymlinksInPath().path))
var isDir: ObjCBool = false
print("exists check result:   ", FileManager.default.fileExists(atPath: f.path, isDirectory: &isDir))
