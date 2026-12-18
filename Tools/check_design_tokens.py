#!/usr/bin/env python3
"""检查界面代码里有没有写死的颜色、字体、间距和圆角。

检查范围：App 外壳（App/NotesApp）、文字编辑器（NoteEditor）和手写（NoteInk）。
界面样式一律用 NoteDesign 的设计变量（NoteColor、NoteFont、NoteSpacing、NoteRadius、NoteMaterial），
用法见 docs/02-技术架构.md 第 2 节末尾。这里用正则拦住最常见的写死写法，不求拦住所有情况。
SwiftUI 和 AppKit 的写法都查：AppKit 里颜色取 `NoteColor.<名字>.nsColor`（图层用 `cgColor(in:)`），
字体取 `NoteFont.<名字>.nsFont`。`NSColor`、`NSFont` 当类型名用（参数、返回值的类型）不算写死。

另外检查固定强调色（docs/04 第 3.2 节）：突出按钮（`.borderedProminent`、`.glassProminent`）、开关和勾选框
（`Toggle`）、分段控件（`.segmented`）把 tint 当填充色，上面放白字，深色下要用更深的 `accentFill`，
所以这些控件后面几行之内要带 `.noteFillTint()`。

不检查的：`spacing: 0`，栏宽、窗口最小尺寸、`equalToConstant:` 这类布局尺寸，
自己画的图形的几何尺寸（圆点半径、对勾路径、线宽），SF Symbols 图标名。
存在数据里的颜色（笔迹颜色、高亮的颜色名）是用户数据，不是界面样式，在行尾标上例外。
确实需要例外的行，在行尾加注释 `// design-tokens: allow（理由）`。

只用 Python 标准库。用法：python3 Tools/check_design_tokens.py
"""

import pathlib
import re
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
SOURCES = [
    ROOT / "App" / "NotesApp",
    ROOT / "Packages" / "NoteKit" / "Sources" / "NoteEditor",
    ROOT / "Packages" / "NoteKit" / "Sources" / "NoteInk",
]
ALLOW_MARK = "design-tokens: allow"
STRING_LITERAL = re.compile(r'"(?:\\.|[^"\\])*"')

# NSColor 的系统语义色（AppKit 用 `.labelColor`、`NSColor.separatorColor` 这样写）
SYSTEM_SEMANTIC_COLORS = (
    "labelColor|secondaryLabelColor|tertiaryLabelColor|quaternaryLabelColor|quinaryLabelColor"
    "|textColor|placeholderTextColor|selectedTextColor|textBackgroundColor|selectedTextBackgroundColor"
    "|unemphasizedSelectedTextColor|unemphasizedSelectedTextBackgroundColor|keyboardFocusIndicatorColor"
    "|linkColor|separatorColor|gridColor|headerTextColor|findHighlightColor|highlightColor|shadowColor"
    "|selectedContentBackgroundColor|unemphasizedSelectedContentBackgroundColor|selectedMenuItemTextColor"
    "|controlAccentColor|controlColor|controlBackgroundColor|controlTextColor|disabledControlTextColor"
    "|selectedControlColor|selectedControlTextColor|alternateSelectedControlTextColor"
    "|windowBackgroundColor|windowFrameTextColor|underPageBackgroundColor|alternatingContentBackgroundColors"
)
# 固定色名（`.white`、`.gray` 等）；`.clear` 是透明，不算颜色
FIXED_COLORS = "white|black|gray|darkGray|lightGray|red|green|blue|orange|yellow|purple|brown|cyan|magenta"
# NSFont 的系统字体工厂方法
SYSTEM_FONT_FACTORIES = (
    "systemFont|boldSystemFont|monospacedSystemFont|monospacedDigitSystemFont|preferredFont"
    "|labelFont|messageFont|menuFont|menuBarFont|titleBarFont|toolTipsFont|controlContentFont|paletteFont"
    "|userFont|userFixedPitchFont"
)

