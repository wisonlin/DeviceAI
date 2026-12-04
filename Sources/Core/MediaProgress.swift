import AVFoundation

struct MediaTaskProgress: Sendable {
    let stage: String
    let fraction: Double?
}

/// Serialize start/cancel and resolve cancellation independently of the system
/// callback. The async export overlay stalled on cancellation in iOS 26.3 tests.
private final class ExportOperation: @unchecked Sendable {
    private let queue = DispatchQueue(label: "DeviceAI.export")
    private let session: AVAssetExportSession
    private var continuation: CheckedContinuation<Void, Error>?
    private var cancelled = false
    private var started = false
    init(_ session: AVAssetExportSession) { self.session = session }
    func start(to url: URL, type: AVFileType, continuation: CheckedContinuation<Void, Error>) {
        queue.async {
            self.continuation = continuation
            guard !self.cancelled else { self.finish(.failure(CancellationError())); return }
            self.session.outputURL = url
            self.session.outputFileType = type
            self.started = true
            self.session.exportAsynchronously {
                self.queue.async {
                    switch self.session.status {
                    case .completed: self.finish(.success(()))
                    case .cancelled: self.finish(.failure(CancellationError()))
                    default: self.finish(.failure(self.session.error ?? DeviceAIError.message("视频导出未完成")))
                    }
                }
            }
        }
    }
    func cancel() {
        queue.async {
            self.cancelled = true
            self.finish(.failure(CancellationError()))
            if self.started { self.session.cancelExport() }
        }
    }
    private func finish(_ result: Result<Void, Error>) {
        guard let continuation else { return }
        self.continuation = nil
        continuation.resume(with: result)
    }
}

enum MediaExport {
    static func run(_ session: AVAssetExportSession, to output: URL, as type: AVFileType,
                    progress: @escaping @Sendable (Double) -> Void) async throws {
        try Task.checkCancellation()
        progress(0)
        let observer = Task {
            var previous: Double = 0
            while !Task.isCancelled {
                let value = Double(session.progress)
                if value.isFinite {
                    previous = max(previous, min(0.99, max(0, value)))
                    progress(previous)
                }
                do { try await Task.sleep(for: .milliseconds(100)) }
                catch { return }
            }
        }
        defer { observer.cancel() }
        let operation = ExportOperation(session)
        do {
            try await withTaskCancellationHandler {
                try Task.checkCancellation()
                try await withCheckedThrowingContinuation { continuation in
                    operation.start(to: output, type: type, continuation: continuation)
                }
            } onCancel: { operation.cancel() }
        } catch {
            observer.cancel()
            await observer.value
            throw error
        }
        observer.cancel()
        await observer.value
        try Task.checkCancellation()
        progress(1)
    }
}
