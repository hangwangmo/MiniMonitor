import Cocoa
import SwiftUI
import ServiceManagement
import Darwin

// MARK: - 측정값

struct Snapshot {
    var cpuUser = 0.0            // 0...1
    var cpuSystem = 0.0          // 0...1
    var cores: [Double] = []     // 코어별 0...1
    var load: [Double] = [0, 0, 0]

    var memTotal: UInt64 = 0
    var memApp: UInt64 = 0
    var memWired: UInt64 = 0
    var memCompressed: UInt64 = 0
    var memCached: UInt64 = 0
    var swapUsed: UInt64 = 0
    var swapTotal: UInt64 = 0

    var netDown = 0.0            // bytes/s
    var netUp = 0.0              // bytes/s
    var netDownTotal: UInt64 = 0 // 앱 시작 후 누적
    var netUpTotal: UInt64 = 0

    var diskTotal: Int64 = 0
    var diskFree: Int64 = 0

    var uptime: TimeInterval = 0

    var cpu: Double { cpuUser + cpuSystem }
    var memUsed: UInt64 { memApp + memWired + memCompressed }
    var memFraction: Double { memTotal > 0 ? Double(memUsed) / Double(memTotal) : 0 }
    var diskUsed: Int64 { diskTotal - diskFree }
    var diskFraction: Double { diskTotal > 0 ? Double(diskUsed) / Double(diskTotal) : 0 }
}

// MARK: - 시스템에서 값 읽기

final class Sampler {
    private var prevTicks: [[UInt32]] = []
    private var prevNet: (rx: UInt64, tx: UInt64) = (0, 0)
    private var baseNet: (rx: UInt64, tx: UInt64) = (0, 0)
    private var prevTime = Date()
    private var diskCounter = 0
    private var disk: (total: Int64, free: Int64) = (0, 0)

    init() {
        prevTicks = Self.readCPUTicks()
        prevNet = Self.readNetworkBytes()
        baseNet = prevNet
        disk = Self.readDisk()
    }

