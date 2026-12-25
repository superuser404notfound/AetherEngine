import Foundation

/// #551: what a warm did, in the words a host can act on.
public struct SourcePrewarmReport: Sendable, Equatable {
    /// Bytes now held for this source. Zero means nothing was retained, and `declined` says why.
    public let retainedBytes: Int
    /// The source's total size, once the origin has stated it.
    public let contentLength: Int64?
    /// How many of `retainedBytes` sit at the start position the warm was given. Zero without one, and
    /// where the container's index did not say where that position is.
    public let startPositionBytes: Int
    /// Why no bytes were retained, in one sentence, or nil when they were. A host can log it; the
    /// engine logs it either way.
    public let declined: String?

    public var isWarm: Bool { retainedBytes > 0 }
}

/// #551: fetches the bytes a cold open would have to fetch, for a source the engine is not playing.
///
/// Deliberately not a second `Demuxer`. It issues one ranged GET from byte zero, and a second one
/// for the trailing object only where the head says a cold open would go looking for it
/// (`SourcePrewarmPlan`). Everything else about a source is learned by the session that opens it.
///
/// It is a speculative path by construction, so it follows the rule the other speculative paths
/// follow: it takes an origin slot only if one is free right now, and it never queues for one
/// (#377). A prewarm that would have to wait for the playing session's uplink is a prewarm that has
/// stopped helping.
enum SourcePrewarmFetcher {

    /// The trailing object is asked for as an explicit range, not as `bytes=-n`. The head response
    /// has already stated the total by then, so the suffix form is not needed, and an explicit
    /// range is served by origins that decline suffixes (#281 measured a whole class of them).
    static let tailBytes = 64 * 1024

    static let defaultByteBudget = 8 * 1024 * 1024
    static let earlySeekHeadThresholdBytes = 64 * 1024

    /// Rebuilt when `EngineNetwork.proxyConfigurations` changes (AE#1196). A pool of its own: the
    /// reader's chunk session allows two connections per host for every playing reader's detour and
    /// tail fetches, and a warm's head with its early tail would take both.
    private static let session = EngineNetwork.SharedSession {
        URLSession(
            configuration: AVIOReader.makeSessionConfig(),
            delegate: EngineTLS.sessionDelegate,
            delegateQueue: AVIOReader.makePlaybackDelegateQueue())
    }

    /// One warm at a time, process-wide.
    ///
    /// The origin slot a warm takes is held for its whole body, not just for the round trip, so a
    /// host warming three items ahead would otherwise hold three slots through three multi-second
    /// transfers while a session is playing.
    ///
    /// Queued and not declined, which looks like a contradiction of the rule this path follows
    /// everywhere else and is not: waiting here costs the origin nothing, because a queued warm
    /// holds no slot and has issued no request. What must never queue is a REQUEST against the
    /// origin, and that rule is untouched below.
    private static let queue = WarmQueue()

