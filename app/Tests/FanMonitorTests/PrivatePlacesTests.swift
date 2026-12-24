import AppKit
import Testing
@testable import FanMonitor

struct PrivatePlacesTests {
    private let home = "/Users/me"

    private func canRead(_ path: String, volumes: [String] = []) -> Bool { PrivatePlaces.canRead(path, home: home, volumes: volumes) }

    @Test(arguments: [
        "/Users/me/Documents/projects/tool/dist/Tool.app", "/Users/me/Desktop/Tool.app", "/Users/me/Downloads/Tool.app",
        "/Users/me/Library/Mobile Documents/com~apple~CloudDocs/Tool.app", "/Users/me/Library/CloudStorage/Dropbox/Tool.app",
        "/Users/me/Library/Containers/com.example.tool/Data/Tool.app", "/Users/me/Library/Group Containers/group.tool/Tool.app",
        "/Users/someone/Documents/Tool.app", "/Volumes/USB/Tool.app", "/Volumes/Server/Tool.app",
        "/private/var/folders/ab/cd/T/AppTranslocation/1234-5678/d/Tool.app",
        "/System/Volumes/Data/Users/me/Documents/Tool.app", "/system/volumes/DATA/users/ME/documents/Tool.app",
        "/System/Volumes/Data/Volumes/USB/Tool.app", "/USERS/me/DOCUMENTS/Tool.app", "/Users/me/document\u{17F}/Tool.app",
        "//Users/./me//Documents/Tool.app", "/Applications/../Users/me/Documents/Tool.app", "Documents/Tool.app", "",
    ])
    func `an app in a place macOS asks about is not to be read`(path: String) { #expect(!canRead(path)) }

    @Test(arguments: [
        "/Applications/Xcode.app", "/System/Applications/Mail.app", "/System/Volumes/Preboot/Cryptexes/App/System/Applications/Safari.app",
        "/System/Volumes/Data/Applications/Tool.app", "/opt/homebrew/Cellar/tool/1.0/Tool.app", "/Library/Documents/Tool.app",
        "/Users/me/Applications/Tool.app", "/Users/me/Documents-old/Tool.app", "/Users/me/dev/Documents/Tool.app",
        "/Users/me/Library/Application Support/Tool/Tool.app", "/Users/me/Library/Developer/Tool.app",
    ])
    func `an app anywhere else is read`(path: String) { #expect(canRead(path)) }

    @Test func `a home outside Users and a volume mounted outside Volumes count too`() {
        #expect(!PrivatePlaces.canRead("/homes/me/Documents/Tool.app", home: "/homes/me", volumes: []))
        #expect(PrivatePlaces.canRead("/homes/me/bin/Tool.app", home: "/homes/me", volumes: []))
        #expect(!canRead("/Users/me/server/Tool.app", volumes: ["/Users/me/Server"]))
        #expect(canRead("/Users/me/servers/Tool.app", volumes: ["/Users/me/Server"]))
        // A Mac started from an external disk has everything on a removable volume.
        #expect(canRead("/Applications/Tool.app", volumes: ["/", "/System/Volumes/Data"]))
    }

    @Test func `the disk the Mac runs from is not a volume macOS asks about`() {
        #expect(PrivatePlaces.canRead("/System/Applications/Calculator.app"))
        #expect(!PrivatePlaces.canRead(NSHomeDirectory() + "/Documents/Tool.app"))
    }

    // MARK: Who reads bundles

    private func entry(_ bundle: String, pid: Int32 = 99_999) -> ProcessEntry {
        ProcessEntry(pid: pid, uid: getuid(), name: "Tool", path: bundle + "/Contents/MacOS/Tool", hint: "", watts: 0, cpu: 0, memory: 0)
    }

    @MainActor @Test func `an icon in a private place is never read and the answer is kept`() {
        let process = entry("/Users/me/Documents/\(UUID().uuidString).app")
        var asked = 0, reads = 0
        for _ in 0..<3 {
            #expect(ProcessIcon.icon(of: process, canRead: { asked += 1; return canRead($0) }, read: { _ in reads += 1; return NSImage() }) == nil)
        }
        #expect(asked == 1 && reads == 0)
    }

    @MainActor @Test func `an icon elsewhere is read once and one not on disk is tried again`() {
        let process = entry("/Applications/\(UUID().uuidString).app"), image = NSImage()
        var reads = 0
        #expect(ProcessIcon.icon(of: process, canRead: { canRead($0) }, read: { _ in reads += 1; return nil }) == nil)
        for _ in 0..<3 {
            #expect(ProcessIcon.icon(of: process, canRead: { canRead($0) }, read: { _ in reads += 1; return image }) === image)
        }
        #expect(reads == 2)
    }

    /// A real bundle on disk, called private: were it opened, its version would show.
    @Test func `details in a private place come from the running app or the file name and have no version`() throws {
        let calculator = entry("/System/Applications/Calculator.app")
        #expect(try #require(ProcessDetails.app(calculator)).version != nil)
        let known = ProcessDetails.App(name: "Calcolatrice", identifier: "com.apple.calculator")
        #expect(ProcessDetails.app(calculator, canRead: { _ in false }, running: { $0 == "/System/Applications/Calculator.app" ? known : nil }) == known)
        #expect(ProcessDetails.app(calculator, canRead: { _ in false }, running: { _ in nil }) == ProcessDetails.App(name: "Calculator"))
    }

    /// The real checks on a real bundle, in a folder named like the one macOS runs downloaded apps from.
    @MainActor @Test func `a bundle on disk in a private place gives no icon and no version`() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        for place in ["AppTranslocation", "elsewhere"] {
            let bundle = folder.appendingPathComponent("\(place)/Tool.app")
            try FileManager.default.createDirectory(at: bundle.appendingPathComponent("Contents"), withIntermediateDirectories: true)
            let info = ["CFBundleName": "Tool in the bundle", "CFBundleShortVersionString": "1.2", "CFBundleIdentifier": "com.example.tool"]
            try PropertyListEncoder().encode(info).write(to: bundle.appendingPathComponent("Contents/Info.plist"))
        }
        let hidden = entry(folder.path + "/AppTranslocation/Tool.app"), plain = entry(folder.path + "/elsewhere/Tool.app")
        #expect(ProcessIcon.icon(of: hidden) == nil && ProcessDetails.app(hidden) == ProcessDetails.App(name: "Tool"))
        #expect(ProcessIcon.icon(of: plain) != nil)
        #expect(ProcessDetails.app(plain) == ProcessDetails.App(name: "Tool in the bundle", version: "1.2", identifier: "com.example.tool"))
    }

    @Test func `the running app is found by its bundle whatever pid the list has`() throws {
        let app = try #require(NSWorkspace.shared.runningApplications.first { $0.bundleURL?.pathExtension == "app" && $0.localizedName != nil })
        let bundle = try #require(app.bundleURL).path
        #expect(ProcessDetails.running(bundle)?.identifier == app.bundleIdentifier)
        #expect(ProcessDetails.running("/system/volumes/data" + bundle.uppercased())?.identifier == app.bundleIdentifier)
        #expect(ProcessDetails.running("/Users/me/Documents/\(UUID().uuidString).app") == nil)
    }
}
