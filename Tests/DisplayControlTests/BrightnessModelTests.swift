import Foundation
import Testing
@testable import DisplayControl

struct FakeWriteError: Error {}

/// 書き込みと待機を任意の時点まで止められる偽装ハードウェア。
actor FakeHardware: BrightnessHardware {
    var displays: [DisplaySnapshot]
    private(set) var writes: [(String, Double)] = []
    private(set) var scanCount = 0
    var holdWrites = false
    var heldWriteIdentities: Set<String> = []
    var heldReadyIdentities: Set<String> = []
    var failingLevels: Set<Double> = []
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private var writeGatesByDisplay: [String: [CheckedContinuation<Void, Never>]] = [:]
    private var readyGatesByDisplay: [String: [CheckedContinuation<Void, Never>]] = [:]
    private var scanGate: CheckedContinuation<Void, Never>?
    var holdScan = false

    init(_ displays: [DisplaySnapshot]) { self.displays = displays }

    func scan() async -> [DisplaySnapshot] {
        scanCount += 1
        if holdScan { await withCheckedContinuation { scanGate = $0 } }
        return displays
    }

    /// 指定画面が書ける状態になるまでの待機を模擬する。対象画面なら解放されるまで止める。
    func waitUntilReady(for identity: String) async {
        if heldReadyIdentities.contains(identity) {
            await withCheckedContinuation { readyGatesByDisplay[identity, default: []].append($0) }
        }
    }

    func setBrightness(_ level: Double, for display: DisplaySnapshot) async throws {
        if holdWrites {
            await withCheckedContinuation { waiting.append($0) }
        } else if heldWriteIdentities.contains(display.identity) {
            await withCheckedContinuation { writeGatesByDisplay[display.identity, default: []].append($0) }
        }
        writes.append((display.identity, level))
        if failingLevels.contains(level) { throw FakeWriteError() }
        if let i = displays.firstIndex(where: { $0.identity == display.identity }) {
            displays[i] = displays[i].withBrightness(level)
        }
    }

    func setHoldWrites(_ value: Bool) { holdWrites = value }
    /// 書き込みを止める対象の画面集合を設定する。他画面の並列進行を検証するために使う。
    func setHeldWriteIdentities(_ value: Set<String>) { heldWriteIdentities = value }
    /// 書ける状態待ちで止める対象の画面集合を設定する。待機中の値集約を検証するために使う。
    func setHeldReadyIdentities(_ value: Set<String>) { heldReadyIdentities = value }
    func setHoldScan(_ value: Bool) { holdScan = value }
    func setFailing(_ levels: Set<Double>) { failingLevels = levels }
    func setDisplays(_ value: [DisplaySnapshot]) { displays = value }
    var waitingCount: Int { waiting.count }
    var isScanWaiting: Bool { scanGate != nil }

    /// 指定画面の書き込みゲートで停止中の件数を返す。
    func waitingCount(for identity: String) -> Int {
        writeGatesByDisplay[identity]?.count ?? 0
    }

    /// 指定画面の書ける状態待ちゲートで停止中の件数を返す。
    func readyWaitingCount(for identity: String) -> Int {
        readyGatesByDisplay[identity]?.count ?? 0
    }

    func releaseOne() {
        if !waiting.isEmpty { waiting.removeFirst().resume() }
    }

    /// 指定画面の書き込みゲートを1件解放する。
    func releaseWrite(for identity: String) {
        guard var list = writeGatesByDisplay[identity], !list.isEmpty else { return }
        let continuation = list.removeFirst()
        writeGatesByDisplay[identity] = list.isEmpty ? nil : list
        continuation.resume()
    }

    /// 指定画面の書ける状態待ちゲートを1件解放する。
    func releaseReady(for identity: String) {
        guard var list = readyGatesByDisplay[identity], !list.isEmpty else { return }
        let continuation = list.removeFirst()
        readyGatesByDisplay[identity] = list.isEmpty ? nil : list
        continuation.resume()
    }

    func releaseScan() {
        scanGate?.resume()
        scanGate = nil
    }
    func writtenLevels(_ identity: String) -> [Double] {
        writes.filter { $0.0 == identity }.map(\.1)
    }
}

