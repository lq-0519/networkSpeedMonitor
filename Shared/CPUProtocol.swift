import Foundation

/// 主程序与管理员采集器共享的固定身份；连接两端都验证证书和可执行文件标识。
enum CPUServiceIdentity {
    /// launchd 服务名、辅助程序签名标识和安装文件名保持一致。
    static let label = "com.local.NetworkSpeedMonitor.CPUHelper"
    /// 已安装工具的唯一位置，由系统的特权工具安装服务管理。
    static let installedPath = "/Library/PrivilegedHelperTools/" + label
    /// 只接受本机既有固定签名，不使用任意同名程序。
    static let certificate = BuildSigningIdentity.certificate
    /// 辅助服务只允许本工具请求只读统计。
    static let clientRequirement = "identifier \"com.local.NetworkSpeedMonitor\" and certificate root = H\"\(certificate)\""
    /// 主程序同样校验服务身份，拒绝其他程序伪装成采集器。
    static let helperRequirement = "identifier \"\(label)\" and certificate root = H\"\(certificate)\""
    /// 采样协议版本；不兼容时要求更新采集器，而非误读旧字段。
    static let protocolVersion = 1
}

/// 本地 XPC 只暴露一次全量只读快照，不接受命令、文件路径或修改系统状态的参数。
@objc(CPUServiceProtocol) protocol CPUServiceProtocol {
    /// 异步返回有版本号的 JSON 快照；错误通过独立字符串返回，不伪造零占用。
    func readSnapshot(withReply reply: @escaping (Data?, String?) -> Void)
}

/// 单个进程的累计 CPU 时间，进程启动时间用于识别 PID 重用。
struct CPUProcessCounter: Codable {
    /// 系统进程标识，包含内核进程 PID 0。
    let pid: Int32
    /// 进程创建身份；rusage 使用 Mach 启动时刻，旧接口回退使用 Unix 微秒，仅比较同源值。
    let started: UInt64
    /// 用户态与内核态累计 CPU 时间，rusage 与 task 接口均使用 Mach absolute ticks。
    let ticks: UInt64
    /// 内核提供的显示名称，不依赖主程序能否读取受限进程元数据。
    let name: String
    /// 可执行文件路径，无法读取时为空并保留独立进程归属。
    let path: String
    /// 读取进程元数据时的父 PID；用于识别子进程退出后累计值转入的进程，旧服务或无法确认时为空。
    var parentPID: Int32? = nil
    /// 内核认定的负责进程 PID；进程为自己负责时为空，旧服务或跨用户无权限时也为空。
    var responsiblePID: Int32? = nil
    /// 内核已经累计到本进程的已回收子进程 CPU 时间，包含它们已回收的后代；单位为 Mach absolute ticks。
    var reapedTicks: UInt64? = nil
    /// PID 与创建时刻联合构成稳定采样身份。
    var identity: String { "\(pid):\(started)" }
}

/// 一轮进程统计的完整结果，包含权限覆盖范围和换算所需的系统信息。
struct CPUProcessSnapshot: Codable {
    /// 用于检测安装后新旧辅助程序是否兼容。
    let version: Int
    /// 快照时间使用单调时钟，不受系统日期调整影响。
    let uptime: TimeInterval
    /// 整机逻辑核心数，所有排行统一除以此值。
    let cores: Int
    /// Mach tick 到秒的转换因子，避免 Apple Silicon 上出现时间单位误差。
    let secondsPerTick: Double
    /// 服务实际有效用户是否为 root，主程序据此报告权限状态。
    let privileged: Bool
    /// 因权限或保护策略无法读取的进程数。
    let denied: Int
    /// 采样中已退出或暂时不可读的进程数。
    let skipped: Int
    /// 成功获取 CPU 计数的进程集合，包含本周期没有 CPU 活动的进程。
    let processes: [CPUProcessCounter]
    /// 新版服务在同一次 PID 枚举中读取磁盘计数；可选字段保证旧服务的 CPU 快照仍能解码。
    var diskProcesses: [DiskProcessCounter]? = nil
    /// 磁盘接口独立统计权限失败；不能使用 CPU 接口的覆盖数量代替。
    var diskDenied: Int? = nil
    /// 磁盘采样期间退出或暂时不可读的进程数，和权限失败分别记录。
    var diskSkipped: Int? = nil
    /// 新版服务在同一次 rusage 查询中返回进程物理占用；可选字段使旧服务继续提供 CPU 和磁盘数据。
    var memoryProcesses: [MemoryProcessCounter]? = nil
    /// 内存接口因权限或系统保护未能读取的进程数，不能用 CPU 接口覆盖数代替。
    var memoryDenied: Int? = nil
    /// 内存采样期间退出或暂时不可读的进程数，与权限失败分别展示。
    var memorySkipped: Int? = nil
    /// 仅包含服务端进程枚举与计数读取的耗时；旧服务缺省，诊断可与客户端等待时长区分。
    var collectionDuration: TimeInterval? = nil
    /// 进程快照完成时的 Mach absolute tick，用于确认新 PID 是否确实在上一轮之后启动。
    var endTick: UInt64? = nil
    /// 同一轮快照完成时读取的整机 CPU 状态计数，用于估算全量进程排行未解释的占用。
    var hostTicks: [UInt32]? = nil
    /// 采集服务是否支持内核负责进程归属；旧服务缺省，主程序据此提示更新采集服务。
    var responsibleAttribution: Bool? = nil
}