    func sample() -> Snapshot {
        var s = Snapshot()
        let now = Date()
        let elapsed = max(now.timeIntervalSince(prevTime), 0.001)
        prevTime = now

        // CPU: 직전 측정 이후 틱 증가분으로 계산
        let ticks = Self.readCPUTicks()
        if ticks.count == prevTicks.count {
            var user: UInt64 = 0, system: UInt64 = 0, total: UInt64 = 0
            for (cur, prev) in zip(ticks, prevTicks) {
                let d = zip(cur, prev).map { UInt64($0 &- $1) }
                let u = d[Int(CPU_STATE_USER)] + d[Int(CPU_STATE_NICE)]
                let sy = d[Int(CPU_STATE_SYSTEM)]
                let t = d.reduce(0, +)
                user += u; system += sy; total += t
                s.cores.append(t > 0 ? Double(u + sy) / Double(t) : 0)
            }
            if total > 0 {
                s.cpuUser = Double(user) / Double(total)
                s.cpuSystem = Double(system) / Double(total)
            }
        }
        prevTicks = ticks

        var load = [Double](repeating: 0, count: 3)
        if getloadavg(&load, 3) == 3 { s.load = load }

        // 메모리 (활성 상태 보기의 "사용된 메모리" = 앱 + 와이어드 + 압축됨)
        s.memTotal = ProcessInfo.processInfo.physicalMemory
        var vm = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &vm) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count)
            }
        }
        if kr == KERN_SUCCESS {
            var pageSize: vm_size_t = 0
            host_page_size(mach_host_self(), &pageSize)
            let page = UInt64(pageSize)
            let purgeable = UInt64(vm.purgeable_count)
            let internalPages = UInt64(vm.internal_page_count)
            s.memApp = (internalPages > purgeable ? internalPages - purgeable : 0) * page
            s.memWired = UInt64(vm.wire_count) * page
            s.memCompressed = UInt64(vm.compressor_page_count) * page
            s.memCached = (UInt64(vm.external_page_count) + purgeable) * page
        }
        var swap = xsw_usage()
        var swapSize = MemoryLayout<xsw_usage>.size
        if sysctlbyname("vm.swapusage", &swap, &swapSize, nil, 0) == 0 {
            s.swapUsed = swap.xsu_used
            s.swapTotal = swap.xsu_total
        }

        // 네트워크
        let net = Self.readNetworkBytes()
        if net.rx >= prevNet.rx { s.netDown = Double(net.rx - prevNet.rx) / elapsed }
        if net.tx >= prevNet.tx { s.netUp = Double(net.tx - prevNet.tx) / elapsed }
        prevNet = net
        s.netDownTotal = net.rx >= baseNet.rx ? net.rx - baseNet.rx : 0
        s.netUpTotal = net.tx >= baseNet.tx ? net.tx - baseNet.tx : 0

        // 디스크는 천천히 변하므로 10번에 한 번만 다시 읽는다
        diskCounter += 1
        if diskCounter % 10 == 0 { disk = Self.readDisk() }
        s.diskTotal = disk.total
        s.diskFree = disk.free

        s.uptime = ProcessInfo.processInfo.systemUptime
        return s
    }

    private static func readCPUTicks() -> [[UInt32]] {
        var cpuCount: natural_t = 0
        var info: processor_info_array_t?
        var infoCount: mach_msg_type_number_t = 0
        guard host_processor_info(mach_host_self(), PROCESSOR_CPU_LOAD_INFO,
                                  &cpuCount, &info, &infoCount) == KERN_SUCCESS,
              let info else { return [] }
        defer {
            vm_deallocate(mach_task_self_, vm_address_t(UInt(bitPattern: info)),
                          vm_size_t(Int(infoCount) * MemoryLayout<integer_t>.stride))
        }
        let states = Int(CPU_STATE_MAX)
        return (0..<Int(cpuCount)).map { c in
            (0..<states).map { UInt32(bitPattern: info[c * states + $0]) }
        }
    }

    /// 물리 인터페이스(en*)의 누적 송수신 바이트. 64비트 카운터를 쓰려고 NET_RT_IFLIST2를 읽는다.
    private static func readNetworkBytes() -> (rx: UInt64, tx: UInt64) {
        var mib: [Int32] = [CTL_NET, PF_ROUTE, 0, 0, NET_RT_IFLIST2, 0]
        var len = 0
        guard sysctl(&mib, 6, nil, &len, nil, 0) == 0, len > 0 else { return (0, 0) }
        var buf = [UInt8](repeating: 0, count: len)
        guard sysctl(&mib, 6, &buf, &len, nil, 0) == 0 else { return (0, 0) }

        var rx: UInt64 = 0, tx: UInt64 = 0
        buf.withUnsafeBytes { raw in
            var offset = 0
            while offset + MemoryLayout<if_msghdr>.size <= len {
                let hdr = raw.loadUnaligned(fromByteOffset: offset, as: if_msghdr.self)
                let msgLen = Int(hdr.ifm_msglen)
                if msgLen == 0 { break }
                if Int32(hdr.ifm_type) == RTM_IFINFO2,
                   offset + MemoryLayout<if_msghdr2>.size <= len {
                    let hdr2 = raw.loadUnaligned(fromByteOffset: offset, as: if_msghdr2.self)
                    var name = [CChar](repeating: 0, count: Int(IF_NAMESIZE))
                    if if_indextoname(UInt32(hdr2.ifm_index), &name) != nil,
                       String(cString: name).hasPrefix("en") {
                        rx += hdr2.ifm_data.ifi_ibytes
                        tx += hdr2.ifm_data.ifi_obytes
                    }
                }
                offset += msgLen
            }
        }
        return (rx, tx)
    }

    private static func readDisk() -> (total: Int64, free: Int64) {
        let url = URL(fileURLWithPath: "/")
        let values = try? url.resourceValues(forKeys: [.volumeTotalCapacityKey,
                                                       .volumeAvailableCapacityForImportantUsageKey])
        return (Int64(values?.volumeTotalCapacity ?? 0),
                values?.volumeAvailableCapacityForImportantUsage ?? 0)
    }
}

// MARK: - 화면에 쓰는 모델

final class Monitor: ObservableObject {
    static let historyLength = 60

    @Published var snapshot = Snapshot()
    @Published var cpuHistory: [Double] = []
    @Published var memHistory: [Double] = []
    @Published var downHistory: [Double] = []
    @Published var upHistory: [Double] = []

    var onUpdate: (() -> Void)?
    private let sampler = Sampler()

    func tick() {
        let s = sampler.sample()
        snapshot = s
        push(&cpuHistory, s.cpu)
        push(&memHistory, s.memFraction)
        push(&downHistory, s.netDown)
        push(&upHistory, s.netUp)
        onUpdate?()
    }

