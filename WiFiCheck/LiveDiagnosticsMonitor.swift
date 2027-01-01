//
//  LiveDiagnosticsMonitor.swift
//  WiFiCheck
//
//  Collects live data for Live Diagnostics. Runs only while its window is open.
//

import CoreLocation
import CoreWLAN
import Foundation
import Network
import Observation
import SystemConfiguration
import os.log

// MARK: - Radio

/// Reads CoreWLAN. These calls block, so run them off the main actor.
enum WiFiRadio {
    static func sample() -> RadioSample {
        var result = RadioSample()
        guard let interface = CWWiFiClient.shared().interface() else {
            result.powerOn = false
            return result
        }
        result.powerOn = interface.powerOn()
        result.ssid = interface.ssid()
        result.bssid = interface.bssid()
        result.rssi = interface.rssiValue()
        result.noise = interface.noiseMeasurement()
        result.transmitRate = interface.transmitRate()
        result.mode = modeName(interface.activePHYMode())
        result.security = security(interface.security())
        if let channel = interface.wlanChannel() {
            result.channel = channel.channelNumber
            result.band = band(channel)
            result.widthMHz = widthMHz(channel)
            if result.band == .ghz6, result.mode == "Wi-Fi 6" { result.mode = "Wi-Fi 6E" }
        }
        return result
    }

    static func cachedNearby() -> [NearbyAP] {
        nearby(CWWiFiClient.shared().interface()?.cachedScanResults() ?? [])
    }

    /// Takes a few seconds and can briefly slow the connection.
    static func scan() throws -> [NearbyAP] {
        nearby(try CWWiFiClient.shared().interface()?.scanForNetworks(withSSID: nil) ?? [])
    }

    static func supportedChannels(in target: WiFiBand) -> Set<Int>? {
        guard let channels = CWWiFiClient.shared().interface()?.supportedWLANChannels() else { return nil }
        let numbers = Set(channels.filter { band($0) == target }.map(\.channelNumber))
        return numbers.isEmpty ? nil : numbers
    }

    private static func nearby(_ networks: Set<CWNetwork>) -> [NearbyAP] {
        networks.compactMap { network in
            guard let channel = network.wlanChannel, let band = band(channel) else { return nil }
            return NearbyAP(bssid: network.bssid, channel: channel.channelNumber, band: band,
                            widthMHz: widthMHz(channel), rssi: network.rssiValue)
        }
    }

    private static func band(_ channel: CWChannel) -> WiFiBand? {
        switch channel.channelBand {
        case .band2GHz: return .ghz2
        case .band5GHz: return .ghz5
        case .band6GHz: return .ghz6
        default: return nil
        }
    }

    private static func widthMHz(_ channel: CWChannel) -> Int {
        switch channel.channelWidth {
        case .width40MHz: return 40
        case .width80MHz: return 80
        case .width160MHz: return 160
        default: return 20
        }
    }

    private static func modeName(_ mode: CWPHYMode) -> String {
        switch mode {
        case .mode11a: return "802.11a"
        case .mode11b: return "802.11b"
        case .mode11g: return "802.11g"
        case .mode11n: return "Wi-Fi 4"
        case .mode11ac: return "Wi-Fi 5"
        case .mode11ax: return "Wi-Fi 6"
        default: return "Unknown"
        }
    }

    private static func security(_ value: CWSecurity) -> LinkSecurity {
        switch value {
        case .none: return .open
        case .OWE, .oweTransition: return .enhancedOpen
        case .WEP, .dynamicWEP: return .wep
        case .wpaPersonal, .wpaPersonalMixed, .wpaEnterprise, .wpaEnterpriseMixed: return .wpa
        case .wpa2Personal, .wpa2Enterprise, .personal, .enterprise: return .wpa2
        case .wpa3Personal, .wpa3Enterprise, .wpa3Transition: return .wpa3
        default: return .unknown
        }
    }
}

// MARK: - Route

