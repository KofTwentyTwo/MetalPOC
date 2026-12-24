import Metal
import AppKit
import CoreText
import simd
import Darwin
import Foundation
import os

/// Network topology visualisation: a hub (this Mac) + satellite nodes that
/// represent REAL active TCP connections sampled from `netstat -an -p tcp`.
/// Nodes appear as connections go ESTABLISHED, fade as they idle (no longer
/// in the netstat output), then get removed past a longer threshold. Random
/// transmit events flash the edge between two random current nodes.
///
/// Rendered via the shared text + CG overlay pipeline (no custom shader).
final class NetworkTopologyWidget: FramedHUDWidget {
    var origin: SIMD2<Float> = Theme.Layout.networkTopology.origin
    var size:   SIMD2<Float> = Theme.Layout.networkTopology.size
    var revealDelay: Float = Theme.Reveal.networkTopology
    private var revealStart: Float = -1

    private struct Uniforms {
        var resolution: SIMD2<Float>
        var origin: SIMD2<Float>
        var size: SIMD2<Float>
        var tint: SIMD4<Float>
        var frameAlpha: Float
        var textAlpha: Float
        var time: Float
        var flashAge: Float = 999
    }

    // MARK: - Lifecycle tuning

    private let idleFadeStart: Float = 6.0      // alpha begins dropping after this
    private let staleAfter: Float    = 12.0     // node removed past this
    private let minActive: Int       = 3        // sparse OK — real connections come and go
    private let maxActive: Int       = 9
    private let spawnMinInterval: Float = 1.0
    private let spawnMaxInterval: Float = 3.5
    private let txChancePerSec: Float = 1.6
    private let txFlashDuration: Float = 0.6

    private struct ActiveNode {
        /// Canonical address (IPv4 string). Display label looked up via `connections`.
        let address: String
        let isHub: Bool
        var slot: Int
        var lastActivityAt: Float
    }

    private var active: [ActiveNode] = []
    private var nextSpawnAt: Float = 0
    private var recentTransmits: [(key: String, start: Float)] = []

    private let connections = ConnectionMonitor()
    private var connectionsStarted = false

    /// Hub label = local hostname (via `gethostname`).
    private let hubAddress: String = {
        var hn = [CChar](repeating: 0, count: 256)
        gethostname(&hn, hn.count)
        let h = String(cString: hn)
        return h.isEmpty ? "this Mac" : h
    }()

    deinit { connections.stop() }

    private static let ringSlotCount = 8
    private static func slotPosition(slot: Int) -> CGPoint {
        if slot == 0 { return CGPoint(x: 0.50, y: 0.55) }
        let s = slot - 1
        let n = ringSlotCount
        let theta = -CGFloat.pi / 2 + (CGFloat(s) / CGFloat(n)) * 2 * .pi
        let rx: CGFloat = 0.36
        let ry: CGFloat = 0.30
        return CGPoint(x: 0.50 + rx * cos(theta), y: 0.55 + ry * sin(theta))
    }

    private var lastChangeTime: Float = -999
    private var textTexture: MTLTexture?

    init() {
        // Seed with hub only. Satellites populate once netstat returns its first poll.
        active.append(ActiveNode(address: hubAddress, isHub: true, slot: 0, lastActivityAt: 0))
        nextSpawnAt = Float.random(in: spawnMinInterval...spawnMaxInterval)
    }