/// 同一轮进程快照内的 PID 到可执行路径索引；归属查询据此找到负责进程的路径，不再额外查询系统。
struct ProcessPathIndex {
    /// PID 到可执行路径的映射，只包含本轮快照中确实读到路径的进程。
    private var paths: [Int32: String] = [:]

    /// 用一轮快照建立索引；snapshot 是采集端返回的完整快照，依次从 CPU、磁盘和内存列表补齐路径。
    init(snapshot: CPUProcessSnapshot) {
        paths.reserveCapacity(snapshot.processes.count)
        for process in snapshot.processes where !process.path.isEmpty { paths[process.pid] = process.path }
        for process in snapshot.diskProcesses ?? [] where paths[process.pid] == nil && !process.path.isEmpty {
            paths[process.pid] = process.path
        }
        for process in snapshot.memoryProcesses ?? [] where paths[process.pid] == nil && !process.path.isEmpty {
            paths[process.pid] = process.path
        }
    }

    /// 返回指定 PID 在本轮快照里的可执行路径；pid 是负责进程标识，快照中没有或路径为空时返回 nil。
    func path(for pid: Int32) -> String? { paths[pid] }
}

/// 内核归属到单个进程的当前物理内存占用；使用 footprint 避免把共享页和虚拟地址空间直接相加。
struct MemoryProcessCounter: Codable {
    /// 本轮进程标识；与启动时刻联合用于区分 PID 重用。
    let pid: Int32
    /// rusage 同一次查询返回的启动时刻，单位为 Mach absolute ticks。
    let started: UInt64
    /// 内核统计的物理 footprint 字节数，适合按应用合并展示当前占用。
    let footprintBytes: UInt64
    /// 可读进程名，路径缺失时仍保留独立系统进程。
    let name: String
    /// 用于复用主应用的最外层 App 归属规则。
    let path: String
    /// 内核认定的负责进程 PID；进程为自己负责时为空，旧服务或跨用户无权限时也为空。
    var responsiblePID: Int32? = nil
    /// 防止退出进程的 PID 被新进程重用后错误保留旧身份。
    var identity: String { "\(pid):\(started)" }
}

/// 内核归属到单个进程的累计磁盘 I/O，包含该进程在所有存储设备上的读写。
struct DiskProcessCounter: Codable {
    /// 本轮进程标识；差分时必须同时比较启动时刻。
    let pid: Int32
    /// rusage 同一次查询返回的启动时刻，单位为 Mach absolute ticks。
    let started: UInt64
    /// 内核累计归属的磁盘读取字节数，不能把累计首帧显示成实时速度。
    let readBytes: UInt64
    /// 内核累计归属的磁盘写入字节数，不等同于应用文件大小或文件写入调用次数。
    let writtenBytes: UInt64
    /// 可读进程名，路径缺失时仍保留独立系统进程。
    let name: String
    /// 用于复用主应用的最外层 App 归属规则。
    let path: String
    /// 内核认定的负责进程 PID；进程为自己负责时为空，旧服务或跨用户无权限时也为空。
    var responsiblePID: Int32? = nil
    /// 防止退出进程的 PID 被新进程重用后串接累计读写。
    var identity: String { "\(pid):\(started)" }
}

/// 一个可靠差分窗口内的进程读写速度；均以字节每秒表示。
struct DiskProcessUsage {
    /// 最新样本的进程身份及应用归属元数据。
    let process: DiskProcessCounter
    /// 实际采样间隔中的平均磁盘读取速度。
    let read: Double
    /// 实际采样间隔中的平均磁盘写入速度。
    let write: Double
}

/// 对磁盘累计计数做独立差分；旧服务、权限变化、暂停和计数回退均不能产生虚假速度。
final class DiskUsageAccumulator {
    /// 只保留相邻的一轮快照，关闭详情后释放。
    private var previous: CPUProcessSnapshot?

    /// 关闭、采集失败或修改间隔后重新建立基线。
    func reset() { previous = nil }

    /// 首轮返回 nil；新进程及回退计数跳过，合法的零增量保留为零速度。
    func consume(_ snapshot: CPUProcessSnapshot) -> [DiskProcessUsage]? {
        let old = previous
        previous = snapshot
        guard let processes = snapshot.diskProcesses, let old, let oldProcesses = old.diskProcesses,
              snapshot.privileged == old.privileged else { return nil }
        let duration = snapshot.uptime - old.uptime
        guard duration.isFinite, duration >= 0.1, duration <= 30 else { return nil }
        let counters = Dictionary(oldProcesses.map { ($0.identity, $0) }, uniquingKeysWith: { _, new in new })
        return processes.compactMap { process in
            guard let before = counters[process.identity], process.readBytes >= before.readBytes,
                  process.writtenBytes >= before.writtenBytes else { return nil }
            return DiskProcessUsage(process: process,
                read: Double(process.readBytes - before.readBytes) / duration,
                write: Double(process.writtenBytes - before.writtenBytes) / duration)
        }
    }
}

