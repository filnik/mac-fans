import Foundation
import Testing
@testable import FanMonitor

struct ProcessDetailsTests {
    @Test func `the arguments skip argc and the executable path and stop before the environment`() {
        var buffer = withUnsafeBytes(of: Int32(3)) { Array($0) }
        buffer += Array("/usr/bin/java".utf8) + [0, 0, 0, 0]
        for text in ["java", "-Xmx4g", "two words", "HOME=/Users/me", "PATH=/bin"] { buffer += Array(text.utf8) + [0] }
        #expect(ProcessDetails.arguments(procargs: buffer) == ["-Xmx4g", "two words"])
        #expect(ProcessDetails.arguments(procargs: Array(buffer.prefix(4))) == nil)
    }

    @Test func `running for counts seconds and then minutes and hours and days`() {
        #expect(Format.runningFor(45.9) == "running for 45 s")
        #expect(Format.runningFor(11_545) == "running for 3 h 12 min")
        #expect(Format.runningFor(90_000) == "running for 1 d 1 h")
        #expect(Format.runningFor(-5) == "running for 0 s")
    }

    @MainActor @Test func `the lookup on this process finds its start time and parent and arguments`() throws {
        let me = ProcessEntry(
            pid: getpid(), uid: getuid(), name: "tests", path: CommandLine.arguments[0], hint: "", watts: 0, cpu: 0, memory: 0,
            sampled: Date.now.timeIntervalSince1970)
        let identity = try #require(ProcessIdentity.current(getpid()))
        let details = ProcessDetails.of(me)
        #expect(abs((details.started?.timeIntervalSince1970 ?? 0) - identity.started) < 0.001)
        #expect(details.parentPid == getppid() && details.parentName == ProcessIdentity.current(getppid())?.name)
        #expect(details.arguments == Array(CommandLine.arguments.dropFirst()))
        #expect(details.user == NSUserName())
        #expect(ProcessDetails.of(me) == details)
        var reused = me
        reused.sampled = identity.started - 10
        #expect(ProcessDetails.of(reused).started == nil)
    }
}
