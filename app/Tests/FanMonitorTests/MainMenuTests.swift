import AppKit
import Testing
@testable import FanMonitor

@MainActor
struct MainMenuTests {
    private static let items = MainMenu.make().items.flatMap { $0.submenu?.items ?? [] }

    private func action(_ key: String, _ modifiers: NSEvent.ModifierFlags = .command) -> String? {
        let found = Self.items.filter { $0.keyEquivalent == key && $0.keyEquivalentModifierMask == modifiers }
        return found.count == 1 ? found[0].action.map(NSStringFromSelector) : nil
    }

    @Test func `the menu gives text fields and windows and the app their keys`() {
        #expect(action("x") == "cut:" && action("c") == "copy:" && action("v") == "paste:" && action("a") == "selectAll:")
        #expect(action("z") == "undo:" && action("z", [.command, .shift]) == "redo:")
        #expect(action("w") == "performClose:" && action("m") == "performMiniaturize:")
        #expect(action("h") == "hide:" && action("h", [.command, .option]) == "hideOtherApplications:")
        #expect(action("q") == "terminate:")
    }

    @Test func `every item goes to what has the keyboard and none takes the panel's keys`() {
        #expect(Self.items.allSatisfy { $0.target == nil && $0.action != nil })
        #expect(!Self.items.contains { [",", "1", "2", "3", "4"].contains($0.keyEquivalent) })
    }

    @Test func `no source declares a SwiftUI app or scene that macOS could open as a window`() throws {
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/FanMonitor")
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).filter { $0.pathExtension == "swift" }
        #expect(files.count > 30)
        let scene = /some\s+Scene\b|\b(?:struct|class|enum|extension)\s+\w+\s*:[^{]*\b(?:App|Scene)\b|@NSApplicationDelegateAdaptor|\b(?:Settings|WindowGroup|MenuBarExtra)\s*[({]/
            .wordBoundaryKind(.simple)
        #expect("struct A: App { var body: some Scene { Settings { EmptyView() } } }".contains(scene))
        #expect("struct A: Sendable, SwiftUI.App {".contains(scene) && !"var app: App?".contains(scene))
        for file in files {
            #expect(try !String(contentsOf: file, encoding: .utf8).contains(scene), "\(file.lastPathComponent)")
        }
    }
}
