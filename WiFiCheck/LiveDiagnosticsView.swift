//
//  LiveDiagnosticsView.swift
//  WiFiCheck
//

import AppKit
import Charts
import SwiftUI

struct LiveDiagnosticsView: View {
    static let windowID = "live-diagnostics"

    @State private var monitor: LiveDiagnosticsMonitor
    @State private var location = LocationAccess()
    @AppStorage("liveDiagnosticsInternetChecks") private var internetChecks = true
    private let isLive: Bool

    init() {
        _monitor = State(initialValue: LiveDiagnosticsMonitor())
        isLive = true
    }

    /// Shows fixed data without starting any checks.
    init(previewing monitor: LiveDiagnosticsMonitor) {
        _monitor = State(initialValue: monitor)
        isLive = false
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                VerdictCard(verdict: monitor.verdict, networkName: monitor.latest?.ssid, vpnActive: monitor.vpnActive)
                if isLive && !location.isGranted {
                    LocationCard(location: location)
                }
                if let radio = monitor.latest, radio.isConnected {
                    ReadingsGrid(radio: radio)
                    SignalCard(samples: monitor.samples)
                    DelayCard(path: monitor.path, internetChecks: $internetChecks)
                    SpeedCard(state: monitor.speed) { monitor.startSpeedTest() }
                    ChannelCard(report: monitor.congestion, scanning: monitor.scanning, error: monitor.scanError) {
                        Task { await monitor.scan() }
                    }
                    HistoryCard(insights: monitor.insights, hasName: radio.ssid != nil, isImported: monitor.historyIsImported)
                }
                EventsCard(events: monitor.events)
            }
            .padding()
        }
        .frame(minWidth: 520, idealWidth: 640, minHeight: 480, idealHeight: 820)
        .task {
            guard isLive else { return }
            monitor.includeInternet = internetChecks
            await monitor.run()
        }
        .onChange(of: internetChecks) { monitor.includeInternet = internetChecks }
    }
}

// MARK: - Styling

private extension Color {
    static func adaptive(light: UInt32, dark: UInt32) -> Color {
        func color(_ hex: UInt32) -> NSColor {
            NSColor(srgbRed: CGFloat(hex >> 16 & 0xFF) / 255, green: CGFloat(hex >> 8 & 0xFF) / 255,
                    blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
        }
        return Color(nsColor: NSColor(name: nil) { appearance in
            color(appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light)
        })
    }

    // A colorblind-safe pair in both appearances.
    static let signalSeries = adaptive(light: 0x257DE0, dark: 0x338CED)
    static let noiseSeries = adaptive(light: 0xF47230, dark: 0xE76624)
}

private extension CheckLevel {
    var image: String {
        switch self {
        case .good: return "checkmark.circle.fill"
        case .warning: return "exclamationmark.triangle.fill"
        case .bad: return "xmark.octagon.fill"
        case .unknown: return "circle.dotted"
        }
    }

    var color: Color {
        switch self {
        case .good: return Color(nsColor: .systemGreen)
        case .warning: return Color(nsColor: .systemOrange)
        case .bad: return Color(nsColor: .systemRed)
        case .unknown: return .secondary
        }
    }

    var spoken: String {
        switch self {
        case .good: return "OK"
        case .warning: return "needs attention"
        case .bad: return "not working"
        case .unknown: return "not checked"
        }
    }
}

private struct Card<Content: View, Accessory: View>: View {
    let title: String
    @ViewBuilder let accessory: Accessory
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(title).font(.headline)
                Spacer()
                accessory
            }
            content
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10))
    }
}

private extension Card where Accessory == EmptyView {
    init(title: String, @ViewBuilder content: () -> Content) {
        self.init(title: title, accessory: { EmptyView() }, content: content)
    }
}

private struct Note: View {
    let text: String
    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }
}

// MARK: - Verdict

private struct VerdictCard: View {
    let verdict: Verdict
    let networkName: String?
    let vpnActive: Bool

