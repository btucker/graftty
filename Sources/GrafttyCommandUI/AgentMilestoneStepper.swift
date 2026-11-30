import SwiftUI
import GrafttyProtocol

/// Shared light/dark color tokens for milestone steppers, popouts, and worktree diff pills.
enum AgentMilestonePalette {
    static func green(isDark: Bool) -> Color {
        isDark ? Color(red: 0.60, green: 0.76, blue: 0.47) : Color(red: 0.14, green: 0.50, blue: 0.22)
    }
    static func red(isDark: Bool) -> Color {
        isDark ? Color(red: 0.88, green: 0.42, blue: 0.46) : Color(red: 0.74, green: 0.16, blue: 0.20)
    }
    static func purple(isDark: Bool) -> Color {
        isDark ? Color(red: 0.76, green: 0.59, blue: 0.85) : Color(red: 0.48, green: 0.24, blue: 0.62)
    }
    static func orange(isDark: Bool) -> Color {
        isDark ? Color(red: 1.0, green: 0.67, blue: 0.31) : Color(red: 0.72, green: 0.36, blue: 0.0)
    }
    static func teal(isDark: Bool) -> Color {
        isDark ? Color(red: 0.38, green: 0.89, blue: 0.99) : Color(red: 0.02, green: 0.42, blue: 0.52)
    }
}

/// Editorial vertical Milestone Stepper with proportional green/red diff meters (LAYOUT-2.279).
public struct AgentMilestoneStepper: View {
    let milestones: [AgentMilestone]
    let foreground: Color
    let background: Color
    let onSelect: ((AgentMilestone) -> Void)?
    let onHover: ((AgentMilestone?) -> Void)?
    @State private var expanded = false
    @State private var hoveredID: String?
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(milestones: [AgentMilestone], foreground: Color, background: Color,
                onSelect: ((AgentMilestone) -> Void)? = nil,
                onHover: ((AgentMilestone?) -> Void)? = nil) {
        self.milestones = milestones; self.foreground = foreground; self.background = background
        self.onSelect = onSelect; self.onHover = onHover
    }

    private var isDark: Bool { colorScheme == .dark }
    private var green: Color { AgentMilestonePalette.green(isDark: isDark) }
    private var red: Color { AgentMilestonePalette.red(isDark: isDark) }
    private var purple: Color { AgentMilestonePalette.purple(isDark: isDark) }
    private var orange: Color { AgentMilestonePalette.orange(isDark: isDark) }
    private var blue: Color { AgentStatusDot.working(isDark: isDark) }
    private var teal: Color { AgentMilestonePalette.teal(isDark: isDark) }

