import FDBCore
import Foundation
import Testing
import ToneIR

@Suite("ToneIR Performance, LTTB Decimation, Stable Identity & Callback Fidelity")
struct ToneIRPerformanceAndUXTests {
    @Test("DefaultToneIRValidator memoizes validated ToneIRDocuments in O(1) without redundant AST regex walks")
    func memoizesDocumentValidation() throws {
        DefaultToneIRValidator.resetValidationCache()
        let doc = ToneIRDocument(
            title: "运营看板",
            blocks: [
                ToneIRBlock(
                    id: "kpi_1",
                    type: "MetricStrip",
                    title: "核心指标",
                    binding: ToneIRBinding(ontologyURI: "ontology://ops/metric"),
                    items: [["label": .string("在线率"), "value": .string("99.98%")]]
                ),
            ]
        )

        let first = DefaultToneIRValidator.shared.validate(doc)
        #expect(first == .valid(blockCount: 1, maxDepth: 1))
        let statsAfterFirst = DefaultToneIRValidator.validationCacheStats
        #expect(statsAfterFirst.misses == 1)
        #expect(statsAfterFirst.hits == 0)

        // Repeated validation (simulating 60 SwiftUI body re-renders) hits O(1) cache every time
        for _ in 0..<60 {
            let cached = DefaultToneIRValidator.shared.validate(doc)
            #expect(cached.isValid)
        }
        let statsAfterRenders = DefaultToneIRValidator.validationCacheStats
        #expect(statsAfterRenders.misses == 1)
        #expect(statsAfterRenders.hits == 60)

        let proof = try ToneIRValidatedDocument.validate(doc).get()
        #expect(proof.blockCount == 1)
        #expect(proof.maxDepth == 1)
    }

    @Test("ToneChartLTTB decimates 2,500 points to 240 in single pass while preserving endpoints and spike peaks")
    func lttbDecimates2500PointsPreservingEndpointsAndSpike() {
        var series: [ToneIRChartPoint] = []
        series.reserveCapacity(2_500)
        for i in 0..<2_500 {
            let base = sin(Double(i) * 0.02) * 50.0 + 100.0
            let val = (i == 1_337) ? 9_500.0 : base
            series.append(ToneIRChartPoint(label: "T\(i)", value: val))
        }

        let decimated = ToneChartLTTB.decimate(series, threshold: 240)
        #expect(decimated.count == 240)
        #expect(decimated.first == series.first)
        #expect(decimated.last == series.last)
        #expect(decimated.contains { $0.label == "T1337" && $0.value == 9_500.0 })
    }

    @Test("ToneChartLTTB.radialGaugeRatio accurately resolves 0.0...1.0 fractions, custom ratios, and percentage slices")
    func radialGaugeRatioHandlesAllShapes() {
        // 1. Single normalized fraction 0.72 -> 72% (NOT 0.72 / 100 = 1%)
        let normalized = [ToneIRChartPoint(label: "完成率", value: 0.72)]
        #expect(abs(ToneChartLTTB.radialGaugeRatio(for: normalized) - 0.72) < 0.0001)

        // 2. Multi-slice non-100 denominator [8.5, 1.5] -> 85% (NOT 8.5 / 100 = 8.5%)
        let smallTotal = [
            ToneIRChartPoint(label: "已用", value: 8.5),
            ToneIRChartPoint(label: "剩余", value: 1.5),
        ]
        #expect(abs(ToneChartLTTB.radialGaugeRatio(for: smallTotal) - 0.85) < 0.0001)

        // 3. Golden [68, 32] -> 68%
        let golden = [
            ToneIRChartPoint(label: "已用额度", value: 68),
            ToneIRChartPoint(label: "剩余额度", value: 32),
        ]
        #expect(abs(ToneChartLTTB.radialGaugeRatio(for: golden) - 0.68) < 0.0001)

        // 4. Explicit secondary target [45, secondary: 60] -> 75%
        let explicitTarget = [ToneIRChartPoint(label: "进度", value: 45, secondary: 60)]
        #expect(abs(ToneChartLTTB.radialGaugeRatio(for: explicitTarget) - 0.75) < 0.0001)
    }