func snapshot(
    _ identity: String, x: Double, y: Double = 0, main: Bool = false,
    builtIn: Bool = false, brightness: Double = 0.5, id: UInt32 = 1
) -> DisplaySnapshot {
    DisplaySnapshot(
        id: id, identity: identity, name: identity.uppercased(), isBuiltIn: builtIn,
        isMain: main, x: x, y: y, brightness: brightness
    )
}

/// 他タスクが MainActor やアクターで進むまで待つ。
@MainActor
func waitFor(_ condition: () async -> Bool) async {
    for _ in 0..<2000 {
        if await condition() { return }
        await Task.yield()
    }
    Issue.record("条件が満たされなかった")
}

@MainActor
@Suite("輝度モデル")
struct BrightnessModelTests {
    let threeDisplays = [
        snapshot("right", x: 3000, brightness: 0.6),
        snapshot("builtin", x: 0, y: 200, main: true, builtIn: true, brightness: 0.4),
        snapshot("left", x: -2500, y: 0, brightness: 0.8),
    ]

    @Test("起動時の読み取りは書き込みをせず、表示順は x 次いで y、前面ウインドウが決まらなければ Active は主画面")
    func startupIsReadOnly() async {
        let hw = FakeHardware(threeDisplays)
        let model = BrightnessModel(hardware: hw)
        await model.refresh()
        #expect(model.displays.map(\.identity) == ["left", "builtin", "right"])
        #expect(model.activeIdentity == "builtin")
        #expect(model.status == nil)
        #expect(await hw.writes.isEmpty)
    }

    @Test("再接続した外部画面だけを、その時点の内蔵画面の輝度に一度そろえる")
    func reconnectMatchesCurrentBuiltInBrightness() async {
        let hw = FakeHardware(threeDisplays)
        let model = BrightnessModel(hardware: hw, activeDisplay: { _ in 3 })
        await model.refresh()

        let builtIn = threeDisplays[1].withBrightness(0.72)
        let left = threeDisplays[2]
        let right = snapshot("right", x: 3000, main: true, brightness: 0.6, id: 3)
        await hw.setDisplays([builtIn, left])
        await model.refresh()
        await hw.setDisplays([right, builtIn, left])
        await model.refresh()
        await model.waitUntilIdle()

        #expect(model.activeIdentity == "right")
        #expect(model.active?.brightness == 0.72)
        #expect(await hw.writtenLevels("right") == [0.72])
        #expect(await hw.writtenLevels("left").isEmpty)
        #expect(await hw.writtenLevels("builtin").isEmpty)

        await hw.setDisplays([right, builtIn, left])
        await model.refresh()
        await model.waitUntilIdle()
        #expect(model.active?.brightness == 0.6)
        #expect(await hw.writes.count == 1)
    }

    @Test("内蔵画面の輝度が取得できなければ、外部画面の接続時に書き込まない")
    func connectionWithoutBuiltInIsReadOnly() async {
        let hw = FakeHardware([threeDisplays[2]])
        let model = BrightnessModel(hardware: hw)
        await model.refresh()

        await hw.setDisplays([threeDisplays[0], threeDisplays[2]])
        await model.refresh()
        await model.waitUntilIdle()

        #expect(model.displays.count == 2)
        #expect(await hw.writes.isEmpty)
    }

