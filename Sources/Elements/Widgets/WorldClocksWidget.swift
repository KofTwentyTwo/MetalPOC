import Metal
import AppKit
import CoreText
import Foundation
import simd

/// World clocks with per-clock NTP metadata (drift / stratum / sync age /
/// server). Each clock is rendered as a vertically-stacked row inside a CG
/// overlay so we can color the stratum marker and right-align the NTP
/// metadata columns precisely. Mock NTP "resync events" snap the drift
/// toward zero every 30–90s per clock.
final class WorldClocksWidget: FramedHUDWidget {
    var origin: SIMD2<Float> = Theme.Layout.worldClocks.origin
    // The themed worldClocks frame (0.340 × 0.040) is too short for 4 clocks
    // with NTP info — grow vertically without touching Theme.swift. Origin
    // is also nudged down so the widget keeps its top edge near the original
    // location. (Theme owner can refactor later.)
    var size:   SIMD2<Float> = SIMD2(Theme.Layout.worldClocks.size.x, 0.110)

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

    private struct Clock {
        let label: String
        let timeZoneID: String
        let server: String
        /// Current drift in milliseconds, slow random walk; resync events
        /// snap toward zero.
        var driftMs: Float
        /// 1..4 NTP stratum quality.
        var stratum: Int
        /// Wall-clock time of last sync event.
        var lastSyncAt: Float
        /// When the next mock resync should occur.
        var nextResyncAt: Float
    }

    private var clocks: [Clock]

    private static let servers = ["time.apple.com", "pool.ntp.org",
                                  "time.cloudflare.com", "time.google.com"]

    var revealDelay: Float = Theme.Reveal.worldClocks
    private var revealStart: Float = -1

    private var timeSinceUpdate: Float = 0
    private let updateInterval: Float = Theme.Tick.worldClocksUpdateSec
    private var lastChangeTime: Float = -999
    private var textTexture: MTLTexture?
    private var textDirty = true

    init() {
        // Initialize clocks before the rest of init.
        let bases: [(String, String)] = [
            ("NYC", "America/New_York"),
            ("LON", "Europe/London"),
            ("TYO", "Asia/Tokyo"),
            ("SYD", "Australia/Sydney"),
        ]
        self.clocks = bases.enumerated().map { (i, b) in
            Clock(
                label: b.0,
                timeZoneID: b.1,
                server: Self.servers[i % Self.servers.count],
                driftMs: Float.random(in: -8...8),
                // Most clocks are S2/S3; first one biased to S1 for variety.
                stratum: i == 0 ? 1 : Int.random(in: 2...3),
                lastSyncAt: 0,
                nextResyncAt: Float.random(in: 30...90)
            )
        }
        // Now invoke the implicit memberwise init equivalent via property defaults.
        // (origin/size set via the convenience designated init above replicated below.)
        let themedTop = Theme.Layout.worldClocks.origin.y + Theme.Layout.worldClocks.size.y
        let mySize = SIMD2<Float>(Theme.Layout.worldClocks.size.x, 0.110)
        self.size = mySize
        self.origin = SIMD2(Theme.Layout.worldClocks.origin.x, themedTop - mySize.y)
    }

