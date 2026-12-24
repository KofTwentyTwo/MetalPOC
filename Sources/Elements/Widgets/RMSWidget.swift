import Metal
import AppKit
import CoreText
import simd
import AVFoundation
import CoreAudio
import os

/// Two-channel RMS audio level meter — one bar for MIC (input), one for OUT (speakers).
///
/// The bars use a fixed-color tri-zone gradient (green / yellow / red) so the visual
/// reads "loud" or "clipping" at a glance. A peak-hold tick rides above each bar and
/// decays slowly so transient spikes stay visible long enough to read.
///
/// Levels are currently mocked with envelopes shaped to look like real audio activity:
///   - MIC: probabilistic speech-style bursts (random attack + exponential decay).
///   - OUT: continuous low-frequency wander plus a bass-beat sinusoid.
/// To wire to real data, replace the mock generation in `update(_:)` with values from
/// `AVAudioEngine` (mic) or a system-audio tap (speakers) — the rendering pipeline is
/// data-source agnostic.
final class RMSWidget: FramedHUDWidget {
    var origin: SIMD2<Float> = Theme.Layout.rms.origin
    var size:   SIMD2<Float> = Theme.Layout.rms.size
    var revealDelay: Float = Theme.Reveal.rms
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

    private struct Channel {
        let label: String
        var rms: Float = 0      // current level, 0..1 (linear)
        var peak: Float = 0     // peak-hold, decays toward rms over time
    }

    private var channels: [Channel] = [
        Channel(label: "MIC"),
        Channel(label: "OUT"),
    ]

    // Mock state — drives the MIC speech-burst envelope (used only as fallback).
    private var micEnvelope: Float = 0
    private var audioStarted = false
    private let audioMonitor = AudioMonitor()

    private var lastChangeTime: Float = -999
    private var textTexture: MTLTexture?

    deinit {
        audioMonitor.stop()
    }

