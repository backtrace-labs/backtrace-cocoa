import Foundation

/// Bounded, memory-resident metric admission, scheduling and retries.
struct BacktraceMetricRecord {
    enum Kind: String, CaseIterable { case summed, unique }
    let kind: Kind
    let name: String
    let timestamp: Int64
    let attributes: [String: String]
    let bytes: Int

    init?(kind: Kind, name: String, timestamp: Int64, attributes: [String: String]) {
        guard !name.isEmpty, name.utf16.count <= 128,
            !name.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 }),
            attributes.count <= 256,
            let encoded = try? JSONSerialization.data(withJSONObject: attributes),
            encoded.count <= 256 * 1024
        else { return nil }
        if kind == .unique && (attributes[name]?.isEmpty ?? true) { return nil }
        self.kind = kind
        self.name = name
        self.timestamp = timestamp
        self.attributes = attributes
        self.bytes = encoded.count + name.utf8.count * 6 + 128
    }
}

enum BacktraceMetricsOutcome {
    case accepted
    case retryable(retryAfter: TimeInterval?)
    case permanentFailure
    case cancelled
}

final class BacktraceMetricsEngine {
    typealias Record = BacktraceMetricRecord
    typealias Transport = (Record.Kind, [Record], @escaping (BacktraceMetricsOutcome) -> Void) -> (() -> Void)
    struct Configuration {
        var maximumRecords = 350
        var maximumBytes = 4 * 1024 * 1024
        var maximumBatchBytes = 512 * 1024
        var maximumBatchRecords = 128
        var interval: TimeInterval = 1800
        var retryBase: TimeInterval = 10
        var retryLimit = 3
        var requestTimeout: TimeInterval = 60
    }
    struct Snapshot {
        let retainedRecords: Int
        let retainedBytes: Int
        let pendingSummed: [Record]
        let unique: [Record]
        let droppedRecords: UInt64
        let failedBatches: UInt64
        let acceptedBatches: UInt64
        let stopped: Bool
    }
    private struct Flight {
        let batchID: UUID
        let records: [Record]
        var attempt = 0
        var requestID: UUID?
        var deadline: TimeInterval = 0
        var retryAt: TimeInterval = 0
        var cancel: (() -> Void)?
    }
    private struct Action {
        let kind: Record.Kind
        let batchID: UUID
        let requestID: UUID
        let records: [Record]
    }

    private let lock = NSLock()
    private let queue: DispatchQueue
    private let configuration: Configuration
    private let transport: Transport
    private let clock: () -> TimeInterval
    private let jitter: () -> Double
    private let automaticScheduling: Bool
    private var timer: DispatchSourceTimer?
    private var started = false
    private var stopped = false
    private var nextInterval: TimeInterval = 0
    private var summed = [Record]()
    private struct Identifier: Hashable {
        let name: String
        let value: String
    }
    private var uniques = [Identifier: Record]()
    private var uniquePending = [Record]()
    private var flights = [Record.Kind: Flight]()
    // Server throttling belongs to an endpoint, not to one disposable batch.
    // Retiring a flight must not let a later batch or unique heartbeat bypass it.
    private var embargoUntil = [Record.Kind: TimeInterval]()
    // A unique record is retained once, even while an immutable send snapshot refers to it.
    // Summed records remain accounted for until acknowledged/lost.
    private var retainedBytes = 0
    private var retainedRecords = 0
    private var dropped: UInt64 = 0
    private var failures: UInt64 = 0
    private var accepted: UInt64 = 0
    private var forceSend = false
    private var resendUnique = false
    private var wakeScheduled = false
    private var continuing = Set<Record.Kind>()

    init(
        configuration: Configuration, automaticScheduling: Bool = true,
        senderQueue: DispatchQueue? = nil,
        clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        jitter: @escaping () -> Double = { Double.random(in: 0...1) },
        transport: @escaping Transport
    ) {
        var c = configuration
        c.maximumRecords = min(10000, max(2, c.maximumRecords))
        c.maximumBytes = min(16 * 1024 * 1024, max(1024, c.maximumBytes))
        c.maximumBatchBytes = min(c.maximumBytes, max(512, c.maximumBatchBytes))
        c.maximumBatchRecords = min(c.maximumRecords, max(1, c.maximumBatchRecords))
        c.interval = c.interval.isFinite ? min(86400, max(0, c.interval)) : 1800
        c.retryBase = c.retryBase.isFinite ? min(120, max(0.1, c.retryBase)) : 10
        c.retryLimit = min(100, max(0, c.retryLimit))
        c.requestTimeout = c.requestTimeout.isFinite ? min(600, max(0.1, c.requestTimeout)) : 60
        self.queue = senderQueue ?? DispatchQueue(label: "io.backtrace.metrics", qos: .utility)
        self.configuration = c
        self.automaticScheduling = automaticScheduling
        self.transport = transport
        self.clock = clock
        self.jitter = jitter
    }

