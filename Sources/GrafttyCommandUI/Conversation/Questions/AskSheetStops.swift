import CoreGraphics

/// The heights the question's sheet rests at.
enum AskSheetStop: CaseIterable {
    case title, low, full, typing

    private static let readBackLimit: CGFloat = 60

    /// Reading back takes the room that a low sheet covers.
    func readingBack(_ points: CGFloat) -> Self { self == .low && points > Self.readBackLimit ? .title : self }
}

/// Places the sheet's parts at each stop. Heights count from the bottom of the space under the header.
struct AskSheetStops: Equatable {
    /// The height under the header, above the keyboard and the safe area.
    let space: CGFloat
    let head: CGFloat
    let title: CGFloat
    /// The natural height of the question with its choices.
    let asked: CGFloat
    /// The note field and its button.
    let field: CGFloat
    let hasPlan: Bool

    private static let lowFraction: CGFloat = 2 / 3
    private static let planFraction: CGFloat = 0.57
    /// With a plan open, at least this much shows beneath the title.
    private static let leastChoices: CGFloat = 60
    private static let throwTime: CGFloat = 0.16
    private static let flick: CGFloat = 350
    private static let pullBelow: CGFloat = 0.25
    private static let pullAbove: CGFloat = 0.12
    private static let planAppears: CGFloat = 2.2

    private var room: CGFloat { max(0, space - head - field) }
    private var lowChoices: CGFloat { min(room, max(title, min(asked, space * Self.lowFraction - head - field))) }

    func choicesHeight(_ stop: AskSheetStop) -> CGFloat {
        switch stop {
        case .title, .low: lowChoices
        case .full: hasPlan ? min(room, max(title + Self.leastChoices, min(lowChoices, room * (1 - Self.planFraction)))) : min(asked, room)
        case .typing: min(title, room)
        }
    }

    /// The plan above the choices, when the sheet is full.
    var planHeight: CGFloat { hasPlan ? room - choicesHeight(.full) : 0 }

    func height(_ stop: AskSheetStop) -> CGFloat {
        switch stop {
        case .title: min(space, head + title)
        case .full: min(space, head + planHeight + choicesHeight(.full) + field)
        case .low, .typing: min(space, head + choicesHeight(stop) + field)
        }
    }

    /// Where a sheet let go at a height comes to rest. The velocity is in points a second, upwards.
    func settle(at height: CGFloat, velocity: CGFloat) -> AskSheetStop {
        let stops: [AskSheetStop] = [.title, .low, .full]
        let aim = height + velocity * Self.throwTime
        let nearest = stops.min { abs(self.height($0) - aim) < abs(self.height($1) - aim) } ?? .low
        guard abs(velocity) > Self.flick else { return nearest }
        let next = velocity > 0 ? stops.first { self.height($0) > height + 1 } : stops.last { self.height($0) < height - 1 }
        guard let next else { return nearest }
        let reachesNext = velocity > 0 ? self.height(nearest) >= self.height(next) : self.height(nearest) <= self.height(next)
        return reachesNext ? nearest : next
    }

    struct Shown: Equatable {
        var plan: CGFloat
        var choices: CGFloat
        /// How far the sheet has sunk below the bottom.
        var sunk: CGFloat
        var planOpacity: CGFloat
        var choicesOpacity: CGFloat
    }

    /// The parts at a stop, moved by a drag. Past the ends the sheet follows a part of the way.
    func shown(at stop: AskSheetStop, dragged: CGFloat) -> Shown {
        if stop == .typing { return Shown(plan: 0, choices: choicesHeight(.typing), sunk: max(0, -dragged), planOpacity: 0, choicesOpacity: 1) }
        let least = height(.title), low = height(.low), full = height(.full)
        var visible = height(stop) + dragged
        if visible < least { visible = least - (least - visible) * Self.pullBelow }
        if visible > full { visible = full + (visible - full) * Self.pullAbove }
        if visible <= low {
            let sunk = low - visible
            return Shown(plan: 0, choices: lowChoices, sunk: sunk, planOpacity: 0,
                         choicesOpacity: low > least ? 1 - min(1, sunk / (low - least)) : 1)
        }
        let part = full > low ? min(1, (visible - low) / (full - low)) : 0
        let over = max(0, visible - full)
        return Shown(plan: planHeight * part + (hasPlan ? over : 0),
                     choices: lowChoices + (choicesHeight(.full) - lowChoices) * part + (hasPlan ? 0 : over),
                     sunk: 0, planOpacity: min(1, part * Self.planAppears), choicesOpacity: 1)
    }
}
