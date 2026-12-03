import Foundation
import GhosttyKit
@testable import GhosttyTerminal
import Testing

/// Output that reaches the terminal long after the host read it is parsed as
/// replay, so the terminal sends no late replies to the queries in it.
struct InMemoryTerminalSessionReplayTests {
    @Test
    func `output that waited past the replay age for a surface is parsed as replay`() {
        let clock = TestClock(10)
        let writes = Recorded()
        let session = makeSession(clock: clock, writes: writes)
        session.setOutputReplayAge(5)

        session.receive("\u{1b}[>q old query")
        clock.value = 16
        session.setSurface(testSurface(0x10))
        session.receive("fresh")
        session.waitForPendingOutput()

        #expect(writes.values == ["replay:\u{1b}[>q old query", "write:fresh"])
    }

    @Test
    func `output that waited less than the replay age is answered`() {
        let clock = TestClock(10)
        let writes = Recorded()
        let session = makeSession(clock: clock, writes: writes)
        session.setOutputReplayAge(5)

        session.receive("startup query")
        clock.value = 12
        session.setSurface(testSurface(0x20))
        session.waitForPendingOutput()

        #expect(writes.values == ["write:startup query"])
    }

    /// The host may hold bytes itself (behind a stalled write) before handing
    /// them over; the age counts from when it read them.
    @Test
    func `the host's read time counts toward the age`() {
        let clock = TestClock(30)
        let writes = Recorded()
        let session = makeSession(clock: clock, writes: writes)
        session.setOutputReplayAge(5)
        session.setSurface(testSurface(0x30))

        session.receive(Data("held by the host".utf8), arrivedAt: 20)
        session.receive(Data("just read".utf8), arrivedAt: 29)
        session.waitForPendingOutput()

        #expect(writes.values == ["replay:held by the host", "write:just read"])
    }

    /// A detached flood coalesces into one write; it keeps its oldest byte's
    /// arrival, so it is replayed if any of it is stale.
    @Test
    func `coalesced detached output keeps its oldest arrival`() {
        let clock = TestClock(0)
        let writes = Recorded()
        let session = makeSession(clock: clock, writes: writes)
        session.setOutputReplayAge(5)

        session.receive("old ")
        clock.value = 9
        session.receive("new")
        session.setSurface(testSurface(0x40))
        session.waitForPendingOutput()

        #expect(writes.values == ["replay:old new"])
    }

    @Test
    func `without a replay age every write is answered`() {
        let clock = TestClock(0)
        let writes = Recorded()
        let session = makeSession(clock: clock, writes: writes)

        session.receive("ancient")
        clock.value = 3600
        session.setSurface(testSurface(0x50))
        session.waitForPendingOutput()

        #expect(writes.values == ["write:ancient"])
    }
}

private func makeSession(clock: TestClock, writes: Recorded) -> InMemoryTerminalSession {
    InMemoryTerminalSession(
        write: { _ in },
        resize: { _ in },
        surfaceWrite: { _, data in writes.append("write:" + String(decoding: data, as: UTF8.self)) },
        surfaceReplayWrite: { _, data in writes.append("replay:" + String(decoding: data, as: UTF8.self)) },
        now: { clock.value },
    )
}

private func testSurface(_ address: Int) -> ghostty_surface_t {
    UnsafeMutableRawPointer(bitPattern: address)!
}

private final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: TimeInterval
    init(_ value: TimeInterval) { stored = value }
    var value: TimeInterval {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}

private final class Recorded: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [String] = []
    func append(_ value: String) { lock.withLock { stored.append(value) } }
    var values: [String] { lock.withLock { stored } }
}
