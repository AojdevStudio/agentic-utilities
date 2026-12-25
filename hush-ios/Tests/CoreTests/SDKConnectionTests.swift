import Foundation
import HushBridge
import os
import Testing
@testable import Hush

/// A stand-in for the four C entry points. It owns real heap buffers so the tests can prove
/// every reply is freed exactly once and the session is dropped after outstanding calls.
nonisolated final class FakeABI: Sendable {
    struct State: Sendable {
        var events: [String] = []
        var liveBuffers: Set<Int> = []
        var callsOnMainThread = 0
    }

    let state = OSAllocatedUnfairLock(initialState: State())
    let callStarted: AsyncStream<Void>
    private let callStartedSink: AsyncStream<Void>.Continuation
    private let release = DispatchSemaphore(value: 0)
    private let blocking: Bool
    private let reply: Data?
    /// One reply for each call, in order. Only the call after `freeCalls` others waits for `finishCall`.
    private let script: [Data]
    private let freeCalls: Int?
    private let session: Int?

    init(
        blocking: Bool = false, reply: Data? = Reply.catalog(Fixture.catalog), opens: Bool = true,
        script: [Data] = [], freeCalls: Int? = nil
    ) {
        self.blocking = blocking
        self.reply = reply
        self.script = script
        self.freeCalls = freeCalls
        session = opens ? 0x5E55 : nil
        (callStarted, callStartedSink) = AsyncStream.makeStream()
    }

    func finishCall() { release.signal() }

    var events: [String] { state.withLock { $0.events } }

    var abi: BridgeABI {
        BridgeABI(
            open: { [self] _ in
                record("open")
                return session.flatMap { OpaquePointer(bitPattern: $0) }
            },
            call: { [self] _, _ in
                let earlier = state.withLock { state in
                    let earlier = state.events.count { $0 == "call" }
                    state.events.append("call")
                    if Thread.isMainThread { state.callsOnMainThread += 1 }
                    return earlier
                }
                callStartedSink.yield()
                if blocking || earlier == freeCalls { release.wait() }
                guard let reply = script.indices.contains(earlier) ? script[earlier] : reply else { return HushBuffer(data: nil, len: 0) }
                let bytes = UnsafeMutablePointer<UInt8>.allocate(capacity: reply.count)
                reply.copyBytes(to: bytes, count: reply.count)
                let address = Int(bitPattern: bytes)
                state.withLock { _ = $0.liveBuffers.insert(address) }
                return HushBuffer(data: bytes, len: reply.count)
            },
            drop: { [self] _ in record("drop") },
            free: { [self] buffer in
                record("free")
                guard let data = buffer.data else { return }
                let address = Int(bitPattern: data)
                let removed = state.withLock { $0.liveBuffers.remove(address) }
                precondition(removed != nil, "buffer freed twice or never allocated")
                data.deallocate()
            }
        )
    }

    private func record(_ event: String) { state.withLock { $0.events.append(event) } }
}

