import Foundation

/// A continued CPU job must not dispatch work to an unreserved accelerator.
enum InferenceExecution {
    @TaskLocal static var backgroundSafe = false
}