    private func push(_ history: inout [Double], _ value: Double) {
        history.append(value)
        if history.count > Self.historyLength { history.removeFirst(history.count - Self.historyLength) }
    }
}

// MARK: - 표시 형식

enum Fmt {
    static func percent(_ v: Double) -> String { "\(Int((v * 100).rounded()))%" }

    static func memory(_ bytes: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .memory)
    }

    static func disk(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    static func rate(_ bytesPerSec: Double) -> String {
        let kb = bytesPerSec / 1024
        if kb < 1000 { return String(format: "%.0f KB/s", kb) }
        let mb = kb / 1024
        if mb < 1000 { return String(format: "%.1f MB/s", mb) }
        return String(format: "%.2f GB/s", mb / 1024)
    }

    static func compactRate(_ bytesPerSec: Double) -> String {
        let kb = bytesPerSec / 1024
        if kb < 1000 { return String(format: "%.0fK", kb) }
        let mb = kb / 1024
        if mb < 10 { return String(format: "%.1fM", mb) }
        if mb < 1000 { return String(format: "%.0fM", mb) }
        return String(format: "%.1fG", mb / 1024)
    }

    static func uptime(_ t: TimeInterval) -> String {
        let total = Int(t)
        let d = total / 86400, h = (total % 86400) / 3600, m = (total % 3600) / 60
        if d > 0 { return "\(d)일 \(h)시간 \(m)분" }
        if h > 0 { return "\(h)시간 \(m)분" }
        return "\(m)분"
    }
}

// MARK: - 상세 화면 (팝오버)

struct Sparkline: View {
    var series: [(values: [Double], color: Color)]
    var top: Double

    var body: some View {
        GeometryReader { geo in
            ZStack {
                ForEach(0..<series.count, id: \.self) { i in
                    line(series[i].values, in: geo.size, closed: true)
                        .fill(series[i].color.opacity(0.15))
                    line(series[i].values, in: geo.size, closed: false)
                        .stroke(series[i].color, style: StrokeStyle(lineWidth: 1.5, lineJoin: .round))
                }
            }
        }
        .background(RoundedRectangle(cornerRadius: 4).fill(Color.primary.opacity(0.06)))
        .clipShape(RoundedRectangle(cornerRadius: 4))
    }

    private func line(_ values: [Double], in size: CGSize, closed: Bool) -> Path {
        var p = Path()
        guard values.count > 1, top > 0 else { return p }
        let step = size.width / CGFloat(Monitor.historyLength - 1)
        let x0 = size.width - step * CGFloat(values.count - 1)
        for (i, v) in values.enumerated() {
            let pt = CGPoint(x: x0 + step * CGFloat(i),
                             y: size.height * (1 - CGFloat(min(max(v / top, 0), 1))))
            if i == 0 { p.move(to: pt) } else { p.addLine(to: pt) }
        }
        if closed {
            p.addLine(to: CGPoint(x: size.width, y: size.height))
            p.addLine(to: CGPoint(x: x0, y: size.height))
            p.closeSubpath()
        }
        return p
    }
}

struct SegmentBar: View {
    var segments: [(fraction: Double, color: Color)]

    var body: some View {
        GeometryReader { geo in
            HStack(spacing: 0) {
                ForEach(0..<segments.count, id: \.self) { i in
                    Rectangle()
                        .fill(segments[i].color)
                        .frame(width: geo.size.width * CGFloat(min(max(segments[i].fraction, 0), 1)))
                }
                Spacer(minLength: 0)
            }
        }
        .frame(height: 8)
        .background(Color.primary.opacity(0.08))
        .clipShape(Capsule())
    }
}

struct CoreBars: View {
    var cores: [Double]

    var body: some View {
        GeometryReader { geo in
            HStack(alignment: .bottom, spacing: 2) {
                ForEach(0..<cores.count, id: \.self) { i in
                    ZStack(alignment: .bottom) {
                        RoundedRectangle(cornerRadius: 2).fill(Color.primary.opacity(0.08))
                        RoundedRectangle(cornerRadius: 2).fill(Color.blue)
                            .frame(height: max(1, geo.size.height * CGFloat(min(cores[i], 1))))
                    }
                }
            }
        }
    }
}

