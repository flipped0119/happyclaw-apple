import Foundation

public enum HappyClawSocketEvent: Sendable {
    /// The handshake finished. `resuming` is true when this connect sent an `afterSeq`
    /// cursor, so a `ws_resume_ack` (`.resumed`) is expected to say whether anything was lost.
    case connected(resuming: Bool)
    case disconnected(reason: String?, closeCode: Int? = nil)
    case resumed(replayed: Int, gap: Bool)
    case newMessage(chatJid: String, message: ChatMessage)
    case messageDeleted(chatJid: String, messageId: String)
    case messageTrace(chatJid: String, messageId: String, turnId: String)
    case agentReply(chatJid: String, text: String, runId: String?)
    case streamEvent(chatJid: String, payload: StreamEventPayload)
    case activeRunSnapshot(runs: [ActiveRunEntry], queuedChatJids: [String], usageLimitWaits: [UsageLimitWait] = [])
    case streamSnapshot(chatJid: String, runId: String?, snapshot: StreamSnapshotPayload)
    case followUpUpdate(chatJid: String, items: [QueuedFollowUp], transition: FollowUpTransition?)
    case runStarted(chatJid: String, runId: String?)
    case runFinished(chatJid: String, runId: String?)
    case usageLimitWait(UsageLimitWait)
    case workItemUpdated(WorkItem)
    case agentStatus(AgentStatusEvent)
    case backgroundTasksUpdated(chatJid: String, agentId: String, tasks: [SessionBackgroundTask])
    case automationChanged(id: String, deleted: Bool)
    case automationRunUpdated(id: String, run: AutomationRunRecord)
    case channelAccountStatus(accountId: String, transportStatus: String, lastError: OptionalPatchValue<String>, connectedAt: String?)
    case contextUsage(chatJid: String, usage: ContextUsage)
    case runnerState(chatJid: String, state: String)
    case agentError(chatJid: String, message: String)
    case fleetSnapshot(FleetSnapshotWireFrame)
    case ignoredSequencedFrame(type: String)
}

typealias WebSocketRawMessage = EventTransportFrame
typealias WebSocketTransport = EventTransportConnection

/// Callback completion and timeout share one terminal result. Unlike a task-group race,
/// this never waits for a missing URLSession callback after timeout or cancellation.
private final class PongCompletion: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Result<Void, any Error>?
    private var continuation: CheckedContinuation<Void, any Error>?

    func install(_ continuation: CheckedContinuation<Void, any Error>) {
        let result: Result<Void, any Error>? = lock.withLock {
            if let result = self.result { return result }
            self.continuation = continuation
            return nil
        }
        if let result { continuation.resume(with: result) }
    }

    /// `beforeResume` runs only for the winning result and before the waiter resumes, so a
    /// timed-out or cancelled waiter always observes an already-closed socket.
    @discardableResult
    func finish(_ result: Result<Void, any Error>, beforeResume: (() -> Void)? = nil) -> Bool {
        let (won, pending) = lock.withLock {
            guard self.result == nil else { return (false, Optional<CheckedContinuation<Void, any Error>>.none) }
            self.result = result
            let pending = continuation
            continuation = nil
            return (true, pending)
        }
        if won { beforeResume?() }
        pending?.resume(with: result)
        return won
    }
}

func waitForPong(
    timeout: Duration = .seconds(8),
    send: @Sendable (@escaping @Sendable ((any Error)?) -> Void) -> Void,
    close: @escaping @Sendable () -> Void
) async throws {
    let completion = PongCompletion()
    let watchdog = Task {
        do { try await Task.sleep(for: timeout) } catch { return }
        completion.finish(.failure(URLError(.timedOut)), beforeResume: close)
    }
    defer { watchdog.cancel() }
    try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { continuation in
            completion.install(continuation)
            send { error in
                if let error { completion.finish(.failure(error)) }
                else { completion.finish(.success(())) }
            }
        }
    } onCancel: {
        completion.finish(.failure(CancellationError()), beforeResume: close)
    }
}

internal final class URLSessionWebSocketTransport: NSObject, URLSessionWebSocketDelegate, WebSocketTransport, @unchecked Sendable {
    /// Shared long-lived URLSession for WebSocket connections so TCP/TLS session tickets,
    /// DNS cache, and multipath handover state stay warm across reconnects.
    private static let sharedWebSocketSession: URLSession = {
        let config = URLSessionConfiguration.default
        config.waitsForConnectivity = true
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.networkServiceType = .responsiveData
        #if os(iOS)
        config.multipathServiceType = .handover
        config.shouldUseExtendedBackgroundIdleMode = true
        #endif
        return URLSession(configuration: config)
    }()

