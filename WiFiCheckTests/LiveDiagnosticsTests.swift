import XCTest
@testable import WiFiCheck

final class LiveDiagnosticsTests: XCTestCase {

    private func radio(rssi: Int = -55, noise: Int = -90, channel: Int? = 44, band: WiFiBand = .ghz5, width: Int = 80,
                       ssid: String? = nil, bssid: String? = nil, security: LinkSecurity = .wpa3) -> RadioSample {
        RadioSample(ssid: ssid, bssid: bssid, rssi: rssi, noise: noise, channel: channel, band: band,
                    widthMHz: width, security: security)
    }

    private let fastPing = PingStats(sent: 5, received: 5, times: [5, 6, 5, 6, 5])
    private let noReply = PingStats(sent: 5, received: 0, times: [])
    private var healthy: PathResults {
        PathResults(router: fastPing, internet: PingStats(sent: 5, received: 5, times: [18, 19, 20, 19, 18]),
                    dns: .answered(milliseconds: 12), web: .online(milliseconds: 45))
    }

    // MARK: Tool output

    func testPingParsing() throws {
        let stats = try XCTUnwrap(PingStats.parse("""
        PING 192.0.2.1 (192.0.2.1): 56 data bytes
        64 bytes from 192.0.2.1: icmp_seq=0 ttl=64 time=7.0 ms
        Request timeout for icmp_seq 1
        64 bytes from 192.0.2.1: icmp_seq=2 ttl=64 time=5.0 ms
        64 bytes from 192.0.2.1: icmp_seq=3 ttl=64 time=6.0 ms

        --- 192.0.2.1 ping statistics ---
        4 packets transmitted, 3 packets received, 25.0% packet loss
        """))
        XCTAssertEqual(stats, PingStats(sent: 4, received: 3, times: [7, 5, 6]))
        XCTAssertEqual(stats.lossPercent, 25)
        XCTAssertEqual(stats.median, 6)
        XCTAssertEqual(stats.jitter, 1.5)
        XCTAssertNil(PingStats.parse("ping: sendto: No route to host"))
    }

    func testPingWithNoRepliesHasNoTimings() {
        XCTAssertEqual(noReply.lossPercent, 100)
        XCTAssertNil(noReply.median)
        XCTAssertNil(noReply.jitter)
    }

    func testDNSParsing() {
        XCTAssertEqual(DNSCheck.parse(";; ->>HEADER<<- opcode: QUERY, status: NOERROR, id: 1\n;; Query time: 13 msec"),
                       .answered(milliseconds: 13))
        XCTAssertEqual(DNSCheck.parse(";; ->>HEADER<<- opcode: QUERY, status: SERVFAIL, id: 1\n;; Query time: 13 msec"), .failed)
        XCTAssertEqual(DNSCheck.parse(";; connection timed out; no servers could be reached"), .failed)
    }

    func testWebParsing() {
        let success = "<HTML><HEAD><TITLE>Success</TITLE></HEAD><BODY>Success</BODY></HTML>\n"
        XCTAssertEqual(WebCheck.parse(success + "\n200 0.045"), .online(milliseconds: 45))
        XCTAssertEqual(WebCheck.parse("\n302 0.020"), .captivePortal)
        XCTAssertEqual(WebCheck.parse("<html>Welcome to Hotel Wi-Fi</html>\n200 0.020"), .captivePortal)
        XCTAssertEqual(WebCheck.parse("\n503 0.020"), .failed)
        XCTAssertEqual(WebCheck.parse("\n000 5.001"), .failed)
        XCTAssertEqual(WebCheck.parse(""), .failed)
    }

    func testSpeedDecoding() throws {
        let json = #"{"dl_throughput": 41594972, "ul_throughput": 171338128, "responsiveness": 100.0, "base_rtt": 19.5, "other": {}}"#
        let result = try JSONDecoder().decode(SpeedResult.self, from: Data(json.utf8))
        XCTAssertEqual(result.downloadBitsPerSecond, 41_594_972)
        XCTAssertEqual(result.loadedLatency, 600)
        XCTAssertEqual(result.lagSummary?.hasPrefix("Heavy lag"), true)
    }

    // MARK: Verdict

    func testHealthyVerdict() {
        let verdict = Verdict.evaluate(radio: radio(), path: healthy)
        XCTAssertEqual(verdict.level, .good)
        XCTAssertEqual(verdict.title, "Everything looks good")
        XCTAssertEqual(Set(verdict.steps.values), [.good])
    }

    func testVerdictBeforeAnyPathCheck() {
        XCTAssertEqual(Verdict.evaluate(radio: nil, path: nil).level, .unknown)
        XCTAssertEqual(Verdict.evaluate(radio: radio(), path: nil).level, .unknown)
    }

    func testWiFiOffAndDisconnected() {
        var off = radio()
        off.powerOn = false
        XCTAssertEqual(Verdict.evaluate(radio: off, path: healthy).title, "Wi-Fi is off")
        XCTAssertEqual(Verdict.evaluate(radio: radio(rssi: 0, channel: nil), path: nil).title, "Not connected to Wi-Fi")
    }

