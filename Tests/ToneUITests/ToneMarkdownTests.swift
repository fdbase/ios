import Foundation
import Testing
import ToneUI

@Suite("ToneMarkdown Block Parser & O(1)/token Incremental Streaming")
struct ToneMarkdownTests {
    @Test("Fenced code blocks protect internal # comments and - flags, and GFM tables/lists parse accurately")
    func parsesCodeFencesTablesAndLists() {
        let sample = """
        # 部署检查报告

        以下是执行脚本：

        ```bash
        # 这里的注释绝不能被解析成 H1 标题
        -f --force
        echo "done"
        ```

        | 指标 | 当前值 | 状态 |
        | :--- | ---: | :---: |
        | 延迟 | 12ms | 正常 |
        | 错误率 | 0.01% | 稳定 |

        - [x] 校验签名
        - [ ] 推送变更
        """

        let blocks = ToneMarkdownParser.parse(sample)
        #expect(blocks.count == 5)
        #expect(blocks[0].kind == .heading(level: 1, text: "部署检查报告"))
        #expect(blocks[1].kind == .paragraph(text: "以下是执行脚本："))
        #expect(
            blocks[2].kind == .codeBlock(
                language: "bash",
                code: "# 这里的注释绝不能被解析成 H1 标题\n-f --force\necho \"done\"",
                isClosed: true
            )
        )
        #expect(
            blocks[3].kind == .table(
                headers: ["指标", "当前值", "状态"],
                alignments: [.leading, .trailing, .center],
                rows: [
                    ["延迟", "12ms", "正常"],
                    ["错误率", "0.01%", "稳定"],
                ]
            )
        )
        if case let .list(items) = blocks[4].kind {
            #expect(items.count == 2)
            #expect(items[0].taskChecked == true)
            #expect(items[0].text == "校验签名")
            #expect(items[1].taskChecked == false)
            #expect(items[1].text == "推送变更")
        } else {
            Issue.record("Expected trailing task list block, got \(blocks[4].kind)")
        }
    }

    @Test("StreamingMarkdownAccumulator freezes closed blocks in O(1)/token with invariant IDs and exact full-parse parity")
    func incrementalAccumulatorFreezesBlocksInConstantTime() {
        var chunks: [String] = []
        for idx in 1...40 {
            chunks.append(
                """
                ## 章节 \(idx)

                第 \(idx) 段说明文字，包含 **重点指标** 与 `code_\(idx)`。

                ```swift
                // 代码块 \(idx)
                let metric\(idx) = \(idx * 10)
                ```


                """
            )
        }
        chunks.append(
            """
            | 阶段 | 耗时 |
            | :--- | ---: |
            | 解析 | 0.4ms |
            | 渲染 | 1.1ms |
            """
        )
        let fullDocument = chunks.joined()

        var accumulator = StreamingMarkdownAccumulator()
        var firstFrozenID: String?

        // Stream in tiny 5-character SSE deltas simulating rapid 120Hz token arrivals
        var cursor = fullDocument.startIndex
        while cursor < fullDocument.endIndex {
            let next = fullDocument.index(cursor, offsetBy: 5, limitedBy: fullDocument.endIndex) ?? fullDocument.endIndex
            accumulator.append(String(fullDocument[cursor..<next]))
            if firstFrozenID == nil, let first = accumulator.frozenBlocks.first {
                firstFrozenID = first.id
            }
            cursor = next
        }

        // 1. Frozen blocks count must absorb almost the entire 40-section document
        #expect(accumulator.frozenBlocks.count >= 115)
        #expect(accumulator.frozenBlocks.first?.id == firstFrozenID)

        // 2. O(1)/token proof: final delta only re-parsed the tiny active tail (< 512 bytes),
        //    even though rawText exceeds 5,000 UTF-8 bytes!
        #expect(accumulator.rawText.utf8.count > 5_000)
        #expect(accumulator.lastReparsedUTF8Bytes < 512)

        // 3. Exact AST parity between incremental streaming blocks and full-document parse
        let fullParsed = ToneMarkdownParser.parse(fullDocument)
        #expect(accumulator.blocks == fullParsed)
    }
}