    @Test("Shift 付きの段階変化は、キーを押した時点の前面ウインドウがある画面だけを変える")
    func stepActiveChangesOnlyFrontmostWindowDisplay() async {
        var displays = threeDisplays
        displays[0] = snapshot("right", x: 3000, brightness: 0.6, id: 3)
        displays[2] = snapshot("left", x: -2500, brightness: 0.8, id: 2)
        let hw = FakeHardware(displays)
        var frontmost: UInt32? = 3
        let model = BrightnessModel(hardware: hw, activeDisplay: { _ in frontmost })
        await model.refresh()
        var shown: [String] = []
        model.feedback = { title, _ in shown.append(title) }

        model.perform(.stepActive(1))
        #expect(model.activeIdentity == "right")
        frontmost = 2
        model.perform(.stepActive(-1))
        #expect(model.activeIdentity == "left")

        let levels = Dictionary(uniqueKeysWithValues: model.displays.map { ($0.identity, $0.brightness) })
        #expect(levels["right"] == 0.6625)
        #expect(levels["left"] == 0.7375)
        #expect(levels["builtin"] == 0.4)
        #expect(shown == ["RIGHT", "LEFT"])
        await model.waitUntilIdle()
        #expect(await hw.writtenLevels("builtin").isEmpty)
        #expect(await hw.writtenLevels("right") == [0.6625])
        #expect(await hw.writtenLevels("left") == [0.7375])
    }

    @Test("前面ウインドウの画面が操作できない画面なら、Active は主画面になる")
    func activeFallsBackToMainDisplay() async {
        let hw = FakeHardware(threeDisplays)
        let model = BrightnessModel(hardware: hw, activeDisplay: { _ in 12345 })
        await model.refresh()
        #expect(model.activeIdentity == "builtin")
        // 主画面もなければ表示順の先頭。
        await hw.setDisplays(threeDisplays.filter { !$0.isMain })
        await model.refresh()
        #expect(model.activeIdentity == "left")
    }

    @Test("送信中に来た値は画面ごとに最新の1件へまとめる")
    func coalescesPendingWrites() async {
        let hw = FakeHardware(threeDisplays)
        let model = BrightnessModel(hardware: hw)
        await model.refresh()
        await hw.setHoldWrites(true)

        model.setDisplay("left", 0.2)
        await waitFor { await hw.waitingCount == 1 }
        model.setDisplay("left", 0.3)
        model.setDisplay("left", 0.4)
        model.setDisplay("left", 0.5)
        #expect(model.displays.first { $0.identity == "left" }?.brightness == 0.5)

        await hw.setHoldWrites(false)
        await hw.releaseOne()
        await model.waitUntilIdle()
        #expect(await hw.writtenLevels("left") == [0.2, 0.5])
        #expect(await hw.writtenLevels("right").isEmpty)
        #expect(model.displays.first { $0.identity == "left" }?.brightness == 0.5)
    }

    @Test("古い書き込みの失敗は新しい値の表示と状態を上書きしない")
    func staleFailureIsIgnored() async {
        let hw = FakeHardware(threeDisplays)
        let model = BrightnessModel(hardware: hw)
        await model.refresh()
        await hw.setFailing([0.1])
        await hw.setHoldWrites(true)

        model.setDisplay("right", 0.1)
        await waitFor { await hw.waitingCount == 1 }
        model.setDisplay("right", 0.9)
        await hw.setHoldWrites(false)
        await hw.releaseOne()
        await model.waitUntilIdle()

        #expect(model.status == nil)
        #expect(model.displays.first { $0.identity == "right" }?.brightness == 0.9)
        #expect(await hw.writtenLevels("right") == [0.1, 0.9])
    }

    @Test("最新の書き込みが失敗したら明示し、実機の値を読み直す")
    func latestFailureIsReportedAndReread() async {
        let hw = FakeHardware(threeDisplays)
        let model = BrightnessModel(hardware: hw)
        await model.refresh()
        await hw.setFailing([0.25])
        let scansBefore = await hw.scanCount

        model.setDisplay("left", 0.25)
        await model.waitUntilIdle()

        #expect(model.status?.contains("LEFT") == true)
        #expect(await hw.scanCount == scansBefore + 1)
        // 実機は変わっていないので読み直した値に戻る。他の画面には書き込まない。
        #expect(model.displays.first { $0.identity == "left" }?.brightness == 0.8)
        #expect(await hw.writes.count == 1)
    }