/// Router and DNS servers for the Wi-Fi interface, even when Ethernet or a VPN is primary.
struct WiFiRoute {
    var router: String?
    var dnsServer: String?
    /// This Mac's IPv4 address on Wi-Fi.
    var localAddress: String?
    var vpnActive = false

    static func current(interface: String) -> WiFiRoute {
        var route = WiFiRoute()
        guard let store = SCDynamicStoreCreate(nil, "WiFiCheck" as CFString, nil, nil) else { return route }
        func value(_ key: String) -> [String: Any]? {
            SCDynamicStoreCopyValue(store, key as CFString) as? [String: Any]
        }

        if let primary = value("State:/Network/Global/IPv4")?["PrimaryInterface"] as? String {
            route.vpnActive = ["utun", "ipsec", "ppp"].contains { primary.hasPrefix($0) }
        }
        let keys = SCDynamicStoreCopyKeyList(store, "State:/Network/Service/[^/]+/IPv4" as CFString) as? [String] ?? []
        for key in keys {
            guard let ipv4 = value(key), ipv4["InterfaceName"] as? String == interface else { continue }
            if let router = ipv4["Router"] as? String, IPv4Address(router) != nil { route.router = router }
            route.localAddress = (ipv4["Addresses"] as? [String])?.first { IPv4Address($0) != nil }
            let service = key.split(separator: "/")[3]
            // Servers the user typed in override the ones from DHCP.
            let servers = value("Setup:/Network/Service/\(service)/DNS")?["ServerAddresses"] as? [String]
                ?? value("State:/Network/Service/\(service)/DNS")?["ServerAddresses"] as? [String]
            route.dnsServer = servers?.first { IPv4Address($0) != nil } ?? servers?.first { IPv6Address($0) != nil }
        }
        return route
    }
}

// MARK: - Path checks

enum PathProbe {
    /// Cloudflare's public resolver; answers pings reliably worldwide.
    static let internetHost = "1.1.1.1"
    private static let hotspotHost = "captive.apple.com"

    static func run(interface: String, route: WiFiRoute, includeInternet: Bool) async -> PathResults {
        async let router = ping(route.router, interface: interface)
        guard includeInternet else { return PathResults(router: await router) }
        async let internet = ping(internetHost, interface: interface)
        async let dns = lookup(route.dnsServer, from: route.localAddress)
        async let web = web(interface: interface)
        return await PathResults(router: router, internet: internet, dns: dns, web: web)
    }

    private static func ping(_ host: String?, interface: String) async -> PingStats? {
        guard let host else { return nil }
        let output = await tool("/sbin/ping", ["-n", "-c", "5", "-i", "0.2", "-W", "1000", "-b", interface, host], timeout: 8)
        // "No route to host" exits without a summary, which is still a failed ping.
        return output.flatMap(PingStats.parse) ?? PingStats(sent: 5, received: 0, times: [])
    }

    private static func lookup(_ server: String?, from localAddress: String?) async -> DNSCheck? {
        guard let server else { return nil }
        var args = ["+time=2", "+tries=1", "@\(server)", hotspotHost, "A"]
        // Send from the Wi-Fi address so Ethernet or a VPN doesn't carry the query. That
        // can't reach a DNS server running on this Mac, and doesn't apply to IPv6 servers.
        if let localAddress, let address = IPv4Address(server), !address.isLoopback {
            args = ["-b", localAddress] + args
        }
        let output = await tool("/usr/bin/dig", args, timeout: 5)
        return output.map(DNSCheck.parse) ?? .failed
    }

    /// curl rather than URLSession: it can be pinned to the Wi-Fi interface, and Apple's check
    /// page is plain HTTP, which would otherwise need an App Transport Security exception.
    private static func web(interface: String) async -> WebCheck {
        let output = await tool("/usr/bin/curl", [
            "-q", "-s", "--noproxy", "*", "--interface", interface, "-m", "5", "--max-filesize", "100000",
            "-w", "\n%{http_code} %{time_total}", "http://\(hotspotHost)/hotspot-detect.html"
        ], timeout: 8)
        return output.map(WebCheck.parse) ?? .failed
    }

