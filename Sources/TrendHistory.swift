import Foundation
import OSLog
import SQLite3

/// 自行采集的资源曲线可用的时间窗口；不改变底层采样频率，首次展示默认十分钟。
enum TrendRange: Int {
    /// 保留最近一分钟的真实采样细节。
    case minute = 60
    /// 查看短时负载和传输变化。
    case tenMinutes = 600
    /// 查看过去一小时。
    case hour = 3600
    /// 查看最近二十四小时的趋势。
    case day = 86400
    /// 查看连续七天的磁盘历史，跨月和夏令时均按实际秒数计算。
    case week = 604800

    /// 所有自行采集的资源趋势首次展示及关闭一级弹窗后统一使用十分钟。
    /// 控制器和图表共用此默认值，分段按钮按实际范围定位，不依赖选项排列顺序。
    static let defaultRange: TrendRange = .tenMinutes

    /// 原生分段控件中的固定名称。
    var title: String {
        switch self {
        case .minute: return "1分钟"
        case .tenMinutes: return "10分钟"
        case .hour: return "1小时"
        case .day: return "24小时"
        case .week: return "7天"
        }
    }
}

/// 整机趋势表的稳定列编号；应用写入摘要存放在独立的时间窗口表。
enum TrendMetric: Int, CaseIterable {
    /// 整机 CPU 非空闲时间百分比。
    case cpu
    /// 按现有 Mach VM 口径计算的已用内存字节。
    case memory
    /// 与菜单栏口径相同的下载、上传字节每秒。
    case download, upload
    /// 实际输入、系统负载及带正负方向的电池净功率，单位为瓦。
    case inputPower, systemPower, batteryPower
    /// 系统盘已用字节及底层物理设备读取、写入字节每秒。
    case diskUsed, diskRead, diskWrite
    /// 按 SMC 稳定编号保存的十个风扇转速列，单位为 RPM。
    case fan0, fan1, fan2, fan3, fan4, fan5, fan6, fan7, fan8, fan9

    /// 周视图读取的三个物理磁盘指标，与其他资源共用原始采样表。
    static let diskMetrics: [TrendMetric] = [.diskRead, .diskWrite, .diskUsed]

    /// 固定列名只由枚举生成，外部字符串不能进入 SQL 标识符。
    var column: String { "v\(rawValue)" }
    /// 位图区分本轮未采集与已采集但无效的 NULL，后者必须使曲线断开。
    var mask: Int64 { Int64(1) << rawValue }

    /// 上传、下载、磁盘容量与读写、风扇转速按可见窗口的真实极值确定纵轴，因此查询及实时缓存保留完整标量。
    /// 绘图仍可压缩；旧极值滑出窗口后，未被压缩丢弃的其余样本可准确给出新的上下限。
    var usesWindowBounds: Bool {
        switch self {
        case .download, .upload, .diskUsed, .diskRead, .diskWrite: return true
        default: return rawValue >= Self.fan0.rawValue
        }
    }

    /// 将合法 SMC 编号映射到固定列，不为异常数量创建无限列或缓存。
    static func fan(_ index: Int) -> TrendMetric? {
        guard (0..<10).contains(index) else { return nil }
        return TrendMetric(rawValue: TrendMetric.fan0.rawValue + index)
    }
}

/// 本轮实际读取的一个标量；nil 是明确的采集失败，不能转换为零。
struct TrendValue {
    /// 标量对应的稳定资源列。
    let metric: TrendMetric
    /// 有效的原始数值；不使用显示时已四舍五入的文本。
    let value: Double?
    /// 功率由收支或电流推算时保留估算标志。
    var estimated: Bool = false
}

/// 一次真实采集批次；不同来源各自保留实际时间，不拼接成假同步快照。
struct TrendSample {
    /// 数据库与未落盘缓冲共享的唯一递增标识，用于无缝合并和去重。
    let id: Int64
    /// 实际读取时刻的 Unix 秒，供查询和横轴使用。
    let time: TimeInterval
    /// 启停、计数器重置或来源变化后使用新分段，禁止跨分段连线。
    let segment: String
    /// 本次来源预期的读取间隔，用于识别长缺口。
    let spacing: TimeInterval
    /// 本轮确实读取的整机标量，不包含其他来源的旧值。
    let values: [TrendValue]

    /// 以采样时间排序，同一时刻按持久化标识排序，与数据库索引读取顺序一致。
    static func ordered(_ lhs: TrendSample, _ rhs: TrendSample) -> Bool {
        lhs.time == rhs.time ? lhs.id < rhs.id : lhs.time < rhs.time
    }

    /// 将同一批次的真实读数转换为可绘制点，保留缺失值、原始分段和估算标记。
    func point(for reading: TrendValue) -> TrendPoint {
        TrendPoint(id: id, time: time, value: reading.value, segment: segment, spacing: spacing, estimated: reading.estimated)
    }
}

/// 绘图使用的单指标真实样本，保留极值和断线所需信息。
struct TrendPoint {
    /// 原始采样批次标识，压缩时用于去重。
    let id: Int64
    /// 原始采样时间，不插值创造历史记录。
    let time: TimeInterval
    /// 无效读数形成断点。
    let value: Double?
    /// 同一曲线的采集分段身份。
    let segment: String
    /// 超过该预期周期的三倍则不连接。
    let spacing: TimeInterval
    /// 悬停读数是否需要近似符号。
    let estimated: Bool
    /// 原始相邻样本之间存在长缺口；压缩后仍保留，不能按压缩点间距重新猜测缺口。
    var breakBefore: Bool = false
}

