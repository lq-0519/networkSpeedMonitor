import Foundation
import Darwin

/// 内核负责进程查询符号；该符号不在公开 SDK 头文件中，只在运行时解析一次，系统缺少时为空。
private let responsiblePIDLookup: (@convention(c) (Int32) -> Int32)? = {
    guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "responsibility_get_pid_responsible_for_pid") else {
        return nil
    }
    return unsafeBitCast(symbol, to: (@convention(c) (Int32) -> Int32).self)
}()

/// 查询内核认定的负责进程 PID；pid 是待查询进程，符号缺失、跨用户无权限或进程不存在时返回 nil。
private func readResponsiblePID(pid: Int32) -> Int32? {
    guard let lookup = responsiblePIDLookup else { return nil }
    let responsible = lookup(pid)
    return responsible > 0 && responsible != pid ? responsible : nil
}

/// 读取系统已维护的计数器；无抓取线程、无历史日志、无外部命令。
final class CPUProcessReader {
    /// 以 PID 缓存元数据，并同时验证启动时刻和可执行映像，避免 PID 重用或 exec 后错误归属。
    private var metadata: [Int32: ProcessMetadata] = [:]
    /// 本机 absolute tick 的换算因子；rusage 与 task 回退均使用同一时间单位。
    private let secondsPerTick: Double
    /// 在进程枚举结束时读取整机计数，用同一组快照比较整机和进程占用。
    private let systemReader = CPUSystemReader()

    /// 不随每轮占用变化的进程元数据；映像 UUID 变化时重新查询名称和路径。
    private struct ProcessMetadata {
        /// rusage 提供的进程启动时刻，用于检测 PID 重用。
        let started: UInt64
        /// 当前可执行映像的 UUID，用于检测原 PID 上的 exec。
        let executable: UUID
        /// 内核提供的进程名称，失败时保留可读的 PID 文本。
        let name: String
        /// 可执行路径；受保护进程可为空，不猜测应用归属。
        let path: String
        /// 查询名称时一并读取的父 PID，避免每轮采样增加一次逐进程查询。
        let parentPID: Int32?
        /// 内核认定的负责进程 PID；进程为自己负责、无权限或旧系统不支持时为空。
        let responsiblePID: Int32?
    }

    /// 从内核读取时间基准，不硬编码 Intel 或 Apple Silicon 时钟频率。
    init() {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        secondsPerTick = Double(info.numer) / Double(info.denom) / 1_000_000_000
    }

