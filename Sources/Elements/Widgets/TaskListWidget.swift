import Metal
import AppKit
import simd

final class TaskListWidget: FramedHUDWidget {
    var origin: SIMD2<Float> = Theme.Layout.taskList.origin
    var size:   SIMD2<Float> = Theme.Layout.taskList.size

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

    private enum Status: String {
        case pending = "PENDING"
        case active  = "ACTIVE"
        case blocked = "BLOCKED"
        case done    = "DONE"

        var color: NSColor {
            switch self {
            case .done:    return Theme.Palette.textTaskDone
            case .active:  return Theme.Palette.textTaskActive
            case .blocked: return Theme.Palette.textTaskBlocked
            case .pending: return Theme.Palette.textWhite
            }
        }
        var dot: String {
            switch self {
            case .done:    return "●"
            case .active:  return "◉"
            case .blocked: return "◍"
            case .pending: return "○"
            }
        }
    }

    private struct Subitem {
        var title: String
    }

    private struct Task {
        var title: String
        var status: Status
        var progress: Float
        var subitems: [Subitem]
    }

    private var tasks: [Task] = [
        Task(title: "Wire renderer pipeline state",  status: .done,    progress: 1.0,
             subitems: [Subitem(title: "Vertex descriptor"),
                        Subitem(title: "Fragment shader")]),
        Task(title: "Compose orb shader",            status: .done,    progress: 1.0,
             subitems: [Subitem(title: "SDF core"),
                        Subitem(title: "Animated swirl")]),
        Task(title: "Implement widget pipeline",     status: .done,    progress: 1.0,
             subitems: [Subitem(title: "Quad geometry"),
                        Subitem(title: "Frame SDF")]),
        Task(title: "Build log widget",              status: .active,  progress: 0.62,
             subitems: [Subitem(title: "Color-coded levels"),
                        Subitem(title: "Implement threading"),
                        Subitem(title: "Severity icons")]),
        Task(title: "Wire schedule countdown",       status: .pending, progress: 0.0,
             subitems: [Subitem(title: "Tick formatter"),
                        Subitem(title: "Flash on fire")]),
        Task(title: "Spectrum bars FFT mock",        status: .pending, progress: 0.0,
             subitems: [Subitem(title: "Audio capture"),
                        Subitem(title: "Bar smoothing")]),
        Task(title: "Status ticker scrolling logic", status: .blocked, progress: 0.0,
             subitems: [Subitem(title: "Sub-pixel scroll"),
                        Subitem(title: "Wrap-around")]),
        Task(title: "Visual acceptance test pass",   status: .pending, progress: 0.0,
             subitems: [Subitem(title: "Layout proof"),
                        Subitem(title: "Color audit"),
                        Subitem(title: "Motion review")]),
    ]

    var revealDelay: Float = 0
    private var revealStart: Float = -1

    private var timeSinceFlip: Float = 0
    private let flipInterval: Float = Theme.Tick.taskShuffleIntervalSec
    private var lastChangeTime: Float = -999
    private var textTexture: MTLTexture?
    private var textDirty = true
    private var lastRenderedSecondTick: Int = -1

    func update(context: FrameContext) {
        if revealStart < 0 { revealStart = context.time + revealDelay }
        if context.time < revealStart { return }
        timeSinceFlip += context.deltaTime
        if timeSinceFlip >= flipInterval {
            timeSinceFlip = 0
            shuffleStatus()
            textDirty = true
        }
        // Progress animates continuously on the active task.
        if let activeIdx = tasks.firstIndex(where: { $0.status == .active }) {
            tasks[activeIdx].progress = min(1.0, tasks[activeIdx].progress + context.deltaTime * Theme.Tick.taskActiveProgressPerSec)
            if tasks[activeIdx].progress >= 1.0 {
                tasks[activeIdx].status = .done
                if let nextIdx = tasks.firstIndex(where: { $0.status == .pending }) {
                    tasks[nextIdx].status = .active
                    tasks[nextIdx].progress = 0
                }
                textDirty = true
            }
            // Always redraw progress at 4 Hz to keep the percentage feeling alive.
            if Int(context.time * 4) != lastRenderedSecondTick {
                lastRenderedSecondTick = Int(context.time * 4)
                textDirty = true
            }
        }
        if textDirty {
            rebuildText(context: context)
            lastChangeTime = context.time
            textDirty = false
        }
    }

