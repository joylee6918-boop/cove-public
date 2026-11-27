import SwiftUI
import MarkdownUI
import Highlighter
import ImageIO
import cmark_gfm
import cmark_gfm_extensions

/// Common textual Markdown is natively selectable as one document. Complex GFM
/// stays in MarkdownUI, with native text blocks and unchanged image consent.
struct MarkdownMessageView: View {
    let text: String
    var id: String? = nil
    var searchQuery: String = ""
    var allowsLocationCard = false
    var widgetContext: String? = nil
    var onWidgetSend: ((String, String) throws -> Void)? = nil

    @ViewBuilder var body: some View {
        if !searchQuery.isEmpty {
            // Search mode reveals the literal stored body, including code/markup
            // matches. Clearing the located highlight restores normal GFM layout.
            CoveSelectableMessageText(source: text, searchQuery: searchQuery, identifier: id.map { "chat.message.\($0)" })
        } else if allowsLocationCard, let location = SharedLocation.parse(text) {
            SharedLocationCard(location: location)
        } else if MarkdownPlainText.isPlain(text) {
            CoveSelectableMessageText(source: text, identifier: id.map { "chat.message.\($0)" })
        } else if CoveNativeMessageDocument.cached(text).supported {
            // One text view for common multi-paragraph prose: native selection
            // can drag continuously across paragraphs, not only inside one line.
            CoveSelectableMessageText(source: text, mode: .markdown, identifier: id.map { "chat.message.\($0)" })
        } else {
            richBody
        }
    }

    private var richBody: some View {
        let prepared = CovePreparedMarkdown.cached(text)
        return VStack(alignment: .leading, spacing: 6) {
            Markdown(prepared.content)
                .markdownTheme(Self.theme.codeBlock { configuration in
                    codeBlock(content: configuration.content, language: configuration.language, prepared: prepared)
                        .markdownMargin(top: 4, bottom: 10)
                })
                .markdownBlockStyle(\.paragraph) { configuration in
                    Self.nativeParagraph(configuration)
                        .accessibilityIdentifier(id.map { "chat.message.\($0)" } ?? "markdown.paragraph")
                }
                .markdownSoftBreakMode(.lineBreak)
                .markdownImageProvider(ConsentMarkdownImageProvider())
                .markdownInlineImageProvider(NoNetworkInlineImageProvider())
                .textSelection(.enabled)
                .environment(\.openURL, OpenURLAction { url in
                    guard MarkdownImageReferences.permitsLink(url) else { return .discarded }
                    return .systemAction(url)
                })
            // SwiftUI Text cannot host an inline button. Mixed-text images get an
            // explicit control below the body; image-only paragraphs stay in place.
            ForEach(prepared.images) { reference in
                VStack(alignment: .leading, spacing: 6) {
                    if !reference.label.isEmpty {
                        Text(reference.label).font(.caption).foregroundStyle(.secondary)
                    }
                    ConsentMarkdownImage(url: URL(string: reference.source))
                }
            }
        }
        .tint(Self.accent)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(id.map { "chat.message.\($0)" } ?? "markdown.message")
    }

    private static let accent = CoveStyle.accentText

    @ViewBuilder private func codeBlock(content: String, language: String?, prepared: CovePreparedMarkdown) -> some View {
        if language == "widget", let widgetContext, let onWidgetSend {
            switch prepared.widgets.entry(for: content) {
            case .widget(let document):
                let key = document.id + ":" + CoveWidgetMarkdownIndex.digest(content)
                CoveWidgetView(document: document, contextKey: widgetContext + ":" + key) { text in
                    try onWidgetSend(text, key)
                }
                .id(widgetContext + ":" + key)
            case .invalid(let reason):
                VStack(alignment: .leading, spacing: 8) {
                    Label("卡片无法显示", systemImage: "exclamationmark.triangle").font(.subheadline)
                    Text(reason).font(.caption).foregroundStyle(.secondary)
                    DisclosureGroup("查看卡片源码") { MarkdownCodeBlock(content: content, language: "json") }
                }
                .accessibilityIdentifier("widget.invalid")
            case nil:
                MarkdownCodeBlock(content: content, language: language)
            }
        } else {
            MarkdownCodeBlock(content: content, language: language)
        }
    }