    static func warm(url: URL,
                     extraHeaders: [String: String],
                     byteBudget: Int,
                     startPosition: Double? = nil,
                     vodSegmentDuration: Double? = nil,
                     into store: SourcePrewarmStore = .shared) async -> SourcePrewarmReport {
        let budget = max(0, byteBudget)
        guard budget > 0 else { return decline(url, "byte budget is zero") }
        // The same early-out the tail prefetch takes: on an origin metered down to one request at a
        // time, a speculative request is a slot the playing session needs.
        guard !OriginRequestBudget.shared.requiresSerialRequests(url) else {
            return decline(url, "this origin is down to one request at a time (#377)")
        }
        await queue.acquire()
        defer { Task { await queue.release() } }
        // One session for the whole warm, head and tail, kept valid until both requests are made.
        let lease = Self.session.lease()
        defer { withExtendedLifetime(lease) {} }
        let session = lease.session

        let inFlightHandle = InFlightPrewarm(requestHeaders: extraHeaders)
        let earlyTail = inFlightHandle.earlyTail
        store.registerInFlight(inFlightHandle, for: url)
        defer {
            store.unregisterInFlight(inFlightHandle, for: url)
            inFlightHandle.finish()
            earlyTail.cancel()
        }

        let head: RangeFetch.Result
        do {
            head = try await RangeFetch.run(
                url: url,
                extraHeaders: extraHeaders,
                requestedStart: 0,
                requestedLength: budget,
                label: "prewarm head",
                session: session,
                inFlightHandle: inFlightHandle,
                earlyHeadThreshold: Self.earlySeekHeadThresholdBytes,
                onEarlyHead: { prefix, total, respondedURL in
                    let resolvedTarget = respondedURL ?? url
                    guard !OriginRequestBudget.shared.requiresSerialRequests(resolvedTarget),
                          !OriginRequestBudget.shared.isPaced(resolvedTarget),
                          SourcePrewarmPlan.isMatroska(prefix),
                          let start = SourcePrewarmPlan.firstTrailingObject(head: prefix, headEnd: Int64(budget)),
                          start < total,
                          total - start <= SourcePrewarmPlan.maxTrailingSpanBytes else { return }
                    let length = Int(clamping: total - start)
                    guard length > 0 else { return }
                    let tailHeaders = RedirectHeaderPolicy.headersToReplay(
                        extraHeaders: extraHeaders, originalURL: url, redirectURL: resolvedTarget)
                    earlyTail.startIfNeeded {
                        Task {
                            await fetchTail(url: resolvedTarget, extraHeaders: tailHeaders, source: url,
                                            start: start, length: length, session: session)
                        }
                    }
                }
            )
        } catch let error as PrewarmDecline {
            if inFlightHandle.wasAdopted {
                return decline(url, "adopted in flight")
            }
            return decline(url, error.reason)
        } catch {
            if inFlightHandle.wasAdopted {
                return decline(url, "adopted in flight")
            }
            return decline(url, "cancelled")
        }
        guard head.range.start == 0 else {
            return decline(url, "the origin answered from \(head.range.start) instead of byte zero")
        }
        if Task.isCancelled || inFlightHandle.wasAdopted {
            return decline(url, inFlightHandle.wasAdopted ? "adopted in flight" : "cancelled")
        }

        // The tail rides the target the head just resolved, headers filtered the way a redirect
        // would filter them: re-entering through the source URL would pay the same 302 a second
        // time, which on the reporting origin in AE#551 round 2 was 800 ms of pure redirect.
        let tailURL = head.respondedURL ?? url
        let tailHeaders = RedirectHeaderPolicy.headersToReplay(
            extraHeaders: extraHeaders, originalURL: url, redirectURL: tailURL)
        var tail: ResidentSpan?
        if let earlyTask = earlyTail.activeTask() {
            tail = await withTaskCancellationHandler {
                await earlyTask.value
            } onCancel: {
                earlyTail.cancel()
            }
        }
        // The early tail only tries for an origin slot while the head holds one, so it can come back
        // empty. The head has let its slot go by now: ask the sequential way once more.
        if tail == nil, !earlyTail.isCancelled, !Task.isCancelled {
            switch SourcePrewarmPlan.trailing(head: head.body, total: head.total) {
            case .none:
                break
            case .suffix where head.total > Int64(head.body.count) + Int64(tailBytes):
                tail = await fetchTail(url: tailURL, extraHeaders: tailHeaders, source: url,
                                       start: head.total - Int64(tailBytes), length: tailBytes,
                                       session: session)
            case .suffix:
                break
            case .range(let start):
                let length = Int(clamping: head.total - start)
                if length > 0 {
                    tail = await fetchTail(url: tailURL, extraHeaders: tailHeaders, source: url,
                                           start: start, length: length, session: session)
                }
            }
        }
        if Task.isCancelled {
            return decline(url, "cancelled")
        }

        let warmed = PrewarmedSource(head: ResidentSpan(start: 0, data: head.body),
                                     tail: tail,
                                     contentLength: head.total,
                                     requestHeaders: extraHeaders,
                                     resolvedURL: head.respondedURL,
                                     contentType: head.contentType)
        switch store.commitCompleted(warmed, replacing: inFlightHandle, for: url) {
        case .stored:
            break
        case .adoptedInFlight:
            return decline(url, "adopted in flight")
        case .exceedsCap:
            return decline(url, "\(warmed.byteCount) bytes exceed the prewarm store's cap")
        }
        EngineLog.emit(
            "[SourcePrewarm] warmed \(url.lastPathComponent): head=\(head.body.count)B "
            + "tail=\(tail?.data.count ?? 0)B at \(tail.map { String($0.start) } ?? "-") "
            + "of \(head.total)B"
            + (warmed.resolvedURL.map { ", resolved to host=\($0.host ?? "?")" } ?? "")
            + " (#551)",
            category: .demux)
        // After the commit on purpose: a load that arrives while this one is still running finds the
        // head and the tail in the store.
        var startBytes = 0
        if let startPosition, startPosition > 0 {
            startBytes = await warmStart(at: startPosition, vodSegmentDuration: vodSegmentDuration,
                                         of: warmed, source: url, target: tailURL, headers: tailHeaders,
                                         byteBudget: budget, session: session, store: store)
            if Task.isCancelled {
                store.discard(warmID: warmed.warmID, for: url)
                return decline(url, "cancelled")
            }
        }
        return SourcePrewarmReport(retainedBytes: warmed.byteCount + startBytes,
                                   contentLength: head.total,
                                   startPositionBytes: startBytes,
                                   declined: nil)
    }

