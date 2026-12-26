import CDeltaChat
import Foundation
import Synchronization

public struct CoreSession: Sendable {
    public let client: RPCClient
    public let events: EventDispatcher
    private let manager: ProcessHandle

    // Core skips its inventory lock on iOS. Share the same writer and event reader
    // for every caller opening this directory until the process exits.
    private static let sessions = Mutex<[String: CoreSession]>([:])

    /// Opens (or reuses) the accounts manager stored in `directory`.
    public init(directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let path = directory.standardizedFileURL.resolvingSymlinksInPath().path
        self = try Self.sessions.withLock { sessions in
            if let existing = sessions[path] { return existing }
            guard let manager = dc_accounts_new(path, 1) else { throw CoreError.openAccounts }
            guard let handle = dc_jsonrpc_init(manager) else {
                dc_accounts_unref(manager)
                throw CoreError.openRPC
            }
            let session = CoreSession(
                client: RPCClient(handle: ProcessHandle(pointer: handle)), manager: ProcessHandle(pointer: manager))
            sessions[path] = session
            return session
        }
    }

    private init(client: RPCClient, manager: ProcessHandle) {
        self.client = client
        self.events = EventDispatcher(client: client)
        self.manager = manager
    }

    /// Hands the push token to every profile; JSON-RPC has no call for it.
    /// The core encrypts it for the notification server and stores it on each relay that supports push.
    public func setPushDeviceToken(_ token: String) {
        dc_accounts_set_push_device_token(manager.pointer, token)
    }
}

// The C API supports concurrent requests and one blocking reader. Both the
// accounts manager and JSON-RPC handle stay alive for the lifetime of the process.
struct ProcessHandle: @unchecked Sendable {
    let pointer: OpaquePointer
}

/// Short-lived accounts session for app extensions (such as the Notification Service Extension).
/// Uses `dc_jsonrpc_blocking_call` with no persistent reader thread and frees both the JSON-RPC
/// instance and the accounts manager (`dc_accounts_unref`) when `close()` finishes, so SQLite
/// WAL/SHM handles are never left open while iOS suspends the extension.
public final class EphemeralCoreSession: CoreClient, Sendable {
    private struct State {
        var rpc: ProcessHandle?
        var manager: ProcessHandle?
        var nextID = 0
        var inFlight = 0
        var closed = false
        var closeWaiters: [CheckedContinuation<Void, Never>] = []
    }

    private final class OnceContinuation: Sendable {
        private let continuation = Mutex<CheckedContinuation<Data, any Error>?>(nil)

        func store(_ value: CheckedContinuation<Data, any Error>) {
            continuation.withLock { $0 = value }
        }

        func resume(with result: Result<Data, any Error>) {
            guard let cont = continuation.withLock({ cont -> CheckedContinuation<Data, any Error>? in
                defer { cont = nil }
                return cont
            }) else { return }
            cont.resume(with: result)
        }
    }

    private let state: Mutex<State>

    /// Matches `CoreSession.client` so extension call sites can pass `session.client` anywhere a `CoreClient` is expected.
    public var client: EphemeralCoreSession { self }

    public init(directory: URL, writable: Bool = false) throws {
        if writable {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        let path = directory.standardizedFileURL.resolvingSymlinksInPath().path
        guard let manager = dc_accounts_new(path, writable ? 1 : 0) else { throw CoreError.openAccounts }
        guard let handle = dc_jsonrpc_init(manager) else {
            dc_accounts_unref(manager)
            throw CoreError.openRPC
        }
        self.state = Mutex(State(rpc: ProcessHandle(pointer: handle), manager: ProcessHandle(pointer: manager)))
    }

    deinit {
        let handles = state.withLock { state -> (ProcessHandle?, ProcessHandle?) in
            guard state.inFlight == 0 else { return (nil, nil) }
            let pair = (state.rpc, state.manager)
            state.rpc = nil
            state.manager = nil
            state.closed = true
            return pair
        }
        Self.release(handles.0, handles.1)
    }

    /// Reads the next batch of core events, or `nil` when the event channel closes.
    public func nextEventBatch() async throws -> [CoreEvent]? {
        let batch = try await request("get_next_event_batch", [], as: EventBatch.self)
        return batch.isClosed ? nil : batch.events
    }

    /// Marks the session closed, waits for any in-flight blocking RPC call to return, and frees core handles.
    public func close() async {
        let immediate: (ProcessHandle?, ProcessHandle?)? = state.withLock { state in
            state.closed = true
            guard state.inFlight == 0 else { return nil }
            let pair = (state.rpc, state.manager)
            state.rpc = nil
            state.manager = nil
            return pair
        }
        if let immediate {
            Self.release(immediate.0, immediate.1)
            return
        }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let alreadyDone = state.withLock { state -> Bool in
                if state.inFlight == 0 && state.rpc == nil && state.manager == nil {
                    return true
                }
                state.closeWaiters.append(continuation)
                return false
            }
            if alreadyDone { continuation.resume() }
        }
    }

    public func request<R: Decodable & Sendable>(
        _ method: String, _ params: [any Encodable & Sendable], as: R.Type
    ) async throws -> R {
        try Task.checkCancellation()
        let acquired: (id: Int, rpc: ProcessHandle) = try state.withLock { state in
            guard !state.closed, let rpc = state.rpc else { throw CoreError.responseChannelClosed }
            state.nextID += 1
            state.inFlight += 1
            return (state.nextID, rpc)
        }
        let json: String
        do {
            let bytes = try JSONEncoder().encode(Request(id: acquired.id, method: method, params: params))
            json = String(decoding: bytes, as: UTF8.self)
        } catch {
            finishCall()
            throw error
        }
        let once = OnceContinuation()
        let data: Data = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if Task.isCancelled {
                    self.finishCall()
                    continuation.resume(throwing: CancellationError())
                    return
                }
                once.store(continuation)
                DispatchQueue.global(qos: .userInitiated).async {
                    let pointer = dc_jsonrpc_blocking_call(acquired.rpc.pointer, json)
                    let result: Result<Data, any Error>
                    if let pointer {
                        let payload = Data(bytes: pointer, count: strlen(pointer))
                        dc_str_unref(pointer)
                        result = .success(payload)
                    } else {
                        result = .failure(CoreError.responseChannelClosed)
                    }
                    self.finishCall()
                    once.resume(with: result)
                }
            }
        } onCancel: {
            once.resume(with: .failure(CancellationError()))
        }
        try Task.checkCancellation()
        return try JSONDecoder().decode(Response<R>.self, from: data).result
    }

    private func finishCall() {
        let teardown = state.withLock { state -> (ProcessHandle?, ProcessHandle?, [CheckedContinuation<Void, Never>])? in
            state.inFlight -= 1
            guard state.closed, state.inFlight == 0 else { return nil }
            let result = (state.rpc, state.manager, state.closeWaiters)
            state.rpc = nil
            state.manager = nil
            state.closeWaiters.removeAll()
            return result
        }
        if let teardown {
            Self.release(teardown.0, teardown.1)
            for waiter in teardown.2 { waiter.resume() }
        }
    }

    private static func release(_ rpc: ProcessHandle?, _ manager: ProcessHandle?) {
        if let rpc { dc_jsonrpc_unref(rpc.pointer) }
        if let manager { dc_accounts_unref(manager.pointer) }
    }
}
