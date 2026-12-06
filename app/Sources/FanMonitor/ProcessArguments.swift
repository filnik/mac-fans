import Darwin

enum ProcessArguments {
    /// The program as it was called, then its arguments.
    static func argv(of pid: Int32) -> [String]? {
        var mib = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0 else { return nil }
        return argv(procargs: Array(buffer.prefix(size)))
    }

    /// A KERN_PROCARGS2 buffer holds argc, the executable's path, NUL padding, argv, then the environment.
    static func argv(procargs buffer: [UInt8]) -> [String]? {
        guard buffer.count > 4 else { return nil }
        let argc = Int(buffer.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) })
        guard argc > 0 else { return nil }
        var index = buffer[4...].firstIndex(of: 0) ?? buffer.count
        while index < buffer.count, buffer[index] == 0 { index += 1 }
        var argv: [String] = []
        while argv.count < argc, index < buffer.count {
            let end = buffer[index...].firstIndex(of: 0) ?? buffer.count
            argv.append(String(decoding: buffer[index..<end], as: UTF8.self))
            index = end + 1
        }
        return argv
    }
}