    func update(context: FrameContext) {
        if revealStart < 0 { revealStart = context.time + revealDelay }
        if context.time < revealStart { return }

        if !connectionsStarted {
            connectionsStarted = true
            connections.start()
        }

        let now = context.time
        let dt  = context.deltaTime

        // Snapshot the current set of real remote endpoints.
        let currentRemotes = connections.endpoints

        // Refresh activity for nodes still present in netstat — they don't age out
        // while the OS still shows their connection as ESTABLISHED.
        for i in active.indices where !active[i].isHub {
            if currentRemotes.contains(active[i].address) {
                active[i].lastActivityAt = now
            }
        }

        // Expire stale non-hub nodes (disappeared from netstat + past staleAfter).
        active.removeAll { node in
            if node.isHub { return false }
            return (now - node.lastActivityAt) > staleAfter
        }

        // Spawn new nodes from the real connection list.
        if now >= nextSpawnAt && active.count < maxActive {
            spawnFromRealConnections(now: now, available: currentRemotes)
            nextSpawnAt = now + Float.random(in: spawnMinInterval...spawnMaxInterval)
        }
        if active.count < minActive {
            spawnFromRealConnections(now: now, available: currentRemotes)
        }

        // Transmit events — random pairs of currently-active nodes flash.
        if active.count >= 2 && Float.random(in: 0...1) < txChancePerSec * dt {
            let i = Int.random(in: 0..<active.count)
            var j = Int.random(in: 0..<active.count)
            if j == i { j = (j + 1) % active.count }
            active[i].lastActivityAt = now
            active[j].lastActivityAt = now
            let a = min(active[i].slot, active[j].slot)
            let b = max(active[i].slot, active[j].slot)
            recentTransmits.append((key: "\(a)-\(b)", start: now))
        }

        recentTransmits.removeAll { now - $0.start > txFlashDuration }

        rebuildText(context: context)
        lastChangeTime = now
    }

    private func spawnFromRealConnections(now: Float, available: Set<String>) {
        let activeAddrs = Set(active.map { $0.address })
        let candidates = available.subtracting(activeAddrs)
        guard let pick = candidates.randomElement() else { return }
        let usedSlots = Set(active.map { $0.slot })
        let freeSlots = (1...Self.ringSlotCount).filter { !usedSlots.contains($0) }
        guard let slot = freeSlots.randomElement() else { return }
        active.append(ActiveNode(address: pick, isHub: false, slot: slot, lastActivityAt: now))
    }

    // MARK: - Render

