import Charts
import SwiftUI

struct HistoryChart: View {
    let bluetooth: Bluetooth
    let item: Item
    let selected: Bool
    @State private var history: ChartHistory?
    @State private var scroll = Date()
    @State private var window: ClosedRange<Int64>?
    @State private var visibleSeconds = 3600.0
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(item.label).font(.headline)
            if let history {
                Chart(history.samples) { sample in
                    marks(sample)
                }
                .chartXAxisLabel("Time")
                .chartYAxisLabel(item.unit ?? item.label)
                .chartXScale(domain: date(history.bounds.lowerBound)...date(max(history.bounds.lowerBound + 1_000, history.bounds.upperBound)))
                .chartScrollableAxes(.horizontal)
                .chartXVisibleDomain(length: visibleSeconds)
                .chartScrollPosition(x: $scroll)
                .frame(height: 190)
                .accessibilityLabel(item.label)
                if history.samples.isEmpty { Text("No readings in this time range.").font(.footnote) }
            } else if error == nil {
                ProgressView("Loading history…")
            }
            if let error {
                Label(error, systemImage: "exclamationmark.circle").font(.footnote)
                    .foregroundStyle(.secondary)
                Button("Retry History") { retry += 1 }
            }
        }
        .onChange(of: scroll) { _, position in requestWindow(at: position) }
        .task(id: LoadKey(active: selected, window: window, retry: retry)) {
            guard selected else { return }
            do {
                if window != nil { try await Task.sleep(for: .milliseconds(180)) }
                repeat {
                    let result = try await fetch(window)
                    try Task.checkCancellation()
                    let first = history == nil
                    history = result
                    error = nil
                    if first {
                        visibleSeconds = max(1, Double(result.coverage.upperBound - result.coverage.lowerBound) / 1_000)
                        scroll = date(max(result.bounds.lowerBound, result.bounds.upperBound - Int64(visibleSeconds * 1_000)))
                    }
                    guard let interval = item.refreshIntervalMs else { return }
                    try await Task.sleep(for: .milliseconds(interval))
                } while !Task.isCancelled
            } catch is CancellationError {
                return
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
    }

    @State private var retry = 0
    private struct LoadKey: Equatable {
        let active: Bool
        let window: ClosedRange<Int64>?
        let retry: Int
    }

    @ChartContentBuilder private func marks(_ sample: HistorySample) -> some ChartContent {
        let x = PlottableValue.value("Time", sample.date)
        let y = PlottableValue.value(item.unit ?? "Reading", sample.value)
        switch item.mark {
        case "point": PointMark(x: x, y: y)
        case "bar": BarMark(x: x, y: y)
        case "area": AreaMark(x: x, y: y)
        default: LineMark(x: x, y: y)
        }
    }

    private func requestWindow(at position: Date) {
        guard selected, let history else { return }
        let span = Int64(visibleSeconds * 1000)
        let start = max(history.bounds.lowerBound, Int64(position.timeIntervalSince1970 * 1000))
        let end = min(history.bounds.upperBound, start + span)
        guard end >= start else { return }
        if history.coverage.contains(start), history.coverage.contains(end) { return }
        let next = max(history.bounds.lowerBound, start - span / 2)...min(history.bounds.upperBound, end + span / 2)
        if window != next { window = next }
    }

    private func fetch(_ window: ClosedRange<Int64>?) async throws -> ChartHistory {
        let session = bluetooth.generation
        var cursor = PageCursor(nil)
        var revision: String?
        var bounds: ClosedRange<Int64>?
        var coverage: ClosedRange<Int64>?
        var samples: [Int64: HistorySample] = [:]
        repeat {
            while bluetooth.busy { try await Task.sleep(for: .milliseconds(50)) }
            try bluetooth.checkSession(session)
            let page: HistoryPage = try await bluetooth.request("history.get", HistoryParameters(
                chart: item.id, fromMs: window?.lowerBound, toMs: window?.upperBound,
                revision: revision, cursor: try cursor.next()
            ))
            try bluetooth.checkSession(session)
            guard !page.revision.isEmpty, page.oldestMs >= 0,
                  page.newestMs <= 253_402_300_799_999, page.oldestMs <= page.fromMs,
                  page.fromMs <= page.toMs, page.toMs <= page.newestMs else { throw LinkError.malformed }
            let pageBounds = page.oldestMs...page.newestMs
            let pageCoverage = page.fromMs...page.toMs
            if let revision {
                guard revision == page.revision, bounds == pageBounds, coverage == pageCoverage else {
                    throw LinkError.malformed
                }
            } else {
                revision = page.revision
                bounds = pageBounds
                coverage = pageCoverage
            }
            for sample in page.samples {
                guard sample.value.isFinite, pageCoverage.contains(sample.timeMs),
                      samples.updateValue(sample, forKey: sample.id) == nil else { throw LinkError.malformed }
            }
            guard samples.count <= 20_000 else { throw LinkError.malformed }
            cursor.cursor = page.nextCursor
        } while cursor.cursor != nil
        guard let bounds, let coverage else { throw LinkError.malformed }
        return ChartHistory(bounds: bounds, coverage: coverage, samples: samples.values.sorted { $0.id < $1.id })
    }

    private func date(_ milliseconds: Int64) -> Date { Date(timeIntervalSince1970: Double(milliseconds) / 1000) }

    private struct ChartHistory {
        let bounds: ClosedRange<Int64>
        let coverage: ClosedRange<Int64>
        let samples: [HistorySample]
    }
}