    var body: some View {
        Card(title: networkName ?? "Current Connection") {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: verdict.level.image)
                    .font(.system(size: 30))
                    .foregroundStyle(verdict.level.color)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text(verdict.title).font(.title2).fontWeight(.semibold)
                    Text(verdict.detail).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            .accessibilityElement(children: .combine)

            HStack(spacing: 8) {
                ForEach(PathStep.allCases, id: \.self) { step in
                    let level = verdict.steps[step] ?? .unknown
                    if step != .wifi {
                        Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary).accessibilityHidden(true)
                    }
                    Label {
                        Text(step.rawValue)
                    } icon: {
                        Image(systemName: level.image).foregroundStyle(level.color)
                    }
                    .font(.callout)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("\(step.rawValue): \(level.spoken)")
                }
            }
            if vpnActive {
                Note("A VPN is on. These checks go straight over Wi-Fi, so your VPN may block them or perform differently.")
            }
        }
    }
}

private struct LocationCard: View {
    let location: LocationAccess

    var body: some View {
        Card(title: "See the network name and roaming") {
            Text("macOS shares the network name and access point only with apps that have Location access. WiFi/Check never reads your coordinates.")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if location.status == .notDetermined {
                Button("Allow Location Access…") { location.request() }
                    .buttonStyle(WiFiButtonStyle())
            } else {
                Button("Open Location Settings") {
                    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_LocationServices") {
                        NSWorkspace.shared.open(url)
                    }
                }
                .buttonStyle(WiFiButtonStyle())
                Note("Turn on WiFiCheck in the list. Everything else here works without it.")
            }
        }
    }
}

// MARK: - Radio

private struct ReadingsGrid: View {
    let radio: RadioSample

    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 130), spacing: 10)], spacing: 10) {
            Reading(label: "Signal", value: "\(radio.rssi) dBm", note: SignalQuality(rssi: radio.rssi).rawValue)
            Reading(label: "Noise", value: radio.noise == 0 ? "—" : "\(radio.noise) dBm",
                    note: radio.noise == 0 ? "Not reported" : "\(radio.snr) dB below signal")
            Reading(label: "Link Rate", value: "\(Int(radio.transmitRate)) Mbps", note: radio.mode)
            Reading(label: "Channel", value: radio.channel.map(String.init) ?? "—",
                    note: "\(radio.band?.rawValue ?? "Unknown"), \(radio.widthMHz) MHz")
            Reading(label: "Security", value: radio.security.title,
                    note: radio.security == .unknown ? "Not reported" : (radio.security.concern == nil ? "Encrypted" : "Not secure"))
        }
    }
}

private struct Reading: View {
    let label: String
    let value: String
    let note: String

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.title3).fontWeight(.semibold).lineLimit(1).minimumScaleFactor(0.7)
            Text(note).font(.caption).foregroundStyle(.secondary).lineLimit(1)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10))
        .accessibilityElement(children: .combine)
    }
}

private struct SignalCard: View {
    let samples: [RadioSample]
    @State private var selectedDate: Date?

    private var connected: [RadioSample] { samples.filter(\.isConnected) }

    /// The hovered sample, or nil when the pointer is off the chart or over a gap.
    private var selected: RadioSample? {
        guard let selectedDate else { return nil }
        let nearest = connected.min {
            abs($0.date.timeIntervalSince(selectedDate)) < abs($1.date.timeIntervalSince(selectedDate))
        }
        return nearest.flatMap { abs($0.date.timeIntervalSince(selectedDate)) < 3 ? $0 : nil }
    }

    private var timeDomain: ClosedRange<Date> {
        let end = samples.last?.date ?? Date()
        return end.addingTimeInterval(-LiveDiagnosticsMonitor.chartSeconds)...end
    }

    /// Breaks the line wherever the connection dropped.
    private var segments: [(id: Int, samples: [RadioSample])] {
        var result: [(id: Int, samples: [RadioSample])] = []
        for sample in connected {
            if let last = result.last?.samples.last, sample.date.timeIntervalSince(last.date) < 4 {
                result[result.count - 1].samples.append(sample)
            } else {
                result.append((id: result.count, samples: [sample]))
            }
        }
        return result
    }