/// 一次合并数据库与尚未提交缓冲的历史读取结果。
struct TrendSnapshot {
    /// 每条曲线已按真实时间排序并压缩到显示量级。
    let series: [TrendMetric: [TrendPoint]]
    /// 读取包含的最后一个样本标识，迟到的实时通知可据此去重。
    let watermark: Int64
    /// 本次查询的实际结束时间；磁盘排行沿用同一个端点读取写入量。
    let end: TimeInterval
    /// 数据库不可读时仍返回内存曲线，并解释较早历史缺失。
    let error: String?
}

/// 某个应用或独立进程在采样窗口内的写入字节。
struct DiskWriteTotal: Codable {
    /// 应用归属键或独立进程键，用于跨窗口合并同一个写入者。
    let key: String
    /// 记录时的可读名称，进程退出后仍可显示历史。
    let name: String
    /// App 包路径供界面加载图标，普通进程可以没有。
    let bundlePath: String?
    /// 已归属的整数字节数，保留原始计数精度。
    let bytes: UInt64
}

/// 指定时间段内的写入榜单和实际采样覆盖。
struct DiskWriteHistorySnapshot {
    /// 完整汇总后按字节降序截取的应用列表。
    let rows: [DiskWriteTotal]
    /// 有效采样窗口在请求范围内的并集长度，包括有效的零写入时段。
    let coveredSeconds: TimeInterval
    /// 所选范围截断了有写入的采样窗口，此时边界字节按时间比例估算。
    let estimated: Bool
    /// 数据库暂不可用时仍返回缓冲中的数据，并说明可查询历史受限。
    let error: String?
}

/// 两次有效进程快照之间的覆盖和已汇总写入，按整窗写入一行，减少数据库页和索引更新。
private struct DiskWriteWindow {
    /// 上一个有效快照的 Unix 时间。
    let start: TimeInterval
    /// 当前有效快照的 Unix 时间。
    let end: TimeInterval
    /// 有实际写入的应用；空列表仍表示有效采集。
    let totals: [DiskWriteTotal]
}

/// 读取磁盘窗口时在线聚合写入，最后合并相互重叠的覆盖范围。
private struct DiskWriteQuery {
    /// 所选时间段起点。
    let start: TimeInterval
    /// 所选时间段终点。
    let end: TimeInterval
    /// 已裁剪到查询范围的有效覆盖窗口。
    private var coverage: [Range<TimeInterval>] = []
    /// 以应用归属键合并后的累计字节和展示信息。
    private var totals: [String: DiskWriteTotal] = [:]
    /// 是否有非零写入落在部分重叠的窗口。
    private var estimated = false

    /// 初始化边界固定的查询，已落库数据和内存缓冲共享同一范围。
    init(start: TimeInterval, end: TimeInterval) {
        self.start = start; self.end = end
    }

    /// 合并一个有效窗口；重叠边界按持续时间比例折算，其余字节精确累加。
    mutating func add(_ window: DiskWriteWindow) {
        let lower = max(start, window.start), upper = min(end, window.end)
        guard lower < upper else { return }
        coverage.append(lower..<upper)
        let isPartial = lower != window.start || upper != window.end
        let fraction = (upper - lower) / (window.end - window.start)
        estimated = estimated || (isPartial && !window.totals.isEmpty)
        for total in window.totals {
            let bytes = isPartial ? (UInt64(exactly: (Double(total.bytes) * fraction).rounded()) ?? total.bytes) : total.bytes
            guard bytes > 0 else { continue }
            addBytes(bytes, for: total)
        }
    }

    /// 按归属键累加字节；完整小时与边界窗口使用同样的溢出保护。
    private mutating func addBytes(_ bytes: UInt64, for total: DiskWriteTotal) {
        let sum = (totals[total.key]?.bytes ?? 0).addingReportingOverflow(bytes)
        totals[total.key] = DiskWriteTotal(key: total.key, name: total.name, bundlePath: total.bundlePath,
                                         bytes: sum.overflow ? .max : sum.partialValue)
    }

    /// 合并完整小时的全部软件和已去重覆盖，最后才截取用户指定的排行数量。
    mutating func merge(_ hour: DiskWriteQuery) {
        coverage.append(contentsOf: hour.coverage)
        for total in hour.totals.values { addBytes(total.bytes, for: total) }
        estimated = estimated || hour.estimated
    }

    /// 合并相交或连续的实际采样区间，小时摘要只保留有间隙的边界。
    mutating func mergeCoverage() {
        var merged: [Range<TimeInterval>] = []
        for span in coverage.sorted(by: { $0.lowerBound < $1.lowerBound }) {
            if let last = merged.last, span.lowerBound <= last.upperBound {
                merged[merged.count - 1] = last.lowerBound..<max(last.upperBound, span.upperBound)
            } else {
                merged.append(span)
            }
        }
        coverage = merged
    }

    /// 以覆盖区间的并集计算时长，跨小时重复覆盖也只计算一次。
    mutating func snapshot(limit: Int, error: String?) -> DiskWriteHistorySnapshot {
        mergeCoverage()
        let coveredSeconds = coverage.reduce(0) { $0 + ($1.upperBound - $1.lowerBound) }
        let rows = totals.values.sorted {
            if $0.bytes != $1.bytes { return $0.bytes > $1.bytes }
            let order = $0.name.localizedStandardCompare($1.name)
            return order == .orderedSame ? $0.key < $1.key : order == .orderedAscending
        }.prefix(max(0, limit))
        return DiskWriteHistorySnapshot(rows: Array(rows), coveredSeconds: coveredSeconds, estimated: estimated, error: error)
    }
}