struct Card<Content: View>: View {
    let title: String
    let value: String
    @ViewBuilder var content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(title).font(.system(size: 12, weight: .semibold)).foregroundStyle(.secondary)
                Spacer()
                Text(value).font(.system(size: 15, weight: .semibold)).monospacedDigit()
            }
            content()
        }
    }
}

struct Row: View {
    let label: String
    let value: String
    var color: Color? = nil

    var body: some View {
        HStack(spacing: 5) {
            if let color { Circle().fill(color).frame(width: 7, height: 7) }
            Text(label).foregroundStyle(.secondary)
            Spacer()
            Text(value).monospacedDigit()
        }
        .font(.system(size: 11))
    }
}

struct DetailView: View {
    @ObservedObject var monitor: Monitor

    var body: some View {
        let s = monitor.snapshot
        let total = Double(max(s.memTotal, 1))
        let netTop = max((monitor.downHistory + monitor.upHistory).max() ?? 0, 10 * 1024)

        VStack(alignment: .leading, spacing: 14) {
            Card(title: "CPU", value: Fmt.percent(s.cpu)) {
                Sparkline(series: [(monitor.cpuHistory, .blue)], top: 1).frame(height: 36)
                CoreBars(cores: s.cores).frame(height: 20)
                Row(label: "사용자 / 시스템",
                    value: "\(Fmt.percent(s.cpuUser)) / \(Fmt.percent(s.cpuSystem))")
                Row(label: "부하 평균 (1·5·15분)",
                    value: s.load.map { String(format: "%.2f", $0) }.joined(separator: "  "))
            }
            Divider()
            Card(title: "메모리",
                 value: "\(Fmt.memory(s.memUsed)) / \(Fmt.memory(s.memTotal))") {
                SegmentBar(segments: [(Double(s.memApp) / total, .green),
                                      (Double(s.memWired) / total, .orange),
                                      (Double(s.memCompressed) / total, .purple)])
                Row(label: "앱", value: Fmt.memory(s.memApp), color: .green)
                Row(label: "와이어드", value: Fmt.memory(s.memWired), color: .orange)
                Row(label: "압축됨", value: Fmt.memory(s.memCompressed), color: .purple)
                Row(label: "캐시된 파일", value: Fmt.memory(s.memCached))
                Row(label: "스왑 사용", value: Fmt.memory(s.swapUsed))
            }
            Divider()
            Card(title: "네트워크", value: "") {
                Sparkline(series: [(monitor.downHistory, .blue), (monitor.upHistory, .orange)],
                          top: netTop).frame(height: 36)
                Row(label: "↓ 다운로드", value: Fmt.rate(s.netDown), color: .blue)
                Row(label: "↑ 업로드", value: Fmt.rate(s.netUp), color: .orange)
                Row(label: "앱 시작 후 누적 (↓ / ↑)",
                    value: "\(Fmt.disk(Int64(s.netDownTotal))) / \(Fmt.disk(Int64(s.netUpTotal)))")
            }
            Divider()
            Card(title: "디스크",
                 value: "\(Fmt.disk(s.diskUsed)) / \(Fmt.disk(s.diskTotal))") {
                SegmentBar(segments: [(s.diskFraction, .blue)])
                Row(label: "남은 공간", value: Fmt.disk(s.diskFree))
            }
            Divider()
            Row(label: "가동 시간", value: Fmt.uptime(s.uptime))
        }
        .padding(16)
        .frame(width: 300)
    }
}

// MARK: - 메뉴바 이미지 (형광색 레벨 막대)

enum BarImage {
    struct Gauge {
        let top: String
        let bottom: String
        let levels: [Double]   // 막대 높이 0...1
        let topFont: NSFont
        let bottomFont: NSFont
        let textWidth: CGFloat
    }

    /// 사용 수준에 따른 형광색: 초록 → 노랑 → 주황 → 빨강
    static func levelColor(_ level: Double) -> NSColor {
        switch level {
        case ..<0.5: return NSColor(srgbRed: 0.22, green: 1.00, blue: 0.08, alpha: 1)
        case ..<0.75: return NSColor(srgbRed: 1.00, green: 0.94, blue: 0.10, alpha: 1)
        case ..<0.9: return NSColor(srgbRed: 1.00, green: 0.50, blue: 0.00, alpha: 1)
        default: return NSColor(srgbRed: 1.00, green: 0.03, blue: 0.30, alpha: 1)
        }
    }