    private func shuffleStatus() {
        // 50% chance: revive a DONE task back to PENDING
        if Bool.random() {
            if let doneIdx = tasks.indices.filter({ tasks[$0].status == .done }).randomElement() {
                tasks[doneIdx].status = .pending
                tasks[doneIdx].progress = 0
            }
        }
        // PENDING↔BLOCKED swap
        guard let pending = tasks.indices.filter({ tasks[$0].status == .pending }).randomElement(),
              let blocked = tasks.indices.filter({ tasks[$0].status == .blocked }).randomElement() else { return }
        if Bool.random() {
            tasks[blocked].status = .pending
            tasks[pending].status = .blocked
        }
    }

    /// Compute display statuses for a task's subitems from the parent task's progress.
    /// For ACTIVE tasks, subitems "complete" in order as progress fills; for non-active tasks
    /// they all reflect the parent's state (done/pending) so the visual stays coherent.
    private func subitemStatuses(_ subitems: [Subitem], parent: Task) -> [(Subitem, Status)] {
        guard !subitems.isEmpty else { return [] }
        let n = subitems.count
        return subitems.enumerated().map { idx, sub in
            let lo = Float(idx) / Float(n)
            let hi = Float(idx + 1) / Float(n)
            let status: Status
            switch parent.status {
            case .done:                status = .done
            case .pending, .blocked:   status = .pending
            case .active:
                if parent.progress >= hi      { status = .done }
                else if parent.progress >= lo { status = .active }
                else                          { status = .pending }
            }
            return (sub, status)
        }
    }

