import Metal
import AppKit
import simd

final class KPIClusterWidget: FramedHUDWidget {
    // Screen-normalized [0..1] origin and size (bottom-left origin).
    var origin: SIMD2<Float> = Theme.Layout.kpiCluster.origin
    var size:   SIMD2<Float> = Theme.Layout.kpiCluster.size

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

    private struct KPI {
        var label: String
        var value: Float    // 0..100
        var unit: String
        var history: [Float] = []
    }

    private var kpis: [KPI] = [
        KPI(label: "CPU", value: 32, unit: "%"),
        KPI(label: "GPU", value: 21, unit: "%"),
        KPI(label: "MEM", value: 58, unit: "%"),
        KPI(label: "NET", value: 12, unit: "MB/s"),
    ]
    var revealDelay: Float = 0
    private var revealStart: Float = -1

    private var timeSinceUpdate: Float = 0
    private let updateInterval: Float = Theme.Tick.kpiUpdateSec
    private var lastChangeTime: Float = -999

    private var textTexture: MTLTexture?
    private var textDirty = true

    func update(context: FrameContext) {
        if revealStart < 0 { revealStart = context.time + revealDelay }
        if context.time < revealStart { return }
        timeSinceUpdate += context.deltaTime
        if timeSinceUpdate >= updateInterval {
            timeSinceUpdate = 0
            advanceMockData()
            textDirty = true
        }
        if textDirty {
            rebuildText(context: context)
            lastChangeTime = context.time
            textDirty = false
        }
    }

    private func advanceMockData() {
        for i in kpis.indices {
            let drift = Float.random(in: -3.5...3.5)
            kpis[i].value = min(99, max(1, kpis[i].value + drift))
            kpis[i].history.append(kpis[i].value)
            if kpis[i].history.count > Theme.KPI.historyLength {
                kpis[i].history.removeFirst()
            }
        }
    }

