#if DEBUG
    import AppKit
    import NoteCore
    import NoteInk
    import PencilKit

    /// 调试菜单：生成一批示例笔记，用来实机看列表分组、几千篇时的滚动、侧栏的层级、卡片的摘要和缩略图。
    /// 只在 Debug 编译里有。每 7 篇有一篇带图片（每 41 篇有一篇只有图片），每 17 篇有一篇手写，每 97 篇有一篇加密。
    /// 示例笔记都带 `sampleTag` 标签，以后可以按标签找出来删掉。
    extension AppShellModel {
        static let sampleTag = "示例"

        /// 生成之前先确认：Debug 版和正式版是同一个 bundle id，`make run` 打开的就是平时用的笔记库
        static func confirmSampleNotes(count: Int) -> Bool {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "往现在的笔记库里加 \(count) 篇示例笔记？"
            alert.informativeText =
                "调试版和正式版用的是同一个笔记库。会新建“工作”“项目 A”“周会”“个人”“读书” 5 个笔记本，"
                + "示例笔记都带“\(sampleTag)”标签，以后可以在侧栏按这个标签找出来删掉。"
            alert.addButton(withTitle: "生成")
            alert.addButton(withTitle: "取消").keyEquivalent = "\u{1b}"
            return alert.runModal() == .alertFirstButtonReturn
        }

        func createSampleNotes(count: Int) async {
            let repository = dependencies.repository
            do {
                func notebook(_ name: String, parent: NotebookID?, after: String?) async throws -> Notebook {
                    let notebook = Notebook(parentID: parent, name: name, sortKey: SortKey.between(after, nil))
                    try await repository.save(notebook)
                    return notebook
                }
                let lastTopKey = notebooks.filter { $0.parentID == nil }.last?.sortKey
                let work = try await notebook("工作", parent: nil, after: lastTopKey)
                let project = try await notebook("项目 A", parent: work.id, after: nil)
                let meeting = try await notebook("周会", parent: work.id, after: project.sortKey)
                let personal = try await notebook("个人", parent: nil, after: work.sortKey)
                let reading = try await notebook("读书", parent: nil, after: personal.sortKey)
                let books = [project, meeting, personal, reading, work]
                let tags = ["会议", "想法", "读书", "旅行", "工作/项目a", "工作/周报"]
                let titles = [
                    "项目 A 需求评审", "周会纪要", "竞品调研：中文搜索体验", "读书笔记：《如何阅读一本书》", "京都五日行程",
                    "首页结构草图", "Swift 并发的几个坑", "下周计划", "灵感随手记", "TextKit 2 排版测试",
                ]
                let sentences = [
                    "本次评审的目标是确定 M1 的范围：编辑器、搜索、快速记录三块必须在月底前完成。",
                    "上周完成：设计变量接入、附件存储。本周重点：接入真实存储，周五前出界面设计稿。",
                    "对比了五款笔记软件：大部分把“笔记”拆成两个单字去搜，结果噪音很大。",
                    "检视阅读：先花十五分钟看目录、序言和索引，判断这本书值不值得精读。",
                    "Mixed 中英文 content to check line wrapping in the list card snippet.",
                ]
                let images = try await sampleImages()
                let drawing = InkDrawingCodec.encode(Self.sampleDrawing())
                let now = Date.now
                let ink = dependencies.ink
                let bookIDs = books.map(\.id)
                let sampleTag = Self.sampleTag
                // 在后台写：放在主线程上的话，每写一篇都要等列表刷新完，几千篇的库里会非常慢
                try await Task.detached(priority: .userInitiated) {
                    for index in 0..<count {
                        // 越往后越旧：前几篇是今天，接着是本周，其余散在过去几个月
                        let age: TimeInterval =
                            index < 3 ? Double(index) * 1500 : index < 8 ? Double(index) * 36000 : Double(index) * 5400
                        let date = now.addingTimeInterval(-age)
                        let kind: NoteKind = index % 17 == 5 ? .handwriting : .document
                        let note = Note(
                            notebookID: bookIDs[index % bookIDs.count],
                            kind: kind,
                            title: "\(titles[index % titles.count]) \(index + 1)",
                            tags: index % 3 == 0 ? [sampleTag, tags[(index / 3) % tags.count]] : [sampleTag],
                            isPinned: index == 1 || index == 9,
                            isLocked: index % 97 == 11,
                            createdAt: date,
                            updatedAt: date
                        )
                        let key = SortKey.between(nil, nil)
                        let blocks: [Block]
                        switch kind {
                        case .handwriting:
                            let canvas = InkRef(width: 800, height: 1100, paper: .lined)
                            try await ink.save(canvas.drawingID, data: drawing)
                            blocks = [Block(noteID: note.id, sortKey: key, content: .ink(canvas))]
                        default:
                            let image = images[index % images.count]
                            let text = Block(
                                noteID: note.id, sortKey: key,
                                content: .paragraph(RichText(sentences[index % sentences.count])))
                            let picture = Block(
                                noteID: note.id, sortKey: SortKey.between(key, nil), content: .image(image, width: nil))
                            blocks = index % 41 == 9 ? [picture] : index % 7 == 2 ? [text, picture] : [text]
                        }
                        try await repository.create(note, blocks: blocks)
                    }
                }.value
                await loadNotebooks()
            } catch {
                errorMessage = "示例笔记没生成完：\(error.localizedDescription)"
            }
        }

        /// 两张示例图片：横的和竖的，看缩略图是不是等比填满。只画色块，不写字
        private func sampleImages() async throws -> [AttachmentRef] {
            var refs: [AttachmentRef] = []
            for (index, size) in [CGSize(width: 640, height: 360), CGSize(width: 300, height: 520)].enumerated() {
                guard
                    let context = CGContext(
                        data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8,
                        bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
                else { continue }
                let sky = CGColor(srgbRed: 0.96, green: 0.72, blue: 0.55, alpha: 1)  // design-tokens: allow（示例图片的内容）
                let hills = CGColor(srgbRed: 0.42, green: 0.2, blue: 0.22, alpha: 1)  // design-tokens: allow（示例图片的内容）
                context.setFillColor(sky)
                context.fill(CGRect(origin: .zero, size: size))
                context.setFillColor(hills)
                context.move(to: CGPoint(x: 0, y: 0))
                context.addLine(to: CGPoint(x: 0, y: size.height * 0.35))
                context.addLine(to: CGPoint(x: size.width * 0.3, y: size.height * 0.6))
                context.addLine(to: CGPoint(x: size.width * 0.55, y: size.height * 0.3))
                context.addLine(to: CGPoint(x: size.width * 0.8, y: size.height * 0.55))
                context.addLine(to: CGPoint(x: size.width, y: size.height * 0.4))
                context.addLine(to: CGPoint(x: size.width, y: 0))
                context.fillPath()
                guard let image = context.makeImage(),
                    let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
                else { continue }
                refs.append(
                    try await dependencies.attachments.importData(
                        png, fileName: "sample-\(index + 1).png", mimeType: "image/png"))
            }
            return refs
        }

        /// 示例手写：一个大框、两条线、一个小框，像设计稿里的“首页结构草图”
        private static func sampleDrawing() -> PKDrawing {
            let brush = InkBrush()
            func stroke(_ points: [CGPoint]) -> PKStroke? {
                let samples = points.enumerated().map { InkSample(location: $1, timestamp: Double($0) * 0.01) }
                return InkStrokeConverter.makeStroke(from: samples, brush: brush, creationDate: .now)
            }
            func box(_ rect: CGRect) -> [CGPoint] {
                [
                    rect.origin, CGPoint(x: rect.maxX, y: rect.minY), CGPoint(x: rect.maxX, y: rect.maxY),
                    CGPoint(x: rect.minX, y: rect.maxY), rect.origin,
                ]
            }
            let strokes = [
                stroke(box(CGRect(x: 120, y: 120, width: 420, height: 90))),
                stroke([CGPoint(x: 120, y: 260), CGPoint(x: 290, y: 260)]),
                stroke([CGPoint(x: 120, y: 310), CGPoint(x: 260, y: 310)]),
                stroke(box(CGRect(x: 340, y: 240, width: 200, height: 150))),
            ]
            return PKDrawing(strokes: strokes.compactMap { $0 })
        }
    }
#endif