    func testCaptivePortalWins() {
        var path = healthy
        path.web = .captivePortal
        XCTAssertEqual(Verdict.evaluate(radio: radio(rssi: -80), path: path).title, "This network wants you to sign in")
    }

    func testFailuresNameTheBrokenLink() {
        let dead = PathResults(router: noReply, internet: noReply, dns: .failed, web: .failed)
        XCTAssertEqual(Verdict.evaluate(radio: radio(), path: dead).title, "Can't reach your router")
        XCTAssertEqual(Verdict.evaluate(radio: radio(rssi: -82), path: dead).title, "Your Wi-Fi signal is too weak")

        let providerDown = PathResults(router: fastPing, internet: noReply, dns: .failed, web: .failed)
        XCTAssertEqual(Verdict.evaluate(radio: radio(), path: providerDown).title, "The problem is past your router")

        let dnsDown = PathResults(router: fastPing, internet: fastPing, dns: .failed, web: .failed)
        XCTAssertEqual(Verdict.evaluate(radio: radio(), path: dnsDown).title, "DNS isn't answering")

        let blocked = PathResults(router: fastPing, internet: fastPing, dns: .answered(milliseconds: 10), web: .failed)
        XCTAssertEqual(Verdict.evaluate(radio: radio(), path: blocked).title, "Web traffic is blocked")
    }

    func testRouterThatIgnoresPingsIsNotAProblem() {
        var path = healthy
        path.router = noReply
        let verdict = Verdict.evaluate(radio: radio(), path: path)
        XCTAssertEqual(verdict.level, .good)
        XCTAssertEqual(verdict.title, "You're online")
        XCTAssertNil(verdict.steps[.router])
    }

    func testUncheckedRouterIsNotReportedAsWorking() {
        var path = healthy
        path.router = nil
        let verdict = Verdict.evaluate(radio: radio(), path: path)
        XCTAssertEqual(verdict.title, "You're online")
        XCTAssertNil(verdict.steps[.router])
        XCTAssertEqual(Verdict.evaluate(radio: radio(), path: PathResults()).level, .unknown)
    }

    func testCancelingStopsARunningTool() async {
        let start = Date()
        let task = Task { await PathProbe.tool("/bin/sleep", ["20"], timeout: 30) }
        try? await Task.sleep(for: .milliseconds(300))
        task.cancel()
        _ = await task.value
        XCTAssertLessThan(Date().timeIntervalSince(start), 5)
    }

    func testSlowWiFiVersusSlowInternet() {
        var slowWiFi = healthy
        slowWiFi.router = PingStats(sent: 5, received: 5, times: [90, 110, 95, 120, 100])
        XCTAssertEqual(Verdict.evaluate(radio: radio(), path: slowWiFi).title, "Wi-Fi is the slow part")

        var slowInternet = healthy
        slowInternet.internet = PingStats(sent: 5, received: 5, times: [300, 320, 310, 305, 315])
        XCTAssertEqual(Verdict.evaluate(radio: radio(), path: slowInternet).title, "Your internet connection is struggling")
    }

    func testRadioAndSecurityWarnings() {
        XCTAssertEqual(Verdict.evaluate(radio: radio(rssi: -80), path: healthy).title, "Your Wi-Fi signal is weak")
        XCTAssertEqual(Verdict.evaluate(radio: radio(rssi: -70, noise: -78), path: healthy).title, "There's a lot of interference")
        XCTAssertEqual(Verdict.evaluate(radio: radio(security: .open), path: healthy).title, "Connected, but not secure")
    }

    func testInternetChecksOff() {
        XCTAssertEqual(Verdict.evaluate(radio: radio(), path: PathResults(router: fastPing)).title, "Your Wi-Fi link looks good")
        XCTAssertEqual(Verdict.evaluate(radio: radio(), path: PathResults(router: noReply)).level, .unknown)
    }

    // MARK: Events

    func testRoamAndChannelChange() {
        let old = radio(channel: 36, ssid: "Home", bssid: "02:00:00:00:00:01")
        let new = radio(channel: 149, ssid: "Home", bssid: "02:00:00:00:00:02")
        XCTAssertEqual(LinkEvent.changes(from: old, to: new),
                       [.roamed(from: "02:00:00:00:00:01", to: "02:00:00:00:00:02"), .channelChanged(from: 36, to: 149)])
    }

    func testGrantingLocationIsNotARoam() {
        XCTAssertEqual(LinkEvent.changes(from: radio(), to: radio(ssid: "Home", bssid: "02:00:00:00:00:01")), [])
    }

    func testConnectionAndPowerEvents() {
        let down = radio(rssi: 0, channel: nil)
        var off = down
        off.powerOn = false
        XCTAssertEqual(LinkEvent.changes(from: radio(), to: down), [.disconnected])
        XCTAssertEqual(LinkEvent.changes(from: down, to: radio()), [.connected])
        XCTAssertEqual(LinkEvent.changes(from: radio(), to: off), [.poweredOff])
        XCTAssertEqual(LinkEvent.changes(from: radio(ssid: "A"), to: radio(channel: 36, ssid: "B")), [.networkChanged(from: "A", to: "B")])
    }