@MainActor @Suite(.timeLimit(.minutes(1))) struct SDKConnectionTests {
    @Test func callsRunOffTheMainThreadAndFreeTheReply() async throws {
        let expected = Reply.catalog(Fixture.catalog)
        let fake = FakeABI(reply: expected)
        let connection = SDKConnection(region: .eu, abi: fake.abi)

        let reply = try await connection.send(.catalog)

        #expect(reply == expected)
        #expect(fake.events == ["open", "call", "free"])
        #expect(fake.state.withLock { $0.callsOnMainThread } == 0)
        #expect(fake.state.withLock { $0.liveBuffers }.isEmpty)
    }

    @Test func emptyReplyIsStillFreed() async {
        let fake = FakeABI(reply: nil)
        let connection = SDKConnection(region: .us, abi: fake.abi)

        await #expect(throws: BridgeError.malformed) { try await connection.send(.catalog) }
        #expect(fake.events == ["open", "call", "free"])
    }

    @Test func failedOpenSendsNothing() async {
        let fake = FakeABI(opens: false)
        let connection = SDKConnection(region: .us, abi: fake.abi)

        await #expect(throws: VaultFailure.generic) { try await connection.send(.catalog) }
        #expect(fake.events == ["open"])
    }

    @Test func closeWaitsForTheOutstandingCallThenRefusesNewOnes() async throws {
        let fake = FakeABI(blocking: true)
        let connection = SDKConnection(region: .us, abi: fake.abi)

        let pending = Task { try await connection.send(.catalog) }
        _ = await fake.callStarted.next()
        connection.close()
        #expect(!fake.events.contains("drop"))

        fake.finishCall()
        _ = try await pending.value
        await #expect(throws: VaultFailure.locked) { try await connection.send(.catalog) }
        #expect(fake.events == ["open", "call", "free", "drop"])
    }

    /// A delete waits behind a slow refresh when Hush locks. It must not run afterwards.
    @Test func aCallThatStillWaitsWhenTheConnectionClosesNeverStarts() async throws {
        let fake = FakeABI(blocking: true)
        let connection = SDKConnection(region: .us, abi: fake.abi)
        let running = Task { try await connection.send(.catalog) }
        _ = await fake.callStarted.next()
        let waiting = Task { try await connection.send(.delete(Fixture.stripe)) }
        // The second call has to be in the queue before the close.
        try await Task.sleep(for: .milliseconds(50))
        connection.close()

        fake.finishCall()
        _ = try await running.value
        await #expect(throws: VaultFailure.locked) { try await waiting.value }
        // The drop is queued on its own. A call after it proves that it ran.
        await #expect(throws: VaultFailure.locked) { try await connection.send(.catalog) }
        #expect(fake.events == ["open", "call", "free", "drop"], "the delete reached the bridge")
    }

    @Test func aCancelledCallerWaitsForTheBridgeAndTheBufferIsFreedOnce() async throws {
        let fake = FakeABI(blocking: true)
        let connection = SDKConnection(region: .us, abi: fake.abi)

        let pending = Task { try await connection.send(.catalog) }
        _ = await fake.callStarted.next()
        let isBack = OSAllocatedUnfairLock(initialState: false)
        let caller = Task { _ = await pending.result; isBack.withLock { $0 = true } }
        pending.cancel()
        try await Task.sleep(for: .milliseconds(50))
        #expect(!isBack.withLock { $0 }, "the bridge still works")

        fake.finishCall()
        await caller.value
        await #expect(throws: CancellationError.self) { try await pending.value }
        connection.close()
        await #expect(throws: VaultFailure.locked) { try await connection.send(.catalog) }
        #expect(fake.events == ["open", "call", "free", "drop"])
        #expect(fake.state.withLock { $0.liveBuffers }.isEmpty)
    }

    @Test func aCancelledCallThatWaitsNeverStarts() async throws {
        let fake = FakeABI(blocking: true)
        let connection = SDKConnection(region: .us, abi: fake.abi)
        let running = Task { try await connection.send(.catalog) }
        _ = await fake.callStarted.next()
        let waiting = Task { try await connection.send(.read(Fixture.stripe.id)) }
        try await Task.sleep(for: .milliseconds(50))
        waiting.cancel()
        fake.finishCall()
        _ = try await running.value
        await #expect(throws: CancellationError.self) { try await waiting.value }
        #expect(fake.events == ["open", "call", "free"])
    }

    /// Back out of a slow read, add a secret, and leave Hush before the read is done. The add never left,
    /// so its form comes back with the typed value.
    @Test func anAddBehindACancelledReadComesBackAfterTheLock() async throws {
        let signIn = [Reply.login(), Reply.catalog(Fixture.catalog)]
        let fake = FakeABI(script: signIn + [Reply.detail(Fixture.stripeDetail)] + signIn, freeCalls: 2)
        let store = VaultStore(credentials: FakeCredentialStore(saved: Credential(token: "0.test", region: .us)),
                               deviceAuthenticator: FakeDeviceAuthenticator(),
                               makeConnection: { SDKConnection(region: $0, abi: fake.abi) })
        let model = AppModel(store: store)
        model.enterForeground()
        await model.restore()
        model.selection = Fixture.stripe.id
        var calls = fake.callStarted.makeAsyncIterator()
        let read = Task { await model.loadDetail(Fixture.stripe.id) }
        for _ in 0 ..< 3 { _ = await calls.next() }
        read.cancel()
        model.openCreate()
        model.changeDraft(\.key, to: "KEY")
        model.changeDraft(\.value, to: "typed value")
        model.changeDraft(\.projectID, to: Fixture.stripeDetail.projectID)
        let add = Task { await model.saveDraft() }
        try await Task.sleep(for: .milliseconds(50))
        #expect(model.isSaving)
        model.enterBackground()
        fake.finishCall()
        await read.value
        await add.value
        #expect(model.store.pendingCreate == nil)
        model.enterForeground()
        await model.unlockByItself()
        #expect(model.sheet == .create)
        #expect(model.draft.value == "typed value")
        #expect(fake.events.count { $0 == "call" } == 5, "the add reached the bridge")
    }
}
