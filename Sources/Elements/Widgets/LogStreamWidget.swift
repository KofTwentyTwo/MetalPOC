import Metal
import AppKit
import Foundation
import simd

final class LogStreamWidget: FramedHUDWidget {
    var origin: SIMD2<Float> = Theme.Layout.logStream.origin
    var size:   SIMD2<Float> = Theme.Layout.logStream.size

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

    private enum Severity {
        case info, warn, error
        var glyph: String {
            switch self {
            case .info:  return Theme.LogStream.infoGlyph
            case .warn:  return Theme.LogStream.warnGlyph
            case .error: return Theme.LogStream.errorGlyph
            }
        }
        /// Color applied to the severity glyph AND the message body — preserves the
        /// existing per-line color language (info = white, warn = amber, error = red).
        var color: NSColor {
            switch self {
            case .info:  return Theme.Palette.textWhite
            case .warn:  return Theme.Palette.textLogWarn
            case .error: return Theme.Palette.textLogError
            }
        }
    }

    private struct LogMessage {
        let category: String
        let body: String
    }

    private struct Line {
        let level: Severity
        let timestamp: String
        let category: String
        let body: String
    }

    private let messagePool: [LogMessage] = [
        LogMessage(category: "RNDR", body: "Renderer encoded 11 elements"),
        LogMessage(category: "RNDR", body: "Frame budget: 16.6 ms"),
        LogMessage(category: "RNDR", body: "Detected backing scale 2.0"),
        LogMessage(category: "RNDR", body: "Ornament SDF AA factor recomputed"),
        LogMessage(category: "PIPE", body: "Pipeline cache hit: widget"),
        LogMessage(category: "PIPE", body: "MTKView reported drawableSize change"),
        LogMessage(category: "PIPE", body: "Drawable acquired in 0.4 ms"),
        LogMessage(category: "TXTR", body: "Texture pool size: 240 KB"),
        LogMessage(category: "TXTR", body: "CoreText raster cost: 0.2 ms"),
        LogMessage(category: "OPS",  body: "Orb radius set to 0.18"),
        LogMessage(category: "OPS",  body: "Status item menu opened"),
        LogMessage(category: "OPS",  body: "Floating window joined all spaces"),
        LogMessage(category: "OPS",  body: "Mock KPI tick complete"),
        LogMessage(category: "OPS",  body: "Mock LLM telemetry: tok/s drifted"),
        LogMessage(category: "OPS",  body: "Compass heading wrapped at 360°"),
        LogMessage(category: "OPS",  body: "Spectrum buffer cycled"),
        LogMessage(category: "OPS",  body: "Schedule countdown crossed boundary"),
        LogMessage(category: "OPS",  body: "Status ticker advanced to slot 7"),
        LogMessage(category: "OPS",  body: "Vitals: battery -0.03%"),
        LogMessage(category: "OPS",  body: "Task list shuffled active task"),
    ]

    private var lines: [Line] = []
    private let maxLines = Theme.Tick.logMaxLines

    var revealDelay: Float = 0
    private var revealStart: Float = -1

    private var timeSinceLine: Float = 0
    private var nextDelay: Float = 0.4
    private var lastChangeTime: Float = -999
    private var textTexture: MTLTexture?
    private var textDirty = false

    func update(context: FrameContext) {
        if revealStart < 0 { revealStart = context.time + revealDelay }
        if context.time < revealStart { return }
        timeSinceLine += context.deltaTime
        if timeSinceLine >= nextDelay {
            timeSinceLine = 0
            nextDelay = Float.random(in: Theme.Tick.logMinDelaySec...Theme.Tick.logMaxDelaySec)
            appendLine()
            textDirty = true
        }
        if textDirty {
            rebuildText(context: context)
            lastChangeTime = context.time
            textDirty = false
        }
    }

