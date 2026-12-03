import CryptoKit
import Foundation
import Security
import SQLite3

public struct QueuedActivity: Codable, Equatable, Sendable {
    public let accountID: UUID
    public let deviceID: UUID
    public let sequence: Int
    public let eventID: UUID
    public let record: ActivityRecord

    public init(accountID: UUID, deviceID: UUID, sequence: Int, eventID: UUID, record: ActivityRecord) {
        self.accountID = accountID
        self.deviceID = deviceID
        self.sequence = sequence
        self.eventID = eventID
        self.record = record
    }
}

public protocol ActivityQueueKeyStoring: Sendable {
    func loadOrCreateKey() async throws -> Data
}

public actor KeychainActivityQueueKeyStore: ActivityQueueKeyStoring {
    private let service: String
    private let account: String

    public init(service: String = "io.mosemo.app.activity-queue", account: String = "encryption-key") {
        self.service = service
        self.account = account
    }

    public func loadOrCreateKey() throws -> Data {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecSuccess, let key = result as? Data, key.count == 32 { return key }
        guard status == errSecItemNotFound else { throw MosemoAPIError.activityQueueStorageFailed }

        var key = Data(count: 32)
        guard key.withUnsafeMutableBytes({ SecRandomCopyBytes(kSecRandomDefault, 32, $0.baseAddress!) }) == errSecSuccess else {
            throw MosemoAPIError.activityQueueStorageFailed
        }
        var item = query
        item.removeValue(forKey: kSecReturnData as String)
        item.removeValue(forKey: kSecMatchLimit as String)
        item[kSecValueData as String] = key
        item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        let addStatus = SecItemAdd(item as CFDictionary, nil)
        if addStatus == errSecSuccess { return key }
        if addStatus == errSecDuplicateItem { return try loadOrCreateKey() }
        throw MosemoAPIError.activityQueueStorageFailed
    }
}

public actor EncryptedActivityQueue {
    private let database: ActivityQueueDatabase
    private let keyStore: any ActivityQueueKeyStoring
    private var batchAuthorizationID: UUID?

    public init(databaseURL: URL, keyStore: any ActivityQueueKeyStoring = KeychainActivityQueueKeyStore()) throws {
        database = try ActivityQueueDatabase(url: databaseURL)
        self.keyStore = keyStore
    }

    @discardableResult
    public func enqueue(
        accountID: UUID,
        deviceID: UUID,
        observedAt: Date,
        timezoneID: String,
        utcOffsetMinutes: Int,
        enqueuedAt: Date = .now,
        makeRecord: @Sendable (ActivityRecordMetadata) -> ActivityRecord
    ) async throws -> QueuedActivity {
        let key = try await keyStore.loadOrCreateKey()
        guard key.count == 32 else { throw MosemoAPIError.activityQueueStorageFailed }
        return try database.enqueue(accountID: accountID, deviceID: deviceID, observedAt: observedAt,
                                    timezoneID: timezoneID, utcOffsetMinutes: utcOffsetMinutes,
                                    key: key, enqueuedAt: enqueuedAt, makeRecord: makeRecord)
    }

    public func first(accountID: UUID, deviceID: UUID) async throws -> QueuedActivity? {
        let key = try await keyStore.loadOrCreateKey()
        return try database.first(accountID: accountID, deviceID: deviceID, key: key)
    }

    public func prepareBatch(accountID: UUID, deviceID: UUID, batchID: UUID, now: Date,
                             drainBacklog: Bool = false) async throws -> ActivityBatchPreparation {
        let key = try await keyStore.loadOrCreateKey()
        return try database.prepareBatch(accountID: accountID, deviceID: deviceID, batchID: batchID,
                                         now: now, drainBacklog: drainBacklog, key: key)
    }

    public func authorizeBatchAcknowledgements(_ authorizationID: UUID?) {
        batchAuthorizationID = authorizationID
    }

    public func acknowledgeBatch(batchID: UUID, accountID: UUID, deviceID: UUID, eventIDs: [UUID],
                                 authorizationID: UUID? = nil) async throws {
        let key = try await keyStore.loadOrCreateKey()
        // Recheck after the key-store suspension, immediately before the SQLite transaction.
        if let authorizationID, batchAuthorizationID != authorizationID { throw MosemoAPIError.authenticationRequired }
        try database.acknowledgeBatch(batchID: batchID, accountID: accountID, deviceID: deviceID,
                                     eventIDs: eventIDs, key: key)
    }

    /// Only call after an explicit HTTP 413 from the pre-delivery body limit.
    public func splitRejectedBatch(_ batch: ActivityBatch, newBatchID: UUID, authorizationID: UUID? = nil) async throws -> ActivityBatch {
        let key = try await keyStore.loadOrCreateKey()
        if let authorizationID, batchAuthorizationID != authorizationID { throw MosemoAPIError.authenticationRequired }
        return try database.splitRejectedBatch(batch, newBatchID: newBatchID, key: key)
    }

    /// Only call after an explicit HTTP 422 `ACTIVITY_RECORD_OUTSIDE_ACCEPTANCE_WINDOW` for `batch`.
    /// Deletes the indexed records and the pending batch; the next `prepareBatch` builds a new batchId.
    public func dropRecordsOutsideAcceptanceWindow(_ batch: ActivityBatch, indices: [Int],
                                                   authorizationID: UUID? = nil) async throws {
        let key = try await keyStore.loadOrCreateKey()
        if let authorizationID, batchAuthorizationID != authorizationID { throw MosemoAPIError.authenticationRequired }
        try database.dropRejectedRecords(batch, indices: indices, key: key)
    }

    /// Account deletion only: removes the account's records, pending batches and sequence state.
    /// Refuses while batch acknowledgements are authorized, so sending must be stopped first.
    public func deleteAccountData(accountID: UUID) throws {
        guard batchAuthorizationID == nil else { throw MosemoAPIError.activityQueueStorageFailed }
        try database.deleteAccountData(accountID: accountID)
    }

    public func count(accountID: UUID? = nil) throws -> Int {
        try database.count(accountID: accountID)
    }

    public func acknowledge(accountID: UUID, deviceID: UUID, sequence: Int, eventID: UUID) throws {
        try database.acknowledge(accountID: accountID, deviceID: deviceID, sequence: sequence, eventID: eventID)
    }
}

