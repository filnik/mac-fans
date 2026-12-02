import Foundation
import Observation

/// Samples the SMC and fancurve's status file: every second with the panel open, every 5 s with it closed.
@MainActor
@Observable
final class MonitorStore {
    private(set) var model = PanelModel.empty
    private(set) var history = History()
    @ObservationIgnored var onChange: (() -> Void)?

    @ObservationIgnored private let reader = SMCReader()
    @ObservationIgnored private var loop: Task<Void, Never>?
    @ObservationIgnored private var panelOpen = false
    @ObservationIgnored private var smc = SMCSample()
    @ObservationIgnored private var lastSample = Date.distantPast
    @ObservationIgnored private var curve = Curve.standard

    func start() {
        loop?.cancel()
        loop = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.tick()
                let open = self.panelOpen
                try? await Task.sleep(for: .seconds(open ? 1 : 5), tolerance: .seconds(open ? 0.1 : 1))
            }
        }
    }

    func setPanelOpen(_ open: Bool) {
        guard open != panelOpen else { return }
        panelOpen = open
        start()
    }

    private func tick() async {
        let now = Date.now
        let status = FancurveStatus.load(now: now)
        if let status { curve = status.curve }
        // With the panel open the SMC is read every other second: the ticks in between only move the countdown.
        if now.timeIntervalSince(lastSample) >= (panelOpen ? 1.9 : 0) {
            // With the panel closed and fancurve reporting its reading, the 138 sensors can stay unread.
            let needsSensors = panelOpen || status == nil || status?.warming == true || status?.reading == nil
            var sample = await reader.sample(sensors: needsSensors)
            guard !Task.isCancelled else { return }
            if !needsSensors { sample.sensors = smc.sensors }
            smc = sample
            lastSample = now
            history.append(HistorySample(
                time: now, average: status.flatMap { $0.warming ? nil : $0.average },
                reading: status?.reading ?? (needsSensors ? sample.hottest?.value : nil),
                fans: sample.fans.map(\.current), level: status.map { $0.curve.clamped($0.level) }))
        }
        model = PanelModel.make(status: status, smc: smc, fallbackCurve: curve, now: now)
        onChange?()
    }
}
