import Foundation
print("env TMPDIR:", ProcessInfo.processInfo.environment["TMPDIR"] ?? "nil")
print("NSTemporaryDirectory:", NSTemporaryDirectory())
print("FileManager tmp:", FileManager.default.temporaryDirectory.path)