/// 七天读取按 Unix 整点划分；固定秒数使夏令时切换不会改变桶宽。
private enum HistoryHour {
    /// 缓存和曲线压缩使用相同的一小时宽度。
    static let duration: TimeInterval = 3600

    /// 计算包含时间戳的左闭右开区间起点。
    static func start(_ time: TimeInterval) -> TimeInterval { floor(time / duration) * duration }
}

/// 周视图只缓存完整小时的摘要和边界小时的原始行，原始历史仍由 SQLite 完整保存。
private final class WeeklyHistoryCache<Row, Summary> {
    /// 内部小时可直接复用已汇总的数据。
    private var summaries: [TimeInterval: Summary] = [:]
    /// 首尾需要随窗口逐条裁剪；尚有待提交样本的小时也从原始行合并。
    private var edges: [TimeInterval: [Row]] = [:]

    /// 把成功提交的增量加入已读取的边界小时；迟到的记录使对应内部摘要失效。
    /// 平时不持有周视图缓存，普通采样提交可直接返回。
    func didCommit(_ rows: [Row], time: (Row) -> TimeInterval?, orderedBy: (Row, Row) -> Bool) {
        guard !edges.isEmpty || !summaries.isEmpty else { return }
        for row in rows {
            guard let timestamp = time(row) else { continue }
            let hour = HistoryHour.start(timestamp)
            summaries.removeValue(forKey: hour)
            guard let last = edges[hour]?.last else {
                edges[hour]?.append(row)
                continue
            }
            edges[hour]?.append(row)
            if orderedBy(row, last) { edges[hour]?.sort(by: orderedBy) }
        }
    }

    /// 删除可能包含已物理清理记录的小时，系统回拨后也不能从旧缓存读出这些样本。
    func discard(through cutoff: TimeInterval) {
        let boundary = HistoryHour.start(cutoff)
        summaries = summaries.filter { $0.key > boundary }
        edges = edges.filter { $0.key > boundary }
    }

    /// 退出周视图或物理清理历史时释放缓存，重开按当前数据库内容重建。
    func clear() {
        summaries.removeAll()
        edges.removeAll()
    }

    /// 顺序访问所选时段，完整小时只汇总一次，边界每次按真实起止裁剪。
    /// 读取失败的小时不缓存，下次刷新重新读取，其他可用小时仍可展示。
    func visit(from start: TimeInterval, through end: TimeInterval, rawHours: Set<TimeInterval> = [],
               read: (TimeInterval) -> (rows: [Row], complete: Bool), summarize: (TimeInterval, [Row]) -> Summary,
               useSummary: (Summary) -> Void, useRows: (TimeInterval, [Row]) -> Void) -> Bool {
        let first = HistoryHour.start(start), last = HistoryHour.start(end)
        summaries = summaries.filter { $0.key >= first && $0.key <= last }
        edges = edges.filter { $0.key >= first && $0.key <= last }
        var readable = true
        for hour in stride(from: first, through: last, by: HistoryHour.duration) {
            let needsRows = hour == first || hour == last || rawHours.contains(hour)
            if !needsRows, let summary = summaries[hour] {
                useSummary(summary)
                continue
            }
            let rows: [Row]
            if let cached = edges[hour] {
                rows = cached
            } else {
                let result = read(hour)
                guard result.complete else {
                    readable = false
                    useRows(hour, result.rows)
                    continue
                }
                rows = result.rows
            }
            if needsRows {
                edges[hour] = rows
                summaries.removeValue(forKey: hour)
                useRows(hour, rows)
            } else {
                let summary = summarize(hour, rows)
                summaries[hour] = summary
                edges.removeValue(forKey: hour)
                useSummary(summary)
            }
        }
        return readable
    }
}

/// 已落库的完整小时写入汇总；按结束时间分桶，跨整点窗口单独保留供查询边缘按比例裁剪。
private struct DiskWriteHour {
    /// 两端都位于小时内的所有软件总计及实际覆盖。
    var whole: DiskWriteQuery
    /// 起点在前一小时或更早的原始窗口，必须与查询左边界单独求交。
    var crossing: [DiskWriteWindow] = []

    /// 从同一小时内结束的写入记录生成可复用摘要，不提前按排行数量截断。
    init(start: TimeInterval, windows: [DiskWriteWindow]) {
        whole = DiskWriteQuery(start: start, end: start + HistoryHour.duration)
        for window in windows {
            if window.start < start { crossing.append(window) }
            else { whole.add(window) }
        }
        whole.mergeCoverage()
    }
}

/// 按稳定时间桶保留首点、末点和真实最小最大值；增量压缩不会抹掉已保留的尖峰。
enum TrendDownsampler {
    /// 每条曲线通常最多约六百四十个点；断点和分段边界额外保留，禁止跨缺口合并。
    static func reduce(_ points: [TrendPoint], since start: TimeInterval, range: TrendRange) -> [TrendPoint] {
        let width = range == .week ? HistoryHour.duration : max(1, Double(range.rawValue) / 160)
        var result: [TrendPoint] = []
        var first: TrendPoint?, last: TrendPoint?, minimum: TrendPoint?, maximum: TrendPoint?
        var bucket: Int64?
        // 每桶只保留四个真实点，重复压缩仍保持真实最小值、最大值及其时间。
        func finish() {
            let optionalPoints: [TrendPoint?] = [first, minimum, maximum, last]
            var candidates: [TrendPoint] = optionalPoints.compactMap { $0 }
            candidates.sort { left, right in
                if left.time == right.time { return left.id < right.id }
                return left.time < right.time
            }
            var previous: Int64?
            for point in candidates where point.id != previous { result.append(point); previous = point.id }
            first = nil; last = nil; minimum = nil; maximum = nil
        }
        for point in points where point.time >= start {
            let nextBucket = Int64(floor(point.time / width))
            if bucket != nextBucket || point.breakBefore || last.map({ $0.segment != point.segment }) == true {
                finish()
            }
            bucket = nextBucket
            guard let value = point.value else {
                finish()
                if result.last?.value != nil || result.last.map({ Int64(floor($0.time / width)) != nextBucket }) != false {
                    result.append(point)
                }
                continue
            }
            if first == nil { first = point; minimum = point; maximum = point }
            if value < (minimum?.value ?? value) { minimum = point }
            if value > (maximum?.value ?? value) { maximum = point }
            last = point
        }
        finish()
        return result
    }
}