    /// Fetches the bytes a load at `startPosition` reads first. Returns how many were stored.
    private static func warmStart(at startPosition: Double, vodSegmentDuration: Double?,
                                  of warmed: PrewarmedSource, source: URL, target: URL,
                                  headers: [String: String], byteBudget: Int,
                                  session: URLSession, store: SourcePrewarmStore) async -> Int {
        let name = source.lastPathComponent
        let located = await BlockingWork.detached(priority: .utility) {
            SourcePrewarmStartPoint.locate(head: warmed.head.data, tail: warmed.tail,
                                           total: warmed.contentLength, startPosition: startPosition,
                                           vodSegmentDuration: vodSegmentDuration)
        }.value
        guard let located else {
            EngineLog.emit("[SourcePrewarm] \(name): no index in the warm bytes names "
                           + "\(String(format: "%.1f", startPosition))s; the head alone is warm", category: .demux)
            return 0
        }
        // The budget counts from the picture, not from the audio in front of it. What the head already
        // holds is not fetched again.
        let end = min(located.offset + located.leadBytes + Int64(byteBudget), warmed.contentLength)
        let point = located.starting(at: max(located.offset, warmed.head.end))
        let length = Int(clamping: end - point.offset)
        guard length > 0, !Task.isCancelled else { return 0 }
        // The origin may have started refusing while the head and the tail were on the wire.
        guard !OriginRequestBudget.shared.requiresSerialRequests(target),
              !OriginRequestBudget.shared.isPaced(target) else { return 0 }
        let handle = InFlightWarmedStart(point: point)
        guard store.registerInFlightStart(handle, for: source) else { return 0 }
        let fetched = try? await RangeFetch.run(
            url: target, extraHeaders: headers, requestedStart: point.offset, requestedLength: length,
            label: "prewarm start", session: session, inFlightStart: handle)
        let span = fetched.flatMap { result in
            result.total == warmed.contentLength && point.accepts(result.body)
                ? WarmedStart(span: ResidentSpan(start: point.offset, data: result.body), positions: point.positions)
                : nil
        }
        guard store.commitStart(span, replacing: handle, for: source), let span else {
            EngineLog.emit("[SourcePrewarm] \(name): start position not retained", category: .demux)
            return 0
        }
        EngineLog.emit("[SourcePrewarm] \(name): warmed \(span.span.data.count)B at \(point.offset) for a start at "
                       + "\(String(format: "%.1f", startPosition))s", category: .demux)
        return span.span.data.count
    }

    private static func fetchTail(url: URL,
                                  extraHeaders: [String: String],
                                  source: URL,
                                  start: Int64,
                                  length: Int,
                                  session: URLSession) async -> ResidentSpan? {
        if let fetched = try? await RangeFetch.run(
            url: url, extraHeaders: extraHeaders,
            requestedStart: start, requestedLength: length,
            label: "prewarm tail", session: session),
           fetched.range.start == start {
            return ResidentSpan(start: start, data: fetched.body)
        }
        EngineLog.emit("[SourcePrewarm] trailing object not retained for \(source.lastPathComponent); "
                       + "the head alone is warm", category: .demux)
        return nil
    }