    private func rebuildText(context: FrameContext) {
        let widthPts  = CGFloat(size.x) * CGFloat(context.resolution.x) / CGFloat(context.scaleFactor)
        let heightPts = CGFloat(size.y) * CGFloat(context.resolution.y) / CGFloat(context.scaleFactor)

        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 2

        let attributed = NSMutableAttributedString()
        let titleAttrs: [NSAttributedString.Key: Any] = [
            .font: Theme.Font.title(size: Theme.Font.widgetTitleSize),
            .foregroundColor: Theme.Palette.textWhite,
            .paragraphStyle: paragraph
        ]
        attributed.append(NSAttributedString(string: "[ NET TOPO ]\n", attributes: titleAttrs))

        let microID = String(format: "0x%04X", abs(ObjectIdentifier(self).hashValue) & 0xFFFF)
        let microAttrs: [NSAttributedString.Key: Any] = [
            .font: Theme.Font.body(size: Theme.Font.microReadoutSize),
            .foregroundColor: Theme.Palette.textMicroReadout,
            .paragraphStyle: { let p = NSMutableParagraphStyle(); p.alignment = .right; return p }()
        ]
        attributed.append(NSAttributedString(string: "\n\(microID)", attributes: microAttrs))

        // Snapshot what we need, including the label for each active address (the
        // lookup hits the monitor's lock — do it here so the closure runs lock-free).
        let activeCopy = active
        let txCopy = recentTransmits
        let now = context.time
        let idleStart = idleFadeStart
        let stale = staleAfter
        let flashDur = txFlashDuration
        var labels: [String: String] = [:]
        for n in active {
            labels[n.address] = n.isHub ? hubAddress : (connections.label(for: n.address) ?? n.address)
        }

        textTexture = context.textRasterizer.rasterize(
            attributed,
            maxSize: CGSize(width: widthPts, height: heightPts),
            scale: CGFloat(context.scaleFactor)
        ) { ctx, size in
            let inset = max(4, min(40, min(size.width, size.height) * 0.10))
            let titleHeight: CGFloat = 22
            let chartTop = inset + titleHeight + 4
            let chartBottom = size.height - inset - 10
            let chartLeft = inset + 6
            let chartRight = size.width - inset - 6
            let chartW = chartRight - chartLeft
            let chartH = chartBottom - chartTop

            func screenPos(_ slot: Int) -> CGPoint {
                let norm = NetworkTopologyWidget.slotPosition(slot: slot)
                return CGPoint(x: chartLeft + chartW * norm.x,
                               y: chartTop  + chartH * norm.y)
            }

            func alphaFor(_ n: ActiveNode) -> CGFloat {
                let age = now - n.lastActivityAt
                if age <= idleStart { return 1.0 }
                let t = (age - idleStart) / max(stale - idleStart, 0.001)
                return CGFloat(max(0.15, 1.0 - t))
            }

            let cyan = NSColor(red: 0.20, green: 0.85, blue: 1.00, alpha: 1.0)

            let hubIdx = activeCopy.firstIndex(where: { $0.isHub }) ?? 0

            var edges: [(Int, Int)] = []
            for i in activeCopy.indices where i != hubIdx {
                edges.append((hubIdx, i))
            }
            let nonHubSorted = activeCopy.enumerated()
                .filter { $0.offset != hubIdx }
                .sorted { $0.element.slot < $1.element.slot }
                .map { $0.offset }
            for k in 0..<nonHubSorted.count {
                let a = nonHubSorted[k]
                let b = nonHubSorted[(k + 1) % nonHubSorted.count]
                if nonHubSorted.count >= 4 { edges.append((a, b)) }
            }

            for (i, j) in edges {
                let pa = screenPos(activeCopy[i].slot)
                let pb = screenPos(activeCopy[j].slot)
                let baseAlpha = min(alphaFor(activeCopy[i]), alphaFor(activeCopy[j])) * 0.55

                let sA = min(activeCopy[i].slot, activeCopy[j].slot)
                let sB = max(activeCopy[i].slot, activeCopy[j].slot)
                let key = "\(sA)-\(sB)"
                var flashBoost: CGFloat = 0
                if let tx = txCopy.first(where: { $0.key == key }) {
                    let age = now - tx.start
                    let t = max(0, 1 - age / flashDur)
                    flashBoost = CGFloat(t)
                }

                let strokeAlpha = min(1.0, baseAlpha + flashBoost * 0.8)
                ctx.setStrokeColor(cyan.withAlphaComponent(strokeAlpha).cgColor)
                ctx.setLineWidth(0.6 + flashBoost * 1.4)
                ctx.beginPath()
                ctx.move(to: pa)
                ctx.addLine(to: pb)
                ctx.strokePath()
            }

            let labelFont = Theme.Font.body(size: 8)
            for node in activeCopy {
                let p = screenPos(node.slot)
                let a = alphaFor(node)
                let radius: CGFloat = node.isHub ? 4.5 : 3.0

                let activityAge = now - node.lastActivityAt
                if activityAge < flashDur {
                    let halo = CGFloat(max(0, 1 - activityAge / flashDur))
                    ctx.setFillColor(cyan.withAlphaComponent(0.30 * halo).cgColor)
                    let hr = radius + 4 + halo * 3
                    ctx.fillEllipse(in: CGRect(x: p.x - hr, y: p.y - hr, width: hr * 2, height: hr * 2))
                }

                ctx.setFillColor(cyan.withAlphaComponent(a).cgColor)
                ctx.fillEllipse(in: CGRect(x: p.x - radius, y: p.y - radius,
                                           width: radius * 2, height: radius * 2))
                if node.isHub {
                    ctx.setStrokeColor(NSColor.white.withAlphaComponent(a * 0.9).cgColor)
                    ctx.setLineWidth(0.8)
                    ctx.strokeEllipse(in: CGRect(x: p.x - radius, y: p.y - radius,
                                                 width: radius * 2, height: radius * 2))
                }

                let label = labels[node.address] ?? node.address
                let norm = NetworkTopologyWidget.slotPosition(slot: node.slot)
                let labelOffset: CGPoint
                if node.isHub {
                    labelOffset = CGPoint(x: 0, y: -radius - 7)
                } else if norm.y < 0.45 {
                    labelOffset = CGPoint(x: 0, y: -radius - 7)
                } else {
                    labelOffset = CGPoint(x: 0, y: radius + 7)
                }
                let lp = CGPoint(x: p.x + labelOffset.x, y: p.y + labelOffset.y)
                let color = NSColor.white.withAlphaComponent(min(1.0, a * 0.95))
                Self.drawText(label, at: lp, font: labelFont, color: color, in: ctx)
            }
        }
    }

