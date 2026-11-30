import SwiftUI

/// The individual cells, what the BMS reports about its own status, and its events log.
/// While this screen is open the app asks the BMS for the cells every few seconds.
struct CellsView: View {
    @EnvironmentObject var store: LiveStore
    @State private var mode: Mode = .voltage

    enum Mode: Hashable { case voltage, temperature, balancing }

    var body: some View {
        let s = store.snapshot
        ScrollView {
            VStack(spacing: 14) {
                CellWatchLink(summary: store.cellWatch)
                statusCard(s.status)
                cellsCard(s)
                eventsCard(s)
                rawCard(s)
            }
            .padding()
        }
        .background(Color.black.ignoresSafeArea())
        .navigationTitle("Cells")
        .onAppear { AppModel.shared.ble.setDetailWanted(true) }
        .onDisappear { AppModel.shared.ble.setDetailWanted(false) }
    }

    // MARK: - Status

    private func statusCard(_ status: BMSStatus?) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("BMS status").font(.headline)
            if let status {
                LabeledContent("Charging") { Text(verbatim: BMSStatus.stageText(status.stage)) }
                if let error = BMSStatus.errorText(status.lastError) {
                    LabeledContent("Last charging error") { Text(verbatim: error).foregroundStyle(.orange) }
                }
                if status.hasAlert {
                    ForEach(status.activeProtections, id: \.self) { bit in
                        Label(BMSStatus.protectionText(bit), systemImage: "exclamationmark.octagon.fill")
                            .foregroundStyle(.red)
                    }
                    ForEach(status.activePowerReductions, id: \.self) { bit in
                        Label(BMSStatus.powerReductionText(bit), systemImage: "tortoise.fill")
                            .foregroundStyle(.orange)
                    }
                } else {
                    Label("No protection or power reduction active", systemImage: "checkmark.shield")
                        .foregroundStyle(.green)
                }
            } else {
                Text("No status received yet.").foregroundStyle(.secondary)
            }
        }
        .font(.subheadline)
        .frame(maxWidth: .infinity, alignment: .leading)
        .card()
    }

    // MARK: - Cells

    private func values(_ cells: CellDetail) -> [Double?] {
        switch mode {
        case .voltage: cells.voltages
        case .temperature: cells.moduleTemperatures
        case .balancing: cells.balancing
        }
    }

    private func updated(_ cells: CellDetail) -> Date? {
        switch mode {
        case .voltage: cells.voltagesUpdated
        case .temperature: cells.moduleTemperaturesUpdated
        case .balancing: cells.balancingUpdated
        }
    }

    private func cellsCard(_ s: BMSSnapshot) -> some View {
        let values = values(s.cells)
        return VStack(alignment: .leading, spacing: 10) {
            Text("Cells").font(.headline)
            Picker("Show", selection: $mode) {
                Text("Voltage").tag(Mode.voltage)
                Text("Temperature").tag(Mode.temperature)
                Text("Balancing").tag(Mode.balancing)
            }
            .pickerStyle(.segmented)
            // Right under the picker, so it stays in view together with the grid.
            if let date = updated(s.cells) {
                Text("Updated \(date, style: .relative) ago").font(.caption).foregroundStyle(.secondary)
            }

            if values.isEmpty {
                Text("Waiting for cell data. The app asks the BMS for it every few seconds while this screen is open.")
                    .font(.footnote).foregroundStyle(.secondary)
            } else {
                summary(values, cells: s.cells)
                if mode == .temperature {
                    Text("Cell modules").font(.subheadline.weight(.semibold)).padding(.top, 4)
                }
                grid(values)
                Text(legend).font(.caption).foregroundStyle(.secondary)
                if mode == .temperature { sensors(s.cells) }
            }
        }
        .font(.subheadline)
        .frame(maxWidth: .infinity, alignment: .leading)
        .card()
    }

    private func text(_ value: Double?) -> String {
        guard let value else { return "–" }
        switch mode {
        case .voltage: return String(format: "%.2f", value)
        case .temperature: return String(format: "%.0f°", value)
        case .balancing: return value > 0 ? String(format: "%.0f%%", value) : "·"
        }
    }

    private func unitText(_ value: Double) -> String {
        switch mode {
        case .voltage: String(format: "%.2f V", value)
        case .temperature: String(format: "%.0f °C", value)
        case .balancing: String(format: "%.0f %%", value)
        }
    }

    private func span(_ values: [Double?]) -> String {
        guard let low = CellDetail.lowest(values), let high = CellDetail.highest(values) else { return "–" }
        return low.value == high.value ? unitText(low.value) : "\(String(format: "%.0f", low.value)) – \(unitText(high.value))"
    }

    @ViewBuilder private func summary(_ values: [Double?], cells: CellDetail) -> some View {
        if mode == .temperature {
            LabeledContent("Cell modules") { Text(verbatim: span(values)) }
            LabeledContent("Temperature sensors") { Text(verbatim: span(cells.temperatures)) }
        } else if mode == .balancing {
            let count = values.filter { ($0 ?? 0) > 0 }.count
            Text("\(count) cells balancing").foregroundStyle(.secondary)
        } else {
            if let low = CellDetail.lowest(values), let high = CellDetail.highest(values) {
                Text("Lowest: cell \(low.cell + 1), \(unitText(low.value))")
                Text("Highest: cell \(high.cell + 1), \(unitText(high.value))")
            }
            if mode == .voltage {
                let outliers = CellDetail.outliers(values)
                if outliers.isEmpty {
                    Label("All cells within 20 mV of the median", systemImage: "checkmark.circle")
                        .foregroundStyle(.green)
                } else {
                    let list = outliers.prefix(6)
                        .map { String(format: "%d (%+.0f mV)", $0.cell + 1, $0.deviationMv) }
                        .joined(separator: ", ")
                    Label("More than 20 mV from the median: \(list)", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                }
            }
        }
    }

    private func grid(_ values: [Double?]) -> some View {
        let deviations: [Double?] = switch mode {
        case .voltage: CellDetail.deviationsMv(values)
        case .temperature: CellDetail.median(values).map { avg in values.map { $0.map { $0 - avg } } }
                               ?? values.map { _ in nil }
        case .balancing: values
        }
        let low = CellDetail.lowest(values)?.cell, high = CellDetail.highest(values)?.cell
        return LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 4), count: 8), spacing: 4) {
            ForEach(values.indices, id: \.self) { i in
                VStack(spacing: 1) {
                    Text(verbatim: "\(i + 1)").font(.system(size: 9)).foregroundStyle(.secondary)
                    Text(verbatim: text(values[i]))
                        .font(.system(size: 11, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .minimumScaleFactor(0.7)
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, minHeight: 34)
                .background(RoundedRectangle(cornerRadius: 6).fill(color(deviations[i])))
                .overlay {
                    if mode == .voltage, i == low || i == high {
                        RoundedRectangle(cornerRadius: 6).stroke(i == low ? Color.cyan : Color.orange, lineWidth: 1.5)
                    }
                }
            }
        }
    }

    /// The sensors on the cells (BT4), each under the number of the cell it is attached to.
    @ViewBuilder private func sensors(_ cells: CellDetail) -> some View {
        let list = cells.sensorCells
        Text("Temperature sensors").font(.subheadline.weight(.semibold)).padding(.top, 4)
        if list.isEmpty {
            Text("No temperature sensors reported.").font(.footnote).foregroundStyle(.secondary)
        } else {
            let median = CellDetail.median(cells.temperatures)
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 4), count: 8), spacing: 4) {
                ForEach(list, id: \.self) { i in
                    let value = cells.temperatures[i]
                    VStack(spacing: 1) {
                        Text(verbatim: "\(i + 1)").font(.system(size: 9)).foregroundStyle(.secondary)
                        Text(verbatim: text(value))
                            .font(.system(size: 11, weight: .semibold, design: .rounded))
                            .monospacedDigit()
                    }
                    .frame(maxWidth: .infinity, minHeight: 34)
                    .background(RoundedRectangle(cornerRadius: 6)
                        .fill(color(value.flatMap { v in median.map { v - $0 } })))
                }
            }
            Text("Each sensor is shown under the number of the cell it is attached to. –: the input gives no reading.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    /// Voltage: mV from the median; temperature: °C from the median; balancing: the rate.
    private func color(_ value: Double?) -> Color {
        guard let value else { return .white.opacity(0.06) }
        switch mode {
        case .voltage:
            return abs(value) <= 10 ? .green.opacity(0.25) : abs(value) <= 20 ? .yellow.opacity(0.35) : .red.opacity(0.45)
        case .temperature:
            return abs(value) <= 2 ? .green.opacity(0.25) : abs(value) <= 4 ? .yellow.opacity(0.35) : .red.opacity(0.45)
        case .balancing:
            return value > 0 ? .blue.opacity(0.25 + min(value, 100) / 200) : .white.opacity(0.06)
        }
    }

    private var legend: LocalizedStringKey {
        switch mode {
        case .voltage:
            "Green: within 10 mV of the median (the middle cell), yellow: within 20 mV, red: further. The BMS measures in steps of 10 mV. Lowest cell outlined in blue, highest in orange."
        case .temperature:
            "Green: within 2 °C of the median, yellow: within 4 °C, red: further."
        case .balancing:
            "Balancing current as a share of the maximum. The BMS balances cells above its balancing threshold, mostly at the end of charging."
        }
    }

    // MARK: - Events log

    private func eventsCard(_ s: BMSSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Events log").font(.headline)
                Spacer()
                Button("Refresh") { AppModel.shared.ble.requestEvents() }
                    .font(.subheadline)
            }
            if s.events.isEmpty {
                Text(s.eventsUpdated == nil ? LocalizedStringKey("Not received yet.") : "The log is empty.")
                    .foregroundStyle(.secondary)
            } else {
                ForEach(s.events) { event in
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: icon(event))
                            .foregroundStyle(event.isWarning ? .orange : .secondary)
                            .frame(width: 22)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: event.text)
                            if let date = s.realTime(event) {
                                Text(verbatim: date.formatted(date: .abbreviated, time: .shortened))
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
            if let offset = s.clockOffset, abs(offset) >= 300 {
                Text("The BMS clock is \(Int((abs(offset) / 60).rounded())) min off; the times are corrected.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .font(.subheadline)
        .frame(maxWidth: .infinity, alignment: .leading)
        .card()
    }

    // MARK: - Raw data

    /// The cell sentences as the BMS sent them, to check the decoding against another firmware.
    private func rawCard(_ s: BMSSnapshot) -> some View {
        let text = s.rawCellsText
        return DisclosureGroup("Raw data") {
            VStack(alignment: .leading, spacing: 10) {
                if text.isEmpty {
                    Text("No cell sentences received yet.").foregroundStyle(.secondary)
                } else {
                    Text("The last cell sentences as the BMS sent them. Share them when values look wrong.")
                        .font(.footnote).foregroundStyle(.secondary)
                    ShareLink(item: text) { Label("Share", systemImage: "square.and.arrow.up") }
                    Text(verbatim: text)
                        .font(.system(size: 10, design: .monospaced))
                        .textSelection(.enabled)
                }
            }
            .padding(.top, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .font(.subheadline)
        .card()
    }

    private func icon(_ event: BMSEvent) -> String {
        if event.isWarning { return "exclamationmark.triangle" }
        switch event.code {
        case 22: return "bolt.fill"
        case 23: return "bolt.slash"
        case 24...28, 30, 31: return "battery.100.bolt"
        default: return "info.circle"
        }
    }
}

private extension View {
    func card() -> some View {
        padding(14).background(RoundedRectangle(cornerRadius: 16).fill(Color.white.opacity(0.06)))
    }
}