/// 两次采样间的进程整机占比；保留对应身份信息供应用归类。
struct CPUProcessUsage {
    /// 最新一轮的进程身份与元数据。
    let process: CPUProcessCounter
    /// 占整机 CPU 的百分比，包含自身及本窗口补计的已退出子进程。
    let percent: Double
    /// 已退出子进程占整机的百分点，已包含在 percent 内，不可重复相加。
    var reapedPercent: Double = 0
}

/// 差分计算器独立于采集权限；首次、长时间暂停及 PID 重用均重新建立基线。
final class CPUUsageAccumulator {
    /// 前一轮快照仅保存在内存里，关闭详情即释放。
    private var previous: CPUProcessSnapshot?
    /// 最近窗口的整机占用减去全部已归因进程；缺少同窗口整机计数时为空。
    private(set) var unattributedPercent: Double?

    /// 丢弃旧累计值，防止跨休眠、权限变化或刷新间隔变化出现尖峰。
    func reset() { previous = nil; unattributedPercent = nil }

    /// 计算相邻两轮的进程 CPU 占比。snapshot 是当前快照，已回收子进程只补计扣除上轮累计基线后的增量。
    func consume(_ snapshot: CPUProcessSnapshot) -> [CPUProcessUsage]? {
        unattributedPercent = nil
        let old = previous
        previous = snapshot
        guard let old, snapshot.cores == old.cores, snapshot.privileged == old.privileged,
              snapshot.secondsPerTick == old.secondsPerTick else { return nil }
        let duration = snapshot.uptime - old.uptime
        guard duration.isFinite, duration >= 0.1, duration <= 30, snapshot.cores > 0,
              snapshot.secondsPerTick > 0, snapshot.secondsPerTick.isFinite else { return nil }
        let previousByPID = Dictionary(old.processes.map { ($0.pid, $0) }, uniquingKeysWith: { _, new in new })
        let currentByPID = Dictionary(snapshot.processes.map { ($0.pid, $0) }, uniquingKeysWith: { _, new in new })
        let transferred = transferredBaselines(from: previousByPID, to: currentByPID)
        let percentPerTick = snapshot.secondsPerTick / duration / Double(snapshot.cores) * 100
        let values = snapshot.processes.compactMap { process -> CPUProcessUsage? in
            let before = previousByPID[process.pid].flatMap { $0.started == process.started ? $0 : nil }
            let ownBaseline: UInt64
            let reapedBaseline: UInt64?
            if let before {
                ownBaseline = before.ticks
                reapedBaseline = before.reapedTicks
            } else if let endTick = old.endTick, process.reapedTicks != nil, process.started > endTick {
                ownBaseline = 0
                reapedBaseline = 0
            } else {
                return nil
            }
            guard process.ticks >= ownBaseline else { return nil }
            let ownPercent = Double(process.ticks - ownBaseline) * percentPerTick
            guard ownPercent.isFinite else { return nil }
            var reapedPercent = 0.0
            if process.pid > 1, let reapedBaseline, let reaped = process.reapedTicks, reaped >= reapedBaseline {
                let delta = reaped - reapedBaseline
                let baseline = transferred[process.pid, default: 0]
                if delta > baseline {
                    reapedPercent = min(max(0, 100 - ownPercent), Double(delta - baseline) * percentPerTick)
                }
            }
            return CPUProcessUsage(process: process, percent: min(100, ownPercent + reapedPercent),
                                   reapedPercent: reapedPercent)
        }
        if let oldTicks = old.hostTicks, let newTicks = snapshot.hostTicks,
           let system = CPUSystemReader.usage(from: oldTicks, to: newTicks) {
            unattributedPercent = max(0, system.total - values.reduce(0) { $0 + $1.percent })
        }
        return values
    }

    /// 用前一轮的父子关系找出可能转入存活祖先进程的旧累计量。
    /// previous 是上轮按 PID 索引的进程，current 用于核对相同 PID 是否仍是同一进程。
    private func transferredBaselines(from previous: [Int32: CPUProcessCounter],
                                      to current: [Int32: CPUProcessCounter]) -> [Int32: UInt64] {
        var result: [Int32: UInt64] = [:]
        for process in previous.values where process.reapedTicks != nil && current[process.pid]?.started != process.started {
            var child = process
            while let parentPID = child.parentPID, parentPID > 1,
                  let parent = previous[parentPID], parent.reapedTicks != nil, parent.started < child.started {
                if current[parentPID]?.started == parent.started {
                    let ownAndReaped = process.ticks.addingReportingOverflow(process.reapedTicks ?? 0)
                    let sum = result[parentPID, default: 0].addingReportingOverflow(ownAndReaped.partialValue)
                    result[parentPID] = ownAndReaped.overflow || sum.overflow ? UInt64.max : sum.partialValue
                    break
                }
                child = parent
            }
        }
        return result
    }
}