/// 本地七天资源历史；单一串行队列拥有连接、缓冲和事务，读取不会遇到提交中的空档。
final class TrendHistoryStore {
    /// 主线程上的有效采样通知，仅当前可见趋势页订阅绘图。
    var onAppend: ((TrendSample) -> Void)?
    /// 周视图复用已落盘的磁盘曲线小时摘要，缓冲中的新采样在查询时合并。
    private let weeklyTrends = WeeklyHistoryCache<TrendSample, [TrendMetric: [TrendPoint]]>()
    /// 周排行复用完整小时的软件总量，窗口首尾仍以原始字节和时间计算。
    private let weeklyWrites = WeeklyHistoryCache<DiskWriteWindow, DiskWriteHour>()
    /// 所有 SQLite 操作和 pending 状态都限定在此低优先级队列。
    private let queue = DispatchQueue(label: "com.local.NetworkSpeedMonitor.trend-history", qos: .utility)
    /// 写连接不与系统 Powerlog 共用，失败也不影响实时菜单栏采集。
    private var database: OpaquePointer?
    /// 成功 COMMIT 前始终保留原样本；写入失败不会提前清空。
    private var pending: [TrendSample] = []
    /// 尚未随整机样本提交的磁盘写入窗口；写盘失败时保留最近的记录。
    private var pendingDiskWrites: [DiskWriteWindow] = []
    /// 从库中最大标识继续递增；同一进程内不会因重试产生重复标识。
    private var nextID: Int64 = 0
    /// 连接初始化是否已经成功，以区分首次读取与失败重试。
    private var initialized = false
    /// 打开失败后的下一次允许时间，避免每秒反复触碰不可写目录。
    private var retryAfter: TimeInterval = 0
    /// 每分钟一次批量事务，暂停时取消，不新增高频写盘任务。
    private var timer: DispatchSourceTimer?
    /// 最近成功清理的单调时刻，系统校时不改变每小时清理节奏。
    private var lastCleanup: TimeInterval = 0
    /// 仅在实际尝试清理时记录统一日志，成功使用 notice 级别以便事后查询。
    /// 不在每分钟的节流检查或每个采样点输出日志，不增加常驻定时器和独立日志文件。
    private let logger = Logger(subsystem: "com.local.NetworkSpeedMonitor", category: "trend-history")
    /// 最近批量写入失败时向可见页面说明持久化受限，内存中的实时曲线仍继续工作。
    private var writeFailed = false
    /// 只有当前可见趋势需要的列才投递主线程通知，隐藏时不为历史存储额外唤醒 UI。
    private var observedMask: Int64 = 0
    /// 数据库失败时的有界缓冲上限，不让常驻内存无限增长。
    private static let maximumPending = 8192
    /// 写入窗口可包含多个应用，单独限制积压窗口数以约束存储故障时的内存。
    private static let maximumPendingDiskWrites = 512
    /// 整机原始样本与进程写入窗口统一保留七天，物理删除可比查询边界晚至下一次低频清理。
    private static let retention = TimeInterval(TrendRange.week.rawValue)

    /// 启动异步打开和分钟写入；不在主线程创建目录、查询或提交事务。
    init() {
        queue.async { [self] in
            _ = openDatabase()
            configureTimer(enabled: true)
        }
    }

    /// 接收真实采样结果，在队列内分配标识并通知 UI；不为每个样本执行 SQL。
    func append(time: Date, segment: String, spacing: TimeInterval, values: [TrendValue]) {
        guard !values.isEmpty else { return }
        queue.async { [self] in
            nextID += 1
            let safe = values.map { TrendValue(metric: $0.metric, value: $0.value.flatMap { $0.isFinite ? $0 : nil }, estimated: $0.estimated) }
            let sample = TrendSample(id: nextID, time: time.timeIntervalSince1970,
                                     segment: segment, spacing: max(1, spacing), values: safe)
            pending.append(sample)
            if pending.count > Self.maximumPending { pending.removeFirst(pending.count - Self.maximumPending) }
            if sample.values.contains(where: { $0.metric.mask & observedMask != 0 }) {
                DispatchQueue.main.async { [weak self] in self?.onAppend?(sample) }
            }
        }
    }

    /// 缓冲已归属的磁盘字节和有效覆盖；连续零写入窗口合并，等待既有批次统一写盘。
    func appendDiskWrites(start: TimeInterval, end: TimeInterval, totals: [DiskWriteTotal]) {
        guard start.isFinite, end.isFinite, start < end else { return }
        queue.async { [self] in
            let nonzero = totals.filter { $0.bytes > 0 }
            if nonzero.isEmpty, let last = pendingDiskWrites.last, last.totals.isEmpty, last.end == start {
                pendingDiskWrites[pendingDiskWrites.count - 1] = DiskWriteWindow(start: last.start, end: end, totals: [])
            } else {
                pendingDiskWrites.append(DiskWriteWindow(start: start, end: end, totals: nonzero))
                if pendingDiskWrites.count > Self.maximumPendingDiskWrites {
                    pendingDiskWrites.removeFirst(pendingDiskWrites.count - Self.maximumPendingDiskWrites)
                }
            }
        }
    }

