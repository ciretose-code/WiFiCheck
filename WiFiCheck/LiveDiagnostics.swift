//
//  LiveDiagnostics.swift
//  WiFiCheck
//
//  Pure logic behind Live Diagnostics: models, tool-output parsing, channel math,
//  and the "Where's the problem?" verdict. No I/O here, so all of it is unit tested.
//

import Foundation

// MARK: - Radio

enum WiFiBand: String {
    case ghz2 = "2.4 GHz"
    case ghz5 = "5 GHz"
    case ghz6 = "6 GHz"
}

enum LinkSecurity: Equatable {
    case open, enhancedOpen, wep, wpa, wpa2, wpa3, unknown

    var title: String {
        switch self {
        case .open: return "Open"
        case .enhancedOpen: return "Enhanced Open"
        case .wep: return "WEP"
        case .wpa: return "WPA"
        case .wpa2: return "WPA2"
        case .wpa3: return "WPA3"
        case .unknown: return "Unknown"
        }
    }

    /// Plain-English concern, or nil when the security is fine.
    var concern: String? {
        switch self {
        case .open: return "This network has no encryption. Others nearby can see any traffic that isn't already encrypted."
        case .wep: return "WEP is broken and can be cracked in minutes. Switch the router to WPA2 or WPA3."
        case .wpa: return "The original WPA is outdated. Switch the router to WPA2 or WPA3."
        case .enhancedOpen, .wpa2, .wpa3, .unknown: return nil
        }
    }
}

/// One reading of the Wi-Fi radio.
struct RadioSample: Equatable {
    var date = Date()
    var powerOn = true
    /// nil without Location access, even when connected.
    var ssid: String? = nil
    /// nil without Location access, even when connected.
    var bssid: String? = nil
    var rssi = 0
    var noise = 0
    var transmitRate = 0.0
    var channel: Int? = nil
    var band: WiFiBand? = nil
    var widthMHz = 20
    var mode = "Unknown"
    var security = LinkSecurity.unknown

    /// Doesn't rely on the SSID, which macOS hides without Location access.
    var isConnected: Bool { powerOn && channel != nil && rssi != 0 }
    var snr: Int { rssi - noise }
}

enum SignalQuality: String {
    case excellent = "Excellent", good = "Good", fair = "Fair", weak = "Weak"

    init(rssi: Int) {
        switch rssi {
        case (-55)...: self = .excellent
        case (-67)...: self = .good
        case (-75)...: self = .fair
        default: self = .weak
        }
    }
}

// MARK: - Tool output

struct PingStats: Equatable {
    var sent: Int
    var received: Int
    var times: [Double]

    var lossPercent: Double { sent == 0 ? 0 : Double(sent - received) / Double(sent) * 100 }

    /// Median, so one power-save spike doesn't condemn the link.
    var median: Double? {
        guard !times.isEmpty else { return nil }
        let sorted = times.sorted()
        let mid = sorted.count / 2
        return sorted.count.isMultiple(of: 2) ? (sorted[mid - 1] + sorted[mid]) / 2 : sorted[mid]
    }

    /// Mean difference between consecutive replies.
    var jitter: Double? {
        guard times.count > 1 else { return nil }
        return zip(times, times.dropFirst()).map { abs($1 - $0) }.reduce(0, +) / Double(times.count - 1)
    }

    /// Parses `/sbin/ping` output. nil when there's no summary line.
    static func parse(_ output: String) -> PingStats? {
        guard let summary = output.firstMatch(of: /(\d+) packets transmitted, (\d+) packets received/),
              let sent = Int(summary.1), let received = Int(summary.2) else { return nil }
        let times = output.matches(of: /time=([0-9.]+) ms/).compactMap { Double($0.1) }
        return PingStats(sent: sent, received: received, times: times)
    }

    /// Combines recent bursts so loss isn't judged on five packets.
    static func combined(_ bursts: [PingStats]) -> PingStats? {
        guard !bursts.isEmpty else { return nil }
        return PingStats(
            sent: bursts.map(\.sent).reduce(0, +),
            received: bursts.map(\.received).reduce(0, +),
            times: bursts.flatMap(\.times)
        )
    }
}

enum DNSCheck: Equatable {
    case answered(milliseconds: Double)
    case failed

    /// Parses `/usr/bin/dig` output.
    static func parse(_ output: String) -> DNSCheck {
        guard output.contains("status: NOERROR"),
              let match = output.firstMatch(of: /Query time: (\d+) msec/),
              let ms = Double(match.1) else { return .failed }
        return .answered(milliseconds: ms)
    }
}

