import Foundation
import Testing
@testable import MuesliNativeApp

@Suite("AutoType input method install")
struct AutoTypeInputMethodInstallTests {
    private func bundle(_ url: URL, id: String) throws {
        let contents = url.appendingPathComponent("Contents")
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        let plist: [String: Any] = ["CFBundleIdentifier": id, "CFBundlePackageType": "APPL"]
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            .write(to: contents.appendingPathComponent("Info.plist"))
    }

    @Test("the copy from before the rename is found only when it is this app's input method")
    func legacyCopy() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("autotype-install-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let embedded = root.appendingPathComponent("Embedded/MuesliCotypist.app")
        let folder = root.appendingPathComponent("Input Methods")
        try bundle(embedded, id: "com.muesli.dev.a.inputmethod.Cotypist")

        #expect(AutoTypeService.legacyInputMethodCopy(in: folder, embedded: embedded, appName: "muesliDevA") == nil)

        // Another lane's copy with the same app name pattern is left alone.
        try bundle(folder.appendingPathComponent("muesliDevB Cotypist.app"), id: "com.muesli.dev.b.inputmethod.Cotypist")
        #expect(AutoTypeService.legacyInputMethodCopy(in: folder, embedded: embedded, appName: "muesliDevB") == nil)

        let legacy = folder.appendingPathComponent("muesliDevA Cotypist.app")
        try bundle(legacy, id: "com.muesli.dev.a.inputmethod.Cotypist")
        #expect(AutoTypeService.legacyInputMethodCopy(in: folder, embedded: embedded, appName: "muesliDevA")?.standardizedFileURL
            == legacy.standardizedFileURL)
    }
}