    private func rebuildText(context: FrameContext) {
        let widthPts  = CGFloat(size.x) * CGFloat(context.resolution.x) / CGFloat(context.scaleFactor)
        let heightPts = CGFloat(size.y) * CGFloat(context.resolution.y) / CGFloat(context.scaleFactor)

        let font    = Theme.Font.body(size: Theme.Font.taskBodySize)
        let subFont = Theme.Font.body(size: Theme.TaskList.subitemFontSize)
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 3
        let subParagraph = NSMutableParagraphStyle()
        subParagraph.lineSpacing = 1

        let attributed = NSMutableAttributedString()
        let header: [NSAttributedString.Key: Any] = [
            .font: Theme.Font.title(size: Theme.Font.widgetTitleSize),
            .foregroundColor: Theme.Palette.textWhite,
            .paragraphStyle: paragraph
        ]
        attributed.append(NSAttributedString(string: "[ OPEN TASKS ]\n", attributes: header))

        // Track which text-line index holds the active task's main row, so the extraDraw
        // overlay can position the progress bar on the pseudo-line right after it.
        // Line indices count rows AFTER the title; the bar pseudo-line sits at
        // (activeMainLineIndex + 1).
        var activeMainLineIndex: Int? = nil
        var activeProgress: Float = 0
        var cursorLine: Int = 0  // 0-indexed line counter for tracking active position

        for task in tasks {
            // Main task line
            let color = task.status.color
            let tag = "[\(task.status.rawValue)]".padding(toLength: 9, withPad: " ", startingAt: 0)
            let attrs: [NSAttributedString.Key: Any] = [
                .font: font, .foregroundColor: color, .paragraphStyle: paragraph
            ]
            attributed.append(NSAttributedString(string: "\(task.status.dot) \(tag)  \(task.title)\n", attributes: attrs))

            if task.status == .active {
                activeMainLineIndex = cursorLine
                activeProgress = task.progress
            }
            cursorLine += 1

            // Active task gets a bar pseudo-line (right-aligned percent) + subitems.
            if task.status == .active {
                // Right-align the percent via a tab stop near the widget's right edge.
                let p = NSMutableParagraphStyle()
                p.lineSpacing = 3
                let inset = max(4, min(40, min(widthPts, heightPts) * 0.10))
                // Tab-stop location is measured from the paragraph's left margin (text frame
                // left edge, already inset). Use frame width minus a small right margin so
                // the percent stays on the same line as the tab and doesn't wrap.
                let rightTabX = max(40, widthPts - 2 * inset - 4)
                p.tabStops = [NSTextTab(textAlignment: .right, location: rightTabX)]
                let barLineAttrs: [NSAttributedString.Key: Any] = [
                    .font: font, .foregroundColor: color, .paragraphStyle: p
                ]
                let percent = String(format: "%3d%%", Int(task.progress * 100))
                attributed.append(NSAttributedString(string: "\t\(percent)\n", attributes: barLineAttrs))
                cursorLine += 1

                // Subitems (computed status from progress).
                let subRows = subitemStatuses(task.subitems, parent: task).prefix(Theme.TaskList.maxSubitemsShown)
                for (sub, subStatus) in subRows {
                    let subAttrs: [NSAttributedString.Key: Any] = [
                        .font: subFont, .foregroundColor: subStatus.color, .paragraphStyle: subParagraph
                    ]
                    let line = "\(Theme.TaskList.subitemIndent)\(subStatus.dot) \(sub.title)\n"
                    attributed.append(NSAttributedString(string: line, attributes: subAttrs))
                    cursorLine += 1
                }
            }
        }

        let microID = String(format: "0x%04X", abs(ObjectIdentifier(self).hashValue) & 0xFFFF)
        let microAttrs: [NSAttributedString.Key: Any] = [
            .font: Theme.Font.body(size: Theme.Font.microReadoutSize),
            .foregroundColor: Theme.Palette.textMicroReadout,
            .paragraphStyle: { let p = NSMutableParagraphStyle(); p.alignment = .right; return p }()
        ]
        attributed.append(NSAttributedString(string: "\n\(microID)", attributes: microAttrs))

        // Capture for the closure (avoid retaining self).
        let activeLineIdx = activeMainLineIndex
        let activeProg = activeProgress
        let activeColor = NSColor(
            // Use the same green as Theme.Palette.textTaskActive for the bar fill.
            red:   0.60, green: 1.0, blue: 0.80, alpha: 1.0
        )

        textTexture = context.textRasterizer.rasterize(
            attributed,
            maxSize: CGSize(width: widthPts, height: heightPts),
            scale: CGFloat(context.scaleFactor)
        ) { ctx, size in
            guard let mainIdx = activeLineIdx else { return }

            let titleHeight = Theme.TaskList.approxTitleHeight
            let lineHeight  = Theme.TaskList.approxLineHeight
            let barHeight   = Theme.TaskList.progressBarHeight
            let leftInset   = max(4, min(40, min(size.width, size.height) * 0.10))

            // Bar lives on the pseudo-line right after the active task's main row.
            // Y is measured DOWN from the top of the widget bitmap; the text frame is inset
            // by `leftInset` on the top edge, so add it here to land on the bar pseudo-line
            // rather than floating above the title.
            let barLineTopY = leftInset + titleHeight + CGFloat(mainIdx + 1) * lineHeight
            let barY = barLineTopY + Theme.TaskList.progressBarRowOffsetY

            let barX = leftInset + Theme.TaskList.progressBarLeftInset
            let barW = max(0, size.width - barX - leftInset - Theme.TaskList.progressBarRightInset)
            let barRect = CGRect(x: barX, y: barY, width: barW, height: barHeight)

            // Track (unfilled background)
            ctx.setFillColor(NSColor(white: 1.0, alpha: Theme.TaskList.progressTrackAlpha).cgColor)
            ctx.fill(barRect)

            // Fill portion
            let filledW = max(0, min(barW, barW * CGFloat(activeProg)))
            let fillRect = CGRect(x: barX, y: barY, width: filledW, height: barHeight)
            ctx.setFillColor(activeColor.cgColor)
            ctx.fill(fillRect)

            // Subtle outline
            ctx.setStrokeColor(NSColor(white: 1.0, alpha: Theme.TaskList.progressOutlineAlpha).cgColor)
            ctx.setLineWidth(0.5)
            ctx.stroke(barRect)
        }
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
