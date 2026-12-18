/// 让万篇速度测试一个一个跑（C-14）。
///
/// Swift Testing 默认并行跑各个测试套件，`swift test` 时 NoteStore、NoteSearch 的测试在同一个进程里。
/// 几个万篇测试同时跑，一个在写 1 万篇、建索引，另一个在计时，计时的那个就会被拖慢。CI 的托管机器核数少：
/// C-14 加了第三个万篇测试以后，C-22 的列表测试一页的 P95 在 CI 上从 20–40 ms 跳到 70–130 ms。
/// `.serialized` 只管同一个套件里的测试，管不到别的套件和别的测试目标，所以用这把进程内的锁。
///
/// ```swift
/// @Test func tenThousandNotes() async throws {
///     try await PerformanceTestGate.exclusively { try await measureTenThousandNotes() }
/// }
/// ```
public enum PerformanceTestGate {
    /// 等前一个万篇测试跑完再跑 `body`，跑完（包括抛错）放行下一个。
    public static func exclusively<T>(_ body: () async throws -> T) async throws -> T {
        await gate.acquire()
        do {
            let value = try await body()
            await gate.release()
            return value
        } catch {
            await gate.release()
            throw error
        }
    }

    private static let gate = Gate()

    private actor Gate {
        private var busy = false
        private var waiting: [CheckedContinuation<Void, Never>] = []

        func acquire() async {
            guard busy else {
                busy = true
                return
            }
            await withCheckedContinuation { waiting.append($0) }
        }

        func release() {
            if waiting.isEmpty {
                busy = false
            } else {
                waiting.removeFirst().resume()
            }
        }
    }
}