    private let task: URLSessionWebSocketTask
    private let lock = NSLock()
    private var openContinuation: CheckedContinuation<Void, any Error>?
    private var openResult: Result<Void, any Error>?
    private var peerCloseCode: Int?
    private var clientInitiatedClose = false

    init(request: URLRequest, customSession: URLSession? = nil) {
        let session = customSession ?? Self.sharedWebSocketSession
        let task = session.webSocketTask(with: request)
        task.maximumMessageSize = 16 * 1024 * 1024
        self.task = task
        super.init()
        task.delegate = self
    }

    var closeCode: Int? {
        let state = lock.withLock { (peerCloseCode, clientInitiatedClose) }
        // `peerCloseCode` is only recorded when `!clientInitiatedClose`, so once captured
        // a later client-side teardown (e.g. keepalive ping failure calling `close()`) must
        // never erase the real server close code.
        if let code = state.0 { return code }
        guard !state.1 else { return nil }
        let taskCode = task.closeCode
        return taskCode == .invalid ? nil : taskCode.rawValue
    }

    private func markClientInitiatedClose() {
        lock.withLock { clientInitiatedClose = true }
    }

    func open() async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                if let immediate = registerOpenContinuation(continuation) {
                    continuation.resume(with: immediate)
                } else {
                    task.resume()
                }
            }
        } onCancel: {
            close()
        }
    }

    func receive() async throws -> WebSocketRawMessage {
        let message = try await withTaskCancellationHandler {
            try await task.receive()
        } onCancel: { [weak self, task] in
            self?.markClientInitiatedClose()
            task.cancel(with: .goingAway, reason: nil)
        }
        switch message {
        case let .string(text):
            return .text(text)
        case let .data(data):
            return .data(data)
        @unknown default:
            return .data(Data())
        }
    }

    internal static func awaitPing(
        timeoutNanoseconds: UInt64,
        trigger: @Sendable @escaping (@Sendable @escaping ((any Error)?) -> Void) -> Void
    ) async throws {
        try await waitForPong(timeout: .nanoseconds(Int64(clamping: timeoutNanoseconds)), send: trigger, close: {})
    }

    func sendText(_ text: String) async throws { try await task.send(.string(text)) }
    func sendPing() async throws {
        try await waitForPong(send: { [task] callback in
            task.sendPing(pongReceiveHandler: callback)
        }, close: { [weak self] in self?.close() })
    }

    func probePing(timeout: Duration) async throws {
        try await waitForPong(timeout: timeout, send: { [task] callback in
            task.sendPing(pongReceiveHandler: callback)
        }, close: {})
    }

    func close() {
        markClientInitiatedClose()
        task.cancel(with: .goingAway, reason: nil)
        finishOpen(with: .failure(CancellationError()))
    }

    private func registerOpenContinuation(
        _ continuation: CheckedContinuation<Void, any Error>
    ) -> Result<Void, any Error>? {
        lock.withLock {
            if let existing = openResult {
                return existing
            }
            openContinuation = continuation
            return nil
        }
    }

    private func finishOpen(with outcome: Result<Void, any Error>) {
        let continuation: CheckedContinuation<Void, any Error>? = lock.withLock {
            guard openResult == nil else {
                return nil
            }
            openResult = outcome
            let pending = openContinuation
            openContinuation = nil
            return pending
        }
        continuation?.resume(with: outcome)
    }

    func urlSession(
        _ session: URLSession,
        webSocketTask: URLSessionWebSocketTask,
        didOpenWithProtocol protocol: String?
    ) {
        finishOpen(with: .success(()))
    }

    func urlSession(
        _ session: URLSession,
        webSocketTask: URLSessionWebSocketTask,
        didCloseWith closeCode: URLSessionWebSocketTask.CloseCode,
        reason: Data?
    ) {
        let codeValue = closeCode == .invalid ? nil : closeCode.rawValue
        lock.withLock {
            if !clientInitiatedClose, let codeValue {
                peerCloseCode = codeValue
            }
        }
        finishOpen(with: .failure(URLError(.networkConnectionLost)))
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didCompleteWithError error: (any Error)?
    ) {
        finishOpen(with: .failure(error ?? URLError(.networkConnectionLost)))
    }
}

