#!/usr/bin/env python3
"""检查 NoteKit 的模块依赖有没有越界（规则见 docs/02-技术架构.md 第 2 节）。

检查两处：
1. Package.swift 里声明的 target 依赖；
2. 源码里的 import 语句（防止绕过声明偷偷 import）。

只用 Python 标准库。用法：python3 Tools/check_module_deps.py
"""

import json
import pathlib
import re
import subprocess
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
PACKAGE = ROOT / "Packages" / "NoteKit"

# 每个模块允许依赖的本包模块。改这张表需要 Claude 审批，并同步更新架构文档。
ALLOWED = {
    "NoteCore": set(),
    "NoteCoreTesting": {"NoteCore"},
    # 后端
    "NoteStore": {"NoteCore"},
    "NoteSearch": {"NoteCore", "NoteStore"},
    "NoteSync": {"NoteCore", "NoteStore"},
    "NoteAI": {"NoteCore", "NoteStore"},
    "NoteIO": {"NoteCore", "NoteStore"},
    # 前端：绝不能依赖后端模块
    "NoteDesign": set(),
    "NoteEditor": {"NoteCore", "NoteDesign"},
    "NoteInk": {"NoteCore", "NoteDesign"},
    "NoteCanvas": {"NoteCore", "NoteDesign", "NoteInk"},
}

# NoteCore 必须能直接用在 iOS 上：只允许这些系统框架
CORE_SYSTEM_IMPORTS = {"Foundation", "CryptoKit", "UniformTypeIdentifiers"}


def main() -> int:
    dump = subprocess.run(
        ["swift", "package", "dump-package"], cwd=PACKAGE, capture_output=True, text=True, check=True
    )
    targets = json.loads(dump.stdout)["targets"]
    local = {t["name"] for t in targets}
    errors = []

    for target in targets:
        name = target["name"]
        is_test = target["type"] == "test"
        if not is_test and name not in ALLOWED:
            errors.append(f"{name}：新模块，需要先在 ALLOWED 里登记允许的依赖")
            continue
        allowed = local if is_test else ALLOWED[name]

        declared = set()
        for dep in target.get("dependencies", []):
            for kind in ("byName", "target", "product"):
                if kind in dep:
                    declared.add(dep[kind][0])
        for dep in sorted(declared & local - allowed):
            errors.append(f"{name}：Package.swift 声明了不允许的依赖 {dep}")

        source_dir = PACKAGE / ("Tests" if is_test else "Sources") / name
        for file in sorted(source_dir.rglob("*.swift")):
            for lineno, line in enumerate(file.read_text(encoding="utf-8").splitlines(), 1):
                match = re.match(r"\s*(?:@\w+\s+)*import\s+(?:\w+\s+)?(\w+)", line)
                if not match:
                    continue
                module = match.group(1)
                where = f"{file.relative_to(ROOT)}:{lineno}"
                if module in local and module != name and module not in allowed:
                    errors.append(f"{where}：{name} 不能 import {module}")
                if name == "NoteCore" and module not in local and module not in CORE_SYSTEM_IMPORTS:
                    errors.append(f"{where}：NoteCore 只能使用 {sorted(CORE_SYSTEM_IMPORTS)}，不能 import {module}")

    if errors:
        print("模块依赖检查失败：")
        for error in errors:
            print("  - " + error)
        return 1
    print(f"模块依赖检查通过（{len(targets)} 个 target）")
    return 0


if __name__ == "__main__":
    sys.exit(main())
