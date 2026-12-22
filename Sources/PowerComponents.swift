import Foundation
import Darwin
import IOKit

/// 可识别的独立部件类别；声明顺序仅用于同功率时稳定排序，不代表显示顺序。
enum PowerComponent: String, CaseIterable {
    /// 处理器整体能耗模型，不累加重复的逐核或逐簇计数。
    case cpu
    /// 图形处理器整体能耗模型。
    case gpu
    /// DRAM 能耗模型，不包含 DCS 或 AMCC。
    case memory
    /// 芯片报告的 DCS 能耗，单独保留，不冒充 DRAM。
    case dcs
    /// 旧能耗模型的 AMCC 通道；有新版 DCS 时不重复使用。
    case memoryController
    /// 内置屏幕背光的只读 SMC 功率。
    case display
    /// Apple Neural Engine 能耗模型。
    case ane
    /// AVE 视频编码引擎，合并同类编号通道，不与 GPU 聚合计数混用。
    case videoEncode
    /// AVD 视频解码引擎，仅在系统提供对应能耗通道时参与展示。
    case videoDecode
    /// ISP 摄像头图像信号处理器，不把摄像头开启状态换算为功率。
    case camera
    /// MSR 图像缩放引擎，仅表示独立模型报告的能耗。
    case imageScale
    /// 独立 ProRes 编解码引擎，缺失时不从其他媒体通道猜测。
    case proRes
    /// JPG 静态图像编解码引擎，不与视频编解码合并累计。
    case jpeg
    /// SSD 的 NAND 供电轨，不代表整个 SSD 或其控制器。
    case ssd
    /// SMC 提供的 Wi-Fi 模块功率。
    case wifi
    /// 各风扇电压乘电流之和，不使用转速估算。
    case fans
    /// CLPC 封装总量，只用于对账，不作为独立部件累加或排序。
    case package
    /// 封装扣除已细分芯片部件后的差额。
    case chipRemainder
    /// 已读到但未单列的部件之和，不包含任何未归因差额。
    case folded
    /// 整机扣除已计入功率后的差额，不对应独立传感器。
    case other

    /// 常驻核心类别即使未知也作为展示候选；可选媒体通道必须实际存在才加入。
    static let coreComponents: [PowerComponent] = [.cpu, .gpu, .memory, .display, .ane]

    /// 功率是否属于芯片封装内部，供封装对账剔除重复计量。
    var isChipPart: Bool {
        switch self {
        case .cpu, .gpu, .memory, .dcs, .memoryController, .ane, .videoEncode, .videoDecode, .camera, .imageScale, .proRes, .jpeg:
            return true
        default:
            return false
        }
    }

    /// 原生图形和辅助功能共用短名称，避免把硬件键名放入用户界面。
    var title: String {
        switch self {
        case .cpu: return "CPU"
        case .gpu: return "GPU"
        case .memory: return "内存"
        case .dcs: return "DCS"
        case .memoryController: return "AMCC"
        case .display: return "屏幕"
        case .ane: return "ANE"
        case .videoEncode: return "视频编码"
        case .videoDecode: return "视频解码"
        case .camera: return "摄像头 ISP"
        case .imageScale: return "图像缩放"
        case .proRes: return "ProRes"
        case .jpeg: return "JPEG"
        case .ssd: return "SSD NAND"
        case .wifi: return "Wi-Fi"
        case .fans: return "风扇"
        case .package: return "芯片封装"
        case .chipRemainder: return "芯片内未细分"
        case .folded: return "已读未展开"
        case .other: return "整机未归因"
        }
    }
}

/// 同窗的整机与部件对账结果，只拆解已知包含关系，不把差额归给具体部件。
struct PowerComponentBalance {
    /// 同窗 SMC PSTR 整机平均瓦数，不包含充入电池的功率。
    let system: Double?
    /// 同窗采样的电源遥测整机平均瓦数，用来交叉校验 PSTR。
    let telemetry: Double?
    /// 芯片封装的平均瓦数，包含芯片子项，不是另一个可加的部件。
    let package: Double?
    /// 封装内未报独立功率的差额，数据不全或矛盾时保持未知。
    let chipRemainder: Double?
    /// 扣除封装和独立板级部件后的整机差额；无封装读数时扣除已知部件。
    let systemRemainder: Double?
    /// 两组整机读数或父子功率不相容时为真，保留原读数但不硬凑差额。
    let conflict: Bool

