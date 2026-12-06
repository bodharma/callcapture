import Foundation
import Testing
@testable import CallCapture

@MainActor @Suite("Assistant system resource sampling") struct AssistantResourceTests {
    @Test func unsupportedGPUValuesStayUnavailable() {
        #expect(AssistantResourceSampler.validGPUPercent(nil) == nil)
        #expect(AssistantResourceSampler.validGPUPercent("50") == nil)
        #expect(AssistantResourceSampler.validGPUPercent(true) == nil)
        #expect(AssistantResourceSampler.validGPUPercent(-1) == nil)
        #expect(AssistantResourceSampler.validGPUPercent(101) == nil)
        #expect(AssistantResourceSampler.validGPUPercent(Double.nan) == nil)
        #expect(AssistantResourceSampler.validGPUPercent(42) == 42)
    }
    @Test func memoryScopeIsSystemWideAndMonotonic() {
        let sampler = AssistantResourceSampler()
        let first = sampler.sample()
        let second = sampler.sample()
        #expect(first.systemUsedMemoryMB != nil)
        #expect((first.systemUsedMemoryMB ?? 0) > 0)
        #expect((first.systemUsedMemoryMB ?? .infinity) <= Double(ProcessInfo.processInfo.physicalMemory) / 1_048_576)
        #expect((second.peakSystemUsedMemoryMB ?? 0) >= (first.systemUsedMemoryMB ?? 0))
        #expect(first.systemCPUPercent == nil, "the first CPU reading has no delta baseline")
        if let cpu = second.systemCPUPercent { #expect((0...100).contains(cpu)) }
    }
}
