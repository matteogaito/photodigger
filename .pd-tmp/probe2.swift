import Foundation
import AppKit
let dir = FileManager.default.temporaryDirectory.appendingPathComponent("pd-probe-\(UUID().uuidString)", isDirectory: true)
try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
let f = dir.appendingPathComponent("x")
try! Data("hi".utf8).write(to: f)
let data = try! f.bookmarkData()
var stale = false
let url = try! URL(resolvingBookmarkData: data, options: [], relativeTo: nil, bookmarkDataIsStale: &stale)
print("startAccessing (plain bookmark):", url.startAccessingSecurityScopedResource())