    private static func drawText(_ text: String, at point: CGPoint, font: NSFont, color: NSColor, in ctx: CGContext) {
        let attr = NSAttributedString(string: text, attributes: [
            .font: font,
            .foregroundColor: color
        ])
        let ctLine = CTLineCreateWithAttributedString(attr)
        var ascent: CGFloat = 0
        var descent: CGFloat = 0
        var leading: CGFloat = 0
        let width = CGFloat(CTLineGetTypographicBounds(ctLine, &ascent, &descent, &leading))
        ctx.saveGState()
        ctx.textMatrix = .identity
        ctx.translateBy(x: point.x - width / 2, y: point.y + (ascent - descent) / 2)
        ctx.scaleBy(x: 1, y: -1)
        ctx.textPosition = .zero
        CTLineDraw(ctLine, ctx)
        ctx.restoreGState()
    }

    func encode(into encoder: MTLRenderCommandEncoder, context: FrameContext) {
        guard let texture = textTexture, context.time >= revealStart, revealStart >= 0 else { return }
        var u = Uniforms(
            resolution: context.resolution,
            origin: origin,
            size: size,
            tint: SIMD4<Float>(1, 1, 1, 1),
            frameAlpha: 0.8,
            textAlpha: 1.0,
            time: context.time,
            flashAge: context.time - lastChangeTime
        )
        encoder.setRenderPipelineState(context.pipelines.widget)
        encoder.setVertexBytes(&u, length: MemoryLayout<Uniforms>.stride, index: 0)
        encoder.setFragmentBytes(&u, length: MemoryLayout<Uniforms>.stride, index: 0)
        encoder.setFragmentTexture(texture, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
    }
}

// MARK: - ConnectionMonitor
//
// Polls `netstat -an -p tcp` every 2s on a utility queue, extracts unique
// ESTABLISHED remote IPv4 addresses, and resolves them to display labels:
//   - well-known gateway IPs → friendly tags ("192.168.1.1 ROUTER")
//   - private addresses (RFC1918 / 127.x / fe80) → raw IP
//   - public addresses → reverse-DNS hostname, shortened to <last 2 labels>
//
// Endpoint set + label cache are read by the main thread under an
// `os_unfair_lock`, written by the poll closure on the background queue.

private final class ConnectionMonitor {
    private var lock = os_unfair_lock_s()
    private var _endpoints: Set<String> = []
    private var _labels: [String: String] = [:]

    private let queue = DispatchQueue(label: "metalpoc.netstat.monitor", qos: .utility)
    private var timer: DispatchSourceTimer?

    func start() {
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + .milliseconds(500), repeating: .seconds(2))
        t.setEventHandler { [weak self] in self?.poll() }
        t.resume()
        timer = t
    }

    func stop() {
        timer?.cancel()
        timer = nil
    }

    var endpoints: Set<String> {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        return _endpoints
    }

    func label(for endpoint: String) -> String? {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        return _labels[endpoint]
    }