    func update(context: FrameContext) {
        if revealStart < 0 { revealStart = context.time + revealDelay }
        if context.time < revealStart { return }

        // Lazily kick off the audio engine on the first eligible update.
        if !audioStarted {
            audioStarted = true
            audioMonitor.start()
        }

        let dt = context.deltaTime

        // MIC: real value if the engine is running; otherwise fall back to the
        // mock speech-burst envelope so the bar keeps animating.
        if audioMonitor.micActive {
            channels[0].rms = max(0, min(1, audioMonitor.micRMS))
        } else {
            if Float.random(in: 0...1) < dt * Theme.Tick.rmsMicBurstChancePerSec {
                micEnvelope = max(micEnvelope, Float.random(in: 0.35...0.75))
            }
            micEnvelope *= exp(-dt * Theme.Tick.rmsMicBurstDecayPerSec)
            let micWobble = 0.7 + 0.3 * sin(context.time * 8.0)
            channels[0].rms = max(0, min(1, micEnvelope * micWobble))
        }

        // OUT: real value if a process tap is up; otherwise the existing
        // continuous music-like mock envelope. We never use ScreenCaptureKit
        // (would show a screen-recording indicator).
        if audioMonitor.outActive {
            channels[1].rms = max(0, min(1, audioMonitor.outRMS))
        } else {
            let outBase = 0.28 + 0.16 * sin(context.time * 0.7)
            let outBeat = 0.10 * sin(context.time * 2.4)
            let outAccent = 0.06 * sin(context.time * 5.1)
            channels[1].rms = max(0, min(1, outBase + outBeat + outAccent))
        }

        // Peak hold: jumps to current RMS if it's higher, otherwise decays slowly.
        for i in channels.indices {
            channels[i].peak = max(channels[i].rms, channels[i].peak - dt * Theme.Tick.rmsPeakDecayPerSec)
        }

        rebuildText(context: context)
        lastChangeTime = context.time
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
        attributed.append(NSAttributedString(string: "[ RMS ]\n", attributes: titleAttrs))

        let microID = String(format: "0x%04X", abs(ObjectIdentifier(self).hashValue) & 0xFFFF)
        let microAttrs: [NSAttributedString.Key: Any] = [
            .font: Theme.Font.body(size: Theme.Font.microReadoutSize),
            .foregroundColor: Theme.Palette.textMicroReadout,
            .paragraphStyle: { let p = NSMutableParagraphStyle(); p.alignment = .right; return p }()
        ]
        attributed.append(NSAttributedString(string: "\n\(microID)", attributes: microAttrs))

        let channelsCopy = channels

        textTexture = context.textRasterizer.rasterize(
            attributed,
            maxSize: CGSize(width: widthPts, height: heightPts),
            scale: CGFloat(context.scaleFactor)
        ) { ctx, size in
            let inset = max(4, min(40, min(size.width, size.height) * 0.10))
            let titleHeight: CGFloat = 22
            // Reserve some bottom space for the micro-readout.
            let chartTop = inset + titleHeight + 4
            let chartBottom = size.height - inset - 12
            let chartLeft = inset + 4
            let chartRight = size.width - inset - 4
            let chartH = chartBottom - chartTop
            let n = channelsCopy.count
            let rowH = chartH / CGFloat(n)

            let labelFont = Theme.Font.body(size: 9)
            let dbFont    = Theme.Font.body(size: 8)
            let labelW: CGFloat = 26       // left column for "MIC" / "OUT"
            let dbW:    CGFloat = 36       // right column for "-23 dB"

            for (i, ch) in channelsCopy.enumerated() {
                let rowY = chartTop + CGFloat(i) * rowH
                let rowMidY = rowY + rowH / 2

                // Label (left)
                Self.drawText(ch.label,
                              at: CGPoint(x: chartLeft + labelW / 2, y: rowMidY),
                              font: labelFont,
                              color: NSColor(white: 1.0, alpha: 0.85),
                              in: ctx)

                // Bar geometry
                let barX = chartLeft + labelW + 4
                let barRight = chartRight - dbW - 4
                let barW = max(8, barRight - barX)
                let barH: CGFloat = max(4, min(8, rowH * 0.45))
                let barY = rowMidY - barH / 2
                let barRect = CGRect(x: barX, y: barY, width: barW, height: barH)

                // Track (unfilled background)
                ctx.setFillColor(NSColor(white: 1.0, alpha: 0.08).cgColor)
                ctx.fill(barRect)

                // Filled portion — split into safe/warn/danger zones so the colour
                // changes as the bar fills past each threshold.
                let safeMax = 0.60 as CGFloat
                let warnMax = 0.85 as CGFloat
                let lvl     = CGFloat(min(max(ch.rms, 0), 1))
                let safeColor   = NSColor(red: 0.40, green: 1.00, blue: 0.55, alpha: 1.0)
                let warnColor   = NSColor(red: 1.00, green: 0.85, blue: 0.30, alpha: 1.0)
                let dangerColor = NSColor(red: 1.00, green: 0.42, blue: 0.42, alpha: 1.0)

                func fillZone(from a: CGFloat, to b: CGFloat, color: NSColor) {
                    let segLo = max(a, 0)
                    let segHi = min(b, lvl)
                    guard segHi > segLo else { return }
                    let segRect = CGRect(x: barX + barW * segLo, y: barY,
                                          width: barW * (segHi - segLo), height: barH)
                    ctx.setFillColor(color.cgColor)
                    ctx.fill(segRect)
                }
                fillZone(from: 0,       to: safeMax, color: safeColor)
                fillZone(from: safeMax, to: warnMax, color: warnColor)
                fillZone(from: warnMax, to: 1.0,     color: dangerColor)

                // Zone boundary ticks (thin lines on the track itself)
                ctx.setStrokeColor(NSColor(white: 1.0, alpha: 0.18).cgColor)
                ctx.setLineWidth(0.5)
                for boundary in [safeMax, warnMax] {
                    let bx = barX + barW * boundary
                    ctx.beginPath()
                    ctx.move(to: CGPoint(x: bx, y: barY - 1))
                    ctx.addLine(to: CGPoint(x: bx, y: barY + barH + 1))
                    ctx.strokePath()
                }

                // Peak-hold marker — vertical tick at the recent peak position.
                let peakLvl = CGFloat(min(max(ch.peak, 0), 1))
                let peakX = barX + barW * peakLvl
                let peakColor: NSColor = peakLvl >= warnMax ? dangerColor
                    : (peakLvl >= safeMax ? warnColor : NSColor.white)
                ctx.setStrokeColor(peakColor.withAlphaComponent(0.95).cgColor)
                ctx.setLineWidth(1.2)
                ctx.beginPath()
                ctx.move(to: CGPoint(x: peakX, y: barY - 2))
                ctx.addLine(to: CGPoint(x: peakX, y: barY + barH + 2))
                ctx.strokePath()

                // Subtle outline
                ctx.setStrokeColor(NSColor(white: 1.0, alpha: 0.20).cgColor)
                ctx.setLineWidth(0.5)
                ctx.stroke(barRect)

                // dBFS readout (right)
                let dbValue: Float = 20.0 * log10f(max(ch.rms, 1e-4))
                let dbStr = ch.rms < 1e-3 ? "—∞ dB" : String(format: "%+.0f dB", dbValue)
                Self.drawText(dbStr,
                              at: CGPoint(x: barRight + dbW / 2 + 2, y: rowMidY),
                              font: dbFont,
                              color: NSColor(white: 1.0, alpha: 0.75),
                              in: ctx)
            }
        }
    }