    func update(context: FrameContext) {
        if revealStart < 0 { revealStart = context.time + revealDelay }
        if context.time < revealStart { return }
        timeSinceUpdate += context.deltaTime
        if timeSinceUpdate >= updateInterval {
            timeSinceUpdate = 0
            textDirty = true
        }

        // NTP drift random walk + per-clock mock resync.
        let dt = context.deltaTime
        for i in clocks.indices {
            // Slow walk: drift ~N(0, ~1 ms) per second scaled by sqrt(dt).
            let step = Float.random(in: -1.2...1.2) * sqrt(max(dt, 0.0001))
            clocks[i].driftMs += step * 4.0   // amplify so motion is visible
            // Bound drift so values stay readable.
            clocks[i].driftMs = max(-180, min(180, clocks[i].driftMs))

            // Resync event?
            if context.time >= clocks[i].nextResyncAt {
                // Snap toward zero (small residual jitter to feel real).
                clocks[i].driftMs *= 0.05
                clocks[i].driftMs += Float.random(in: -1.5...1.5)
                clocks[i].lastSyncAt = context.time
                clocks[i].nextResyncAt = context.time + Float.random(in: 30...90)
                // Occasional stratum flutter (mostly stable).
                if Float.random(in: 0...1) < 0.20 {
                    let candidates = [1, 2, 2, 2, 3, 3, 4]
                    clocks[i].stratum = candidates.randomElement() ?? clocks[i].stratum
                }
                textDirty = true
            }
        }

        if textDirty {
            rebuildText(context: context)
            lastChangeTime = context.time
            textDirty = false
        }
    }

    private func rebuildText(context: FrameContext) {
        let widthPts  = CGFloat(size.x) * CGFloat(context.resolution.x) / CGFloat(context.scaleFactor)
        let heightPts = CGFloat(size.y) * CGFloat(context.resolution.y) / CGFloat(context.scaleFactor)

        let titleFont = Theme.Font.title(size: Theme.Font.widgetTitleSize)
        let titleAttrs: [NSAttributedString.Key: Any] = [
            .font: titleFont, .foregroundColor: Theme.Palette.textWhite
        ]
        let microID = String(format: "0x%04X", abs(ObjectIdentifier(self).hashValue) & 0xFFFF)
        let microAttrs: [NSAttributedString.Key: Any] = [
            .font: Theme.Font.body(size: Theme.Font.microReadoutSize),
            .foregroundColor: Theme.Palette.textMicroReadout,
            .paragraphStyle: { let p = NSMutableParagraphStyle(); p.alignment = .right; return p }()
        ]
        let attributed = NSMutableAttributedString()
        attributed.append(NSAttributedString(string: "[ WORLD CLOCKS ]\n", attributes: titleAttrs))
        attributed.append(NSAttributedString(string: "\n\(microID)", attributes: microAttrs))

        let now = Date()
        let nowT = context.time
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"

        let clocksCopy = clocks

        textTexture = context.textRasterizer.rasterize(
            attributed,
            maxSize: CGSize(width: widthPts, height: heightPts),
            scale: CGFloat(context.scaleFactor)
        ) { ctx, size in
            let inset = max(4, min(40, min(size.width, size.height) * 0.10))
            let titleHeight: CGFloat = 22
            let top = inset + titleHeight + 2
            let bottom = size.height - inset - 12
            let left = inset + 4
            let right = size.width - inset - 4
            let usable = bottom - top
            let n = clocksCopy.count
            let rowH = usable / CGFloat(n)

            let labelFont = Theme.Font.body(size: 10)
            let timeFont  = Theme.Font.body(size: 11)
            let metaFont  = Theme.Font.body(size: 9)

            // Column layout for each row, left → right:
            //   LABEL  HH:MM:SS   S2  +12.4ms  3s ago   time.apple.com
            let labelW: CGFloat   = 30
            let timeW:  CGFloat   = 64
            let strW:   CGFloat   = 22
            let driftW: CGFloat   = 60
            let ageW:   CGFloat   = 54
            // Server takes the remainder, right-justified.

            for (i, c) in clocksCopy.enumerated() {
                let y = top + CGFloat(i) * rowH + rowH / 2

                // Label
                let xLabel = left + labelW / 2
                Self.drawText(c.label,
                              at: CGPoint(x: xLabel, y: y),
                              font: labelFont,
                              color: NSColor(white: 1.0, alpha: 0.95),
                              align: .center, in: ctx)

                // Time
                formatter.timeZone = TimeZone(identifier: c.timeZoneID) ?? .current
                let timeStr = formatter.string(from: now)
                let xTime = left + labelW + timeW / 2
                Self.drawText(timeStr,
                              at: CGPoint(x: xTime, y: y),
                              font: timeFont,
                              color: NSColor.white,
                              align: .center, in: ctx)

                // Stratum marker
                let strX = left + labelW + timeW + strW / 2
                let strColor: NSColor
                switch c.stratum {
                case 1: strColor = NSColor(red: 0.45, green: 0.95, blue: 1.0, alpha: 1.0)   // cyan
                case 4: strColor = NSColor(red: 1.0, green: 0.78, blue: 0.30, alpha: 1.0)   // amber
                default: strColor = NSColor(white: 1.0, alpha: 0.85)
                }
                Self.drawText("S\(c.stratum)",
                              at: CGPoint(x: strX, y: y),
                              font: metaFont,
                              color: strColor,
                              align: .center, in: ctx)

                // Drift
                let driftStr = String(format: "%+.1fms", c.driftMs)
                let driftColor: NSColor = abs(c.driftMs) > 50
                    ? NSColor(red: 1.0, green: 0.78, blue: 0.30, alpha: 1.0)
                    : NSColor(white: 1.0, alpha: 0.85)
                let driftX = left + labelW + timeW + strW + driftW / 2
                Self.drawText(driftStr,
                              at: CGPoint(x: driftX, y: y),
                              font: metaFont,
                              color: driftColor,
                              align: .center, in: ctx)

                // Sync age
                let age = max(0, nowT - c.lastSyncAt)
                let ageStr: String
                if age < 60 { ageStr = String(format: "%.0fs ago", age) }
                else if age < 3600 { ageStr = String(format: "%.0fm ago", age / 60) }
                else { ageStr = String(format: "%.0fh ago", age / 3600) }
                let ageX = left + labelW + timeW + strW + driftW + ageW / 2
                Self.drawText(ageStr,
                              at: CGPoint(x: ageX, y: y),
                              font: metaFont,
                              color: NSColor(white: 1.0, alpha: 0.75),
                              align: .center, in: ctx)

                // Server (remainder, right-aligned).
                let serverX = right
                Self.drawText(c.server,
                              at: CGPoint(x: serverX, y: y),
                              font: metaFont,
                              color: NSColor(red: 0.55, green: 0.85, blue: 1.0, alpha: 0.85),
                              align: .right, in: ctx)
            }
        }
    }