    /// 使用同一采样窗的 `watts`（互不重复的部件）、`package`（封装）、`system`（PSTR）
    /// 和 `telemetry`（电源遥测）对账；没有对齐的整机读数时不生成整机差额。
    init(watts: [PowerComponent: Double], package: Double?, system: Double?, telemetry: Double?) {
        self.system = system; self.telemetry = telemetry; self.package = package
        let chip = watts.filter { $0.key.isChipPart }.values.reduce(0, +)
        let board = watts.filter { !$0.key.isChipPart }.values.reduce(0, +)
        let hasCPU = (watts[.cpu] ?? 0) > 0
        let reconciliationTolerance = 0.01
        let chipConflict = package.map { chip > $0 + reconciliationTolerance } ?? false
        chipRemainder = hasCPU && !chipConflict ? package.map { max(0, $0 - chip) } : nil
        let accounted = (package ?? chip) + board
        let sourcesConflict = system.flatMap { pstr in
            telemetry.map { abs(pstr - $0) > max(0.75, max(pstr, $0) * 0.2) }
        } ?? false
        let systemConflict = system.map { accounted > $0 + reconciliationTolerance } ?? false
        conflict = chipConflict || sourcesConflict || systemConflict
        systemRemainder = hasCPU && !conflict ? system.map { max(0, $0 - accounted) } : nil
    }
}

/// 一轮部件读取的结果，仅在内存保存；缺失键不插入字典，真实零值仍保留。
struct PowerComponentSnapshot {
    /// 各独立部件功率，单位瓦；采满前只提供当前可读的板级功率。
    let watts: [PowerComponent: Double]
    /// 正在等待足够长的差分窗口，界面不会提前计算差额。
    let measuring: Bool
    /// 实际订阅成功或直接读到的部件集合，用于区分可选硬件缺失与本轮读数未知。
    let availableComponents: Set<PowerComponent>
    /// 同窗对账数据；没有足够的能耗样本时为 nil。
    let balance: PowerComponentBalance?
}

/// 可见弹窗专用的能耗读取器；只订阅所需 IOReport 通道，不启动子进程或申请管理员权限。
final class PowerComponentReader {
    /// IOReport 按组枚举通道的 C ABI，只在本次弹窗首次采样时调用。
    private typealias ChannelsFunction = @convention(c) (CFString?, CFString?, UInt64, UInt64, UInt64) -> Unmanaged<CFMutableDictionary>?
    /// IOReport 订阅指定通道，并返回系统实际接受的通道集合。
    private typealias SubscribeFunction = @convention(c) (UnsafeMutableRawPointer?, CFMutableDictionary,
        UnsafeMutablePointer<Unmanaged<CFMutableDictionary>?>, UInt64, CFTypeRef?) -> Unmanaged<CFTypeRef>?
    /// 读取订阅通道的累计能耗，返回值按 Create 规则由调用者释放。
    private typealias SamplesFunction = @convention(c) (CFTypeRef, CFMutableDictionary, CFTypeRef?) -> Unmanaged<CFDictionary>?
    /// 计算两次有效累计计数的差分，不依赖预设采样周期。
    private typealias DeltaFunction = @convention(c) (CFDictionary, CFDictionary, CFTypeRef?) -> Unmanaged<CFDictionary>?
    /// 通道名称和单位字符串为借用引用，不能按 Create 规则释放。
    private typealias StringFunction = @convention(c) (CFDictionary) -> Unmanaged<CFString>?
    /// Energy Model 的第零个整数元素是该通道的能耗计数。
    private typealias ValueFunction = @convention(c) (CFDictionary, Int32) -> Int64
    /// 通道与驱动身份的借用读取，低三十二位报告键用于消除同一计数器的索引别名。
    private typealias IdentifierFunction = @convention(c) (CFDictionary) -> UInt64