enum WebCheck: Equatable {
    case online(milliseconds: Double)
    case captivePortal
    case failed

    /// Parses Apple's hotspot-detect page followed by curl's `\n%{http_code} %{time_total}`.
    static func parse(_ output: String) -> WebCheck {
        let lines = output.split(separator: "\n", omittingEmptySubsequences: true)
        guard let fields = lines.last?.split(separator: " "), fields.count == 2,
              let code = Int(fields[0]), let seconds = Double(fields[1]), code > 0 else { return .failed }
        let body = lines.dropLast().joined(separator: "\n")
        if code == 200, body.contains("<BODY>Success</BODY>") {
            return .online(milliseconds: seconds * 1000)
        }
        // A portal answers in place of Apple with a redirect, its own page, or 511.
        // Other 4xx/5xx replies are errors, not sign-in pages.
        return (200..<400).contains(code) || code == 511 ? .captivePortal : .failed
    }
}

/// Result of `/usr/bin/networkQuality -c`.
struct SpeedResult: Decodable, Equatable {
    let downloadBitsPerSecond: Double
    let uploadBitsPerSecond: Double
    let responsiveness: Double?
    let idleLatency: Double?

    enum CodingKeys: String, CodingKey {
        case downloadBitsPerSecond = "dl_throughput"
        case uploadBitsPerSecond = "ul_throughput"
        case responsiveness
        case idleLatency = "base_rtt"
    }

    /// Responsiveness is round trips per minute, so this is the latency while the link is busy.
    var loadedLatency: Double? {
        guard let responsiveness, responsiveness > 0 else { return nil }
        return 60_000 / responsiveness
    }

    var lagSummary: String? {
        guard let loadedLatency else { return nil }
        switch loadedLatency - (idleLatency ?? 0) {
        case ..<100: return "Stays responsive when busy"
        case ..<300: return "Some lag when busy"
        default: return "Heavy lag when busy. Calls and games may stutter during big transfers."
        }
    }
}

// MARK: - Verdict

struct PathResults: Equatable {
    /// nil when the network has no IPv4 router or the check hasn't run.
    var router: PingStats? = nil
    /// The remaining checks are nil when internet checks are off.
    var internet: PingStats? = nil
    var dns: DNSCheck? = nil
    var web: WebCheck? = nil
}

enum CheckLevel {
    case good, warning, bad, unknown
}

enum PathStep: String, CaseIterable {
    case wifi = "Wi-Fi", router = "Router", dns = "DNS", internet = "Internet"
}

struct Verdict: Equatable {
    var level: CheckLevel
    var title: String
    var detail: String
    var steps: [PathStep: CheckLevel]

    private static let weakSignal = -75
    private static let lowSNR = 15
    private static let slowRouter = 60.0
    private static let highLoss = 10.0
    private static let slowDNS = 200.0
    private static let slowInternet = 150.0

