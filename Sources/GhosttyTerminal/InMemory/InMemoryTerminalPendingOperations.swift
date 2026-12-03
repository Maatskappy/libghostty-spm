import Foundation

/// Host output not yet handed to a surface, oldest first.
///
/// A head index makes taking the oldest entry O(1): `removeFirst` on an
/// array shifts every queued entry, so a backlog of n tiny writes — a chatty
/// transport outrunning a slow parse — took O(n²) to drain. A running byte
/// count spares the detached cap a rescan of the queue on every write.
struct InMemoryTerminalPendingOperations {
    enum Operation {
        case write(Data)
        case processExit(exitCode: UInt32, runtimeMilliseconds: UInt64)
    }

    private struct Entry {
        var operation: Operation
        /// The newest append this entry holds; a coalesced write holds several.
        var sequence: Int
        /// When the host first read the oldest byte of a write, on the
        /// `ProcessInfo.systemUptime` clock; `nil` for a process exit.
        var arrivedAt: TimeInterval?
    }

    /// Consumed and trimmed slots are `nil` until compaction drops them, so
    /// their bytes are released at once.
    private var storage: [Entry?] = []
    private var head = 0
    private(set) var count = 0
    private(set) var writeByteCount = 0
    /// Numbers every append, so a waiter can tell when everything appended
    /// before it has left the queue — handed over or trimmed away.
    private(set) var appendedSequence = 0
    private(set) var retiredSequence = 0

    var isEmpty: Bool {
        count == 0
    }

    mutating func append(_ operation: Operation, arrivedAt: TimeInterval? = nil) {
        if case let .write(data) = operation {
            writeByteCount += data.count
        }
        appendedSequence += 1
        storage.append(Entry(operation: operation, sequence: appendedSequence, arrivedAt: arrivedAt))
        count += 1
    }

    /// Appends to the newest entry when it is a write, so a detached flood
    /// stays one entry. The slot is cleared first so the append is in place.
    /// The merged entry keeps the earlier arrival time.
    mutating func appendCoalescing(_ data: Data, arrivedAt: TimeInterval? = nil) {
        let last = storage.count - 1
        guard last >= head, case var .write(merged)? = storage[last]?.operation else {
            append(.write(data), arrivedAt: arrivedAt)
            return
        }
        // Only the time is kept from the old entry: holding the entry would
        // keep a second reference to its bytes, and the append would copy.
        let kept = storage[last]?.arrivedAt
        let earliest = switch (kept, arrivedAt) {
        case let (kept?, new?): min(kept, new)
        default: kept ?? arrivedAt
        }
        storage[last] = nil
        merged.append(data)
        appendedSequence += 1
        storage[last] = Entry(operation: .write(merged), sequence: appendedSequence, arrivedAt: earliest)
        writeByteCount += data.count
    }

    mutating func popFirst() -> Operation? {
        popFirstEntry()?.operation
    }

    /// The oldest operation and when its bytes arrived.
    mutating func popFirstEntry() -> (operation: Operation, arrivedAt: TimeInterval?)? {
        while head < storage.count {
            let entry = storage[head]
            storage[head] = nil
            head += 1
            guard let entry else { continue }
            count -= 1
            if case let .write(data) = entry.operation {
                writeByteCount -= data.count
            }
            retiredSequence = entry.sequence
            compact()
            return (entry.operation, entry.arrivedAt)
        }
        compact()
        return nil
    }

    /// Drops the oldest queued bytes past `limit`; process exits are kept.
    mutating func trimWrites(toLimit limit: Int) {
        var excess = writeByteCount - limit
        var index = head
        while excess > 0, index < storage.count {
            guard let entry = storage[index], case var .write(data) = entry.operation else {
                index += 1
                continue
            }
            storage[index] = nil
            let dropped = min(excess, data.count)
            excess -= dropped
            writeByteCount -= dropped
            if dropped == data.count {
                count -= 1
                retiredSequence = max(retiredSequence, entry.sequence)
            } else {
                data.removeFirst(dropped)
                storage[index] = Entry(operation: .write(Data(data)), sequence: entry.sequence, arrivedAt: entry.arrivedAt)
            }
            index += 1
        }
    }

    /// Amortized O(1): the consumed prefix is dropped only once it is at
    /// least half the storage.
    private mutating func compact() {
        if head == storage.count {
            storage.removeAll(keepingCapacity: true)
            head = 0
        } else if head >= 1024, head * 2 >= storage.count {
            storage.removeFirst(head)
            head = 0
        }
    }
}