    var body: some View {
        Card(title: "Signal") {
            HStack(spacing: 14) {
                LegendKey(color: .signalSeries, text: "Signal")
                LegendKey(color: .noiseSeries, text: "Noise")
                Spacer()
                if let selected {
                    Text("\(selected.date.formatted(date: .omitted, time: .standard)): \(selected.rssi) dBm signal, \(selected.noise) dBm noise, \(Int(selected.transmitRate)) Mbps")
                        .font(.caption).monospacedDigit().foregroundStyle(.secondary)
                } else {
                    Note("Last 3 minutes. Higher is better for signal.")
                }
            }
            Chart {
                ForEach(segments, id: \.id) { segment in
                    ForEach(segment.samples, id: \.date) { sample in
                        LineMark(x: .value("Time", sample.date), y: .value("dBm", sample.rssi),
                                 series: .value("Series", "signal-\(segment.id)"))
                            .foregroundStyle(Color.signalSeries)
                        if sample.noise != 0 {
                            LineMark(x: .value("Time", sample.date), y: .value("dBm", sample.noise),
                                     series: .value("Series", "noise-\(segment.id)"))
                                .foregroundStyle(Color.noiseSeries)
                        }
                    }
                }
                .lineStyle(StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
                crosshair
            }
            .chartYScale(domain: -100 ... -20)
            .chartYAxis { AxisMarks(values: [-100, -80, -60, -40, -20]) }
            .modifier(TimeAxis(domain: timeDomain, selection: $selectedDate))
            .frame(height: 150)
            .accessibilityLabel("Signal and noise over the last three minutes")

            Text("Link rate (Mbps)").font(.subheadline)
            Chart {
                ForEach(segments, id: \.id) { segment in
                    ForEach(segment.samples, id: \.date) { sample in
                        LineMark(x: .value("Time", sample.date), y: .value("Mbps", sample.transmitRate),
                                 series: .value("Series", segment.id))
                            .foregroundStyle(Color.signalSeries)
                    }
                }
                .lineStyle(StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
                crosshair
            }
            .chartYScale(domain: .automatic(includesZero: true))
            .modifier(TimeAxis(domain: timeDomain, selection: $selectedDate))
            .frame(height: 90)
            .accessibilityLabel("Link rate over the last three minutes")
            Note("Walk around with your Mac to find dead spots. Link rate is the speed your Mac and the router agreed on, not your internet speed.")
        }
    }

    @ChartContentBuilder
    private var crosshair: some ChartContent {
        if let selected {
            RuleMark(x: .value("Time", selected.date))
                .foregroundStyle(Color.secondary.opacity(0.5))
                .lineStyle(StrokeStyle(lineWidth: 1))
        }
    }
}

private struct TimeAxis: ViewModifier {
    let domain: ClosedRange<Date>
    @Binding var selection: Date?

    func body(content: Content) -> some View {
        content
            .chartXScale(domain: domain)
            .chartXAxis {
                AxisMarks(values: .stride(by: .minute)) { _ in
                    AxisGridLine()
                    AxisValueLabel(format: .dateTime.hour().minute())
                }
            }
            .chartOverlay { proxy in
                GeometryReader { geometry in
                    Rectangle().fill(.clear).contentShape(Rectangle())
                        .onContinuousHover { phase in
                            guard case .active(let point) = phase, let frame = proxy.plotFrame else {
                                selection = nil
                                return
                            }
                            selection = proxy.value(atX: point.x - geometry[frame].minX, as: Date.self)
                        }
                }
            }
    }
}

private struct LegendKey: View {
    let color: Color
    let text: String

    var body: some View {
        HStack(spacing: 5) {
            Capsule().fill(color).frame(width: 14, height: 3)
            Text(text).font(.caption).foregroundStyle(.secondary)
        }
    }
}

// MARK: - Path

private struct DelayCard: View {
    let path: PathResults?
    @Binding var internetChecks: Bool

    var body: some View {
        Card(title: "Delay and Packet Loss") {
            Grid(alignment: .leading, horizontalSpacing: 24, verticalSpacing: 6) {
                GridRow {
                    Text("")
                    Text("Typical")
                    Text("Jitter")
                    Text("Lost")
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                row("Router", path?.router)
                if internetChecks { row("Internet", path?.internet) }
            }
            if internetChecks {
                HStack(spacing: 18) {
                    Text("DNS lookup: \(dnsText)")
                    Text("Web check: \(webText)")
                }
                .font(.callout)
                .monospacedDigit()
            }
            Toggle("Check the internet, not just the router", isOn: $internetChecks)
            Note("While this window is open, WiFi/Check pings your router every 10 seconds. Internet checks also ping 1.1.1.1 (Cloudflare) and load Apple's Wi-Fi sign-in test page.")
        }
    }

    private func row(_ name: String, _ stats: PingStats?) -> some View {
        GridRow {
            Text(name)
            Text(milliseconds(stats?.median))
            Text(milliseconds(stats?.jitter))
            Text(stats.map { $0.received == 0 ? "No reply" : "\(Int($0.lossPercent.rounded()))%" } ?? "—")
        }
        .monospacedDigit()
    }

    private func milliseconds(_ value: Double?) -> String {
        value.map { String(format: "%.1f ms", $0) } ?? "—"
    }

    private var dnsText: String {
        switch path?.dns {
        case .answered(let ms): return "\(Int(ms)) ms"
        case .failed: return "No answer"
        case nil: return "—"
        }
    }

    private var webText: String {
        switch path?.web {
        case .online(let ms): return "\(Int(ms)) ms"
        case .captivePortal: return "Sign-in page"
        case .failed: return "Failed"
        case nil: return "—"
        }
    }
}

private struct SpeedCard: View {
    let state: LiveDiagnosticsMonitor.SpeedState
    let onTest: () -> Void

    var body: some View {
        Card(title: "Speed") {
            Button(state == .running ? "Testing…" : "Test Speed", action: onTest)
                .buttonStyle(WiFiButtonStyle(disabled: state == .running))
                .disabled(state == .running)
        } content: {
            switch state {
            case .idle:
                EmptyView()
            case .running:
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("This takes about 20 seconds. Delay readings will climb while it runs.").foregroundStyle(.secondary)
                }
            case .failed:
                Text("The speed test didn't finish. Check that you're online, then try again.").foregroundStyle(.secondary)
            case .finished(let result):
                HStack(spacing: 28) {
                    figure("Download", megabits(result.downloadBitsPerSecond))
                    figure("Upload", megabits(result.uploadBitsPerSecond))
                    if let idle = result.idleLatency { figure("Delay when idle", "\(Int(idle)) ms") }
                    if let loaded = result.loadedLatency { figure("Delay when busy", "\(Int(loaded)) ms") }
                }
                if let summary = result.lagSummary { Text(summary).foregroundStyle(.secondary) }
            }
            Note("Uses Apple's built-in networkQuality tool. It can transfer hundreds of megabytes, so skip it on a metered connection.")
        }
    }

    private func figure(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.title3).fontWeight(.semibold)
        }
        .accessibilityElement(children: .combine)
    }