    /// CPU、磁盘和内存复用一次 rusage 查询；正常路径不再逐进程读取需要汇总线程的 TASKALLINFO。
    func snapshot() -> CPUProcessSnapshot {
        let began = ProcessInfo.processInfo.systemUptime
        let capacity = min(131_072, max(1024, Int(proc_listallpids(nil, 0)) + 256))
        var pids = [Int32](repeating: 0, count: capacity)
        let count = pids.withUnsafeMutableBytes { Int(proc_listallpids($0.baseAddress, Int32($0.count))) }
        var processes: [CPUProcessCounter] = [], nextMetadata: [Int32: ProcessMetadata] = [:]
        var denied = 0, skipped = 0, diskDenied = 0, diskSkipped = 0
        var memoryDenied = 0, memorySkipped = 0
        var diskProcesses: [DiskProcessCounter] = []
        var memoryProcesses: [MemoryProcessCounter] = []
        for pid in pids.prefix(max(0, min(count, capacity))) {
            var usage = rusage_info_v2()
            let rusageReadable = withUnsafeMutablePointer(to: &usage) {
                $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V2, $0) == 0 }
            }
            if !rusageReadable {
                // 先保存 rusage 的权限状态，后续 CPU 回退查询会改变 errno。
                if errno == EPERM || errno == EACCES {
                    diskDenied += 1
                    memoryDenied += 1
                } else {
                    diskSkipped += 1
                    memorySkipped += 1
                }
                // kernel_task 等不支持 rusage 的进程仍沿用原 CPU 接口，不减少原有 CPU 覆盖范围。
                if let process = fallbackCPU(pid: pid) { processes.append(process) }
                else if errno == EPERM || errno == EACCES { denied += 1 }
                else { skipped += 1 }
                continue
            }
            let executable = UUID(uuid: usage.ri_uuid)
            let item: ProcessMetadata
            if let cached = metadata[pid], cached.started == usage.ri_proc_start_abstime,
               cached.executable == executable {
                item = cached
            } else {
                item = readMetadata(pid: pid, started: usage.ri_proc_start_abstime, executable: executable)
            }
            nextMetadata[pid] = item
            let total = usage.ri_user_time.addingReportingOverflow(usage.ri_system_time)
            let reaped = usage.ri_child_user_time.addingReportingOverflow(usage.ri_child_system_time)
            processes.append(CPUProcessCounter(pid: pid, started: item.started,
                ticks: total.overflow ? UInt64.max : total.partialValue, name: item.name, path: item.path,
                parentPID: item.parentPID, responsiblePID: item.responsiblePID,
                reapedTicks: reaped.overflow ? nil : reaped.partialValue))
            diskProcesses.append(DiskProcessCounter(pid: pid, started: item.started,
                readBytes: usage.ri_diskio_bytesread, writtenBytes: usage.ri_diskio_byteswritten,
                name: item.name, path: item.path, responsiblePID: item.responsiblePID))
            memoryProcesses.append(MemoryProcessCounter(pid: pid, started: item.started,
                footprintBytes: usage.ri_phys_footprint, name: item.name, path: item.path,
                responsiblePID: item.responsiblePID))
        }
        metadata = nextMetadata
        let hostTicks = systemReader.readTicks()
        let endTick = mach_absolute_time()
        let completed = ProcessInfo.processInfo.systemUptime
        return CPUProcessSnapshot(version: CPUServiceIdentity.protocolVersion,
            uptime: completed, cores: ProcessInfo.processInfo.activeProcessorCount,
            secondsPerTick: secondsPerTick, privileged: geteuid() == 0,
            denied: denied, skipped: skipped, processes: processes,
            diskProcesses: diskProcesses, diskDenied: diskDenied, diskSkipped: diskSkipped,
            memoryProcesses: memoryProcesses, memoryDenied: memoryDenied, memorySkipped: memorySkipped,
            collectionDuration: completed - began, endTick: endTick, hostTicks: hostTicks,
            responsibleAttribution: true)
    }

    /// 同一次 BSD 查询读取名称和父 PID，并读取可执行路径。pid 指定进程，
    /// started 和 executable 分别是本轮 rusage 的启动时刻和映像标识，用于后续缓存核对。
    private func readMetadata(pid: Int32, started: UInt64, executable: UUID) -> ProcessMetadata {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        let readable = proc_pidinfo(pid, PROC_PIDTBSDINFO, 1, &info, size) == size
        var name = ""
        if readable {
            name = withUnsafeBytes(of: info.pbi_name) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            if name.isEmpty {
                name = withUnsafeBytes(of: info.pbi_comm) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            }
        }
        var buffer = [CChar](repeating: 0, count: 4096)
        let path = proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 ? String(cString: buffer) : ""
        return ProcessMetadata(started: started, executable: executable,
            name: name.isEmpty ? (pid == 0 ? "kernel_task" : "进程 \(pid)") : name, path: path,
            parentPID: readable ? Int32(exactly: info.pbi_ppid) : nil,
            responsiblePID: readResponsiblePID(pid: pid))
    }

    /// 仅为 rusage 失败的进程回退；两种接口均返回 Mach ticks，不能将累计值误当成纳秒。
    private func fallbackCPU(pid: Int32) -> CPUProcessCounter? {
        var info = proc_taskallinfo()
        let size = Int32(MemoryLayout<proc_taskallinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTASKALLINFO, 0, &info, size) == size else { return nil }
        let name = withUnsafePointer(to: &info.pbsd.pbi_name) {
            $0.withMemoryRebound(to: CChar.self, capacity: 32) { String(cString: $0) }
        }
        var buffer = [CChar](repeating: 0, count: 4096)
        let path = proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 ? String(cString: buffer) : ""
        let ticks = info.ptinfo.pti_total_user.addingReportingOverflow(info.ptinfo.pti_total_system)
        return CPUProcessCounter(pid: pid,
            started: info.pbsd.pbi_start_tvsec * 1_000_000 + info.pbsd.pbi_start_tvusec,
            ticks: ticks.overflow ? UInt64.max : ticks.partialValue,
            name: name.isEmpty ? (pid == 0 ? "kernel_task" : "进程 \(pid)") : name, path: path)
    }

    /// 关闭详情时回收进程元数据，不在常驻状态保存完整进程表。
    func reset() { metadata.removeAll() }
}

/// 整机 CPU 的本周期占比，用户态与系统态均已按全部核心归一化。
struct CPUSystemUsage {
    /// 全部非空闲 CPU 时间占比。
    let total: Double
    /// 用户态 CPU 时间占比，包含 nice 状态。
    let user: Double
    /// 系统态 CPU 时间占比。
    let system: Double
}

/// 只读取四个整机计数；菜单栏关闭详情后仍可极低成本更新。
final class CPUSystemReader {
    /// 固定持有一个 host send right，避免每次刷新重复分配 Mach 端口。
    private let host = mach_host_self()
    /// 前一次四种 CPU 状态计数，首次采样仅建立基线。
    private var previous: [UInt32]?

    /// 释放唯一持有的 Mach 端口引用。
    deinit { mach_port_deallocate(mach_task_self_, host) }

    /// 暂停或刷新间隔变化后重新建立统计窗口。
    func reset() { previous = nil }

    /// 读取系统计数并差分；无效或首次样本返回 nil，不能伪装为 0%。
    func sample() -> CPUSystemUsage? {
        let old = previous
        previous = readTicks()
        guard let previous, let old else { return nil }
        return Self.usage(from: old, to: previous)
    }

    /// 读取整机四种状态的原始计数，不修改差分基线，供独立的进程快照复用。
    func readTicks() -> [UInt32]? {
        var info = host_cpu_load_info()
        var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics(host, HOST_CPU_LOAD_INFO, $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        return [info.cpu_ticks.0, info.cpu_ticks.1, info.cpu_ticks.2, info.cpu_ticks.3]
    }

    /// 对相邻整机计数做支持回绕的差分。old 和 current 分别是窗口起点和终点的四种状态计数。
    static func usage(from old: [UInt32], to current: [UInt32]) -> CPUSystemUsage? {
        guard old.count == 4, current.count == 4 else { return nil }
        let delta = zip(current, old).map { Double($0 &- $1) }
        let all = delta.reduce(0, +)
        guard all > 0 else { return nil }
        return CPUSystemUsage(total: (all - delta[2]) / all * 100,
                              user: (delta[0] + delta[3]) / all * 100, system: delta[1] / all * 100)
    }
}
