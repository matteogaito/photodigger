import Foundation
let fm = FileManager.default
let dir = URL(fileURLWithPath: ".pd-dd", isDirectory: true)
let f = dir.appendingPathComponent("wtest-\(UUID().uuidString).txt")
try! fm.createFile(atPath: f.path, contents: Data("hi".utf8))
print("wrote", f.path)