    /// 네트워크 속도는 상한이 없어 로그 눈금으로 높이를 정한다 (1 KB/s = 0, 100 MB/s = 1).
    static func networkLevel(_ bytesPerSec: Double) -> Double {
        let kb = bytesPerSec / 1024
        return kb <= 1 ? 0 : min(log10(kb) / 5, 1)
    }

    static func gauges(for s: Snapshot, cpu: Bool, memory: Bool, network: Bool) -> [Gauge] {
        let label = NSFont.systemFont(ofSize: 8, weight: .semibold)
        let value = NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .medium)
        let net = NSFont.monospacedDigitSystemFont(ofSize: 9, weight: .medium)
        let valueWidth = ceil(("100%" as NSString).size(withAttributes: [.font: value]).width)
        let netWidth = ceil(("↓999K" as NSString).size(withAttributes: [.font: net]).width)
        var result: [Gauge] = []
        if cpu {
            result.append(Gauge(top: "CPU", bottom: Fmt.percent(s.cpu), levels: [s.cpu],
                                topFont: label, bottomFont: value, textWidth: valueWidth))
        }
        if memory {
            result.append(Gauge(top: "RAM", bottom: Fmt.percent(s.memFraction), levels: [s.memFraction],
                                topFont: label, bottomFont: value, textWidth: valueWidth))
        }
        if network {
            result.append(Gauge(top: "↑" + Fmt.compactRate(s.netUp), bottom: "↓" + Fmt.compactRate(s.netDown),
                                levels: [networkLevel(s.netDown), networkLevel(s.netUp)],
                                topFont: net, bottomFont: net, textWidth: netWidth))
        }
        return result
    }

    private static let barWidth: CGFloat = 5
    private static let barHeight: CGFloat = 16
    private static let barGap: CGFloat = 2
    private static let textGap: CGFloat = 3
    private static let gaugeGap: CGFloat = 9
    static let height: CGFloat = 22

    static func make(_ gauges: [Gauge], appearance: NSAppearance) -> NSImage {
        var width: CGFloat = 0
        for g in gauges {
            width += CGFloat(g.levels.count) * (barWidth + barGap) - barGap + textGap + g.textWidth
        }
        width += CGFloat(max(gauges.count - 1, 0)) * gaugeGap
        let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua

        let image = NSImage(size: NSSize(width: max(width, 1), height: height), flipped: false) { _ in
            appearance.performAsCurrentDrawingAppearance {
                var x: CGFloat = 0
                for g in gauges {
                    for level in g.levels {
                        let track = NSRect(x: x, y: (height - barHeight) / 2, width: barWidth, height: barHeight)
                        let path = NSBezierPath(roundedRect: track, xRadius: 1.5, yRadius: 1.5)
                        // 형광색이 밝은 메뉴바에서도 보이도록 바탕은 항상 어둡게
                        (isDark ? NSColor.white.withAlphaComponent(0.16)
                                : NSColor.black.withAlphaComponent(0.62)).setFill()
                        path.fill()
                        let f = min(max(level, 0), 1)
                        NSGraphicsContext.saveGraphicsState()
                        path.addClip()
                        levelColor(f).setFill()
                        NSRect(x: track.minX, y: track.minY, width: barWidth,
                               height: max(1.5, barHeight * CGFloat(f))).fill()
                        NSGraphicsContext.restoreGraphicsState()
                        x += barWidth + barGap
                    }
                    x += textGap - barGap
                    let lines: [(String, NSFont, CGFloat, NSColor)] = [
                        (g.top, g.topFont, 11.5, g.topFont.pointSize < 9 ? .secondaryLabelColor : .labelColor),
                        (g.bottom, g.bottomFont, 0.5, .labelColor),
                    ]
                    for (text, font, y, color) in lines {
                        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
                        let size = (text as NSString).size(withAttributes: attrs)
                        (text as NSString).draw(at: NSPoint(x: x + g.textWidth - size.width, y: y),
                                                withAttributes: attrs)
                    }
                    x += g.textWidth + gaugeGap
                }
            }
            return true
        }
        image.isTemplate = false
        return image
    }
}

// MARK: - 상세 패널 (메뉴바 아이콘 바로 아래에 직접 배치)

final class DetailPanel {
    private let panel: NSPanel
    private let hosting: NSHostingView<DetailView>
    private var outsideClickMonitor: Any?

