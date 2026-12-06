import Foundation

/// scripts/ring-bench.sh: what one refresh of the ring files costs the app while the panel is open, the whole files
/// read again (as the app did) against the new records only (`RingReader`). It writes its own rings to a temporary
/// folder the way fancurve does, record first and header after, and checks that both ways give the same records.
@main
enum RingBench {
    /// A ring file kept open and written like fancurve's.
    struct Ring {
        let file: Int32
        let recordSize: Int
        let capacity: Int
        var next = 0
        var count = 0

        init(_ url: URL, magic: String, recordSize: Int, capacity: Int) {
            (self.recordSize, self.capacity) = (recordSize, capacity)
            file = open(url.path, O_RDWR | O_CREAT | O_TRUNC, 0o644)
            ftruncate(file, off_t(32 + capacity * recordSize))
            write(Array(magic.utf8), at: 0)
            header()
        }

        mutating func append(_ record: [UInt8]) {
            write(record, at: 32 + next * recordSize)
            next = (next + 1) % capacity
            count = min(count + 1, capacity)
            header()
        }

        private func header() {
            write([1, recordSize, capacity, next, count].flatMap { bytes(UInt32($0)) }, at: 4)
        }

        private func write(_ bytes: [UInt8], at offset: Int) {
            _ = bytes.withUnsafeBytes { pwrite(file, $0.baseAddress, $0.count, off_t(offset)) }
        }
    }

    static func bytes<T: FixedWidthInteger>(_ value: T) -> [UInt8] { withUnsafeBytes(of: value.littleEndian) { Array($0) } }
    static func bytes(_ value: Float) -> [UInt8] { bytes(value.bitPattern) }
    static func bytes(_ value: Double) -> [UInt8] { bytes(value.bitPattern) }

    static func temp(_ time: Double) -> [UInt8] {
        let wave = Float(sin(time / 600))
        return bytes(time) + bytes(70 + 8 * wave) + bytes(68 + 8 * wave) + bytes(75 + 8 * wave) + bytes(2500 + 500 * wave)
            + bytes(2600 + 500 * wave) + bytes(Float(2500)) + [2, 3, 0, 2] + [UInt8](repeating: 0, count: 12)
    }

    static func proc(_ time: Double) -> [UInt8] {
        var record = bytes(time) + bytes(Float(1)) + bytes(Float(9))
        for index in 0..<8 {
            let name = Array("process-\(index)".utf8)
            record += name + [UInt8](repeating: 0, count: 32 - name.count) + bytes(Float(1)) + bytes(Float(50)) + bytes(Float(512))
                + bytes(UInt16(1)) + [0, 0]
        }
        return record
    }

    /// The CPU time of the whole process, in milliseconds: the reader works on another thread.
    static func cpu() -> Double { Double(clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID)) / 1e6 }

    static func main() async {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ring-bench-\(getpid())", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        var temps5s = Ring(folder.appendingPathComponent("temps-5s.ring"), magic: "FT5S", recordSize: 48, capacity: 17_280)
        var events = Ring(folder.appendingPathComponent("events.ring"), magic: "FTEV", recordSize: 16, capacity: 4_096)
        var temps1m = Ring(folder.appendingPathComponent("temps-1m.ring"), magic: "FT1M", recordSize: 48, capacity: 10_080)
        var procs = Ring(folder.appendingPathComponent("procs-1m.ring"), magic: "FTP1", recordSize: 400, capacity: 10_080)
        // Full rings, a day and a week old, with `next` close to the end so that the run goes round it.
        var time = 1_800_000_000.0, minute = 1_800_000_000.0, seq: UInt32 = 0
        for _ in 0..<(17_280 + 17_000) {
            time += 5
            temps5s.append(temp(time))
        }
        for _ in 0..<(10_080 + 10_060) {
            minute += 60
            temps1m.append(temp(minute))
            procs.append(proc(minute))
        }
        for _ in 0..<300 {
            seq += 1
            events.append(bytes(time - Double(4_096 - seq)) + bytes(seq) + bytes(UInt16(1)) + bytes(UInt16(0)))
        }

        let reader = RingReader()
        // The first read is of the whole file either way: it is not counted.
        let (firstShort, firstLong) = (await reader.short(in: folder), await reader.long(in: folder))
        var short = (temps: firstShort.temps ?? [], events: firstShort.events ?? [])
        var long = (temps: firstLong.temps ?? [], procs: firstLong.procs ?? [])
        var same = true
        var whole = (short: 0.0, long: 0.0), tail = (short: 0.0, long: 0.0)
        let rounds = (short: 300, long: 40)

        // Every 10 s with the panel open: fancurve has written two 5 s records, and an event now and then.
        for round in 0..<rounds.short {
            for _ in 0..<2 {
                time += 5
                temps5s.append(temp(time))
            }
            if round % 30 == 0 {
                seq += 1
                events.append(bytes(time) + bytes(seq) + bytes(UInt16(1)) + bytes(UInt16(0)))
            }
            let start = cpu()
            let before = (RingFile.temps5s(in: folder), RingFile.events(in: folder))
            let middle = cpu()
            let after = await reader.short(in: folder)
            let end = cpu()
            whole.short += middle - start
            tail.short += end - middle
            short = (after.temps ?? short.temps, after.events ?? short.events)
            same = same && short.temps == before.0 && short.events == before.1
        }
        // Every minute: one record in each of the week's rings.
        for _ in 0..<rounds.long {
            minute += 60
            temps1m.append(temp(minute))
            procs.append(proc(minute))
            let start = cpu()
            let before = (RingFile.temps1m(in: folder), RingFile.procs(in: folder))
            let middle = cpu()
            let after = await reader.long(in: folder)
            let end = cpu()
            whole.long += middle - start
            tail.long += end - middle
            long = (after.temps ?? long.temps, after.procs ?? long.procs)
            same = same && long.temps == before.0 && long.procs == before.1
        }

        func line(_ name: String, _ before: Double, _ after: Double, rounds: Int, every: Double) {
            let (old, new) = (before / Double(rounds), after / Double(rounds))
            print(String(
                format: "%@  whole files %.2f ms (%.3f%% of a core)  new records %.3f ms (%.4f%% of a core)  %.0f times less",
                name, old, old / (every * 10), new, new / (every * 10), old / max(new, 1e-9)))
        }
        print("CPU per refresh, \(short.temps.count) records of 5 s, \(long.temps.count) of a minute")
        line("5 s rings, every 10 s:", whole.short, tail.short, rounds: rounds.short, every: 10)
        line("1 min rings, every 60 s:", whole.long, tail.long, rounds: rounds.long, every: 60)
        print(same ? "both ways gave the same records at every refresh" : "MISMATCH between the two ways")
        if !same { exit(1) }
    }
}