    /// 在同一队列中合并持久化记录与尚未提交的窗口，查询时裁剪到请求边界和保留上限。
    func loadDiskWrites(start: TimeInterval, end: TimeInterval, limit: Int,
                        completion: @escaping (DiskWriteHistorySnapshot) -> Void) {
        queue.async { [self] in
            var query = DiskWriteQuery(start: max(start, end - Self.retention), end: end)
            var error: String? = writeFailed ? "近期写入历史暂时无法保存" : nil
            if query.start.isFinite, query.end.isFinite, query.start < query.end {
                if !openDatabase() || !readDiskWrites(endingFrom: query.start.nextUp, startingBefore: query.end, visit: { query.add($0) }) {
                    error = "暂时无法读取磁盘写入历史"
                }
                for window in pendingDiskWrites { query.add(window) }
            }
            let snapshot = query.snapshot(limit: limit, error: error)
            DispatchQueue.main.async { completion(snapshot) }
        }
    }

    /// 通过结束时间索引读取窗口。普通排行读取与时段相交的窗口，周视图按整点读取左闭右开的桶。
    /// 最右边单独读取结束时间在下一桶、实际起点却早于截止时刻的跨界记录。
    private func readDiskWrites(endingFrom lower: TimeInterval, until upper: TimeInterval = .infinity,
                                startingBefore end: TimeInterval, visit: (DiskWriteWindow) -> Void) -> Bool {
        guard let database else { return false }
        let sql = "SELECT start,end,totals FROM disk_write_windows WHERE end >= ? AND end < ? AND start < ? ORDER BY end"
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK, let statement else { return false }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_bind_double(statement, 1, lower) == SQLITE_OK,
              sqlite3_bind_double(statement, 2, upper) == SQLITE_OK,
              sqlite3_bind_double(statement, 3, end) == SQLITE_OK else { return false }
        let decoder = JSONDecoder()
        var allReadable = true
        var status = sqlite3_step(statement)
        while status == SQLITE_ROW {
            let start = sqlite3_column_double(statement, 0), end = sqlite3_column_double(statement, 1)
            if sqlite3_column_type(statement, 2) == SQLITE_NULL {
                visit(DiskWriteWindow(start: start, end: end, totals: []))
            } else if let data = sqlite3_column_blob(statement, 2),
                      let totals = try? decoder.decode([DiskWriteTotal].self,
                          from: Data(bytes: data, count: Int(sqlite3_column_bytes(statement, 2)))) {
                visit(DiskWriteWindow(start: start, end: end, totals: totals))
            } else {
                allReadable = false
            }
            status = sqlite3_step(statement)
        }
        return allReadable && status == SQLITE_DONE
    }

    /// 二级页面切换时在同一串行队列更新订阅；关闭页面后不再投递其曲线样本。
    func observe(metrics: [TrendMetric]) {
        let mask = metrics.reduce(Int64(0)) { $0 | $1.mask }
        queue.async { [self] in
            observedMask = mask
            if mask & TrendMetric.diskRead.mask == 0 { clearWeeklyCaches() }
        }
    }

    /// 仅在打开弹窗、正常退出或系统暂停时额外请求提交；UI 不等待落库即可显示内存数据。
    func flush() { queue.async { [self] in commit() } }

    /// 暂停前提交缓冲并取消分钟定时器；恢复后重新计时，不为锁屏或睡眠唤醒机器。
    func setSuspended(_ suspended: Bool) {
        queue.async { [self] in
            if suspended { commit() }
            configureTimer(enabled: !suspended)
        }
    }

    /// 读取普通档位的落库和待写样本，按标识去重；切换档位后由界面丢弃过期结果。
    func load(metrics: [TrendMetric], range: TrendRange, completion: @escaping (TrendSnapshot) -> Void) {
        queue.async { [self] in
            let end = Date().timeIntervalSince1970, start = end - Double(range.rawValue)
            clearWeeklyCaches()
            var series: [TrendMetric: [TrendPoint]] = [:]
            var error: String? = writeFailed ? "近期趋势暂时无法保存，退出后可能丢失" : nil
            let available = openDatabase()
            var pendingIDs = Set(pending.map(\.id))
            if !available {
                error = "暂时无法保存或读取较早的趋势记录"
            } else {
                let readable = readSamples(metrics: metrics, from: start, until: end.nextUp) { sample in
                    pendingIDs.remove(sample.id)
                    for value in sample.values {
                        series[value.metric, default: []].append(sample.point(for: value))
                    }
                }
                if !readable { error = "暂时无法读取较早的趋势记录" }
            }
            for sample in pending where sample.time >= start && sample.time <= end && pendingIDs.contains(sample.id) {
                for value in sample.values where metrics.contains(value.metric) {
                    series[value.metric, default: []].append(sample.point(for: value))
                }
            }
            for metric in metrics {
                var sorted = (series[metric] ?? []).sorted { $0.time == $1.time ? $0.id < $1.id : $0.time < $1.time }
                for index in sorted.indices.dropFirst() {
                    let previous = sorted[index - 1]
                    sorted[index].breakBefore = sorted[index].time - previous.time > max(3, previous.spacing * 3)
                }
                series[metric] = metric.usesWindowBounds || sorted.count <= 800
                    ? sorted : TrendDownsampler.reduce(sorted, since: start, range: range)
            }
            let snapshot = TrendSnapshot(series: series, watermark: nextID, end: end, error: error)
            DispatchQueue.main.async { completion(snapshot) }
        }
    }