    private static let theme = MarkdownUI.Theme.basic
        .text { FontSize(17); ForegroundColor(.primary) }
        .link { ForegroundColor(accent); UnderlineStyle(.single) }
        .code {
            FontFamilyVariant(.monospaced)
            FontSize(.em(0.88))
            BackgroundColor(Color(uiColor: .tertiarySystemFill))
        }
        .heading1 { heading($0, size: 1.2) }
        .heading2 { heading($0, size: 1.12) }
        .heading3 { heading($0, size: 1.06) }
        .heading4 { heading($0, size: 1.05) }
        .heading5 { heading($0, size: 1) }
        .heading6 { heading($0, size: 1) }
        .paragraph { paragraph($0) }
        .blockquote { configuration in
            configuration.label
                .padding(.leading, 12)
                .padding(.vertical, 4)
                .overlay(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 2).fill(accent.opacity(0.65)).frame(width: 3)
                }
                .markdownMargin(top: 4, bottom: 8)
        }
        .listItem { $0.label.markdownMargin(top: 3, bottom: 3) }
        .taskListMarker { configuration in
            Image(systemName: configuration.isCompleted ? "checkmark.square.fill" : "square")
                .foregroundStyle(accent)
                .relativeFrame(minWidth: .em(1.4), alignment: .trailing)
                .accessibilityLabel(configuration.isCompleted ? "已完成" : "未完成")
        }
        .codeBlock { configuration in
            MarkdownCodeBlock(content: configuration.content, language: configuration.language)
                .markdownMargin(top: 4, bottom: 10)
        }
        .table { configuration in
            ScrollView(.horizontal) {
                configuration.label
                    .fixedSize(horizontal: true, vertical: true)
                    .markdownTableBorderStyle(.init(color: Color(uiColor: .separator), width: 0.5))
                    .markdownTableBackgroundStyle(.alternatingRows(.clear, Color(uiColor: .tertiarySystemFill)))
            }
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .markdownMargin(top: 4, bottom: 10)
            .accessibilityIdentifier("markdown.table")
        }
        .tableCell { configuration in
            tableCell(configuration)
        }
        .thematicBreak { Divider().markdownMargin(top: 10, bottom: 10) }

    @ViewBuilder private static func tableCell(_ configuration: TableCellConfiguration) -> some View {
        let source = configuration.content.renderMarkdown()
        if CoveNativeMessageDocument.cached(source).supported {
            CoveSelectableMessageText(source: source, mode: .markdown, fontScale: 0.9,
                                      bold: configuration.row == 0, unwrapped: true)
                .padding(.horizontal, 10).padding(.vertical, 7)
        } else {
            configuration.label
                .markdownTextStyle {
                    if configuration.row == 0 { FontWeight(.semibold) }
                    FontSize(.em(0.9))
                    BackgroundColor(nil)
                }
                .fixedSize(horizontal: true, vertical: true)
                .padding(.horizontal, 10).padding(.vertical, 7)
        }
    }

    @ViewBuilder private static func heading(_ configuration: BlockConfiguration, size: CGFloat) -> some View {
        let source = configuration.content.renderMarkdown()
        if CoveNativeMessageDocument.cached(source).supported {
            CoveSelectableMessageText(source: source, mode: .markdown)
                .markdownMargin(top: 0, bottom: 4)
        } else {
            configuration.label
            .markdownTextStyle { FontWeight(.semibold); FontSize(.em(size)) }
            .fixedSize(horizontal: false, vertical: true)
            .markdownMargin(top: 6, bottom: 4)
        }
    }

    @ViewBuilder private static func nativeParagraph(_ configuration: BlockConfiguration) -> some View {
        let source = configuration.content.renderMarkdown()
        if CoveNativeMessageDocument.cached(source).supported {
            CoveSelectableMessageText(source: source, mode: .markdown)
                .markdownMargin(top: 0, bottom: 5)
        } else {
            paragraph(configuration)
        }
    }

    private static func paragraph(_ configuration: BlockConfiguration) -> some View {
        configuration.label
            .fixedSize(horizontal: false, vertical: true)
            .relativeLineSpacing(.em(0.04))
            .markdownMargin(top: 0, bottom: 5)
    }
}

/// Immutable parse artifacts, keyed by the exact source (not message identity).
/// Unlike State(initialValue: MarkdownContent(...)), cache hits do not reparse
/// when unrelated store/keyboard updates reinitialize a message view.
final class CovePreparedMarkdown {
    let content: MarkdownContent
    let images: [MarkdownImageReference]
    let widgets: CoveWidgetMarkdownIndex
    let hasNativeText: Bool
    private static let cache: NSCache<NSString, CovePreparedMarkdown> = {
        let cache = NSCache<NSString, CovePreparedMarkdown>()
        cache.countLimit = 128
        cache.totalCostLimit = 2 * 1024 * 1024
        return cache
    }()

    private init(_ source: String) {
        content = MarkdownContent(source)
        widgets = CoveWidgetMarkdownIndex(source)
        images = source.contains("!") ? MarkdownImageReferences.inline(in: source) : []
        hasNativeText = Self.findNativeText(in: source)
    }

    private static func findNativeText(in source: String) -> Bool {
        cmark_gfm_core_extensions_ensure_registered()
        guard let parser = cmark_parser_new(CMARK_OPT_DEFAULT) else { return false }
        defer { cmark_parser_free(parser) }
        for name in ["autolink", "strikethrough", "tagfilter", "tasklist", "table"] {
            if let syntax = cmark_find_syntax_extension(name) { cmark_parser_attach_syntax_extension(parser, syntax) }
        }
        cmark_parser_feed(parser, source, source.utf8.count)
        guard let document = cmark_parser_finish(parser) else { return false }
        defer { cmark_node_free(document) }
        var nodes = [document]
        while let node = nodes.popLast() {
            let type = cmark_node_get_type_string(node).map { String(cString: $0) } ?? ""
            if type == "code_block" {
                let language = cmark_node_get_fence_info(node).map { String(cString: $0).split(whereSeparator: \.isWhitespace).first.map(String.init) ?? "" } ?? ""
                if language != "widget" { return true }
            }
            if type == "table_cell" {
                var inlineNodes: [UnsafeMutablePointer<cmark_node>] = []
                var child = cmark_node_first_child(node)
                while let current = child { inlineNodes.append(current); child = cmark_node_next(current) }
                var textual = !inlineNodes.isEmpty
                while let inline = inlineNodes.popLast() {
                    let kind = cmark_node_get_type_string(inline).map { String(cString: $0) } ?? ""
                    if !["text", "softbreak", "linebreak", "emph", "strong", "code", "link", "strikethrough"].contains(kind) { textual = false; break }
                    var nested = cmark_node_first_child(inline)
                    while let current = nested { inlineNodes.append(current); nested = cmark_node_next(current) }
                }
                if textual { return true }
            }
            if type == "paragraph" || type == "heading", let markdown = cmark_render_commonmark(node, CMARK_OPT_DEFAULT, 0) {
                let rendered = String(cString: markdown)
                free(markdown)
                if CoveNativeMessageDocument.cached(rendered).supported { return true }
            }
            var child = cmark_node_first_child(node)
            while let current = child { nodes.append(current); child = cmark_node_next(current) }
        }
        return false
    }

