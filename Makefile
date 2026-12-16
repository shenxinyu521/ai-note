# 常用命令。第一次拉代码后运行 `make bootstrap`。
PACKAGE := Packages/NoteKit
DERIVED := .build/DerivedData

.PHONY: bootstrap project build test test-app lint format check-deps ci run

bootstrap: ## 安装工具并生成 Xcode 工程
	@command -v xcodegen >/dev/null || brew install xcodegen
	$(MAKE) project

project: ## 根据 App/project.yml 生成 App/NotesApp.xcodeproj
	cd App && xcodegen generate

build: project ## 编译 App（自有代码警告视为错误，依赖库不受影响）
	xcodebuild -project App/NotesApp.xcodeproj -scheme NotesApp -configuration Debug \
		-derivedDataPath $(DERIVED) build

test: ## 运行 NoteKit 全部测试（警告视为错误，由 Package.swift 按 target 设置）
	cd $(PACKAGE) && swift test

test-app: project ## 运行 App 单元测试（会编译 App，自有代码警告视为错误）
	xcodebuild -project App/NotesApp.xcodeproj -scheme NotesApp -configuration Debug \
		-derivedDataPath $(DERIVED) test

lint: ## 检查代码格式
	swift format lint --strict --recursive --parallel App/NotesApp App/NotesAppTests $(PACKAGE)/Sources $(PACKAGE)/Tests $(PACKAGE)/Package.swift
	python3 Tools/check_design_tokens.py

format: ## 自动格式化
	swift format --in-place --recursive --parallel App/NotesApp App/NotesAppTests $(PACKAGE)/Sources $(PACKAGE)/Tests $(PACKAGE)/Package.swift

check-deps: ## 检查模块依赖有没有越界
	python3 Tools/check_module_deps.py

ci: check-deps lint test test-app ## CI 跑的全部检查（test-app 已包含编译 App）

run: build ## 编译并打开 App
	open $(DERIVED)/Build/Products/Debug/NotesApp.app