    /// 动态符号集合；系统没有这些私有接口时整组降级，不调用空函数地址。
    private struct API {
        /// 按 Energy Model 组发现通道。
        let channels: ChannelsFunction
        /// 订阅过滤后的通道集合。
        let subscribe: SubscribeFunction
        /// 读取当前累计能耗。
        let samples: SamplesFunction
        /// 产生两个样本之间的能耗差分。
        let delta: DeltaFunction
        /// 读取通道名称。
        let name: StringFunction
        /// 读取能耗单位。
        let unit: StringFunction
        /// 区分旧 Energy Model 与 macOS 27 的 CLPC 聚合计数，避免同一部件重复相加。
        let group: StringFunction
        /// 获取通道的完整报告身份。
        let identifier: IdentifierFunction
        /// 获取通道所属的当前驱动注册身份。
        let driver: IdentifierFunction
        /// 读取整数能耗差分。
        let value: ValueFunction
    }

    /// 首次真实采集才加载系统库；只保留函数地址，没有计时器、线程或后台采样工作。
    private static let api: API? = {
        guard let library = dlopen("/usr/lib/libIOReport.dylib", RTLD_NOW | RTLD_LOCAL) else { return nil }
        guard let channels = symbol("IOReportCopyChannelsInGroup", in: library, as: ChannelsFunction.self),
              let subscribe = symbol("IOReportCreateSubscription", in: library, as: SubscribeFunction.self),
              let samples = symbol("IOReportCreateSamples", in: library, as: SamplesFunction.self),
              let delta = symbol("IOReportCreateSamplesDelta", in: library, as: DeltaFunction.self),
              let name = symbol("IOReportChannelGetChannelName", in: library, as: StringFunction.self),
              let unit = symbol("IOReportChannelGetUnitLabel", in: library, as: StringFunction.self),
              let group = symbol("IOReportChannelGetGroup", in: library, as: StringFunction.self),
              let identifier = symbol("IOReportChannelGetChannelID", in: library, as: IdentifierFunction.self),
              let driver = symbol("IOReportChannelGetDriverID", in: library, as: IdentifierFunction.self),
              let value = symbol("IOReportSimpleGetIntegerValue", in: library, as: ValueFunction.self) else {
            dlclose(library)
            return nil
        }
        return API(channels: channels, subscribe: subscribe, samples: samples, delta: delta,
                   name: name, unit: unit, group: group, identifier: identifier, driver: driver, value: value)
    }()