    static func cached(_ source: String) -> CovePreparedMarkdown {
        let key = source as NSString
        if let value = cache.object(forKey: key) { return value }
        let value = CovePreparedMarkdown(source)
        cache.setObject(value, forKey: key, cost: source.utf8.count)
        return value
    }
}

/// A deliberately conservative fast path. Any possible Markdown marker,
/// indentation or autolink delegates to the full GFM engine.
enum MarkdownPlainText {
    static func isPlain(_ source: String) -> Bool {
        guard !source.isEmpty,
              source.rangeOfCharacter(from: CharacterSet(charactersIn: "\\`*_{}[]<>()&#+.!|~-=@")) == nil,
              !source.contains("://"), !source.contains("\n\n"),
              !source.hasPrefix("    "), !source.hasPrefix("\t"),
              !source.contains("\n    "), !source.contains("\n\t"),
              !source.contains("  \n") else { return false }
        return true
    }
}

private struct MarkdownCodeBlock: View {
    @Environment(\.colorScheme) private var colorScheme
    let content: String
    let language: String?
    @ScaledMetric(relativeTo: .body) private var fontSize: CGFloat = 15
    @State private var copiedContent: String?
    @State private var highlightedContent = ""
    @State private var highlightedText: NSAttributedString?
    private var request: MarkdownHighlightRequest {
        .init(content: content, language: language, dark: colorScheme == .dark)
    }
    private var displayedCode: NSAttributedString? {
        guard let highlightedText else { return nil }
        if content == highlightedContent { return highlightedText }
        if content.hasPrefix(highlightedContent) {
            let result = NSMutableAttributedString(attributedString: highlightedText)
            result.append(NSAttributedString(string: String(content.dropFirst(highlightedContent.count))))
            return result
        }
        return nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text(language?.split(whereSeparator: \.isWhitespace).first.map(String.init) ?? "代码")
                    .font(.caption.weight(.medium)).foregroundStyle(.secondary).lineLimit(1)
                Spacer(minLength: 8)
                Button {
                    UIPasteboard.general.string = content
                    copiedContent = content
                } label: {
                    Label(copiedContent == content ? "已复制" : "复制", systemImage: copiedContent == content ? "checkmark" : "doc.on.doc")
                        .font(.caption).frame(minHeight: 44)
                }.buttonStyle(.plain).accessibilityIdentifier("markdown.code.copy")
            }.padding(.horizontal, 12)
            Divider()
            ScrollView(.horizontal) {
                CoveSelectableMessageText(source: content, mode: .code, fontScale: 15 / 17,
                                          syntax: displayedCode, identifier: "markdown.code.text", unwrapped: true)
                    .padding(12)
            }.accessibilityIdentifier("markdown.code.scroll")
        }
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        .background(Color(uiColor: .tertiarySystemFill), in: RoundedRectangle(cornerRadius: 10))
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .task(id: request) {
            // Coalesce stream fragments without removing the already visible code.
            try? await Task.sleep(for: .milliseconds(30))
            guard !Task.isCancelled else { return }
            let current = request
            let result = MarkdownSyntaxHighlighting.highlighted(current.content, language: current.language, dark: current.dark)
            guard !Task.isCancelled else { return }
            highlightedText = result
            highlightedContent = current.content
        }
    }
}

private struct MarkdownHighlightRequest: Hashable {
    let content: String
    let language: String?
    let dark: Bool
}

/// The only evaluated script is Highlighter's fixed bundled highlight.js.
/// User code is passed as a JSValue argument, never evaluated as JavaScript/HTML.
@MainActor
enum MarkdownSyntaxHighlighting {
    private static let light = makeHighlighter(theme: "a11y-light")
    private static let dark = makeHighlighter(theme: "a11y-dark")
    private static let cache: NSCache<NSString, NSAttributedString> = {
        let cache = NSCache<NSString, NSAttributedString>()
        cache.countLimit = 16
        cache.totalCostLimit = 2 * 1024 * 1024
        return cache
    }()

    static func highlighted(_ source: String, language: String?, dark isDark: Bool) -> NSAttributedString? {
        // ponytail: bound tokenization work for large streaming blocks; all source
        // remains visible and copyable even when syntax coloring is skipped.
        guard source.utf8.count <= 200_000,
              let name = language?.split(whereSeparator: \.isWhitespace).first?.lowercased(),
              let engine = isDark ? dark : light else { return nil }
        let aliases = ["js": "javascript", "ts": "typescript", "py": "python", "sh": "bash", "shell": "bash", "html": "xml", "zsh": "bash", "yml": "yaml", "c++": "cpp", "c#": "csharp"]
        let canonical = aliases[name] ?? name
        guard engine.supportedLanguages().contains(canonical) else { return nil }
        let key = "\(isDark)-\(canonical)\u{0}\(source)" as NSString
        if let cached = cache.object(forKey: key) { return cached }
        guard let value = engine.highlight(source, as: canonical, doFastRender: true), value.string == source else { return nil }
        cache.setObject(value, forKey: key, cost: source.utf8.count)
        return value
    }

