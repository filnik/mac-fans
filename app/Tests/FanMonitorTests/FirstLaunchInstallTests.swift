import Testing
@testable import FanMonitor

/// The released app from /Applications installs the service by itself, unless one condition says no.
struct FirstLaunchInstallTests {
    private func blocker(
        inApplications: Bool = true, developerID: Bool = true, sourceInstall: Bool = false, state: ServiceState = .notInstalled,
        removedByUser: Bool = false
    ) -> FirstLaunchInstall.Blocker? {
        FirstLaunchInstall.blocker(
            inApplications: inApplications, developerID: developerID, sourceInstall: sourceInstall, state: state,
            removedByUser: removedByUser)
    }

    @Test func `the Developer ID app in Applications with no service installs it`() {
        #expect(blocker() == nil)
    }

    @Test func `each condition blocks the install on its own`() {
        #expect(blocker(inApplications: false) == .notInApplications)
        #expect(blocker(developerID: false) == .notDeveloperID)
        #expect(blocker(sourceInstall: true) == .sourceInstall)
        #expect(blocker(state: .legacy) == .sourceInstall)
        #expect(blocker(state: .needsApproval) == .alreadyRegistered)
        #expect(blocker(state: .enabled) == .alreadyRegistered)
        #expect(blocker(state: .unavailable) == .notInBundle)
        #expect(blocker(removedByUser: true) == .removedByUser)
    }

    @Test func `a Remove keeps the app from installing again whatever else holds`() {
        #expect(blocker(inApplications: false, developerID: false, removedByUser: true) == .removedByUser)
        #expect(blocker(sourceInstall: true, removedByUser: true) == .removedByUser)
    }
}