    /// Runs a tool off the main and cooperative threads, since `Utils` blocks until it exits.
    /// Cancelling the calling task terminates the tool.
    static func tool(_ path: String, _ args: [String], timeout: TimeInterval) async -> String? {
        let canceler = ProcessCanceler()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .utility).async {
                    let result = try? Utils.runCommandWithStatus(path, withArgs: args, timeout: timeout, onStart: canceler.started)
                    continuation.resume(returning: result?.output)
                }
            }
        } onCancel: {
            canceler.cancel()
        }
    }
}

/// Terminates a process on cancellation, even if cancellation comes before it starts.
private final class ProcessCanceler: @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?
    private var isCanceled = false

    func started(_ process: Process) {
        lock.lock()
        defer { lock.unlock() }
        self.process = process
        if isCanceled { process.terminate() }
    }

    func cancel() {
        lock.lock()
        defer { lock.unlock() }
        isCanceled = true
        if let process, process.isRunning { process.terminate() }
    }
}

// MARK: - Location access

/// macOS hides the SSID and BSSID from apps without Location access. Coordinates are never read.
@MainActor @Observable
final class LocationAccess: NSObject, CLLocationManagerDelegate {
    private(set) var status: CLAuthorizationStatus
    @ObservationIgnored private let manager = CLLocationManager()

    var isGranted: Bool { status == .authorizedAlways }

    override init() {
        status = manager.authorizationStatus
        super.init()
        manager.delegate = self
    }

    func request() {
        manager.requestWhenInUseAuthorization()
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = manager.authorizationStatus
        Task { @MainActor in self.status = status }
    }
}

// MARK: - CoreWLAN events

/// Forwards CoreWLAN's background-queue callbacks so changes are sampled right away.
private final class WiFiEventRelay: NSObject, CWEventDelegate {
    var onChange: (() -> Void)?