RULES = [
    # 颜色
    (
        re.compile(rf"\bNSColor\s*(?:\(|\.\s*(?!clear\b)\w)"),
        "颜色用 NoteColor.<名字>.nsColor，不要直接用 NSColor 的颜色",
    ),
    (re.compile(rf"\bCGColor\s*(?:\(|\.\s*(?:{FIXED_COLORS}|clear)\b)"), "颜色用 NoteColor，图层用 NoteColor.<名字>.cgColor(in:)"),
    (re.compile(r"(?<![\w.])Color\s*[.(]"), "颜色用 NoteColor，不要直接用 SwiftUI 的 Color"),
    (
        re.compile(
            r"\.(?:foregroundStyle|foregroundColor|background|tint|fill|stroke|strokeBorder|border)\(\s*\.[a-z]"
        ),
        "颜色用 NoteColor、材质用 NoteMaterial，不要用 .secondary、.tint、.bar 这类系统样式",
    ),
    # `textColor = .labelColor`、`[.foregroundColor: .white]` 这类赋值
    (re.compile(r"[cC]olor\s*[:=]\s*\.[a-z]"), "颜色用 NoteColor"),
    # `.labelColor`、`return .secondaryLabelColor` 这类系统语义色
    # （`field.textColor = …` 这类同名属性不算）
    (re.compile(rf"\.(?:{SYSTEM_SEMANTIC_COLORS})\b(?!\s*[=(:])"), "颜色用 NoteColor，不要直接用系统语义色"),
    (
        re.compile(
            r"\.system(?:Red|Orange|Yellow|Green|Mint|Teal|Cyan|Blue|Indigo|Purple|Pink|Brown|Gray)\b"
            r"|\.(?:quinary|quaternary|tertiary|secondary)?[sS]ystemFill\b"
        ),
        "颜色用 NoteColor，不要直接用系统调色板",
    ),
    # 半透明要做成单独的颜色变量，不在用的地方临时调
    (re.compile(r"\.withAlphaComponent\("), "半透明的颜色在 NoteColor 里加变量，不要临时调透明度"),
    # 字体
    (re.compile(rf"\bNSFont\s*\(\s*name:|\.(?:{SYSTEM_FONT_FACTORIES})\s*\("), "字体用 NoteFont.<名字>.nsFont"),
    (re.compile(r"\b(?:ofSize|size):\s*\d"), "字号用 NoteFont，不要写死"),
    (re.compile(r"\.font\(\s*\.|\bFont\s*\.\s*system\b"), "字体用 NoteFont.<名字>.font"),
    # 间距
    (re.compile(r"\bspacing:\s*(?!0\b)\d"), "间距用 NoteSpacing（spacing: 0 除外）"),
    (re.compile(r"\.padding\((?:[^()]*,)?\s*\d"), "内边距用 NoteSpacing"),
    # AppKit 约束里的边距（`equalToConstant:` 是尺寸，不算）
    (re.compile(r"\bconstant:\s*-?\s*(?!0\b)\d"), "约束里的边距用 NoteSpacing"),
    # 圆角
    (re.compile(r"cornerRadius\s*[:=]\s*\d"), "圆角用 NoteRadius"),
]


# 把 tint 当填充色的控件，要带 noteFillTint()
FILL_CONTROLS = re.compile(r"\.borderedProminent\b|\.glassProminent\b|\bToggle\s*[({]|\.segmented\b")
FILL_TINT = ".noteFillTint()"
# 控件所在行和后面几行之内要出现 noteFillTint()（修饰写在控件后面，标签闭包可能占几行）
FILL_TINT_WINDOW = 12


def main() -> int:
    errors = []
    for source in SOURCES:
        for file in sorted(source.rglob("*.swift")):
            lines = file.read_text(encoding="utf-8").splitlines()
            for lineno, line in enumerate(lines, 1):
                code = line.strip()
                if code.startswith("//") or ALLOW_MARK in line:
                    continue
                code = STRING_LITERAL.sub('""', code)  # 字符串里的字不算代码
                for pattern, message in RULES:
                    if pattern.search(code):
                        errors.append(f"{file.relative_to(ROOT)}:{lineno}：{message}\n    {code}")
                        break  # 一行只报第一条
                else:
                    if FILL_CONTROLS.search(code):
                        window = lines[lineno - 1 : lineno - 1 + FILL_TINT_WINDOW]
                        if not any(FILL_TINT in later for later in window):
                            errors.append(
                                f"{file.relative_to(ROOT)}:{lineno}：突出按钮、开关、勾选框、分段控件要加 "
                                f".noteFillTint()（docs/04 第 3.2 节）\n    {code}"
                            )
    names = "、".join(source.name for source in SOURCES)
    if errors:
        print(f"设计变量检查失败（{names}）：")
        for error in errors:
            print("  - " + error)
        return 1
    print(f"设计变量检查通过（{names}）")
    return 0


if __name__ == "__main__":
    sys.exit(main())