    deinit { timer?.cancel() }

    @discardableResult
    func add(_ record: Record) -> Bool {
        lock.lock()
        let identifier = record.attributes[record.name].map { Identifier(name: record.name, value: $0) }
        if stopped || retainedRecords >= configuration.maximumRecords || record.bytes > configuration.maximumBatchBytes
            || retainedBytes > configuration.maximumBytes - record.bytes
            || (record.kind == .unique && identifier.flatMap { uniques[$0] } != nil)
        {
            dropped &+= 1
            lock.unlock()
            return false
        }
        retainedRecords += 1
        retainedBytes += record.bytes
        if record.kind == .summed {
            summed.append(record)
        } else if let identifier = identifier {
            uniques[identifier] = record
            uniquePending.append(record)
        }
        let threshold = retainedRecords >= configuration.maximumRecords
        if threshold {
            forceSend = true
            if started { scheduleTickLocked() }
        }
        lock.unlock()
        return true
    }

    func start() {
        lock.lock()
        guard !started, !stopped else {
            lock.unlock()
            return
        }
        started = true
        forceSend = true  // Exactly one startup opportunity, not a new session.
        nextInterval = clock() + configuration.interval
        if automaticScheduling {
            let source = DispatchSource.makeTimerSource(queue: queue)
            source.schedule(deadline: .now() + 1, repeating: 1)
            source.setEventHandler { [weak self] in self?.tick() }
            timer = source
            source.resume()
        }
        scheduleTickLocked()
        lock.unlock()
    }

    func requestSend() {
        lock.lock()
        guard started, !stopped else {
            lock.unlock()
            return
        }
        forceSend = true
        resendUnique = true
        scheduleTickLocked()
        lock.unlock()
    }

    // Call with lock held. A burst of send requests needs at most one queued wakeup.
    private func scheduleTickLocked() {
        guard automaticScheduling, !wakeScheduled else { return }
        wakeScheduled = true
        queue.async { [weak self] in
            guard let self = self else { return }
            self.lock.lock()
            self.wakeScheduled = false
            self.lock.unlock()
            self.tick()
        }
    }

    func shutdown() {
        lock.lock()
        stopped = true
        let source = timer
        let cancellations = flights.values.compactMap { $0.cancel }
        timer = nil
        summed.removeAll()
        uniques.removeAll()
        uniquePending.removeAll()
        flights.removeAll()
        embargoUntil.removeAll()
        retainedRecords = 0
        retainedBytes = 0
        lock.unlock()
        // No synchronous queue/main-thread/transport completion callback can resurrect a stopped generation.
        source?.cancel()
        cancellations.forEach { $0() }
    }

    private func uniqueSnapshot() -> [Record] {
        uniques.sorted { ($0.key.name, $0.key.value) < ($1.key.name, $1.key.value) }.map(\.value)
    }

    func snapshot() -> Snapshot {
        lock.lock()
        defer { lock.unlock() }
        return Snapshot(
            retainedRecords: retainedRecords, retainedBytes: retainedBytes,
            pendingSummed: summed, unique: uniqueSnapshot(),
            droppedRecords: dropped, failedBatches: failures, acceptedBatches: accepted, stopped: stopped)
    }

    func clearPendingSummedEvents() {
        lock.lock()
        defer { lock.unlock() }
        for record in summed {
            retainedBytes -= record.bytes
            retainedRecords -= 1
        }
        summed.removeAll()
    }