    private static func decline(_ url: URL, _ reason: String) -> SourcePrewarmReport {
        EngineLog.emit("[SourcePrewarm] \(url.lastPathComponent) not warmed: \(reason) (#551)",
                       category: .demux)
        return SourcePrewarmReport(retainedBytes: 0, contentLength: nil, startPositionBytes: 0, declined: reason)
    }
}

/// Why a warm stopped, carried out of the fetch so the report can name it.
struct PrewarmDecline: Error {
    let reason: String
}

/// One ranged GET that decides at the response header and buffers a bounded body.
///
/// The decision at the header is the load-bearing part, and #255 paid for it once already: a
/// completion handler only fires with the body in hand, so an origin that ignores `Range` and
/// answers 200 with a whole film would be downloaded in full before this code could look at the
/// status.
enum RangeFetch {

    struct Result {
        let body: Data
        let range: (start: Int64, end: Int64)
        let total: Int64
        /// The URL that actually answered, redirects followed. A warm that resolved a 302 knows the
        /// target the session would otherwise resolve again (#551 round 2).
        let respondedURL: URL?
        var contentType: String? = nil
    }

    static func run(url: URL,
                    extraHeaders: [String: String],
                    requestedStart: Int64,
                    requestedLength: Int,
                    label: String,
                    session: URLSession,
                    inFlightHandle: InFlightPrewarm? = nil,
                    inFlightStart: InFlightWarmedStart? = nil,
                    earlyHeadThreshold: Int? = nil,
                    onEarlyHead: (@Sendable (Data, Int64, URL?) -> Void)? = nil) async throws -> Result {
        guard let ticket = OriginRequestBudget.shared.tryAcquire(for: url, label: label) else {
            throw PrewarmDecline(reason: "no origin request slot free (#377)")
        }
        var request = URLRequest(engineURL: url)
        request.setValue("bytes=\(requestedStart)-\(requestedStart + Int64(requestedLength) - 1)",
                         forHTTPHeaderField: "Range")
        for (k, v) in extraHeaders { request.setValue(v, forHTTPHeaderField: k) }

        let delegate = RangeFetchDelegate(extraHeaders: extraHeaders,
                                          requestedStart: requestedStart,
                                          requestedLength: requestedLength,
                                          earlyHeadThreshold: earlyHeadThreshold,
                                          onEarlyHead: onEarlyHead)
        let task = session.dataTask(with: request)
        task.delegate = delegate
        if let inFlightHandle {
            inFlightHandle.attach(
                snapshot: { minimumBytes in
                    delegate.snapshotIfAtLeast(minimumBytes: minimumBytes)
                },
                cancel: { task.cancel() }
            )
        }

        inFlightStart?.attach(receivedBytes: { delegate.receivedBody() }, cancel: { task.cancel() })

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Result, Error>) in
                // Installed through the delegate's own lock, and it replays an outcome that has
                // already landed. `withTaskCancellationHandler` runs `onCancel` on the spot when
                // the task is ALREADY cancelled, so `task.cancel()` can reach the delegate before
                // this line: an outcome dropped there would strand this continuation for good, and
                // the origin ticket with it.
                delegate.installOutcomeHandler { outcome in
                    OriginRequestBudget.shared.release(ticket)
                    switch outcome {
                    case .body(let result): continuation.resume(returning: result)
                    case .rejected(let reason): continuation.resume(throwing: PrewarmDecline(reason: reason))
                    }
                }
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
    }
}

/// Coordinates an overlapped SeekHead tail fetch launched mid-head-transfer.
final class EarlyTailState: @unchecked Sendable {
    private let lock = NSLock()
    private var task: Task<ResidentSpan?, Never>?
    private var cancelled = false

    var isCancelled: Bool {
        lock.lock(); defer { lock.unlock() }
        return cancelled
    }

    func startIfNeeded(_ factory: () -> Task<ResidentSpan?, Never>) {
        lock.lock()
        guard !cancelled, task == nil else {
            lock.unlock()
            return
        }
        task = factory()
        lock.unlock()
    }