    private func poll() {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/sbin/netstat")
        task.arguments = ["-an", "-p", "tcp"]
        let outPipe = Pipe()
        task.standardOutput = outPipe
        task.standardError = Pipe()
        do { try task.run() } catch { return }
        let data = (try? outPipe.fileHandleForReading.readToEnd()) ?? Data()
        task.waitUntilExit()
        guard let text = String(data: data, encoding: .utf8) else { return }

        var newSet = Set<String>()
        for raw in text.split(separator: "\n") {
            let parts = raw.split(whereSeparator: { $0.isWhitespace })
            // BSD netstat ESTABLISHED line format (6+ cols):
            // Proto Recv-Q Send-Q  Local Address          Foreign Address        (state)
            guard parts.count >= 6, parts[5] == "ESTABLISHED" else { continue }
            let foreign = String(parts[4])
            guard let address = parseAddress(foreign) else { continue }
            if address == "127.0.0.1" || address == "::1" { continue }
            newSet.insert(address)
        }

        // Compute which new endpoints need labels.
        os_unfair_lock_lock(&lock)
        _endpoints = newSet
        var needsDNS: [String] = []
        for addr in newSet where _labels[addr] == nil {
            if let well = wellKnownLabel(addr) {
                _labels[addr] = well
            } else if isPrivateOrLocal(addr) {
                _labels[addr] = addr
            } else {
                _labels[addr] = addr   // placeholder until DNS resolves
                needsDNS.append(addr)
            }
        }
        os_unfair_lock_unlock(&lock)

        // Reverse DNS on this same queue (already off main).
        for addr in needsDNS {
            guard let host = reverseDNS(addr) else { continue }
            os_unfair_lock_lock(&lock)
            _labels[addr] = host
            os_unfair_lock_unlock(&lock)
        }
    }

    /// BSD netstat formats addresses as "192.168.1.10.443" — port is everything
    /// after the final dot. IPv6 forms like "fe80::1%en0.443" are also handled
    /// by the same "drop suffix after last dot" rule.
    private func parseAddress(_ s: String) -> String? {
        guard let lastDot = s.lastIndex(of: ".") else { return nil }
        let addr = String(s[..<lastDot])
        if addr.contains("*") || addr.isEmpty { return nil }
        return addr
    }

    private func isPrivateOrLocal(_ addr: String) -> Bool {
        if addr.hasPrefix("192.168.") || addr.hasPrefix("10.") ||
            addr.hasPrefix("127.") || addr == "0.0.0.0" { return true }
        if addr.hasPrefix("172.") {
            let parts = addr.split(separator: ".")
            if parts.count >= 2, let second = Int(parts[1]), (16...31).contains(second) {
                return true
            }
        }
        if addr.hasPrefix("fe80:") || addr == "::1" || addr.contains("%") { return true }
        return false
    }

    private func wellKnownLabel(_ addr: String) -> String? {
        switch addr {
        case "192.168.1.1", "192.168.0.1", "10.0.0.1", "10.0.0.138":
            return "\(addr) ROUTER"
        case "8.8.8.8", "8.8.4.4":
            return "\(addr) DNS"
        case "1.1.1.1", "1.0.0.1":
            return "\(addr) DNS"
        default:
            return nil
        }
    }

    /// Reverse DNS via `getnameinfo` with NI_NAMEREQD. Returns the last two
    /// dot-labels of the hostname (e.g. "edge-mqtt-shv-01.facebook.com" → "facebook.com")
    /// so labels stay short enough to fit next to a node circle.
    private func reverseDNS(_ addr: String) -> String? {
        var sa = sockaddr_in()
        sa.sin_family = sa_family_t(AF_INET)
        sa.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        if inet_pton(AF_INET, addr, &sa.sin_addr) != 1 { return nil }
        var hostBuf = [CChar](repeating: 0, count: 256)
        let saSize = socklen_t(MemoryLayout<sockaddr_in>.size)
        let result = withUnsafePointer(to: &sa) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                getnameinfo(saPtr, saSize, &hostBuf, socklen_t(hostBuf.count),
                            nil, 0, NI_NAMEREQD)
            }
        }
        if result != 0 { return nil }
        var host = String(cString: hostBuf)
        if host.hasSuffix(".") { host = String(host.dropLast()) }
        // Shorten to last 2 labels for readability.
        let parts = host.split(separator: ".")
        if parts.count >= 2 {
            return parts.suffix(2).joined(separator: ".")
        }
        return host
    }
}