    private static func makeHighlighter(theme: String) -> Highlighter? {
        guard let engine = Highlighter(), engine.setTheme(theme) else { return nil }
        engine.ignoreIllegals = true
        return engine
    }

    static func swiftUIText(_ source: NSAttributedString) -> AttributedString {
        var result = AttributedString()
        source.enumerateAttribute(.foregroundColor, in: NSRange(location: 0, length: source.length)) { value, range, _ in
            var run = AttributedString((source.string as NSString).substring(with: range))
            if let color = value as? UIColor { run.foregroundColor = Color(uiColor: color) }
            result.append(run)
        }
        return result
    }
}

private struct ConsentMarkdownImageProvider: ImageProvider {
    func makeImage(url: URL?) -> some View { ConsentMarkdownImage(url: url) }
}

/// This provider intentionally contains no network operation, including before
/// a mixed-text image's separate consent control has been tapped.
struct NoNetworkInlineImageProvider: InlineImageProvider {
    func image(with url: URL, label: String) async throws -> Image { Image(systemName: "photo") }
}

private struct ConsentMarkdownImage: View {
    let url: URL?
    @State private var requestedURL: String?
    @State private var loadAttempt: UUID?
    @State private var loadedURL: String?
    @State private var failedURL: String?
    @State private var image: UIImage?
    @State private var loading = false
    private var source: String { url?.absoluteString ?? "" }

    var body: some View {
        Group {
            if loadedURL == source, let image {
                Image(uiImage: image).resizable().scaledToFit().accessibilityLabel("已加载的正文图片")
            } else {
                Button {
                    guard let url, MarkdownImageReferences.permitsImage(url) else { return }
                    requestedURL = source
                    failedURL = nil
                    loadAttempt = UUID()
                } label: {
                    VStack(spacing: 8) {
                        if loading && requestedURL == source { ProgressView() }
                        else { Image(systemName: "photo").font(.title2) }
                        Text(failedURL == source ? "图片未能加载" : "点击加载正文图片").font(.subheadline)
                        Text(url?.host ?? "图片地址不可用").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        Text("加载时会连接图片所在网站").font(.caption2).foregroundStyle(.secondary)
                    }.frame(maxWidth: .infinity)
                }
                .buttonStyle(.plain)
                .disabled(loading || url.map { !MarkdownImageReferences.permitsImage($0) } ?? true)
                .accessibilityIdentifier("markdown.image.load")
            }
        }
        .frame(maxWidth: .infinity).frame(height: 180)
        .background(Color(uiColor: .tertiarySystemFill), in: RoundedRectangle(cornerRadius: 10))
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .task(id: loadAttempt) {
            guard let url, requestedURL == source, loadedURL != source, failedURL != source,
                  MarkdownImageReferences.permitsImage(url) else { return }
            let expectedSource = source
            loading = true
            defer { loading = false }
            do {
                let configuration = URLSessionConfiguration.ephemeral
                configuration.httpShouldSetCookies = false
                configuration.httpCookieStorage = nil
                configuration.timeoutIntervalForRequest = 20
                configuration.timeoutIntervalForResource = 30
                let session = URLSession(configuration: configuration)
                defer { session.invalidateAndCancel() }
                let (bytes, response) = try await session.bytes(from: url)
                let limit = 8 * 1024 * 1024
                guard let response = response as? HTTPURLResponse,
                      (200..<300).contains(response.statusCode), response.expectedContentLength <= limit,
                      response.mimeType?.lowercased().hasPrefix("image/") == true else { throw URLError(.badServerResponse) }
                var data = Data()
                for try await byte in bytes {
                    if data.count >= limit { throw URLError(.dataLengthExceedsMaximum) }
                    data.append(byte)
                }
                try Task.checkCancellation()
                guard let imageSource = CGImageSourceCreateWithData(data as CFData, nil),
                      let properties = CGImageSourceCopyPropertiesAtIndex(imageSource, 0, nil) as? [CFString: Any],
                      let width = properties[kCGImagePropertyPixelWidth] as? NSNumber,
                      let height = properties[kCGImagePropertyPixelHeight] as? NSNumber,
                      width.doubleValue * height.doubleValue <= 20_000_000,
                      let loaded = UIImage(data: data) else { throw URLError(.cannotDecodeContentData) }
                image = loaded
                loadedURL = expectedSource
            } catch is CancellationError {
                return
            } catch {
                failedURL = expectedSource
            }
        }
    }
}

struct MarkdownImageReference: Identifiable, Equatable {
    let source: String
    let label: String
    var id: String { source }
}

/// Reads GFM image nodes, never image-looking strings inside fenced code or HTML.
enum MarkdownImageReferences {
    static func permitsImage(_ url: URL) -> Bool {
        ["https", "http"].contains(url.scheme?.lowercased() ?? "") && url.host != nil && url.user == nil && url.password == nil
    }

    static func permitsLink(_ url: URL) -> Bool {
        ["https", "http", "mailto", "tel"].contains(url.scheme?.lowercased() ?? "")
    }

