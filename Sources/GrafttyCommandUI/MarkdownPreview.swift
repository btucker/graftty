import cmark_gfm
import cmark_gfm_extensions
import Foundation
import GrafttyProtocol

enum MarkdownPreview {
    private static let registerExtensions: Void = cmark_gfm_core_extensions_ensure_registered()

    static func document(from bytes: Data, theme: GhosttyThemeColors) -> Data? {
        // cmark leaves out raw HTML and unsafe URLs by default. The WebKit
        // preview also blocks scripts, external resources, and navigation.
        let options = CMARK_OPT_VALIDATE_UTF8 | CMARK_OPT_FOOTNOTES | CMARK_OPT_STRIKETHROUGH_DOUBLE_TILDE
        _ = registerExtensions
        guard let parser = cmark_parser_new(options) else { return nil }
        defer { cmark_parser_free(parser) }
        for name in ["table", "strikethrough", "autolink", "tasklist"] {
            guard let syntax = cmark_find_syntax_extension(name) else { return nil }
            cmark_parser_attach_syntax_extension(parser, syntax)
        }
        bytes.withUnsafeBytes { buffer in
            guard let start = buffer.bindMemory(to: CChar.self).baseAddress else { return }
            cmark_parser_feed(parser, start, buffer.count)
        }
        guard let root = cmark_parser_finish(parser) else { return nil }
        defer { cmark_node_free(root) }
        guard let html = cmark_render_html(root, options, cmark_parser_get_syntax_extensions(parser)) else { return nil }
        defer { free(html) }

        let codeFonts = (theme.font.families.map(cssFontFamily) + ["ui-monospace", "monospace"]).joined(separator: ", ")
        let document = """
        <!doctype html>
        <html>
        <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <style>
        :root {
            color-scheme: \(theme.isDark ? "dark" : "light");
            background: \(cssColor(theme.backgroundRGB));
            color: \(cssColor(theme.foregroundRGB));
            --accent: \(cssColor(theme.chatTintRGB));
            --fill: \(cssColor(theme.contextBackgroundRGB));
            --line: color-mix(in srgb, currentColor 22%, transparent);
            --code-font: \(codeFonts);
            --keyword: \(syntaxColor(5, theme: theme, dark: 0xd8a9ef, light: 0x753786));
            --string: \(syntaxColor(2, theme: theme, dark: 0xb8ce82, light: 0x375908));
            --literal: \(syntaxColor(3, theme: theme, dark: 0xffd18b, light: 0x87530c));
            --name: \(syntaxColor(6, theme: theme, dark: 0x8bddda, light: 0x145c62));
            --comment: \(syntaxColor(8, theme: theme, dark: 0xaab3be, light: 0x505960));
            font: \(theme.font.size ?? 16)px/1.6 system-ui, sans-serif;
        }
        body { margin: 0; }
        main {
            box-sizing: border-box;
            max-width: 78ch;
            margin: auto;
            padding: clamp(1rem, 4vw, 2.5rem);
            overflow-wrap: anywhere;
        }
        main > :first-child { margin-top: 0; }
        main > :last-child { margin-bottom: 0; }
        h1, h2, h3, h4, h5, h6 { line-height: 1.25; margin: 1.5em 0 .55em; }
        h1 { font-size: 2rem; }
        h2 { font-size: 1.5rem; }
        p, ul, ol, pre, table, blockquote { margin: 0 0 1em; }
        li > ul, li > ol { margin-bottom: 0; }
        a { color: var(--accent); text-underline-offset: .15em; }
        input { accent-color: var(--accent); }
        code { font: .9em var(--code-font); }
        pre, :not(pre) > code { background: var(--fill); border-radius: .35rem; }
        :not(pre) > code { padding: .15em .3em; }
        pre { padding: .75rem 1rem; overflow-x: auto; }
        pre > code { font-size: 1rem; }
        .hljs-keyword, .hljs-selector-tag, .hljs-meta { color: var(--keyword); }
        .hljs-string, .hljs-regexp, .hljs-addition { color: var(--string); }
        .hljs-number, .hljs-literal, .hljs-symbol { color: var(--literal); }
        .hljs-title, .hljs-type, .hljs-built_in, .hljs-attr { color: var(--name); }
        .hljs-comment, .hljs-quote { color: var(--comment); font-style: italic; }
        blockquote { margin-inline: 0; padding-inline-start: 1rem; border-inline-start: .2rem solid var(--line); }
        table { border-collapse: collapse; }
        th, td { border: 1px solid var(--line); padding: .3em .65em; }
        th { background: var(--fill); }
        hr { border: 0; border-top: 1px solid var(--line); margin: 1.5em 0; }
        img { max-width: 100%; height: auto; }
        </style>
        </head>
        <body><main>
        \(String(cString: html))
        </main></body>
        </html>
        """
        return Data(document.utf8)
    }

    private static func syntaxColor(_ index: Int, theme: GhosttyThemeColors, dark: UInt32, light: UInt32) -> String {
        let value = theme.isDark ? dark : light
        let fallback = GhosttyThemeColors.RGB(
            r: Double((value >> 16) & 0xff) / 255,
            g: Double((value >> 8) & 0xff) / 255,
            b: Double(value & 0xff) / 255
        )
        let background = theme.contextBackgroundRGB
        let candidates = [theme.ansiPalette[index], theme.ansiPalette[index + 8], fallback, theme.foregroundRGB]
        for case let color? in candidates where GhosttyThemeColors.contrastRatio(color, background) >= 4.5 {
            return cssColor(color)
        }
        let black = GhosttyThemeColors.RGB(r: 0, g: 0, b: 0)
        return GhosttyThemeColors.contrastRatio(black, background) >= 4.5 ? "black" : "white"
    }

    private static func cssFontFamily(_ family: String) -> String {
        // Escape the CSS string, including characters that could close the HTML style element.
        let escaped = family.unicodeScalars.map { "\\" + String($0.value, radix: 16) + " " }.joined()
        return "\"" + escaped + "\""
    }

    private static func cssColor(_ rgb: GhosttyThemeColors.RGB) -> String {
        func byte(_ channel: Double) -> Int {
            Int((min(1, max(0, channel)) * 255).rounded())
        }
        return "rgb(\(byte(rgb.r)), \(byte(rgb.g)), \(byte(rgb.b)))"
    }
}