    static func evaluate(radio: RadioSample?, path: PathResults?) -> Verdict {
        func make(_ level: CheckLevel, _ title: String, _ detail: String, _ steps: [PathStep: CheckLevel]) -> Verdict {
            Verdict(level: level, title: title, detail: detail, steps: steps)
        }

        guard let radio else {
            return make(.unknown, "Checking…", "Reading the Wi-Fi radio.", [:])
        }
        guard radio.powerOn else {
            return make(.bad, "Wi-Fi is off", "Turn on Wi-Fi to run diagnostics.", [.wifi: .bad])
        }
        guard radio.isConnected else {
            return make(.bad, "Not connected to Wi-Fi", "Join a network to run diagnostics.", [.wifi: .bad])
        }

        let weak = radio.rssi < weakSignal
        let noisy = !weak && radio.noise != 0 && radio.snr < lowSNR
        var steps: [PathStep: CheckLevel] = [.wifi: weak || noisy ? .warning : .good]

        guard let path else {
            return make(.unknown, "Checking…", "Testing the path to the internet.", steps)
        }

        let online: Bool
        if case .online = path.web { online = true } else { online = false }

        // Some routers never answer pings, so silence only counts when nothing else gets through.
        let routerSilent = path.router.map { $0.received == 0 } ?? false
        let routerReplies = (path.router?.received ?? 0) > 0
        let routerSlow = routerReplies && (path.router?.median ?? 0) > slowRouter
        let routerLossy = routerReplies && (path.router?.lossPercent ?? 0) >= highLoss
        if routerReplies { steps[.router] = routerSlow || routerLossy ? .warning : .good }

        switch path.dns {
        case .answered(let ms): steps[.dns] = ms > slowDNS ? .warning : .good
        case .failed: steps[.dns] = online ? .warning : .bad
        case nil: break
        }
        switch path.web {
        case .online: steps[.internet] = .good
        case .captivePortal: steps[.internet] = .warning
        case .failed: steps[.internet] = .bad
        case nil: break
        }

        if path.web == .captivePortal {
            return make(.warning, "This network wants you to sign in",
                        "A sign-in page is answering instead of the internet. Open a browser to finish connecting.", steps)
        }

        let internetReplies = (path.internet?.received ?? 0) > 0
        if path.web == .failed {
            if !routerReplies && !internetReplies && path.dns != nil && path.dns == .failed {
                if routerSilent { steps[.router] = .bad }
                return make(.bad, weak ? "Your Wi-Fi signal is too weak" : "Can't reach your router",
                            weak ? "Nothing is getting through at \(radio.rssi) dBm. Move closer to the router or access point."
                                 : "You're connected to Wi-Fi, but nothing is answering. Try reconnecting, then restart the router.", steps)
            }
            if internetReplies && path.dns == .failed {
                return make(.bad, "DNS isn't answering",
                            "The internet is reachable, but names like apple.com can't be looked up. Try a different DNS server.", steps)
            }
            if internetReplies {
                return make(.bad, "Web traffic is blocked",
                            "The internet answers pings, but web requests fail. Look for a firewall, filter, or VPN.", steps)
            }
            return make(.bad, "The problem is past your router",
                        "Your Wi-Fi is working, but the internet isn't answering. Check the modem or your provider.", steps)
        }

        if path.web == nil && routerSilent {
            return make(.unknown, "Your router isn't answering pings",
                        "Some routers ignore them. Turn on internet checks for a clear answer.", steps)
        }

        if weak {
            return make(.warning, "Your Wi-Fi signal is weak",
                        "\(radio.rssi) dBm is low enough to cause slowdowns. Move closer to the router or access point.", steps)
        }
        if noisy {
            return make(.warning, "There's a lot of interference",
                        "The signal is only \(radio.snr) dB above the noise. Try another channel or band.", steps)
        }
        if routerSlow || routerLossy {
            return make(.warning, "Wi-Fi is the slow part",
                        "The delay starts between your Mac and the router, before the internet is involved. Check for a busy channel.", steps)
        }

        if internetReplies, let internet = path.internet, let median = internet.median {
            let beyondRouter = median - (path.router?.median ?? 0)
            if internet.lossPercent >= highLoss || beyondRouter > slowInternet {
                steps[.internet] = .warning
                return make(.warning, "Your internet connection is struggling",
                            "Your Wi-Fi is fine. The delay or packet loss is past the router, with your provider or beyond.", steps)
            }
        }
        if path.dns == .failed {
            return make(.warning, "This network's DNS isn't answering directly",
                        "You're online, but the network's own DNS server didn't reply. That's normal with a VPN or encrypted DNS.", steps)
        }
        if case .answered(let ms) = path.dns, ms > slowDNS {
            return make(.warning, "DNS is slow",
                        "Looking up a name took \(Int(ms)) ms, so new sites will be slow to start loading.", steps)
        }
        if let concern = radio.security.concern {
            return make(.warning, "Connected, but not secure", concern, steps)
        }
        if path.web == nil && path.router == nil {
            return make(.unknown, "Your router couldn't be checked",
                        "This network has no IPv4 router to test. Turn on internet checks for a clear answer.", steps)
        }
        if path.web == nil {
            return make(.good, "Your Wi-Fi link looks good", "Internet checks are off, so this only covers your Mac and router.", steps)
        }
        if !routerReplies {
            return make(.good, "You're online", routerSilent
                ? "Wi-Fi and the internet are responding normally. Your router doesn't answer pings, which is common."
                : "Wi-Fi and the internet are responding normally. The router couldn't be checked on this network.", steps)
        }
        return make(.good, "Everything looks good", "Wi-Fi, router, DNS, and internet are all responding normally.", steps)
    }
}

// MARK: - Connection events

enum LinkEvent: Equatable {
    case poweredOff, poweredOn
    case disconnected, connected
    case networkChanged(from: String, to: String)
    case roamed(from: String, to: String)
    case channelChanged(from: Int, to: Int)

    var title: String {
        switch self {
        case .poweredOff: return "Wi-Fi turned off"
        case .poweredOn: return "Wi-Fi turned on"
        case .disconnected: return "Disconnected"
        case .connected: return "Connected"
        case .networkChanged(let from, let to): return "Switched from \(from) to \(to)"
        case .roamed(let from, let to): return "Roamed from \(from) to \(to)"
        case .channelChanged(let from, let to): return "Moved from channel \(from) to \(to)"
        }
    }

