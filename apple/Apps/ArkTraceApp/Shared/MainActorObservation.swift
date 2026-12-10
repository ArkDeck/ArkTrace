import Foundation
import Observation
import os

/// Lightweight `@MainActor` observation bridge for AppKit controllers reading
/// `@Observable` models without polling or widening invalidation boundaries.
///
/// Each instance tracks only the properties read inside its `apply` closure,
/// preserving the fine-grained isolation verified by `ObservationBoundaryTests`.
@MainActor
final class MainActorObservation {
    private let cancelled = OSAllocatedUnfairLock(initialState: false)
    private let apply: @MainActor () -> Void

    init(_ apply: @escaping @MainActor () -> Void) {
        self.apply = apply
        observe()
    }

    deinit {
        cancelled.withLock { $0 = true }
    }

    nonisolated func cancel() {
        cancelled.withLock { $0 = true }
    }

    private func observe() {
        guard !cancelled.withLock({ $0 }) else { return }
        withObservationTracking {
            apply()
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                self?.observe()
            }
        }
    }
}
