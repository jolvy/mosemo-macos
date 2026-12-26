import Foundation
import XCTest
@testable import MosemoAPI

final class ActivityRequestMapperTests: XCTestCase {
    func testUTCAliasesSerializeBothRecordKindsWithoutChangingMetadata() throws {
        for timezoneID in ["UTC", "GMT", "Etc/GMT", "Etc/UTC"] {
            let metadata = ActivityRecordMetadata(
                deviceRegistrationID: UUID(), eventID: UUID(), sequence: 1,
                observedAt: Date(timeIntervalSince1970: 1_800_000_000),
                timezoneID: timezoneID, utcOffsetMinutes: 0
            )
            let records: [ActivityRecord] = [
                .observation(.init(metadata: metadata, context: .opaque)),
                .collectionStateChanged(.init(metadata: metadata, state: .active, reason: "test"))
            ]
            for record in records {
                let mapped = try ActivityRequestMapper.request(from: record)
                switch mapped.payload {
                case .activityObservation(let payload):
                    XCTAssertEqual(payload.timezoneId, .utc)
                    XCTAssertEqual(payload.utcOffsetMinutes, 0)
                    XCTAssertEqual(payload.observedAt, metadata.observedAt)
                case .collectionStateChanged(let payload):
                    XCTAssertEqual(payload.timezoneId, .utc)
                    XCTAssertEqual(payload.utcOffsetMinutes, 0)
                    XCTAssertEqual(payload.observedAt, metadata.observedAt)
                }
                XCTAssertEqual(mapped.eventID, metadata.eventID)
            }
            XCTAssertEqual(metadata.timezoneID, timezoneID)
        }
    }

    func testTimezonesTheServerRejectsAreSentAsUTCKeepingOffsetAndObservedTime() throws {
        let cases: [(String, Int, Components.Schemas.Timezone)] = [
            ("Europe/Paris", 120, .utc),
            ("Asia/Kolkata", 330, .utc),
            ("America/Los_Angeles", -480, .utc),
            ("Asia/Seoul", 540, .asiaSeoul),
            ("America/New_York", -300, .americaNewYork)
        ]
        for (timezoneID, offset, sent) in cases {
            let metadata = ActivityRecordMetadata(
                deviceRegistrationID: UUID(), eventID: UUID(), sequence: 1,
                observedAt: Date(timeIntervalSince1970: 1_800_000_000),
                timezoneID: timezoneID, utcOffsetMinutes: offset
            )
            let records: [ActivityRecord] = [
                .observation(.init(metadata: metadata, context: .opaque)),
                .collectionStateChanged(.init(metadata: metadata, state: .active, reason: "test"))
            ]
            for record in records {
                switch try ActivityRequestMapper.request(from: record).payload {
                case .activityObservation(let payload):
                    XCTAssertEqual(payload.timezoneId, sent, timezoneID)
                    XCTAssertEqual(payload.utcOffsetMinutes, offset, timezoneID)
                    XCTAssertEqual(payload.observedAt, metadata.observedAt, timezoneID)
                case .collectionStateChanged(let payload):
                    XCTAssertEqual(payload.timezoneId, sent, timezoneID)
                    XCTAssertEqual(payload.utcOffsetMinutes, offset, timezoneID)
                    XCTAssertEqual(payload.observedAt, metadata.observedAt, timezoneID)
                }
            }
            XCTAssertEqual(metadata.timezoneID, timezoneID)
        }
    }
}