private final class ActivityQueueDatabase: @unchecked Sendable {
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    private let lock = NSLock()
    private var handle: OpaquePointer?

    init(url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK else {
            throw MosemoAPIError.activityQueueStorageFailed
        }
        do {
            try execute("PRAGMA busy_timeout=5000")
            try execute("BEGIN IMMEDIATE")
            try execute("""
                CREATE TABLE IF NOT EXISTS activity_queue_next (
                    account_id TEXT NOT NULL, device_id TEXT NOT NULL, next_sequence INTEGER NOT NULL,
                    PRIMARY KEY(account_id, device_id));
                CREATE TABLE IF NOT EXISTS activity_queue_records (
                    account_id TEXT NOT NULL, device_id TEXT NOT NULL, sequence INTEGER NOT NULL,
                    event_id TEXT NOT NULL, nonce BLOB NOT NULL, ciphertext BLOB NOT NULL, tag BLOB NOT NULL,
                    PRIMARY KEY(account_id, device_id, sequence), UNIQUE(account_id, device_id, event_id));
                CREATE TABLE IF NOT EXISTS activity_queue_batches (
                    account_id TEXT NOT NULL, device_id TEXT NOT NULL, batch_id TEXT NOT NULL,
                    sealed BLOB NOT NULL, PRIMARY KEY(account_id,device_id));
                """)
            let columns = try prepare("PRAGMA table_info(activity_queue_records)")
            defer { sqlite3_finalize(columns) }
            var hasEnqueuedAt = false
            while sqlite3_step(columns) == SQLITE_ROW {
                if let name = sqlite3_column_text(columns, 1), String(cString: name) == "enqueued_at" { hasEnqueuedAt = true }
            }
            if !hasEnqueuedAt {
                // Legacy raw records are immediately eligible; ciphertext/AAD are unchanged.
                try execute("ALTER TABLE activity_queue_records ADD COLUMN enqueued_at INTEGER NOT NULL DEFAULT 0")
            }
            try execute("COMMIT")
        } catch {
            try? execute("ROLLBACK")
            if let handle { sqlite3_close(handle) }
            handle = nil
            throw error
        }
    }

    deinit { if let handle { sqlite3_close(handle) } }

