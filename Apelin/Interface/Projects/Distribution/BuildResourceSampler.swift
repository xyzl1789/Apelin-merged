import Darwin
import Foundation

/// Samples device-wide CPU ticks and physical memory while a distribution
/// build page is visible. It does not open the build's project files.
@MainActor
final class BuildResourceSampler {
    private var previousCPUTicks: [UInt64]?

    func reset() {
        previousCPUTicks = nil
    }

    func sample() -> BuildResourceSample? {
        let ticks = readCPUTicks()
        let cpu: Double? = if let previousCPUTicks, let ticks {
            BuildResourceMetrics.cpuPercent(previous: previousCPUTicks, current: ticks, idleIndex: Int(CPU_STATE_IDLE))
        } else {
            nil
        }
        previousCPUTicks = ticks

        guard let vm = readVirtualMemory(), let used = BuildResourceMetrics.residentMemoryUsed(
            totalBytes: ProcessInfo.processInfo.physicalMemory,
            internalPages: UInt64(vm.internal_page_count),
            purgeablePages: UInt64(vm.purgeable_count),
            wiredPages: UInt64(vm.wire_count),
            compressedPages: UInt64(vm.compressor_page_count),
            pageSize: UInt64(vm_kernel_page_size),
        ) else { return nil }
        return BuildResourceSample(cpuPercent: cpu, memoryUsed: used, memoryTotal: ProcessInfo.processInfo.physicalMemory)
    }

    private func readCPUTicks() -> [UInt64]? {
        var info = host_cpu_load_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info_data_t>.stride / MemoryLayout<integer_t>.stride)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics(mach_host_self(), HOST_CPU_LOAD_INFO, $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        return withUnsafeBytes(of: info.cpu_ticks) { bytes in
            (0..<Int(CPU_STATE_MAX)).map { index in
                UInt64(bytes.load(fromByteOffset: index * MemoryLayout<natural_t>.stride, as: natural_t.self))
            }
        }
    }

    private func readVirtualMemory() -> vm_statistics64_data_t? {
        var info = vm_statistics64_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.stride / MemoryLayout<integer_t>.stride)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count)
            }
        }
        return result == KERN_SUCCESS ? info : nil
    }
}