public actor HappyClawWebSocketClient {
    typealias TransportFactory = @Sendable (URLRequest) -> any WebSocketTransport
    typealias SleepHandler = @Sendable (UInt64) async throws -> Void
    typealias DurationSleepHandler = @Sendable (Duration) async throws -> Void

    /// RFC 6455 `1001 Going Away` (used by blue-green graceful slot handover).
    public static let goingAwayCloseCode = 1001
    /// RFC 6455 `1008 Policy Violation` (backend auth rejection).
    public static let policyViolationCloseCode = 1008
    /// Custom application auth failure close code (`4001`).
    public static let customAuthErrorCloseCode = 4001
    /// Fast reconnect window (`100...250 ms`) after an established socket receives `1001`.
    public static let rolloutReconnectBaseDelayMs: Int64 = 100
    public static let rolloutReconnectMaxJitterMs: Int64 = 150
    /// Grace window before surfacing `.disconnected` during a `1001` handover reconnect.
    public static let rolloutSilentDisconnectGrace: Duration = .milliseconds(1_500)
    /// Maximum consecutive short-lived `1001` fast reconnects before falling back to exponential backoff.
    public static let maxConsecutiveRolloutFastReconnects = 3

    public static func isAuthFailureCloseCode(_ code: Int?) -> Bool {
        code == policyViolationCloseCode || code == customAuthErrorCloseCode
    }

    static func rolloutReconnectDelay(
        sampleMilliseconds: (ClosedRange<Int64>) -> Int64 = { Int64.random(in: $0) }
    ) -> Duration {
        let minMs = rolloutReconnectBaseDelayMs
        let maxMs = rolloutReconnectBaseDelayMs + rolloutReconnectMaxJitterMs
        return .milliseconds(sampleMilliseconds(minMs...maxMs))
    }

    let baseURL: URL
    private let sessionToken: String
    var deviceId: String?
    private let transportFactory: TransportFactory
    private let sleepHandler: SleepHandler
    private let fastReconnectSleepHandler: DurationSleepHandler
    private let silentGraceSleepHandler: DurationSleepHandler
    private static let maxBackoffSeconds: UInt64 = 16
    var activeChatJid: String?
    var sentActiveChatJid: String?
    var hasSentActiveChatOnCurrentConnection = false
    var activeChatRetryTask: Task<Void, Never>?
    var activeTransport: (any WebSocketTransport)?
    private var receiveTask: Task<Void, Never>?
    private var isStopped = false
    private var immediateReconnectRequested = false
    var isTransportConnected = false
    private var hasOpenedBefore = false
    private var consecutiveRolloutFastReconnects = 0
    private var connectionGeneration: UInt64 = 0
    var activeConnectionGeneration: UInt64 { connectionGeneration }
    /// Monotonically incremented on each new `activeTransport` instance so a stale probe
    /// failing on a replaced transport can never clear the new transport's connected flag.
    private var transportGeneration: UInt64 = 0
    var lastReceivedSeq: Int = 0
    /// The `streamId` of the last `ws_resume_ack` that carried one. Sent back with the next
    /// `afterSeq` so the server can tell a cursor from an older sequence space (a restart) and
    /// answer `gap: true` instead of replaying the wrong frames. Only ever compared for equality.
    var lastStreamId: String?
    /// The pending reconnect backoff (or fast rollout delay), so `resume()` can cut it short.
    private var backoffSleepTask: Task<Void, any Error>?
    /// Delayed `.disconnected` emitter during a `1001 Going Away` handover grace window.
    private var silentDisconnectTask: Task<Void, Never>?
    private var silentDisconnectPending = false
    /// Set by `resume()`: a cancelled backoff sleep means "connect now", not shutdown.
    private var wakeFromBackoffRequested = false
    /// Set by `resume()`: the next failure starts the backoff from 1 s again.
    private var backoffResetRequested = false
    /// Identifies the transport currently being probed, coalescing overlapping foreground probes
    /// on the same transport without blocking probes on a newer replacement transport.
    private var probingTransportGeneration: UInt64?

    public init(baseURL: URL, sessionToken: String, session: URLSession? = nil, deviceId: String? = nil) {
        self.init(
            baseURL: baseURL,
            sessionToken: sessionToken,
            eventTransport: URLSessionEventTransport(session: session), deviceId: deviceId
        )
    }

    /// 自定义 `sleepHandler` 接收未加抖动的基准秒数，由调用方决定如何等待。
    public init(
        baseURL: URL,
        sessionToken: String,
        eventTransport: any EventTransport,
        deviceId: String? = nil,
        sleepHandler: (@Sendable (UInt64) async throws -> Void)? = nil,
        initialActiveChatJid: String? = nil
    ) {
        self.activeChatJid = Self.normalizedActiveChatJid(initialActiveChatJid)
        self.baseURL = baseURL
        self.deviceId = deviceId
        self.sessionToken = sessionToken
        self.transportFactory = { request in
            eventTransport.connect(request: request)
        }
        self.sleepHandler = sleepHandler ?? { baseSeconds in
            try await Task.sleep(for: Self.jitteredBackoffDelay(baseSeconds: baseSeconds))
        }
        self.fastReconnectSleepHandler = { duration in
            try await Task.sleep(for: duration)
        }
        self.silentGraceSleepHandler = { duration in
            try await Task.sleep(for: duration)
        }
    }

    init(
        baseURL: URL,
        sessionToken: String,
        transportFactory: @escaping TransportFactory,
        sleepHandler: @escaping SleepHandler,
        fastReconnectSleepHandler: DurationSleepHandler? = nil,
        silentGraceSleepHandler: DurationSleepHandler? = nil
    ) {
        self.baseURL = baseURL
        self.sessionToken = sessionToken
        self.transportFactory = transportFactory
        self.sleepHandler = sleepHandler
        self.fastReconnectSleepHandler = fastReconnectSleepHandler ?? { duration in
            try await Task.sleep(for: duration)
        }
        self.silentGraceSleepHandler = silentGraceSleepHandler ?? { duration in
            try await Task.sleep(for: duration)
        }
    }

    public func events() -> AsyncStream<HappyClawSocketEvent> {
        let frames = frames()
        let (stream, continuation) = AsyncStream.makeStream(of: HappyClawSocketEvent.self)
        let pump = Task {
            for await frame in frames {
                if case .ignoredSequencedFrame = frame.event { continue }
                continuation.yield(frame.event)
            }
            continuation.finish()
        }
        continuation.onTermination = { _ in pump.cancel() }
        return stream
    }

    /// Like `events()`, but each event carries the frame's `seq`, `streamId` and, for a
    /// `ws_resume_ack`, its cursor fields, so a single writer (EventRouter) can own the cursor.
    public func frames() -> AsyncStream<HappyClawSocketFrame> {
        stopActiveConnection()
        connectionGeneration &+= 1
        let generation = connectionGeneration
        isStopped = false
        hasOpenedBefore = false
        consecutiveRolloutFastReconnects = 0

        let (stream, continuation) = AsyncStream.makeStream(of: HappyClawSocketFrame.self)
        let runner = Task {
            await self.connectLoop(generation: generation, continuation: continuation)
        }
        receiveTask = runner
        continuation.onTermination = { _ in
            runner.cancel()
            Task { await self.disconnectIfCurrent(generation: generation) }
        }
        return stream
    }

    public func disconnect() {
        connectionGeneration &+= 1
        isStopped = true
        immediateReconnectRequested = false
        stopActiveConnection()
    }

    /// Foreground liveness probe: when the socket looks connected after returning from the
    /// background, verify it with a short WebSocket ping instead of unconditionally tearing down
    /// a healthy connection. Returns `true` if the live socket stayed open (pong succeeded), or
    /// `false` if it was dead/cycled/woken/cancelled and a reconnect or other path handles it.
    @discardableResult
    public func probeOrResume(timeout: Duration = .milliseconds(1_500)) async -> Bool {
        guard !isStopped else { return false }
        if let sleep = backoffSleepTask {
            backoffResetRequested = true
            wakeFromBackoffRequested = true
            sleep.cancel()
            return false
        }
        guard isTransportConnected, let transport = activeTransport else { return false }
        let probedGeneration = connectionGeneration
        let probedTransportGen = transportGeneration
        guard probingTransportGeneration != probedTransportGen else { return false }
        probingTransportGeneration = probedTransportGen
        defer {
            if probingTransportGeneration == probedTransportGen {
                probingTransportGeneration = nil
            }
        }
        do {
            try await transport.probePing(timeout: timeout)
            return !isStopped && probedGeneration == connectionGeneration && probedTransportGen == transportGeneration && isTransportConnected
        } catch is CancellationError {
            // Cancelled (e.g. app returned to background before pong arrived): leave the live socket alone.
            return false
        } catch {
            guard !isStopped,
                  probedGeneration == connectionGeneration,
                  probedTransportGen == transportGeneration,
                  isTransportConnected,
                  activeTransport != nil else { return false }
            backoffResetRequested = true
            immediateReconnectRequested = true
            isTransportConnected = false
            transport.close()
            return false
        }
    }

    /// Ownership can be confirmed while the original, unbound handshake is still opening.
    public func setDeviceId(_ id: String, rebind: Bool) {
        deviceId = id
        guard rebind, !isStopped else { return }
        if activeTransport != nil && !isTransportConnected { immediateReconnectRequested = true }
        resume()
    }

    /// Cycle a connected transport or wake backoff without resetting the replay cursor.
    public func resume() {
        guard !isStopped else { return }
        backoffResetRequested = true
        if let sleep = backoffSleepTask {
            wakeFromBackoffRequested = true
            sleep.cancel()
            return
        }
        guard isTransportConnected, let transport = activeTransport else { return }
        immediateReconnectRequested = true
        isTransportConnected = false
        transport.close()
    }

    /// Kept only for the legacy resume path (`hc.sync.legacyResume`), which stays for a single
    /// TestFlight build as a rollback switch and is deleted with it in the next one.
    public func forceReconnect() {
        resume()
    }

    /// Forgets the resume cursor, so the next connect is a fresh one (no `afterSeq`) and
    /// the app pulls once. The app calls this whenever it drops an event it cannot apply:
    /// the cursor already counted that frame, so a resume would never replay it.
    public func invalidateResumeCursor() {
        lastReceivedSeq = 0
        // The stream id only qualifies a cursor; without one there is nothing to qualify.
        // The next connect's ack names the stream again.
        lastStreamId = nil
    }

    /// Current highest acknowledged server event sequence number (`0` before the first frame/ack).
    public var currentResumeSequence: Int {
        lastReceivedSeq
    }

    private func disconnectIfCurrent(generation: UInt64) {
        guard generation == connectionGeneration else { return }
        disconnect()
    }

    private func stopActiveConnection() {
        transportGeneration &+= 1
        probingTransportGeneration = nil
        isTransportConnected = false
        hasSentActiveChatOnCurrentConnection = false
        sentActiveChatJid = nil
        activeChatRetryTask?.cancel()
        activeChatRetryTask = nil
        immediateReconnectRequested = false
        wakeFromBackoffRequested = false
        cancelSilentDisconnectTimer()
        backoffSleepTask?.cancel()
        backoffSleepTask = nil
        receiveTask?.cancel()
        receiveTask = nil
        activeTransport?.close()
        activeTransport = nil
    }

    private func cancelSilentDisconnectTimer() {
        silentDisconnectTask?.cancel()
        silentDisconnectTask = nil
        silentDisconnectPending = false
    }

    private func startSilentDisconnectTimerIfNeeded(
        generation: UInt64,
        reason: String?,
        continuation: AsyncStream<HappyClawSocketFrame>.Continuation
    ) {
        guard !silentDisconnectPending else { return }
        silentDisconnectPending = true
        let sleepGrace = silentGraceSleepHandler
        silentDisconnectTask = Task {
            do {
                try await sleepGrace(Self.rolloutSilentDisconnectGrace)
            } catch {
                return
            }
            self.fireSilentDisconnectIfPending(
                generation: generation,
                reason: reason,
                continuation: continuation
            )
        }
    }

    private func fireSilentDisconnectIfPending(
        generation: UInt64,
        reason: String?,
        continuation: AsyncStream<HappyClawSocketFrame>.Continuation
    ) {
        guard !Task.isCancelled, !isStopped, generation == connectionGeneration,
              !isTransportConnected, silentDisconnectPending else { return }
        silentDisconnectPending = false
        silentDisconnectTask = nil
        continuation.yield(HappyClawSocketFrame(event: .disconnected(reason: reason, closeCode: Self.goingAwayCloseCode)))
    }

    /// How long a connection must have stayed open for the next reconnect to start again from 1 s.
    static let healthyConnectionDuration: Duration = .seconds(10)

    static func shouldResetBackoff(aliveFor duration: Duration) -> Bool {
        duration >= healthyConnectionDuration
    }

    static func nextBackoffSeconds(after current: UInt64) -> UInt64 {
        min(current * 2, maxBackoffSeconds)
    }

    /// 按 D9 在基准退避的 50%～100% 内采样，不让大量客户端同时重连。
    static func jitteredBackoffDelay(
        baseSeconds: UInt64,
        sampleMilliseconds: (ClosedRange<Int64>) -> Int64 = { Int64.random(in: $0) }
    ) -> Duration {
        let ceiling = Int64(min(baseSeconds, maxBackoffSeconds)) * 1_000
        return .milliseconds(sampleMilliseconds((ceiling / 2)...ceiling))
    }

    private func connectLoop(
        generation: UInt64,
        continuation: AsyncStream<HappyClawSocketFrame>.Continuation
    ) async {
        var backoffSeconds: UInt64 = 1

        while !Task.isCancelled && !isStopped && generation == connectionGeneration {
            let resuming = lastReceivedSeq > 0
            let openingChat = activeChatJid
            guard let wsURL = makeWebSocketURL() else {
                continuation.yield(HappyClawSocketFrame(event: .disconnected(reason: "无效的 WebSocket 地址")))
                break
            }

            var request = URLRequest(url: wsURL)
            request.httpShouldHandleCookies = false
            request.networkServiceType = .responsiveData
            request.timeoutInterval = 20
            HappyClawAPIClient.applyAuthHeader(token: sessionToken, to: &request)
            request.setValue(HCUserAgent.value, forHTTPHeaderField: "User-Agent")

            let transport = transportFactory(request)
            transportGeneration &+= 1
            activeTransport = transport

            var openedAt: ContinuousClock.Instant?
            var disconnectError: (any Error)?
            do {
                try await transport.open()
                openedAt = .now
                guard !Task.isCancelled && !isStopped && generation == connectionGeneration else {
                    transport.close()
                    break
                }
                if immediateReconnectRequested { throw URLError(.cancelled) }
                hasOpenedBefore = true
                cancelSilentDisconnectTimer()
                isTransportConnected = true
                // Only `openingChat` rode on the connect URL query; if `activeChatJid` changed while `open()`
                // was suspended, record `openingChat` as delivered and send a failure-aware correction.
                sentActiveChatJid = openingChat
                hasSentActiveChatOnCurrentConnection = true
                immediateReconnectRequested = false
                if openingChat != activeChatJid {
                    await deliverActiveChatWithRetry(desired: activeChatJid, connectionGen: generation)
                }
                continuation.yield(HappyClawSocketFrame(event: .connected(resuming: resuming)))

                let pingTask = Task {
                    while !Task.isCancelled {
                        try? await Task.sleep(nanoseconds: 20_000_000_000)
                        if Task.isCancelled { break }
                        do {
                            try await transport.sendPing()
                        } catch {
                            transport.close()
                            break
                        }
                    }
                }
                defer { pingTask.cancel() }

                // `EventFrameSequence` checks task cancellation before calling `receive()` and
                // relies on `disconnect()` / `resume()` invoking `transport.close()` to unblock
                // any in-flight `receive()` with a thrown error; the post-receive guard drops
                // any frame delivered concurrently with shutdown.
                for try await message in transport.frames {
                    guard !Task.isCancelled && !isStopped && generation == connectionGeneration else { break }
                    let rawText: String?
                    switch message {
                    case let .text(text):
                        rawText = text
                    case let .data(data):
                        rawText = String(data: data, encoding: .utf8)
                    }
                    if let rawText {
                        let cursor = Self.advanceCursor(lastReceivedSeq, streamId: lastStreamId, with: rawText)
                        lastReceivedSeq = cursor.seq
                        lastStreamId = cursor.streamId
                        if let parsed = Self.parseFrame(rawText) {
                            var event = parsed
                            if cursor.regressed, case let .resumed(replayed, _) = parsed {
                                event = .resumed(replayed: replayed, gap: true)
                            }
                            continuation.yield(Self.makeFrame(event: event, raw: rawText, streamId: cursor.streamId))
                        } else if let ignored = Self.makeIgnoredSequencedFrame(raw: rawText, streamId: cursor.streamId) {
                            continuation.yield(ignored)
                        }
                    }
                }
            } catch {
                disconnectError = error
            }

            // Capture peer close code before closing locally so client-initiated teardown never
            // masks or fabricates a server 1001/1008/4001 close code.
            let peerCloseCode = transport.closeCode
            transport.close()
            if generation == connectionGeneration {
                activeTransport = nil
                isTransportConnected = false
                hasSentActiveChatOnCurrentConnection = false
                sentActiveChatJid = nil
                activeChatRetryTask?.cancel()
                activeChatRetryTask = nil
            }

            guard !isStopped && !Task.isCancelled && generation == connectionGeneration else {
                cancelSilentDisconnectTimer()
                break
            }

            let survivedHealthy = openedAt.map { Self.shouldResetBackoff(aliveFor: $0.duration(to: .now)) } ?? false
            if survivedHealthy { consecutiveRolloutFastReconnects = 0 }

            let disconnectReason = disconnectError?.localizedDescription
            if Self.isAuthFailureCloseCode(peerCloseCode) {
                cancelSilentDisconnectTimer()
                continuation.yield(HappyClawSocketFrame(event: .disconnected(reason: disconnectReason, closeCode: peerCloseCode)))
                isStopped = true
                break
            }

            if peerCloseCode == Self.goingAwayCloseCode && hasOpenedBefore && !immediateReconnectRequested
                && openedAt != nil && consecutiveRolloutFastReconnects < Self.maxConsecutiveRolloutFastReconnects {
                // Blue-green graceful handover: fast jittered reconnect with a 1.5s silent grace
                // window so healthy slot cutovers never flash a disconnected banner, bounded to
                // `maxConsecutiveRolloutFastReconnects` so a stuck 1001 proxy falls back to backoff.
                consecutiveRolloutFastReconnects += 1
                startSilentDisconnectTimerIfNeeded(
                    generation: generation,
                    reason: disconnectReason,
                    continuation: continuation
                )
                backoffSeconds = 1
                backoffResetRequested = false
                if await sleepFastReconnect(Self.rolloutReconnectDelay()) {
                    consecutiveRolloutFastReconnects = 0
                }
                continue
            }

            if disconnectError != nil || peerCloseCode != nil {
                // On a non-1001 failure (or exhausted 1001 budget), end any pending silent grace
                // timer and surface `.disconnected` immediately so real outages aren't hidden.
                cancelSilentDisconnectTimer()
                continuation.yield(HappyClawSocketFrame(event: .disconnected(reason: disconnectReason, closeCode: peerCloseCode)))
            }

            if immediateReconnectRequested {
                immediateReconnectRequested = false
                consecutiveRolloutFastReconnects = 0
                continue
            }
            // Only a connection that stayed up counts as healthy: one that delivers a frame and then
            // drops (a server or proxy that accepts and closes at once) keeps exponential backoff
            // (1, 2, 4, 8, 16 seconds) instead of hammering the server every second.
            if survivedHealthy { backoffSeconds = 1 }
            if backoffResetRequested {
                backoffResetRequested = false
                backoffSeconds = 1
                consecutiveRolloutFastReconnects = 0
            }
            let delay = backoffSeconds
            backoffSeconds = Self.nextBackoffSeconds(after: backoffSeconds)
            if await sleepBackoff(delay) {
                // `resume()` cut the sleep short: connect now and start over from 1 s.
                backoffSeconds = 1
                consecutiveRolloutFastReconnects = 0
            }
        }

        cancelSilentDisconnectTimer()
        continuation.finish()
    }

    /// Sleeps out one backoff in a task `resume()` can cancel. Returns true when `resume()`
    /// woke it; a cancellation of the connect loop itself still ends the sleep, and the loop
    /// condition then stops.
    private func sleepBackoff(_ seconds: UInt64) async -> Bool {
        let handler = sleepHandler
        return await runCancellableReconnectSleep { try await handler(seconds) }
    }

    private func sleepFastReconnect(_ duration: Duration) async -> Bool {
        let handler = fastReconnectSleepHandler
        return await runCancellableReconnectSleep { try await handler(duration) }
    }

    private func runCancellableReconnectSleep(
        _ operation: @escaping @Sendable () async throws -> Void
    ) async -> Bool {
        let sleeper = Task { try await operation() }
        backoffSleepTask = sleeper
        await withTaskCancellationHandler {
            _ = try? await sleeper.value
        } onCancel: {
            sleeper.cancel()
        }
        if backoffSleepTask == sleeper { backoffSleepTask = nil }
        let woken = wakeFromBackoffRequested
        wakeFromBackoffRequested = false
        return woken
    }
}