    /// 通过已有时间索引按实际采样顺序读取指定列，半开区间保证相邻小时互不重复。
    private func readSamples(metrics: [TrendMetric], from start: TimeInterval, until end: TimeInterval,
                             visit: (TrendSample) -> Void) -> Bool {
        guard let database else { return false }
        let columns = metrics.map(\.column).joined(separator: ",")
        let mask = metrics.reduce(Int64(0)) { $0 | $1.mask }
        let sql = "SELECT id,time,segment,spacing,estimated,mask,\(columns) FROM samples WHERE time>=? AND time<? AND (mask & ?) != 0 ORDER BY time,id"
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK, let statement else { return false }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_double(statement, 1, start)
        sqlite3_bind_double(statement, 2, end)
        sqlite3_bind_int64(statement, 3, mask)
        var status = sqlite3_step(statement)
        while status == SQLITE_ROW {
            let sampled = sqlite3_column_int64(statement, 5), estimated = sqlite3_column_int64(statement, 4)
            let values = metrics.enumerated().compactMap { index, metric -> TrendValue? in
                guard sampled & metric.mask != 0 else { return nil }
                let column = Int32(index + 6)
                let value = sqlite3_column_type(statement, column) == SQLITE_NULL ? nil : sqlite3_column_double(statement, column)
                return TrendValue(metric: metric, value: value, estimated: estimated & metric.mask != 0)
            }
            visit(TrendSample(id: sqlite3_column_int64(statement, 0), time: sqlite3_column_double(statement, 1),
                              segment: String(cString: sqlite3_column_text(statement, 2)), spacing: sqlite3_column_double(statement, 3),
                              values: values))
            status = sqlite3_step(statement)
        }
        return status == SQLITE_DONE
    }

    /// 一次后台读取给两张周曲线和写入榜同一个截止时间；只有七天磁盘详情调用此入口。
    func loadDiskWeek(limit: Int, completion: @escaping (TrendSnapshot, DiskWriteHistorySnapshot) -> Void) {
        queue.async { [self] in
            let end = Date().timeIntervalSince1970, start = end - Self.retention
            let available = openDatabase()
            var series: [TrendMetric: [TrendPoint]] = [:]
            let metrics = TrendMetric.diskMetrics
            let pendingByHour = Dictionary(grouping: pending.filter { sample in
                sample.time >= start && sample.time <= end && sample.values.contains { metrics.contains($0.metric) }
            }, by: { HistoryHour.start($0.time) })

            // 每小时的首末读数是真实边缘；跨桶时用原采样间隔识别休眠或停采。
            func join(_ chunk: [TrendMetric: [TrendPoint]]) {
                for (metric, points) in chunk {
                    guard var first = points.first else { continue }
                    if let previous = series[metric]?.last {
                        first.breakBefore = first.breakBefore || first.time - previous.time > max(3, previous.spacing * 3)
                    }
                    series[metric, default: []].append(first)
                    series[metric, default: []].append(contentsOf: points.dropFirst())
                }
            }
            let readable = weeklyTrends.visit(from: start, through: end, rawHours: Set(pendingByHour.keys), read: { hour in
                var rows: [TrendSample] = []
                let complete = available && readSamples(metrics: metrics, from: hour, until: hour + HistoryHour.duration) { rows.append($0) }
                return (rows, complete)
            }, summarize: { _, rows in Self.diskHourPoints(rows) }, useSummary: join, useRows: { hour, rows in
                var visible = rows.filter { $0.time >= start && $0.time <= end }
                if let uncommitted = pendingByHour[hour] {
                    visible.append(contentsOf: uncommitted)
                    visible.sort(by: TrendSample.ordered)
                }
                join(Self.diskHourPoints(visible))
            })
            let error = !readable ? "暂时无法读取较早的趋势记录" : (writeFailed ? "近期趋势暂时无法保存" : nil)
            let trend = TrendSnapshot(series: series, watermark: nextID, end: end, error: error)
            let ranking = weeklyWriteSnapshot(from: start, through: end, limit: limit, available: available)
            DispatchQueue.main.async { completion(trend, ranking) }
        }
    }

    /// 按真实采样顺序压缩一个小时，独立保留各指标的首末点、峰谷、无效读数和采样间隙。
    private static func diskHourPoints(_ samples: [TrendSample]) -> [TrendMetric: [TrendPoint]] {
        var points: [TrendMetric: [TrendPoint]] = [:]
        for sample in samples {
            for value in sample.values where TrendMetric.diskMetrics.contains(value.metric) {
                var point = sample.point(for: value)
                if let previous = points[value.metric]?.last {
                    point.breakBefore = point.time - previous.time > max(3, previous.spacing * 3)
                }
                points[value.metric, default: []].append(point)
            }
        }
        return points.mapValues { TrendDownsampler.reduce($0, since: -.infinity, range: .week) }
    }

