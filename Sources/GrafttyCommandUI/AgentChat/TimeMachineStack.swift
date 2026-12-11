import SwiftUI

/// The same depth control browses a conversation's evidence and a preview's earlier revisions.
public struct TimeMachineStack<Content: View>: View {
    let titles: [String]
    @Binding var selection: Int
    let content: (Int) -> Content
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(titles: [String], selection: Binding<Int>, @ViewBuilder content: @escaping (Int) -> Content) {
        self.titles = titles
        _selection = selection
        self.content = content
    }

    public var body: some View {
        if !titles.isEmpty {
            let index = min(max(0, selection), titles.count - 1)
            HStack(spacing: 4) {
                ZStack(alignment: .top) {
                    ForEach(max(0, index - 3)...index, id: \.self) { level in
                        let distance = index - level
                        VStack(alignment: .leading, spacing: 8) {
                            Button(titles[level]) { select(level) }
                                .font(.headline).buttonStyle(.plain)
                            if distance == 0 { content(index) }
                            Spacer(minLength: 0)
                        }
                        .padding(12).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(.secondary.opacity(0.35)))
                        .scaleEffect(1 - CGFloat(distance) * 0.045, anchor: .top)
                        .padding(.top, CGFloat(min(3, index) - distance) * 29)
                    }
                }
                VStack(spacing: 0) {
                    ForEach(titles.indices, id: \.self) { level in
                        Button { select(level) } label: {
                            Capsule().fill(level == index ? Color.accentColor : Color.secondary)
                                .frame(width: level == index ? 22 : 11, height: 3)
                                .frame(width: 36, height: 32).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain).accessibilityLabel(titles[level])
                        .accessibilityAddTraits(level == index ? .isSelected : [])
                    }
                }
                .simultaneousGesture(DragGesture(minimumDistance: 4, coordinateSpace: .local)
                    .onChanged { select(Int($0.location.y / 32)) })
            }
            .focusable()
            .onKeyPress(.upArrow) { select(index - 1); return .handled }
            .onKeyPress(.downArrow) { select(index + 1); return .handled }
            .simultaneousGesture(DragGesture(minimumDistance: 45).onEnded { gesture in
                if gesture.translation.height > 60 && abs(gesture.translation.width) < 40 { select(index - 1) }
            })
            .sensoryFeedback(.selection, trigger: index)
        }
    }

    private func select(_ value: Int) {
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.17)) {
            selection = min(max(0, value), titles.count - 1)
        }
    }
}