    /// Draw a single CT line centered on `point`, flipping the local CTM so glyphs
    /// render upright inside the rasterizer's Y-down overlay context.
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

// MARK: - AudioMonitor

/// Captures real microphone level via `AVAudioEngine` and (on macOS 14.4+)
/// attempts to tap the default-output mix via `CATapDescription` /
/// `AudioHardwareCreateProcessTap`. Falls back gracefully — when either path
/// is unavailable the widget keeps using its mock envelopes. Read access is
/// lock-protected; audio callbacks run on a CoreAudio thread.
fileprivate final class AudioMonitor {
    private let log = OSLog(subsystem: "MetalPOC", category: "AudioMonitor")
    private let lock = NSLock()

    // MARK: MIC
    private var engine: AVAudioEngine?
    private var _micRMS: Float = 0
    private var _micActive: Bool = false

    var micRMS: Float {
        lock.lock(); defer { lock.unlock() }
        return _micRMS
    }
    var micActive: Bool {
        lock.lock(); defer { lock.unlock() }
        return _micActive
    }

    // MARK: OUT (system output tap — best-effort)
    private var _outRMS: Float = 0
    private var _outActive: Bool = false

    var outRMS: Float {
        lock.lock(); defer { lock.unlock() }
        return _outRMS
    }
    var outActive: Bool {
        lock.lock(); defer { lock.unlock() }
        return _outActive
    }

    func start() {
        startMic()
        // Output tap intentionally not attempted: the public CATapDescription
        // API surface is not available everywhere and any false path here
        // would risk a recording indicator. The mock envelope remains so the
        // OUT bar still animates. (Wire up via AudioHardwareCreateProcessTap
        // when the project is ready to lock to macOS 14.4+ SDK + entitlements.)
        // _outActive stays false.
    }

    func stop() {
        if let e = engine {
            e.inputNode.removeTap(onBus: 0)
            e.stop()
        }
        engine = nil
        lock.lock(); _micActive = false; _outActive = false; lock.unlock()
    }

    private func startMic() {
        let e = AVAudioEngine()
        engine = e
        let input = e.inputNode
        let fmt = input.outputFormat(forBus: 0)
        guard fmt.sampleRate > 0, fmt.channelCount > 0 else {
            os_log("MIC: input has no valid format; using mock envelope", log: log, type: .info)
            return
        }
        input.installTap(onBus: 0, bufferSize: 1024, format: fmt) { [weak self] buffer, _ in
            guard let self = self else { return }
            guard let channelData = buffer.floatChannelData else { return }
            let frameCount = Int(buffer.frameLength)
            let chCount = Int(buffer.format.channelCount)
            if frameCount == 0 || chCount == 0 { return }
            var sumSquares: Float = 0
            var totalSamples = 0
            for c in 0..<chCount {
                let ptr = channelData[c]
                var s: Float = 0
                for f in 0..<frameCount {
                    let v = ptr[f]
                    s += v * v
                }
                sumSquares += s
                totalSamples += frameCount
            }
            let rms = sqrtf(sumSquares / Float(max(totalSamples, 1)))
            // Scale: most spoken levels sit around 0.02–0.2 linear amplitude.
            // Apply a soft compander so visible motion happens at low levels
            // but the bar still maps headroom.
            let scaled = min(1.0, sqrtf(rms) * 1.6)
            self.lock.lock()
            self._micRMS = scaled
            self.lock.unlock()
        }
        do {
            try e.start()
            lock.lock(); _micActive = true; lock.unlock()
            os_log("MIC: AVAudioEngine started (sample rate %{public}f, channels %{public}u)",
                   log: log, type: .info, fmt.sampleRate, fmt.channelCount)
        } catch {
            os_log("MIC: engine.start() failed — using mock envelope: %{public}@",
                   log: log, type: .error, String(describing: error))
            engine = nil
        }
    }
}
