import Foundation
import Darwin

final class RuntimeMeasurement: @unchecked Sendable {
    private let lock = NSLock()
    private let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "DeviceAI.metrics", qos: .utility))
    private let started = Date()
    private let baseline = RuntimeMeasurement.footprint()
    private let residentBaseline = RuntimeMeasurement.memory().resident
    private var peak: UInt64 = 0
    private var residentPeak: UInt64 = 0
    init() {
        peak = baseline
        residentPeak = residentBaseline
        timer.schedule(deadline: .now(), repeating: .milliseconds(50))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let value = Self.memory()
            self.lock.lock(); self.peak = max(self.peak, value.footprint)
            self.residentPeak = max(self.residentPeak, value.resident); self.lock.unlock()
        }
        timer.resume()
    }
    func finish(model: String, phase: String, detail: String = "") -> [String: Any] {
        timer.cancel()
        let memory = Self.memory()
        let end = memory.footprint
        lock.lock(); let maximum = max(peak, end); let residentMaximum = max(residentPeak, memory.resident); lock.unlock()
        #if DEBUG
        let configuration = "Debug"
        #else
        let configuration = "Release"
        #endif
        return ["model": model, "phase": phase, "detail": detail, "buildConfiguration": configuration,
                "seconds": Date().timeIntervalSince(started), "baselineBytes": baseline,
                "endBytes": end, "peakBytes": maximum, "peakIncreaseBytes": maximum - baseline,
                "residentBaselineBytes": residentBaseline, "residentEndBytes": memory.resident,
                "residentPeakBytes": residentMaximum,
                "memoryMetric": "task_vm_info.phys_footprint", "samplingIntervalMilliseconds": 50,
                "environment": ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] == nil ? "physical-device" : "iOS-simulator"]
    }
    static func emit(_ value: [String: Any]) {
        if let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]) {
            print("DEVICEAI_METRICS: " + String(decoding: data, as: UTF8.self))
        }
    }
    static func clearCompilationCache() throws {
        #if targetEnvironment(simulator)
        guard ProcessInfo.processInfo.environment["DEVICEAI_CLEAR_TEST_MODEL_CACHE"] == "1",
              let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first,
              let identifier = Bundle.main.bundleIdentifier else { return }
        let folder = caches.appendingPathComponent(identifier).appendingPathComponent("com.apple.e5rt.e5bundlecache")
        if FileManager.default.fileExists(atPath: folder.path) {
            try FileManager.default.removeItem(at: folder)
        }
        #endif
    }
    static func footprint() -> UInt64 {
        memory().footprint
    }
    static func memory() -> (footprint: UInt64, resident: UInt64) {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let status = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return status == KERN_SUCCESS ? (info.phys_footprint, info.resident_size) : (0, 0)
    }
    deinit { timer.cancel() }
}