    private enum TextAlign { case center, right }
    private static func drawText(_ text: String, at point: CGPoint, font: NSFont, color: NSColor,
                                 align: TextAlign, in ctx: CGContext) {
        let attr = NSAttributedString(string: text, attributes: [
            .font: font,
            .foregroundColor: color
        ])
        let ctLine = CTLineCreateWithAttributedString(attr)
        var ascent: CGFloat = 0
        var descent: CGFloat = 0
        var leading: CGFloat = 0
        let width = CGFloat(CTLineGetTypographicBounds(ctLine, &ascent, &descent, &leading))
        let xOffset: CGFloat
        switch align {
        case .center: xOffset = point.x - width / 2
        case .right:  xOffset = point.x - width
        }
        ctx.saveGState()
        ctx.textMatrix = .identity
        ctx.translateBy(x: xOffset, y: point.y + (ascent - descent) / 2)
        ctx.scaleBy(x: 1, y: -1)
        ctx.textPosition = .zero
        CTLineDraw(ctLine, ctx)
        ctx.restoreGState()
    }

    func encode(into encoder: MTLRenderCommandEncoder, context: FrameContext) {
        guard let texture = textTexture else { return }
        var uniforms = Uniforms(
            resolution: context.resolution,
            origin: origin,
            size: size,
            tint: Theme.Palette.cyanTint,
            frameAlpha: 0.8,
            textAlpha: 1.0,
            time: context.time,
            flashAge: context.time - lastChangeTime
        )
        encoder.setRenderPipelineState(context.pipelines.widget)
        encoder.setVertexBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 0)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 0)
        encoder.setFragmentTexture(texture, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
    }
}
