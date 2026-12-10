import SwiftUI

/// Keeps the last built value for a key, so a view's body does not rebuild a series on every hover event or tick.
@MainActor
final class SeriesCache<Key: Equatable, Value> {
    /// How many times `build` has run; tests read it.
    private(set) var builds = 0
    private var entry: (key: Key, value: Value)?

    func value(for key: Key, build: () -> Value) -> Value {
        if let entry, entry.key == key { return entry.value }
        builds += 1
        let value = build()
        entry = (key, value)
        return value
    }
}

/// What History's series depends on: the range, the ring files as last read, and, while the ten minutes come from
/// the app's own samples, those samples.
struct HistoryKey: Equatable {
    var range: HistoryRange
    var rings: Int
    var memory: Date?
    var curve: Curve
    var fans: Int
    var limits: [FanLimits]

    init(range: HistoryRange, rings: RingData, memory: History, curve: Curve, fans: Int = 2, limits: [FanLimits] = []) {
        self.fans = fans
        self.limits = limits
        self.range = range
        self.rings = rings.revision
        self.memory = range == .tenMinutes && rings.temps5s.isEmpty ? memory.samples.last?.time : nil
        self.curve = curve
    }
}

/// What Processes over time depends on.
struct ProcessKey: Equatable {
    var range: HistoryRange
    var rings: Int

    init(range: HistoryRange, rings: RingData) {
        self.range = range
        self.rings = rings.revision
    }
}

/// Reads the pointer's place in its own body, so the plot around it is not drawn again when the pointer moves.
struct HoverReader<Content: View>: View {
    @ObservedObject private var hover: HoverState
    private let content: (Double?) -> Content

    init(_ hover: HoverState, @ViewBuilder content: @escaping (Double?) -> Content) {
        self.hover = hover
        self.content = content
    }

    var body: some View { content(hover.fraction) }
}

/// The pointer's place across a plot, 0...1. Only the views that read it are redrawn when it moves.
@MainActor
final class HoverState: ObservableObject {
    @Published var fraction: Double?

    init(_ fraction: Double? = nil) { self.fraction = fraction }

    /// From the pointer's x inside a plot `width` wide.
    func move(_ phase: HoverPhase, width: Double) {
        switch phase {
        case .active(let location): fraction = min(max(location.x / width, 0), 0.9999)
        case .ended: fraction = nil
        }
    }
}
