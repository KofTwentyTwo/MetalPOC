import Metal
import AppKit
import CoreText
import simd
import Darwin
import Foundation
import IOKit
import IOKit.ps
import os

/// Resource radar (replaces the original rotating wireframe icosahedron).
/// A hexagonal radar/spider chart whose 6 axes map to CPU/GPU/MEM/DISK/NET/PWR;
/// the polygon vertices follow the current (mock) load on each axis, so the shape
/// distortion itself encodes "which resource is hot." Concentric reference rings
/// give scale; axis-tip labels remove ambiguity about which spike is which resource.
final class WireframeModelWidget: FramedHUDWidget {
    var origin: SIMD2<Float> = Theme.Layout.wireframeModel.origin
    var size:   SIMD2<Float> = Theme.Layout.wireframeModel.size
    var revealDelay: Float = Theme.Reveal.wireframeModel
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

    private struct Axis {
        let label: String
        var value: Float    // displayed (interpolated each frame)
        var target: Float   // drifts every `updateInterval` — `value` chases it smoothly
    }

    private var axes: [Axis] = [
        Axis(label: "CPU",  value: 32, target: 32),
        Axis(label: "GPU",  value: 21, target: 21),
        Axis(label: "MEM",  value: 58, target: 58),
        Axis(label: "DISK", value: 14, target: 14),
        Axis(label: "NET",  value: 12, target: 12),
        Axis(label: "PWR",  value: 45, target: 45),
    ]

    private var timeSinceUpdate: Float = 0
    private let updateInterval: Float = Theme.Tick.resourceUpdateSec
    private var lastChangeTime: Float = -999
    private var textTexture: MTLTexture?
    private var textDirty = true

    private let metrics = SystemMetricsMonitor()
    private var metricsStarted = false
    // GPU: no public API, smoothed mock walking around mid-range.
    private var gpuMockTarget: Float = 25

    deinit {
        metrics.stop()
    }

    func update(context: FrameContext) {
        if revealStart < 0 { revealStart = context.time + revealDelay }
        if context.time < revealStart { return }

        if !metricsStarted {
            metricsStarted = true
            metrics.start()
        }

        // Pull the latest snapshot and assign to targets. The existing
        // exponential-smoothing tween below handles the continuous motion of
        // `value → target`. Axis order: CPU GPU MEM DISK NET PWR.
        timeSinceUpdate += context.deltaTime
        if timeSinceUpdate >= updateInterval {
            timeSinceUpdate -= updateInterval
            let snap = metrics.snapshot()
            // CPU
            if let v = snap.cpu { axes[0].target = clamp(v) }
            // GPU: no public API — smoothed mock random walk.
            let amp = Theme.Tick.resourceDriftAmplitude
            gpuMockTarget = clamp(gpuMockTarget + Float.random(in: -amp...amp))
            axes[1].target = gpuMockTarget
            // MEM
            if let v = snap.mem { axes[2].target = clamp(v) }
            // DISK
            if let v = snap.disk { axes[3].target = clamp(v) }
            // NET
            if let v = snap.net { axes[4].target = clamp(v) }
            // PWR
            if let v = snap.pwr { axes[5].target = clamp(v) }
        }

        // Each frame, smoothly tween the displayed `value` toward `target` (exponential
        // approach with time constant `tau`). This is what makes the polygon move
        // continuously instead of snapping every 0.5s.
        let dt = context.deltaTime
        let tau = Theme.Tick.resourceSmoothingTau
        let alpha = 1.0 - exp(-dt / max(tau, 1e-4))
        var anyMovement = false
        for i in axes.indices {
            let delta = axes[i].target - axes[i].value
            if abs(delta) > 0.02 {
                axes[i].value += delta * alpha
                anyMovement = true
            }
        }

        if anyMovement || textDirty {
            rebuildText(context: context)
            lastChangeTime = context.time
            textDirty = false
        }
    }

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
        attributed.append(NSAttributedString(string: "[ RES PULSE ]\n", attributes: titleAttrs))

