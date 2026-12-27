import SwiftUI
import GrafttyProtocol

/// @spec LAYOUT-2.307
/// While the terminal theme is light, the sidebar shall draw its secondary text, card borders and attention labels darker than it does on a dark theme, so they stay readable on a pale background.
public enum AgentSidebarInk {
    /// Secondary text is the theme's foreground at a reduced opacity. A light theme's foreground is
    /// already a mid tone, so there the reduction is roughly halved.
    public static func opacity(_ opacity: Double, isDark: Bool) -> Double {
        isDark ? opacity : min(1, 0.5 + opacity * 0.5)
    }
    /// A card's outline against a column of nearly its own colour.
    public static func border(isOnStage: Bool, isDark: Bool) -> Double {
        isOnStage ? (isDark ? 0.65 : 0.8) : (isDark ? 0.12 : 0.28)
    }
    /// Orange as text: the status dot's orange on dark, a deeper one on light.
    public static func attention(isDark: Bool) -> Color {
        isDark ? AgentStatusDot.asking : AgentMilestonePalette.orange(isDark: false)
    }
}

/// @spec LAYOUT-2.308
/// While the sidebar shows an agent's steps, the application shall colour them as the terminal's scrollback rail colours its marks: the rail's orange for the user's own prompts, the rail's teal for the agent's steps, red for failed checks, and green only for code changes.
enum AgentMilestonePalette {
    static func green(isDark: Bool) -> Color {
        isDark ? Color(red: 0.60, green: 0.76, blue: 0.47) : Color(red: 0.14, green: 0.50, blue: 0.22)
    }
    static func red(isDark: Bool) -> Color {
        isDark ? Color(red: 0.88, green: 0.42, blue: 0.46) : Color(red: 0.74, green: 0.16, blue: 0.20)
    }
    /// The user's side of the conversation, as on the rail.
    static func orange(isDark: Bool) -> Color { ScrollbackMapPalette(scheme: isDark ? .dark : .light).input }
    /// The agent's side of the conversation, as on the rail.
    static func teal(isDark: Bool) -> Color { ScrollbackMapPalette(scheme: isDark ? .dark : .light).peer }
}

/// One milestone's line: its node, title, and age or code-change detail (LAYOUT-2.300).
public struct AgentMilestoneRow: View {
    let step: AgentMilestone
    let maxChurn: Int
    /// The agent's current step is the line a glance should land on; earlier steps recede.
    let isCurrent: Bool
    let foreground: Color
    let background: Color
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(step: AgentMilestone, maxChurn: Int, isCurrent: Bool, foreground: Color, background: Color) {
        self.step = step; self.maxChurn = maxChurn; self.isCurrent = isCurrent
        self.foreground = foreground; self.background = background
    }

    private var isDark: Bool { colorScheme == .dark }
    private var green: Color { AgentMilestonePalette.green(isDark: isDark) }
    private var red: Color { AgentMilestonePalette.red(isDark: isDark) }
    private var teal: Color { AgentMilestonePalette.teal(isDark: isDark) }
    private var orange: Color { AgentMilestonePalette.orange(isDark: isDark) }
    private var blue: Color { AgentStatusDot.working(isDark: isDark) }
    private func ink(_ opacity: Double) -> Double { AgentSidebarInk.opacity(opacity, isDark: colorScheme == .dark) }

    public var body: some View {
        // A step's age moves on by the minute even when nothing else redraws its row.
        TimelineView(.periodic(from: .now, by: 60)) { timeline in row(at: timeline.date) }
    }