    init(monitor: Monitor) {
        hosting = NSHostingView(rootView: DetailView(monitor: monitor))
        panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                        backing: .buffered, defer: true)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .popUpMenu
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]

        let effect = NSVisualEffectView()
        effect.material = .popover
        effect.state = .active
        effect.blendingMode = .behindWindow
        effect.wantsLayer = true
        effect.layer?.cornerRadius = 12
        effect.layer?.masksToBounds = true
        hosting.translatesAutoresizingMaskIntoConstraints = false
        effect.addSubview(hosting)
        NSLayoutConstraint.activate([
            hosting.leadingAnchor.constraint(equalTo: effect.leadingAnchor),
            hosting.trailingAnchor.constraint(equalTo: effect.trailingAnchor),
            hosting.topAnchor.constraint(equalTo: effect.topAnchor),
            hosting.bottomAnchor.constraint(equalTo: effect.bottomAnchor),
        ])
        panel.contentView = effect
    }

    var isShown: Bool { panel.isVisible }
    var frame: NSRect { panel.frame }

    /// 패널이 놓일 위치. 메뉴바 아이콘이 있는 화면에서 아이콘 바로 아래(공간이 없으면 위)에 둔다.
    static func frame(size: NSSize, anchor: NSRect, visible: NSRect) -> NSRect {
        let margin: CGFloat = 8, gap: CGFloat = 6
        var x = anchor.midX - size.width / 2
        x = max(visible.minX + margin, min(x, visible.maxX - size.width - margin))
        var y = anchor.minY - gap - size.height
        if y < visible.minY + margin {
            let above = anchor.maxY + gap
            y = above + size.height <= visible.maxY ? above : visible.minY + margin
        }
        return NSRect(x: x, y: y, width: size.width, height: size.height)
    }

    @discardableResult
    func show(below button: NSStatusBarButton) -> NSRect? {
        guard let window = button.window else { return nil }
        let anchor = window.convertToScreen(button.convert(button.bounds, to: nil))
        let screen = window.screen ?? NSScreen.screens.first { $0.frame.intersects(anchor) } ?? NSScreen.main
        let visible = screen?.visibleFrame ?? anchor
        panel.setFrame(Self.frame(size: hosting.fittingSize, anchor: anchor, visible: visible), display: true)
        panel.orderFrontRegardless()
        panel.invalidateShadow()
        if outsideClickMonitor == nil {
            outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(
                matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] _ in
                self?.close()
            }
        }
        return anchor
    }

    func close() {
        panel.orderOut(nil)
        if let m = outsideClickMonitor {
            NSEvent.removeMonitor(m)
            outsideClickMonitor = nil
        }
    }
}

// MARK: - 설정 키

enum Pref {
    static let showCPU = "showCPU"
    static let showMemory = "showMemory"
    static let showNetwork = "showNetwork"
    static let interval = "interval" // 초
}