    @Test("再走査中に操作した値は走査結果で巻き戻らない")
    func refreshDoesNotClobberUserIntent() async {
        let hw = FakeHardware(threeDisplays)
        let model = BrightnessModel(hardware: hw)
        await model.refresh()
        await hw.setHoldScan(true)
        await hw.setHoldWrites(true)

        let refresh = model.requestRefresh()
        await waitFor { await hw.isScanWaiting }
        model.setDisplay("builtin", 0.95)
        await hw.releaseScan()
        await refresh.value
        #expect(model.displays.first { $0.identity == "builtin" }?.brightness == 0.95)

        await hw.setHoldWrites(false)
        await hw.releaseOne()
        await model.waitUntilIdle()
        #expect(await hw.writtenLevels("builtin") == [0.95])
    }

    @Test("通常キーは全画面に同じ差分を適用し、上限・下限では画面ごとに止める")
    func stepAppliesDeltaWithPerDisplayClamp() async {
        var displays = threeDisplays
        displays[2] = snapshot("left", x: -2500, brightness: 0.98)
        let hw = FakeHardware(displays)
        let model = BrightnessModel(hardware: hw)
        await model.refresh()

        model.perform(.step(1))
        let levels = Dictionary(uniqueKeysWithValues: model.displays.map { ($0.identity, $0.brightness) })
        #expect(levels["left"] == 1.0)
        #expect(levels["builtin"] == 0.4625)
        #expect(levels["right"] == 0.6625)
        await model.waitUntilIdle()
        #expect(await hw.writes.count == 3)
    }

    @Test("揃えは Active 画面の値に他画面だけを書き込む")
    func matchWritesOthersOnly() async {
        let hw = FakeHardware(threeDisplays)
        let model = BrightnessModel(hardware: hw)
        await model.refresh()
        model.perform(.match)
        #expect(model.displays.allSatisfy { $0.brightness == 0.4 })
        await model.waitUntilIdle()
        #expect(await hw.writtenLevels("builtin").isEmpty)
        #expect(await hw.writes.count == 2)
    }

    @Test("制御可能な画面がなければキーを消費せず、操作しても何も書かない")
    func noDisplaysMeansNoSideEffects() async {
        let hw = FakeHardware([])
        let model = BrightnessModel(hardware: hw)
        await model.refresh()
        #expect(!model.hasControllableDisplays)
        #expect(model.status == "No controllable displays found.")
        model.perform(.step(1))
        model.perform(.match)
        model.perform(.stepActive(1))
        await model.waitUntilIdle()
        #expect(await hw.writes.isEmpty)
    }

    @Test("切断された画面の未送信値は送らない")
    func pendingWriteForRemovedDisplayIsDropped() async {
        let hw = FakeHardware(threeDisplays)
        let model = BrightnessModel(hardware: hw)
        await model.refresh()
        await hw.setHoldWrites(true)
        model.setDisplay("right", 0.1)
        await waitFor { await hw.waitingCount == 1 }
        model.setDisplay("right", 0.2)
        await hw.setDisplays(threeDisplays.filter { $0.identity != "right" })
        await model.refresh()
        await hw.setHoldWrites(false)
        await hw.releaseOne()
        await model.waitUntilIdle()
        #expect(await hw.writtenLevels("right") == [0.1])
    }

