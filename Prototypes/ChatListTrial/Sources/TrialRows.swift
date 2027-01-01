import SwiftUI

@MainActor enum Tally {
    static var bodies: [String: Int] = [:]
    static let probes = NSHashTable<ProbeView>.weakObjects()
    static var total: Int { bodies.values.reduce(0, +) }
}

#if os(macOS)
typealias PlatformView = NSView
typealias PlatformImage = NSImage
#else
typealias PlatformView = UIView
typealias PlatformImage = UIImage
#endif

final class ProbeView: PlatformView {
    var rowID = ""
    /// The top of the row, measured down from the top of the window.
    var top: CGFloat? {
        guard let window else { return nil }
        #if os(macOS)
        return window.frame.height - convert(bounds, to: nil).maxY
        #else
        _ = window
        return convert(bounds, to: nil).minY
        #endif
    }
}

#if os(macOS)
struct Probe: NSViewRepresentable {
    let id: String
    func makeNSView(context: Context) -> ProbeView { let view = ProbeView(); view.rowID = id; Tally.probes.add(view); return view }
    func updateNSView(_ view: ProbeView, context: Context) { view.rowID = id }
}
#else
struct Probe: UIViewRepresentable {
    let id: String
    func makeUIView(context: Context) -> ProbeView { let view = ProbeView(); view.rowID = id; view.isUserInteractionEnabled = false; Tally.probes.add(view); return view }
    func updateUIView(_ view: ProbeView, context: Context) { view.rowID = id }
}
#endif

struct TrialRowView: View, @preconcurrency Equatable {
    let row: TrialRow
    static func == (a: Self, b: Self) -> Bool { a.row.id == b.row.id && a.row.version == b.row.version }

    var body: some View {
        Tally.bodies[row.id, default: 0] += 1
        return content
            .frame(maxWidth: 720, alignment: .leading)
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 20)
            .padding(.bottom, 18)
            .background(alignment: .top) { Probe(id: row.id).frame(height: 1) }
    }

    @ViewBuilder private var content: some View {
        switch row.kind {
        case .bubble(let text):
            Text(text).padding(.horizontal, 14).padding(.vertical, 10)
                .background(Color.blue.opacity(0.4), in: .rect(cornerRadius: 14))
                .frame(maxWidth: .infinity, alignment: .trailing)
        case .steps(let commands, let open):
            VStack(alignment: .leading, spacing: 0) {
                if !open || commands.count != 20 { Text("\(commands.count) steps · changed 2 files").foregroundStyle(.secondary) }
                if open {
                    ForEach(commands, id: \.self) { Text($0).font(.system(size: 13, design: .monospaced)).lineLimit(1).padding(.vertical, 3) }
                }
            }
        case .answer(let blocks):
            VStack(alignment: .leading, spacing: 10) {
                ForEach(Array(blocks.enumerated()), id: \.offset) { BlockView(block: $0.element).equatable() }
            }
        case .image(let index):
            Image(decorative: Pictures.picture(index), scale: 2).resizable().scaledToFit().frame(height: 180)
                .clipShape(.rect(cornerRadius: 8))
        case .results:
            HStack { Text("2 files  +18 −6"); Text("PR opened") }.font(.system(size: 13)).padding(8)
                .background(Color.gray.opacity(0.3), in: .rect(cornerRadius: 8))
        }
    }
}

private struct BlockView: View, @preconcurrency Equatable {
    let block: TrialBlock
    var body: some View {
        switch block {
        case .paragraph(let text):
            Text((try? AttributedString(markdown: text)) ?? AttributedString(text)).textSelection(.enabled)
        case .code(let text):
            Text(text).font(.system(size: 13, design: .monospaced)).padding(10).background(Color.black.opacity(0.3), in: .rect(cornerRadius: 8))
        case .table(let cells, let hasHeader):
            Grid(alignment: .topLeading, horizontalSpacing: 14, verticalSpacing: 7) {
                ForEach(Array(cells.enumerated()), id: \.offset) { index, line in
                    GridRow { ForEach(Array(line.enumerated()), id: \.offset) { Text($0.element).fontWeight(hasHeader && index == 0 ? .semibold : .regular) } }
                }
            }.font(.system(size: 13))
        }
    }
}

@MainActor enum Pictures {
    private static var cache: [Int: CGImage] = [:]
    /// Forty bitmaps stand in for 400 pictures. Decoding is not part of this trial.
    static func picture(_ index: Int) -> CGImage {
        if let cached = cache[index % 40] { return cached }
        let context = CGContext(data: nil, width: 640, height: 360, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(CGColor(red: CGFloat(index % 7) / 7, green: 0.5, blue: CGFloat(index % 5) / 5, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 640, height: 360))
        let image = context.makeImage()!
        cache[index % 40] = image
        return image
    }
}