    func activeTask() -> Task<ResidentSpan?, Never>? {
        lock.lock(); defer { lock.unlock() }
        return cancelled ? nil : task
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let t = task
        task = nil
        lock.unlock()
        t?.cancel()
    }
}

private final class RangeFetchDelegate: EngineTLS.TaskDelegate, URLSessionDataDelegate, @unchecked Sendable {
    enum Outcome {
        case body(RangeFetch.Result)
        case rejected(String)
    }

    private let requestedStart: Int64
    private let requestedLength: Int
    private let earlyHeadThreshold: Int?
    private let onEarlyHead: (@Sendable (Data, Int64, URL?) -> Void)?
    private var earlyHeadFired = false

    /// Guards `buffer`, `contentRange`, `respondedURL`, and `contentType` so an arriving
    /// `AVIOReader.open()` can safely snapshot an in-flight head transfer from the demux thread.
    private let dataLock = NSLock()
    private var buffer = Data()
    private var contentRange: (start: Int64, end: Int64, total: Int64)?
    private var rejection: String?
    private var respondedURL: URL?
    private var contentType: String?

    private let outcomeHandoff = OneShotOutcomeHandoff<Outcome>()

    init(extraHeaders: [String: String],
         requestedStart: Int64,
         requestedLength: Int,
         earlyHeadThreshold: Int? = nil,
         onEarlyHead: (@Sendable (Data, Int64, URL?) -> Void)? = nil) {
        self.requestedStart = requestedStart
        self.requestedLength = requestedLength
        self.earlyHeadThreshold = earlyHeadThreshold
        self.onEarlyHead = onEarlyHead
        super.init(extraHeaders: extraHeaders, recordsOriginRedirect: true)
    }

    /// Snapshots `[0, receivedBytes)` when `requestedStart == 0`, headers have landed, and at least
    /// `minimumBytes` have arrived. Thread-safe against `URLSessionDataDelegate` callbacks.
    func snapshotIfAtLeast(minimumBytes: Int) -> PrewarmedSource? {
        guard requestedStart == 0 else { return nil }
        dataLock.lock()
        defer { dataLock.unlock() }
        guard rejection == nil,
              let range = contentRange,
              range.start == 0,
              range.total > 0,
              buffer.count >= minimumBytes else {
            return nil
        }
        return PrewarmedSource(
            head: ResidentSpan(start: 0, data: Data(buffer)),
            tail: nil,
            contentLength: range.total,
            requestHeaders: extraHeaders,
            resolvedURL: respondedURL,
            contentType: contentType)
    }

    /// What has arrived of an accepted range, for a load that takes a start span mid-transfer.
    func receivedBody() -> Data? {
        dataLock.lock()
        defer { dataLock.unlock() }
        guard rejection == nil, contentRange != nil else { return nil }
        return Data(buffer)
    }

    /// Install the handler, and fire it at once if the outcome has already landed. Called exactly
    /// once per fetch, and the handler runs exactly once whichever side won.
    func installOutcomeHandler(_ handler: @escaping (Outcome) -> Void) {
        outcomeHandoff.install(handler)
    }

    private func setRejection(_ reason: String) {
        dataLock.lock()
        rejection = reason
        dataLock.unlock()
    }