    func enqueue(accountID: UUID, deviceID: UUID, observedAt: Date, timezoneID: String, utcOffsetMinutes: Int,
                 key: Data, enqueuedAt: Date, makeRecord: (ActivityRecordMetadata) -> ActivityRecord) throws -> QueuedActivity {
        try locked {
            try execute("BEGIN IMMEDIATE")
            do {
                let sequence = try nextSequence(accountID: accountID, deviceID: deviceID)
                let eventID = UUID()
                let metadata = ActivityRecordMetadata(deviceRegistrationID: deviceID, eventID: eventID,
                                                      sequence: sequence, observedAt: observedAt,
                                                      timezoneID: timezoneID, utcOffsetMinutes: utcOffsetMinutes)
                let record = makeRecord(metadata)
                try QueuedActivity(accountID: accountID, deviceID: deviceID, sequence: sequence, eventID: eventID, record: record).validateMetadata()
                let encoded = try JSONEncoder().encode(record)
                let aad = Self.aad(accountID: accountID, deviceID: deviceID, sequence: sequence, eventID: eventID)
                guard let sealed = try AES.GCM.seal(encoded, using: SymmetricKey(data: key), authenticating: aad).combined,
                      sealed.count > 28 else { throw MosemoAPIError.activityQueueStorageFailed }
                let statement = try prepare("INSERT INTO activity_queue_records(account_id,device_id,sequence,event_id,nonce,ciphertext,tag,enqueued_at) VALUES(?,?,?,?,?,?,?,?)")
                defer { sqlite3_finalize(statement) }
                try bind(accountID.uuidString, statement, 1); try bind(deviceID.uuidString, statement, 2)
                try bind(sequence, statement, 3); try bind(eventID.uuidString, statement, 4)
                try bind(Data(sealed.prefix(12)), statement, 5); try bind(Data(sealed.dropFirst(12).dropLast(16)), statement, 6)
                try bind(Data(sealed.suffix(16)), statement, 7)
                try bind(Int(enqueuedAt.timeIntervalSince1970 * 1000), statement, 8); try step(statement)
                try setNextSequence(sequence + 1, accountID: accountID, deviceID: deviceID)
                try execute("COMMIT")
                return QueuedActivity(accountID: accountID, deviceID: deviceID, sequence: sequence, eventID: eventID, record: record)
            } catch {
                try? execute("ROLLBACK")
                throw error is MosemoAPIError ? error : MosemoAPIError.activityQueueStorageFailed
            }
        }
    }

    func first(accountID: UUID, deviceID: UUID, key: Data) throws -> QueuedActivity? {
        try locked { try records(accountID: accountID, deviceID: deviceID, key: key, limit: 1).first }
    }

    private func records(accountID: UUID, deviceID: UUID, key: Data, limit: Int = 201) throws -> [QueuedActivity] {
        let statement = try prepare("SELECT sequence,event_id,nonce,ciphertext,tag FROM activity_queue_records WHERE account_id=? AND device_id=? ORDER BY sequence LIMIT ?")
        defer { sqlite3_finalize(statement) }
        try bind(accountID.uuidString, statement, 1); try bind(deviceID.uuidString, statement, 2); try bind(limit, statement, 3)
        var items: [QueuedActivity] = []
        while true {
            let result = sqlite3_step(statement)
            if result == SQLITE_DONE { return items }
            guard result == SQLITE_ROW,
                  let eventText = sqlite3_column_text(statement, 1), let eventID = UUID(uuidString: String(cString: eventText)),
                  let nonce = blob(statement, 2), let ciphertext = blob(statement, 3), let tag = blob(statement, 4) else {
                throw MosemoAPIError.activityQueueStorageFailed
            }
            let sequence = Int(sqlite3_column_int64(statement, 0))
            do {
                let box = try AES.GCM.SealedBox(nonce: AES.GCM.Nonce(data: nonce), ciphertext: ciphertext, tag: tag)
                let record = try JSONDecoder().decode(ActivityRecord.self, from: AES.GCM.open(box, using: SymmetricKey(data: key),
                    authenticating: Self.aad(accountID: accountID, deviceID: deviceID, sequence: sequence, eventID: eventID)))
                let item = QueuedActivity(accountID: accountID, deviceID: deviceID, sequence: sequence, eventID: eventID, record: record)
                try item.validateMetadata()
                items.append(item)
            } catch { throw MosemoAPIError.activityQueueStorageFailed }
        }
    }