    /// macOS 27 聚合报告键来自 macmon 的 `src/clpc.rs`，固定版本 ee660bb486d97f2b7a7a304a827223ebbc4a0227。
    /// 只在系统主版本及驱动 Bundle ID 同时匹配时启用，不推测未来系统或未知芯片的索引。
    private static let clpcKeys: [String: (cpu: UInt32, gpu: UInt32, ane: UInt32, dram: UInt32, dcs: UInt32, package: UInt32)] = [
        "com.apple.driver.AppleT6000CLPCv3": (0x47479059, 0x4519bf1e, 0x9aaa17f8, 0xd6ca0cfb, 0x05cac729, 0x3c7af4b5),
        "com.apple.driver.AppleT6002CLPC": (0xb501816b, 0x9e2c3e8b, 0x14d5a574, 0x76704b08, 0x2d7b7fb2, 0xe16c1380),
        "com.apple.driver.AppleT6020CLPC": (0xe301cd75, 0x8f34cc7a, 0x7415fb0f, 0x26244bb6, 0x5f31a20f, 0x9877104c),
        "com.apple.driver.AppleT6022CLPC": (0x76f5fd21, 0x90624499, 0x3c097307, 0xe8f2ddf9, 0xfa865a91, 0xef56ddf3),
        "com.apple.driver.AppleT6030CLPC": (0xbe03a01a, 0x472d6c9c, 0xb8990c38, 0x23809c0f, 0xb5944c6a, 0xd9ac8450),
        "com.apple.driver.AppleT6031CLPC": (0xd81e0084, 0x1085f98b, 0x313a3be1, 0x65ff699d, 0x10cb1f6a, 0xfc3fce99),
        "com.apple.driver.AppleT6032CLPC": (0xf4a21308, 0x85e80513, 0x63dc8e25, 0x63dcaae5, 0x8cc13c13, 0xfaa8ecc3),
        "com.apple.driver.AppleT6041CLPC": (0x263cf1f0, 0x22e4cf59, 0x7849fb5c, 0xfe932624, 0x8fc8575c, 0xf70848a3),
        "com.apple.driver.AppleT6050CLPC": (0xd3ab60bb, 0x27cd4ce5, 0x8c0f1c59, 0xf3c81737, 0x3d89affa, 0x958cfda5),
        "com.apple.driver.AppleT6050dCLPC": (0x18b3010e, 0xedeca11a, 0x188bd883, 0xa33196f9, 0x0b3c717e, 0x9ee79a95),
        "com.apple.driver.AppleT8103CLPCv3": (0x2cdd31f2, 0x21becf42, 0x0667fb81, 0xc0c20839, 0x31d3e1e7, 0xd6858d06),
        "com.apple.driver.AppleT8112CLPC": (0xb5435137, 0x638d9d52, 0xea089c36, 0x8b6e0faa, 0x9a6e145a, 0x824bcad4),
        "com.apple.driver.AppleT8122CLPC": (0x54b51c99, 0xce2dd9dc, 0x960afe2f, 0x0b9641d3, 0x0d802b66, 0x9709cb31),
        "com.apple.driver.AppleT8132CLPC": (0x4a854d94, 0x3b3e3b79, 0x1ff4a9ec, 0x9a44d225, 0xe34048d2, 0x6ab990d0),
        "com.apple.driver.AppleT8140CLPC": (0x9bf54436, 0xef70589c, 0x569d941b, 0x035f5005, 0x53442391, 0x7f14616c),
        "com.apple.driver.AppleT8142CLPC": (0x43708744, 0x6a010933, 0xbc5efdf0, 0xe13633aa, 0x2b8d7fec, 0xa65ab9a8),
        "com.apple.driver.AppleT8152CLPC": (0x485d4bfc, 0x11784654, 0x9380c6bb, 0xe17c13bf, 0x4e80dc41, 0xf6ed063b)
    ]

    /// 同一驱动内的报告键唯一标识计数器，替代不同表索引下的重复通道身份。
    private struct ChannelKey: Hashable {
        /// 当前 IORegistry 服务的注册身份，不使用跨重启缓存值。
        let driver: UInt64
        /// 报告 ID 的低三十二位，表索引不同仍视为同一计数器。
        let report: UInt32
    }

    /// 本次可见生命周期的订阅，读取器释放时由 ARC 同步释放 CF 引用。
    private var subscription: CFTypeRef?
    /// 系统接受的少量通道，与订阅一起释放。
    private var channels: CFMutableDictionary?
    /// 一帧同一时刻读取的累计能耗、板级与整机功率。
    private struct Frame {
        /// 累计 IOReport 样本，用于与同窗另一端差分。
        let energy: CFDictionary
        /// 采样时的单调时刻，不受系统时钟调整影响。
        let uptime: TimeInterval
        /// 背光和独立板级读数，缺失不补零。
        let board: [PowerComponent: Double]
        /// 只读 SMC 整机功率。
        let pstr: Double?
        /// 采样时足够新的电源遥测功率及驱动更新时间，用于剔除窗口内反复读到的旧值。
        let telemetry: (watts: Double, updatedAt: Date)?
    }
    /// 保留最接近五秒采样窗的一小段样本；插拔电源或采样中断时丢弃旧窗口。
    private var frames: [Frame] = []
    /// 每次打开最多尝试一次订阅，不支持的机型不反复探测。
    private var attemptedSubscription = false
    /// 用于切断插拔电源前后的差分窗口，不将两种供电状态混合展示。
    private var previousExternal: Bool?
    /// 用于切断开始和停止充电前后的采样窗口。
    private var previousCharging: Bool?
    /// 预计应提供 CLPC 封装计数的驱动，缺任意一路时不使用部分封装总量。
    private var clpcDrivers = Set<UInt64>()
    /// 本次订阅实际支持的类别，关闭读取器时连同订阅释放。
    private var availableComponents = Set<PowerComponent>()

