import Foundation
let dir = FileManager.default.temporaryDirectory.appendingPathComponent("pd-probe-\(UUID().uuidString)", isDirectory: true)
try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
let f = dir.appendingPathComponent("x")
try! Data("hi".utf8).write(to: f)
do {
    let data = try f.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
    print("bookmarkData OK, bytes:", data.count)
    var stale = false
    do {
        let url = try URL(resolvingBookmarkData: data, options: [], relativeTo: nil, bookmarkDataIsStale: &stale)
        print("resolve OK:", url.path, "exists:", FileManager.default.fileExists(atPath: url.path))
    } catch {
        print("resolve FAILED:", error)
    }
} catch {
    print("bookmarkData FAILED:", error)
}
try? FileManager.default.removeItem(at: dir)