    private func row(at now: Date) -> some View {
        let loneAge = Self.loneAge(step, at: now)
        return HStack(alignment: .firstTextBaseline, spacing: 7) {
            node.alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + (isCurrent ? 4.5 : 4) }
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(step.title)
                        .font(.system(size: isCurrent ? 12.5 : 11, weight: isCurrent ? .medium : .regular))
                        .foregroundStyle(titleColor)
                        .lineLimit(isCurrent ? 4 : 2)
                        .fixedSize(horizontal: false, vertical: true)
                    if let loneAge {
                        Spacer(minLength: 0)
                        Text(loneAge).font(.system(size: 9.5)).monospacedDigit()
                            .foregroundStyle(foreground.opacity(ink(0.42))).fixedSize()
                    }
                }
                if loneAge == nil { metaLine(at: now) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var titleColor: Color {
        if case .forge(true, _) = step.kind { return red }
        return isCurrent ? foreground : foreground.opacity(ink(0.58))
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

    @ViewBuilder private func metaLine(at now: Date) -> some View {
        let age = step.timestamp.flatMap { ScrollbackMapEntry.relativeAge(since: $0, at: now) }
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
                        if step.isLiveDiff { Text("live").foregroundStyle(foreground.opacity(ink(0.45))) }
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
            .foregroundStyle(foreground.opacity(ink(0.42)))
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

    @ViewBuilder private var node: some View {
        switch step.kind {
        case .code: ring(stroke: green, fill: green.opacity(0.24))
        case .research: ring(stroke: teal, fill: background)
        case .prompt: ring(stroke: orange, fill: orange.opacity(0.22))
        case .forge(let failed, let pending):
            if failed { ring(stroke: red, fill: red.opacity(0.26)) }
            else if pending { ring(stroke: blue, fill: blue.opacity(0.24)) }
            // A landmark with nothing wrong is neutral, as on the rail; green is for code.
            else { ring(stroke: foreground.opacity(ink(0.5)), fill: background) }
        case .liveWorking:
            ZStack {
                AgentStatusPulse(reduceMotion: reduceMotion) {
                    Circle().fill(blue.opacity(0.32)).frame(width: 14, height: 14)
                }
                Circle().fill(blue).frame(width: 9, height: 9)
            }
            .frame(width: 9, height: 9)
        case .liveAsking:
            ZStack {
                Circle().fill(orange.opacity(0.30)).frame(width: 14, height: 14)
                Circle().fill(orange).frame(width: 9, height: 9)
            }
            .frame(width: 9, height: 9)
        case .idleComplete:
            Circle().fill(green).frame(width: 9, height: 9)
        }
    }

    private func ring(stroke: Color, fill: Color) -> some View {
        Circle().fill(fill)
            .overlay { Circle().strokeBorder(stroke, lineWidth: 1.5) }
            .frame(width: isCurrent ? 9 : 8, height: isCurrent ? 9 : 8)
    }
}

/// The steps before an agent's current one, newest first, on the card that is on stage (LAYOUT-2.302).
public struct AgentMilestoneStepper: View {
    let milestones: [AgentMilestone]
    let foreground: Color
    let background: Color
    let onSelect: ((AgentMilestone) -> Void)?
    let onHover: ((AgentMilestone?) -> Void)?
    @State private var expanded = false
    @State private var hoveredID: String?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    private func ink(_ opacity: Double) -> Double { AgentSidebarInk.opacity(opacity, isDark: colorScheme == .dark) }

    /// `milestones` is the card's whole arc, oldest first; its last step is shown by the card itself.
    public init(milestones: [AgentMilestone], foreground: Color, background: Color,
                onSelect: ((AgentMilestone) -> Void)? = nil,
                onHover: ((AgentMilestone?) -> Void)? = nil) {
        self.milestones = milestones; self.foreground = foreground; self.background = background
        self.onSelect = onSelect; self.onHover = onHover
    }

    public var body: some View {
        let windowed = AgentMilestoneWindow.visible(milestones, expanded: expanded)
        let past = Array(windowed.shown.dropLast().reversed())
        let maxChurn = milestones.map(\.totalChurn).max() ?? 0
        if !past.isEmpty {
            VStack(alignment: .leading, spacing: 5) {
                ForEach(past) { step in row(step, maxChurn: maxChurn) }
                if windowed.hidden > 0 || expanded { earlierButton(hidden: windowed.hidden, total: milestones.count) }
            }
        }
    }

    private func earlierButton(hidden: Int, total: Int) -> some View {
        Button {
            withAnimation(reduceMotion ? nil : .snappy(duration: 0.18)) { expanded.toggle() }
        } label: {
            Text(expanded ? "Show fewer" : "+ \(hidden) earlier")
                .font(.system(size: 10.5))
                .foregroundStyle(foreground.opacity(ink(0.42)))
                .padding(.leading, 15)
                #if os(iOS)
                .frame(minHeight: 28)
                #endif
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(expanded ? "Show fewer milestones" : "Show \(hidden) earlier milestones of \(total)")
    }

    private func row(_ step: AgentMilestone, maxChurn: Int) -> some View {
        let isHovered = hoveredID == step.id
        let content = AgentMilestoneRow(step: step, maxChurn: maxChurn, isCurrent: false,
                                        foreground: foreground, background: background)
            .padding(.horizontal, 5).padding(.vertical, 2)
            .background {
                if isHovered { RoundedRectangle(cornerRadius: 4, style: .continuous).fill(foreground.opacity(0.08)) }
            }
            .padding(.horizontal, -5).padding(.vertical, -2)
            .contentShape(Rectangle())
        return Group {
            if let onSelect {
                Button { onSelect(step) } label: { content }.buttonStyle(.plain)
            } else {
                content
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
        // A row removed under the pointer gets no hover exit, so it clears its own detail.
        .onDisappear {
            guard hoveredID == step.id else { return }
            hoveredID = nil
            onHover?(nil)
        }
        #endif
    }
}

/// Desktop hover popout for a milestone, spilling over the stage (LAYOUT-2.301).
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
    private func ink(_ opacity: Double) -> Double { AgentSidebarInk.opacity(opacity, isDark: colorScheme == .dark) }

    public var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Text(kicker.0).font(.system(size: 10.5, weight: .semibold)).foregroundStyle(kicker.1)
                Spacer(minLength: 4)
                if let ts = milestone.timestamp, let age = ScrollbackMapEntry.relativeAge(since: ts, at: .now) {
                    Text(age == "now" ? "just now" : "\(age) ago")
                        .font(.system(size: 10)).foregroundStyle(foreground.opacity(ink(0.45)))
                }
            }
            Text(agentText: milestone.title).font(.system(size: 12.5, weight: .semibold))
                .fixedSize(horizontal: false, vertical: true)
            if let detail = milestone.detail, !detail.isEmpty {
                Text(agentText: detail).font(.system(size: 11.5)).foregroundStyle(foreground.opacity(ink(0.82)))
                    .lineLimit(6).fixedSize(horizontal: false, vertical: true)
            }
            if milestone.hasDiff {
                HStack(spacing: 6) {
                    Text("+\(milestone.insertions ?? 0)").foregroundStyle(green)
                    Text("-\(milestone.deletions ?? 0)").foregroundStyle(red)
                    if let files = milestone.filesChanged, files > 0 {
                        Text("· \(files) \(files == 1 ? "file" : "files")").foregroundStyle(foreground.opacity(ink(0.55)))
                    }
                    if milestone.isLiveDiff {
                        Text("· uncommitted").foregroundStyle(foreground.opacity(ink(0.55)))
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
        .overlay { RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(foreground.opacity(isDark ? 0.24 : 0.35)) }
        .shadow(color: .black.opacity(isDark ? 0.38 : 0.16), radius: 10, y: 3)
        .allowsHitTesting(false)
    }

    private var kicker: (String, Color) {
        switch milestone.kind {
        case .forge(let failed, let pending):
            let prefix = milestone.forgeLabel.map { "\($0) · " } ?? ""
            if failed { return ("\(prefix)Checks failed", red) }
            if pending { return ("\(prefix)CI running", AgentStatusDot.working(isDark: isDark)) }
            return ("\(prefix)Pull request", foreground.opacity(ink(0.65)))
        case .code: return (milestone.forgeLabel ?? "Code milestone", green)
        case .research: return ("Milestone · no diff", foreground.opacity(ink(0.65)))
        case .prompt: return ("Your prompt", AgentSidebarInk.attention(isDark: isDark))
        case .liveWorking: return ("Working now", AgentStatusDot.working(isDark: isDark))
        case .liveAsking: return ("Asking you", AgentSidebarInk.attention(isDark: isDark))
        case .idleComplete: return ("Latest status", green)
        }
    }
}