    /// 解析动态 C 函数，仅在符号存在时转换已知 ABI，缺失时不产生非法调用。
    private static func symbol<T>(_ name: String, in library: UnsafeMutableRawPointer, as type: T.Type) -> T? {
        guard let address = dlsym(library, name) else { return nil }
        return unsafeBitCast(address, to: type)
    }

    /// 将 `name` 中的已知能耗通道映射到部件；`clpc` 为真时才接受封装总量。
    /// 去掉多晶粒前缀后仍只接受聚合或已知编号通道，不读逐核、预算或驻留时间。
    private static func component(for rawName: String, clpc: Bool = false) -> PowerComponent? {
        var name = rawName[...]
        if name.hasPrefix("DIE_") {
            let suffix = name.dropFirst(4)
            if let separator = suffix.firstIndex(of: "_"), !suffix[..<separator].isEmpty,
               suffix[..<separator].allSatisfy(\.isNumber) {
                name = suffix.suffix(from: suffix.index(after: separator))
            }
        }
        if clpc && name == "Package Energy" { return .package }
        if name == "CPU Energy" || name.hasSuffix(" CPU Energy") { return .cpu }
        if name == "GPU Energy" || name.hasSuffix(" GPU Energy") { return .gpu }
        let prefixes: [(String, PowerComponent)] = [
            ("DRAM", .memory), ("DCS", .dcs), ("AMCC", .memoryController), ("ANE", .ane),
            ("AVE", .videoEncode), ("AVD", .videoDecode), ("ISP", .camera),
            ("MSR", .imageScale), ("PRORES", .proRes), ("JPG", .jpeg)
        ]
        for (prefix, component) in prefixes {
            guard name.hasPrefix(prefix),
                  name.dropFirst(prefix.count).allSatisfy({ $0.isNumber || $0 == "_" }) else { continue }
            return component
        }
        return nil
    }