    func prepareBatch(accountID: UUID, deviceID: UUID, batchID: UUID, now: Date,
                      drainBacklog: Bool, key: Data) throws -> ActivityBatchPreparation {
        try locked {
            try transaction {
                if let batch = try loadBatch(accountID: accountID, deviceID: deviceID, key: key) {
                    // A batch whose content changes must not reuse its batchId.
                    guard batch.items.contains(where: { !$0.isWithinAcceptanceWindow(now: now) }) else { return .ready(batch) }
                    try clearBatch(accountID: accountID, deviceID: deviceID)
                }
                try dropRecordsOutsideAcceptanceWindow(accountID: accountID, deviceID: deviceID, now: now, key: key)
                let items = try records(accountID: accountID, deviceID: deviceID, key: key)
                guard let selection = try ActivityBatchPolicy.select(items, batchID: batchID) else { return .empty }
                let statement = try prepare("SELECT enqueued_at FROM activity_queue_records WHERE account_id=? AND device_id=? ORDER BY sequence LIMIT 1")
                defer { sqlite3_finalize(statement) }
                try bind(accountID.uuidString, statement, 1); try bind(deviceID.uuidString, statement, 2)
                guard sqlite3_step(statement) == SQLITE_ROW else { throw MosemoAPIError.activityQueueStorageFailed }
                let enqueuedAt = Double(sqlite3_column_int64(statement, 0)) / 1000
                let delay = max(0, min(ActivityBatchPolicy.maximumWait,
                    enqueuedAt + ActivityBatchPolicy.maximumWait - now.timeIntervalSince1970))
                if !drainBacklog, !selection.isFull, delay > 0 { return .waiting(delay) }
                try saveBatch(selection.batch, key: key)
                return .ready(selection.batch)
            }
        }
    }

    func acknowledgeBatch(batchID: UUID, accountID: UUID, deviceID: UUID, eventIDs: [UUID], key: Data) throws {
        try locked {
            try transaction {
                guard let batch = try loadBatch(accountID: accountID, deviceID: deviceID, key: key),
                      batch.id == batchID, batch.items.map(\.eventID) == eventIDs else { throw MosemoAPIError.activityQueueStorageFailed }
                for item in batch.items {
                    let statement = try prepare("DELETE FROM activity_queue_records WHERE account_id=? AND device_id=? AND sequence=? AND event_id=?")
                    defer { sqlite3_finalize(statement) }
                    try bind(accountID.uuidString, statement, 1); try bind(deviceID.uuidString, statement, 2)
                    try bind(item.sequence, statement, 3); try bind(item.eventID.uuidString, statement, 4); try step(statement)
                    guard sqlite3_changes(handle) == 1 else { throw MosemoAPIError.activityQueueStorageFailed }
                }
                try clearBatch(accountID: accountID, deviceID: deviceID)
            }
        }
    }

    func splitRejectedBatch(_ expected: ActivityBatch, newBatchID: UUID, key: Data) throws -> ActivityBatch {
        try locked {
            try transaction {
                guard let current = try loadBatch(accountID: expected.accountID, deviceID: expected.deviceID, key: key),
                      current == expected else { throw MosemoAPIError.activityQueueStorageFailed }
                guard current.items.count > 1 else { throw MosemoAPIError.activityBatchRecordTooLarge }
                guard let selection = try ActivityBatchPolicy.select(current.items, batchID: newBatchID,
                    maximumCount: max(1, current.items.count / 2)) else { throw MosemoAPIError.activityQueueStorageFailed }
                try clearBatch(accountID: current.accountID, deviceID: current.deviceID)
                try saveBatch(selection.batch, key: key)
                return selection.batch
            }
        }
    }

    func dropRejectedRecords(_ expected: ActivityBatch, indices: [Int], key: Data) throws {
        try locked {
            try transaction {
                guard let current = try loadBatch(accountID: expected.accountID, deviceID: expected.deviceID, key: key),
                      current == expected, !indices.isEmpty,
                      indices.allSatisfy(current.items.indices.contains) else { throw MosemoAPIError.activityQueueStorageFailed }
                for index in Set(indices) { try deleteRecord(current.items[index]) }
                try clearBatch(accountID: current.accountID, deviceID: current.deviceID)
            }
        }
    }