        let microID = String(format: "0x%04X", abs(ObjectIdentifier(self).hashValue) & 0xFFFF)
        let microAttrs: [NSAttributedString.Key: Any] = [
            .font: Theme.Font.body(size: Theme.Font.microReadoutSize),
            .foregroundColor: Theme.Palette.textMicroReadout,
            .paragraphStyle: { let p = NSMutableParagraphStyle(); p.alignment = .right; return p }()
        ]
        attributed.append(NSAttributedString(string: "\n\(microID)", attributes: microAttrs))

        let axesCopy = axes

        textTexture = context.textRasterizer.rasterize(
            attributed,
            maxSize: CGSize(width: widthPts, height: heightPts),
            scale: CGFloat(context.scaleFactor)
        ) { ctx, size in
            let inset = max(4, min(40, min(size.width, size.height) * 0.10))
            let titleHeight: CGFloat = 22
            let chartTop = inset + titleHeight + 4
            let chartBottom = size.height - inset - 4
            let chartLeft = inset + 4
            let chartRight = size.width - inset - 4
            let chartW = chartRight - chartLeft
            let chartH = chartBottom - chartTop
            let center = CGPoint(x: chartLeft + chartW / 2, y: chartTop + chartH / 2)
            let labelMargin: CGFloat = 14
            let maxRadius = max(8, min(chartW, chartH) / 2 - labelMargin)

            let n = axesCopy.count
            let cyanBase = NSColor(
                red:   CGFloat(Theme.Palette.cyanTint.x),
                green: CGFloat(Theme.Palette.cyanTint.y),
                blue:  CGFloat(Theme.Palette.cyanTint.z),
                alpha: 1.0
            )

            // i=0 at top (12 o'clock), proceeding clockwise.
            func angle(for i: Int) -> CGFloat {
                return -.pi / 2 + (CGFloat(i) / CGFloat(n)) * .pi * 2
            }

            // Concentric reference rings — 25/50/75/100% as faint polygons.
            ctx.setLineWidth(0.5)
            for f: CGFloat in [0.25, 0.50, 0.75, 1.0] {
                let alpha: CGFloat = f == 1.0 ? 0.32 : 0.16
                ctx.setStrokeColor(cyanBase.withAlphaComponent(alpha).cgColor)
                ctx.beginPath()
                for i in 0..<n {
                    let a = angle(for: i)
                    let r = maxRadius * f
                    let pt = CGPoint(x: center.x + r * cos(a), y: center.y + r * sin(a))
                    if i == 0 { ctx.move(to: pt) } else { ctx.addLine(to: pt) }
                }
                ctx.closePath()
                ctx.strokePath()
            }

            // Radial spokes from center to outer ring tips.
            ctx.setStrokeColor(cyanBase.withAlphaComponent(0.20).cgColor)
            for i in 0..<n {
                let a = angle(for: i)
                let tip = CGPoint(x: center.x + maxRadius * cos(a), y: center.y + maxRadius * sin(a))
                ctx.beginPath()
                ctx.move(to: center)
                ctx.addLine(to: tip)
                ctx.strokePath()
            }

            // Current-value polygon — translucent fill + bright stroke.
            ctx.setFillColor(cyanBase.withAlphaComponent(0.14).cgColor)
            ctx.beginPath()
            for i in 0..<n {
                let a = angle(for: i)
                let r = maxRadius * CGFloat(axesCopy[i].value / 100.0)
                let pt = CGPoint(x: center.x + r * cos(a), y: center.y + r * sin(a))
                if i == 0 { ctx.move(to: pt) } else { ctx.addLine(to: pt) }
            }
            ctx.closePath()
            ctx.fillPath()

            ctx.setStrokeColor(cyanBase.withAlphaComponent(0.90).cgColor)
            ctx.setLineWidth(1.2)
            ctx.beginPath()
            for i in 0..<n {
                let a = angle(for: i)
                let r = maxRadius * CGFloat(axesCopy[i].value / 100.0)
                let pt = CGPoint(x: center.x + r * cos(a), y: center.y + r * sin(a))
                if i == 0 { ctx.move(to: pt) } else { ctx.addLine(to: pt) }
            }
            ctx.closePath()
            ctx.strokePath()

            // Bright dot at each polygon vertex — "current value" indicator per axis.
            ctx.setFillColor(cyanBase.cgColor)
            for i in 0..<n {
                let a = angle(for: i)
                let r = maxRadius * CGFloat(axesCopy[i].value / 100.0)
                let pt = CGPoint(x: center.x + r * cos(a), y: center.y + r * sin(a))
                let dotR: CGFloat = 2.0
                ctx.fillEllipse(in: CGRect(x: pt.x - dotR, y: pt.y - dotR, width: dotR * 2, height: dotR * 2))
            }

            // Axis labels just outside the outer ring at each axis tip.
            let labelFont = Theme.Font.body(size: 9)
            let labelColor = cyanBase.withAlphaComponent(0.85)
            for i in 0..<n {
                let a = angle(for: i)
                let labelR = maxRadius + labelMargin * 0.5
                let lpt = CGPoint(x: center.x + labelR * cos(a), y: center.y + labelR * sin(a))
                Self.drawCenteredText(axesCopy[i].label, at: lpt, font: labelFont, color: labelColor, in: ctx)
            }
        }
    }

    /// Draw a single-line CoreText label centered on `point`, flipping the local CTM so the
    /// glyphs render upright inside the rasterizer's Y-down overlay context.
    private static func drawCenteredText(_ text: String, at point: CGPoint, font: NSFont, color: NSColor, in ctx: CGContext) {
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

    private func clamp(_ v: Float) -> Float { min(95, max(2, v)) }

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

// MARK: - SystemMetricsMonitor

/// Polls real macOS system metrics on a background queue at ~1Hz and
/// publishes a lock-protected snapshot consumed from the main thread.
///
/// APIs used per metric:
///   - CPU   : `host_processor_info` PROCESSOR_CPU_LOAD_INFO (delta of
///             user+sys ticks over total ticks, averaged across cores).
///   - MEM   : `host_statistics64` HOST_VM_INFO64 — used = active+wire+
///             compressed, normalized against `ProcessInfo.physicalMemory`.
///   - DISK  : `getfsstat` deltas (blocks read/written across mounts),
///             converted to bytes/sec, normalized against a 200 MB/s ceiling.
///   - NET   : `getifaddrs` non-loopback bytes in+out delta, normalized
///             against a 50 MB/s ceiling.
///   - PWR   : `IOPSCopyPowerSourcesInfo` battery %. If no battery is
///             present, falls back to `ProcessInfo.thermalState` mapped to
///             {nominal: 10, fair: 40, serious: 70, critical: 95}.
fileprivate final class SystemMetricsMonitor {
    struct Snapshot {
        var cpu:  Float? = nil
        var mem:  Float? = nil
        var disk: Float? = nil
        var net:  Float? = nil
        var pwr:  Float? = nil
    }

    private let log = OSLog(subsystem: "MetalPOC", category: "SystemMetrics")
    private let lock = NSLock()
    private var _snap = Snapshot()
    private var timer: DispatchSourceTimer?
    private let queue = DispatchQueue(label: "MetalPOC.SystemMetrics", qos: .utility)

    private let diskCeilingBytesPerSec: Double = 200.0 * 1024 * 1024
    private let netCeilingBytesPerSec:  Double = 50.0  * 1024 * 1024

    // Rolling state for delta calculations.
    private var lastCPUTicks: [(user: UInt32, sys: UInt32, idle: UInt32, nice: UInt32)] = []
    private var lastDiskBytes: UInt64 = 0
    private var lastNetBytes:  UInt64 = 0
    private var lastSampleTime: TimeInterval = 0

    func start() {
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now(), repeating: .milliseconds(1000))
        t.setEventHandler { [weak self] in self?.poll() }
        timer = t
        t.resume()
    }

    func stop() {
        timer?.cancel()
        timer = nil
    }

    func snapshot() -> Snapshot {
        lock.lock(); defer { lock.unlock() }
        return _snap
    }

    private func poll() {
        let now = CACurrentMediaTime()
        let dt  = lastSampleTime == 0 ? 1.0 : max(0.001, now - lastSampleTime)

        let cpu  = readCPU()
        let mem  = readMem()
        let disk = readDisk(dt: dt)
        let net  = readNet(dt: dt)
        let pwr  = readPwr()

        lastSampleTime = now

        lock.lock()
        if let v = cpu  { _snap.cpu  = v }
        if let v = mem  { _snap.mem  = v }
        if let v = disk { _snap.disk = v }
        if let v = net  { _snap.net  = v }
        if let v = pwr  { _snap.pwr  = v }
        lock.unlock()
    }

    // MARK: CPU

    private func readCPU() -> Float? {
        var cpuCount: natural_t = 0
        var info: processor_info_array_t? = nil
        var infoCount: mach_msg_type_number_t = 0
        let kr = host_processor_info(mach_host_self(),
                                     PROCESSOR_CPU_LOAD_INFO,
                                     &cpuCount,
                                     &info,
                                     &infoCount)
        guard kr == KERN_SUCCESS, let infoPtr = info else { return nil }
        defer {
            vm_deallocate(mach_task_self_,
                          vm_address_t(bitPattern: infoPtr),
                          vm_size_t(infoCount) * vm_size_t(MemoryLayout<integer_t>.size))
        }
        let n = Int(cpuCount)
        var ticks: [(user: UInt32, sys: UInt32, idle: UInt32, nice: UInt32)] = []
        ticks.reserveCapacity(n)
        for i in 0..<n {
            let base = i * Int(CPU_STATE_MAX)
            let user = UInt32(bitPattern: infoPtr[base + Int(CPU_STATE_USER)])
            let sys  = UInt32(bitPattern: infoPtr[base + Int(CPU_STATE_SYSTEM)])
            let idle = UInt32(bitPattern: infoPtr[base + Int(CPU_STATE_IDLE)])
            let nice = UInt32(bitPattern: infoPtr[base + Int(CPU_STATE_NICE)])
            ticks.append((user, sys, idle, nice))
        }
        defer { lastCPUTicks = ticks }

        guard lastCPUTicks.count == n else { return nil }
        var busySum: Double = 0
        var totalSum: Double = 0
        for i in 0..<n {
            let dUser = Double(ticks[i].user &- lastCPUTicks[i].user)
            let dSys  = Double(ticks[i].sys  &- lastCPUTicks[i].sys)
            let dIdle = Double(ticks[i].idle &- lastCPUTicks[i].idle)
            let dNice = Double(ticks[i].nice &- lastCPUTicks[i].nice)
            let busy  = dUser + dSys + dNice
            let total = busy + dIdle
            if total > 0 {
                busySum  += busy
                totalSum += total
            }
        }
        guard totalSum > 0 else { return nil }
        return Float(min(100.0, max(0.0, 100.0 * busySum / totalSum)))
    }

    // MARK: MEM

    private func readMem() -> Float? {
        var stats = vm_statistics64_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.stride / MemoryLayout<integer_t>.stride)
        let kr = withUnsafeMutablePointer(to: &stats) { ptr -> kern_return_t in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return nil }
        var pageSize: vm_size_t = 0
        host_page_size(mach_host_self(), &pageSize)
        let ps = UInt64(pageSize)
        let used = (UInt64(stats.active_count) + UInt64(stats.wire_count)
                    + UInt64(stats.compressor_page_count)) * ps
        let total = ProcessInfo.processInfo.physicalMemory
        guard total > 0 else { return nil }
        return Float(min(100.0, 100.0 * Double(used) / Double(total)))
    }

    // MARK: DISK

    private func readDisk(dt: TimeInterval) -> Float? {
        // Approximate disk pressure via deltas of mount-level "used bytes"
        // across all mounted filesystems. Avoids tangling with the IOKit
        // `IOBSDStorageStatistics` plumbing while still producing motion
        // that tracks real write activity. Normalised against a 200 MB/s
        // ceiling (matches a typical SSD).
        let mounts = mountInfo()
        guard !mounts.isEmpty else { return nil }
        var totalUsed: UInt64 = 0
        for entry in mounts {
            let bsize = UInt64(entry.f_bsize)
            let used  = UInt64(entry.f_blocks &- entry.f_bfree) * bsize
            totalUsed &+= used
        }
        defer { lastDiskBytes = totalUsed }
        guard lastDiskBytes != 0 else { return nil }
        let delta = totalUsed > lastDiskBytes
            ? totalUsed - lastDiskBytes
            : lastDiskBytes - totalUsed
        let bytesPerSec = Double(delta) / dt
        return Float(min(100.0, 100.0 * bytesPerSec / diskCeilingBytesPerSec))
    }

    /// Returns a snapshot of all mounted filesystems via `getmntinfo`.
    private func mountInfo() -> [statfs] {
        var ptr: UnsafeMutablePointer<statfs>? = nil
        let count = getmntinfo(&ptr, MNT_NOWAIT)
        guard let base = ptr, count > 0 else { return [] }
        var out: [statfs] = []
        out.reserveCapacity(Int(count))
        for i in 0..<Int(count) {
            out.append(base[i])
        }
        return out
    }

    // MARK: NET

    private func readNet(dt: TimeInterval) -> Float? {
        var ifap: UnsafeMutablePointer<ifaddrs>? = nil
        guard getifaddrs(&ifap) == 0, let head = ifap else { return nil }
        defer { freeifaddrs(head) }
        var total: UInt64 = 0
        var ptr: UnsafeMutablePointer<ifaddrs>? = head
        while let cur = ptr {
            defer { ptr = cur.pointee.ifa_next }
            let flags = Int32(cur.pointee.ifa_flags)
            if (flags & IFF_LOOPBACK) != 0 { continue }
            if (flags & IFF_UP) == 0 { continue }
            guard let dataPtr = cur.pointee.ifa_data else { continue }
            // Only AF_LINK entries carry the if_data struct.
            if let sa = cur.pointee.ifa_addr, Int32(sa.pointee.sa_family) == AF_LINK {
                let ifd = dataPtr.assumingMemoryBound(to: if_data.self).pointee
                total &+= UInt64(ifd.ifi_ibytes)
                total &+= UInt64(ifd.ifi_obytes)
            }
        }
        defer { lastNetBytes = total }
        guard lastNetBytes != 0 else { return nil }
        let delta = total > lastNetBytes ? total - lastNetBytes : lastNetBytes - total
        let bytesPerSec = Double(delta) / dt
        return Float(min(100.0, 100.0 * bytesPerSec / netCeilingBytesPerSec))
    }

    // MARK: PWR

    private func readPwr() -> Float? {
        if let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
           let list = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] {
            for src in list {
                if let dict = IOPSGetPowerSourceDescription(info, src)?.takeUnretainedValue()
                    as? [String: Any],
                   let current = dict[kIOPSCurrentCapacityKey] as? Int,
                   let max = dict[kIOPSMaxCapacityKey] as? Int,
                   max > 0 {
                    return Float(min(100.0, max == 0 ? 0 : 100.0 * Double(current) / Double(max)))
                }
            }
        }
        // No battery (desktop). Map thermal state to a coarse 0..100.
        switch ProcessInfo.processInfo.thermalState {
        case .nominal:  return 10
        case .fair:     return 40
        case .serious:  return 70
        case .critical: return 95
        @unknown default: return 10
        }
    }
}
