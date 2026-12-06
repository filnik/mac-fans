// The table of sensor keys below, and the way the chip is told from its name, come from Stats
// (https://github.com/exelban/stats: Modules/Sensors/values.swift, Kit/plugins/SystemKit.swift).
//
// MIT License
//
// Copyright (c) 2019 Serhiy Mytrovtsiy
//
// Permission is hereby granted, free of charge, to any person obtaining a copy
// of this software and associated documentation files (the "Software"), to deal
// in the Software without restriction, including without limitation the rights
// to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
// copies of the Software, and to permit persons to whom the Software is
// furnished to do so, subject to the following conditions:
//
// The above copyright notice and this permission notice shall be included in all
// copies or substantial portions of the Software.
//
// THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
// IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
// FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
// AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
// LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
// OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
// SOFTWARE.

import Foundation

/// What a chip sensor measures, for the Sensors tab: "CPU efficiency core 1" next to `Te05`. The same key means
/// another core on another chip, so the names go by chip family; a key the table does not have keeps its key.
enum SensorNames {
    enum Chip: Sendable, Hashable, CaseIterable {
        /// `m4`: the plain M4; `m4Large`: M4 Pro and M4 Max, whose first two GPU sensors have other keys.
        case m1, m2, m3, m4, m4Large, m5, m6, a18Pro
    }

    enum Kind: Sendable, Equatable { case efficiency, performance, superCore, gpu, memory, memoryProximity }

    struct Name: Sendable, Equatable {
        var kind: Kind
        var number: Int

        var text: String {
            switch kind {
            case .efficiency: String(localized: "CPU efficiency core \(number)", comment: "Temperature sensor")
            case .performance: String(localized: "CPU performance core \(number)", comment: "Temperature sensor")
            case .superCore: String(localized: "CPU super core \(number)", comment: "Temperature sensor; Apple's name for the fastest cores of the M5")
            case .gpu: String(localized: "GPU \(number)", comment: "Temperature sensor")
            case .memory: String(localized: "Memory \(number)", comment: "Temperature sensor")
            case .memoryProximity: String(localized: "Memory proximity \(number)", comment: "Temperature sensor near the memory")
            }
        }
    }

    /// This Mac's chip; nil for one the table does not know.
    static let current = chip(brand: brand())

    /// "Apple M4 Pro" → `m4Large`.
    static func chip(brand: String) -> Chip? {
        let name = brand.lowercased()
        if name.contains("m1") { return .m1 }
        if name.contains("m2") { return .m2 }
        if name.contains("m3") { return .m3 }
        if name.contains("m4") { return name.contains("pro") || name.contains("max") ? .m4Large : .m4 }
        if name.contains("m5") { return .m5 }
        if name.contains("m6") { return .m6 }
        if name.contains("a18 pro") { return .a18Pro }
        return nil
    }

    static func name(_ key: String, chip: Chip?) -> Name? { chip.flatMap { names[$0]?[key] } }

    private static func brand() -> String {
        var size = 0
        guard sysctlbyname("machdep.cpu.brand_string", nil, &size, nil, 0) == 0, size > 0 else { return "" }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctlbyname("machdep.cpu.brand_string", &buffer, &size, nil, 0) == 0 else { return "" }
        return String(decoding: buffer.prefix { $0 != 0 }, as: UTF8.self)
    }

    private static let names: [Chip: [String: Name]] = Dictionary(uniqueKeysWithValues: Chip.allCases.map { chip in
        var names: [String: Name] = [:]
        for (kind, first, keys) in table(chip) {
            for (index, key) in keys.enumerated() { names[key] = Name(kind: kind, number: first + index) }
        }
        return (chip, names)
    })

    /// Each kind's keys in the order of their numbers, which start at `first`.
    private static func table(_ chip: Chip) -> [(kind: Kind, first: Int, keys: [String])] {
        switch chip {
        case .m1:
            [(.efficiency, 1, ["Tp09", "Tp0T"]),
             (.performance, 1, ["Tp01", "Tp05", "Tp0D", "Tp0H", "Tp0L", "Tp0P", "Tp0X", "Tp0b"]),
             (.gpu, 1, ["Tg05", "Tg0D", "Tg0L", "Tg0T"]),
             (.memory, 1, ["Tm02", "Tm06", "Tm08", "Tm09"])]
        case .m2:
            [(.efficiency, 1, ["Tp1h", "Tp1t", "Tp1p", "Tp1l"]),
             (.performance, 1, ["Tp01", "Tp05", "Tp09", "Tp0D", "Tp0X", "Tp0b", "Tp0f", "Tp0j"]),
             (.gpu, 1, ["Tg0f", "Tg0j"])]
        case .m3:
            [(.efficiency, 1, ["Te05", "Te0L", "Te0P", "Te0S"]),
             (.performance, 1, ["Tf04", "Tf09", "Tf0A", "Tf0B", "Tf0D", "Tf0E", "Tf44", "Tf49", "Tf4A", "Tf4B", "Tf4D", "Tf4E"]),
             (.gpu, 1, ["Tf14", "Tf18", "Tf19", "Tf1A", "Tf24", "Tf28", "Tf29", "Tf2A"])]
        case .m4, .m4Large:
            [(.efficiency, 1, ["Te05", "Te0S", "Te09", "Te0H"]),
             (.performance, 1, ["Tp01", "Tp05", "Tp09", "Tp0D", "Tp0V", "Tp0Y", "Tp0b", "Tp0e"]),
             (.gpu, 1, chip == .m4 ? ["Tg0G", "Tg0H"] : ["Tg1U", "Tg1k"]),
             (.gpu, 3, ["Tg0K", "Tg0L", "Tg0d", "Tg0e", "Tg0j", "Tg0k"]),
             (.memoryProximity, 1, ["Tm0p", "Tm1p", "Tm2p"])]
        case .m5:
            [(.superCore, 1, ["Tp00", "Tp04", "Tp08", "Tp0C", "Tp0G", "Tp0K"]),
             (.performance, 1, ["Tp0O", "Tp0R", "Tp0U", "Tp0X", "Tp0a", "Tp0d", "Tp0g", "Tp0j", "Tp0m", "Tp0p", "Tp0u", "Tp0y"]),
             (.gpu, 1, ["Tg0U", "Tg0X", "Tg0d", "Tg0g", "Tg0j", "Tg1Y", "Tg1c", "Tg1g"])]
        case .m6:
            [(.superCore, 1, ["Tp0j", "Tp0g", "Tp09", "Tp07"]),
             (.performance, 1, ["Tp0m", "Tp0L", "Tp0I", "Tp0d", "Tp0E", "Tp0G", "Tp0b", "Tp05"]),
             (.efficiency, 1, ["Te07", "Te08", "Te09", "Te0c", "Te0h", "Te0i"]),
             (.gpu, 1, ["Tg1e", "Tg0d", "Tg0c", "Tg0b", "Tg1c", "Tg1d", "Tg07", "Tg1f", "Tg09", "Tg0a", "Tg1g", "Tg1h"])]
        case .a18Pro:
            [(.efficiency, 1, ["Te05", "Te0S"]),
             (.performance, 1, ["Tp05", "Tp0D"]),
             (.gpu, 1, ["Tg05", "Tg0D", "Tg0L", "Tg0e"])]
        }
    }
}
