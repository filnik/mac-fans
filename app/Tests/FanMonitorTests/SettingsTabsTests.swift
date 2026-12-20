import Testing
@testable import FanMonitor

struct SettingsTabsTests {
    @Test func `every section is in exactly one tab and each entry opens the tab of its section`() {
        for section in SettingsSection.allCases {
            #expect(SettingsTab.allCases.filter { $0.sections.contains(section) } == [section.tab])
        }
        #expect(SettingsEntry.serviceSetup.tab(remembered: .fans) == .about)
        #expect(SettingsEntry.profileMenu.tab(remembered: .about) == .fans)
        for entry in SettingsEntry.allCases {
            if let section = entry.section {
                #expect(entry.tab(remembered: .general).sections.contains(section))
            }
        }
        #expect(SettingsEntry.gear.tab(remembered: .processes) == .processes)
    }

    @Test func `the tabs keep the order of the toolbar and ⌘1…⌘4, and the sections the order of the spec`() {
        #expect(SettingsTab.allCases == [.general, .fans, .processes, .about])
        #expect(SettingsTab.allCases.flatMap(\.sections) == SettingsSection.allCases)
    }

    @Test func `a missing or unknown stored tab falls back to General, and the old Service tab opens About`() {
        #expect(SettingsTab(stored: nil) == .general)
        #expect(SettingsTab(stored: "display") == .general)
        #expect(SettingsTab(stored: "") == .general)
        #expect(SettingsTab(stored: "service") == .about)
    }

    @Test func `the stored Energy tab opens Fans, and Energy mode and the hot rule are no section of Settings`() {
        #expect(SettingsTab(stored: "energy") == .fans && SettingsTab(stored: "fans") == .fans)
        #expect(SettingsTab.general.sections == [.openAtLogin, .language, .calls, .notifications] && SettingsTab.fans.sections == [.profiles])
    }

    @Test func `the panel's tabs are Overview, Energy, Battery, History and Processes`() {
        #expect(PanelTab.allCases == [.overview, .energy, .battery, .history, .processes])
        #expect(PanelTab.energy.title == "Energy")
    }
}
