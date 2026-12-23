import Foundation
import Testing
@testable import WaylineSystemProxy

@Test func helperReuseChecksEverySignedSlice() throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: folder) }

    func run(_ tool: String, _ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        process.currentDirectoryURL = folder
        try process.run()
        process.waitUntilExit()
        try #require(process.terminationStatus == 0)
    }

    let identifier = "local.wayline.test.helper"
    let requirement = "identifier \"\(identifier)\""
    func slice(_ name: String, arch: String, value: Int) throws {
        try "int main(void) { return \(value); }".write(
            to: folder.appending(path: "helper.c"), atomically: true, encoding: .utf8)
        try run("/usr/bin/cc", ["-arch", arch, "helper.c", "-o", name])
        try run("/usr/bin/codesign", ["-f", "-s", "-", "-i", identifier, name])
    }

    try slice("intel", arch: "x86_64", value: 0)
    try slice("arm", arch: "arm64", value: 0)
    try slice("arm-changed", arch: "arm64", value: 1)
    try run("/usr/bin/lipo", ["-create", "intel", "arm", "-output", "original"])
    try run("/usr/bin/lipo", ["-create", "intel", "arm", "-segalign", "arm64", "8000", "-output", "repacked"])
    try run("/usr/bin/lipo", ["-create", "intel", "arm-changed", "-output", "changed"])

    let installed = folder.appending(path: "original")
    let repacked = folder.appending(path: "repacked")
    #expect(!FileManager.default.contentsEqual(atPath: installed.path, andPath: repacked.path))
    try HelperCode.verify(installed: installed, bundled: repacked, requirement: requirement)
    for name in ["changed", "intel"] {
        #expect(throws: HelperFailure.version) {
            try HelperCode.verify(installed: installed, bundled: folder.appending(path: name), requirement: requirement)
        }
    }
    #expect(throws: HelperFailure.identity) {
        try HelperCode.verify(installed: installed, bundled: repacked, requirement: "identifier \"wrong.helper\"")
    }
    try run("/usr/bin/codesign", ["--remove-signature", "intel"])
    let unsigned = folder.appending(path: "intel")
    #expect(throws: HelperFailure.identity) {
        try HelperCode.verify(installed: unsigned, bundled: unsigned, requirement: requirement)
    }
}