    private func appendLine() {
        let now = Date()
        let fmt = DateFormatter()
        fmt.dateFormat = "HH:mm:ss.SSS"
        let r = Float.random(in: 0...1)
        let level: Severity = r < 0.05 ? .error : (r < 0.20 ? .warn : .info)
        let msg = messagePool.randomElement() ?? LogMessage(category: "OPS", body: "...")
        let line = Line(level: level, timestamp: fmt.string(from: now), category: msg.category, body: msg.body)
        lines.insert(line, at: 0)
        if lines.count > maxLines { lines.removeLast(lines.count - maxLines) }
    }

    // Newest-on-top ordering: index 0 is visually at the top.
    // `above` (visually above) is i-1 = NEWER, `below` is i+1 = OLDER.
    // A run of same-category lines becomes a vertical group: top corner at the newest,
    // bottom corner at the oldest, single vertical line in between.
    private func threadConnectorGlyph(at i: Int) -> String {
        let cur = lines[i].category
        let above = i > 0 ? lines[i - 1].category : nil
        let below = i < lines.count - 1 ? lines[i + 1].category : nil
        let connectsUp = above == cur
        let connectsDown = below == cur
        if connectsUp && connectsDown { return Theme.LogStream.threadConnectorMid }
        if !connectsUp && connectsDown { return Theme.LogStream.threadConnectorTop }
        if connectsUp && !connectsDown { return Theme.LogStream.threadConnectorBottom }
        return Theme.LogStream.threadConnectorLone
    }

    private func rebuildText(context: FrameContext) {
        let widthPts  = CGFloat(size.x) * CGFloat(context.resolution.x) / CGFloat(context.scaleFactor)
        let heightPts = CGFloat(size.y) * CGFloat(context.resolution.y) / CGFloat(context.scaleFactor)

        let font = Theme.Font.body(size: Theme.Font.logBodySize)
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 2

        let attributed = NSMutableAttributedString()
        let header: [NSAttributedString.Key: Any] = [
            .font: Theme.Font.title(size: Theme.Font.widgetTitleSize),
            .foregroundColor: Theme.Palette.textWhite,
            .paragraphStyle: paragraph
        ]
        attributed.append(NSAttributedString(string: "[ LOG STREAM ]\n", attributes: header))

        let timestampAttrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: Theme.LogStream.timestampColor,
            .paragraphStyle: paragraph
        ]

        for i in 0..<lines.count {
            let line = lines[i]
            let categoryColor = Theme.LogStream.categoryColors[line.category] ?? Theme.Palette.textWhite
            let connector = threadConnectorGlyph(at: i)

            attributed.append(NSAttributedString(string: line.timestamp + " ", attributes: timestampAttrs))

            // Threading gutter glyph + category tag, both in the category's color so the
            // visual run reads as one cohesive thread.
            let threadAttrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: categoryColor,
                .paragraphStyle: paragraph
            ]
            attributed.append(NSAttributedString(string: "\(connector) \(line.category) ", attributes: threadAttrs))

            // Severity glyph + body, both tinted by severity so warn/error rows pop visually.
            let bodyAttrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: line.level.color,
                .paragraphStyle: paragraph
            ]
            attributed.append(NSAttributedString(string: "\(line.level.glyph) \(line.body)\n", attributes: bodyAttrs))
        }

        let microID = String(format: "0x%04X", abs(ObjectIdentifier(self).hashValue) & 0xFFFF)
        let microAttrs: [NSAttributedString.Key: Any] = [
            .font: Theme.Font.body(size: Theme.Font.microReadoutSize),
            .foregroundColor: Theme.Palette.textMicroReadout,
            .paragraphStyle: { let p = NSMutableParagraphStyle(); p.alignment = .right; return p }()
        ]
        attributed.append(NSAttributedString(string: "\n\(microID)", attributes: microAttrs))

        textTexture = context.textRasterizer.rasterize(
            attributed,
            maxSize: CGSize(width: widthPts, height: heightPts),
            scale: CGFloat(context.scaleFactor)
        )
    }

    func encode(into encoder: MTLRenderCommandEncoder, context: FrameContext) {
        guard let texture = textTexture else { return }
        var uniforms = Uniforms(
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
        encoder.setVertexBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 0)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 0)
        encoder.setFragmentTexture(texture, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
    }
}