    /// Sequence gaps left by deleted records are accepted by the server; sequences are never renumbered.
    private func dropRecordsOutsideAcceptanceWindow(accountID: UUID, deviceID: UUID, now: Date, key: Data) throws {
        while true {
            let expired = try records(accountID: accountID, deviceID: deviceID, key: key)
                .filter { !$0.isWithinAcceptanceWindow(now: now) }
            if expired.isEmpty { return }
            for item in expired { try deleteRecord(item) }
        }
    }

    private func deleteRecord(_ item: QueuedActivity) throws {
        let statement = try prepare("DELETE FROM activity_queue_records WHERE account_id=? AND device_id=? AND sequence=? AND event_id=?")
        defer { sqlite3_finalize(statement) }
        try bind(item.accountID.uuidString, statement, 1); try bind(item.deviceID.uuidString, statement, 2)
        try bind(item.sequence, statement, 3); try bind(item.eventID.uuidString, statement, 4); try step(statement)
        guard sqlite3_changes(handle) == 1 else { throw MosemoAPIError.activityQueueStorageFailed }
    }

    private func loadBatch(accountID: UUID, deviceID: UUID, key: Data) throws -> ActivityBatch? {
        let statement = try prepare("SELECT batch_id,sealed FROM activity_queue_batches WHERE account_id=? AND device_id=?")
        defer { sqlite3_finalize(statement) }
        try bind(accountID.uuidString, statement, 1); try bind(deviceID.uuidString, statement, 2)
        let result = sqlite3_step(statement)
        if result == SQLITE_DONE { return nil }
        guard result == SQLITE_ROW, let text = sqlite3_column_text(statement, 0),
              let id = UUID(uuidString: String(cString: text)), let sealed = blob(statement, 1) else { throw MosemoAPIError.activityQueueStorageFailed }
        do {
            let data = try AES.GCM.open(AES.GCM.SealedBox(combined: sealed), using: SymmetricKey(data: key),
                                       authenticating: batchAAD(accountID, deviceID, id))
            let batch = try JSONDecoder().decode(ActivityBatch.self, from: data)
            let originals = try records(accountID: accountID, deviceID: deviceID, key: key)
            guard batch.id == id, batch.accountID == accountID, batch.deviceID == deviceID,
                  !batch.items.isEmpty, batch.items.count <= 200,
                  Array(originals.prefix(batch.items.count)) == batch.items else { throw MosemoAPIError.activityQueueStorageFailed }
            for item in batch.items { try item.validateMetadata() }
            return batch
        } catch { throw MosemoAPIError.activityQueueStorageFailed }
    }

    private func saveBatch(_ batch: ActivityBatch, key: Data) throws {
        let data = try JSONEncoder().encode(batch)
        guard let sealed = try AES.GCM.seal(data, using: SymmetricKey(data: key),
            authenticating: batchAAD(batch.accountID, batch.deviceID, batch.id)).combined else { throw MosemoAPIError.activityQueueStorageFailed }
        let statement = try prepare("INSERT INTO activity_queue_batches VALUES(?,?,?,?)")
        defer { sqlite3_finalize(statement) }
        try bind(batch.accountID.uuidString, statement, 1); try bind(batch.deviceID.uuidString, statement, 2)
        try bind(batch.id.uuidString, statement, 3); try bind(sealed, statement, 4); try step(statement)
    }

    private func clearBatch(accountID: UUID, deviceID: UUID) throws {
        let statement = try prepare("DELETE FROM activity_queue_batches WHERE account_id=? AND device_id=?")
        defer { sqlite3_finalize(statement) }
        try bind(accountID.uuidString, statement, 1); try bind(deviceID.uuidString, statement, 2); try step(statement)
        guard sqlite3_changes(handle) == 1 else { throw MosemoAPIError.activityQueueStorageFailed }
    }

    private func batchAAD(_ accountID: UUID, _ deviceID: UUID, _ batchID: UUID) -> Data {
        Data("activity-batch-v1:\(accountID):\(deviceID):\(batchID)".utf8)
    }