    /// 1画面の書き込みが途中で止まっていても、別画面の書き込みが待たされずに進むことを確かめる。
    @Test("1画面の書き込みが遅くても、ほかの画面の書き込みが待たされない")
    func slowDisplayDoesNotBlockOtherDisplays() async {
        let hw = FakeHardware(threeDisplays)
        let model = BrightnessModel(hardware: hw)
        await model.refresh()
        await hw.setHeldWriteIdentities(["right"])

        // 輝度キーの1段（+0.0625）を全画面に適用する。
        model.perform(.step(1))
        await waitFor { await hw.waitingCount(for: "right") == 1 }
        await waitFor {
            let builtInDone = await hw.writtenLevels("builtin") == [0.4625]
            let leftDone = await hw.writtenLevels("left") == [0.8625]
            return builtInDone && leftDone
        }
        // right がまだ書き込み中でも、builtin と left の追加書き込みはそのまま完了する。
        #expect(await hw.writtenLevels("right") == [])
        model.setDisplay("builtin", 0.25)
        model.setDisplay("left", 0.75)
        await waitFor {
            let builtInDone = await hw.writtenLevels("builtin") == [0.4625, 0.25]
            let leftDone = await hw.writtenLevels("left") == [0.8625, 0.75]
            return builtInDone && leftDone
        }
        #expect(await hw.writtenLevels("right") == [])

        await hw.setHeldWriteIdentities([])
        await hw.releaseWrite(for: "right")
        await model.waitUntilIdle()
        #expect(await hw.writtenLevels("right") == [0.6625])
    }

    /// 1画面が書ける状態待ち（DDC間隔待ち）で止まっていても、他画面の書き込みが止まらないことを確かめる。
    @Test("1画面が書ける状態待ちでも、ほかの画面の書き込みが待たされない")
    func readyWaitOnOneDisplayDoesNotBlockOthers() async {
        let hw = FakeHardware(threeDisplays)
        let model = BrightnessModel(hardware: hw)
        await model.refresh()
        await hw.setHeldReadyIdentities(["right"])

        model.perform(.step(1))
        await waitFor { await hw.readyWaitingCount(for: "right") == 1 }
        await waitFor {
            let builtInDone = await hw.writtenLevels("builtin") == [0.4625]
            let leftDone = await hw.writtenLevels("left") == [0.8625]
            return builtInDone && leftDone
        }
        #expect(await hw.writtenLevels("right") == [])

        await hw.setHeldReadyIdentities([])
        await hw.releaseReady(for: "right")
        await model.waitUntilIdle()
        #expect(await hw.writtenLevels("right") == [0.6625])
    }

    /// 書ける状態になるのを待つ間に来た連続操作が、待機終了後に最新の1件だけ送られることを確かめる。
    @Test("書ける状態になるのを待つ間に来た値は、最新の1件だけが送られる")
    func coalescesValuesWhileWaitingUntilReady() async {
        let hw = FakeHardware(threeDisplays)
        let model = BrightnessModel(hardware: hw)
        await model.refresh()

        model.setDisplay("left", 0.2)
        await model.waitUntilIdle()
        #expect(await hw.writtenLevels("left") == [0.2])

        await hw.setHeldReadyIdentities(["left"])
        model.setDisplay("left", 0.3)
        await waitFor { await hw.readyWaitingCount(for: "left") == 1 }
        // 待機が終わるまで送信値は確定させないため、0.3 はまだ送られていない。
        #expect(await hw.writtenLevels("left") == [0.2])

        model.setDisplay("left", 0.4)
        model.setDisplay("left", 0.5)
        model.setDisplay("left", 0.6)
        #expect(model.displays.first { $0.identity == "left" }?.brightness == 0.6)
        #expect(await hw.writtenLevels("left") == [0.2])

        await hw.setHeldReadyIdentities([])
        await hw.releaseReady(for: "left")
        await model.waitUntilIdle()
        #expect(await hw.writtenLevels("left") == [0.2, 0.6])
        #expect(model.displays.first { $0.identity == "left" }?.brightness == 0.6)
        #expect(model.status == nil)
    }

