#!/usr/bin/env python3
"""检查 App 外壳（App/NotesApp）里有没有写死的颜色、字体、间距和圆角。

外壳界面的样式一律用 NoteDesign 的设计变量（NoteColor、NoteFont、NoteSpacing、NoteRadius、NoteMaterial），
用法见 docs/02-技术架构.md 第 2 节末尾。这里用正则拦住最常见的写死写法，不求拦住所有情况。

不检查的：`spacing: 0`，栏宽、窗口最小尺寸这类布局尺寸（frame 等），SF Symbols 图标名。
确实需要例外的行，在行尾加注释 `// design-tokens: allow（理由）`。

只用 Python 标准库。用法：python3 Tools/check_design_tokens.py
"""

import pathlib
import re
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
SOURCES = ROOT / "App" / "NotesApp"
ALLOW_MARK = "design-tokens: allow"

RULES = [
    (re.compile(r"\bNSColor\b"), "颜色用 NoteColor.<名字>.nsColor，不要直接用 NSColor"),
    (re.compile(r"(?<![\w.])Color\s*[.(]"), "颜色用 NoteColor，不要直接用 SwiftUI 的 Color"),
    (
        re.compile(r"\.(?:foregroundStyle|foregroundColor|background|tint|fill|stroke|border)\(\s*\.[a-z]"),
        "颜色用 NoteColor、材质用 NoteMaterial，不要用 .secondary、.tint、.bar 这类系统样式",
    ),
    # `textColor = .labelColor`、`[.foregroundColor: .white]` 这类赋值
    (re.compile(r"[cC]olor\s*[:=]\s*\.[a-z]"), "颜色用 NoteColor"),
    # `.labelColor`、`.accentColor` 这类系统语义色（`.nsColor`、`.cgColor` 和属性名本身不算）
    (re.compile(r"\.(?!ns|cg)[a-z]\w*Color\b(?!\s*[=(:])"), "颜色用 NoteColor，不要直接用系统语义色"),
    (
        re.compile(r"\.system(?:Red|Orange|Yellow|Green|Mint|Teal|Cyan|Blue|Indigo|Purple|Pink|Brown|Gray)\b|SystemFill\b"),
        "颜色用 NoteColor，不要直接用系统调色板",
    ),
    (re.compile(r"\bNSFont\b"), "字体用 NoteFont.<名字>.nsFont，不要直接用 NSFont"),
    (re.compile(r"\.font\(\s*\.|\bFont\s*\.\s*system\b"), "字体用 NoteFont.<名字>.font"),
    (re.compile(r"\bspacing:\s*(?!0\b)\d"), "间距用 NoteSpacing（spacing: 0 除外）"),
    (re.compile(r"\.padding\((?:[^()]*,)?\s*\d"), "内边距用 NoteSpacing"),
    (re.compile(r"cornerRadius:\s*\d"), "圆角用 NoteRadius"),
]


def main() -> int:
    errors = []
    for file in sorted(SOURCES.rglob("*.swift")):
        for lineno, line in enumerate(file.read_text(encoding="utf-8").splitlines(), 1):
            code = line.strip()
            if code.startswith("//") or ALLOW_MARK in line:
                continue
            for pattern, message in RULES:
                if pattern.search(code):
                    errors.append(f"{file.relative_to(ROOT)}:{lineno}：{message}\n    {code}")
                    break  # 一行只报第一条
    if errors:
        print("设计变量检查失败：")
        for error in errors:
            print("  - " + error)
        return 1
    print("设计变量检查通过（App/NotesApp）")
    return 0


if __name__ == "__main__":
    sys.exit(main())
