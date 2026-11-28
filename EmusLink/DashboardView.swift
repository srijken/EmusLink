import SwiftUI

struct DashboardView: View {
    @EnvironmentObject var store: LiveStore

    private var socGradient: Gradient {
        Gradient(colors: [.red, .orange, .yellow, .green, .green])
    }

    var body: some View {
        let s = store.snapshot
        let e = store.energy
        NavigationStack {
        ScrollView {
            VStack(spacing: 14) {
                statusBar
                temperatureBanner
                bmsBanner

                // Battery
                ZStack {
                    ArcGauge(value: s.soc, range: 0...100, zero: 0, lineWidth: 22, gradient: socGradient)
                    VStack(spacing: 2) {
                        Text(fmt(s.soc, "%.1f"))
                            .font(.system(size: 72, weight: .bold, design: .rounded))
                            .monospacedDigit()
                        Text("% battery").font(.headline).foregroundStyle(.secondary)
                        if let r = store.rangeKm {
                            Text(verbatim: "≈ \(Int(r)) km").font(.title2.weight(.semibold)).padding(.top, 6)
                        } else {
                            Text("range: no consumption yet").font(.footnote).foregroundStyle(.secondary).padding(.top, 6)
                        }
                    }
                }
                .frame(height: 280)
                .padding(.horizontal, 30)

                // Consumption & speed
                HStack(spacing: 12) {
                    GaugeCard(title: "Power", value: s.powerKW, format: "%.1f", unit: "kW",
                              range: -50...100, zero: 0, positive: .orange, negative: .green)
                    GaugeCard(title: "Speed", value: store.speedKmh, format: "%.0f", unit: "km/h",
                              range: 0...140, zero: 0, positive: .blue, negative: .blue)
                }

                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 12) {
                    StatTile(title: "Last 2 km", value: fmt(e.recentWhPerKm, "%.0f"), unit: "Wh/km")
                    StatTile(title: "Trip average", value: fmt(e.tripWhPerKm, "%.0f"), unit: "Wh/km",
                             detail: String(format: "%.1f km · %.2f kWh", e.tripKm, e.tripWh / 1000))
                    StatTile(title: "Last 10 km", value: fmt(e.last10WhPerKm, "%.0f"), unit: "Wh/km")
                    StatTile(title: "Last 100 km", value: fmt(e.last100WhPerKm, "%.0f"), unit: "Wh/km")
                    StatTile(title: "Voltage", value: fmt(s.packVoltage, "%.1f"), unit: "V",
                             detail: s.current.map { String(format: "%.1f A", $0) })
                    StatTile(title: "Battery temperature", value: fmt(s.tempAvg, "%.0f"), unit: "°C",
                             detail: (s.tempMin != nil && s.tempMax != nil)
                                ? String(format: "min %.0f · max %.0f", s.tempMin!, s.tempMax!) : nil,
                             tint: (s.tempMin ?? 10) <= 0 ? .cyan : .primary)
                    NavigationLink { CellsView() } label: {
                        StatTile(title: "Cells", value: fmt(s.cellAvg, "%.2f"), unit: "V",
                                 detail: (s.cellMin != nil && s.cellMax != nil)
                                    ? String(format: "%.2f – %.2f V (Δ %.0f mV)", s.cellMin!, s.cellMax!,
                                             (s.cellMax! - s.cellMin!) * 1000) : nil)
                            .overlay(alignment: .topTrailing) {
                                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary).padding(12)
                            }
                    }
                    .buttonStyle(.plain)
                    StatTile(title: "Remaining", value: fmt(store.remainingKWh, "%.1f"), unit: "kWh",
                             detail: s.soh.map { String(format: "SoH %.0f %%", $0) })
                }
            }
            .padding()
        }
        .background(Color.black.ignoresSafeArea())
        .toolbar(.hidden, for: .navigationBar)
        }
    }

    /// When the BMS itself reports a protection or power reduction; tapping opens the cells screen.
    @ViewBuilder private var bmsBanner: some View {
        if let status = store.snapshot.status, status.hasAlert {
            let texts = status.activeProtections.map(BMSStatus.protectionText)
                      + status.activePowerReductions.map(BMSStatus.powerReductionText)
            let text = AlertNotifier.bmsText(status, new: texts)
            let protection = !status.activeProtections.isEmpty
            NavigationLink { CellsView() } label: {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: protection ? "exclamationmark.octagon.fill" : "tortoise.fill").font(.title2)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: text.title).font(.headline)
                        Text(verbatim: text.body).font(.subheadline)
                    }
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.right").font(.caption)
                }
                .foregroundStyle(protection ? .red : .orange)
                .padding(12)
                .background(RoundedRectangle(cornerRadius: 14).fill((protection ? Color.red : Color.orange).opacity(0.15)))
            }
            .buttonStyle(.plain)
        }
    }

    @ViewBuilder private var temperatureBanner: some View {
        let s = store.snapshot
        let monitor = AppModel.shared.temperature
        if let lo = s.tempMin, let hi = s.tempMax,
           let text = AlertNotifier.temperatureText(store.temperatureState, tempMin: lo, tempMax: hi,
                                                    low: monitor.lowLimit, high: monitor.highLimit) {
            let hot = store.temperatureState == .hot
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: hot ? "thermometer.high" : "thermometer.snowflake")
                    .font(.title2)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: text.title).font(.headline)
                    Text(verbatim: text.body).font(.subheadline)
                }
                Spacer(minLength: 0)
            }
            .foregroundStyle(hot ? .red : .cyan)
            .padding(12)
            .background(RoundedRectangle(cornerRadius: 14).fill((hot ? Color.red : Color.cyan).opacity(0.15)))
        }
    }

    private var statusBar: some View {
        HStack {
            Circle()
                .fill(store.connection == .connected ? Color.green : Color.orange)
                .frame(width: 10, height: 10)
            Text(verbatim: store.connection == .connected ? (store.deviceName ?? store.connection.label) : store.connection.label)
                .font(.subheadline)
            Spacer()
            Image(systemName: "point.3.connected.trianglepath.dotted")
                .foregroundStyle(store.abrpOK ? .green : .secondary)
            Text(verbatim: store.abrpLastSent.map { "ABRP \($0.formatted(date: .omitted, time: .shortened))" } ?? "ABRP –")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}