    /// 書ける状態待ちの間に切断された画面では、待機が解けても古い値を送らないことを確かめる。
    @Test("書ける状態待ちの間に切断された画面の値は送らない")
    func droppedIfDisconnectedWhileWaitingUntilReady() async {
        let hw = FakeHardware(threeDisplays)
        let model = BrightnessModel(hardware: hw)
        await model.refresh()
        await hw.setHeldReadyIdentities(["right"])

        model.setDisplay("right", 0.3)
        await waitFor { await hw.readyWaitingCount(for: "right") == 1 }
        await hw.setDisplays(threeDisplays.filter { $0.identity != "right" })
        await model.refresh()

        await hw.setHeldReadyIdentities([])
        await hw.releaseReady(for: "right")
        await model.waitUntilIdle()
        #expect(await hw.writtenLevels("right") == [])
    }

    /// DDC/CI の規格定数（50ms）と残り待機時間の境界計算が変わらないことを具体的な値で確かめる。
    @Test("DDCのコマンド間隔は50msを保ち、残り待ち時間が正しく計算される")
    func ddcCommandWaitRespectsMinimumInterval() {
        #expect(DDC.commandInterval == 50_000)
        #expect(DDC.replyDelay == 50_000)
        #expect(DDC.remainingCommandWaitNanoseconds(since: 0, now: 1_000_000_000) == 0)
        #expect(DDC.remainingCommandWaitNanoseconds(since: 1_000_000_000, now: 1_000_000_000) == 50_000_000)
        #expect(DDC.remainingCommandWaitNanoseconds(since: 1_000_000_000, now: 1_030_000_000) == 20_000_000)
        #expect(DDC.remainingCommandWaitNanoseconds(since: 1_000_000_000, now: 1_049_999_999) == 1)
        #expect(DDC.remainingCommandWaitNanoseconds(since: 1_000_000_000, now: 1_050_000_000) == 0)
        #expect(DDC.remainingCommandWaitNanoseconds(since: 1_000_000_000, now: 1_100_000_000) == 0)
        #expect(DDC.remainingCommandWaitNanoseconds(since: 1_000_000_000, now: 999_000_000) == 50_000_000)
    }

    /// 実測したDellの対応（輝度0＝0.312、最大＝0.938）で、共通の値が輝度と表示の倍率へ正しく分かれることを確かめる。
    @Test("Dellの共通の値は、範囲内は輝度、下は表示の倍率、上は最大になる")
    func dellCurveSplitsLevelIntoHardwareAndDim() {
        let curve = BrightnessCurve.forExternal(named: "DELL S2725QC")
        func close(_ a: Double, _ b: Double) -> Bool { abs(a - b) < 1e-9 }

        // 範囲の中ほど: (0.625 - 0.312) / 0.626 = 0.5
        let middle = curve.output(for: 0.625)
        #expect(close(middle.hardware, 0.5) && middle.dim == 1)
        // 範囲の下端と上端。
        #expect(curve.output(for: 0.312) == (0, 1))
        #expect(curve.output(for: 0.938) == (1, 1))
        // 上端より明るい値は最大のまま。
        #expect(curve.output(for: 1.0) == (1, 1))
        // 下端より暗い値は輝度0で表示を暗くする: 0.156 / 0.312 = 0.5、0は真っ暗。
        let dimmed = curve.output(for: 0.156)
        #expect(dimmed.hardware == 0 && close(dimmed.dim, 0.5))
        #expect(curve.output(for: 0) == (0, 0))

        // 逆向きの変換で元の値に戻る。
        #expect(close(curve.level(hardware: 0.5, dim: 1), 0.625))
        #expect(close(curve.level(hardware: 0, dim: 0.5), 0.156))
        #expect(close(curve.level(hardware: 0, dim: 1), 0.312))
        #expect(close(curve.level(hardware: 1, dim: 1), 0.938))
    }

    /// 実測していない画面は、これまでどおり画面の値をそのまま使う。
    @Test("実測していない画面は値をそのまま輝度にする")
    func unmeasuredCurveIsPassThrough() {
        let curve = BrightnessCurve.forExternal(named: "Other Monitor")
        #expect(curve.output(for: 0) == (0, 1))
        #expect(curve.output(for: 0.4) == (0.4, 1))
        #expect(curve.level(hardware: 0.4, dim: 1) == 0.4)
    }
}