    var image: String {
        switch self {
        case .poweredOff, .disconnected: return "wifi.slash"
        case .poweredOn, .connected: return "wifi"
        case .networkChanged: return "arrow.left.arrow.right"
        case .roamed: return "figure.walk"
        case .channelChanged: return "dot.radiowaves.left.and.right"
        }
    }

    /// Compares two samples. SSID and BSSID count only when both are known, so granting
    /// Location access partway through doesn't look like a roam.
    static func changes(from old: RadioSample, to new: RadioSample) -> [LinkEvent] {
        if old.powerOn != new.powerOn { return [new.powerOn ? .poweredOn : .poweredOff] }
        if old.isConnected != new.isConnected { return [new.isConnected ? .connected : .disconnected] }
        guard new.isConnected else { return [] }

        if let from = old.ssid, let to = new.ssid, from != to {
            return [.networkChanged(from: from, to: to)]
        }
        var events: [LinkEvent] = []
        if let from = old.bssid, let to = new.bssid, BSSID.normalize(from) != BSSID.normalize(to) {
            events.append(.roamed(from: from, to: to))
        }
        if let from = old.channel, let to = new.channel, from != to {
            events.append(.channelChanged(from: from, to: to))
        }
        return events
    }
}

enum BSSID {
    /// Lowercases and zero-pads each octet; macOS sometimes drops leading zeros.
    static func normalize(_ value: String) -> String {
        value.lowercased().split(separator: ":").map { $0.count == 1 ? "0\($0)" : String($0) }.joined(separator: ":")
    }

    /// Routers broadcast several names from one radio, varying only the first or last octet.
    static func likelySameRadio(_ a: String, _ b: String) -> Bool {
        let a = normalize(a).split(separator: ":"), b = normalize(b).split(separator: ":")
        guard a.count == 6, b.count == 6 else { return false }
        return a[1...4] == b[1...4]
    }
}

// MARK: - Channel congestion

struct NearbyAP: Equatable {
    var bssid: String?
    var channel: Int
    var band: WiFiBand
    var widthMHz: Int
    var rssi: Int
}

/// How much nearby networks could interfere with a channel.
enum CongestionLevel: String {
    case clear = "Clear", light = "Light", busy = "Busy", crowded = "Crowded"

    static let busyLoad = 30
    static let crowdedLoad = 60

    init(load: Int) {
        switch load {
        case ..<1: self = .clear
        case ..<Self.busyLoad: self = .light
        case ..<Self.crowdedLoad: self = .busy
        default: self = .crowded
        }
    }
}

struct ChannelUsage: Equatable, Identifiable {
    /// Load that fills the bar. Fixed, so bars compare across channels and scans.
    static let fullBarLoad = 90

    var band: WiFiBand
    var channel: Int
    var widthMHz: Int
    var networkCount = 0
    /// Sum of neighbor strength above -95 dBm: several faint neighbors can equal one loud one.
    var load = 0

    var id: String { "\(band.rawValue)-\(channel)-\(widthMHz)" }

    var level: CongestionLevel { CongestionLevel(load: load) }

    /// How much of the bar to fill, from 0 to 1.
    var barFraction: Double { min(Double(max(load, 0)) / Double(Self.fullBarLoad), 1) }

    /// Routers must give way to radar on these channels, so they can switch without warning.
    var isDFS: Bool { band == .ghz5 && (52...144).contains(channel) }

    /// Channel numbers this block covers.
    var span: ClosedRange<Int> { Self.span(channel: channel, band: band, widthMHz: widthMHz) }

    static func span(channel: Int, band: WiFiBand, widthMHz: Int) -> ClosedRange<Int> {
        let base: Int
        switch band {
        case .ghz2:
            // Channels are 5 MHz apart. At 40 MHz CoreWLAN doesn't say which side is bonded, so cover both.
            let reach = widthMHz > 20 ? 4 : 2
            return (channel - reach)...(channel + reach)
        case .ghz5:
            base = channel < 100 ? 36 : (channel < 149 ? 100 : 149)
        case .ghz6:
            base = 1
        }
        let step = max(widthMHz / 20, 1) * 4
        let start = base + max(channel - base, 0) / step * step
        return start...(start + step - 4)
    }
}

struct CongestionReport: Equatable {
    var current: ChannelUsage
    /// Other channels on the same band, quietest first.
    var alternatives: [ChannelUsage]
    /// Set only when switching would clearly help.
    var suggestion: ChannelUsage?