    /// 整点之间复用已提交的全部应用汇总，首尾、跨界及未提交窗口仍逐条按实际重叠时长累计。
    private func weeklyWriteSnapshot(from start: TimeInterval, through end: TimeInterval, limit: Int,
                                     available: Bool) -> DiskWriteHistorySnapshot {
        var query = DiskWriteQuery(start: start, end: end)
        let readable = weeklyWrites.visit(from: start, through: end, read: { hour in
            let upper = hour + HistoryHour.duration
            var rows: [DiskWriteWindow] = []
            let complete = available && readDiskWrites(endingFrom: hour, until: upper, startingBefore: upper) { rows.append($0) }
            return (rows, complete)
        }, summarize: DiskWriteHour.init, useSummary: { hour in
            for window in hour.crossing { query.add(window) }
            query.merge(hour.whole)
        }, useRows: { _, rows in
            for window in rows { query.add(window) }
        })
        // 少数跨越当前小时右端的窗口也可能与查询相交，使用结束时间索引从下一小时开始读取。
        let nextHour = HistoryHour.start(end) + HistoryHour.duration
        let tailReadable = available && readDiskWrites(endingFrom: nextHour, startingBefore: end) { query.add($0) }
        for window in pendingDiskWrites { query.add(window) }
        let error = !readable || !tailReadable ? "暂时无法读取磁盘写入历史" : (writeFailed ? "近期写入历史暂时无法保存" : nil)
        return query.snapshot(limit: limit, error: error)
    }

    /// 离开七天档释放所有小时摘要和首尾原始记录，后台采样无需维护视图缓存。
    private func clearWeeklyCaches() {
        weeklyTrends.clear()
        weeklyWrites.clear()
    }

    /// 正常退出时等待最后一个批次提交并关闭连接，不遗留独立采集进程。
    func shutdown() {
        queue.sync {
            timer?.cancel(); timer = nil
            commit()
            if let database { sqlite3_close(database) }
            database = nil
        }
    }

    /// 分钟定时器容许五秒合并延迟；所有写入仍只发生在串行队列。
    private func configureTimer(enabled: Bool) {
        timer?.cancel(); timer = nil
        guard enabled else { return }
        let source = DispatchSource.makeTimerSource(queue: queue)
        source.schedule(deadline: .now() + .seconds(60), repeating: .seconds(60), leeway: .seconds(5))
        source.setEventHandler { [weak self] in self?.commit() }
        timer = source; source.resume()
    }

    /// 创建本应用数据目录和固定标量表；WAL 有界检查点避免长期打开后日志无限增长。
    private func openDatabase() -> Bool {
        if database != nil { return true }
        let now = ProcessInfo.processInfo.systemUptime
        guard now >= retryAfter else { return false }
        retryAfter = now + 60
        var opened: OpaquePointer?
        do {
            let base = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                   appropriateFor: nil, create: true)
            let directory = base.appendingPathComponent("NetworkSpeedMonitor", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let path = directory.appendingPathComponent("History.sqlite").path
            guard sqlite3_open_v2(path, &opened, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK,
                  let opened else { throw CocoaError(.fileWriteUnknown) }
            sqlite3_busy_timeout(opened, 150)
            let columns = TrendMetric.allCases.map { "\($0.column) REAL" }.joined(separator: ",")
            let schema = """
                PRAGMA journal_mode=WAL;
                PRAGMA synchronous=NORMAL;
                PRAGMA wal_autocheckpoint=256;
                CREATE TABLE IF NOT EXISTS samples(id INTEGER PRIMARY KEY,time REAL NOT NULL,segment TEXT NOT NULL,spacing REAL NOT NULL,mask INTEGER NOT NULL,estimated INTEGER NOT NULL,\(columns));
                CREATE INDEX IF NOT EXISTS samples_time ON samples(time);
                CREATE TABLE IF NOT EXISTS disk_write_windows(start REAL NOT NULL,end REAL NOT NULL,totals BLOB);
                CREATE INDEX IF NOT EXISTS disk_write_end ON disk_write_windows(end);
                """
            guard sqlite3_exec(opened, schema, nil, nil, nil) == SQLITE_OK else { throw CocoaError(.fileWriteUnknown) }
            if !initialized {
                var statement: OpaquePointer?
                guard sqlite3_prepare_v2(opened, "SELECT COALESCE(MAX(id),0) FROM samples", -1, &statement, nil) == SQLITE_OK,
                      let statement else { throw CocoaError(.fileReadUnknown) }
                defer { sqlite3_finalize(statement) }
                guard sqlite3_step(statement) == SQLITE_ROW else { throw CocoaError(.fileReadUnknown) }
                let oldMaximum = sqlite3_column_int64(statement, 0)
                // 首次打开失败后可能已有内存样本，统一平移标识以避免覆盖上次运行的数据。
                if oldMaximum > 0 {
                    pending = pending.map { TrendSample(id: $0.id + oldMaximum, time: $0.time,
                        segment: $0.segment, spacing: $0.spacing, values: $0.values) }
                    nextID += oldMaximum
                }
                initialized = true
            }
            database = opened
            cleanup(now: Date().timeIntervalSince1970)
            return true
        } catch {
            if let opened { sqlite3_close(opened) }
            return false
        }
    }

    /// 一个事务提交整个缓冲；任何插入或提交失败都回滚并保留待写记录。
    private func commit() {
        guard openDatabase(), let database else { writeFailed = true; return }
        let now = Date().timeIntervalSince1970
        pending.removeAll { $0.time < now - Self.retention }
        pendingDiskWrites.removeAll { $0.end <= now - Self.retention }
        if !pending.isEmpty || !pendingDiskWrites.isEmpty {
            guard sqlite3_exec(database, "BEGIN IMMEDIATE", nil, nil, nil) == SQLITE_OK else { writeFailed = true; return }
            if writePendingSamples(to: database), writePendingDiskWrites(to: database),
               sqlite3_exec(database, "COMMIT", nil, nil, nil) == SQLITE_OK {
                // 回滚前缓冲仍独立参与查询，只有成功提交的数据才进入已落盘的缓存。
                weeklyTrends.didCommit(pending, time: { sample in
                    sample.values.contains { TrendMetric.diskMetrics.contains($0.metric) } ? sample.time : nil
                }, orderedBy: TrendSample.ordered)
                weeklyWrites.didCommit(pendingDiskWrites, time: { $0.end }, orderedBy: { $0.end < $1.end })
                pending.removeAll(keepingCapacity: true)
                pendingDiskWrites.removeAll(keepingCapacity: true)
                writeFailed = false
            } else { sqlite3_exec(database, "ROLLBACK", nil, nil, nil); writeFailed = true }
        }
        cleanup(now: now)
    }

    /// 写入整机标量缓冲；事务由提交方管理，使原始趋势与磁盘窗口共享一次提交。
    private func writePendingSamples(to database: OpaquePointer) -> Bool {
        guard !pending.isEmpty else { return true }
        let columns = TrendMetric.allCases.map(\.column)
        let placeholders = Array(repeating: "?", count: 6 + columns.count).joined(separator: ",")
        let sql = "INSERT OR IGNORE INTO samples(id,time,segment,spacing,mask,estimated,\(columns.joined(separator: ","))) VALUES(\(placeholders))"
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK, let statement else { return false }
        defer { sqlite3_finalize(statement) }
        for sample in pending {
            sqlite3_reset(statement); sqlite3_clear_bindings(statement)
            sqlite3_bind_int64(statement, 1, sample.id); sqlite3_bind_double(statement, 2, sample.time)
            _ = sample.segment.withCString { sqlite3_bind_text(statement, 3, $0, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self)) }
            sqlite3_bind_double(statement, 4, sample.spacing)
            sqlite3_bind_int64(statement, 5, sample.values.reduce(0) { $0 | $1.metric.mask })
            sqlite3_bind_int64(statement, 6, sample.values.filter(\.estimated).reduce(0) { $0 | $1.metric.mask })
            for value in sample.values {
                if let number = value.value { sqlite3_bind_double(statement, Int32(value.metric.rawValue + 7), number) }
            }
            guard sqlite3_step(statement) == SQLITE_DONE else { return false }
        }
        return true
    }