// MARK: - 앱

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let defaults = UserDefaults.standard
    private let monitor = Monitor()
    private var statusItem: NSStatusItem!
    private lazy var panel = DetailPanel(monitor: monitor)
    private let menu = NSMenu()
    private var timer: Timer?

    func applicationDidFinishLaunching(_ notification: Notification) {
        defaults.register(defaults: [
            Pref.showCPU: true,
            Pref.showMemory: true,
            Pref.showNetwork: true,
            Pref.interval: 2,
        ])

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        menu.delegate = self
        // 좌클릭 = 상세 화면, 우클릭(또는 ⌃클릭) = 설정 메뉴
        if let button = statusItem.button {
            button.target = self
            button.action = #selector(statusItemClicked)
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            button.toolTip = "클릭: 자원 사용현황 · 우클릭: 설정"
        }

        if CommandLine.arguments.contains("--test-panel") {
            // 점검용: 패널을 띄우고 아이콘·패널·화면 좌표를 출력한 뒤 종료
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [self] in
                if let button = statusItem.button, let anchor = panel.show(below: button) {
                    print("icon    \(anchor)")
                    print("panel   \(panel.frame)")
                    print("visible \(button.window?.screen?.visibleFrame ?? .zero)")
                    print("screen  \(button.window?.screen?.frame ?? .zero)")
                }
                exit(0)
            }
        }

        monitor.onUpdate = { [weak self] in self?.updateTitle() }
        monitor.tick()
        startTimer()
    }

    private func startTimer() {
        timer?.invalidate()
        let interval = TimeInterval(max(defaults.integer(forKey: Pref.interval), 1))
        let t = Timer(timeInterval: interval, repeats: true) { [weak self] _ in self?.monitor.tick() }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    private func updateTitle() {
        guard let button = statusItem?.button else { return }
        let gauges = BarImage.gauges(for: monitor.snapshot,
                                     cpu: defaults.bool(forKey: Pref.showCPU),
                                     memory: defaults.bool(forKey: Pref.showMemory),
                                     network: defaults.bool(forKey: Pref.showNetwork))
        button.imagePosition = .imageOnly
        if gauges.isEmpty {
            let image = NSImage(systemSymbolName: "chart.bar.fill", accessibilityDescription: "자원 사용현황")
            image?.isTemplate = true
            button.image = image
        } else {
            button.image = BarImage.make(gauges, appearance: button.effectiveAppearance)
        }
    }

    @objc private func statusItemClicked() {
        let event = NSApp.currentEvent
        let wantsMenu = event?.type == .rightMouseUp || event?.modifierFlags.contains(.control) == true
        if wantsMenu {
            panel.close()
            statusItem.menu = menu
            statusItem.button?.performClick(nil)
            statusItem.menu = nil
        } else if panel.isShown {
            panel.close()
        } else if let button = statusItem.button {
            panel.show(below: button)
        }
    }

    // MARK: 설정 메뉴

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()

        menu.addItem(header("메뉴바에 표시"))
        menu.addItem(check("CPU", Pref.showCPU, #selector(toggleCPU)))
        menu.addItem(check("메모리", Pref.showMemory, #selector(toggleMemory)))
        menu.addItem(check("네트워크 속도", Pref.showNetwork, #selector(toggleNetwork)))
        menu.addItem(.separator())

        menu.addItem(header("갱신 주기"))
        let current = defaults.integer(forKey: Pref.interval)
        for seconds in [1, 2, 5] {
            let i = item("\(seconds)초", #selector(selectInterval(_:)))
            i.tag = seconds
            i.state = seconds == current ? .on : .off
            menu.addItem(i)
        }
        menu.addItem(.separator())

        let login = item("로그인 시 실행", #selector(toggleLoginItem))
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        menu.addItem(login)
        menu.addItem(item("활성 상태 보기 열기", #selector(openActivityMonitor)))
        menu.addItem(.separator())
        menu.addItem(item("MiniMonitor 종료", #selector(quit), key: "q"))
    }

    private func header(_ title: String) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        i.isEnabled = false
        return i
    }

    private func item(_ title: String, _ action: Selector, key: String = "") -> NSMenuItem {
        let i = NSMenuItem(title: title, action: action, keyEquivalent: key)
        i.target = self
        return i
    }

    private func check(_ title: String, _ key: String, _ action: Selector) -> NSMenuItem {
        let i = item(title, action)
        i.state = defaults.bool(forKey: key) ? .on : .off
        return i
    }

    private func flip(_ key: String) {
        defaults.set(!defaults.bool(forKey: key), forKey: key)
        updateTitle()
    }

    @objc private func toggleCPU() { flip(Pref.showCPU) }
    @objc private func toggleMemory() { flip(Pref.showMemory) }
    @objc private func toggleNetwork() { flip(Pref.showNetwork) }

    @objc private func selectInterval(_ sender: NSMenuItem) {
        defaults.set(sender.tag, forKey: Pref.interval)
        startTimer()
    }

    @objc private func toggleLoginItem() {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
        } catch {
            let alert = NSAlert()
            alert.messageText = "로그인 항목을 변경할 수 없습니다"
            alert.informativeText = error.localizedDescription
            NSApp.activate(ignoringOtherApps: true)
            alert.runModal()
        }
    }

    @objc private func openActivityMonitor() {
        NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/Utilities/Activity Monitor.app"))
    }

    @objc private func quit() { NSApp.terminate(nil) }
}

// MARK: - 진입점

let args = CommandLine.arguments

// 터미널에서 로그인 항목을 켜고 끄는 옵션
if args.contains("--enable-login-item") || args.contains("--disable-login-item") {
    do {
        if args.contains("--enable-login-item") {
            try SMAppService.mainApp.register()
        } else {
            try SMAppService.mainApp.unregister()
        }
    } catch {
        print("실패: \(error.localizedDescription)")
        exit(1)
    }
    print(SMAppService.mainApp.status == .enabled ? "로그인 시 실행: 켜짐" : "로그인 시 실행: 꺼짐")
    exit(0)
}

// 측정값을 터미널에 한 번 출력 (점검용)
if args.contains("--dump") {
    let sampler = Sampler()
    sleep(1)
    let s = sampler.sample()
    print("CPU      \(Fmt.percent(s.cpu)) (사용자 \(Fmt.percent(s.cpuUser)), 시스템 \(Fmt.percent(s.cpuSystem))), 코어 \(s.cores.count)개")
    print("부하     \(s.load.map { String(format: "%.2f", $0) }.joined(separator: " "))")
    print("메모리   \(Fmt.memory(s.memUsed)) / \(Fmt.memory(s.memTotal)) (앱 \(Fmt.memory(s.memApp)), 와이어드 \(Fmt.memory(s.memWired)), 압축 \(Fmt.memory(s.memCompressed)), 캐시 \(Fmt.memory(s.memCached)))")
    print("스왑     \(Fmt.memory(s.swapUsed)) / \(Fmt.memory(s.swapTotal))")
    print("네트워크 ↓ \(Fmt.rate(s.netDown))  ↑ \(Fmt.rate(s.netUp))")
    print("디스크   \(Fmt.disk(s.diskUsed)) / \(Fmt.disk(s.diskTotal)) (남음 \(Fmt.disk(s.diskFree)))")
    print("가동시간 \(Fmt.uptime(s.uptime))")
    exit(0)
}

let app = NSApplication.shared

// 상세 화면을 PNG로 저장 (점검용): --render <경로>
@MainActor func renderDetail(to path: String, dark: Bool) -> Bool {
    let monitor = Monitor()
    for _ in 0..<8 {
        usleep(400_000)
        monitor.tick()
    }
    let view = DetailView(monitor: monitor)
        .background(Color(nsColor: .windowBackgroundColor))
        .environment(\.colorScheme, dark ? .dark : .light)
    let renderer = ImageRenderer(content: view)
    renderer.scale = 2
    guard let image = renderer.nsImage,
          let tiff = image.tiffRepresentation,
          let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) else {
        return false
    }
    return (try? png.write(to: URL(fileURLWithPath: path))) != nil
}

// 메뉴바 이미지를 PNG로 저장 (점검용): --render-bar <경로>
if let i = args.firstIndex(of: "--render-bar"), i + 1 < args.count {
    let scale: CGFloat = 4
    let rows: [(cpu: Double, mem: Double, down: Double, up: Double)] = [
        (0.14, 0.62, 30 * 1024, 4 * 1024),
        (0.58, 0.80, 2.4 * 1024 * 1024, 300 * 1024),
        (0.83, 0.93, 48 * 1024 * 1024, 9 * 1024 * 1024),
        (1.00, 0.45, 0, 0),
    ]
    let appearances = [NSAppearance(named: .aqua)!, NSAppearance(named: .darkAqua)!]
    let rowH = BarImage.height + 8, colW: CGFloat = 190
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(colW * 2 * scale),
                               pixelsHigh: Int(rowH * CGFloat(rows.count) * scale),
                               bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    rep.size = NSSize(width: colW * 2, height: rowH * CGFloat(rows.count))
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    for (c, appearance) in appearances.enumerated() {
        (c == 0 ? NSColor(white: 0.90, alpha: 1) : NSColor(white: 0.13, alpha: 1)).setFill()
        NSRect(x: CGFloat(c) * colW, y: 0, width: colW, height: rep.size.height).fill()
        for (r, row) in rows.enumerated() {
            var s = Snapshot()
            s.cpuUser = row.cpu; s.memTotal = 1000; s.memApp = UInt64(row.mem * 1000)
            s.netDown = row.down; s.netUp = row.up
            let image = BarImage.make(BarImage.gauges(for: s, cpu: true, memory: true, network: true),
                                      appearance: appearance)
            image.draw(at: NSPoint(x: CGFloat(c) * colW + 10, y: CGFloat(rows.count - 1 - r) * rowH + 4),
                       from: .zero, operation: .sourceOver, fraction: 1)
        }
    }
    NSGraphicsContext.current = nil
    try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: args[i + 1]))
    exit(0)
}

if let i = args.firstIndex(of: "--render"), i + 1 < args.count {
    let ok = MainActor.assumeIsolated { renderDetail(to: args[i + 1], dark: args.contains("--dark")) }
    if !ok { print("렌더링 실패") }
    exit(ok ? 0 : 1)
}

let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