    static func inline(in source: String) -> [MarkdownImageReference] {
        cmark_gfm_core_extensions_ensure_registered()
        guard let parser = cmark_parser_new(CMARK_OPT_DEFAULT) else { return [] }
        defer { cmark_parser_free(parser) }
        for name in ["autolink", "strikethrough", "tagfilter", "tasklist", "table"] {
            if let syntax = cmark_find_syntax_extension(name) { cmark_parser_attach_syntax_extension(parser, syntax) }
        }
        cmark_parser_feed(parser, source, source.utf8.count)
        guard let document = cmark_parser_finish(parser) else { return [] }
        defer { cmark_node_free(document) }
        var result: [MarkdownImageReference] = []
        var seen: Set<String> = []
        var nodes: [UnsafeMutablePointer<cmark_node>] = [document]
        while let node = nodes.popLast() {
            var children: [UnsafeMutablePointer<cmark_node>] = []
            var child = cmark_node_first_child(node)
            while let current = child { children.append(current); child = cmark_node_next(current) }
            nodes.append(contentsOf: children.reversed())
            guard nodeType(node) == "image", let raw = cmark_node_get_url(node) else { continue }
            let destination = String(cString: raw)
            guard let url = URL(string: destination), permitsImage(url), !isBlockImage(node), seen.insert(destination).inserted else { continue }
            result.append(.init(source: destination, label: plainLabel(node)))
        }
        return result
    }

    private static func nodeType(_ node: UnsafeMutablePointer<cmark_node>) -> String {
        cmark_node_get_type_string(node).map { String(cString: $0) } ?? ""
    }

    private static func isBlockImage(_ image: UnsafeMutablePointer<cmark_node>) -> Bool {
        var parent = cmark_node_parent(image)
        while let node = parent {
            let type = nodeType(node)
            if type == "paragraph" || type == "table_cell" { return imageOnlyChildren(node) }
            if type == "heading" { return false }
            parent = cmark_node_parent(node)
        }
        return false
    }

    private static func imageOnlyChildren(_ node: UnsafeMutablePointer<cmark_node>) -> Bool {
        var child = cmark_node_first_child(node)
        while let current = child {
            switch nodeType(current) {
            case "image", "softbreak", "linebreak": break
            case "text":
                if cmark_node_get_literal(current).map({ !String(cString: $0).isEmpty }) == true { return false }
            case "link":
                guard let onlyChild = cmark_node_first_child(current), nodeType(onlyChild) == "image", cmark_node_next(onlyChild) == nil else { return false }
            default: return false
            }
            child = cmark_node_next(current)
        }
        return true
    }

    private static func plainLabel(_ node: UnsafeMutablePointer<cmark_node>) -> String {
        var label = ""
        var nodes = [node]
        while let current = nodes.popLast() {
            if let literal = cmark_node_get_literal(current) { label += String(cString: literal) }
            var children: [UnsafeMutablePointer<cmark_node>] = []
            var child = cmark_node_first_child(current)
            while let next = child { children.append(next); child = cmark_node_next(next) }
            nodes.append(contentsOf: children.reversed())
        }
        return label
    }
}

// MARK: - Native inline selection

struct CoveMessageSelectionAction {
    let title: String
    let symbol: String
    var enabled = true
    var secondary = false
    let perform: () -> Void
}

private struct CoveMessageSelectionActionsKey: EnvironmentKey {
    static let defaultValue: [CoveMessageSelectionAction] = []
}

extension EnvironmentValues {
    var coveMessageSelectionActions: [CoveMessageSelectionAction] {
        get { self[CoveMessageSelectionActionsKey.self] }
        set { self[CoveMessageSelectionActionsKey.self] = newValue }
    }
}

/// Foundation parses the common textual document; MarkdownUI remains the GFM
/// renderer for all other structures. Reinsert paragraph separators explicitly:
/// Foundation's full Markdown parser otherwise concatenates block characters.
final class CoveNativeMessageDocument {
    struct Run {
        var text: String
        var inline: InlinePresentationIntent
        var link: URL?
        var heading: Int
        var block: Int
    }
    let runs: [Run]
    let supported: Bool
    var string: String { runs.map(\.text).joined() }
    private static let cache: NSCache<NSString, CoveNativeMessageDocument> = {
        let value = NSCache<NSString, CoveNativeMessageDocument>()
        value.countLimit = 128; value.totalCostLimit = 2 * 1024 * 1024
        return value
    }()