    /// 将每个采样窗口写成一行；窗口内非零 App 的字节合并保存，零写入只保存覆盖。
    private func writePendingDiskWrites(to database: OpaquePointer) -> Bool {
        guard !pendingDiskWrites.isEmpty else { return true }
        let sql = "INSERT INTO disk_write_windows(start,end,totals) VALUES(?,?,?)"
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK, let statement else { return false }
        defer { sqlite3_finalize(statement) }
        let encoder = JSONEncoder()
        for window in pendingDiskWrites {
            sqlite3_reset(statement)
            guard sqlite3_bind_double(statement, 1, window.start) == SQLITE_OK,
                  sqlite3_bind_double(statement, 2, window.end) == SQLITE_OK else { return false }
            if window.totals.isEmpty {
                guard sqlite3_bind_null(statement, 3) == SQLITE_OK else { return false }
            } else {
                guard let data = try? encoder.encode(window.totals), let size = Int32(exactly: data.count) else { return false }
                let status = data.withUnsafeBytes {
                    sqlite3_bind_blob(statement, 3, $0.baseAddress, size, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
                }
                guard status == SQLITE_OK else { return false }
            }
            guard sqlite3_step(statement) == SQLITE_DONE else { return false }
        }
        return true
    }

    /// 启动与每小时删除过期行，重用空闲页；不在采样路径执行全库 VACUUM。
    /// 每次实际尝试记录清理时刻、删除条数和单调时钟耗时；失败记录 SQLite 原因并保留原重试节奏。
    private func cleanup(now: TimeInterval) {
        let uptime = ProcessInfo.processInfo.systemUptime
        guard let database, lastCleanup == 0 || uptime - lastCleanup >= 3600 else { return }
        let cutoff = now - Self.retention
        var status = deleteExpired("DELETE FROM samples WHERE time < ?", before: cutoff, from: database)
        weeklyTrends.discard(through: cutoff)
        weeklyWrites.discard(through: cutoff)
        let deletedRows = status == SQLITE_DONE ? sqlite3_changes(database) : 0
        if status == SQLITE_DONE {
            status = deleteExpired("DELETE FROM disk_write_windows WHERE end <= ?", before: cutoff, from: database)
        }
        let durationMilliseconds = (ProcessInfo.processInfo.systemUptime - uptime) * 1000
        let cleanupTime = ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: now))
        if status == SQLITE_DONE {
            lastCleanup = uptime
            let deletedWindows = sqlite3_changes(database)
            logger.notice("History cleanup succeeded: time=\(cleanupTime, privacy: .public) deleted_rows=\(deletedRows) deleted_disk_windows=\(deletedWindows) duration_ms=\(durationMilliseconds)")
        } else {
            let message = String(cString: sqlite3_errmsg(database))
            logger.error("History cleanup failed: time=\(cleanupTime, privacy: .public) deleted_rows=\(deletedRows) duration_ms=\(durationMilliseconds) sqlite_code=\(status) error=\(message, privacy: .public)")
        }
    }

    /// 执行固定 SQL 的保留清理，使用同一截止时间以处理跨查询窗口的历史。
    private func deleteExpired(_ sql: String, before cutoff: TimeInterval, from database: OpaquePointer) -> Int32 {
        var statement: OpaquePointer?
        let prepareStatus = sqlite3_prepare_v2(database, sql, -1, &statement, nil)
        guard prepareStatus == SQLITE_OK, let statement else { return prepareStatus }
        defer { sqlite3_finalize(statement) }
        let bindStatus = sqlite3_bind_double(statement, 1, cutoff)
        guard bindStatus == SQLITE_OK else { return bindStatus }
        return sqlite3_step(statement)
    }
}