    private func rebuildText(context: FrameContext) {
        let widthPts  = CGFloat(size.x) * CGFloat(context.resolution.x) / CGFloat(context.scaleFactor)
        let heightPts = CGFloat(size.y) * CGFloat(context.resolution.y) / CGFloat(context.scaleFactor)

        let bodyFont  = Theme.Font.body(size: Theme.Font.widgetBodySize)
        let titleFont = Theme.Font.title(size: Theme.Font.widgetTitleSize)
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 2

        let titleAttrs: [NSAttributedString.Key: Any] = [
            .font: titleFont,
            .foregroundColor: Theme.Palette.textWhite,
            .paragraphStyle: paragraph
        ]

        let attributed = NSMutableAttributedString()
        attributed.append(NSAttributedString(string: "[ SYS KPI ]\n", attributes: titleAttrs))

        // Each KPI is two lines: a header row (label tab-stop value) and a blank pseudo-line
        // where the full-width sparkline gets drawn via extraDraw.
        let inset = max(4, min(40, min(widthPts, heightPts) * 0.10))
        // Tab-stop location is measured from the paragraph's left margin (the text frame's
        // left edge, which is already inset). Use `frame width = widthPts - 2*inset` minus
        // a small right margin so the value sits at the right edge without wrapping.
        let rightTabX = max(40, widthPts - 2 * inset - 4)
        let rowParagraph = NSMutableParagraphStyle()
        rowParagraph.lineSpacing = 2
        rowParagraph.tabStops = [NSTextTab(textAlignment: .right, location: rightTabX)]

        for kpi in kpis {
            let rowAttrs: [NSAttributedString.Key: Any] = [
                .font: bodyFont,
                .foregroundColor: Theme.Palette.textWhite,
                .paragraphStyle: rowParagraph
            ]
            let valStr = String(format: "%5.1f%@", kpi.value, kpi.unit)
            attributed.append(NSAttributedString(string: "\(kpi.label)\t\(valStr)\n", attributes: rowAttrs))
            // Empty pseudo-line for the sparkline. A single space keeps CT from collapsing it.
            let sparkLineAttrs: [NSAttributedString.Key: Any] = [
                .font: bodyFont,
                .foregroundColor: NSColor.clear,
                .paragraphStyle: paragraph
            ]
            attributed.append(NSAttributedString(string: " \n", attributes: sparkLineAttrs))
        }

        let microID = String(format: "0x%04X", abs(ObjectIdentifier(self).hashValue) & 0xFFFF)
        let microAttrs: [NSAttributedString.Key: Any] = [
            .font: Theme.Font.body(size: Theme.Font.microReadoutSize),
            .foregroundColor: Theme.Palette.textMicroReadout,
            .paragraphStyle: { let p = NSMutableParagraphStyle(); p.alignment = .right; return p }()
        ]
        attributed.append(NSAttributedString(string: "\n\(microID)", attributes: microAttrs))

        // Capture KPIs by value for the closure.
        let kpisCopy = kpis
        textTexture = context.textRasterizer.rasterize(
            attributed,
            maxSize: CGSize(width: widthPts, height: heightPts),
            scale: CGFloat(context.scaleFactor)
        ) { ctx, size in
            let titleHeight: CGFloat = 22
            let rowHeight   = Theme.KPI.rowHeight
            let sparkHeight = Theme.KPI.sparklineHeight
            let leftInset   = max(4, min(40, min(size.width, size.height) * 0.10))
            let sparkX      = leftInset
            let sparkW      = max(0, size.width - 2 * leftInset)

            let cyanBase = NSColor(
                red:   CGFloat(Theme.Palette.cyanTint.x),
                green: CGFloat(Theme.Palette.cyanTint.y),
                blue:  CGFloat(Theme.Palette.cyanTint.z),
                alpha: 1.0
            )
            let fillColor = cyanBase.withAlphaComponent(Theme.KPI.sparklineFillAlpha)
            let lineColor = cyanBase.withAlphaComponent(Theme.KPI.sparklineLineAlpha)

            for (i, kpi) in kpisCopy.enumerated() where kpi.history.count >= 2 {
                // Each KPI occupies two text-line slots: header (i*2) and sparkline (i*2 + 1).
                // Y is measured DOWN from the top of the widget bitmap; the text frame is
                // inset by `leftInset` on the top edge, so add it here to land on the sparkline
                // pseudo-line rather than floating above the title.
                let sparkLineTopY = leftInset + titleHeight + CGFloat(i * 2 + 1) * rowHeight + Theme.KPI.rowToSparklineSpacing
                let sparkY = sparkLineTopY
                let sparkBottom = sparkY + sparkHeight

                // Build points across the full inner width — newest sample lands at the right edge.
                let denom = CGFloat(max(kpi.history.count - 1, 1))
                let pts: [CGPoint] = kpi.history.enumerated().map { idx, val in
                    let x = sparkX + (CGFloat(idx) / denom) * sparkW
                    let norm = CGFloat(min(max(val / 100.0, 0.0), 1.0))
                    let y = sparkY + (1.0 - norm) * sparkHeight
                    return CGPoint(x: x, y: y)
                }

                // Area fill beneath the curve — gives the sparkline weight without competing
                // with the text above. Closed by dropping down to the sparkline baseline.
                ctx.beginPath()
                ctx.move(to: CGPoint(x: pts[0].x, y: sparkBottom))
                ctx.addLine(to: pts[0])
                for p in pts.dropFirst() { ctx.addLine(to: p) }
                ctx.addLine(to: CGPoint(x: pts.last!.x, y: sparkBottom))
                ctx.closePath()
                ctx.setFillColor(fillColor.cgColor)
                ctx.fillPath()

                // Line trace on top.
                ctx.beginPath()
                ctx.move(to: pts[0])
                for p in pts.dropFirst() { ctx.addLine(to: p) }
                ctx.setStrokeColor(lineColor.cgColor)
                ctx.setLineWidth(Theme.KPI.sparklineLineWidth)
                ctx.setLineJoin(.round)
                ctx.strokePath()

                // Current-value dot at the right end so the eye finds "now" instantly.
                if let last = pts.last {
                    let r = Theme.KPI.currentValueDotRadius
                    ctx.setFillColor(cyanBase.cgColor)
                    ctx.fillEllipse(in: CGRect(x: last.x - r, y: last.y - r, width: r * 2, height: r * 2))
                }
            }
        }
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
