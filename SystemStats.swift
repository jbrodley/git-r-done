// CPU, GPU and memory readings and charts, adapted from Matthew Kohn's macstatusbar
// (https://github.com/mkohn/macstatusbar), used with his permission.
import SwiftUI
import IOKit

// Raw readings from the kernel. None of these need elevated privileges.
enum SystemReader {
    struct CPUTicks { var busy: UInt64, total: UInt64 }

    static func cpuTicks() -> CPUTicks? {
        var info = host_cpu_load_info()
        var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info>.size / MemoryLayout<integer_t>.size)
        let host = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, host) }
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics(host, HOST_CPU_LOAD_INFO, $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        let t = info.cpu_ticks  // user, system, idle, nice
        let busy = UInt64(t.0) + UInt64(t.1) + UInt64(t.3)
        return CPUTicks(busy: busy, total: busy + UInt64(t.2))
    }

    // App memory + wired + compressed
    static func memoryUsed() -> UInt64? {
        var info = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.size / MemoryLayout<integer_t>.size)
        let host = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, host) }
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(host, HOST_VM_INFO64, $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        let app = UInt64(info.internal_page_count) - min(UInt64(info.purgeable_count), UInt64(info.internal_page_count))
        return (app + UInt64(info.wire_count) + UInt64(info.compressor_page_count)) * UInt64(getpagesize())
    }

    // Busiest GPU's utilization, 0...1
    static func gpuUsage() -> Double? {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOAccelerator"), &iterator) == KERN_SUCCESS
        else { return nil }
        defer { IOObjectRelease(iterator) }
        var best: Double?
        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }
            guard let stats = IORegistryEntryCreateCFProperty(service, "PerformanceStatistics" as CFString, kCFAllocatorDefault, 0)?
                    .takeRetainedValue() as? [String: Any],
                  let percent = (stats["Device Utilization %"] as? NSNumber)?.doubleValue else { continue }
            best = max(best ?? 0, min(percent / 100, 1))
        }
        return best
    }
}

// Share of time the CPU was busy between two readings. Nil if nothing to compare or a (32-bit) counter wrapped.
func cpuUsage(from old: SystemReader.CPUTicks, to new: SystemReader.CPUTicks) -> Double? {
    guard new.total > old.total, new.busy >= old.busy else { return nil }
    return min(Double(new.busy - old.busy) / Double(new.total - old.total), 1)
}

func percent(_ v: Double?) -> String { v.map { "\(Int(($0 * 100).rounded()))%" } ?? "–" }

struct Sample {
    let time: TimeInterval  // on a clock that keeps counting during sleep
    var cpu: Double?, gpu: Double?, memoryUsed: UInt64?
    var memory: Double? { memoryUsed.map { Double($0) / Double(ProcessInfo.processInfo.physicalMemory) } }
}

@MainActor final class Stats: ObservableObject {
    static let shared = Stats()
    nonisolated static let interval: TimeInterval = 2, window: TimeInterval = 120
    @Published var samples: [Sample] = []
    var previousTicks: SystemReader.CPUTicks?

    func start() {
        let timer = Timer(timeInterval: Self.interval, repeats: true) { _ in
            MainActor.assumeIsolated {
                self.sample()
                AppDelegate.shared?.updateBar()
            }
        }
        timer.tolerance = 0.5
        RunLoop.main.add(timer, forMode: .common)  // .common keeps sampling while a menu is open
    }

    func sample() {
        let d = UserDefaults.standard
        guard ["showStats", "barCPU", "barGPU", "barMemory"].contains(where: d.bool(forKey:)) else {
            if !samples.isEmpty { samples = [] }
            previousTicks = nil
            return
        }
        let ticks = SystemReader.cpuTicks()
        let cpu = previousTicks.flatMap { old in ticks.flatMap { cpuUsage(from: old, to: $0) } }
        previousTicks = ticks
        let now = Double(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) / 1e9
        samples = samples.filter { $0.time >= now - Self.window }
            + [Sample(time: now, cpu: cpu, gpu: SystemReader.gpuUsage(), memoryUsed: SystemReader.memoryUsed())]
    }
}

struct ChartPoint: Equatable { let x: Double, y: Double }  // 0...1; the newest sample is at x = 1

// Splits readings into separate lines wherever one is missing or time was skipped (sleep).
func chartSegments(_ readings: [(time: TimeInterval, value: Double?)]) -> [[ChartPoint]] {
    guard let end = readings.last?.time else { return [] }
    var segments: [[ChartPoint]] = []
    var previous: TimeInterval?
    for (time, value) in readings {
        guard let value else { previous = nil; continue }
        let point = ChartPoint(x: 1 - (end - time) / Stats.window, y: value)
        if let previous, time - previous <= Stats.interval * 3 {
            segments[segments.count - 1].append(point)
        } else {
            segments.append([point])
        }
        previous = time
    }
    return segments
}

struct StatsStrip: View {
    @ObservedObject var stats = Stats.shared
    var body: some View {
        HStack(spacing: 10) {
            metric("CPU", \.cpu, .blue)
            metric("GPU", \.gpu, .purple)
            metric("MEM", \.memory, .green, detail: stats.samples.last?.memoryUsed.map {
                String(format: "%.1f of %.0f GB", Double($0) / 1_073_741_824, Double(ProcessInfo.processInfo.physicalMemory) / 1_073_741_824)
            })
        }
        .padding(.horizontal, 8).padding(.bottom, 6)
    }

    func metric(_ name: String, _ value: KeyPath<Sample, Double?>, _ color: Color, detail: String? = nil) -> some View {
        let v = stats.samples.last?[keyPath: value], high = (v ?? 0) >= 0.8
        return VStack(spacing: 2) {
            HStack {
                Text(name).foregroundStyle(.secondary)
                Spacer(minLength: 2)
                Text(percent(v)).monospacedDigit().fontWeight(high ? .bold : .regular)
                    .foregroundStyle(high ? AnyShapeStyle(.red) : AnyShapeStyle(.primary))
            }.font(.system(size: 12)).lineLimit(1)
            Sparkline(readings: stats.samples.map { ($0.time, $0[keyPath: value]) }, color: high ? .red : color).frame(height: 22)
        }
        .help([name, detail].compactMap { $0 }.joined(separator: ": "))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(name)
        .accessibilityValue([percent(v), high ? "high" : nil, detail].compactMap { $0 }.joined(separator: ", "))
    }
}

// Fixed 0–100% scale over two minutes; newest sample at the right edge.
struct Sparkline: View {
    let readings: [(time: TimeInterval, value: Double?)]
    let color: Color
    var body: some View {
        Canvas { context, size in
            for segment in chartSegments(readings) where segment.count > 1 {
                let points = segment.map { CGPoint(x: $0.x * size.width, y: 1 + (size.height - 2) * (1 - $0.y)) }
                var line = Path()
                line.addLines(points)
                var area = line
                area.addLine(to: CGPoint(x: points[points.count - 1].x, y: size.height))
                area.addLine(to: CGPoint(x: points[0].x, y: size.height))
                area.closeSubpath()
                context.fill(area, with: .color(color.opacity(0.18)))
                context.stroke(line, with: .color(color), lineWidth: 1.5)
            }
        }
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 4))
        .clipShape(RoundedRectangle(cornerRadius: 4))
    }
}