    public var body: some View {
        let windowed = AgentMilestoneWindow.visible(milestones, expanded: expanded)
        let maxChurn = milestones.map(\.totalChurn).max() ?? 0
        if !windowed.shown.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                if windowed.hidden > 0 || (expanded && milestones.count > AgentMilestoneWindow.defaultVisibleCount) {
                    earlierButton(hidden: windowed.hidden, total: milestones.count)
                }
                ForEach(windowed.shown) { step in
                    stepRow(step, maxChurn: maxChurn, isCurrent: step.id == milestones.last?.id)
                }
            }
            .padding(.leading, 16)
            .overlay(alignment: .leading) {
                foreground.opacity(0.14)
                    .frame(width: 1.5)
                    .padding(.leading, 4.5)
                    .padding(.vertical, 7)
                    .allowsHitTesting(false)
            }
            .padding(.top, 7)
            .overlay(alignment: .top) {
                foreground.opacity(0.06).frame(height: 1)
            }
        }
    }

    private func earlierButton(hidden: Int, total: Int) -> some View {
        Button {
            withAnimation(reduceMotion ? nil : .snappy(duration: 0.18)) { expanded.toggle() }
        } label: {
            HStack(spacing: 4) {
                Text(expanded ? "Show fewer" : "+ \(hidden) earlier")
                    .font(.system(size: 10, weight: .medium))
                Spacer(minLength: 0)
                Image(systemName: expanded ? "chevron.up" : "chevron.down")
                    .font(.system(size: 8.5, weight: .semibold))
            }
            .foregroundStyle(expanded ? teal : foreground.opacity(0.45))
            #if os(iOS)
            .frame(minHeight: 28)
            #endif
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .overlay(alignment: .leading) {
            Circle()
                .fill(background)
                .overlay { Circle().strokeBorder(foreground.opacity(0.32), style: StrokeStyle(lineWidth: 1.2, dash: [2, 1.5])) }
                .frame(width: 7, height: 7)
                .offset(x: -14.5)
                .allowsHitTesting(false)
        }
        .accessibilityLabel(expanded ? "Show fewer milestones" : "Show \(hidden) earlier milestones of \(total)")
    }

    private func stepRow(_ step: AgentMilestone, maxChurn: Int, isCurrent: Bool) -> some View {
        let isHovered = hoveredID == step.id
        let loneAge = Self.loneAge(step)
        let rowContent = VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(step.title)
                    .font(.system(size: isCurrent ? 12 : 11, weight: isCurrent ? .medium : .regular))
                    .foregroundStyle(titleColor(for: step.kind, isCurrent: isCurrent))
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                if let loneAge {
                    Spacer(minLength: 0)
                    Text(loneAge).font(.system(size: 9.5)).monospacedDigit()
                        .foregroundStyle(foreground.opacity(0.42)).fixedSize()
                }
            }
            if loneAge == nil { metaLine(step, maxChurn: maxChurn) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, isHovered ? 5 : 0)
        .padding(.vertical, isHovered ? 3 : 0)
        .background {
            if isHovered {
                RoundedRectangle(cornerRadius: 4, style: .continuous).fill(foreground.opacity(0.08))
            }
        }
        .padding(.horizontal, isHovered ? -5 : 0)
        .padding(.vertical, isHovered ? -3 : 0)
        .contentShape(Rectangle())
        .overlay(alignment: .topLeading) {
            nodeView(for: step.kind)
                .offset(x: -16, y: 3)
                .allowsHitTesting(false)
        }

        return Group {
            if let onSelect {
                Button { onSelect(step) } label: { rowContent }.buttonStyle(.plain)
            } else {
                rowContent
            }
        }
        #if os(macOS)
        .onHover { hovering in
            if hovering {
                hoveredID = step.id
                onHover?(step)
            } else if hoveredID == step.id {
                hoveredID = nil
                onHover?(nil)
            }
        }
        #endif
    }

    @ViewBuilder
    private func metaLine(_ step: AgentMilestone, maxChurn: Int) -> some View {
        let age = step.timestamp.flatMap { ScrollbackMapEntry.relativeAge(since: $0, at: .now) }
        let statusCue: (String, Color)? = switch step.kind {
        case .liveWorking: ("working", blue)
        case .liveAsking: ("asking you", orange)
        case .forge(let failed, let pending):
            failed ? ("checks failed", red) : (pending ? ("CI running", blue) : nil)
        default: nil
        }
        let bar = step.hasDiff
            ? AgentMilestoneDiffBar.fractions(insertions: step.insertions ?? 0, deletions: step.deletions ?? 0, maxChurn: maxChurn)
            : nil
        let diffText = AgentMilestoneDiffBar.formatted(insertions: step.insertions ?? 0, deletions: step.deletions ?? 0)
        let showsNoDiff = !step.hasDiff && step.kind == .research && step.insertions == 0 && step.deletions == 0

        if statusCue != nil || age != nil || bar != nil || step.forgeLabel != nil || showsNoDiff {
            HStack(spacing: 5) {
                if let cue = statusCue {
                    Text(cue.0).fontWeight(.semibold).foregroundStyle(cue.1)
                } else if let age {
                    Text(age).monospacedDigit()
                }
                if let bar, let diffText {
                    diffMeter(fill: bar.fill, greenRatio: bar.greenRatio)
                    HStack(spacing: 3) {
                        Text("+\(AgentMilestoneDiffBar.compact(step.insertions ?? 0))").foregroundStyle(green)
                        Text("-\(AgentMilestoneDiffBar.compact(step.deletions ?? 0))").foregroundStyle(red)
                        if step.isLiveDiff { Text("live").foregroundStyle(foreground.opacity(0.45)) }
                    }
                    .font(.system(size: 9.5, design: .monospaced))
                    .accessibilityLabel(diffText)
                } else if let forgeLabel = step.forgeLabel {
                    Text(forgeLabel).font(.system(size: 9.5, design: .monospaced))
                } else if showsNoDiff {
                    Text("· no diff")
                }
            }
            .font(.system(size: 9.5))
            .foregroundStyle(foreground.opacity(0.42))
            .lineLimit(1)
        }
    }

    private func diffMeter(fill: CGFloat, greenRatio: CGFloat) -> some View {
        let totalWidth: CGFloat = 28
        let filledWidth = max(3, (totalWidth * fill).rounded())
        let greenWidth = (filledWidth * greenRatio).rounded()
        let redWidth = max(0, filledWidth - greenWidth)
        return HStack(spacing: greenWidth > 0 && redWidth > 0 ? 1 : 0) {
            if greenWidth > 0 { Rectangle().fill(green).frame(width: greenWidth, height: 4) }
            if redWidth > 0 { Rectangle().fill(red).frame(width: redWidth, height: 4) }
            Spacer(minLength: 0)
        }
        .frame(width: totalWidth, height: 4)
        .background(foreground.opacity(0.08))
        .clipShape(RoundedRectangle(cornerRadius: 2, style: .continuous))
        .accessibilityHidden(true)
    }

    @ViewBuilder
    private func nodeView(for kind: AgentMilestone.Kind) -> some View {
        switch kind {
        case .code:
            ringNode(stroke: green, fill: green.opacity(0.24))
        case .research:
            ringNode(stroke: purple, fill: background)
        case .prompt:
            ringNode(stroke: orange, fill: orange.opacity(0.22))
        case .forge(let failed, let pending):
            if failed { ringNode(stroke: red, fill: red.opacity(0.26)) }
            else if pending { ringNode(stroke: blue, fill: blue.opacity(0.24)) }
            else { ringNode(stroke: green, fill: green.opacity(0.22)) }
        case .liveWorking:
            ZStack {
                AgentStatusPulse(reduceMotion: reduceMotion) { opacity in
                    Circle().fill(blue.opacity(0.32 * opacity)).frame(width: 14, height: 14)
                }
                Circle().fill(blue).frame(width: 9, height: 9)
            }
            .frame(width: 10, height: 10)
        case .liveAsking:
            ZStack {
                Circle().fill(orange.opacity(0.30)).frame(width: 14, height: 14)
                Circle().fill(orange).frame(width: 9, height: 9)
            }
            .frame(width: 10, height: 10)
        case .idleComplete:
            Circle().fill(green).frame(width: 9, height: 9).frame(width: 10, height: 10)
        }
    }

    private func ringNode(stroke: Color, fill: Color) -> some View {
        Circle().fill(fill)
            .overlay { Circle().strokeBorder(stroke, lineWidth: 1.5) }
            .frame(width: 10, height: 10)
    }

    /// The current step is the one line a glance should land on; earlier steps recede.
    private func titleColor(for kind: AgentMilestone.Kind, isCurrent: Bool) -> Color {
        if case .forge(true, _) = kind { return red }
        return isCurrent ? foreground : foreground.opacity(0.58)
    }

    /// A step whose only detail is its age shows that age beside its title.
    static func loneAge(_ step: AgentMilestone, at now: Date = .now) -> String? {
        switch step.kind {
        case .liveWorking, .liveAsking, .forge: return nil
        case .code, .research, .prompt, .idleComplete: break
        }
        guard !step.hasDiff, step.forgeLabel == nil,
              !(step.kind == .research && step.insertions == 0 && step.deletions == 0) else { return nil }
        return step.timestamp.flatMap { ScrollbackMapEntry.relativeAge(since: $0, at: now) }
    }
}