    func start() {
        let client = CWWiFiClient.shared()
        client.delegate = self
        for event in [CWEventType.powerDidChange, .ssidDidChange, .bssidDidChange, .linkDidChange] {
            do {
                try client.startMonitoringEvent(with: event)
            } catch {
                // Polling still catches changes, up to a second later.
                Logger(subsystem: "com.ciretose.wificheck", category: "LiveDiagnostics")
                    .warning("Couldn't monitor Wi-Fi events: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    func stop() {
        try? CWWiFiClient.shared().stopMonitoringAllEvents()
        CWWiFiClient.shared().delegate = nil
    }

    func powerStateDidChangeForWiFiInterface(withName interfaceName: String) { onChange?() }
    func ssidDidChangeForWiFiInterface(withName interfaceName: String) { onChange?() }
    func bssidDidChangeForWiFiInterface(withName interfaceName: String) { onChange?() }
    func linkDidChangeForWiFiInterface(withName interfaceName: String) { onChange?() }
}

// MARK: - Monitor

@MainActor @Observable
final class LiveDiagnosticsMonitor {
    struct LoggedEvent: Identifiable {
        let id = UUID()
        let date: Date
        let event: LinkEvent
    }

    enum SpeedState: Equatable {
        case idle, running, failed
        case finished(SpeedResult)
    }

    static let chartSeconds: TimeInterval = 180
    private static let pathInterval: Duration = .seconds(10)
    private static let burstsToCombine = 3
    private static let maxEvents = 100

    private(set) var samples: [RadioSample] = []
    private(set) var path: PathResults?
    private(set) var events: [LoggedEvent] = []
    private(set) var insights: [HistoryInsight] = []
    private(set) var congestion: CongestionReport?
    private(set) var speed = SpeedState.idle
    private(set) var scanning = false
    private(set) var scanError: String?
    private(set) var vpnActive = false
    private(set) var historyIsImported = false

    var includeInternet = true {
        didSet {
            guard includeInternet != oldValue else { return }
            resetPath()
        }
    }

    var latest: RadioSample? { samples.last }
    var verdict: Verdict { Verdict.evaluate(radio: latest, path: path) }

    @ObservationIgnored private let relay = WiFiEventRelay()
    @ObservationIgnored private var nearby: [NearbyAP] = []
    @ObservationIgnored private var supported: [WiFiBand: Set<Int>] = [:]
    @ObservationIgnored private var routerBursts: [PingStats] = []
    @ObservationIgnored private var internetBursts: [PingStats] = []
    @ObservationIgnored private var speedTask: Task<Void, Never>?
    /// Bumped when the connection changes, so a check already running can't report on the old one.
    @ObservationIgnored private var pathGeneration = 0

    /// Runs until the calling task is cancelled.
    func run() async {
        relay.onChange = { [weak self] in
            Task { @MainActor in await self?.sampleRadio() }
        }
        relay.start()
        defer {
            relay.stop()
            speedTask?.cancel()
        }

        nearby = await Task.detached { WiFiRadio.cachedNearby() }.value
        await withTaskGroup(of: Void.self) { group in
            group.addTask { await self.radioLoop() }
            group.addTask { await self.pathLoop() }
        }
    }

    private func radioLoop() async {
        while !Task.isCancelled {
            await sampleRadio()
            try? await Task.sleep(for: .seconds(1))
        }
    }

    private func pathLoop() async {
        while !Task.isCancelled {
            guard latest?.isConnected == true else {
                try? await Task.sleep(for: .milliseconds(500))
                continue
            }
            let generation = pathGeneration
            await checkPath()
            // Check again right away if the connection changed while this was running.
            let deadline = ContinuousClock.now + Self.pathInterval
            while !Task.isCancelled, generation == pathGeneration, ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(500))
            }
        }
    }

    private func sampleRadio() async {
        let sample = await Task.detached { WiFiRadio.sample() }.value
        // Event-driven and timed samples can finish out of order.
        if let latest, sample.date <= latest.date { return }

        let previous = latest
        samples.append(sample)
        samples.removeAll { sample.date.timeIntervalSince($0.date) > Self.chartSeconds }

        let changes = previous.map { LinkEvent.changes(from: $0, to: sample) } ?? []
        if !changes.isEmpty {
            events.insert(contentsOf: changes.map { LoggedEvent(date: sample.date, event: $0) }, at: 0)
            events = Array(events.prefix(Self.maxEvents))
            resetPath()
        }
        if previous == nil || !changes.isEmpty || previous?.bssid != sample.bssid {
            updateInsights()
            await updateCongestion()
        }
    }

    private func resetPath() {
        pathGeneration += 1
        path = nil
        routerBursts = []
        internetBursts = []
    }

    private func checkPath() async {
        let generation = pathGeneration
        let includeInternet = includeInternet
        let (interface, route) = await Task.detached {
            let name = CWWiFiClient.shared().interface()?.interfaceName ?? Constants.defaultWiFiDevice
            return (name, WiFiRoute.current(interface: name))
        }.value
        var results = await PathProbe.run(interface: interface, route: route, includeInternet: includeInternet)
        guard generation == pathGeneration, !Task.isCancelled else { return }

        vpnActive = route.vpnActive
        results.router = Self.smooth(results.router, into: &routerBursts)
        results.internet = Self.smooth(results.internet, into: &internetBursts)
        path = results
        updateInsights()
    }

    /// Averages recent bursts, but reports a fully failed burst as is so an outage shows immediately.
    private static func smooth(_ burst: PingStats?, into bursts: inout [PingStats]) -> PingStats? {
        guard let burst else { return nil }
        bursts = Array((bursts + [burst]).suffix(burstsToCombine))
        return burst.received == 0 ? burst : PingStats.combined(bursts)
    }

    private func updateInsights() {
        // An imported file may be from another Mac, so don't compare it with this connection.
        historyIsImported = WiFiDataManager.shared.isLoadedFromFile
        guard !historyIsImported, let radio = latest, let ssid = radio.ssid,
              let network = WiFiDataManager.shared.getWiFiDataList().first(where: { $0.ssidString() == ssid }) else {
            insights = []
            return
        }
        insights = HistoryInsight.insights(radio: radio, network: network)
    }

    private func updateCongestion() async {
        guard let radio = latest, radio.isConnected, let band = radio.band, !nearby.isEmpty else {
            congestion = nil
            return
        }
        if supported[band] == nil {
            supported[band] = await Task.detached { WiFiRadio.supportedChannels(in: band) }.value
        }
        congestion = CongestionReport.analyze(radio: radio, nearby: nearby, supported: supported[band])
    }

    func scan() async {
        guard !scanning else { return }
        scanning = true
        scanError = nil
        let result = await Task.detached { Result { try WiFiRadio.scan() } }.value
        scanning = false
        switch result {
        case .success(let found):
            nearby = found
            await updateCongestion()
        case .failure(let error):
            scanError = "The scan didn't finish: \(error.localizedDescription) Try again in a moment."
        }
    }

    /// Stops with the monitor, so closing the window doesn't leave a large transfer running.
    func startSpeedTest() {
        guard speed != .running else { return }
        speed = .running
        speedTask = Task { await testSpeed() }
    }

    private func testSpeed() async {
        let interface = await Task.detached { CWWiFiClient.shared().interface()?.interfaceName }.value
            ?? Constants.defaultWiFiDevice
        let output = await PathProbe.tool("/usr/bin/networkQuality", ["-I", interface, "-c"], timeout: 60)
        guard !Task.isCancelled else {
            speed = .idle
            return
        }
        if let output, let result = try? JSONDecoder().decode(SpeedResult.self, from: Data(output.utf8)) {
            speed = .finished(result)
        } else {
            speed = .failed
        }
    }
}

#if DEBUG
extension LiveDiagnosticsMonitor {
    /// Made-up data for previews.
    static func preview() -> LiveDiagnosticsMonitor {
        let monitor = LiveDiagnosticsMonitor()
        let now = Date()
        monitor.samples = (0..<170).map { index in
            let wave = sin(Double(index) / 14) * 6 + sin(Double(index) / 5) * 2
            return RadioSample(date: now.addingTimeInterval(Double(index - 169)), ssid: "Example", bssid: "02:00:00:aa:bb:01",
                               rssi: Int(-58 + wave), noise: -91 + index % 3, transmitRate: (680 + wave * 25).rounded(),
                               channel: 44, band: .ghz5, widthMHz: 80, mode: "Wi-Fi 6", security: .wpa3)
        }
        monitor.path = PathResults(router: PingStats(sent: 15, received: 15, times: [5.1, 6.4, 5.8, 7.2, 6.1]),
                                   internet: PingStats(sent: 15, received: 15, times: [18.2, 19.9, 17.6, 21.3, 18.8]),
                                   dns: .answered(milliseconds: 13), web: .online(milliseconds: 45))
        let nearby = [(36, -70), (40, -74), (44, -62), (149, -85), (100, -80)].map {
            NearbyAP(bssid: nil, channel: $0.0, band: .ghz5, widthMHz: 80, rssi: $0.1)
        }
        monitor.congestion = CongestionReport.analyze(radio: monitor.samples.last!, nearby: nearby)
        monitor.events = [LoggedEvent(date: now.addingTimeInterval(-60), event: .channelChanged(from: 149, to: 44)),
                          LoggedEvent(date: now.addingTimeInterval(-61), event: .roamed(from: "02:00:00:aa:bb:07", to: "02:00:00:aa:bb:01"))]
        monitor.insights = [HistoryInsight(image: "sparkles", text: "This access point isn't in your history. macOS remembers 2 others for this network.")]
        monitor.speed = .finished(SpeedResult(downloadBitsPerSecond: 412_000_000, uploadBitsPerSecond: 38_000_000,
                                              responsiveness: 600, idleLatency: 19))
        return monitor
    }
}
#endif