    init(_ source: String) {
        // Images keep the consent/GFM views. HTML is rejected by its native
        // presentation intent below, not by '<' in comparisons or autolinks.
        guard !source.contains("!["), !source.contains("[ ]"), !source.lowercased().contains("[x]"),
              let parsed = try? AttributedString(markdown: source), !parsed.characters.isEmpty else {
            runs = []; supported = false; return
        }
        var result: [Run] = []
        var previous: Int?
        var seenItems = Set<Int>()
        let supportedInline: InlinePresentationIntent = [.emphasized, .stronglyEmphasized, .code, .strikethrough, .softBreak, .lineBreak]
        for run in parsed.runs {
            var block: Int?
            var heading = 0
            var item: (id: Int, ordinal: Int)?
            var ordered: Bool?
            var listDepth = 0
            var quoteDepth = 0
            guard let intent = run.presentationIntent else { runs = []; supported = false; return }
            for component in intent.components {
                switch component.kind {
                case .paragraph: block = component.identity
                case .header(let level): block = component.identity; heading = level
                case .listItem(let ordinal):
                    if item == nil { item = (component.identity, ordinal) }
                case .orderedList: listDepth += 1; if ordered == nil { ordered = true }
                case .unorderedList: listDepth += 1; if ordered == nil { ordered = false }
                case .blockQuote: quoteDepth += 1
                case .thematicBreak: block = component.identity
                default: runs = []; supported = false; return
                }
            }
            let inline = run.inlinePresentationIntent ?? []
            guard let block, inline.subtracting(supportedInline).isEmpty else { runs = []; supported = false; return }
            if let previous, previous != block {
                result.append(Run(text: "\n", inline: [], link: nil, heading: 0, block: previous))
            }
            if previous != block {
                let marker: String
                if let item, seenItems.insert(item.id).inserted {
                    marker = ordered == true ? "\(item.ordinal). " : "• "
                } else { marker = "" }
                let prefix = String(repeating: "│ ", count: quoteDepth) +
                    String(repeating: "  ", count: max(0, listDepth - 1)) + marker
                if !prefix.isEmpty { result.append(Run(text: prefix, inline: [], link: nil, heading: 0, block: block)) }
            }
            let text = inline.contains(.softBreak) || inline.contains(.lineBreak) ? "\n" : String(parsed[run.range].characters)
            result.append(Run(text: text, inline: inline,
                              link: run.link, heading: heading, block: block))
            previous = block
        }
        runs = result; supported = !result.isEmpty
    }

    static func cached(_ source: String) -> CoveNativeMessageDocument {
        let key = source as NSString
        if let value = cache.object(forKey: key) { return value }
        let value = CoveNativeMessageDocument(source)
        cache.setObject(value, forKey: key, cost: source.utf8.count)
        return value
    }
}

private enum CoveNativeTextMode: String { case plain, markdown, code }

