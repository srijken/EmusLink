import SwiftUI
import Charts

/// How much energy was used and charged over a longer time.
struct EnergyLedgerView: View {
    @EnvironmentObject var store: LiveStore        // redraws as new data comes in
    @State private var period: EnergyLedger.Period = .month
    @State private var confirmClear = false
    @State private var cleared = 0                  // changes after clearing, so the screen redraws

    var body: some View {
        let _ = cleared
        let s = AppModel.shared.ledger.summary(period)
        List {
            Section {
                Picker("Period", selection: $period) {
                    Text("7 days").tag(EnergyLedger.Period.week)
                    Text("30 days").tag(EnergyLedger.Period.month)
                    Text("12 months").tag(EnergyLedger.Period.year)
                    Text("All").tag(EnergyLedger.Period.all)
                }
                .pickerStyle(.segmented)
                .listRowBackground(Color.clear)
            }

            Section {
                row("Used", s.total.usedWh, .orange)
                row("Charged", s.total.chargedWh, .green)
                if s.total.chargedLiveWh > 0 {
                    row("of which with the phone connected", s.total.chargedLiveWh, .secondary, indent: true)
                }
                row("Recovered while braking", s.total.regenWh, .secondary)
                row("Gone while not connected", s.total.lostAwayWh, .secondary)
            } footer: {
                if let since = s.since {
                    Text("Measured since \(since.formatted(date: .abbreviated, time: .omitted)), at the battery: charging losses in the charger are not included.")
                }
            }

            if s.bars.count >= 2 {
                Section {
                    Chart {
                        ForEach(s.bars) { bar in
                            BarMark(x: .value("Date", bar.start, unit: period == .week || period == .month ? .day : .month),
                                    y: .value("kWh", bar.usedKWh))
                                .foregroundStyle(by: .value("Kind", String(localized: "Used")))
                                .position(by: .value("Kind", String(localized: "Used")))
                            BarMark(x: .value("Date", bar.start, unit: period == .week || period == .month ? .day : .month),
                                    y: .value("kWh", bar.chargedKWh))
                                .foregroundStyle(by: .value("Kind", String(localized: "Charged")))
                                .position(by: .value("Kind", String(localized: "Charged")))
                        }
                    }
                    .chartForegroundStyleScale([String(localized: "Used"): Color.orange,
                                                String(localized: "Charged"): Color.green])
                    .chartYAxisLabel { Text(verbatim: "kWh") }
                    .frame(height: 200)
                }
            }

            Section {
                if s.events.isEmpty {
                    Text("No charges seen yet.").foregroundStyle(.secondary)
                }
                ForEach(s.events) { e in
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: e.kind == .lostAway ? "arrow.down.circle" : "bolt.fill")
                            .foregroundStyle(e.kind == .lostAway ? Color.secondary : Color.green)
                            .frame(width: 22)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(Self.title(e.kind))
                            Text(verbatim: Self.detail(e)).font(.subheadline).monospacedDigit()
                            Text(verbatim: Self.when(e)).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            } header: { Text("Charges") } footer: {
                Text("Charging while the phone is not in the car is seen when it connects again: the BMS then reports more stored charge than when the connection was lost. Less charge means energy went while nobody was looking, for example a drive without the phone.")
            }

            Section {
                Button("Clear the energy history", role: .destructive) { confirmClear = true }
            }
        }
        .navigationTitle("Energy")
        .confirmationDialog("Clear the energy history?", isPresented: $confirmClear, titleVisibility: .visible) {
            Button("Clear", role: .destructive) {
                AppModel.shared.ledger.clear()
                cleared += 1
            }
        }
    }

    private func row(_ label: LocalizedStringKey, _ wh: Double, _ color: Color, indent: Bool = false) -> some View {
        LabeledContent {
            Text(verbatim: Self.kWh(wh)).monospacedDigit().foregroundStyle(color)
        } label: {
            Text(label).padding(.leading, indent ? 16 : 0).foregroundStyle(indent ? .secondary : .primary)
        }
    }

    static func kWh(_ wh: Double) -> String {
        wh >= 100_000 ? String(format: "%.0f kWh", wh / 1000) : String(format: "%.1f kWh", wh / 1000)
    }

    static func title(_ kind: LedgerEvent.Kind) -> LocalizedStringKey {
        switch kind {
        case .chargedLive: "Charged (phone connected)"
        case .chargedAway: "Charged"
        case .lostAway: "Gone while not connected"
        }
    }

    /// `+12.4 kWh · 38 → 91 %`. Values and units: not translated.
    static func detail(_ e: LedgerEvent) -> String {
        var text = String(format: "%@%.1f kWh", e.kind == .lostAway ? "−" : "+", e.wh / 1000)
        if let a = e.socBefore, let b = e.socAfter { text += String(format: " · %.0f → %.0f %%", a, b) }
        return text
    }

    static func when(_ e: LedgerEvent) -> String {
        "\(e.from.formatted(date: .abbreviated, time: .shortened)) – \(e.to.formatted(date: .abbreviated, time: .shortened))"
    }
}

/// A card on the Insights screen that opens the energy history, with the last 30 days.
struct EnergyLedgerLink: View {
    @EnvironmentObject var store: LiveStore

    var body: some View {
        let s = AppModel.shared.ledger.summary(.month)
        NavigationLink { EnergyLedgerView() } label: {
            HStack(spacing: 12) {
                Image(systemName: "bolt.batteryblock").font(.title3).foregroundStyle(.green)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Energy").font(.headline)
                    Text("Last 30 days: \(EnergyLedgerView.kWh(s.total.usedWh)) used, \(EnergyLedgerView.kWh(s.total.chargedWh)) charged")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Spacer()
                Image(systemName: "chevron.right").foregroundStyle(.secondary)
            }
            .padding(14)
            .background(RoundedRectangle(cornerRadius: 16).fill(Color.white.opacity(0.06)))
        }
        .buttonStyle(.plain)
    }
}
