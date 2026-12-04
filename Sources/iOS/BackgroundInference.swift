import UIKit
import BackgroundTasks

@MainActor protocol InferenceBackgroundSession: AnyObject {
    func update(status: String, fraction: Double?)
    func finish(success: Bool)
}

@MainActor protocol InferenceBackgroundProvider {
    func request(id: String, title: String, started: @escaping @MainActor (InferenceBackgroundSession) -> Void,
                 expired: @escaping @MainActor () -> Void) throws
    func cancel(id: String)
    func shortLease(expired: @escaping @MainActor () -> Void) -> InferenceBackgroundSession?
}

@MainActor final class BackgroundInference {
    enum State: String { case idle, requesting, continued, limited, foregroundOnly, interrupted }
    private let provider: InferenceBackgroundProvider
    private let changed: (State) -> Void
    private var identifier: String?
    private var continued: InferenceBackgroundSession?
    private var lease: InferenceBackgroundSession?
    private var expiration: (() -> Void)?
    private var status = "正在准备"
    private var fraction: Double?
    private var completed: [(String, Bool)] = []
    private(set) var state: State = .idle

    init(provider: InferenceBackgroundProvider? = nil, changed: @escaping (State) -> Void = { _ in }) {
        self.provider = provider ?? SystemInferenceBackgroundProvider(); self.changed = changed
    }
    func begin(title: String, supported: Bool, expired: @escaping () -> Void) {
        finish(success: false)
        let id = "studio.deviceai.iphone.inference.\(UUID().uuidString)"
        identifier = id; expiration = expired; status = "正在准备"; fraction = nil
        lease = provider.shortLease { [weak self] in
            guard let self, self.identifier == id, self.continued == nil else { return }
            self.lease?.finish(success: false); self.lease = nil
            self.expire(id)
        }
        guard supported else { setState(.foregroundOnly); return }
        setState(.requesting)
        do {
            try provider.request(id: id, title: title, started: { [weak self] session in
                guard let self else { session.finish(success: false); return }
                guard self.identifier == id, self.state != .interrupted else {
                    session.finish(success: self.completed.first(where: { $0.0 == id })?.1 ?? false); return
                }
                self.continued = session
                self.lease?.finish(success: true); self.lease = nil
                session.update(status: self.status, fraction: self.fraction)
                self.setState(.continued)
            }, expired: { [weak self] in self?.expire(id) })
        } catch { setState(.limited) }
    }
    func update(status: String, fraction: Double?) {
        guard identifier != nil, state != .interrupted else { return }
        self.status = status
        if let fraction, fraction.isFinite { self.fraction = max(self.fraction ?? 0, min(0.99, max(0, fraction))) }
        continued?.update(status: status, fraction: self.fraction)
    }
    func enteredBackground() {
        guard let identifier else { return }
        if state == .foregroundOnly || (state == .limited && lease == nil) { expire(identifier) }
    }
    func finish(success: Bool) {
        let result = success && state != .interrupted
        let old = identifier; identifier = nil; expiration = nil
        if let old { completed.append((old, result)); completed = Array(completed.suffix(8)) }
        continued?.finish(success: result); continued = nil
        lease?.finish(success: result); lease = nil
        if let old { provider.cancel(id: old) }
        setState(.idle)
    }
    private func expire(_ id: String) {
        guard identifier == id, state != .interrupted else { return }
        let callback = expiration; expiration = nil
        // Cancellation is cooperative. Keep the granted session until the job
        // has actually stopped and saved its checkpoint; finish() closes it.
        provider.cancel(id: id)
        setState(.interrupted)
        callback?()
    }
    private func setState(_ value: State) { state = value; changed(value) }
}

@MainActor final class SystemInferenceBackgroundProvider: InferenceBackgroundProvider {
    func request(id: String, title: String, started: @escaping @MainActor (InferenceBackgroundSession) -> Void,
                 expired: @escaping @MainActor () -> Void) throws {
        #if targetEnvironment(simulator)
        throw DeviceAIError.message("模拟器不提供持续后台调度")
        #else
        guard #available(iOS 26, *), UIApplication.shared.applicationState != .background else {
            throw DeviceAIError.message("当前系统未提供持续后台调度")
        }
        let registered = BGTaskScheduler.shared.register(forTaskWithIdentifier: id, using: .main) { task in
            guard let task = task as? BGContinuedProcessingTask else { task.setTaskCompleted(success: false); return }
            task.expirationHandler = { Task { @MainActor in expired() } }
            Task { @MainActor in started(ContinuedInferenceSession(task)) }
        }
        guard registered else { throw DeviceAIError.message("后台任务未获授权") }
        let request = BGContinuedProcessingTaskRequest(identifier: id, title: title, subtitle: "正在准备")
        request.strategy = .fail
        // All bundled engines run on the validated CPU path for this job.
        // No GPU/Neural Engine entitlement is implied by a CPU reservation.
        try BGTaskScheduler.shared.submit(request)
        #endif
    }
    func cancel(id: String) {
        #if !targetEnvironment(simulator)
        if #available(iOS 26, *) { BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: id) }
        #endif
    }
    func shortLease(expired: @escaping @MainActor () -> Void) -> InferenceBackgroundSession? {
        let id = UIApplication.shared.beginBackgroundTask(withName: "保存 AI 任务进度") {
            Task { @MainActor in expired() }
        }
        return id == .invalid ? nil : ShortInferenceSession(id)
    }
}

@available(iOS 26, *)
@MainActor private final class ContinuedInferenceSession: InferenceBackgroundSession {
    private var task: BGContinuedProcessingTask?
    init(_ task: BGContinuedProcessingTask) { self.task = task; task.progress.totalUnitCount = 10_000 }
    func update(status: String, fraction: Double?) {
        guard let task else { return }
        task.updateTitle(task.title, subtitle: status)
        if let fraction { task.progress.completedUnitCount = max(task.progress.completedUnitCount, Int64(fraction * 10_000)) }
    }
    func finish(success: Bool) {
        guard let task else { return }; self.task = nil
        task.expirationHandler = nil
        if success { task.progress.completedUnitCount = task.progress.totalUnitCount }
        task.setTaskCompleted(success: success)
    }
}

@MainActor private final class ShortInferenceSession: InferenceBackgroundSession {
    private var identifier: UIBackgroundTaskIdentifier
    init(_ identifier: UIBackgroundTaskIdentifier) { self.identifier = identifier }
    func update(status: String, fraction: Double?) {}
    func finish(success: Bool) {
        guard identifier != .invalid else { return }
        UIApplication.shared.endBackgroundTask(identifier); identifier = .invalid
    }
}
