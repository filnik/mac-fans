import Foundation

/// The places macOS asks the user about before an app opens a file in them. Fan Monitor lists programs that may live
/// there and never opens their files: the question would name Fan Monitor for something the user didn't ask it to do.
enum PrivatePlaces {
    /// Inside any home: Files & Folders (macOS 10.15), iCloud Drive and the other clouds, other apps' data (macOS 14 and 15).
    private static let folders = [
        ["desktop"], ["documents"], ["downloads"], ["library", "mobile documents"], ["library", "cloudstorage"],
        ["library", "containers"], ["library", "group containers"],
    ]

    /// Whether files at `path` can be opened without macOS asking. It looks at the text of the path alone, never at the disk.
    static func canRead(
        _ path: String, home: String = NSHomeDirectory(), volumes: @autoclosure () -> [String] = askedVolumes()
    ) -> Bool {
        let place = parts(path)
        guard path.hasPrefix("/"), !place.contains(".."), place.first != "volumes" else { return false }
        // Where macOS runs an app opened straight from Downloads or a disk image: whether it asks there is not known.
        guard !place.contains("apptranslocation") else { return false }
        let homes = [place.first == "users" ? Array(place.prefix(2)) : [], parts(home)].filter { !$0.isEmpty && place.starts(with: $0) }
        guard !homes.contains(where: { home in folders.contains { place.dropFirst(home.count).starts(with: $0) } }) else { return false }
        return !volumes().map(parts).contains { !$0.isEmpty && place.starts(with: $0) }
    }

    static func isSame(_ one: String, _ other: String) -> Bool { parts(one) == parts(other) }

    /// The folders of a path as APFS compares them, without letter case, and with one name for the two of the data volume.
    private static func parts(_ path: String) -> [String] {
        let parts = path.folding(options: .caseInsensitive, locale: nil).split(separator: "/").map(String.init).filter { $0 != "." }
        return parts.starts(with: ["system", "volumes", "data"]) ? Array(parts.dropFirst(3)) : parts
    }

    /// Where network and removable volumes are mounted outside /Volumes, from the kernel's table: no volume is touched or waited for.
    static func askedVolumes() -> [String] {
        let count = getfsstat(nil, 0, MNT_NOWAIT)
        guard count > 0 else { return [] }
        var table = Array(repeating: statfs(), count: Int(count))
        let filled = getfsstat(&table, count * Int32(MemoryLayout<statfs>.stride), MNT_NOWAIT)
        let asked = table.prefix(Int(max(0, filled))).filter { volume in
            volume.f_flags & UInt32(MNT_LOCAL) == 0 || volume.f_flags & UInt32(MNT_REMOVABLE) != 0
        }
        return asked.map { volume in
            withUnsafeBytes(of: volume.f_mntonname) { name in String(decoding: name.prefix { $0 != 0 }, as: UTF8.self) }
        }
    }
}