    // Tests drive the same scheduler with a monotonic injected clock. In the SDK,
    // this is called only by the private serial DispatchQueue.
    func tick() {
        let now = clock()
        guard now.isFinite else { return }
        var actions = [Action]()
        var cancellations = [() -> Void]()
        lock.lock()
        guard started, !stopped else {
            lock.unlock()
            return
        }
        let intervalDue = configuration.interval > 0 && now >= nextInterval
        if intervalDue { nextInterval = now + configuration.interval }
        let sendNew = forceSend || intervalDue
        forceSend = false
        // Refresh all registrations, including new values.
        // Never reset the cursor between chunks of a heartbeat or earlier values could starve later ones.
        if (intervalDue || resendUnique) && !continuing.contains(.unique) && flights[.unique] == nil {
            uniquePending = uniqueSnapshot()
        }
        resendUnique = false
        for kind in Record.Kind.allCases {
            var sendKind = sendNew || continuing.contains(kind)
            if let deadline = embargoUntil[kind] {
                guard now >= deadline else { continue }
                embargoUntil.removeValue(forKey: kind)
                // A forced drain may have been consumed while blocked,
                // including when interval sends are disabled. Resume pending work at expiry.
                sendKind = true
            }
            if var flight = flights[kind], flight.requestID != nil && now >= flight.deadline {
                if let cancel = flight.cancel { cancellations.append(cancel) }
                flight.cancel = nil
                flight.requestID = nil
                resolveFailure(kind, flight: flight, outcome: .retryable(retryAfter: nil), now: now)
                if flights[kind] == nil { sendKind = true }
            }
            if flights[kind] == nil && sendKind {
                continuing.remove(kind)
                var pending = kind == .summed ? summed : uniquePending
                var batch = [Record]()
                var bytes = 0
                for record in pending {
                    if batch.count == configuration.maximumBatchRecords
                        || bytes > configuration.maximumBatchBytes - record.bytes
                    {
                        break
                    }
                    batch.append(record)
                    bytes += record.bytes
                }
                if !batch.isEmpty {
                    pending.removeFirst(batch.count)
                    if kind == .summed { summed = pending } else { uniquePending = pending }
                    flights[kind] = Flight(batchID: UUID(), records: batch)
                }
            }
            if var flight = flights[kind], flight.requestID == nil && now >= flight.retryAt {
                flight.attempt += 1
                let requestID = UUID()
                flight.requestID = requestID
                flight.deadline = now + configuration.requestTimeout
                flights[kind] = flight
                actions.append(
                    Action(
                        kind: kind, batchID: flight.batchID,
                        requestID: requestID, records: flight.records))
            }
        }
        lock.unlock()
        cancellations.forEach { $0() }
        // Never invoke transport or application hooks while holding the state lock.
        for action in actions {
            lock.lock()
            let admitted = !stopped && flights[action.kind]?.requestID == action.requestID
            lock.unlock()
            guard admitted else { continue }
            let cancel = transport(action.kind, action.records) { [weak self] outcome in
                self?.complete(action, outcome: outcome)
            }
            lock.lock()
            if !stopped, var flight = flights[action.kind], flight.requestID == action.requestID {
                flight.cancel = cancel
                flights[action.kind] = flight
                lock.unlock()
            } else {
                lock.unlock()
                cancel()  // Shutdown or a synchronous completion won the race.
            }
        }
    }

    private func complete(_ action: Action, outcome: BacktraceMetricsOutcome) {
        let now = clock()
        lock.lock()
        guard !stopped, var flight = flights[action.kind],
            flight.batchID == action.batchID, flight.requestID == action.requestID
        else {
            lock.unlock()
            return  // Duplicate/late callback or retired generation.
        }
        flight.requestID = nil
        switch outcome {
        case .accepted:
            accepted &+= 1
            finish(action.kind, flight: flight)
        default:
            resolveFailure(action.kind, flight: flight, outcome: outcome, now: now)
        }
        let more = flights[action.kind] == nil && !(action.kind == .summed ? summed : uniquePending).isEmpty
        if more {
            continuing.insert(action.kind)
            scheduleTickLocked()
        }
        lock.unlock()
    }

    private func resolveFailure(
        _ kind: Record.Kind, flight: Flight,
        outcome: BacktraceMetricsOutcome, now: TimeInterval
    ) {
        if case .permanentFailure = outcome, kind == .unique {
            // Permanently rejected registrations must not return with every heartbeat.
            for record in flight.records {
                guard let value = record.attributes[record.name] else { continue }
                uniques.removeValue(forKey: Identifier(name: record.name, value: value))
                retainedRecords -= 1
                retainedBytes -= record.bytes
                dropped &+= 1
            }
        }
        if case .retryable(let after) = outcome, let after = after, after.isFinite, after > 0 {
            // Overflow produces an infinite deadline, which safely suppresses this endpoint,
            // instead of wrapping or shortening a server embargo.
            embargoUntil[kind] = max(embargoUntil[kind] ?? 0, now + after)
        }
        if case .retryable(let after) = outcome, flight.attempt <= configuration.retryLimit {
            var retry = flight
            retry.cancel = nil
            let random = jitter()
            let randomFraction = random.isFinite ? min(1, max(0, random)) : 0
            let exponential = configuration.retryBase * pow(2, Double(min(10, max(0, flight.attempt - 1))))
            var delay = min(120, exponential * (1 + randomFraction * 0.2))
            if let after = after, after.isFinite {
                if after > 86400 {
                    failures &+= 1
                    if kind == .summed { dropped &+= UInt64(flight.records.count) }
                    finish(kind, flight: flight)
                    return
                }
                delay = max(delay, max(0, after))
            }
            retry.retryAt = now + delay
            retry.requestID = nil
            flights[kind] = retry
        } else {
            failures &+= 1
            if kind == .summed { dropped &+= UInt64(flight.records.count) }
            finish(kind, flight: flight)
        }
    }

    private func finish(_ kind: Record.Kind, flight: Flight) {
        flights.removeValue(forKey: kind)
        if kind == .summed {
            retainedRecords -= flight.records.count
            for record in flight.records { retainedBytes -= record.bytes }
        }
    }
}
