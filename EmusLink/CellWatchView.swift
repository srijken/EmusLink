import SwiftUI

/// What the cell watch measured while driving: the baseline, the latest measurement per situation and the log.
struct CellWatchView: View {
    @EnvironmentObject var store: LiveStore
    @State private var confirmClear = false

    private var w: CellWatchSummary { store.cellWatch }

    var body: some View {
        List {
            Section {
                statusRow
                baselineRow
                if let full = w.latest[.full], full.id != w.baseline?.id {
                    Button("Use the latest full-charge measurement as baseline") {
                        AppModel.shared.setCellBaseline(full)
                    }
                }
            } footer: {
                Text("The baseline is the first measurement at full charge (at least 90 %, at rest). Later full-charge measurements are compared with it.")
            }

            Section("Latest measurements") {
                ForEach([CellWatchEntry.Kind.full, .load, .low, .overnight, .warmModule], id: \.self) { kind in
                    LabeledContent {
                        Text(verbatim: w.latest[kind].map(Self.valueText) ?? "–")
                            .foregroundStyle(color(w.latest[kind]?.level ?? .info))
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(Self.title(kind))
                            if let date = w.latest[kind]?.date {
                                Text(verbatim: date.formatted(date: .abbreviated, time: .shortened))
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }

            Section {
                if w.entries.isEmpty {
                    Text("Nothing measured yet. The app measures by itself while you drive; the Cells screen does not need to be open.")
                        .foregroundStyle(.secondary)
                }
                ForEach(w.entries) { entry in
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: icon(entry.level))
                            .foregroundStyle(color(entry.level))
                            .frame(width: 22)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(Self.title(entry.kind))
                            Text(verbatim: Self.valueText(entry))
                                .font(.subheadline).monospacedDigit()
                            if let note = entry.note {
                                Text(verbatim: note).font(.caption).foregroundStyle(.orange)
                            }
                            Text(verbatim: entry.date.formatted(date: .abbreviated, time: .shortened))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                if !w.entries.isEmpty {
                    Button("Clear the log", role: .destructive) { confirmClear = true }
                }
            } header: { Text("Log") } footer: {
                Text("One line per situation per day: the worst measurement of that day.")
            }

            Section("Rules of thumb") {
                Text("Have it checked when the weakest cell at full charge passes 100 mV below the others or grows by 30 mV, when a cell sags 80 mV more than the others under load, when nearly empty (20 % or less) a cell is more than 150 mV below the others, or when the BMS starts reducing power.")
                Text("Stop and have it checked when one cell module gets 6 °C or more warmer than the rest, or when after hours of parking without charging a cell has dropped 30 mV or more relative to the others.")
                Text("These are rules of thumb, not hard limits. The BMS measures in steps of 10 mV.")
                    .foregroundStyle(.secondary)
            }
            .font(.footnote)
        }
        .navigationTitle("Cell watch")
        .confirmationDialog("Clear the cell watch log and the baseline?", isPresented: $confirmClear,
                            titleVisibility: .visible) {
            Button("Clear", role: .destructive) { AppModel.shared.clearCellWatch() }
        }
    }

    @ViewBuilder private var statusRow: some View {
        switch w.recentLevel {
        case .info:
            Label("No warnings in the last 7 days", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
        case .watch:
            Label("Have the battery checked", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
        case .urgent:
            Label("Stop driving and have the battery checked", systemImage: "exclamationmark.octagon.fill")
                .foregroundStyle(.red)
        }
    }

    private var baselineRow: some View {
        LabeledContent("Baseline") {
            if let base = w.baseline {
                VStack(alignment: .trailing, spacing: 2) {
                    Text(verbatim: Self.valueText(base)).monospacedDigit()
                    Text(verbatim: base.date.formatted(date: .abbreviated, time: .omitted))
                        .font(.caption).foregroundStyle(.secondary)
                }
            } else {
                Text("not yet").foregroundStyle(.secondary)
            }
        }
    }

    static func title(_ kind: CellWatchEntry.Kind) -> LocalizedStringKey {
        switch kind {
        case .full: "At full charge"
        case .load: "Under load"
        case .low: "Nearly empty"
        case .overnight: "After parking"
        case .warmModule: "Warm cell module"
        case .bmsAlert: "BMS intervened"
        }
    }

    /// `cell 78 · −70 mV · 96 %`; for a warm module `cell 89 · +7 °C`. Values and units: not translated.
    static func valueText(_ e: CellWatchEntry) -> String {
        var parts: [String] = []
        if let cell = e.cell { parts.append(String(localized: "cell \(cell + 1)")) }
        if let v = e.value {
            parts.append(e.kind == .warmModule ? String(format: "%+.0f °C", v) : String(format: "%+.0f mV", v))
        }
        if let soc = e.soc { parts.append(String(format: "%.0f %%", soc)) }
        return parts.joined(separator: " · ")
    }

    private func icon(_ level: CellWatchEntry.Level) -> String {
        switch level {
        case .info: "circle.fill"
        case .watch: "exclamationmark.triangle.fill"
        case .urgent: "exclamationmark.octagon.fill"
        }
    }

    private func color(_ level: CellWatchEntry.Level) -> Color {
        switch level {
        case .info: .secondary
        case .watch: .orange
        case .urgent: .red
        }
    }
}

/// A card that opens the Cell watch screen, with the most serious level of the last week.
struct CellWatchLink: View {
    var summary: CellWatchSummary

    var body: some View {
        NavigationLink { CellWatchView() } label: {
            HStack(spacing: 12) {
                Image(systemName: summary.recentLevel == .info ? "waveform.path.ecg" : "exclamationmark.triangle.fill")
                    .font(.title3)
                    .foregroundStyle(summary.recentLevel == .urgent ? .red : summary.recentLevel == .watch ? .orange : .green)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Cell watch").font(.headline)
                    Text(subtitle).font(.footnote).foregroundStyle(.secondary)
                }
                Spacer()
                Image(systemName: "chevron.right").foregroundStyle(.secondary)
            }
            .padding(14)
            .background(RoundedRectangle(cornerRadius: 16).fill(Color.white.opacity(0.06)))
        }
        .buttonStyle(.plain)
    }

    private var subtitle: LocalizedStringKey {
        switch summary.recentLevel {
        case .info: summary.entries.isEmpty ? "Measures the cells by itself while you drive" : "No warnings in the last 7 days"
        case .watch: "Have the battery checked"
        case .urgent: "Stop driving and have the battery checked"
        }
    }
}
