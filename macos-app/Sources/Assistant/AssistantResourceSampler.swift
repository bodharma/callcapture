import Darwin
import Foundation
import IOKit

struct AssistantResourceUsage: Codable, Sendable {
    let systemCPUPercent: Double?
    let gpuUtilizationPercent: Double?
    let systemUsedMemoryMB: Double?
    let peakSystemUsedMemoryMB: Double?
}

/// Machine-wide load includes the separate local model servers and unrelated applications.
@MainActor final class AssistantResourceSampler {
    private var previousTicks: (busy: UInt64, total: UInt64)?
    private var peakBytes: UInt64 = 0
    private var sampledAt = -Double.infinity
    private var last = AssistantResourceUsage(systemCPUPercent: nil, gpuUtilizationPercent: nil, systemUsedMemoryMB: nil, peakSystemUsedMemoryMB: nil)

    func sample() -> AssistantResourceUsage {
        let now = ProcessInfo.processInfo.systemUptime
        guard now - sampledAt >= 0.5 else { return last }
        sampledAt = now
        let host = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, host) }
        var cpu = host_cpu_load_info_data_t()
        var cpuCount = mach_msg_type_number_t(MemoryLayout.size(ofValue: cpu) / MemoryLayout<integer_t>.size)
        let cpuStatus = withUnsafeMutablePointer(to: &cpu) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(cpuCount)) {
                host_statistics(host, HOST_CPU_LOAD_INFO, $0, &cpuCount)
            }
        }
        var percent: Double?
        if cpuStatus == KERN_SUCCESS {
            let busy = UInt64(cpu.cpu_ticks.0) + UInt64(cpu.cpu_ticks.1) + UInt64(cpu.cpu_ticks.3)
            let total = busy + UInt64(cpu.cpu_ticks.2)
            if let previousTicks, busy >= previousTicks.busy, total > previousTicks.total {
                percent = min(100, 100 * Double(busy - previousTicks.busy) / Double(total - previousTicks.total))
            }
            previousTicks = (busy, total)
        }
        var vm = vm_statistics64_data_t()
        var vmCount = mach_msg_type_number_t(MemoryLayout.size(ofValue: vm) / MemoryLayout<integer_t>.size)
        let vmStatus = withUnsafeMutablePointer(to: &vm) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(vmCount)) {
                host_statistics64(host, HOST_VM_INFO64, $0, &vmCount)
            }
        }
        var pageSize: vm_size_t = 0
        let pageStatus = host_page_size(host, &pageSize)
        var usedBytes: UInt64?
        if vmStatus == KERN_SUCCESS, pageStatus == KERN_SUCCESS {
            let freeBytes = UInt64(vm.free_count) * UInt64(pageSize)
            let total = ProcessInfo.processInfo.physicalMemory
            usedBytes = total - min(total, freeBytes)
            peakBytes = max(peakBytes, usedBytes ?? 0)
        }
        last = .init(systemCPUPercent: percent, gpuUtilizationPercent: Self.gpuUtilization(),
            systemUsedMemoryMB: usedBytes.map { Double($0) / 1_048_576 },
            peakSystemUsedMemoryMB: usedBytes == nil ? nil : Double(peakBytes) / 1_048_576)
        return last
    }

    private static func gpuUtilization() -> Double? {
        let device = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AGXAccelerator"))
        guard device != 0 else { return nil }
        defer { IOObjectRelease(device) }
        guard let statistics = IORegistryEntryCreateCFProperty(device, "PerformanceStatistics" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? [String: Any] else { return nil }
        return validGPUPercent(statistics["Device Utilization %"])
    }

    static func validGPUPercent(_ value: Any?) -> Double? {
        guard let value = value as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID() else { return nil }
        let number = value.doubleValue
        return number.isFinite && (0...100).contains(number) ? number : nil
    }
}