/// Desktop hover popout for a milestone, spilling over the stage (LAYOUT-2.280).
public struct AgentMilestonePopout: View {
    let milestone: AgentMilestone
    let canJump: Bool
    let foreground: Color
    let background: Color
    @Environment(\.colorScheme) private var colorScheme

    public init(milestone: AgentMilestone, canJump: Bool, foreground: Color, background: Color) {
        self.milestone = milestone; self.canJump = canJump
        self.foreground = foreground; self.background = background
    }

    private var isDark: Bool { colorScheme == .dark }
    private var green: Color { AgentMilestonePalette.green(isDark: isDark) }
    private var red: Color { AgentMilestonePalette.red(isDark: isDark) }
    private var teal: Color { AgentMilestonePalette.teal(isDark: isDark) }

    public var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Text(kicker.0).font(.system(size: 10.5, weight: .semibold)).foregroundStyle(kicker.1)
                Spacer(minLength: 4)
                if let ts = milestone.timestamp, let age = ScrollbackMapEntry.relativeAge(since: ts, at: .now) {
                    Text(age == "now" ? "just now" : "\(age) ago")
                        .font(.system(size: 10)).foregroundStyle(foreground.opacity(0.45))
                }
            }
            Text(milestone.title).font(.system(size: 12.5, weight: .semibold))
                .fixedSize(horizontal: false, vertical: true)
            if let detail = milestone.detail, !detail.isEmpty {
                Text(detail).font(.system(size: 11.5)).foregroundStyle(foreground.opacity(0.82))
                    .lineLimit(6).fixedSize(horizontal: false, vertical: true)
            }
            if milestone.hasDiff {
                HStack(spacing: 6) {
                    Text("+\(milestone.insertions ?? 0)").foregroundStyle(green)
                    Text("-\(milestone.deletions ?? 0)").foregroundStyle(red)
                    if let files = milestone.filesChanged, files > 0 {
                        Text("· \(files) \(files == 1 ? "file" : "files")").foregroundStyle(foreground.opacity(0.55))
                    }
                    if milestone.isLiveDiff {
                        Text("· uncommitted").foregroundStyle(foreground.opacity(0.55))
                    }
                }
                .font(.system(size: 10.5, design: .monospaced))
                .padding(.horizontal, 7).padding(.vertical, 4)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(foreground.opacity(0.06), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
            }
            if canJump {
                Text("Click milestone to jump in scrollback →")
                    .font(.system(size: 10)).foregroundStyle(teal)
            }
        }
        .foregroundStyle(foreground)
        .padding(.horizontal, 10).padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(background, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay { RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(foreground.opacity(0.24)) }
        .shadow(color: .black.opacity(0.38), radius: 10, y: 3)
        .allowsHitTesting(false)
    }

    private var kicker: (String, Color) {
        switch milestone.kind {
        case .forge(let failed, let pending):
            let prefix = milestone.forgeLabel.map { "\($0) · " } ?? ""
            if failed { return ("\(prefix)Checks failed", red) }
            if pending { return ("\(prefix)CI running", AgentStatusDot.working(isDark: isDark)) }
            return ("\(prefix)Pull request", green)
        case .code: return (milestone.forgeLabel ?? "Code milestone", green)
        case .research: return ("Milestone · no diff", foreground.opacity(0.65))
        case .prompt: return ("Your prompt", Color(red: 1.0, green: 0.67, blue: 0.31))
        case .liveWorking: return ("Working now", AgentStatusDot.working(isDark: isDark))
        case .liveAsking: return ("Asking you", Color(red: 1.0, green: 0.67, blue: 0.31))
        case .idleComplete: return ("Latest status", green)
        }
    }
}
