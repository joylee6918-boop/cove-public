"""Actual Foundation parser fixture; no UIKit launch, simulator, network or account use."""
from pathlib import Path
import subprocess
import tempfile
root = Path(__file__).resolve().parents[2]
source = (root / 'ios/Cove/MarkdownMessageView.swift').read_text()
start = source.index('final class CoveNativeMessageDocument {')
end = source.index('\nprivate enum CoveNativeTextMode', start)
fixture = 'let prose = CoveNativeMessageDocument("第一行\\n第二行 👩🏽\u200d💻\\n\\n# 标题\\n\\n第三段 **加粗** 和 *斜体*、`code`、~~删除~~ [链接](https://example.com)")\nprecondition(prose.supported)\nprecondition(prose.string == "第一行\\n第二行 👩🏽\u200d💻\\n标题\\n第三段 加粗 和 斜体、code、删除 链接")\nprecondition(prose.runs.contains { $0.heading == 1 && $0.text == "标题" })\nprecondition(prose.runs.contains { $0.text == "加粗" && $0.inline.contains(.stronglyEmphasized) })\nprecondition(prose.runs.contains { $0.text == "斜体" && $0.inline.contains(.emphasized) })\nprecondition(prose.runs.contains { $0.text == "code" && $0.inline.contains(.code) })\nprecondition(prose.runs.contains { $0.text == "删除" && $0.inline.contains(.strikethrough) })\nprecondition(prose.runs.contains { $0.text == "链接" && $0.link?.absoluteString == "https://example.com" })\nlet needle = "👩🏽\u200d💻"\nlet swiftRange = prose.string.range(of: needle)!\nlet utf16Range = NSRange(swiftRange, in: prose.string)\nprecondition((prose.string as NSString).substring(with: utf16Range) == needle)\nprecondition(CoveNativeMessageDocument("开头\\n\\n- 第一项\\n- 第二项\\n\\n结尾").string == "开头\\n• 第一项\\n• 第二项\\n结尾")\nfor complex in ["- [ ] 任务", "```swift\\nlet x = 1\\n```", "```widget\\n{\\"a\\":1}\\n```", "![图片](https://example.com/x.png)", "<b>HTML</b>", "| a | b |\\n|---|---|\\n|1|2|"] {\n    precondition(!CoveNativeMessageDocument(complex).supported, "Complex GFM must remain in MarkdownUI")\n}\nlet hardBreak = CoveNativeMessageDocument("第一行  \\n第二行")\nprecondition(hardBreak.string == "第一行\\n第二行")\nlet escaped = CoveNativeMessageDocument("\\\\*原字面星号\\\\* 与 中文")\nprecondition(escaped.string == "*原字面星号* 与 中文")\nprecondition(CoveNativeMessageDocument("2 < 3").string == "2 < 3")\nlet autolink = CoveNativeMessageDocument("<https://example.com>")\nprecondition(autolink.supported && autolink.runs.first?.link?.absoluteString == "https://example.com")\nprecondition(CoveNativeMessageDocument("`<b>`").supported)\nprint("PASS: actual Foundation Markdown document parser; soft/hard breaks, paragraphs/headings, Chinese+emoji UTF16, bold/italic/code/strike/link, unsupported complex GFM retained")\n'
with tempfile.TemporaryDirectory(prefix='cove-native-selection-') as tmp:
    path = Path(tmp) / 'check.swift'
    path.write_text('import Foundation\n' + source[start:end] + '\n' + fixture)
    subprocess.run(['swift', str(path)], check=True)
# Selection actions and layout must stay in the bubble and native responder.
views = (root / 'ios/Cove/Views.swift').read_text()
assert '.coveMessageContextMenu(enabled: !usesNativeSelection)' in views
assert 'current is CoveMessageSelectionTextView' in views
assert 'children: suggestedActions +' in source and 'override func copy' not in source
assert 'guard view.contentKey != key || !sameSyntax else { return }' in source
assert 'ceil(natural.width) + 1' in source
assert "view.applyInitialSelectionIfReady()" in source and "let session = selectionSession" in source
