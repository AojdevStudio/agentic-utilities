import Foundation
import HushBridge
import os

/// The four C entry points. Tests swap in closures that count frees and drops.
nonisolated struct BridgeABI: Sendable {
    var open: @Sendable (UInt32) -> OpaquePointer?
    var call: @Sendable (OpaquePointer, UnsafeRawBufferPointer) -> HushBuffer
    var drop: @Sendable (OpaquePointer) -> Void
    var free: @Sendable (HushBuffer) -> Void

    static let live = BridgeABI(
        open: { hush_session_new($0) },
        call: { session, bytes in
            hush_session_call(session, bytes.baseAddress?.assumingMemoryBound(to: UInt8.self), bytes.count)
        },
        drop: { hush_session_drop($0) },
        free: { hush_buffer_free($0) }
    )
}

/// One bridge session. All C calls, including the final drop, run in order on one private
/// serial queue, never on the main thread or a Swift concurrency thread.
/// `@unchecked Sendable`: `session` is touched only on `queue`, and `closed` has its own lock.
nonisolated final class SDKConnection: SecretConnection, @unchecked Sendable {
    private let region: Region
    private let abi: BridgeABI
    private let queue = DispatchQueue(label: "Hush.SDKConnection")
    private var session: OpaquePointer?
    /// Not behind the queue. A call that still waits when Hush locks must never start.
    private let closed = OSAllocatedUnfairLock(initialState: false)

    init(region: Region, abi: BridgeABI = .live) {
        self.region = region
        self.abi = abi
    }

    deinit {
        // Every queued block retains self, so nothing is running on the queue here.
        guard let session else { return }
        nonisolated(unsafe) let handle = session
        let drop = abi.drop
        queue.async { drop(handle) }
    }

    /// A cancelled call that still waits never starts. One that runs keeps its caller until the bridge is
    /// done, so the store never thinks that the bridge is free while it still works.
    func send(_ request: BridgeRequest) async throws -> Data {
        let payload = try BridgeWire.encode(request)
        let isCancelled = OSAllocatedUnfairLock(initialState: false)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async { [self] in
                    let result = isCancelled.withLock { $0 } ? nil : perform(payload)
                    // Nobody wants the answer of a call that was cancelled while it ran.
                    if let result, !isCancelled.withLock({ $0 }) { return continuation.resume(with: result) }
                    continuation.resume(throwing: CancellationError())
                }
            }
        } onCancel: {
            isCancelled.withLock { $0 = true }
        }
    }

    func close() {
        closed.withLock { $0 = true }
        queue.async { [self] in
            guard let session else { return }
            self.session = nil
            abi.drop(session)
        }
    }

    private func perform(_ payload: Data) -> Result<Data, any Error> {
        dispatchPrecondition(condition: .onQueue(queue))
        guard !closed.withLock({ $0 }) else { return .failure(VaultFailure.locked) }
        if session == nil { session = abi.open(region.bridgeCode) }
        guard let session else { return .failure(VaultFailure.generic) }
        let buffer = payload.withUnsafeBytes { abi.call(session, $0) }
        defer { abi.free(buffer) }
        guard let bytes = buffer.data, buffer.len > 0 else { return .failure(BridgeError.malformed) }
        return .success(Data(bytes: bytes, count: buffer.len))
    }
}

extension VaultStore {
    static func live() -> VaultStore {
        VaultStore(
            credentials: KeychainCredentialStore(),
            deviceAuthenticator: LocalDeviceAuthenticator(),
            makeConnection: { SDKConnection(region: $0) }
        )
    }
}