/// UIKit owns the actual selection range, handles, loupe and standard Copy.
/// This view never focuses, selects all or presents a separate selection page.
private struct CoveSelectableMessageText: UIViewRepresentable {
    let source: String
    var mode: CoveNativeTextMode = .plain
    var searchQuery = ""
    var fontScale: CGFloat = 1
    var bold = false
    var syntax: NSAttributedString? = nil
    var identifier: String? = nil
    var unwrapped = false
    var selectionSession: CoveWholeSelection?
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.coveMessageSelectionActions) private var actions

    func makeUIView(context: Context) -> CoveMessageSelectionTextView {
        let view = CoveMessageSelectionTextView()
        view.installCopyFallback()
        view.isEditable = false; view.isSelectable = true; view.isScrollEnabled = false
        view.backgroundColor = .clear
        view.textContainerInset = .zero; view.textContainer.lineFragmentPadding = 0
        view.textContainer.lineBreakMode = .byWordWrapping
        view.adjustsFontForContentSizeCategory = true
        view.dataDetectorTypes = [.link]
        view.delegate = context.coordinator
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        view.clipsToBounds = false
        return view
    }

    func updateUIView(_ view: CoveMessageSelectionTextView, context: Context) {
        _ = dynamicTypeSize
        context.coordinator.actions = actions
        view.selectionSession = selectionSession
        view.accessibilityIdentifier = identifier
        let size = UIFont.preferredFont(forTextStyle: .body, compatibleWith: view.traitCollection).pointSize * fontScale
        let key = "\(mode.rawValue)|\(size)|\(bold)|\(colorScheme)|\(searchQuery)\u{0}\(source)"
        let sameSyntax = (view.syntaxSnapshot == nil && syntax == nil) ||
            (view.syntaxSnapshot != nil && syntax != nil && view.syntaxSnapshot!.isEqual(to: syntax!))
        guard view.contentKey != key || !sameSyntax else { return }
        let previous = view.selectedRange
        let wasSelecting = view.isFirstResponder && previous.length > 0
        let value = Self.attributed(source, mode: mode, search: searchQuery, size: size, bold: bold,
                                    syntax: syntax, key: key)
        view.contentKey = key
        view.syntaxSnapshot = syntax
        view.attributedText = value
        view.linkTextAttributes = [.foregroundColor: UIColor(CoveStyle.accentText), .underlineStyle: NSUnderlineStyle.single.rawValue]
        if wasSelecting, previous.location != NSNotFound, previous.location < value.length {
            view.selectedRange = NSRange(location: previous.location, length: min(previous.length, value.length - previous.location))
        }
        view.applyInitialSelectionIfReady()
        view.invalidateIntrinsicContentSize()
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: CoveMessageSelectionTextView, context: Context) -> CGSize? {
        guard let value = uiView.attributedText else { return .zero }
        let limit = unwrapped ? CGFloat.greatestFiniteMagnitude : max(1, min(proposal.width ?? 420, 420))
        let natural = value.boundingRect(with: CGSize(width: limit, height: .greatestFiniteMagnitude),
                                        options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil)
        // UITextView.sizeThatFits returns the proposed width. Preserve short
        // bubble intrinsic width first, then measure height at that exact width.
        let width = max(1, min(limit, ceil(natural.width) + 1))
        let fitted = uiView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude))
        return CGSize(width: width, height: ceil(fitted.height))
    }

    func makeCoordinator() -> Coordinator { Coordinator() }
    static func dismantleUIView(_ uiView: CoveMessageSelectionTextView, coordinator: Coordinator) {
        uiView.delegate = nil
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        var actions: [CoveMessageSelectionAction] = []
        func textViewDidChangeSelection(_ textView: UITextView) {
            if textView.selectedRange.length > 0 { CoveMessageSelectionTextView.active = textView as? CoveMessageSelectionTextView }
        }
        func textView(_ textView: UITextView, willPresentEditMenuWith animator: any UIEditMenuInteractionAnimating) {
            (textView as? CoveMessageSelectionTextView)?.nativeMenuChanged(true)
        }
        func textView(_ textView: UITextView, willDismissEditMenuWith animator: any UIEditMenuInteractionAnimating) {
            (textView as? CoveMessageSelectionTextView)?.nativeMenuChanged(false)
        }
        func textView(_ textView: UITextView, editMenuForTextIn range: NSRange,
                      suggestedActions: [UIMenuElement]) -> UIMenu? {
            func item(_ action: CoveMessageSelectionAction) -> UIAction {
                UIAction(title: action.title, image: UIImage(systemName: action.symbol),
                         attributes: action.enabled ? [] : .disabled) { _ in action.perform() }
            }
            // Like CCC: keep UIKit's Copy (and its range/handles) first. Whole
            // message actions must never replace or restart a native selection.
            var extras: [UIMenuElement] = actions.filter { !$0.secondary }.map(item)
            let more = actions.filter { $0.secondary }.map(item)
            if !more.isEmpty {
                extras.append(UIMenu(title: "更多消息操作", image: UIImage(systemName: "ellipsis.circle"), children: more))
            }
            return UIMenu(children: suggestedActions + (extras.isEmpty ? [] : [UIMenu(options: .displayInline, children: extras)]))
        }
        func textView(_ textView: UITextView, shouldInteractWith URL: URL,
                      in characterRange: NSRange, interaction: UITextItemInteraction) -> Bool {
            MarkdownImageReferences.permitsLink(URL)
        }
    }

    @MainActor private static let attributedCache: NSCache<NSString, NSAttributedString> = {
        let value = NSCache<NSString, NSAttributedString>()
        value.countLimit = 128; value.totalCostLimit = 4 * 1024 * 1024
        return value
    }()

    @MainActor private static func attributed(_ source: String, mode: CoveNativeTextMode, search: String,
                                             size: CGFloat, bold: Bool, syntax: NSAttributedString?, key: String) -> NSAttributedString {
        if syntax == nil, let cached = attributedCache.object(forKey: key as NSString) { return cached }
        let output = NSMutableAttributedString(string: "")
        let color = UIColor(CoveStyle.text)
        if mode == .markdown {
            let document = CoveNativeMessageDocument.cached(source)
            // Callers only choose this path after a successful structural parse.
            // A failed parse never displays Markdown source as ordinary prose.
            guard document.supported else { return output }
            var blockRanges: [Int: NSRange] = [:]
            var headings: [Int: Int] = [:]
            for run in document.runs {
                let scale: CGFloat = [1: 1.2, 2: 1.12, 3: 1.06, 4: 1.05, 5: 1, 6: 1][run.heading] ?? 1
                let isCode = run.inline.contains(.code)
                let weight: UIFont.Weight = bold || run.heading > 0 || run.inline.contains(.stronglyEmphasized) ? .semibold : .regular
                var font = isCode ? UIFont.monospacedSystemFont(ofSize: size * 0.88, weight: weight)
                                  : UIFont.systemFont(ofSize: size * scale, weight: weight)
                if run.inline.contains(.emphasized), let descriptor = font.fontDescriptor.withSymbolicTraits(font.fontDescriptor.symbolicTraits.union(.traitItalic)) {
                    font = UIFont(descriptor: descriptor, size: font.pointSize)
                }
                var attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
                if isCode { attributes[.backgroundColor] = UIColor.tertiarySystemFill }
                if run.inline.contains(.strikethrough) { attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
                if let url = run.link, MarkdownImageReferences.permitsLink(url) { attributes[.link] = url }
                let range = NSRange(location: output.length, length: (run.text as NSString).length)
                output.append(NSAttributedString(string: run.text, attributes: attributes))
                if let old = blockRanges[run.block] { blockRanges[run.block] = NSUnionRange(old, range) }
                else { blockRanges[run.block] = range }
                headings[run.block] = max(headings[run.block] ?? 0, run.heading)
            }
            for (block, range) in blockRanges {
                let paragraph = NSMutableParagraphStyle()
                paragraph.lineSpacing = size * 0.04
                paragraph.paragraphSpacing = NSMaxRange(range) < output.length ? (headings[block] == 0 ? 5 : 4) : 0
                paragraph.paragraphSpacingBefore = (headings[block] ?? 0) > 0 ? 6 : 0
                output.addAttribute(.paragraphStyle, value: paragraph, range: range)
            }
        } else {
            let font = mode == .code ? UIFont.monospacedSystemFont(ofSize: size, weight: .regular)
                                    : UIFont.systemFont(ofSize: size, weight: bold ? .semibold : .regular)
            output.append(NSAttributedString(string: source, attributes: [.font: font, .foregroundColor: color]))
            if let syntax, syntax.string == source {
                syntax.enumerateAttribute(.foregroundColor, in: NSRange(location: 0, length: syntax.length)) { value, range, _ in
                    if let value { output.addAttribute(.foregroundColor, value: value, range: range) }
                }
            }
            for range in CoveSearchHighlight.ranges(in: source, query: search) {
                output.addAttributes([.backgroundColor: UIColor.systemYellow.withAlphaComponent(0.8), .foregroundColor: UIColor.black], range: NSRange(range, in: source))
            }
        }
        let immutable = NSAttributedString(attributedString: output)
        if syntax == nil { attributedCache.setObject(immutable, forKey: key as NSString, cost: source.utf8.count * 2) }
        return immutable
    }
}