    private func megabits(_ value: Double) -> String {
        let mbps = value / 1_000_000
        return mbps < 10 ? String(format: "%.1f Mbps", mbps) : "\(Int(mbps.rounded())) Mbps"
    }
}

// MARK: - Channels

private struct ChannelCard: View {
    let report: CongestionReport?
    let scanning: Bool
    let error: String?
    let onScan: () -> Void

    private static let maxAlternatives = 5

    var body: some View {
        Card(title: "Channel Congestion") {
            Button(scanning ? "Scanning…" : "Scan Again", action: onScan)
                .buttonStyle(WiFiButtonStyle(disabled: scanning))
                .disabled(scanning)
        } content: {
            if let report {
                Text(summary(report)).fixedSize(horizontal: false, vertical: true)
                let shown = [report.current] + report.alternatives.prefix(Self.maxAlternatives)
                Text("Interference from nearby networks (shorter is better)")
                    .font(.caption).foregroundStyle(.secondary)
                Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 6) {
                    ForEach(shown) { usage in
                        GridRow {
                            Text("Channel \(usage.channel)").fontWeight(usage == report.current ? .semibold : .regular)
                            GeometryReader { geometry in
                                Rectangle()
                                    .fill(Color.signalSeries.opacity(usage == report.current ? 1 : 0.5))
                                    .frame(width: geometry.size.width * usage.barFraction)
                            }
                            .frame(height: 12)
                            .background(.quaternary)
                            .clipShape(RoundedRectangle(cornerRadius: 4))
                            .accessibilityHidden(true)
                            Text(usage.level.rawValue).fontWeight(usage == report.current ? .semibold : .regular)
                            Text(rowNote(usage, isCurrent: usage == report.current))
                                .font(.caption).foregroundStyle(.secondary).monospacedDigit()
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
                Note("Based on other \(report.current.band.rawValue) networks: how many overlap each channel and how strong their signals are here, not how much they're being used. Your own signal is shown above and may change a little if you switch.")
            } else {
                Text("No nearby networks found yet. Run a scan to check.").foregroundStyle(.secondary)
            }
            if let error { Note(error) }
        }
    }

    private func summary(_ report: CongestionReport) -> String {
        let current = report.current
        if let suggestion = report.suggestion {
            return "Channel \(current.channel) is \(current.level.rawValue.lowercased()). Channel \(suggestion.channel) looks quieter. If Wi-Fi feels slow, try restarting your router so it can pick again, or choose a channel in its settings."
        }
        return current.networkCount == 0
            ? "You have channel \(current.channel) to yourself."
            : "Channel \(current.channel) is shared, but switching isn't likely to help much."
    }

    private func rowNote(_ usage: ChannelUsage, isCurrent: Bool) -> String {
        var parts = ["\(usage.networkCount) neighbor\(usage.networkCount == 1 ? "" : "s")"]
        if isCurrent { parts.append("yours") }
        if usage.isDFS { parts.append("shared with radar") }
        return parts.joined(separator: ", ")
    }
}

// MARK: - History and events

private struct HistoryCard: View {
    let insights: [HistoryInsight]
    let hasName: Bool
    let isImported: Bool

    var body: some View {
        Card(title: "Compared with Your History") {
            if !insights.isEmpty {
                ForEach(insights) { insight in
                    Label(insight.text, systemImage: insight.image).fixedSize(horizontal: false, vertical: true)
                }
            } else {
                Text(emptyText).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var emptyText: String {
        if isImported { return "You're viewing an imported file, which may be from another Mac. Load this Mac's Wi-Fi data to compare." }
        if !hasName { return "Allow Location access to match this connection with your Wi-Fi history." }
        return "No history is loaded for this network."
    }
}

private struct EventsCard: View {
    let events: [LiveDiagnosticsMonitor.LoggedEvent]

    var body: some View {
        Card(title: "Roaming and Drops") {
            if events.isEmpty {
                Text("No changes since you opened this window.").foregroundStyle(.secondary)
            } else {
                ForEach(events) { entry in
                    HStack(alignment: .firstTextBaseline) {
                        Label(entry.event.title, systemImage: entry.event.image)
                        Spacer()
                        Text(entry.date, format: .dateTime.hour().minute().second())
                            .font(.caption).monospacedDigit().foregroundStyle(.secondary)
                    }
                    .accessibilityElement(children: .combine)
                }
            }
        }
    }
}

#if DEBUG
#Preview {
    LiveDiagnosticsView(previewing: .preview())
        .frame(width: 640, height: 1500)
}
#endif
