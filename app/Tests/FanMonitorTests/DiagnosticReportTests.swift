import Foundation
import SQLite3
import Testing
@testable import FanMonitor

/// A crash report in Apple's JSON format (.ips version 2), anonymised: every identifier is made up, and the fields a
/// report must never carry (keys, paths in a home folder, other processes) are there on purpose.
let sampleIPS = #"""
{"app_name":"FanMonitor","timestamp":"2026-12-03 10:15:42.00 +0100","app_version":"0.1.0","slice_uuid":"3a9d5c1e-7f42-3b8a-9e61-2c4d8f0b7a15","build_version":"1","platform":1,"bundleID":"dev.neednerd.fanmonitor","share_with_app_devs":0,"is_first_party":0,"bug_type":"309","os_version":"macOS 26.5.1 (25F80)","roots_installed":0,"name":"FanMonitor","incident_id":"8E2F6A41-93C7-4D0B-A5E8-1F7C3B9D2E60"}
{
  "uptime" : 86000,
  "procRole" : "Background",
  "version" : 2,
  "userID" : 501,
  "deployVersion" : 210,
  "modelCode" : "Mac16,7",
  "coalitionID" : 1187,
  "osVersion" : {
    "train" : "macOS 26.5.1",
    "build" : "25F80",
    "releaseType" : "User"
  },
  "captureTime" : "2026-12-03 10:15:41.8706 +0100",
  "codeSigningMonitor" : 2,
  "incident" : "8E2F6A41-93C7-4D0B-A5E8-1F7C3B9D2E60",
  "pid" : 4321,
  "translated" : false,
  "cpuType" : "ARM-64",
  "procLaunch" : "2026-12-03 09:02:11.4410 +0100",
  "procStartAbsTime" : 2033318200311,
  "procExitAbsTime" : 2138848919270,
  "procName" : "FanMonitor",
  "procPath" : "\/Users\/alice\/Applications\/Fan Monitor.app\/Contents\/MacOS\/FanMonitor",
  "bundleInfo" : {"CFBundleShortVersionString":"0.1.0","CFBundleVersion":"1","CFBundleIdentifier":"dev.neednerd.fanmonitor"},
  "storeInfo" : {"deviceIdentifierForVendor":"5B0E7C29-4A13-4E8F-9D62-0C1A7E3F8B54","thirdParty":true},
  "parentProc" : "Tor Browser",
  "parentPid" : 977,
  "coalitionName" : "org.whispersystems.signal-desktop",
  "crashReporterKey" : "9C3A6F1E-2B7D-5E48-A0C9-6D1F4B8E2A73",
  "responsiblePid" : 977,
  "responsibleProc" : "Signal",
  "codeSigningID" : "dev.neednerd.fanmonitor",
  "codeSigningTeamID" : "V82MZ523W9",
  "codeSigningFlags" : 570503953,
  "bootSessionUUID" : "E1A4C7F0-3B6D-4E92-8F15-7A2C9D0B3E68",
  "wakeTime" : 5120,
  "sleepWakeUUID" : "2F8B1D6C-9E40-4A73-B5C2-0D7E3A1F9C84",
  "sip" : "enabled",
  "vmRegionInfo" : "0x10 is not in any region.  Bytes before following region: 4302847984",
  "exception" : {"codes":"0x0000000000000001, 0x0000000000000010","rawCodes":[1,16],"type":"EXC_BAD_ACCESS","signal":"SIGSEGV","subtype":"KERN_INVALID_ADDRESS at 0x0000000000000010"},
  "termination" : {"flags":0,"code":11,"namespace":"SIGNAL","indicator":"Segmentation fault: 11","byProc":"exc handler","byPid":4321},
  "asi" : {"libswiftCore.dylib":["FanMonitor\/SMCReader.swift:31: Fatal error in \/Users\/alice\/dev"]},
  "faultingThread" : 2,
  "threads" : [
    {"id":1201,"queue":"com.apple.main-thread","frames":[{"imageOffset":4012,"symbol":"mach_msg2_trap","symbolLocation":8,"imageIndex":3}]},
    {"id":1202,"frames":[{"imageOffset":2960,"symbol":"__workq_kernreturn","symbolLocation":8,"imageIndex":3}]},
    {"triggered":true,"id":1203,"threadState":{"x":[{"value":16},{"value":6489112576}],"pc":{"value":4302871040}},"queue":"com.apple.root.default-qos","frames":[
      {"imageOffset":22528,"sourceLine":31,"sourceFile":"\/Users\/alice\/dev\/mac-fans\/app\/Sources\/FanMonitor\/SMCReader.swift","symbol":"SMCReader.summary()","imageIndex":0,"symbolLocation":148},
      {"imageOffset":23104,"symbol":"closure #1 in SMCReader.summary()","symbolLocation":60,"imageIndex":0},
      {"imageOffset":1201840,"symbol":"Sequence.map<A>(_:)","symbolLocation":528,"imageIndex":1},
      {"imageOffset":22016,"symbol":"SMCReader.summary()","symbolLocation":300,"imageIndex":0},
      {"imageOffset":24576,"symbol":"static SMCReader.reportSummary()","symbolLocation":44,"imageIndex":0},
      {"imageOffset":40960,"symbol":"static DiagnosticReport.gather(_:)","symbolLocation":1024,"imageIndex":0},
      {"imageOffset":53248,"symbol":"closure #1 in ReportController.show()","symbolLocation":76,"imageIndex":0},
      {"imageOffset":5824512,"symbol":"completeTaskWithClosure(swift::AsyncContext*, swift::SwiftError*)","symbolLocation":1,"imageIndex":1},
      {"imageOffset":4194304,"imageIndex":5},
      {"imageOffset":12288,"symbol":"_dispatch_call_block_and_release","symbolLocation":32,"imageIndex":4},
      {"imageOffset":81920,"symbol":"_dispatch_client_callout","symbolLocation":16,"imageIndex":4},
      {"imageOffset":102400,"symbol":"_dispatch_root_queue_drain","symbolLocation":736,"imageIndex":4},
      {"imageOffset":106496,"symbol":"_dispatch_worker_thread2","symbolLocation":180,"imageIndex":4},
      {"imageOffset":11264,"symbol":"_pthread_wqthread","symbolLocation":232,"imageIndex":6},
      {"imageOffset":7168,"symbol":"start_wqthread","symbolLocation":8,"imageIndex":6},
      {"imageOffset":1,"symbol":"sixteenth frame","symbolLocation":1,"imageIndex":6},
      {"imageOffset":2,"symbol":"seventeenth frame","symbolLocation":2,"imageIndex":6}
    ]}
  ],
  "usedImages" : [
    {"source":"P","arch":"arm64","base":4302848000,"size":1638400,"uuid":"3a9d5c1e-7f42-3b8a-9e61-2c4d8f0b7a15","path":"\/Users\/alice\/Applications\/Fan Monitor.app\/Contents\/MacOS\/FanMonitor","name":"FanMonitor","CFBundleIdentifier":"dev.neednerd.fanmonitor"},
    {"source":"P","arch":"arm64e","base":6489112576,"size":5210112,"uuid":"6b1f0e2d-48a7-3c95-b2d1-9e4f7a0c3d58","path":"\/usr\/lib\/swift\/libswiftCore.dylib","name":"libswiftCore.dylib"},
    {"source":"P","arch":"arm64e","base":6512345088,"size":13631488,"uuid":"c4e8a2f1-0d93-3b76-8e5a-1f2b7c9d4e03","path":"\/System\/Library\/Frameworks\/Foundation.framework\/Versions\/C\/Foundation","name":"Foundation"},
    {"source":"P","arch":"arm64e","base":6487015424,"size":245760,"uuid":"9d0a3e7b-5c21-3f48-a6e9-0b8c2d4f1a76","path":"\/usr\/lib\/system\/libsystem_kernel.dylib","name":"libsystem_kernel.dylib"},
    {"source":"P","arch":"arm64e","base":6486163456,"size":290816,"uuid":"2e7c5a9f-1b04-3d86-9f3e-4a0d8b6c2e17","path":"\/usr\/lib\/system\/libdispatch.dylib","name":"libdispatch.dylib"},
    {"source":"P","arch":"arm64","base":4311744512,"size":65536,"uuid":"0f3b9e6a-7c28-3d41-b5e2-8a1c4f7d0e93","path":"\/Users\/alice\/Library\/Application Support\/SomeTool\/inject.dylib"},
    {"source":"P","arch":"arm64e","base":6487261184,"size":49152,"uuid":"7a2d4f8c-3e91-3b05-a6c7-1d9e0b2f4a68","path":"\/usr\/lib\/system\/libsystem_pthread.dylib","name":"libsystem_pthread.dylib"}
  ],
  "sharedCache" : {"base":6485000192,"size":5251268608,"uuid":"b7e1c3a9-4f02-3d68-8a5b-2c9e0f7d1b46"},
  "vmSummary" : "ReadOnly portion of Libraries: Total=1.6G resident=0K(0%)",
  "legacyInfo" : {"threadTriggered":{"queue":"com.apple.root.default-qos"}},
  "logWritingSignature" : "8d2c1e4a7b9f03656a1e2d4c8b0f7e3a9d5c2b1e",
  "trialInfo" : {"rollouts":[{"rolloutId":"64c7d2e5f1a3b8c90d4e6f2a","factorPackIds":{},"deploymentId":240000012}],"experiments":[]}
}
"""#

private let alice = ReportIdentity(
    user: "alice", fullName: "Alice Liddell", home: "/Users/alice",
    hosts: ["Alice’s MacBook Pro", "Alices-MacBook-Pro", "Alices-MacBook-Pro.local"])

private let statusJSON = #"""
{"version":2,"pid":8796,"updated":1796467099.4,"state":"running","warming":false,"warm_readings":5,"average":78.0,"reading":63.7,"sensor":"TCMb","failed_readings":0,"level":5,"curve_level":5,"target_rpm":-1,"reason":"curve","down_in":180,"down_to_rpm":5000,"down_hold":180,"curve":{"thresholds":[62,68,74,80,86],"rpm":[0,2800,3500,4300,5000,-1],"hysteresis":4,"hold":180,"hold_far":60,"emergency_on":105,"emergency_off":100},"fans":[{"by_apple":false,"error":false},{"by_apple":false,"error":false}],"power_source":"ac","profile":"aggressive","profile_ac":"aggressive","profile_battery":"aggressive","energy_mode":{"ac":2,"battery":2,"error":null},"manual":{"active":false,"percent":0,"until":null},"keep_awake":{"enabled":true,"active":true},"dark":false,"event":{"seq":61,"type":"wake","time":1796459382.5}}
"""#

private let now = Date(timeIntervalSince1970: 1_796_467_100)

/// Each line is told by its first rpm, 5000 + its number: a word after the message would not be fancurve's format.
private func logLines(_ count: Int) -> String {
    (0..<count).map { "05/12 11:\(String(format: "%02d", $0 % 60)):59 average 91.5 °C, reading 92.0 °C (TVD0) -> maximum (heavy load), rpm \(5000 + $0)/5782 (written)" }
        .joined(separator: "\n") + "\n"
}

/// Sources for a Mac that only exists here: files from a dictionary, folders from a list.
private func sources(
    status: String = statusJSON, files: [String: String] = [:],
    folders: [String: [(name: String, modified: Date)]] = ["/Users/alice/Library/Logs/DiagnosticReports": []],
    log: String = logLines(400)
) -> DiagnosticSources {
    let settings = "profile_ac=aggressive\nprofile_battery=aggressive\nkeep_awake=1\nsaved_powermode_ac=-1\nsaved_powermode_battery=-1\n"
    // By name, not by FancurveStatus.path: other tests point FANCURVE_STATUS elsewhere while these run.
    let file: @Sendable (String) -> String? = { path in
        path.hasSuffix(".json") ? status : path.hasSuffix("/settings") ? settings : files[path]
    }
    return DiagnosticSources(
        info: { ("0.1.0", "1") }, macOS: { "26.5.1" },
        sysctl: { ["kern.osversion": "25F80", "hw.model": "Mac16,7", "machdep.cpu.brand_string": "Apple M5 Pro"][$0] },
        onBattery: { false }, service: { (.enabled, false) },
        read: { path, limit in file(path).map { Data($0.utf8) }.flatMap { $0.count <= limit ? $0 : nil } },
        tail: { path, bytes in path == DiagnosticReport.logPath ? Data(log.utf8.suffix(bytes)) : nil },
        list: { folders[$0] },
        smc: {
            SMCSummary(
                modeKey: "F0md", ftst: -1, fanCount: 2,
                fans: [.init(minimum: 1350, maximum: 5349, actual: 5336, target: 5349, mode: 1),
                       .init(minimum: 1350, maximum: 5777, actual: 5782, target: 5777, mode: 1)],
                sensors: 138, answering: 138, hottest: SensorReading(key: "TVD0", value: 92.0))
        },
        identity: { alice }, now: { now }, home: "/Users/alice")
}

struct ScrubberTests {
    @Test func `the scrubber takes out home paths and host names and identifiers and addresses`() {
        let nasty = """
            05/12 11:31:59 non riesco a scrivere /Users/alice/Library/Application Support/x: Permission denied
            escaped \\/Users\\/bob\\/Downloads\\/crash.ips and /Users/Shared/kept
            host Alices-MacBook-Pro.local, computer Alice’s MacBook Pro, other mbp-2.local, short Alices-MacBook-Pro
              "crashReporterKey" : "9C3A6F1E2B7D5E48A0C96D1F4B8E2A73",
            sleepWakeUUID=2F8B1D6C-9E40-4A73-B5C2-0D7E3A1F9C84
            Serial Number (system): C02XG2JHJG5J
            uuid 6F9619FF-8B86-D011-B42D-00C04FC964FF udid 00008112-001A2C3E0A12801E key 0123456789abcdef0123
            mail alice.liddell@icloud.com, ip 192.168.1.23 and fe80::1c2b:3d4e:5f60:7a8b%en0 and 2001:0db8:85a3:0000:0000:8a2e:0370:7334
            mac a4:83:e7:12:34:56, serial XK7M2Q9P4L, signed Alice Liddell, user alice, ALICE again
            """
        let clean = DiagnosticReport.scrub(nasty, alice)
        for leak in [
            "alice", "Alices", "Liddell", "bob", "mbp-2", "9C3A6F1E", "2F8B1D6C", "C02XG2JHJG5J", "6F9619FF", "00008112", "0123456789abcdef",
            "icloud", "192.168", "fe80", "0db8", "a4:83", "XK7M2Q9P4L",
        ] {
            #expect(!clean.localizedCaseInsensitiveContains(leak), "\(leak) is still in:\n\(clean)")
        }
        #expect(clean.contains("05/12 11:31:59 non riesco a scrivere ~/Library/Application Support/x: Permission denied"))
        #expect(clean.contains("/Users/Shared/kept"))
        #expect(clean.contains(#""crashReporterKey" : <removed>"#))
        #expect(clean.contains("host <computer name>, computer <computer name>, other <computer name>, short <computer name>"))
        #expect(clean.contains("signed <user>, user <user>, <user> again"))
    }

    @Test func reportIncludesOnlyRecognizedSettingsAndValues() {
        var inputs = DiagnosticInputs()
        let known = ["profile_ac=apple", "profile_battery=apple", "keep_awake=1", "saved_powermode_ac=-1",
                     "user_powermode_battery=2", "pending_powermode_ac=1", "call_powermode_ac=1", "call_powermode_battery=-1"]
        let personal = ["# private project", "client=private project", "profile_ac=private project", "keep_awake=1 # private project"]
        inputs.settings = (known + personal).joined(separator: "\n")
        let report = DiagnosticReport.text(inputs, description: "")
        #expect(known.allSatisfy { report.contains($0) })
        #expect(!report.contains("private project"))
        inputs.settings = "call_powermode_ac=2\ncall_powermode_ac=01"
        #expect(!DiagnosticReport.text(inputs, description: "").contains("call_powermode"))
    }

    @Test func scrubShortAccountAndHostAsWholeWords() {
        let who = ReportIdentity(user: "q", fullName: "", home: "", hosts: ["xy"])
        #expect(DiagnosticReport.scrub("q on XY, query xylophone", who) == "<user> on <computer name>, query xylophone")
        #expect(DiagnosticReport.scrub("Fan Monitor", ReportIdentity()) == "Fan Monitor")
    }

    @Test func `the scrubber leaves a clean report as it is`() async {
        let inputs = await DiagnosticReport.gather(sources())
        let text = DiagnosticReport.text(inputs, description: "Fans at 5,000 rpm after sleep, 11:37:23. Mac17,8 + ⌘Q & #2")
        #expect(DiagnosticReport.scrub(text, alice) == text)
        for kept in ["Mac16,7", "Apple M5 Pro", "macOS 26.5.1 (25F80)", "F0md", "TVD0, 92.0 °C", "rpm 5336/5782", "11:37:23", "Mac17,8"] {
            #expect(text.contains(kept), "\(kept) is missing")
        }
    }
}

struct DiagnosticReportTests {
    @Test func `no process names reach the report even when a source returns them`() async {
        let status = statusJSON.replacingOccurrences(
            of: #""dark":false"#,
            with: #""dark":false,"processes":[{"pid":812,"name":"Signal","path":"/Applications/Signal.app"}],"top_procs":["Tor Browser"]"#)
        let folder = "/Users/alice/Library/Logs/DiagnosticReports"
        let inputs = await DiagnosticReport.gather(sources(
            status: status, files: [folder + "/FanMonitor-2026-12-03-101542.ips": sampleIPS],
            folders: [folder: [("FanMonitor-2026-12-03-101542.ips", now.addingTimeInterval(-3600))]]))
        let text = DiagnosticReport.text(inputs, description: "")
        for name in ["Signal", "Tor Browser", "whispersystems", "launchd", "exc handler", "processes", "procs"] {
            #expect(!text.contains(name), "\(name) is in the report")
        }
        #expect(text.contains(#""profile":"aggressive""#))
        #expect(text.contains("### FanMonitor"))
    }

    @Test func `the process of a descent never reaches the report and a status that is not JSON is left out`() async {
        let descent = statusJSON.replacingOccurrences(
            of: #""dark":false"#,
            with: #""dark":false,"descent":{"reason":"process_busy","process":{"pid":812,"name":"CustomerBuild","hint":"Gradle daemon","cpu":612}}"#)
        let damaged = String(descent.dropLast())
        var texts: [String] = []
        for status in [descent, damaged, "[\"CustomerBuild\", 812]", "\"Gradle daemon\""] {
            let inputs = await DiagnosticReport.gather(sources(status: status))
            let text = DiagnosticReport.text(inputs, description: "")
            for leak in ["CustomerBuild", "812", "Gradle daemon"] { #expect(!text.contains(leak), "\(leak) is in the report of \(status.prefix(30))") }
            #expect(text.contains("## Daemon status") && text.contains("## Daemon settings"))
            texts.append(text)
        }
        #expect(texts[0].contains(#""profile":"aggressive""#) && texts[0].contains(#""descent":{"reason":"process_busy"}"#))
        #expect(texts[0].contains("\n```\n(1 field omitted)\n"))
        for text in texts.dropFirst() {
            #expect(text.contains(DiagnosticReport.statusNotJSON) && !text.contains(#""profile""#) && !text.contains("```json"))
        }
    }

    @Test func `an absurd fan speed from the SMC is written as it is and the report still opens`() async {
        var odd = sources()
        odd.smc = {
            SMCSummary(
                modeKey: "F0md", ftst: -1, fanCount: 1,
                fans: [.init(minimum: 1350, maximum: .greatestFiniteMagnitude, actual: -3.0e30, target: .infinity, mode: 1)],
                sensors: 1, answering: 1, hottest: nil)
        }
        let text = DiagnosticReport.text(await DiagnosticReport.gather(odd), description: "")
        #expect(text.contains("  - Fan 1: minimum 1350, maximum 3.4028235e+38, actual -3e+30, target inf rpm; mode 1 (manual)"))
    }

    /// The panel shows it as the maximum (`FanReading.shownCurrent`).
    @Test func `a fan a few rpm over its maximum is written as it reads`() async {
        let text = DiagnosticReport.text(await DiagnosticReport.gather(sources()), description: "")
        #expect(text.contains("  - Fan 2: minimum 1350, maximum 5777, actual 5782, target 5777 rpm"))
    }

    @Test func `the issue title is scrubbed before it is cut`() async {
        let inputs = await DiagnosticReport.gather(sources())
        // The limit of 80 characters falls inside the identifier and inside the computer's name.
        let uuid = DiagnosticReport.title(inputs, description: String(repeating: "x", count: 44) + " 6F9619FF-8B86-D011-B42D-00C04FC964FF broke")
        #expect(!uuid.contains("6F9619FF") && uuid.contains("<uuid>") && uuid.hasSuffix("(Mac16,7, macOS 26.5.1 (25F80))"))
        let host = DiagnosticReport.title(inputs, description: String(repeating: "y", count: 70) + " Alices-MacBook-Pro.local\nsecond line")
        #expect(!host.localizedCaseInsensitiveContains("alice") && host.hasPrefix(String(repeating: "y", count: 70) + " <compute… (Mac16,7"))
        #expect(DiagnosticReport.title(inputs, description: "  Fans stuck.  \nMore.") == "Fans stuck. (Mac16,7, macOS 26.5.1 (25F80))")
        #expect(DiagnosticReport.title(inputs, description: "") == "Problem report (Mac16,7, macOS 26.5.1 (25F80))")
    }

    @Test func `the report has every section in order and the log is the last 300 lines`() async throws {
        let inputs = await DiagnosticReport.gather(sources())
        let text = DiagnosticReport.text(inputs, description: "  The fans stopped.  ")
        let order = [
            DiagnosticReport.header, "## What happened\nThe fans stopped.\n", "## App\n- Fan Monitor 0.1.0 (build 1)", "## Mac\n- macOS 26.5.1 (25F80)",
            "- Model: Mac16,7", "- Chip: Apple M5 Pro", "- Power: power adapter", "## Fan service\n- Installed: by Fan Monitor (SMAppService), enabled",
            // (6 Dec, P01) The status is written again from the fields the report allows, keys sorted: it used to go in as it was.
            "- Running: yes, status written 1 s ago", "## Daemon status",
            #"```json\#n{"average":78,"curve":{"emergency_off":100,"emergency_on":105,"hold":180,"hold_far":60,"hysteresis":4,"rpm":[0,2800,3500,4300,5000,-1],"#,
            #""reading":63.7,"reason":"curve","sensor":"TCMb","state":"running","target_rpm":-1,"updated":1796467099.4,"version":2,"warm_readings":5,"warming":false}\#n```"#,
            "## Daemon settings",
            "keep_awake=1", "## SMC (read only)", "- Mode key: F0md", "- Ftst: not on this Mac", "- Fans: 2",
            "  - Fan 1: minimum 1350, maximum 5349, actual 5336, target 5349 rpm; mode 1 (manual)", "- Chip sensors: 138 found, 138 with a reading",
            "## Daemon log", "rpm 5100/5782 (written)\n", "rpm 5399/5782 (written)\n```", "## Recent crashes", "- FanMonitor: none",
            "- fancurve: /Library/Logs/DiagnosticReports is not readable by this user",
        ]
        var rest = text[...]
        for part in order {
            guard let range = rest.range(of: part) else {
                Issue.record("\(part) is missing or out of order")
                continue
            }
            rest = rest[range.upperBound...]
        }
        #expect(!text.contains("rpm 5099/"))
        #expect(text.components(separatedBy: " (written)\n").count - 1 == 300)
        #expect(text.hasPrefix(DiagnosticReport.header + "\n"))
        // Nothing of fancurve's own status is lost on the way, and nothing is counted as left out.
        let block = try #require(text.firstMatch(of: /```json\n(.+)\n```/)?.1)
        let written = try JSONSerialization.jsonObject(with: Data(block.utf8)) as? NSDictionary
        #expect(written == (try JSONSerialization.jsonObject(with: Data(statusJSON.utf8)) as? NSDictionary))
        #expect(!text.contains("omitted)"))
    }

    // (6 Dec, P01) The status went in whole, minus the keys with "proc" in them, and a crash's fields as the file had them.
    @Test func `only the status fields fancurve writes and the codes of a crash reach the report and the rest is counted`() async throws {
        let marker = "SYNTHETICMARKER"
        var object = try #require(try JSONSerialization.jsonObject(with: Data(statusJSON.utf8)) as? [String: Any])
        object["foo"] = marker                                                    // a key fancurve does not write
        object["state"] = ["nested": marker]                                      // a known key with another kind of value
        object["reason"] = "\(marker) in free text"                               // a code that is not in the shape of one
        object["energy_mode"] = ["ac": 2, "battery": marker, "error": "\(marker) happened"]
        object["fans"] = [["by_apple": false, "error": false, "name": marker], marker]
        let status = String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self)
        let ips = """
            {"app_name":"fancurve"}
            {"exception":{"type":"EXC_CRASH","signal":"\(marker)","subtype":"\(marker) at /Users/alice"},\
            "termination":{"namespace":"\(marker) text","code":6,"indicator":"\(marker)"},\
            "threads":[{"triggered":true,"frames":[{"imageOffset":4,"symbol":"main`rm -rf /Users/x`\\n|{}","symbolLocation":8,"imageIndex":0}]}],\
            "usedImages":[{"name":"fan`curve\\"/x"}]}
            """
        let crash = try #require(CrashSummary.parse(ips, process: "fancurve", date: now))
        #expect(crash.exception == "EXC_CRASH" && crash.termination == "Code 6")
        // A name and a symbol keep the characters such names are made of.
        #expect(crash.frames == ["0   " + "fancurvex".padding(toLength: 22, withPad: " ", startingAt: 0) + "mainrm -rf Usersx + 8"])
        let inputs = await DiagnosticReport.gather(sources(status: status), selectedCrash: crash)
        let full = DiagnosticReport.text(inputs, description: ""), short = DiagnosticReport.text(inputs, description: "", full: false)
        for text in [full, short] {
            #expect(!text.contains(marker), "the marker is in the report")
            #expect(text.contains("- Exception: EXC_CRASH\n- Termination: Code 6\n(4 fields omitted)\n"))
        }
        #expect(full.contains(#""energy_mode":{"ac":2},"#) && full.contains(#""fans":[{"by_apple":false,"error":false}],"#))
        #expect(full.contains("\n```\n(7 fields omitted)\n") && !short.contains("(7 fields omitted)"))
        let link = GitHubIssue.link(title: DiagnosticReport.title(inputs, description: ""), full: full, short: short)
        #expect(!(link.url.absoluteString.removingPercentEncoding ?? marker).contains(marker))
    }

    // (9 Dec 2026) a fan that does not turn reaches the report, as a flag only
    @Test func `a fan that does not turn reaches the report as a flag only`() async throws {
        var object = try #require(try JSONSerialization.jsonObject(with: Data(statusJSON.utf8)) as? [String: Any])
        object["fans"] = [["by_apple": false, "error": false, "not_turning": true], ["by_apple": false, "error": false, "not_turning": "yes"]]
        let status = String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self)
        let inputs = await DiagnosticReport.gather(sources(status: status), selectedCrash: nil)
        let full = DiagnosticReport.text(inputs, description: "")
        #expect(full.contains(#""fans":[{"by_apple":false,"error":false,"not_turning":true},{"by_apple":false,"error":false}],"#))
        #expect(full.contains("\n```\n(1 field omitted)\n"))
    }

    // (10 Dec 2026) who has the fans reaches the report: fancurve's word, its time and the fans' flags, nothing else
    @Test func `who has the fans reaches the report as a code, a time and flags`() async throws {
        var object = try #require(try JSONSerialization.jsonObject(with: Data(statusJSON.utf8)) as? [String: Any])
        object["fans"] = [["by_apple": false, "error": true, "by_nobody": true], ["by_apple": false, "error": true, "no_limits": true]]
        object["fans_by"] = "nobody"
        object["fans_by_until"] = 1_796_900_000.5
        var status = String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self)
        var full = DiagnosticReport.text(await DiagnosticReport.gather(sources(status: status), selectedCrash: nil), description: "")
        #expect(full.contains(#""fans":[{"by_apple":false,"by_nobody":true,"error":true},{"by_apple":false,"error":true,"no_limits":true}],"#))
        #expect(full.contains(#""fans_by":"nobody","fans_by_until":1796900000.5,"#))
        // not a word: left out, and counted
        object["fans_by"] = "macOS is driving the fans: /Users/someone"
        object["fans_by_until"] = "soon"
        status = String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self)
        full = DiagnosticReport.text(await DiagnosticReport.gather(sources(status: status), selectedCrash: nil), description: "")
        #expect(!full.contains("fans_by") && !full.contains("someone") && full.contains("\n```\n(2 fields omitted)\n"))
    }

    // (9 Dec 2026) each fan's curve levels reach the report, numbers only
    @Test func `each fan's levels reach the report as numbers only`() async throws {
        var object = try #require(try JSONSerialization.jsonObject(with: Data(statusJSON.utf8)) as? [String: Any])
        var curve = try #require(object["curve"] as? [String: Any])
        curve["rpm"] = [0, 2800, 3500, 3765, 4031, -1]
        curve["rpm_fans"] = [[0, 2800, 3500, 3765, 4031, -1], [0, 2800, 3500, 4300, 4522, -1]]
        object["curve"] = curve
        var status = String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self)
        var full = DiagnosticReport.text(await DiagnosticReport.gather(sources(status: status), selectedCrash: nil), description: "")
        #expect(full.contains(#""rpm_fans":[[0,2800,3500,3765,4031,-1],[0,2800,3500,4300,4522,-1]]"#) && !full.contains("fields omitted)\n```"))
        // null: a fan fancurve does not drive, kept as it is
        curve["rpm_fans"] = [[0, 2800, 3500, 3765, 4031, -1], NSNull()] as [Any]
        object["curve"] = curve
        status = String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self)
        full = DiagnosticReport.text(await DiagnosticReport.gather(sources(status: status), selectedCrash: nil), description: "")
        #expect(full.contains(#""rpm_fans":[[0,2800,3500,3765,4031,-1],null]"#) && !full.contains("fields omitted)\n```"))
        curve["rpm_fans"] = [[0, "alice", 3500], "bob"]  // not numbers: left out, and counted
        object["curve"] = curve
        status = String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self)
        full = DiagnosticReport.text(await DiagnosticReport.gather(sources(status: status), selectedCrash: nil), description: "")
        #expect(full.contains(#""rpm_fans":[[0,3500]]"#) && !full.contains("alice") && !full.contains("bob") && full.contains("(2 fields omitted)"))
    }

    @Test func `quiet low power since and the mode a call holds reach the report as numbers only`() async throws {
        var object = try #require(try JSONSerialization.jsonObject(with: Data(statusJSON.utf8)) as? [String: Any])
        object["quiet"] = ["active": true, "until": 1_796_467_200.0, "low_power_since": 1_796_467_100.0]
        object["energy_override"] = ["ac": ["by": "quiet", "after": 2, "released": false, "mode": 1], "battery": NSNull()]
        let status = String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self)
        let inputs = await DiagnosticReport.gather(sources(status: status), selectedCrash: nil)
        let full = DiagnosticReport.text(inputs, description: "")
        #expect(full.contains(#""low_power_since":1796467100"#) && full.contains(#""mode":1"#) && !full.contains("fields omitted)\n```"))
    }

    @Test func `whether a source has High Power reaches the report as flags only`() async throws {
        var object = try #require(try JSONSerialization.jsonObject(with: Data(statusJSON.utf8)) as? [String: Any])
        object["energy_high_power"] = ["ac": false, "battery": NSNull()]
        var status = String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self)
        var full = DiagnosticReport.text(await DiagnosticReport.gather(sources(status: status), selectedCrash: nil), description: "")
        #expect(full.contains(#""energy_high_power":{"ac":false,"battery":null}"#) && !full.contains("fields omitted)\n```"))
        object["energy_high_power"] = ["ac": "alice", "battery": 1]  // not flags: left out
        status = String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self)
        full = DiagnosticReport.text(await DiagnosticReport.gather(sources(status: status), selectedCrash: nil), description: "")
        #expect(full.contains(#""energy_high_power":{}"#) && !full.contains("alice"))
    }

    @Test func `the times of a lid sleep reach the report as numbers only`() async throws {
        var object = try #require(try JSONSerialization.jsonObject(with: Data(statusJSON.utf8)) as? [String: Any])
        object["lid_awake"] = ["slept_at": 100, "woke_at": 200]
        var status = String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self)
        var full = DiagnosticReport.text(await DiagnosticReport.gather(sources(status: status), selectedCrash: nil), description: "")
        #expect(full.contains(#""lid_awake":{"slept_at":100,"woke_at":200}"#))
        object["lid_awake"] = ["woke_at": "alice"]
        status = String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self)
        full = DiagnosticReport.text(await DiagnosticReport.gather(sources(status: status), selectedCrash: nil), description: "")
        #expect(full.contains(#""lid_awake":{}"#) && !full.contains("alice"))
    }

    @Test func `the battery temperature and the lid reach the report as a number and flags only`() async throws {
        var object = try #require(try JSONSerialization.jsonObject(with: Data(statusJSON.utf8)) as? [String: Any])
        object["battery_temp"] = 31.5
        object["lid"] = ["closed": true, "causes_sleep": false, "sleep_disabled": NSNull()]
        var status = String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self)
        var full = DiagnosticReport.text(await DiagnosticReport.gather(sources(status: status), selectedCrash: nil), description: "")
        #expect(full.contains(#""battery_temp":31.5"#) && full.contains(#""lid":{"causes_sleep":false,"closed":true,"sleep_disabled":null}"#))
        object["battery_temp"] = "alice"
        object["lid"] = ["closed": "bob", "causes_sleep": 1, "console": "carol"]  // not a number, not flags, not a field: left out
        status = String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self)
        full = DiagnosticReport.text(await DiagnosticReport.gather(sources(status: status), selectedCrash: nil), description: "")
        #expect(full.contains(#""lid":{}"#) && !full.contains("battery_temp") && !full.contains("alice") && !full.contains("bob") && !full.contains("carol"))
    }

    @Test func `a crash keeps the words crash reports use for its fields`() throws {
        func parsed(_ exception: String, _ termination: String) throws -> CrashSummary {
            try #require(CrashSummary.parse("{}\n{\"exception\":\(exception),\"termination\":\(termination)}", process: "FanMonitor", date: now))
        }
        let trap = try parsed(#"{"type":"EXC_BREAKPOINT","signal":"SIGTRAP"}"#, #"{"namespace":"SIGNAL","code":5,"indicator":"Trace/BPT trap: 5"}"#)
        #expect(trap.exception == "EXC_BREAKPOINT (SIGTRAP)" && trap.termination == "Namespace SIGNAL, Code 5, Trace/BPT trap: 5")
        let abort = try parsed(#"{"type":"EXC_CRASH","signal":"SIGABRT"}"#, #"{"namespace":"SIGNAL","code":6,"indicator":"Abort trap: 6"}"#)
        #expect(abort.exception == "EXC_CRASH (SIGABRT)" && abort.termination == "Namespace SIGNAL, Code 6, Abort trap: 6")
        let pointer = try parsed(
            #"{"type":"EXC_BAD_ACCESS","signal":"SIGBUS","subtype":"KERN_PROTECTION_FAILURE at 0x000000016f603ff0"}"#,
            #"{"namespace":"DYLD","code":1,"indicator":"Library missing"}"#)
        #expect(pointer.exception == "EXC_BAD_ACCESS (SIGBUS), KERN_PROTECTION_FAILURE at 0x000000016f603ff0")
        #expect(pointer.termination == "Namespace DYLD, Code 1, Library missing")
        #expect([trap, abort, pointer].allSatisfy { !DiagnosticReport.text(DiagnosticInputs(selectedCrash: $0), description: "").contains("omitted)") })
    }

    @Test func `a crash report keeps the exception and the termination and the top 15 frames only`() throws {
        let crash = try #require(CrashSummary.parse(sampleIPS, process: "FanMonitor", date: now))
        #expect(crash.exception == "EXC_BAD_ACCESS (SIGSEGV), KERN_INVALID_ADDRESS at 0x0000000000000010")
        #expect(crash.termination == "Namespace SIGNAL, Code 11, Segmentation fault: 11")
        #expect(crash.frames.count == 15)
        #expect(crash.frames[0] == "0   FanMonitor            SMCReader.summary() + 148")
        // (6 Dec, P01) A symbol keeps only the characters [A-Za-z0-9_ ().,:+-]: it was "Sequence.map<A>(_:)" here.
        #expect(crash.frames[2] == "2   libswiftCore.dylib    Sequence.mapA(_:) + 528")
        #expect(crash.frames[8] == "8   inject.dylib          4194304")
        #expect(crash.frames[14].hasSuffix("start_wqthread + 8"))
        let all = crash.frames.joined() + crash.exception + crash.termination
        for leak in ["alice", "SMCReader.swift:31", "sixteenth", "9C3A6F1E", "8E2F6A41", "Tor Browser", "Signal", "V82MZ523W9", "4321"] {
            #expect(!all.contains(leak), "\(leak) came out of the crash report")
        }
        #expect(CrashSummary.parse("not a crash report\n{}", process: "FanMonitor", date: now) == nil)
        #expect(CrashSummary.parse("{\"app_name\":\"x\"}\nnot json", process: "FanMonitor", date: now) == nil)
    }

    @Test func `only the newest crash of the last 7 days counts and only for that program`() {
        let day = 86_400.0
        let files: [(name: String, modified: Date)] = [
            ("FanMonitor-2026-11-27-090000.ips", now.addingTimeInterval(-8 * day)),
            ("FanMonitor-2026-12-01-090000.ips", now.addingTimeInterval(-4 * day)),
            ("FanMonitor-2026-12-03-090000.ips", now.addingTimeInterval(-2 * day)),
            ("FanMonitorHelper-2026-12-04-090000.ips", now.addingTimeInterval(-1 * day)),
            ("FanMonitor_2026-12-04-124626_MacBook.cpu_resource.diag", now.addingTimeInterval(-1 * day)),
            ("fancurve-2026-11-20-090000.ips", now.addingTimeInterval(-15 * day)),
        ]
        #expect(DiagnosticReport.latest(files, process: "FanMonitor", now: now)?.name == "FanMonitor-2026-12-03-090000.ips")
        #expect(DiagnosticReport.latest(files, process: "fancurve", now: now) == nil)
    }

    @Test func `a crash report that is not JSON is named but not shown`() async {
        let folder = "/Library/Logs/DiagnosticReports"
        let inputs = await DiagnosticReport.gather(sources(
            files: [folder + "/fancurve-2026-12-05-101500.ips": "Process: fancurve [312]\nPath: /usr/local/libexec/fancurve\n"],
            folders: [folder: [("fancurve-2026-12-05-101500.ips", now.addingTimeInterval(-60))], "/Users/alice/Library/Logs/DiagnosticReports": []]))
        let text = DiagnosticReport.text(inputs, description: "")
        #expect(text.contains("- fancurve: a crash on "))
        #expect(text.contains("in a format Fan Monitor can’t read"))
        #expect(!text.contains("Path: /usr/local"))
        #expect(text.contains("- FanMonitor: none"))
    }

    @Test func `the service and fancurve's state are said in words`() {
        #expect(DiagnosticReport.installed(.unavailable, legacy: true).hasPrefix("with install.sh"))
        #expect(DiagnosticReport.installed(.notInstalled, legacy: false) == "no")
        #expect(DiagnosticReport.installed(.needsApproval, legacy: false).contains("waiting for approval"))
        #expect(DiagnosticReport.running(nil, now: now).hasPrefix("no ("))
        #expect(DiagnosticReport.running(Data(statusJSON.utf8), now: now.addingTimeInterval(600)) == "no, status written 10 min ago")
        #expect(DiagnosticReport.running(Data(statusJSON.replacingOccurrences(of: "\"running\"", with: "\"stopped\"").utf8), now: now)
            .hasPrefix("no, the status says stopped"))
    }
}

struct GitHubIssueTests {
    private func query(_ url: URL) -> [String: String] {
        Dictionary(uniqueKeysWithValues: (URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []).map { ($0.name, $0.value ?? "") })
    }

    @Test func `a short report goes whole into the URL with plus and ampersand and hash intact`() {
        let body = "## What happened\nFans + sleep & wake #2 at 100%\n"
        let link = GitHubIssue.link(title: "Fans + sleep (Mac16,7)", full: body, short: "unused")
        #expect(!link.needsClipboard)
        #expect(link.url.absoluteString.hasPrefix("https://github.com/filnik/mac-fans/issues/new?title="))
        #expect(query(link.url) == ["title": "Fans + sleep (Mac16,7)", "body": body])
    }

    @Test func `a report over the limit puts the description and a summary in the URL and the rest on the clipboard`() async throws {
        let inputs = await DiagnosticReport.gather(sources())
        let description = "Fans stuck at maximum after waking from sleep."
        let full = DiagnosticReport.text(inputs, description: description)
        let short = DiagnosticReport.text(inputs, description: description, full: false)
        #expect(full.utf8.count > 20_000)
        let link = GitHubIssue.link(title: DiagnosticReport.title(inputs, description: description), full: full, short: short)
        #expect(link.needsClipboard)
        #expect(link.url.absoluteString.utf8.count <= GitHubIssue.limit)
        let body = try #require(query(link.url)["body"])
        #expect(body == GitHubIssue.clipboardNote + "\n\n" + short)
        #expect(body.contains(description))
        #expect(body.contains("## SMC (read only)"))
        #expect(!body.contains("## Daemon log"))
        #expect(query(link.url)["title"] == "Fans stuck at maximum after waking from sleep. (Mac16,7, macOS 26.5.1 (25F80))")
    }

    @Test func `a description too long for the URL is cut and the URL still fits`() throws {
        let short = "## What happened\n" + String(repeating: "è lungo & + # ", count: 2000)
        let link = GitHubIssue.link(title: "Problem report", full: short + String(repeating: "x", count: 9000), short: short)
        #expect(link.needsClipboard)
        #expect(link.url.absoluteString.utf8.count <= GitHubIssue.limit)
        let body = try #require(query(link.url)["body"])
        #expect(body.hasPrefix(GitHubIssue.clipboardNote + "\n\n## What happened\nè lungo & + # "))
        #expect(body.hasSuffix("…"))
        #expect(body.utf8.count > 1500)
    }
}

@MainActor
struct ReportControllerTests {
    private func ready(_ controller: ReportController) async {
        // Up to 20 s, which only bounds a hang: the inputs are read off the main thread.
        let deadline = ContinuousClock.now + .seconds(20)
        while controller.sheet?.inputs == nil, ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(5)) }
    }

    @Test func `open GitHub over the limit copies the full report and says so`() async throws {
        var copied: [String] = [], opened: [URL] = []
        let controller = ReportController(sources: sources(), open: { opened.append($0) }, copy: { copied.append($0) })
        controller.show()
        await ready(controller)
        controller.perform(.github, description: "Fans stuck at maximum.")
        #expect(opened.count == 1)
        #expect(copied == [DiagnosticReport.text(try #require(controller.sheet?.inputs), description: "Fans stuck at maximum.")])
        #expect(controller.sheet?.message == "The full report is on the clipboard: paste it into the issue.")
        #expect(controller.sheet?.acted == true)
        controller.perform(.cancel, description: "")
        #expect(controller.sheet == nil)
    }

    @Test(arguments: [true, false])
    func `open GitHub sends the title and the text the dialog shows`(long: Bool) async throws {
        var copied: [String] = [], opened: [URL] = []
        let controller = ReportController(
            sources: long ? sources() : sources(status: "{}", log: ""), open: { opened.append($0) }, copy: { copied.append($0) })
        controller.show()
        await ready(controller)
        let description = String(repeating: "x", count: 44) + " 6F9619FF-8B86-D011-B42D-00C04FC964FF broke"
        let shown = try #require(controller.sheet?.preview(description: description))
        controller.perform(.github, description: description)
        let url = try #require(opened.first)
        let query = Dictionary(uniqueKeysWithValues: (URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        #expect(query["title"] == shown.title && !shown.title.isEmpty && !url.absoluteString.contains("6F9619FF"))
        let body = try #require(query["body"])
        #expect(copied.isEmpty != long)
        if long {
            // The whole text goes to the clipboard; the URL has the note and lines of that same text, the last one cut.
            #expect(copied == [shown.body] && body.hasPrefix(GitHubIssue.clipboardNote + "\n\n"))
            let lines = Set(shown.body.split(separator: "\n", omittingEmptySubsequences: false))
            let sent = body.dropFirst(GitHubIssue.clipboardNote.count + 2).split(separator: "\n", omittingEmptySubsequences: false)
            #expect(sent.count > 10 && sent.dropLast().allSatisfy(lines.contains))
        } else {
            #expect(body == shown.body)
        }
    }

    @Test func `nothing is copied or opened before the user picks an action`() async {
        var used = 0
        let controller = ReportController(sources: sources(), open: { _ in used += 1 }, copy: { _ in used += 1 })
        controller.show()
        await ready(controller)
        #expect(controller.sheet?.inputs != nil)
        #expect(used == 0)
        controller.perform(.copy, description: "")
        #expect(used == 1)
        #expect(controller.sheet?.message == "Copied to the clipboard.")
    }
}

struct ReportLinkTests {
    @Test func `the cards offer the report when fancurve is not running and when a fan write failed`() {
        let smc = SMCSample(fans: [FanReading(current: 2500, target: 2500, minimum: 1350, maximum: 5349, isManual: true)])
        #expect(PanelModel.make(status: nil, smc: smc, fallbackCurve: .standard, now: now).card.report)
        let failed = statusJSON.replacingOccurrences(of: #"{"by_apple":false,"error":false},{"#, with: #"{"by_apple":false,"error":true},{"#)
        let running = FancurveStatus.current(from: Data(statusJSON.utf8), now: now)
        #expect(running != nil)
        #expect(!PanelModel.make(status: running, smc: smc, fallbackCurve: .standard, now: now).card.report)
        #expect(PanelModel.make(status: FancurveStatus.current(from: Data(failed.utf8), now: now), smc: smc, fallbackCurve: .standard, now: now)
            .card.report)
        #expect(ServiceModel.make(state: .notInstalled, running: false, problem: "macOS did not register the fan service.").report)
        #expect(!ServiceModel.make(state: .enabled, running: true).report)
    }
}

/// Writes the report of this very Mac for a person to read: FANMONITOR_REPORT=<file> swift test --filter RealReport.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["FANMONITOR_REPORT"] != nil))
struct RealReport {
    @Test func `the report of this Mac is written for review`() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["FANMONITOR_REPORT"])
        // Outside the app bundle there is no Info.plist: the version comes from bundle.sh, where release.sh takes it.
        let bundle = try String(contentsOf: URL(fileURLWithPath: #filePath).appending(path: "../../../scripts/bundle.sh").standardized, encoding: .utf8)
        let values = ["VERSION", "BUILD"].map { key in
            bundle.split(separator: "\n").first { $0.hasPrefix(key + "=") }?.dropFirst(key.count + 1).split(separator: " ").first.map(String.init)
        }
        var live = DiagnosticSources.live(smc: SMCReader.reportSummary)
        live.info = { (values[0], values[1]) }
        let inputs = await DiagnosticReport.gather(live)
        let text = DiagnosticReport.text(inputs, description: ProcessInfo.processInfo.environment["FANMONITOR_DESCRIPTION"] ?? "")
        try text.write(toFile: path, atomically: true, encoding: .utf8)
        print("REPORT \(text.utf8.count) bytes, \(text.split(separator: "\n", omittingEmptySubsequences: false).count) lines -> \(path)")
    }
}

@MainActor
struct CrashOfferTests {
    private let system = "/Library/Logs/DiagnosticReports"
    private var user: String { "/Users/alice" + system }

    @Test func findsBothProgramsInEitherReadableFolderAndDeduplicatesIncidents() {
        let app = "FanMonitor-2026-12-03.ips", copy = "FanMonitor-copy.ips", daemon = "fancurve-2026-12-04.ips"
        let daemonIPS = sampleIPS.replacingOccurrences(of: "FanMonitor", with: "fancurve")
            .replacingOccurrences(of: "8E2F6A41", with: "12345678")
        for folder in [user, system] {
            let source = sources(files: [folder + "/" + app: sampleIPS, folder + "/" + copy: sampleIPS,
                                         folder + "/" + daemon: daemonIPS, folder + "/FanMonitor-helper.ips": "{}", folder + "/Another.ips": sampleIPS],
                                 folders: [folder: [(app, now), (copy, now), (daemon, now.addingTimeInterval(1)),
                                                    ("FanMonitor-helper.ips", now), ("Another.ips", now)]])
            #expect(CrashIncident.discover(source).map(\.summary.process) == ["fancurve", "FanMonitor"])
        }
    }

    @Test func localDiscoverySkipsLinksAndStillOffersALargeCrash() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let folder = home.appendingPathComponent("Library/Logs/DiagnosticReports")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let privateFile = home.appendingPathComponent("elsewhere")
        try sampleIPS.write(to: privateFile, atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent("FanMonitor-linked.ips"), withDestinationURL: privateFile)
        var source = DiagnosticSources.live { nil }
        source.home = home.path
        let localList = source.list
        source.list = { $0 == folder.path ? localList($0) : nil }
        #expect(CrashIncident.discover(source).isEmpty)
        let large = sampleIPS.replacingOccurrences(of: "KERN_INVALID_ADDRESS", with: String(repeating: "x", count: 4 << 20))
        try large.write(to: folder.appendingPathComponent("FanMonitor-large.ips"), atomically: true, encoding: .utf8)
        let incident = try #require(CrashIncident.discover(source).first)
        #expect(incident.summary.process == "FanMonitor" && incident.summary.frames.isEmpty)
    }

    @Test func offeredCrashesDoNotAccumulateInPreferences() throws {
        let suite = UUID().uuidString, folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "offers.sqlite")
        let old = (0..<2000).map { "old-\($0)" }
        defaults.set(old, forKey: "offeredCrashIDs")
        let summary = try #require(CrashSummary.parse(sampleIPS, process: "FanMonitor", date: now))
        // (6 Dec) The index keeps the newest 200, so of the old list only its end is carried over: it was old[0] here.
        let incidents = [CrashIncident(id: old[1999], summary: summary), CrashIncident(id: "new", summary: summary)]
        let prompt = CrashOffers(defaults: defaults, historyURL: url)
        prompt.load(incidents)
        prompt.present(busy: false)
        #expect(prompt.showing?.id == "new")
        #expect(defaults.object(forKey: "offeredCrashIDs") == nil)
        let next = CrashOffers(defaults: defaults, historyURL: url)
        next.load(incidents)
        #expect(!next.waiting)
        #expect(offeredRows(url) == 200)
    }

    /// How many offers the index holds; -1 when it cannot be read.
    private func offeredRows(_ url: URL) -> Int32 {
        var db: OpaquePointer?, query: OpaquePointer?
        defer { sqlite3_finalize(query); sqlite3_close(db) }
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK,
              sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM offered", -1, &query, nil) == SQLITE_OK, sqlite3_step(query) == SQLITE_ROW
        else { return -1 }
        return sqlite3_column_int(query, 0)
    }

    // (6 Dec) One row per crash ever offered: the index grew for as long as the Mac had crashes.
    @Test func `the index of offered crashes keeps the newest 200`() throws {
        let suite = UUID().uuidString, folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "offers.sqlite")
        let summary = try #require(CrashSummary.parse(sampleIPS, process: "FanMonitor", date: now))
        let incidents = (0..<205).map { CrashIncident(id: "crash-\($0)", summary: summary) }
        let prompt = CrashOffers(defaults: defaults, historyURL: url)
        prompt.load(incidents)
        var offered = 0
        for incident in incidents {
            prompt.present(busy: false)
            if prompt.showing == incident { offered += 1 }
            prompt.dismiss()
        }
        #expect(offered == 205 && offeredRows(url) == 200)
        // The five oldest are the ones forgotten: only they are new again.
        let relaunched = CrashOffers(defaults: defaults, historyURL: url)
        relaunched.load(incidents)
        var again: [String] = []
        for _ in incidents {
            relaunched.present(busy: false)
            if let id = relaunched.showing?.id { again.append(id) }
            relaunched.dismiss()
        }
        #expect(again == (0..<5).map { "crash-\($0)" } && offeredRows(url) == 200)
    }

    @Test func `an index from before the cap keeps working and its offers count as the oldest`() throws {
        let suite = UUID().uuidString, folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appending(path: "offers.sqlite")
        var db: OpaquePointer?
        #expect(sqlite3_open(url.path, &db) == SQLITE_OK)
        let rows = (0..<200).map { "('before-\($0)')" }.joined(separator: ",")
        #expect(sqlite3_exec(db, "CREATE TABLE offered (id TEXT PRIMARY KEY) WITHOUT ROWID; INSERT INTO offered VALUES \(rows)", nil, nil, nil) == SQLITE_OK)
        sqlite3_close(db)
        let summary = try #require(CrashSummary.parse(sampleIPS, process: "FanMonitor", date: now))
        let prompt = CrashOffers(defaults: defaults, historyURL: url)
        prompt.load([CrashIncident(id: "before-7", summary: summary), CrashIncident(id: "new", summary: summary)])
        prompt.present(busy: false)
        #expect(prompt.showing?.id == "new" && offeredRows(url) == 200)
        let next = CrashOffers(defaults: defaults, historyURL: url)
        next.load([CrashIncident(id: "new", summary: summary)])
        #expect(!next.waiting)
    }

    @Test func inaccessibleIndexPreservesMigrationAndTwoPresentersOfferOnce() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        let folder = FileManager.default.temporaryDirectory.appending(path: suite)
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "offers.sqlite")
        let summary = try #require(CrashSummary.parse(sampleIPS, process: "FanMonitor", date: now))
        let incidents = [CrashIncident(id: "old", summary: summary), CrashIncident(id: "new", summary: summary)]
        defaults.set(["old"], forKey: "offeredCrashIDs")
        try Data().write(to: folder)
        let first = CrashOffers(defaults: defaults, historyURL: url)
        first.load(incidents)
        #expect(!first.waiting && defaults.stringArray(forKey: "offeredCrashIDs") == ["old"])
        try FileManager.default.removeItem(at: folder)
        let second = CrashOffers(defaults: defaults, historyURL: url)
        first.load(incidents)
        second.load(incidents)
        first.present(busy: false)
        second.present(busy: false)
        #expect(first.showing?.id == "new" && second.showing == nil && !second.waiting)
        #expect(defaults.object(forKey: "offeredCrashIDs") == nil)
    }

    @Test func offersOnlyWhenIdleRemembersEachOfferAndPersistsOptOut() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let summary = try #require(CrashSummary.parse(sampleIPS, process: "FanMonitor", date: now))
        let first = CrashIncident(id: "first", summary: summary), second = CrashIncident(id: "second", summary: summary)
        let folder = FileManager.default.temporaryDirectory.appending(path: suite)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "offers.sqlite")
        let prompt = CrashOffers(defaults: defaults, historyURL: url)
        prompt.load([first, second])
        prompt.present(busy: true)
        #expect(prompt.showing == nil)
        prompt.present(busy: false)
        #expect(prompt.showing == first)
        let relaunched = CrashOffers(defaults: defaults, historyURL: url)
        relaunched.load([first, second])
        relaunched.present(busy: false)
        #expect(relaunched.showing == second)
        relaunched.dismiss(never: true)
        let disabled = CrashOffers(defaults: defaults, historyURL: url)
        disabled.load([CrashIncident(id: "third", summary: summary)])
        disabled.present(busy: false)
        #expect(disabled.showing == nil && disabled.disabled)
    }

    @Test func selectedIncidentIsScrubbedAndShownEvenIfTheCrashFileIsGone() async throws {
        var selected = try #require(CrashSummary.parse(sampleIPS, process: "fancurve", date: now))
        selected.exception = "EXC_TEST at /Users/alice/dev on Alices-MacBook-Pro"
        let inputs = await DiagnosticReport.gather(sources(), selectedCrash: selected)
        for full in [true, false] {
            let body = DiagnosticReport.text(inputs, description: "", full: full)
            #expect(body.contains("EXC_TEST at ~/dev on <computer name>"))
            #expect(body.contains("### fancurve") && !body.contains("Tor Browser"))
        }
    }
}