/// Explicit in-bubble selection uses one immutable document even for GFM
/// tables, code or interactive cards. Finishing restores the live rich view.
@MainActor final class CoveWholeSelection {
    let source: String
    let startWithAll: Bool
    weak var view: UITextView?
    init(source: String, all: Bool) { self.source = source; startWithAll = all }
    func selectAll() {
        guard let view else { return }
        view.becomeFirstResponder()
        view.selectedRange = NSRange(location: 0, length: view.textStorage.length)
    }
    func copySelection() -> Bool {
        guard let view, let range = view.selectedTextRange,
              let text = view.text(in: range), !text.isEmpty else { return false }
        UIPasteboard.general.string = text
        return true
    }
}

struct CoveWholeMessageText: View {
    let session: CoveWholeSelection
    var body: some View {
        CoveSelectableMessageText(source: session.source, selectionSession: session)
            .id(ObjectIdentifier(session))
    }
}

final class CoveMessageSelectionTextView: UITextView {
    // UIKit sometimes ends a stationary long press in a read-only text view
    // without offering its edit menu. Keep native handles and let UIKit win
    // whenever it did present one; otherwise anchor a range-only copy at the finger.
    private var nativeMenuPresented = false
    private var lastNativeMenu = Date.distantPast
    private lazy var rangeMenu = UIEditMenuInteraction(delegate: self)
    private var pressAnchor: CGPoint?
    func installCopyFallback() {
        addInteraction(rangeMenu)
        let press = UILongPressGestureRecognizer(target: self, action: #selector(copyPress(_:)))
        press.minimumPressDuration = 0.48
        press.cancelsTouchesInView = false
        press.delegate = self
        addGestureRecognizer(press)
    }
    func nativeMenuChanged(_ shown: Bool) {
        nativeMenuPresented = shown
        if shown { lastNativeMenu = Date() }
    }
    @objc private func copyPress(_ press: UILongPressGestureRecognizer) {
        let point = press.location(in: self)
        switch press.state {
        case .began:
            pressAnchor = point
        case .ended:
            guard let anchor = pressAnchor else { return }
            pressAnchor = nil
            guard hypot(point.x - anchor.x, point.y - anchor.y) < 12 else { return }
            let start = Date()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.16) { [weak self] in
                guard let self, self.window != nil, !self.nativeMenuPresented,
                      self.lastNativeMenu < start.addingTimeInterval(-0.6),
                      let pos = self.closestPosition(to: anchor) else { return }
                let idx = self.offset(from: self.beginningOfDocument, to: pos)
                guard idx >= 0, idx < self.textStorage.length,
                      self.textStorage.attribute(.link, at: idx, effectiveRange: nil) == nil else { return }
                let previous = self.selectedRange
                self.becomeFirstResponder()
                if previous.length == 0 || !NSLocationInRange(idx, previous) {
                    if let word = self.tokenizer.rangeEnclosingPosition(pos, with: .word, inDirection: .storage(.forward)),
                       !word.isEmpty {
                        self.selectedTextRange = word
                    } else {
                        self.selectedRange = (self.textStorage.string as NSString).rangeOfComposedCharacterSequence(at: idx)
                    }
                }
                guard self.selectedRange.length > 0 else { return }
                self.rangeMenu.presentEditMenu(with: UIEditMenuConfiguration(identifier: nil, sourcePoint: anchor))
            }
        default: if press.state == .cancelled || press.state == .failed { pressAnchor = nil }
        }
    }
    weak var selectionSession: CoveWholeSelection?
    override func didMoveToWindow() {
        super.didMoveToWindow()
        applyInitialSelectionIfReady()
    }
    func applyInitialSelectionIfReady() {
        guard window != nil, let session = selectionSession, session.view !== self,
              textStorage.length > 0 else { return }
        session.view = self
        becomeFirstResponder()
        let length = session.startWithAll ? textStorage.length :
            (textStorage.string as NSString).rangeOfComposedCharacterSequence(at: 0).length
        selectedRange = NSRange(location: 0, length: length)
    }

    var contentKey: String?
    var syntaxSnapshot: NSAttributedString?
    static weak var active: CoveMessageSelectionTextView?
    static func hasSelection(at point: CGPoint) -> Bool {
        guard let active, active.isFirstResponder, active.selectedRange.length > 0, active.window != nil else { return false }
        return active.bounds.insetBy(dx: -24, dy: -24).contains(active.convert(point, from: nil))
    }
}

extension CoveMessageSelectionTextView: UIGestureRecognizerDelegate, UIEditMenuInteractionDelegate {
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool { true }

    func editMenuInteraction(_ interaction: UIEditMenuInteraction, menuFor configuration: UIEditMenuConfiguration,
                             suggestedActions: [UIMenuElement]) -> UIMenu? {
        let copy = UIAction(title: "复制", image: UIImage(systemName: "doc.on.doc")) { [weak self] _ in
            guard let self, let range = self.selectedTextRange,
                  let value = self.text(in: range), !value.isEmpty else { return }
            UIPasteboard.general.string = value
        }
        return self.delegate?.textView?(self, editMenuForTextIn: selectedRange, suggestedActions: [copy])
            ?? UIMenu(children: [copy])
    }
}