    func urlSession(_ session: URLSession,
                    dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse else {
            setRejection("no HTTP response")
            completionHandler(.cancel)
            return
        }
        guard http.statusCode == 206 else {
            setRejection(http.statusCode == 200
                ? "status=200: this origin ignores Range and would have sent the whole source"
                : "status=\(http.statusCode)")
            if http.statusCode == 429 || http.statusCode == 503 || http.statusCode == 509 {
                OriginRequestBudget.shared.noteRefusal(for: http.url ?? dataTask.originalRequest?.url ?? URL(string: "http://invalid")!,
                                                       status: http.statusCode)
            }
            completionHandler(.cancel)
            return
        }
        guard let value = http.value(forHTTPHeaderField: "Content-Range"),
              let parsed = Self.parseContentRange(value) else {
            setRejection("Content-Range: \(http.value(forHTTPHeaderField: "Content-Range") ?? "absent")")
            completionHandler(.cancel)
            return
        }
        // The served range has to be the one that was asked for, or the part of it the source has.
        // A 206 that starts elsewhere would put every later offset in the span at the wrong place,
        // and a 206 WIDER than the request is the same runaway download the 200 check above exists
        // to stop: an edge that rounds a range up to its own chunk boundary would otherwise be
        // buffered in full before anything could look at the size. This is the check the engine's
        // suffix prefetch already makes (`AVIOReader.suffixRangeStart`), which was built without.
        let servedLength = parsed.end - parsed.start + 1
        guard parsed.start == requestedStart, servedLength <= Int64(requestedLength) else {
            setRejection("Content-Range: \(value) is not the bytes=\(requestedStart)-"
                + "\(requestedStart + Int64(requestedLength) - 1) that was asked for")
            completionHandler(.cancel)
            return
        }
        let reserveBytes = Int(min(servedLength, Int64(AVIOReader.maxBodyReserve)))
        dataLock.lock()
        contentRange = parsed
        // `http.url` is the URL that answered, redirects followed, which is the one a later load
        // should start at instead of resolving the chain again (#551 round 2).
        respondedURL = http.url
        contentType = http.value(forHTTPHeaderField: "Content-Type")
        if reserveBytes > 0 { buffer.reserveCapacity(reserveBytes) }
        dataLock.unlock()
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        var earlyPayload: (prefix: Data, total: Int64, respondedURL: URL?)?
        dataLock.lock()
        if let range = contentRange {
            let expected = Int(range.end - range.start + 1)
            if buffer.count < expected {
                // Clamped rather than appended whole: an origin that over-delivers its own promise
                // would otherwise grow the buffer past it and then be reported as a SHORT body,
                // which is the one sentence a reporter would paste.
                buffer.append(data.prefix(expected - buffer.count))
            }
            if !earlyHeadFired,
               let threshold = earlyHeadThreshold,
               onEarlyHead != nil,
               buffer.count >= threshold {
                earlyHeadFired = true
                earlyPayload = (Data(buffer.prefix(threshold)), range.total, respondedURL)
            }
        }
        dataLock.unlock()
        if let earlyPayload {
            onEarlyHead?(earlyPayload.prefix, earlyPayload.total, earlyPayload.respondedURL)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        outcomeHandoff.deliver(outcome(error: error))
    }

    private func outcome(error: Error?) -> Outcome {
        dataLock.lock()
        let rej = rejection
        let range = contentRange
        let body = buffer
        let resolved = respondedURL
        let type = contentType
        dataLock.unlock()
        if let rej { return .rejected(rej) }
        if let error { return .rejected("transport: \(error.localizedDescription)") }
        guard let range else { return .rejected("no usable response header") }
        let expected = Int(range.end - range.start + 1)
        // A short body would put later offsets at the wrong place in the span. This is an
        // optimisation, and a wrong optimisation is worse than none, so a partial delivery is
        // dropped rather than trimmed.
        guard body.count == expected else {
            return .rejected("short body: \(body.count)B of \(expected)B")
        }
        return .body(RangeFetch.Result(body: body,
                                       range: (start: range.start, end: range.end),
                                       total: range.total,
                                       respondedURL: resolved,
                                       contentType: type))
    }

    /// `bytes <start>-<end>/<total>`. A `*` total is a range the origin will not size, which is
    /// exactly the case a prewarm cannot adopt later, so it is rejected here rather than stored.
    static func parseContentRange(_ value: String) -> (start: Int64, end: Int64, total: Int64)? {
        guard let range = ContentRange(value), let total = range.total else { return nil }
        return (range.start, range.end, total)
    }
}


/// Serialises warms without holding anything while a caller waits its turn (#551).
///
/// An actor rather than a lock because the wait has to suspend rather than block: a warm runs on
/// whatever task the host gave it, and blocking that thread is the one thing a library must not do
/// to its host.
actor WarmQueue {
    private var busy = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func acquire() async {
        guard busy else {
            busy = true
            return
        }
        await withCheckedContinuation { waiting.append($0) }
    }

    func release() {
        guard !waiting.isEmpty else {
            busy = false
            return
        }
        waiting.removeFirst().resume()
    }
}