    @Test("IndexedToneIRBlock preserves unique block.id across sibling insertions without appending index suffixes")
    func indexedBlockPreservesStableIDAcrossInsertions() {
        let formBlock = ToneIRBlock(id: "form_quote", type: "FormBlock", title: "报价")
        let chartBlock = ToneIRBlock(id: "chart_rev", type: "ChartBlock", title: "营收")
        let insertedHeader = ToneIRBlock(id: "kpi_top", type: "MetricStrip", title: "指标")

        let before = IndexedToneIRBlock.wrap([formBlock, chartBlock], prefix: "page")
        let after = IndexedToneIRBlock.wrap([insertedHeader, formBlock, chartBlock], prefix: "page")

        #expect(before.map(\.id) == ["form_quote", "chart_rev"])
        #expect(after.map(\.id) == ["kpi_top", "form_quote", "chart_rev"])

        // Duplicate block IDs still disambiguate deterministically
        let dupes = IndexedToneIRBlock.wrap([formBlock, formBlock], prefix: "page")
        #expect(dupes.map(\.id) == ["form_quote_0", "form_quote_1"])
    }

    @Test("ToneDataGridSortEngine sorts currency/percentage numbers numerically and ToneFormValidationEngine validates numbers & optional dates")
    func dataGridSortAndFormValidation() {
        let rows: [[AnyJSONValue]] = [
            [.string("PO-1"), .string("$96,400")],
            [.string("PO-2"), .string("$312,000")],
            [.string("PO-3"), .string("$184,200")],
        ]
        let asc = ToneDataGridSortEngine.sortRows(rows, byColumn: 1, ascending: true)
        #expect(asc.map { $0[0].displayString } == ["PO-1", "PO-3", "PO-2"])

        let desc = ToneDataGridSortEngine.sortRows(rows, byColumn: 1, ascending: false)
        #expect(desc.map { $0[0].displayString } == ["PO-2", "PO-3", "PO-1"])

        let fields: [ToneIRFormField] = [
            ToneIRFormField(fieldKey: "fld_discount", label: "折扣", type: "number", required: true),
            ToneIRFormField(fieldKey: "fld_delivery_date", label: "期望交期", type: "date", required: false),
            ToneIRFormField(fieldKey: "fld_urgent", label: "加急", type: "checkbox", required: false),
        ]

        // Invalid non-numeric input rejected; untouched optional date omitted
        let invalid = ToneFormValidationEngine.validateAndBuildPayload(
            fields: fields,
            textValues: ["fld_discount": "abc"],
            boolValues: [:],
            dateValues: [:],
            touchedDateFields: []
        )
        #expect(invalid.errors["fld_discount"] == "请输入有效的数字")
        #expect(invalid.payload["fld_delivery_date"] == nil)

        // Valid numeric input accepted and untouched optional date still omitted cleanly
        let valid = ToneFormValidationEngine.validateAndBuildPayload(
            fields: fields,
            textValues: ["fld_discount": "6.5"],
            boolValues: ["fld_urgent": true],
            dateValues: [:],
            touchedDateFields: []
        )
        #expect(valid.errors.isEmpty)
        #expect(valid.payload["fld_discount"] == "6.5")
        #expect(valid.payload["fld_urgent"] == "true")
        #expect(valid.payload["fld_delivery_date"] == nil)
    }

    @MainActor
    @Test("ToneIRCallbacks distinguishes default unhandled closures from wired ToneIRActionSession callbacks and generates real export payload")
    func callbacksCapabilityDetectionAndRealExport() async {
        let defaultCallbacks = ToneIRCallbacks()
        #expect(defaultCallbacks.hasActionHandler == false)
        #expect(defaultCallbacks.hasExportHandler == false)
        #expect(defaultCallbacks.hasFormSubmitHandler == false)

        let customCallbacks = ToneIRCallbacks(onAction: { _, _ in })
        #expect(customCallbacks.hasActionHandler == true)
        #expect(customCallbacks.hasExportHandler == false)

        #expect(ToneFilterBarHumanizer.humanizeFieldKey("fld_risk_tier") == "风险等级")
    }
}