    func testBSSIDNormalization() {
        XCTAssertEqual(BSSID.normalize("2:0:AB:1:10:F"), "02:00:ab:01:10:0f")
        XCTAssertTrue(BSSID.likelySameRadio("02:00:ab:01:10:0f", "06:0:AB:1:10:e"))
        XCTAssertFalse(BSSID.likelySameRadio("02:00:ab:01:10:0f", "02:00:ab:01:11:0f"))
    }

    // MARK: Channels

    func testChannelSpans() {
        XCTAssertEqual(ChannelUsage.span(channel: 161, band: .ghz5, widthMHz: 80), 149...161)
        XCTAssertEqual(ChannelUsage.span(channel: 44, band: .ghz5, widthMHz: 40), 44...48)
        XCTAssertEqual(ChannelUsage.span(channel: 64, band: .ghz5, widthMHz: 160), 36...64)
        XCTAssertEqual(ChannelUsage.span(channel: 37, band: .ghz6, widthMHz: 80), 33...45)
        XCTAssertFalse(ChannelUsage.span(channel: 1, band: .ghz2, widthMHz: 20)
            .overlaps(ChannelUsage.span(channel: 6, band: .ghz2, widthMHz: 20)))
        XCTAssertTrue(ChannelUsage.span(channel: 3, band: .ghz2, widthMHz: 20)
            .overlaps(ChannelUsage.span(channel: 6, band: .ghz2, widthMHz: 20)))
    }

    func testSuggestsQuieterChannelAndSkipsUnsupported() throws {
        let nearby = [
            NearbyAP(bssid: nil, channel: 36, band: .ghz5, widthMHz: 80, rssi: -50),
            NearbyAP(bssid: nil, channel: 149, band: .ghz5, widthMHz: 80, rssi: -85),
            NearbyAP(bssid: nil, channel: 1, band: .ghz2, widthMHz: 20, rssi: -40)
        ]
        let supported = Set([36, 40, 44, 48, 149, 153, 157, 161])
        let report = try XCTUnwrap(CongestionReport.analyze(radio: radio(rssi: -70), nearby: nearby, supported: supported))
        XCTAssertEqual(report.current.networkCount, 1)
        XCTAssertEqual(report.current.load, 45)
        XCTAssertEqual(report.alternatives.map(\.channel), [149])
        XCTAssertEqual(report.suggestion?.channel, 149)
    }

    func testCongestionLevelCutoffs() {
        let expected: [(Int, CongestionLevel)] = [(0, .clear), (1, .light), (29, .light), (30, .busy), (59, .busy), (60, .crowded), (200, .crowded)]
        for (load, level) in expected {
            XCTAssertEqual(CongestionLevel(load: load), level, "load \(load)")
        }
    }

    func testBarUsesFixedScale() {
        func fraction(_ load: Int) -> Double {
            ChannelUsage(band: .ghz5, channel: 36, widthMHz: 80, networkCount: 1, load: load).barFraction
        }
        XCTAssertEqual(fraction(0), 0)
        XCTAssertEqual(fraction(45), 0.5)
        XCTAssertEqual(fraction(90), 1)
        XCTAssertEqual(fraction(200), 1)
    }

    func testOwnAccessPointIsNotANeighbor() throws {
        let own = "02:00:ab:01:10:0f"
        let nearby = [
            NearbyAP(bssid: own, channel: 44, band: .ghz5, widthMHz: 80, rssi: -55),
            NearbyAP(bssid: "06:00:ab:01:10:0f", channel: 44, band: .ghz5, widthMHz: 80, rssi: -56)
        ]
        let known = try XCTUnwrap(CongestionReport.analyze(radio: radio(bssid: own), nearby: nearby))
        XCTAssertEqual(known.current.networkCount, 0)
        XCTAssertNil(known.suggestion)

        // Without Location access, only the closest match can be recognized.
        let hidden = nearby.map { NearbyAP(bssid: nil, channel: $0.channel, band: $0.band, widthMHz: $0.widthMHz, rssi: $0.rssi) }
        let unknown = try XCTUnwrap(CongestionReport.analyze(radio: radio(), nearby: hidden))
        XCTAssertEqual(unknown.current.networkCount, 1)
    }

    // MARK: History

    func testHistoryInsights() {
        var network = WiFiData()
        network.BSSList = [WiFiData.BSSData(BSSID: "2:0:0:0:0:1", Channel: 36, LastAssociatedAt: Date(timeIntervalSinceNow: -86_400 * 3))]

        let known = HistoryInsight.insights(radio: radio(channel: 149, bssid: "02:00:00:00:00:01"), network: network)
        XCTAssertEqual(known.count, 2)
        XCTAssertEqual(known.last?.text, "This access point was on channel 36. Now it's on 149.")

        let new = HistoryInsight.insights(radio: radio(bssid: "02:00:00:00:00:99"), network: network)
        XCTAssertEqual(new.map(\.text), ["This access point isn't in your history. macOS remembers 1 other for this network."])

        XCTAssertTrue(HistoryInsight.insights(radio: radio(), network: network).isEmpty)
    }
}
