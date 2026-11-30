# 常用命令。第一次拉代码后运行 `make bootstrap`。
PACKAGE := Packages/NoteKit
DERIVED := .build/DerivedData

.PHONY: bootstrap project build test lint format check-deps ci run

bootstrap: ## 安装工具并生成 Xcode 工程
	@command -v xcodegen >/dev/null || brew install xcodegen
	$(MAKE) project

project: ## 根据 App/project.yml 生成 App/NotesApp.xcodeproj
	cd App && xcodegen generate

build: project ## 编译 App
	xcodebuild -project App/NotesApp.xcodeproj -scheme NotesApp -configuration Debug \
		-derivedDataPath $(DERIVED) build SWIFT_TREAT_WARNINGS_AS_ERRORS=YES

test: ## 运行 NoteKit 全部测试（警告视为错误）
	cd $(PACKAGE) && swift test -Xswiftc -warnings-as-errors

lint: ## 检查代码格式
	swift format lint --strict --recursive --parallel App/NotesApp $(PACKAGE)/Sources $(PACKAGE)/Tests $(PACKAGE)/Package.swift

format: ## 自动格式化
	swift format --in-place --recursive --parallel App/NotesApp $(PACKAGE)/Sources $(PACKAGE)/Tests $(PACKAGE)/Package.swift

check-deps: ## 检查模块依赖有没有越界
	python3 Tools/check_module_deps.py

ci: check-deps lint test build ## CI 跑的全部检查

run: build ## 编译并打开 App
	open $(DERIVED)/Build/Products/Debug/NotesApp.app
