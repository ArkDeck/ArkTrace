import Synchronization

/// Process-local bounded cache shared by immutable snapshot memos across
/// runtime, store, and analysis modules. Never persisted across launches.
package final class ArkTraceBoundedCache<Key: Hashable & Sendable, Value: Sendable>: Sendable {
    private struct Entry: Sendable {
        let value: Value
        let cost: Int
    }

    private struct State {
        var values: [Key: Entry] = [:]
        var order: [Key] = []
        var totalCost = 0
    }

    private let state = Mutex(State())
    private let maximumEntries: Int
    private let maximumTotalCost: Int?
    private let maximumEntryCost: Int?
    private let promoteOnRead: Bool

    package init(
        maximumEntries: Int,
        maximumTotalCost: Int? = nil,
        maximumEntryCost: Int? = nil,
        promoteOnRead: Bool = true
    ) {
        self.maximumEntries = maximumEntries
        self.maximumTotalCost = maximumTotalCost
        self.maximumEntryCost = maximumEntryCost ?? maximumTotalCost
        self.promoteOnRead = promoteOnRead
    }

    package func value(for key: Key) -> Value? {
        state.withLock { state in
            guard let entry = state.values[key] else { return nil }
            if promoteOnRead {
                state.order.removeAll { $0 == key }
                state.order.append(key)
            }
            return entry.value
        }
    }

    package func insert(_ value: Value, cost: Int = 0, for key: Key) {
        if let maximumEntryCost, cost > maximumEntryCost { return }
        state.withLock { state in
            if let previous = state.values[key] {
                state.totalCost -= previous.cost
            }
            let wasPresent =
                state.values.updateValue(
                    Entry(value: value, cost: cost), forKey: key
                ) != nil
            state.totalCost += cost
            if promoteOnRead {
                state.order.removeAll { $0 == key }
                state.order.append(key)
            } else if !wasPresent {
                state.order.append(key)
            }
            while state.order.count > maximumEntries
                || (maximumTotalCost.map { state.totalCost > $0 } ?? false)
            {
                let evicted = state.order.removeFirst()
                if let removed = state.values.removeValue(forKey: evicted) {
                    state.totalCost -= removed.cost
                }
            }
        }
    }
}