    /// 为已知 macOS 27 驱动构造聚合能耗描述；封装是父级，DRAM、DCS 与其他分项单独读取。
    /// nJ 单位和 simple/power/one-element 格式与已核实 ABI 一致；未知驱动不猜测键值。
    private static func clpcChannels() -> [NSDictionary] {
        guard ProcessInfo.processInfo.operatingSystemVersion.majorVersion == 27 else { return [] }
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("AppleCLPC"), &iterator) == KERN_SUCCESS else { return [] }
        defer { IOObjectRelease(iterator) }
        var result: [NSDictionary] = []
        while true {
            let service = IOIteratorNext(iterator)
            guard service != 0 else { break }
            defer { IOObjectRelease(service) }
            var driver: UInt64 = 0
            guard IORegistryEntryGetRegistryEntryID(service, &driver) == KERN_SUCCESS,
                  let bundle = IORegistryEntryCreateCFProperty(service, "CFBundleIdentifier" as CFString, kCFAllocatorDefault, 0)?
                    .takeRetainedValue() as? String,
                  let keys = clpcKeys[bundle] else { continue }
            let reports: [(UInt32, UInt32, String)] = [
                (16, keys.cpu, "CPU Energy"), (25, keys.gpu, "GPU Energy"), (24, keys.ane, "ANE"),
                (26, keys.dram, "DRAM"), (27, keys.dcs, "DCS"), (9, keys.package, "Package Energy")
            ]
            for (index, key, name) in reports {
                let identifier = UInt64(index) << 32 | UInt64(key)
                result.append(NSMutableDictionary(dictionary: [
                    "DriverID": NSNumber(value: driver), "DriverName": "AppleCLPC",
                    "IOReportGroupName": "CLPC", "IOReportSubGroupName": "Energy Counters",
                    "IOReportChannelInfo": ["IOReportChannelUnit": NSNumber(value: UInt64(3) << 56 | UInt64(118) << 32)],
                    "LegendChannel": [NSNumber(value: identifier),
                        NSNumber(value: UInt64(1) | UInt64(2) << 16 | UInt64(1) << 32), name]
                ]))
            }
        }
        return result
    }

    /// 过滤通道后建立一次订阅；失败保留不可用状态，直到下次打开弹窗重新创建读取器。
    private func prepare(_ api: API) {
        guard !attemptedSubscription else { return }
        attemptedSubscription = true
        let dictionary = api.channels("Energy Model" as CFString, nil, 0, 0, 0)?.takeRetainedValue()
        let entries = dictionary.flatMap { ($0 as NSDictionary)["IOReportChannels"] as? [NSDictionary] } ?? []
        let clpc = Self.clpcChannels()
        clpcDrivers = Set(clpc.map { api.driver($0 as CFDictionary) })
        var selected = clpc + entries.filter { entry in
            guard let name = api.name(entry as CFDictionary)?.takeUnretainedValue() as String? else { return false }
            return Self.component(for: name) != nil
        }
        var seen = Set<ChannelKey>()
        selected = selected.filter {
            seen.insert(ChannelKey(driver: api.driver($0 as CFDictionary),
                                   report: UInt32(truncatingIfNeeded: api.identifier($0 as CFDictionary)))).inserted
        }
        guard !selected.isEmpty else { return }
        let filtered = dictionary.map { NSMutableDictionary(dictionary: $0 as NSDictionary) } ?? NSMutableDictionary()
        filtered["IOReportChannels"] = selected
        var accepted: Unmanaged<CFMutableDictionary>?
        let createdSubscription = api.subscribe(nil, filtered as CFMutableDictionary, &accepted, 0, nil)?.takeRetainedValue()
        let acceptedChannels = accepted?.takeRetainedValue()
        guard let subscription = createdSubscription, let channels = acceptedChannels else { return }
        self.subscription = subscription; self.channels = channels
        let acceptedEntries = (channels as NSDictionary)["IOReportChannels"] as? [NSDictionary] ?? []
        availableComponents = Set(acceptedEntries.compactMap {
            guard let name = api.name($0 as CFDictionary)?.takeUnretainedValue() as String? else { return nil }
            let isCLPC = api.group($0 as CFDictionary)?.takeUnretainedValue() as String? == "CLPC"
            return Self.component(for: name, clpc: isCLPC).flatMap { $0 == .package ? nil : $0 }
        })
    }

    /// 发布 `watts` 中的有效读数和订阅覆盖范围，`measuring` 表示等待窗口，`balance` 为同窗对账结果。
    private func snapshot(watts: [PowerComponent: Double], measuring: Bool,
                          balance: PowerComponentBalance? = nil) -> PowerComponentSnapshot {
        PowerComponentSnapshot(watts: watts, measuring: measuring,
                               availableComponents: availableComponents.union(watts.keys), balance: balance)
    }

    /// 新款和较早机型使用不同背光键；不把缺失或异常值当作零。
    static func displayPower(read: (String) -> Double?) -> Double? {
        for key in ["PBwo", "PDBR"] {
            if let value = read(key), value.isFinite, value >= 0, value < 200 { return value }
        }
        return nil
    }

    /// 通过 `read` 查询只读 SMC 数值；`fanIndices` 为已知风扇编号，无法读全时不展示部分风扇总量。
    /// SSD 只计独立 NAND 轨，优先分轨而不重复叠加总轨；缺失值不根据活动量推算。
    static func boardPower(read: (String) -> Double?, fanIndices: [Int]) -> [PowerComponent: Double] {
        func valid(_ key: String, below limit: Double) -> Double? {
            guard let value = read(key), value.isFinite, value >= 0, value < limit else { return nil }
            return value
        }
        var watts: [PowerComponent: Double] = [:]
        watts[.display] = displayPower(read: read)
        watts[.wifi] = valid("wiPm", below: 30)
        let nand = ["PHCR", "PH0R", "PHDR", "PH1R"].compactMap { valid($0, below: 30) }
        watts[.ssd] = nand.isEmpty ? valid("PSDR", below: 30) : nand.reduce(0, +)
        let fans = fanIndices.compactMap { index -> Double? in
            guard (0...9).contains(index),
                  let volts = valid("F\(index)PV", below: 20), volts > 0,
                  let amps = valid("F\(index)PC", below: 2), volts * amps < 10 else { return nil }
            return volts * amps
        }
        if !fans.isEmpty && fans.count == fanIndices.count { watts[.fans] = fans.reduce(0, +) }
        return watts
    }

    /// 对 `window` 中由 `read` 取得的同一传感器读数按相邻时刻积分；任一帧缺失就不伪造连续读数。
    private static func mean(in window: ArraySlice<Frame>, read: (Frame) -> Double?) -> Double? {
        guard let first = window.first, let last = window.last, let initial = read(first),
              last.uptime > first.uptime else { return nil }
        var previous = (first.uptime, initial)
        var energy = 0.0
        for frame in window.dropFirst() {
            guard let value = read(frame) else { return nil }
            energy += (frame.uptime - previous.0) * (value + previous.1) / 2
            previous = (frame.uptime, value)
        }
        return energy / (last.uptime - first.uptime)
    }

    /// 检查 `power` 的整机遥测在 `sampledAt` 是否足够新；超过三秒、时间戳缺失或由电池推算的值不参与对账。
    static func freshTelemetry(_ power: PowerSnapshot?, sampledAt: Date) -> (watts: Double, updatedAt: Date)? {
        guard let power, !power.estimated, let value = power.systemWatts, let updated = power.updatedAt,
              (-1...3).contains(sampledAt.timeIntervalSince(updated)) else { return nil }
        return (value, updated)
    }

    /// 复用 `smc` 连接读板级功率和 PSTR，用 `power` 的供电状态及遥测校验窗口。
    /// `fanIndices` 来自同轮风扇快照；IOReport 与板级及整机读数共享约五秒窗口。
    func sample(smc: SMCReadConnection?, power: PowerSnapshot?, fanIndices: [Int]) -> PowerComponentSnapshot {
        let board = Self.boardPower(read: { smc?.readNumber($0) }, fanIndices: fanIndices)
        if previousExternal != power?.external || previousCharging != power?.charging { frames.removeAll() }
        previousExternal = power?.external
        previousCharging = power?.charging
        guard let api = Self.api else { return snapshot(watts: board, measuring: false) }
        prepare(api)
        guard let subscription, let channels else { return snapshot(watts: board, measuring: false) }
        let pstr = smc?.readNumber("PSTR").flatMap { $0.isFinite && $0 > 0 && $0 < 500 ? $0 : nil }
        guard let energy = api.samples(subscription, channels, nil)?.takeRetainedValue() else {
            frames.removeAll()
            return snapshot(watts: board, measuring: false)
        }
        let uptime = ProcessInfo.processInfo.systemUptime
        if let last = frames.last, uptime - last.uptime > 7 { frames.removeAll() }
        frames.append(Frame(energy: energy, uptime: uptime, board: board, pstr: pstr,
                            telemetry: Self.freshTelemetry(power, sampledAt: Date())))
        while frames.count > 2 && frames[1].uptime <= uptime - 5 { frames.removeFirst() }
        guard let start = frames.indices.dropLast().min(by: {
            abs(frames[$0].uptime - uptime + 5) < abs(frames[$1].uptime - uptime + 5)
        }) else { return snapshot(watts: board, measuring: true) }
        let window = frames[start...]
        let old = frames[start]
        let seconds = uptime - old.uptime
        guard seconds >= 3.5 else { return snapshot(watts: board, measuring: true) }
        guard let delta = api.delta(old.energy, energy, nil)?.takeRetainedValue(),
              let entries = (delta as NSDictionary)["IOReportChannels"] as? [NSDictionary] else {
            frames.removeAll()
            return snapshot(watts: board, measuring: true)
        }
        var watts = modeledPower(entries, api: api, seconds: seconds)
        let package = watts.removeValue(forKey: .package)
        for component in board.keys {
            watts[component] = Self.mean(in: window) { $0.board[component] }
        }
        let telemetry: Double?
        if let firstUpdate = old.telemetry?.updatedAt, let lastUpdate = window.last?.telemetry?.updatedAt,
           lastUpdate > firstUpdate {
            telemetry = Self.mean(in: window) { $0.telemetry?.watts }
        } else {
            telemetry = nil
        }
        let balance = PowerComponentBalance(watts: watts, package: package,
                                            system: Self.mean(in: window) { $0.pstr }, telemetry: telemetry)
        return snapshot(watts: watts, measuring: false, balance: balance)
    }

    /// 将 `entries` 的能耗差分用 `api` 解码并除以 `seconds`；聚合有效分项并在新旧模型间择一。
    /// 封装必须覆盖所有预期 CLPC 驱动且各自的 CPU 计数活跃，才允许用来计算芯片差额。
    private func modeledPower(_ entries: [NSDictionary], api: API, seconds: TimeInterval) -> [PowerComponent: Double] {
        var modeled: [PowerComponent: Double] = [:], clpc: [PowerComponent: Double] = [:]
        var invalidModel = Set<PowerComponent>(), invalidCLPC = Set<PowerComponent>()
        var liveCLPCCPU = Set<UInt64>(), livePackages = Set<UInt64>()
        for entry in entries {
            let channel = entry as CFDictionary
            let isCLPC = api.group(channel)?.takeUnretainedValue() as String? == "CLPC"
            guard let name = api.name(channel)?.takeUnretainedValue() as String?,
                  let component = Self.component(for: name, clpc: isCLPC) else { continue }
            guard let unit = api.unit(channel)?.takeUnretainedValue() as String? else {
                if isCLPC { invalidCLPC.insert(component) } else { invalidModel.insert(component) }
                continue
            }
            let value = api.value(channel, 0)
            guard value >= 0 else {
                if isCLPC { invalidCLPC.insert(component) } else { invalidModel.insert(component) }
                continue
            }
            let divisor: Double
            switch unit.trimmingCharacters(in: .whitespacesAndNewlines) {
            case "J": divisor = 1
            case "mJ": divisor = 1_000
            case "uJ", "µJ", "μJ": divisor = 1_000_000
            case "nJ": divisor = 1_000_000_000
            default:
                if isCLPC { invalidCLPC.insert(component) } else { invalidModel.insert(component) }
                continue
            }
            let power = Double(value) / divisor / seconds
            guard power.isFinite, power >= 0, power < 500 else {
                if isCLPC { invalidCLPC.insert(component) } else { invalidModel.insert(component) }
                continue
            }
            if isCLPC {
                clpc[component, default: 0] += power
                if component == .cpu && power > 0 { liveCLPCCPU.insert(api.driver(channel)) }
                if component == .package && power > 0 { livePackages.insert(api.driver(channel)) }
            } else { modeled[component, default: 0] += power }
        }
        for component in invalidModel { modeled.removeValue(forKey: component) }
        for component in invalidCLPC { clpc.removeValue(forKey: component) }
        for component in [PowerComponent.cpu, .memory, .dcs, .memoryController] where modeled[component] == 0 {
            modeled.removeValue(forKey: component)
        }
        if ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 27 && modeled[.cpu] == nil {
            modeled = modeled.filter { $0.key == .gpu && $0.value > 0 }
        }
        for component in [PowerComponent.cpu, .memory, .dcs] where clpc[component] == 0 {
            clpc.removeValue(forKey: component)
        }
        if clpc[.cpu] == nil || clpcDrivers.isEmpty || liveCLPCCPU != clpcDrivers {
            clpc.removeAll()
        } else if livePackages != clpcDrivers {
            clpc.removeValue(forKey: .package)
        }
        if clpc[.dcs] != nil { modeled.removeValue(forKey: .memoryController) }
        return modeled.merging(clpc) { _, preferred in preferred }.filter { $0.value < 500 }
    }
}