    private func transaction<T>(_ body: () throws -> T) throws -> T {
        try execute("BEGIN IMMEDIATE")
        do {
            let value = try body()
            try execute("COMMIT")
            return value
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    func deleteAccountData(accountID: UUID) throws {
        try locked {
            try transaction {
                for table in ["activity_queue_records", "activity_queue_batches", "activity_queue_next"] {
                    let statement = try prepare("DELETE FROM \(table) WHERE account_id=?")
                    defer { sqlite3_finalize(statement) }
                    try bind(accountID.uuidString, statement, 1); try step(statement)
                }
            }
        }
    }

    func count(accountID: UUID?) throws -> Int {
        try locked {
            let statement = try prepare(accountID == nil ? "SELECT COUNT(*) FROM activity_queue_records" : "SELECT COUNT(*) FROM activity_queue_records WHERE account_id=?")
            defer { sqlite3_finalize(statement) }
            if let accountID { try bind(accountID.uuidString, statement, 1) }
            guard sqlite3_step(statement) == SQLITE_ROW else { throw MosemoAPIError.activityQueueStorageFailed }
            return Int(sqlite3_column_int64(statement, 0))
        }
    }

    func acknowledge(accountID: UUID, deviceID: UUID, sequence: Int, eventID: UUID) throws {
        try locked {
            let statement = try prepare("DELETE FROM activity_queue_records WHERE account_id=? AND device_id=? AND sequence=? AND event_id=?")
            defer { sqlite3_finalize(statement) }
            try bind(accountID.uuidString, statement, 1); try bind(deviceID.uuidString, statement, 2)
            try bind(sequence, statement, 3); try bind(eventID.uuidString, statement, 4); try step(statement)
            guard sqlite3_changes(handle) == 1 else { throw MosemoAPIError.activityQueueStorageFailed }
        }
    }

    private func nextSequence(accountID: UUID, deviceID: UUID) throws -> Int {
        let statement = try prepare("SELECT next_sequence FROM activity_queue_next WHERE account_id=? AND device_id=?")
        defer { sqlite3_finalize(statement) }; try bind(accountID.uuidString, statement, 1); try bind(deviceID.uuidString, statement, 2)
        let result = sqlite3_step(statement)
        if result == SQLITE_ROW { return Int(sqlite3_column_int64(statement, 0)) }
        if result == SQLITE_DONE { return 1 }
        throw MosemoAPIError.activityQueueStorageFailed
    }

    private func setNextSequence(_ sequence: Int, accountID: UUID, deviceID: UUID) throws {
        let statement = try prepare("INSERT INTO activity_queue_next VALUES(?,?,?) ON CONFLICT(account_id,device_id) DO UPDATE SET next_sequence=excluded.next_sequence")
        defer { sqlite3_finalize(statement) }; try bind(accountID.uuidString, statement, 1); try bind(deviceID.uuidString, statement, 2)
        try bind(sequence, statement, 3); try step(statement)
    }

    private static func aad(accountID: UUID, deviceID: UUID, sequence: Int, eventID: UUID) -> Data {
        Data("\(accountID.uuidString):\(deviceID.uuidString):\(sequence):\(eventID.uuidString)".utf8)
    }
    private func blob(_ statement: OpaquePointer, _ index: Int32) -> Data? {
        guard let pointer = sqlite3_column_blob(statement, index) else { return nil }
        return Data(bytes: pointer, count: Int(sqlite3_column_bytes(statement, index)))
    }
    private func execute(_ sql: String) throws {
        guard sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK else { throw MosemoAPIError.activityQueueStorageFailed }
    }
    private func prepare(_ sql: String) throws -> OpaquePointer {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK, let statement else { throw MosemoAPIError.activityQueueStorageFailed }
        return statement
    }
    private func bind(_ value: String, _ statement: OpaquePointer, _ index: Int32) throws {
        guard sqlite3_bind_text(statement, index, value, -1, Self.transient) == SQLITE_OK else { throw MosemoAPIError.activityQueueStorageFailed }
    }
    private func bind(_ value: Int, _ statement: OpaquePointer, _ index: Int32) throws {
        guard sqlite3_bind_int64(statement, index, sqlite3_int64(value)) == SQLITE_OK else { throw MosemoAPIError.activityQueueStorageFailed }
    }
    private func bind(_ value: Data, _ statement: OpaquePointer, _ index: Int32) throws {
        let status = value.withUnsafeBytes { sqlite3_bind_blob(statement, index, $0.baseAddress, Int32(value.count), Self.transient) }
        guard status == SQLITE_OK else { throw MosemoAPIError.activityQueueStorageFailed }
    }
    private func step(_ statement: OpaquePointer) throws {
        guard sqlite3_step(statement) == SQLITE_DONE else { throw MosemoAPIError.activityQueueStorageFailed }
    }
    private func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock(); defer { lock.unlock() }; return try body()
    }
}