    /// - Parameter supported: Channels this Mac may use in this region, or nil if unknown.
    static func analyze(radio: RadioSample, nearby: [NearbyAP], supported: Set<Int>? = nil) -> CongestionReport? {
        guard radio.isConnected, let channel = radio.channel, let band = radio.band else { return nil }
        let neighbors = removingOwn(radio: radio, from: nearby.filter { $0.band == band })

        func usage(_ channel: Int, _ width: Int) -> ChannelUsage {
            var result = ChannelUsage(band: band, channel: channel, widthMHz: width)
            for ap in neighbors where ChannelUsage.span(channel: ap.channel, band: band, widthMHz: ap.widthMHz).overlaps(result.span) {
                result.networkCount += 1
                result.load += max(0, ap.rssi + 95)
            }
            return result
        }

        let current = usage(channel, radio.widthMHz)
        let width = band == .ghz2 ? 20 : radio.widthMHz
        let alternatives = candidates(band: band, widthMHz: width, supported: supported)
            .map { usage($0, width) }
            .filter { !$0.span.overlaps(current.span) }
            .sorted { ($0.load, $0.isDFS ? 1 : 0, $0.channel) < ($1.load, $1.isDFS ? 1 : 0, $1.channel) }

        var suggestion: ChannelUsage?
        if current.load >= CongestionLevel.busyLoad, let best = alternatives.first, Double(best.load) < Double(current.load) * 0.6 {
            suggestion = best
        }
        return CongestionReport(current: current, alternatives: alternatives, suggestion: suggestion)
    }

    /// First channel of each block that fits entirely inside the supported channels.
    private static func candidates(band: WiFiBand, widthMHz: Int, supported: Set<Int>?) -> [Int] {
        let all: [Int]
        switch band {
        case .ghz2: all = [1, 6, 11]
        case .ghz5: all = Array(stride(from: 36, through: 64, by: 4)) + Array(stride(from: 100, through: 144, by: 4))
                        + Array(stride(from: 149, through: 177, by: 4))
        case .ghz6: all = Array(stride(from: 1, through: 233, by: 4))
        }
        let usable = all.filter { supported?.contains($0) ?? true }
        guard band != .ghz2 else { return usable }
        let available = Set(usable)
        return usable.filter { channel in
            let span = ChannelUsage.span(channel: channel, band: band, widthMHz: widthMHz)
            return span.lowerBound == channel && stride(from: span.lowerBound, through: span.upperBound, by: 4).allSatisfy(available.contains)
        }
    }

    private static func removingOwn(radio: RadioSample, from nearby: [NearbyAP]) -> [NearbyAP] {
        if let own = radio.bssid {
            return nearby.filter { ap in
                guard let bssid = ap.bssid, ap.channel == radio.channel else { return true }
                return !BSSID.likelySameRadio(bssid, own)
            }
        }
        // Without Location access there are no BSSIDs, so drop the closest match on our channel.
        let match = nearby.indices
            .filter { nearby[$0].channel == radio.channel && abs(nearby[$0].rssi - radio.rssi) <= 10 }
            .min { abs(nearby[$0].rssi - radio.rssi) < abs(nearby[$1].rssi - radio.rssi) }
        guard let match else { return nearby }
        var result = nearby
        result.remove(at: match)
        return result
    }
}

// MARK: - History

struct HistoryInsight: Equatable, Identifiable {
    var image: String
    var text: String
    var id: String { text }

    /// Compares the live connection with what macOS recorded about this network.
    static func insights(radio: RadioSample, network: WiFiData) -> [HistoryInsight] {
        guard radio.isConnected else { return [] }
        var result: [HistoryInsight] = []

        if let bssid = radio.bssid, !network.BSSList.isEmpty {
            if let known = network.BSSList.first(where: { BSSID.normalize($0.BSSID) == BSSID.normalize(bssid) }) {
                if let last = known.LastAssociatedAt, let when = Utils.relativeDateToString(last) {
                    result.append(.init(image: "checkmark.circle", text: "You've used this access point before. Last recorded: \(when)."))
                }
                if let channel = radio.channel, known.Channel > 0, known.Channel != channel {
                    result.append(.init(image: "dot.radiowaves.left.and.right",
                                        text: "This access point was on channel \(known.Channel). Now it's on \(channel)."))
                }
            } else {
                let count = network.BSSList.count
                result.append(.init(image: "sparkles",
                                    text: "This access point isn't in your history. macOS remembers \(count) other\(count == 1 ? "" : "s") for this network."))
            }
        }
        if let last = network.LastDisconnectTimestamp, let when = Utils.relativeDateToString(last) {
            result.append(.init(image: "wifi.slash", text: "Last disconnect: \(when) (\(network.disconnectReasonText()))."))
        }
        return result
    }
}
