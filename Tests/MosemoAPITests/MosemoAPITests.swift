import Foundation
import HTTPTypes
import OpenAPIRuntime
import OpenAPIURLSession
import XCTest
@testable import MosemoAPI

final class MosemoAPITests: XCTestCase {
    private let baseURL = URL(string: "https://api.mosemo.test")!
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    func testAuthenticateStoresTokenAndMapsAccount() async throws {
        let tokenStore = MemoryAccessTokenStore()
        let accountID = UUID()
        let createdAt = Date(timeIntervalSince1970: 1_700_000_000)
        let authenticatedAt = Date(timeIntervalSince1970: 1_700_000_100)
        let client = makeClient(
            tokenStore: tokenStore,
            exchange: { _ in
                .ok(.init(body: .json(.init(
                    accessToken: "test-access-token",
                    expiresIn: 3_600
                ))))
            },
            getMe: { _ in
                .ok(.init(body: .json(.init(
                    createdAt: createdAt,
                    id: accountID.uuidString,
                    lastAuthenticatedAt: authenticatedAt,
                    provider: .kakao,
                    timezone: .asiaSeoul
                ))))
            }
        )

        let account = try await client.authenticate(
            authorizationCode: "one-time-code",
            codeVerifier: String(repeating: "a", count: 43)
        )

        XCTAssertEqual(account.id, accountID)
        XCTAssertEqual(account.provider, .kakao)
        XCTAssertEqual(account.timeZoneID, "Asia/Seoul")
        XCTAssertEqual(account.createdAt, createdAt)
        XCTAssertEqual(account.lastAuthenticatedAt, authenticatedAt)
        let storedToken = await tokenStore.currentToken()
        XCTAssertEqual(storedToken?.value, "test-access-token")
        XCTAssertEqual(storedToken?.expiresAt, now.addingTimeInterval(3_600))
    }

    func testAuthenticateMapsBadRequestWithoutInspectingDetail() async {
        let client = makeClient(exchange: { _ in
            .badRequest(.init(body: .json(makeErrorResponse(
                code: 400,
                status: "AUTH_INVALID_CODE",
                message: "changed message"
            ))))
        })

        await assertAPIError(.invalidAuthorizationCode) {
            _ = try await client.authenticate(
                authorizationCode: "invalid",
                codeVerifier: String(repeating: "a", count: 43)
            )
        }
    }

    func testAuthenticateMapsValidationFailure() async {
        let client = makeClient(exchange: { _ in
            .unprocessableContent(.init(body: .json(makeErrorResponse(
                code: 422,
                status: "INVALID_ARGUMENT",
                message: "validation failed"
            ))))
        })

        await assertAPIError(.validationFailed) {
            _ = try await client.authenticate(
                authorizationCode: "invalid",
                codeVerifier: "invalid"
            )
        }
    }

    func testAuthenticateMapsMalformedBadRequestByStatus() async {
        let client = makeClient(exchange: { input in
            throw ClientError(
                operationID: "authExchangeToken",
                operationInput: input,
                response: HTTPResponse(status: .badRequest),
                causeDescription: "malformed error body",
                underlyingError: TestTransportError()
            )
        })

        await assertAPIError(.invalidAuthorizationCode) {
            _ = try await client.authenticate(
                authorizationCode: "invalid",
                codeVerifier: String(repeating: "a", count: 43)
            )
        }
    }

    func testCurrentAccountClearsTokenOnUnauthorized() async throws {
        let tokenStore = MemoryAccessTokenStore(token: .init(
            value: "expired-token",
            expiresAt: now.addingTimeInterval(60)
        ))
        let client = makeClient(
            tokenStore: tokenStore,
            getMe: { _ in
                .unauthorized(.init(body: .json(makeErrorResponse(
                    code: 401,
                    status: "AUTH_INVALID_ACCESS_TOKEN",
                    message: "unauthorized"
                ))))
            }
        )

        await assertAPIError(.authenticationRequired) {
            _ = try await client.currentAccount()
        }
        let storedToken = await tokenStore.currentToken()
        XCTAssertNil(storedToken)
    }

    func testCurrentAccountClearsTokenOnMalformedUnauthorizedResponse() async throws {
        let tokenStore = MemoryAccessTokenStore(token: .init(
            value: "stored-token",
            expiresAt: now.addingTimeInterval(60)
        ))
        let client = makeClient(
            tokenStore: tokenStore,
            getMe: { input in
                throw ClientError(
                    operationID: "accountsGetMe",
                    operationInput: input,
                    response: HTTPResponse(status: .unauthorized),
                    causeDescription: "malformed error body",
                    underlyingError: TestTransportError()
                )
            }
        )

        await assertAPIError(.authenticationRequired) {
            _ = try await client.currentAccount()
        }
        let storedToken = await tokenStore.currentToken()
        XCTAssertNil(storedToken)
    }

    func testTimelineRequestMapsServerOrderAndOpenSegments() async throws {
        let tokenStore = MemoryAccessTokenStore(token: .init(
            value: "timeline-token", expiresAt: now.addingTimeInterval(60)
        ))
        let recorder = RequestRecorder()
        let response = Data(#"""
        [
          {
            "itemType": "activity_group",
            "groupVersion": "g1",
            "startedAt": "2026-09-14T00:00:00.123456Z",
            "endedAt": "2026-09-14T00:00:00.123456Z",
            "state": "confirmed",
            "selection": {
              "kind": "label",
              "labelId": "22222222-2222-2222-2222-222222222222",
              "displayName": "코딩"
            },
            "segments": [
              {
                "id": "00000000-0000-0000-0000-000000000001",
                "startedAt": "2026-09-14T00:00:00.123456Z",
                "endedAt": "2026-09-14T00:00:00.123456Z",
                "lastObservedAt": "2026-09-14T00:00:00.123456Z",
                "context": {
                  "kind": "detailed",
                  "app": {
                    "bundleId": {
                      "status": "captured",
                      "value": "com.apple.Safari"
                    },
                    "name": {
                      "status": "captured",
                      "value": "Safari"
                    }
                  },
                  "window": {
                    "status": "captured",
                    "title": {
                      "status": "captured",
                      "value": "Window",
                      "truncated": false
                    }
                  },
                  "web": {
                    "kind": "browser",
                    "tabTitle": {
                      "status": "captured",
                      "value": "Tab",
                      "truncated": false
                    },
                    "url": {
                      "status": "captured",
                      "value": "https://example.com/path"
                    }
                  }
                },
                "segmentVersion": "v1"
              }
            ]
          },
          {
            "id": "00000000-0000-0000-0000-000000000002",
            "startedAt": "2026-09-14T00:00:00Z",
            "endedAt": null,
            "lastObservedAt": "2026-09-14T00:00:01Z",
            "context": {
              "kind": "opaque"
            },
            "itemType": "opaque_activity"
          },
          {
            "id": "00000000-0000-0000-0000-000000000003",
            "startedAt": "2026-09-14T00:00:01Z",
            "endedAt": null,
            "reason": "screen_locked",
            "itemType": "capture_gap"
          },
          {
            "id": "00000000-0000-0000-0000-000000000004",
            "startedAt": "2026-09-14T00:00:02Z",
            "endedAt": null,
            "lastObservedAt": "2026-09-14T00:00:02Z",
            "context": {
              "kind": "detailed",
              "app": {
                "bundleId": {
                  "status": "absent"
                },
                "name": {
                  "status": "unavailable",
                  "reason": "permission"
                }
              },
              "window": {
                "status": "absent"
              },
              "web": {
                "kind": "not_applicable"
              }
            },
            "itemType": "in_progress_activity"
          }
        ]
        """#.utf8)
        let transport = RecordingClientTransport { request, body, baseURL, operationID in
            await recorder.record(request: request, hasBody: body != nil, baseURL: baseURL, operationID: operationID)
            return (HTTPResponse(status: .ok, headerFields: [.contentType: "application/json"]), HTTPBody(response))
        }
        let client = makeTransportClient(tokenStore: tokenStore, transport: transport)
        let requested = TimelineDate(year: 2026, month: 9, day: 14)

        let day = try await client.fetch(day: requested, timeZoneID: "America/New_York")

        XCTAssertEqual(day.date, requested)
        XCTAssertEqual(day.timeZoneID, "America/New_York")
        XCTAssertEqual(day.segments.map(\.id.uuidString), (1...4).map { String(format: "00000000-0000-0000-0000-%012d", $0) })
        guard case .activity(let detailed) = day.segments[0],
              case .detailed(let context) = detailed.context else { return XCTFail("Expected detailed activity") }
        XCTAssertEqual(detailed.startedAt, detailed.endedAt)
        XCTAssertEqual(detailed.confirmedLabel, .label(id: UUID(uuidString: "22222222-2222-2222-2222-222222222222")!, displayName: "코딩"))
        XCTAssertEqual(context.appName, "Safari")
        XCTAssertEqual(context.windowTitle, "Window")
        XCTAssertEqual(context.tabTitle, "Tab")
        XCTAssertEqual(context.webURL, "https://example.com/path")
        guard case .activity(let opaque) = day.segments[1],
              case .opaque = opaque.context else { return XCTFail("Expected opaque activity") }
        XCTAssertNil(opaque.endedAt)
        XCTAssertGreaterThan(opaque.lastObservedAt, opaque.startedAt)
        guard case .captureGap(let gap) = day.segments[2] else { return XCTFail("Expected gap") }
        XCTAssertNil(gap.endedAt)
        XCTAssertEqual(gap.reason, "screen_locked")
        guard case .activity(let unknown) = day.segments[3],
              case .detailed(let unknownContext) = unknown.context else { return XCTFail("Expected detail with missing fields") }
        XCTAssertNil(unknownContext.appName)

        let requests = await recorder.requests()
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(requests[0].request.method, .get)
        XCTAssertEqual(requests[0].request.path, "/api/v1/activities/label-timeline?date=2026-09-14")
        XCTAssertEqual(requests[0].request.headerFields[.authorization], "Bearer timeline-token")
        XCTAssertFalse(requests[0].hasBody)
        XCTAssertEqual(requests[0].operationID, "activitiesGetLabelTimeline")
    }

    func testTimelineEmptyResponseIsAnEmptyServerDay() async throws {
        let tokenStore = MemoryAccessTokenStore(token: .init(
            value: "timeline-token", expiresAt: now.addingTimeInterval(60)
        ))
        let transport = RecordingClientTransport { _, _, _, _ in
            (HTTPResponse(status: .ok, headerFields: [.contentType: "application/json"]), HTTPBody(Data("[]".utf8)))
        }
        let day = try await makeTransportClient(tokenStore: tokenStore, transport: transport)
            .fetch(day: .init(year: 2026, month: 9, day: 14), timeZoneID: "UTC")
        XCTAssertTrue(day.segments.isEmpty)
        XCTAssertEqual(day.timeZoneID, "UTC")
    }

    func testTimelineUnauthorizedReportsFailureWithoutInvalidatingToken() async throws {
        let tokenStore = MemoryAccessTokenStore(token: .init(
            value: "timeline-token", expiresAt: now.addingTimeInterval(60)
        ))
        let response = Data(#"{"error":{"code":401,"status":"AUTH_INVALID_ACCESS_TOKEN","message":"expired","details":[]}}"#.utf8)
        let transport = RecordingClientTransport { _, _, _, _ in
            (HTTPResponse(status: .unauthorized, headerFields: [.contentType: "application/json"]), HTTPBody(response))
        }
        let client = makeTransportClient(tokenStore: tokenStore, transport: transport)

        await assertAPIError(.authenticationRequired) {
            try await client.fetch(day: .init(year: 2026, month: 9, day: 14), timeZoneID: "UTC")
        }
        let token = await tokenStore.currentToken()
        XCTAssertEqual(token?.value, "timeline-token")
    }

    func testTimelineServerAndTransportFailuresKeepToken() async throws {
        let tokenStore = MemoryAccessTokenStore(token: .init(
            value: "timeline-token", expiresAt: now.addingTimeInterval(60)
        ))
        let serverResponse = Data(#"{"error":{"code":500,"status":"INTERNAL_SERVER_ERROR","message":"error","details":[]}}"#.utf8)
        let serverTransport = RecordingClientTransport { _, _, _, _ in
            (HTTPResponse(status: .internalServerError, headerFields: [.contentType: "application/json"]), HTTPBody(serverResponse))
        }
        let networkTransport = RecordingClientTransport { _, _, _, _ in
            throw URLError(.notConnectedToInternet)
        }

        await assertAPIError(.serverError(statusCode: 500)) {
            try await makeTransportClient(tokenStore: tokenStore, transport: serverTransport)
                .fetch(day: .init(year: 2026, month: 9, day: 14), timeZoneID: "UTC")
        }
        await assertAPIError(.networkUnavailable) {
            try await makeTransportClient(tokenStore: tokenStore, transport: networkTransport)
                .fetch(day: .init(year: 2026, month: 9, day: 14), timeZoneID: "UTC")
        }
        let token = await tokenStore.currentToken()
        XCTAssertEqual(token?.value, "timeline-token")
    }

    func testTimelineAgainstLocalServerWhenConfigured() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let urlString = environment["MOSEMO_TIMELINE_TEST_URL"],
              let baseURL = URL(string: urlString),
              let tokenPath = environment["MOSEMO_TIMELINE_TEST_TOKEN_FILE"],
              let dateString = environment["MOSEMO_TIMELINE_TEST_DATE"] else {
            throw XCTSkip("Set local server URL, token file and date for HTTP verification")
        }
        let components = dateString.split(separator: "-").compactMap { Int($0) }
        guard components.count == 3 else { return XCTFail("Expected YYYY-MM-DD date") }
        let token = try String(contentsOfFile: tokenPath, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let tokenStore = MemoryAccessTokenStore(token: .init(
            value: token, expiresAt: Date().addingTimeInterval(3600)
        ))
        let transport = URLSessionTransport(configuration: .init(
            session: URLSession(configuration: .ephemeral)
        ))
        let client = LiveMosemoAPIClient(
            baseURL: baseURL,
            anonymousClient: Client(serverURL: baseURL, configuration: .init(dateTranscoder: MosemoDateTranscoder()), transport: transport),
            authenticatedClient: Client(
                serverURL: baseURL,
                configuration: .init(dateTranscoder: MosemoDateTranscoder()),
                transport: transport,
                middlewares: [BearerAuthenticationMiddleware(tokenStore: tokenStore, now: { Date() })]
            ),
            tokenStore: tokenStore,
            now: { Date() }
        )
        let account = try await client.currentAccount()
        let requested = TimelineDate(year: components[0], month: components[1], day: components[2])
        do {
            let generated = Client(serverURL: baseURL, configuration: .init(dateTranscoder: MosemoDateTranscoder()), transport: transport, middlewares: [
                BearerAuthenticationMiddleware(tokenStore: tokenStore, now: { Date() })
            ])
            let output = try await generated.activitiesGetLabelTimeline(query: .init(date: requested.description))
            _ = try output.ok.body.json
        } catch {
            XCTFail("Generated timeline decoding failed: \(error)")
        }
        let day = try await client.fetch(day: requested, timeZoneID: account.timeZoneID)

        XCTAssertEqual(day.date, requested)
        XCTAssertEqual(day.timeZoneID, account.timeZoneID)
        XCTAssertFalse(day.segments.isEmpty)
        if let expectedID = environment["MOSEMO_TIMELINE_TEST_SEGMENT_ID"] {
            XCTAssertTrue(day.segments.contains { $0.id.uuidString.lowercased() == expectedID.lowercased() })
        }
    }

    func testRegisterDeviceMapsCreatedResponse() async throws {
        let deviceID = UUID(
            uuidString: "01890F8E-7B5A-7CC0-98C7-8F3E12345678"
        )!
        let client = makeClient(devicesCreate: { _ in
            .created(.init(body: .json(.init(id: deviceID.uuidString))))
        })

        let device = try await client.registerDevice(idempotencyKey: UUID())

        XCTAssertEqual(device, Device(id: deviceID))
    }

    func testRegisterDeviceRejectsInvalidDeviceID() async {
        for id in [
            "not-a-uuid",
            "550E8400-E29B-41D4-A716-446655440000",
        ] {
            let client = makeClient(devicesCreate: { _ in
                .created(.init(body: .json(.init(id: id))))
            })

            await assertAPIError(.unexpectedResponse(statusCode: 201)) {
                _ = try await client.registerDevice(idempotencyKey: UUID())
            }
        }
    }

    func testRegisterDeviceRejectsMalformedCreatedResponse() async {
        let tokenStore = MemoryAccessTokenStore(token: .init(
            value: "registration-token",
            expiresAt: now.addingTimeInterval(60)
        ))
        for data in [Data(), Data("{}".utf8), Data(#"{"id":12}"#.utf8)] {
            let transport = RecordingClientTransport { _, _, _, _ in
                (
                    HTTPResponse(
                        status: .created,
                        headerFields: [.contentType: "application/json"]
                    ),
                    HTTPBody(data)
                )
            }
            let client = makeTransportClient(tokenStore: tokenStore, transport: transport)

            await assertAPIError(.unexpectedResponse(statusCode: 201)) {
                _ = try await client.registerDevice(idempotencyKey: UUID())
            }
        }
    }

    func testRegisterDeviceClearsTokenOnUnauthorized() async throws {
        let tokenStore = MemoryAccessTokenStore(token: .init(
            value: "invalid-token",
            expiresAt: now.addingTimeInterval(60)
        ))
        let client = makeClient(
            tokenStore: tokenStore,
            devicesCreate: { _ in
                .unauthorized(.init(body: .json(makeErrorResponse(
                    code: 401,
                    status: "AUTH_INVALID_ACCESS_TOKEN",
                    message: "expired"
                ))))
            }
        )

        await assertAPIError(.authenticationRequired) {
            _ = try await client.registerDevice(idempotencyKey: UUID())
        }

        let storedToken = await tokenStore.currentToken()
        XCTAssertNil(storedToken)
    }

    func testRegisterDeviceClearsTokenOnMalformedUnauthorizedResponse() async throws {
        let tokenStore = MemoryAccessTokenStore(token: .init(
            value: "invalid-token",
            expiresAt: now.addingTimeInterval(60)
        ))
        let transport = RecordingClientTransport { _, _, _, _ in
            (
                HTTPResponse(
                    status: .unauthorized,
                    headerFields: [.contentType: "application/json"]
                ),
                HTTPBody(Data("{}".utf8))
            )
        }
        let client = makeTransportClient(tokenStore: tokenStore, transport: transport)

        await assertAPIError(.authenticationRequired) {
            _ = try await client.registerDevice(idempotencyKey: UUID())
        }

        let storedToken = await tokenStore.currentToken()
        XCTAssertNil(storedToken)
    }

    func testRegisterDeviceMapsValidationFailure() async {
        let client = makeClient(devicesCreate: { _ in
            .unprocessableContent(.init(body: .json(makeErrorResponse(
                code: 422,
                status: "INVALID_ARGUMENT",
                message: "invalid key"
            ))))
        })

        await assertAPIError(.validationFailed) {
            _ = try await client.registerDevice(idempotencyKey: UUID())
        }
    }

    func testRegisterDeviceMapsMalformedValidationFailure() async {
        let tokenStore = MemoryAccessTokenStore(token: .init(
            value: "registration-token",
            expiresAt: now.addingTimeInterval(60)
        ))
        let transport = RecordingClientTransport { _, _, _, _ in
            (
                HTTPResponse(
                    status: .unprocessableContent,
                    headerFields: [.contentType: "application/json"]
                ),
                HTTPBody(Data("{}".utf8))
            )
        }
        let client = makeTransportClient(tokenStore: tokenStore, transport: transport)

        await assertAPIError(.validationFailed) {
            _ = try await client.registerDevice(idempotencyKey: UUID())
        }
    }

    func testRegisterDeviceMapsCommonStatuses() async {
        let cases: [(Int, MosemoAPIError)] = [
            (404, .unexpectedResponse(statusCode: 404)),
            (405, .unexpectedResponse(statusCode: 405)),
            (418, .unexpectedResponse(statusCode: 418)),
            (500, .serverError(statusCode: 500)),
            (503, .serverError(statusCode: 503)),
        ]

        for (statusCode, expectedError) in cases {
            let client = makeClient(devicesCreate: { _ in
                deviceOutput(statusCode: statusCode)
            })

            await assertAPIError(expectedError) {
                _ = try await client.registerDevice(idempotencyKey: UUID())
            }
        }
    }

    func testRegisterDeviceMapsTransportErrors() async {
        let cases: [(URLError.Code, MosemoAPIError)] = [
            (.timedOut, .timedOut),
            (.notConnectedToInternet, .networkUnavailable),
        ]

        for (code, expectedError) in cases {
            let client = makeClient(devicesCreate: { _ in
                throw URLError(code)
            })

            await assertAPIError(expectedError) {
                _ = try await client.registerDevice(idempotencyKey: UUID())
            }
        }
    }

    func testGeneratedDeviceCreateSendsExactRequest() async throws {
        let tokenStore = MemoryAccessTokenStore(token: .init(
            value: "registration-token",
            expiresAt: now.addingTimeInterval(60)
        ))
        let recorder = RequestRecorder()
        let responseData = makeDeviceResponse(
            id: "01890F8E-7B5A-7CC0-98C7-8F3E12345678"
        )
        let transport = RecordingClientTransport { request, body, baseURL, operationID in
            await recorder.record(
                request: request,
                hasBody: body != nil,
                baseURL: baseURL,
                operationID: operationID
            )
            return (
                HTTPResponse(
                    status: .created,
                    headerFields: [.contentType: "application/json"]
                ),
                HTTPBody(responseData)
            )
        }
        let client = makeTransportClient(tokenStore: tokenStore, transport: transport)
        let repeatedKey = UUID(
            uuidString: "550E8400-E29B-41D4-A716-446655440000"
        )!
        let differentKey = UUID(
            uuidString: "550E8400-E29B-41D4-A716-446655440001"
        )!

        _ = try await client.registerDevice(idempotencyKey: repeatedKey)
        _ = try await client.registerDevice(idempotencyKey: repeatedKey)
        _ = try await client.registerDevice(idempotencyKey: differentKey)

        let requests = await recorder.requests()
        XCTAssertEqual(requests.count, 3)
        let idempotencyKeyHeader = try XCTUnwrap(
            HTTPField.Name("Idempotency-Key")
        )
        for (request, expectedKey) in zip(
            requests,
            [repeatedKey, repeatedKey, differentKey]
        ) {
            XCTAssertEqual(request.request.method, .post)
            XCTAssertEqual(request.request.path, "/api/v1/devices")
            XCTAssertEqual(
                request.request.headerFields[.authorization],
                "Bearer registration-token"
            )
            XCTAssertEqual(
                request.request.headerFields[idempotencyKeyHeader],
                expectedKey.uuidString
            )
            XCTAssertEqual(request.request.headerFields[.accept], "application/json")
            XCTAssertNil(request.request.headerFields[.contentType])
            XCTAssertFalse(request.hasBody)
            XCTAssertEqual(request.baseURL, baseURL)
            XCTAssertEqual(request.operationID, "devicesCreate")
        }
    }

    func testGeneratedDeviceCreateStopsWithoutToken() async {
        let recorder = RequestRecorder()
        let transport = RecordingClientTransport { request, body, baseURL, operationID in
            await recorder.record(
                request: request,
                hasBody: body != nil,
                baseURL: baseURL,
                operationID: operationID
            )
            return (HTTPResponse(status: .created), nil)
        }
        let client = makeTransportClient(
            tokenStore: MemoryAccessTokenStore(),
            transport: transport
        )

        await assertAPIError(.authenticationRequired) {
            _ = try await client.registerDevice(idempotencyKey: UUID())
        }

        let requests = await recorder.requests()
        XCTAssertTrue(requests.isEmpty)
    }

    func testGeneratedDeviceCreateDoesNotRetryTransportFailure() async {
        let tokenStore = MemoryAccessTokenStore(token: .init(
            value: "registration-token",
            expiresAt: now.addingTimeInterval(60)
        ))
        let recorder = RequestRecorder()
        let transport = RecordingClientTransport { request, body, baseURL, operationID in
            await recorder.record(
                request: request,
                hasBody: body != nil,
                baseURL: baseURL,
                operationID: operationID
            )
            throw URLError(.networkConnectionLost)
        }
        let client = makeTransportClient(tokenStore: tokenStore, transport: transport)

        await assertAPIError(.networkUnavailable) {
            _ = try await client.registerDevice(idempotencyKey: UUID())
        }

        let requests = await recorder.requests()
        XCTAssertEqual(requests.count, 1)
    }

    func testUndocumentedServerResponseMapsStatusCode() async {
        let client = makeClient(getMe: { _ in
            .undocumented(statusCode: 503, .init())
        })

        await assertAPIError(.serverError(statusCode: 503)) {
            _ = try await client.currentAccount()
        }
    }

    func testTransportTimeoutIsMapped() async {
        let client = makeClient(getMe: { _ in
            throw URLError(.timedOut)
        })

        await assertAPIError(.timedOut) {
            _ = try await client.currentAccount()
        }
    }

    func testTransportNetworkFailureIsMapped() async {
        let client = makeClient(getMe: { _ in
            throw URLError(.notConnectedToInternet)
        })

        await assertAPIError(.networkUnavailable) {
            _ = try await client.currentAccount()
        }
    }

    func testCreateActivityUsesDeviceResolvedFromAccountState() async throws {
        let databaseURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("mosemo-activity-\(UUID().uuidString)")
            .appendingPathExtension("sqlite")
        defer { try? FileManager.default.removeItem(at: databaseURL) }

        let account = Account(
            id: UUID(uuidString: "11111111-1111-1111-1111-111111111111")!,
            provider: .kakao,
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            lastAuthenticatedAt: Date(timeIntervalSince1970: 1_800_000_000),
            timeZoneID: "Asia/Seoul"
        )
        let deviceID = UUID(uuidString: "22222222-2222-2222-2222-222222222222")!
        let eventID = UUID(uuidString: "33333333-3333-3333-3333-333333333333")!
        let store = try SQLiteDeviceRegistrationStateStore(databaseURL: databaseURL)
        try await store.save(
            DeviceRegistrationState(deviceID: deviceID),
            for: account.id
        )
        let metadata = try await ActivityRecordMetadataResolver(stateStore: store).resolve(
            for: account,
            eventID: eventID,
            sequence: 7,
            observedAt: Date(timeIntervalSince1970: 1_800_000_100),
            timezoneID: "Asia/Seoul",
            utcOffsetMinutes: 540
        )
        let client = makeClient(createActivity: { input in
            guard case .json(let batch) = input.body, case .activityObservation? = batch.records.first else {
                XCTFail("Expected an activity observation")
                return .undocumented(statusCode: 500, .init())
            }
            XCTAssertEqual(batch.deviceId, deviceID.uuidString)
            return .accepted(.init(body: .json(.init(
                batchId: eventID.uuidString,
                status: .accepted
            ))))
        })

        _ = try await client.createActivity(.observation(.init(
            metadata: metadata,
            context: .opaque
        )))
    }

    func testMissingStoredDeviceStopsBeforeActivityRequest() async throws {
        let databaseURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("mosemo-activity-\(UUID().uuidString)")
            .appendingPathExtension("sqlite")
        defer { try? FileManager.default.removeItem(at: databaseURL) }

        let account = Account(
            id: UUID(uuidString: "11111111-1111-1111-1111-111111111111")!,
            provider: .kakao,
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            lastAuthenticatedAt: Date(timeIntervalSince1970: 1_800_000_000),
            timeZoneID: "Asia/Seoul"
        )
        let store = try SQLiteDeviceRegistrationStateStore(databaseURL: databaseURL)
        let resolver = ActivityRecordMetadataResolver(stateStore: store)
        let calls = CallCounter()
        let client = makeClient(createActivity: { _ in
            await calls.increment()
            return .undocumented(statusCode: 500, .init())
        })

        await assertAPIError(.deviceRegistrationRequired) {
            let metadata = try await resolver.resolve(
                for: account,
                eventID: UUID(),
                sequence: 1,
                observedAt: Date(timeIntervalSince1970: 1_800_000_100),
                timezoneID: "Asia/Seoul",
                utcOffsetMinutes: 540
            )
            _ = try await client.createActivity(.observation(.init(
                metadata: metadata,
                context: .opaque
            )))
        }

        let callCount = await calls.value()
        XCTAssertEqual(callCount, 0)
    }

    func testCreateActivityMapsDetailedBrowserObservation() async throws {
        let metadata = makeActivityMetadata()

        let record = ActivityRecord.observation(.init(
            metadata: metadata,
            context: .detailed(.init(
                app: .init(bundleID: .captured("com.example.app"), name: .absent),
                window: .unavailable(reason: "permission_missing"),
                web: .browser(.init(
                    tabTitle: .captured(.init(
                        value: "A title",
                        truncated: true,
                        originalByteLength: 42
                    )),
                    url: .redacted(reason: "privacy_rule")
                ))
            ))
        ))
        let client = makeClient(createActivity: { input in
            guard case .json(let batch) = input.body, case .activityObservation(let observation)? = batch.records.first else {
                XCTFail("Expected an activity observation")
                return .undocumented(statusCode: 500, .init())
            }

            XCTAssertEqual(batch.deviceId, metadata.deviceRegistrationID.uuidString)
            XCTAssertEqual(observation.eventId, metadata.eventID.uuidString)
            XCTAssertEqual(observation.sequence, 7)
            XCTAssertEqual(observation.observedAt, metadata.observedAt)
            XCTAssertEqual(observation.timezoneId, .asiaSeoul)
            XCTAssertEqual(observation.utcOffsetMinutes, 540)
            XCTAssertEqual(observation.recordType, .activityObservation)

            guard case .detailed(let context) = observation.context else {
                XCTFail("Expected detailed context")
                return .undocumented(statusCode: 500, .init())
            }
            guard case .captured(let bundleID) = context.app.bundleId else {
                XCTFail("Expected captured bundle ID")
                return .undocumented(statusCode: 500, .init())
            }
            XCTAssertEqual(bundleID.value, "com.example.app")
            guard case .absent = context.app.name else {
                XCTFail("Expected absent app name")
                return .undocumented(statusCode: 500, .init())
            }
            guard case .unavailable(let window) = context.window else {
                XCTFail("Expected unavailable window")
                return .undocumented(statusCode: 500, .init())
            }
            XCTAssertEqual(window.reason, "permission_missing")
            guard case .browser(let browser) = context.web,
                  case .captured(let title) = browser.tabTitle,
                  case .redacted(let url) = browser.url else {
                XCTFail("Expected captured title and redacted URL")
                return .undocumented(statusCode: 500, .init())
            }
            XCTAssertEqual(title.value, "A title")
            XCTAssertEqual(title.truncated, true)
            XCTAssertEqual(title.originalByteLength, 42)
            XCTAssertEqual(url.reason, "privacy_rule")

            return .accepted(.init(body: .json(.init(
                batchId: metadata.eventID.uuidString,
                status: .accepted
            ))))
        })

        let result = try await client.createActivity(record)

        XCTAssertEqual(result, ActivityBatchResult(batchID: metadata.eventID))
    }

    func testCreateActivityMapsOpaqueObservation() async throws {
        let metadata = makeActivityMetadata()
        let client = makeClient(createActivity: { input in
            guard case .json(let batch) = input.body, case .activityObservation(let observation)? = batch.records.first,
                  case .opaque(let context) = observation.context else {
                XCTFail("Expected opaque activity observation")
                return .undocumented(statusCode: 500, .init())
            }
            XCTAssertEqual(context.kind, .opaque)
            return .accepted(.init(body: .json(.init(
                batchId: metadata.eventID.uuidString,
                status: .accepted
            ))))
        })

        _ = try await client.createActivity(.observation(.init(
            metadata: metadata,
            context: .opaque
        )))
    }

    func testCreateActivityMapsNonBrowserAndOptionalTextLength() async throws {
        let metadata = makeActivityMetadata()
        let client = makeClient(createActivity: { input in
            guard case .json(let batch) = input.body, case .activityObservation(let observation)? = batch.records.first,
                  case .detailed(let context) = observation.context,
                  case .unavailable(let bundleID) = context.app.bundleId,
                  case .captured(let name) = context.app.name,
                  case .captured(let window) = context.window,
                  case .notApplicable = context.web else {
                XCTFail("Expected non-browser detailed context")
                return .undocumented(statusCode: 500, .init())
            }
            XCTAssertEqual(bundleID.reason, "bundle_unavailable")
            XCTAssertEqual(name.value, "Example")
            XCTAssertEqual(window.title.value, "Window")
            XCTAssertNil(window.title.originalByteLength)

            let encoded = try JSONEncoder().encode(observation)
            let object = try XCTUnwrap(
                JSONSerialization.jsonObject(with: encoded) as? [String: Any]
            )
            XCTAssertEqual(object["recordType"] as? String, "activity_observation")
            let contextObject = try XCTUnwrap(object["context"] as? [String: Any])
            let windowObject = try XCTUnwrap(contextObject["window"] as? [String: Any])
            let titleObject = try XCTUnwrap(windowObject["title"] as? [String: Any])
            XCTAssertNil(titleObject["originalByteLength"])
            XCTAssertEqual(contextObject["kind"] as? String, "detailed")
            let webObject = try XCTUnwrap(contextObject["web"] as? [String: Any])
            XCTAssertEqual(webObject["kind"] as? String, "not_applicable")

            return .accepted(.init(body: .json(.init(
                batchId: metadata.eventID.uuidString,
                status: .accepted
            ))))
        })

        _ = try await client.createActivity(.observation(.init(
            metadata: metadata,
            context: .detailed(.init(
                app: .init(
                    bundleID: .unavailable(reason: "bundle_unavailable"),
                    name: .captured("Example")
                ),
                window: .captured(title: .init(value: "Window")),
                web: .notApplicable
            ))
        )))
    }

    func testCreateActivityMapsRemainingDetailedValueStates() async throws {
        let metadata = makeActivityMetadata()
        let redactedTitleClient = makeClient(createActivity: { input in
            guard case .json(let batch) = input.body, case .activityObservation(let observation)? = batch.records.first,
                  case .detailed(let context) = observation.context,
                  case .absent = context.app.bundleId,
                  case .unavailable(let name) = context.app.name,
                  case .absent = context.window,
                  case .browser(let browser) = context.web,
                  case .redacted(let title) = browser.tabTitle,
                  case .captured(let url) = browser.url else {
                XCTFail("Expected remaining detailed value states")
                return .undocumented(statusCode: 500, .init())
            }
            XCTAssertEqual(name.reason, "name_unavailable")
            XCTAssertEqual(title.reason, "title_private")
            XCTAssertEqual(url.value, "https://example.com")
            return .accepted(.init(body: .json(.init(
                batchId: metadata.eventID.uuidString,
                status: .accepted
            ))))
        })
        let unavailableTitleAbsentURLClient = makeClient(createActivity: { input in
            guard case .json(let batch) = input.body, case .activityObservation(let observation)? = batch.records.first,
                  case .detailed(let context) = observation.context,
                  case .browser(let browser) = context.web,
                  case .unavailable(let title) = browser.tabTitle,
                  case .absent = browser.url else {
                XCTFail("Expected unavailable tab title and absent URL")
                return .undocumented(statusCode: 500, .init())
            }
            XCTAssertEqual(title.reason, "automation_denied")

            let encoded = try JSONEncoder().encode(observation)
            let object = try XCTUnwrap(
                JSONSerialization.jsonObject(with: encoded) as? [String: Any]
            )
            XCTAssertEqual(object["recordType"] as? String, "activity_observation")
            let contextObject = try XCTUnwrap(object["context"] as? [String: Any])
            XCTAssertEqual(contextObject["kind"] as? String, "detailed")
            let webObject = try XCTUnwrap(contextObject["web"] as? [String: Any])
            XCTAssertEqual(webObject["kind"] as? String, "browser")
            let titleObject = try XCTUnwrap(webObject["tabTitle"] as? [String: Any])
            XCTAssertEqual(titleObject["status"] as? String, "unavailable")
            XCTAssertEqual(titleObject["reason"] as? String, "automation_denied")
            let urlObject = try XCTUnwrap(webObject["url"] as? [String: Any])
            XCTAssertEqual(urlObject["status"] as? String, "absent")
            return .accepted(.init(body: .json(.init(
                batchId: metadata.eventID.uuidString,
                status: .accepted
            ))))
        })

        _ = try await redactedTitleClient.createActivity(.observation(.init(
            metadata: metadata,
            context: .detailed(.init(
                app: .init(
                    bundleID: .absent,
                    name: .unavailable(reason: "name_unavailable")
                ),
                window: .absent,
                web: .browser(.init(
                    tabTitle: .redacted(reason: "title_private"),
                    url: .captured("https://example.com")
                ))
            ))
        )))
        _ = try await unavailableTitleAbsentURLClient.createActivity(.observation(.init(
            metadata: metadata,
            context: .detailed(.init(
                app: .init(bundleID: .absent, name: .absent),
                window: .absent,
                web: .browser(.init(
                    tabTitle: .unavailable(reason: "automation_denied"),
                    url: .absent
                ))
            ))
        )))
    }

    func testCreateActivityMapsCollectionStateChange() async throws {
        let metadata = makeActivityMetadata()
        let client = makeClient(createActivity: { input in
            guard case .json(let batch) = input.body, case .collectionStateChanged(let change)? = batch.records.first else {
                XCTFail("Expected collection state change")
                return .undocumented(statusCode: 500, .init())
            }
            XCTAssertEqual(batch.deviceId, metadata.deviceRegistrationID.uuidString)
            XCTAssertEqual(change.eventId, metadata.eventID.uuidString)
            XCTAssertEqual(change.recordType, .collectionStateChanged)
            XCTAssertEqual(change.state, .suspended)
            XCTAssertEqual(change.reason, "system_sleep")
            XCTAssertEqual(change.sequence, metadata.sequence)
            XCTAssertEqual(change.observedAt, metadata.observedAt)
            XCTAssertEqual(change.timezoneId, .asiaSeoul)
            XCTAssertEqual(change.utcOffsetMinutes, metadata.utcOffsetMinutes)
            return .accepted(.init(body: .json(.init(
                batchId: metadata.eventID.uuidString,
                status: .accepted
            ))))
        })

        _ = try await client.createActivity(.collectionStateChanged(.init(
            metadata: metadata,
            state: .suspended,
            reason: "system_sleep"
        )))
    }

    func testCreateActivityReturnsSameServerResultForExplicitRetry() async throws {
        let metadata = makeActivityMetadata()
        let calls = CallCounter()

        let client = makeClient(createActivity: { _ in
            await calls.increment()
            return .accepted(.init(body: .json(.init(
                batchId: metadata.eventID.uuidString,
                status: .accepted
            ))))
        })
        let record = ActivityRecord.observation(.init(
            metadata: metadata,
            context: .opaque
        ))

        let first = try await client.createActivity(record)
        let retry = try await client.createActivity(record)

        XCTAssertEqual(first, retry)
        XCTAssertEqual(first.batchID, metadata.eventID)
        let callCount = await calls.value()
        XCTAssertEqual(callCount, 2)
    }

    func testCreateActivityRejectsInvalidOrMismatchedResponseEventID() async {
        let metadata = makeActivityMetadata()
        let invalidClient = makeClient(createActivity: { _ in
            .accepted(.init(body: .json(.init(
                batchId: "not-a-uuid",

                status: .accepted
            ))))
        })
        let mismatchedClient = makeClient(createActivity: { _ in
            .accepted(.init(body: .json(.init(
                batchId: UUID().uuidString,
                status: .accepted
            ))))
        })
        let record = ActivityRecord.observation(.init(
            metadata: metadata,
            context: .opaque
        ))

        await assertAPIError(.unexpectedResponse(statusCode: 202)) {
            _ = try await invalidClient.createActivity(record)
        }
        await assertAPIError(.unexpectedResponse(statusCode: 202)) {
            _ = try await mismatchedClient.createActivity(record)
        }
    }

    func testBatchUnauthorizedLeavesTokenOwnershipToAuthCoordinator() async throws {
        let metadata = makeActivityMetadata()
        let tokenStore = MemoryAccessTokenStore(token: .init(
            value: "stored-token",
            expiresAt: now.addingTimeInterval(60)
        ))
        let client = makeClient(
            tokenStore: tokenStore,
            createActivity: { _ in
                .unauthorized(.init(body: .json(makeErrorResponse(
                    code: 401,
                    status: "AUTH_INVALID_ACCESS_TOKEN",
                    message: "unauthorized"
                ))))
            }
        )

        await assertAPIError(.authenticationRequired) {
            _ = try await client.createActivity(.observation(.init(
                metadata: metadata,
                context: .opaque
            )))
        }
        let storedToken = await tokenStore.currentToken()
        XCTAssertNotNil(storedToken)
    }

    func testCreateActivityPreservesAuthenticationRequiredWhenTokenDeleteFails() async {
        let tokenStore = FailingDeleteTokenStore()
        let client = makeClient(
            tokenStore: tokenStore,
            createActivity: { _ in
                .unauthorized(.init(body: .json(makeErrorResponse(
                    code: 401,
                    status: "AUTH_INVALID_ACCESS_TOKEN",
                    message: "unauthorized"
                ))))
            }
        )

        await assertAPIError(.authenticationRequired) {
            _ = try await client.createActivity(.observation(.init(
                metadata: self.makeActivityMetadata(),
                context: .opaque
            )))
        }
        let deleteCallCount = await tokenStore.deleteCallCount()
        XCTAssertEqual(deleteCallCount, 0)
    }

    func testCreateActivityMapsDeviceNotFound() async {
        let metadata = makeActivityMetadata()
        let client = makeClient(createActivity: { _ in
            .notFound(.init(body: .json(makeErrorResponse(
                code: 404,
                status: "ACTIVITY_DEVICE_NOT_FOUND",
                message: "device not found"
            ))))
        })

        await assertAPIError(.activityDeviceNotFound) {
            _ = try await client.createActivity(.observation(.init(
                metadata: metadata,
                context: .opaque
            )))
        }
    }

    func testCreateActivityMapsBothConflictReasonsWithoutRetrying() async {
        let metadata = makeActivityMetadata()
        let cases: [(String, MosemoAPIError)] = [
            ("ACTIVITY_EVENT_ID_CONFLICT", .unexpectedResponse(statusCode: 409)),
            ("ACTIVITY_SEQUENCE_CONFLICT", .unexpectedResponse(statusCode: 409)),
        ]

        for (_, expectedError) in cases {
            let calls = CallCounter()
            let client = makeClient(createActivity: { _ in
                await calls.increment()
                return .undocumented(statusCode: 409, .init())
            })

            await assertAPIError(expectedError) {
                _ = try await client.createActivity(.observation(.init(
                    metadata: metadata,
                    context: .opaque
                )))
            }
            let callCount = await calls.value()
            XCTAssertEqual(callCount, 1)
        }
    }

    func testCreateActivityMapsValidationServerAndUndocumentedErrors() async {
        let metadata = makeActivityMetadata()
        let record = ActivityRecord.observation(.init(
            metadata: metadata,
            context: .opaque
        ))
        let validationClient = makeClient(createActivity: { _ in
            .unprocessableContent(.init(body: .json(makeErrorResponse(
                code: 422,
                status: "INVALID_ARGUMENT",
                message: "validation failed"
            ))))
        })
        let serverClient = makeClient(createActivity: { _ in
            .internalServerError(.init(body: .json(makeErrorResponse(
                code: 500,
                status: "INTERNAL_SERVER_ERROR",
                message: "server error"
            ))))
        })
        let undocumentedClient = makeClient(createActivity: { _ in
            .undocumented(statusCode: 503, .init())
        })
        let methodClient = makeClient(createActivity: { _ in
            .methodNotAllowed(.init(body: .json(makeErrorResponse(
                code: 405,
                status: "REQUEST_METHOD_NOT_ALLOWED",
                message: "method not allowed"
            ))))
        })

        await assertAPIError(.validationFailed) {
            _ = try await validationClient.createActivity(record)
        }
        await assertAPIError(.retryableServerError(statusCode: 500, retryAfter: nil)) {
            _ = try await serverClient.createActivity(record)
        }
        await assertAPIError(.retryableServerError(statusCode: 503, retryAfter: nil)) {
            _ = try await undocumentedClient.createActivity(record)
        }
        await assertAPIError(.unexpectedResponse(statusCode: 405)) {
            _ = try await methodClient.createActivity(record)
        }
    }

    func testCreateActivityPreservesRetryAfterForUndocumentedRateLimit() async {
        let metadata = makeActivityMetadata()
        let record = ActivityRecord.observation(.init(metadata: metadata, context: .opaque))
        let client = makeClient(createActivity: { _ in
            .undocumented(statusCode: 429, .init(headerFields: [HTTPField.Name("Retry-After")!: "4"]))
        })

        await assertAPIError(.retryableServerError(statusCode: 429, retryAfter: 4)) {
            _ = try await client.createActivity(record)
        }
    }

    func testCreateActivityPreservesRetryAfterForServiceUnavailable() async {
        let metadata = makeActivityMetadata()
        let record = ActivityRecord.observation(.init(metadata: metadata, context: .opaque))
        let client = makeClient(createActivity: { _ in
            .serviceUnavailable(.init(
                headers: .init(retryAfter: ._1),
                body: .json(makeErrorResponse(code: 503, status: "BUSY", message: "retry later"))
            ))
        })

        await assertAPIError(.retryableServerError(statusCode: 503, retryAfter: 1)) {
            _ = try await client.createActivity(record)
        }
    }

    func testCreateActivityMapsTransportErrorsWithoutRetrying() async {
        let metadata = makeActivityMetadata()
        let record = ActivityRecord.observation(.init(
            metadata: metadata,
            context: .opaque
        ))
        let timeoutCalls = CallCounter()
        let timeoutClient = makeClient(createActivity: { _ in
            await timeoutCalls.increment()
            throw URLError(.timedOut)
        })
        let networkCalls = CallCounter()
        let networkClient = makeClient(createActivity: { _ in
            await networkCalls.increment()
            throw URLError(.notConnectedToInternet)
        })

        await assertAPIError(.timedOut) {
            _ = try await timeoutClient.createActivity(record)
        }
        await assertAPIError(.networkUnavailable) {
            _ = try await networkClient.createActivity(record)
        }
        let timeoutCallCount = await timeoutCalls.value()
        let networkCallCount = await networkCalls.value()
        XCTAssertEqual(timeoutCallCount, 1)
        XCTAssertEqual(networkCallCount, 1)
    }

    func testAuthenticationMiddlewareAddsBearerHeader() async throws {
        let tokenStore = MemoryAccessTokenStore(token: .init(
            value: "header-token",
            expiresAt: now.addingTimeInterval(60)
        ))
        let recorder = HeaderRecorder()
        let middleware = BearerAuthenticationMiddleware(
            tokenStore: tokenStore,
            now: { self.now }
        )

        _ = try await middleware.intercept(
            HTTPRequest(method: .get, scheme: "https", authority: "api.test", path: "/me"),
            body: nil,
            baseURL: baseURL,
            operationID: "get-me"
        ) { request, _, _ in
            await recorder.record(request.headerFields[.authorization])
            return (HTTPResponse(status: .ok), nil)
        }

        let authorization = await recorder.authorization()
        XCTAssertEqual(authorization, "Bearer header-token")
    }

    func testAuthenticationMiddlewareDeletesExpiredToken() async {
        let tokenStore = MemoryAccessTokenStore(token: .init(
            value: "expired-token",
            expiresAt: now
        ))
        let middleware = BearerAuthenticationMiddleware(
            tokenStore: tokenStore,
            now: { self.now }
        )

        await assertAPIError(.authenticationRequired) {
            _ = try await middleware.intercept(
                HTTPRequest(method: .get, scheme: "https", authority: "api.test", path: "/me"),
                body: nil,
                baseURL: self.baseURL,
                operationID: "get-me"
            ) { _, _, _ in
                XCTFail("Expired credentials must stop before transport")
                return (HTTPResponse(status: .ok), nil)
            }
        }
        let storedToken = await tokenStore.currentToken()
        XCTAssertNil(storedToken)
    }

    func testSignOutDeletesToken() async throws {
        let tokenStore = MemoryAccessTokenStore(token: .init(
            value: "stored-token",
            expiresAt: now.addingTimeInterval(60)
        ))
        let client = makeClient(tokenStore: tokenStore)

        try await client.signOut()

        let storedToken = await tokenStore.currentToken()
        XCTAssertNil(storedToken)
    }

    func testKeychainStoreRoundTrip() async throws {
        let store = KeychainAccessTokenStore(
            service: "io.mosemo.app.tests.\(UUID().uuidString)",
            account: "access-token"
        )
        let token = StoredAccessToken(
            value: "keychain-test-token",
            expiresAt: now.addingTimeInterval(60)
        )

        try await store.save(token)
        let loadedToken = try await store.load()
        XCTAssertEqual(loadedToken, token)
        try await store.delete()
        let deletedToken = try await store.load()
        XCTAssertNil(deletedToken)
    }

    func testPKCEUsesRFC7636Example() throws {
        let verifier = "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"

        XCTAssertEqual(
            try PKCE.codeChallenge(for: verifier),
            "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM"
        )
    }

    func testGeneratedPKCEVerifierMeetsContract() throws {
        let verifier = try PKCE.makeCodeVerifier()

        XCTAssertEqual(verifier.count, 43)
        XCTAssertEqual(try PKCE.codeChallenge(for: verifier).count, 43)
    }

    func testKakaoLoginURLContainsOnlyPKCEParameters() throws {
        let challenge = String(repeating: "a", count: 43)
        let client = makeClient()

        let url = try client.makeKakaoLoginURL(codeChallenge: challenge)
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)

        XCTAssertEqual(url.path, "/api/v1/auth/kakao/login")
        XCTAssertEqual(components?.queryItems, [
            URLQueryItem(name: "code_challenge", value: challenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
        ])
    }

    func testAuthenticationCallbackParsesSingleCode() throws {
        let url = URL(string: "io.mosemo.app:/auth/callback?code=one-time-code")!

        XCTAssertEqual(
            try AuthenticationCallback.authorizationCode(from: url),
            "one-time-code"
        )
    }

    func testAuthenticationCallbackMapsAccessDenied() {
        let url = URL(string: "io.mosemo.app:/auth/callback?error=access_denied")!

        XCTAssertThrowsError(try AuthenticationCallback.authorizationCode(from: url)) {
            XCTAssertEqual($0 as? AuthenticationCallbackError, .cancelled)
        }
    }

    func testAuthenticationCallbackMapsProviderFailure() {
        let url = URL(string: "io.mosemo.app:/auth/callback?error=server_error")!

        XCTAssertThrowsError(try AuthenticationCallback.authorizationCode(from: url)) {
            XCTAssertEqual($0 as? AuthenticationCallbackError, .authenticationFailed)
        }
    }

    func testAuthenticationCallbackRejectsWrongPathAndDuplicateCode() {
        let wrongPath = URL(string: "io.mosemo.app:/wrong?code=code")!
        let duplicate = URL(string: "io.mosemo.app:/auth/callback?code=one&code=two")!

        for url in [wrongPath, duplicate] {
            XCTAssertThrowsError(try AuthenticationCallback.authorizationCode(from: url)) {
                XCTAssertEqual($0 as? AuthenticationCallbackError, .invalidCallback)
            }
        }
    }

    func testListLabelsMapsActiveAndArchivedEntriesFromAuthenticatedResponse() async throws {
        let activeLabelID = UUID(uuidString: "11111111-1111-1111-1111-111111111111")!
        let archivedLabelID = UUID(uuidString: "22222222-2222-2222-2222-222222222222")!
        let recorder = RequestRecorder()
        let body = Data(#"""
        [
          {"id":"11111111-1111-1111-1111-111111111111","displayName":"코딩","createdAt":"2026-09-20T00:00:00Z","updatedAt":"2026-09-25T00:00:00Z","archivedAt":null},
          {"id":"22222222-2222-2222-2222-222222222222","displayName":"옛 라벨","createdAt":"2026-09-20T00:00:00Z","updatedAt":"2026-09-26T00:00:00Z","archivedAt":"2026-09-27T00:00:00Z"}
        ]
        """#.utf8)
        let transport = RecordingClientTransport { request, requestBody, baseURL, operationID in
            await recorder.record(request: request, hasBody: requestBody != nil,
                                  baseURL: baseURL, operationID: operationID)
            return (HTTPResponse(status: .ok, headerFields: [.contentType: "application/json"]), HTTPBody(body))
        }
        let client = makeTransportClient(
            tokenStore: MemoryAccessTokenStore(token: .init(
                value: "review-token",
                expiresAt: now.addingTimeInterval(60)
            )),
            transport: transport
        )

        let labels = try await client.listLabels()

        XCTAssertEqual(labels, [
            LabelCatalogEntry(id: activeLabelID, displayName: "코딩", archivedAt: nil),
            LabelCatalogEntry(
                id: archivedLabelID,
                displayName: "옛 라벨",
                archivedAt: Date(timeIntervalSince1970: 1_790_467_200)
            ),
        ])
        let requests = await recorder.requests()
        XCTAssertEqual(requests.map(\.request.path), ["/api/v1/labels"])
        XCTAssertEqual(requests.map(\.operationID), ["labelsList"])
        XCTAssertEqual(requests[0].request.headerFields[.authorization], "Bearer review-token")
    }

    func testListLabelsClearsTokenOnUnauthorizedResponse() async throws {
        let tokenStore = MemoryAccessTokenStore(token: .init(
            value: "expired-token",
            expiresAt: now.addingTimeInterval(60)
        ))
        let transport = RecordingClientTransport { _, _, _, _ in
            let error = Data(#"{"error":{"code":401,"details":[],"message":"Invalid or expired access token","status":"AUTH_INVALID_ACCESS_TOKEN"}}"#.utf8)
            return (HTTPResponse(status: .unauthorized, headerFields: [.contentType: "application/json"]), HTTPBody(error))
        }
        let client = makeTransportClient(tokenStore: tokenStore, transport: transport)

        await assertAPIError(.authenticationRequired) {
            _ = try await client.listLabels()
        }

        let storedToken = await tokenStore.currentToken()
        XCTAssertNil(storedToken)
    }

    func testLabelTimelineUsesSelectedDateAndMapsPendingSegment() async throws {
        let tokenStore = MemoryAccessTokenStore(token: .init(
            value: "review-token",
            expiresAt: now.addingTimeInterval(60)
        ))
        let recorder = RequestRecorder()
        let body = Data(#"""
        [{"itemType":"activity_group","groupVersion":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","startedAt":"2026-09-26T00:00:00Z","endedAt":"2026-09-26T00:05:00Z","state":"pending","selection":null,"segments":[{"id":"11111111-1111-1111-1111-111111111111","segmentVersion":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb","startedAt":"2026-09-26T00:00:00Z","endedAt":"2026-09-26T00:05:00Z","lastObservedAt":"2026-09-26T00:04:00Z","context":{"kind":"detailed","app":{"bundleId":{"status":"absent"},"name":{"status":"captured","value":"Xcode"}},"window":{"status":"captured","title":{"status":"captured","value":"Editor.swift"}},"web":{"kind":"not_applicable"}}}]}]
        """#.utf8)
        let transport = RecordingClientTransport { request, requestBody, baseURL, operationID in
            await recorder.record(request: request, hasBody: requestBody != nil,
                                  baseURL: baseURL, operationID: operationID)
            return (HTTPResponse(status: .ok, headerFields: [.contentType: "application/json"]), HTTPBody(body))
        }
        let client = makeTransportClient(tokenStore: tokenStore, transport: transport)

        let segments = try await client.pendingLabelSegments(day: TimelineDate(year: 2026, month: 9, day: 26))

        XCTAssertEqual(segments.count, 1)
        XCTAssertEqual(segments[0].id.uuidString, "11111111-1111-1111-1111-111111111111")
        XCTAssertEqual(segments[0].version, String(repeating: "b", count: 64))
        XCTAssertEqual(segments[0].sourceGroupVersion, String(repeating: "a", count: 64))
        XCTAssertEqual(segments[0].appName, "Xcode")
        XCTAssertEqual(segments[0].title, "Editor.swift")
        let requests = await recorder.requests()
        XCTAssertEqual(requests.map(\.request.path), ["/api/v1/activities/label-timeline?date=2026-09-26"])
        XCTAssertEqual(requests.map(\.operationID), ["activitiesGetLabelTimeline"])
        XCTAssertEqual(requests[0].request.headerFields[.authorization], "Bearer review-token")
    }

    func testReviewPreservesWebContextWithoutWindowFallback() async throws {
        let tokenStore = MemoryAccessTokenStore(token: .init(value: "review-token", expiresAt: now.addingTimeInterval(60)))
        let webValues = [
            #"{"kind":"browser","tabTitle":{"status":"captured","value":"Tab title"},"url":{"status":"captured","value":"https://Example.com/path?q=a%20b#anchor"}}"#,
            #"{"kind":"browser","tabTitle":{"status":"unavailable","reason":"not_supported"},"url":{"status":"captured","value":"https://example.com/only-url"}}"#,
            #"{"kind":"browser","tabTitle":{"status":"captured","value":"Only title"},"url":{"status":"unavailable","reason":"not_supported"}}"#,
            #"{"kind":"not_applicable"}"#,
        ]
        let segments = webValues.enumerated().map { index, web in
            """
            {"id":"00000000-0000-0000-0000-00000000000\(index + 1)","segmentVersion":"\(String(repeating: "b", count: 64))","startedAt":"2026-09-26T00:00:00Z","endedAt":"2026-09-26T00:05:00Z","lastObservedAt":"2026-09-26T00:04:00Z","context":{"kind":"detailed","app":{"bundleId":{"status":"absent"},"name":{"status":"captured","value":"Chrome"}},"window":{"status":"captured","title":{"status":"captured","value":"Window title"}},"web":\(web)}}
            """
        }.joined(separator: ",")
        let body = Data("""
        [{"itemType":"activity_group","groupVersion":"\(String(repeating: "a", count: 64))","startedAt":"2026-09-26T00:00:00Z","endedAt":"2026-09-26T00:05:00Z","state":"pending","selection":null,"segments":[\(segments)]}]
        """.utf8)
        let recorder = RequestRecorder()
        let transport = RecordingClientTransport { request, requestBody, baseURL, operationID in
            await recorder.record(request: request, hasBody: requestBody != nil, baseURL: baseURL, operationID: operationID)
            return (HTTPResponse(status: .ok, headerFields: [.contentType: "application/json"]), HTTPBody(body))
        }
        let result = try await makeTransportClient(tokenStore: tokenStore, transport: transport)
            .pendingLabelSegments(day: TimelineDate(year: 2026, month: 9, day: 26))
        XCTAssertEqual(result.map(\.context), [
            .web(title: "Tab title", url: "https://Example.com/path?q=a%20b#anchor"),
            .web(title: nil, url: "https://example.com/only-url"),
            .web(title: "Only title", url: nil),
            .app(title: "Window title"),
        ])
        let requests = await recorder.requests()
        XCTAssertEqual(requests.first?.request.headerFields[.authorization], "Bearer review-token")
    }

    func testLabelStateMapsReadyAndUnclassifiedProposals() async throws {
        let segmentID = UUID(uuidString: "11111111-1111-1111-1111-111111111111")!
        let labelID = UUID(uuidString: "22222222-2222-2222-2222-222222222222")!
        let version = String(repeating: "a", count: 64)
        let responses: [(String, RemoteLabelProposal)] = [
            (#"{"status":"ready","selection":{"kind":"label","labelId":"22222222-2222-2222-2222-222222222222"},"suggestedAt":"2026-09-27T00:00:00Z","strength":"weak"}"#, .readyLabel(labelID, strength: .weak)),
            (#"{"status":"ready","selection":{"kind":"label","labelId":"22222222-2222-2222-2222-222222222222"},"suggestedAt":"2026-09-27T00:00:00Z","strength":"strong"}"#, .readyLabel(labelID, strength: .strong)),
            (#"{"status":"ready","selection":{"kind":"label","labelId":"22222222-2222-2222-2222-222222222222"},"suggestedAt":"2026-09-27T00:00:00Z","strength":null}"#, .readyLabel(labelID, strength: .strong)),
            (#"{"status":"ready","selection":{"kind":"label","labelId":"22222222-2222-2222-2222-222222222222"},"suggestedAt":"2026-09-27T00:00:00Z","strength":"other"}"#, .readyLabel(labelID, strength: .strong)),
            (#"{"status":"ready","selection":{"kind":"unclassified"},"suggestedAt":"2026-09-27T00:00:00Z","strength":null}"#, .readyUnclassified),
            (#"{"status":"ready","selection":{"kind":"unclassified"},"suggestedAt":"2026-09-27T00:00:00Z","strength":"weak"}"#, .readyUnclassified),
            (#"{"status":"waiting"}"#, .waiting),
            (#"{"status":"processing"}"#, .processing),
            (#"{"status":"failed"}"#, .failed),
        ]
        for (proposalJSON, expected) in responses {
            let responseJSON = #"{"segmentId":"11111111-1111-1111-1111-111111111111","segmentVersion":""#
                + version + #"","state":"pending","proposal":"# + proposalJSON + "}"
            let transport = RecordingClientTransport { _, _, _, _ in
                (HTTPResponse(status: .ok, headerFields: [.contentType: "application/json"]),
                 HTTPBody(Data(responseJSON.utf8)))
            }
            let client = makeTransportClient(
                tokenStore: MemoryAccessTokenStore(token: .init(value: "review-token", expiresAt: now.addingTimeInterval(60))),
                transport: transport
            )

            let state = try await client.labelState(segmentID: segmentID)

            XCTAssertEqual(state, .pending(id: segmentID, version: version, proposal: expected))
        }
    }

    func testLabelStateMapsCurrentConfirmedSelectionForConflictReview() async throws {
        let segmentID = UUID(uuidString: "11111111-1111-1111-1111-111111111111")!
        let labelID = UUID(uuidString: "22222222-2222-2222-2222-222222222222")!
        let version = String(repeating: "a", count: 64)
        let body = Data(#"{"segmentId":"11111111-1111-1111-1111-111111111111","segmentVersion":"\#(version)","state":"confirmed","selection":{"kind":"label","labelId":"22222222-2222-2222-2222-222222222222"},"proposal":null,"confirmedAt":"2026-09-28T00:00:00Z","updatedAt":"2026-09-28T00:00:00Z"}"#.utf8)
        let transport = RecordingClientTransport { _, _, _, _ in
            (HTTPResponse(status: .ok, headerFields: [.contentType: "application/json"]), HTTPBody(body))
        }
        let client = makeTransportClient(
            tokenStore: MemoryAccessTokenStore(token: .init(value: "review-token", expiresAt: now.addingTimeInterval(60))),
            transport: transport
        )

        let state = try await client.labelState(segmentID: segmentID)

        XCTAssertEqual(state, .confirmed(id: segmentID, version: version, selection: .label(labelID)))
    }

    func testLabelTimelineIgnoresConfirmedOpenOpaqueAndCaptureGapItems() async throws {
        let body = Data(#"""
        [
          {"itemType":"activity_group","groupVersion":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","startedAt":"2026-09-26T00:00:00Z","endedAt":"2026-09-26T00:05:00Z","state":"confirmed","selection":{"kind":"label","labelId":"22222222-2222-2222-2222-222222222222","displayName":"코딩"},"segments":[{"id":"11111111-1111-1111-1111-111111111111","segmentVersion":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb","startedAt":"2026-09-26T00:00:00Z","endedAt":"2026-09-26T00:05:00Z","lastObservedAt":"2026-09-26T00:04:00Z","context":{"kind":"detailed","app":{"bundleId":{"status":"absent"},"name":{"status":"captured","value":"Xcode"}},"window":{"status":"absent"},"web":{"kind":"not_applicable"}}}]},
          {"itemType":"in_progress_activity","id":"33333333-3333-3333-3333-333333333333","startedAt":"2026-09-26T00:05:00Z","endedAt":null,"lastObservedAt":"2026-09-26T00:06:00Z","context":{"kind":"detailed","app":{"bundleId":{"status":"absent"},"name":{"status":"captured","value":"Xcode"}},"window":{"status":"absent"},"web":{"kind":"not_applicable"}}},
          {"itemType":"opaque_activity","id":"44444444-4444-4444-4444-444444444444","startedAt":"2026-09-26T00:06:00Z","endedAt":null,"lastObservedAt":"2026-09-26T00:07:00Z","context":{"kind":"opaque"}},
          {"itemType":"capture_gap","id":"55555555-5555-5555-5555-555555555555","startedAt":"2026-09-26T00:07:00Z","endedAt":null,"reason":"paused"}
        ]
        """#.utf8)
        let transport = RecordingClientTransport { _, _, _, _ in
            (HTTPResponse(status: .ok, headerFields: [.contentType: "application/json"]), HTTPBody(body))
        }
        let client = makeTransportClient(
            tokenStore: MemoryAccessTokenStore(token: .init(value: "review-token", expiresAt: now.addingTimeInterval(60))),
            transport: transport
        )

        let segments = try await client.pendingLabelSegments(day: TimelineDate(year: 2026, month: 9, day: 26))

        XCTAssertTrue(segments.isEmpty)
    }

    func testBatchConfirmationSendsPerSegmentChoicesInOneAuthenticatedRequest() async throws {
        let segmentA = UUID(uuidString: "11111111-1111-1111-1111-111111111111")!
        let segmentB = UUID(uuidString: "33333333-3333-3333-3333-333333333333")!
        let label = UUID(uuidString: "22222222-2222-2222-2222-222222222222")!
        let firstVersion = String(repeating: "b", count: 64)
        let secondVersion = String(repeating: "c", count: 64)
        let recorder = JSONBodyRecorder()
        let response = Data(#"{"items":[{"segmentId":"11111111-1111-1111-1111-111111111111","segmentVersion":"\#(firstVersion)","state":"confirmed","selection":{"kind":"label","labelId":"22222222-2222-2222-2222-222222222222"},"proposal":null,"confirmedAt":"2026-09-28T00:00:00Z","updatedAt":"2026-09-28T00:00:00Z"},{"segmentId":"33333333-3333-3333-3333-333333333333","segmentVersion":"\#(secondVersion)","state":"confirmed","selection":{"kind":"unclassified"},"proposal":null,"confirmedAt":"2026-09-28T00:00:00Z","updatedAt":"2026-09-28T00:00:00Z"}]}"#.utf8)
        let transport = RecordingClientTransport { request, body, _, operationID in
            var data = Data()
            if let body {
                for try await chunk in body { data.append(contentsOf: chunk) }
            }
            await recorder.record(request: request, operationID: operationID, body: data)
            return (HTTPResponse(status: .ok, headerFields: [.contentType: "application/json"]), HTTPBody(response))
        }
        let client = makeTransportClient(
            tokenStore: MemoryAccessTokenStore(token: .init(value: "review-token", expiresAt: now.addingTimeInterval(60))),
            transport: transport
        )

        try await client.confirmSegmentLabels([
            .init(segmentID: segmentA, segmentVersion: firstVersion, selection: .label(label)),
            .init(segmentID: segmentB, segmentVersion: secondVersion, selection: .unclassified),
        ])

        let requests = await recorder.requests()
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(requests[0].request.path, "/api/v1/activities/label-confirmations")
        XCTAssertEqual(requests[0].operationID, "activitiesConfirmSegmentLabels")
        XCTAssertEqual(requests[0].request.headerFields[.authorization], "Bearer review-token")
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: requests[0].body) as? [String: Any])
        let items = try XCTUnwrap(json["items"] as? [[String: Any]])
        XCTAssertEqual(items.count, 2)
        XCTAssertEqual(items.map { $0["segmentId"] as? String }, [segmentA, segmentB].map { $0.uuidString.lowercased() })
        XCTAssertEqual(items.map { ($0["selection"] as? [String: Any])?["kind"] as? String }, ["label", "unclassified"])
        XCTAssertEqual((items[0]["selection"] as? [String: Any])?["labelId"] as? String, label.uuidString.lowercased())
    }

    func testBatchConfirmationMapsPriorSelectionConflictAndFailedItem() async throws {
        let body = Data(#"{"error":{"code":409,"status":"LABELING_CONFIRMATION_CONFLICT","message":"conflict","details":[{"loc":["body","items",1,"selection"],"msg":"conflict","type":"labeling_confirmation_conflict"}]}}"#.utf8)
        let transport = RecordingClientTransport { _, _, _, _ in
            (HTTPResponse(status: .conflict, headerFields: [.contentType: "application/json"]), HTTPBody(body))
        }
        let client = makeTransportClient(
            tokenStore: MemoryAccessTokenStore(token: .init(value: "review-token", expiresAt: now.addingTimeInterval(60))),
            transport: transport
        )

        do {
            try await client.confirmSegmentLabels([
                .init(segmentID: UUID(), segmentVersion: String(repeating: "a", count: 64), selection: .unclassified)
            ])
            XCTFail("Expected conflict")
        } catch let error as LabelConfirmationRejection {
            XCTAssertEqual(error.reason, .priorConfirmationConflict)
            XCTAssertEqual(error.failedIndex, 1)
        }
    }

    func testBatchConfirmationMapsLabelingRejectionStatusesToSpecificReasons() async throws {
        let cases: [(HTTPResponse.Status, String, LabelConfirmationRejectionReason)] = [
            (.notFound, "LABELING_SEGMENT_NOT_FOUND", .segmentNotFound),
            (.conflict, "LABELING_SEGMENT_NOT_LABELABLE", .segmentNotLabelable),
            (.conflict, "LABELING_SEGMENT_CHANGED", .segmentChanged),
            (.conflict, "LABELING_CONFIRMATION_CONFLICT", .priorConfirmationConflict),
            (.unprocessableContent, "INVALID_ARGUMENT", .validationFailed),
        ]
        for (httpStatus, status, expected) in cases {
            let body = Data(#"{"error":{"code":\#(httpStatus.code),"status":"\#(status)","message":"rejected","details":[{"loc":["body","items",0],"msg":"rejected","type":"\#(status.lowercased())"}]}}"#.utf8)
            let transport = RecordingClientTransport { _, _, _, _ in
                (HTTPResponse(status: httpStatus, headerFields: [.contentType: "application/json"]), HTTPBody(body))
            }
            let client = makeTransportClient(
                tokenStore: MemoryAccessTokenStore(token: .init(value: "review-token", expiresAt: now.addingTimeInterval(60))),
                transport: transport
            )

            do {
                try await client.confirmSegmentLabels([
                    .init(segmentID: UUID(), segmentVersion: String(repeating: "a", count: 64), selection: .unclassified)
                ])
                XCTFail("Expected rejection for \(status)")
            } catch let error as LabelConfirmationRejection {
                XCTAssertEqual(error.reason, expected, status)
                XCTAssertEqual(error.failedIndex, 0, status)
            }
        }
    }

    func testBatchConfirmationPreservesRetryAfterForTimelineContention() async throws {
        let body = Data(#"{"error":{"code":503,"status":"ACTIVITY_TIMELINE_BUSY","message":"busy","details":[]}}"#.utf8)
        let transport = RecordingClientTransport { _, _, _, _ in
            let fields: HTTPFields = [
                .contentType: "application/json",
                HTTPField.Name("Retry-After")!: "1",
            ]
            return (HTTPResponse(status: .serviceUnavailable, headerFields: fields), HTTPBody(body))
        }
        let client = makeTransportClient(
            tokenStore: MemoryAccessTokenStore(token: .init(value: "review-token", expiresAt: now.addingTimeInterval(60))),
            transport: transport
        )

        do {
            try await client.confirmSegmentLabels([
                .init(segmentID: UUID(), segmentVersion: String(repeating: "a", count: 64), selection: .unclassified)
            ])
            XCTFail("Expected contention")
        } catch let error as LabelConfirmationRejection {
            XCTAssertEqual(error.reason, .timelineBusy)
            XCTAssertEqual(error.retryAfter, 1)
        }
    }

    func testAuthenticateMapsOnlyDeletionPendingForbiddenToDeletionPending() async {
        let pending = makeClient(exchange: { _ in
            .forbidden(.init(body: .json(makeErrorResponse(
                code: 403,
                status: "AUTH_ACCOUNT_DELETION_PENDING",
                message: "Account deletion is in progress"
            ))))
        })
        let otherForbidden = makeClient(exchange: { _ in
            .forbidden(.init(body: .json(makeErrorResponse(
                code: 403,
                status: "OTHER_FORBIDDEN",
                message: "forbidden"
            ))))
        })

        await assertAPIError(.accountDeletionPending) {
            _ = try await pending.authenticate(
                authorizationCode: "one-time-code",
                codeVerifier: String(repeating: "a", count: 43)
            )
        }
        await assertAPIError(.unexpectedResponse(statusCode: 403)) {
            _ = try await otherForbidden.authenticate(
                authorizationCode: "one-time-code",
                codeVerifier: String(repeating: "a", count: 43)
            )
        }
    }

    func testDeleteAccountSendsAuthenticatedDeleteAndKeepsTokenOnSuccess() async throws {
        let recorder = RequestRecorder()
        let tokenStore = MemoryAccessTokenStore(token: .init(
            value: "delete-token", expiresAt: now.addingTimeInterval(60)
        ))
        let transport = RecordingClientTransport { request, body, baseURL, operationID in
            await recorder.record(request: request, hasBody: body != nil, baseURL: baseURL, operationID: operationID)
            return (HTTPResponse(status: .noContent), nil)
        }

        try await makeTransportClient(tokenStore: tokenStore, transport: transport).deleteAccount()

        let requests = await recorder.requests()
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(requests.first?.request.method, .delete)
        XCTAssertEqual(requests.first?.request.path, "/api/v1/accounts/me")
        XCTAssertEqual(requests.first?.request.headerFields[.authorization], "Bearer delete-token")
        let token = await tokenStore.currentToken()
        XCTAssertEqual(token?.value, "delete-token")
    }

    func testDeleteAccountMapsUnauthorizedBusyAndFailures() async throws {
        func errorBody(_ code: Int, _ status: String) -> HTTPBody {
            HTTPBody(Data(#"{"error":{"code":\#(code),"status":"\#(status)","message":"m","details":[]}}"#.utf8))
        }
        let json: HTTPFields = [.contentType: "application/json"]
        var busyFields = json
        busyFields[HTTPField.Name("Retry-After")!] = "1"

        let unauthorizedTokenStore = MemoryAccessTokenStore(token: .init(
            value: "delete-token", expiresAt: now.addingTimeInterval(60)
        ))
        await assertAPIError(.authenticationRequired) {
            try await self.makeTransportClient(tokenStore: unauthorizedTokenStore, transport: RecordingClientTransport { _, _, _, _ in
                (HTTPResponse(status: .unauthorized, headerFields: json), errorBody(401, "AUTH_INVALID_ACCESS_TOKEN"))
            }).deleteAccount()
        }
        let deletedToken = await unauthorizedTokenStore.currentToken()
        XCTAssertNil(deletedToken)

        let cases: [(HTTPResponse, HTTPBody?, MosemoAPIError)] = [
            (HTTPResponse(status: .serviceUnavailable, headerFields: busyFields), errorBody(503, "AUTH_ACCOUNT_BUSY"),
             .retryableServerError(statusCode: 503, retryAfter: 1)),
            (HTTPResponse(status: .internalServerError, headerFields: json), errorBody(500, "INTERNAL_SERVER_ERROR"),
             .serverError(statusCode: 500)),
            (HTTPResponse(status: .badGateway), nil, .serverError(statusCode: 502)),
        ]
        for (response, body, expected) in cases {
            let tokenStore = MemoryAccessTokenStore(token: .init(
                value: "delete-token", expiresAt: now.addingTimeInterval(60)
            ))
            await assertAPIError(expected) {
                try await self.makeTransportClient(tokenStore: tokenStore, transport: RecordingClientTransport { _, _, _, _ in
                    (response, body)
                }).deleteAccount()
            }
            let token = await tokenStore.currentToken()
            XCTAssertEqual(token?.value, "delete-token")
        }

        await assertAPIError(.networkUnavailable) {
            try await self.makeTransportClient(
                tokenStore: MemoryAccessTokenStore(token: .init(value: "delete-token", expiresAt: self.now.addingTimeInterval(60))),
                transport: RecordingClientTransport { _, _, _, _ in throw URLError(.notConnectedToInternet) }
            ).deleteAccount()
        }
    }

    func testDeleteAccountStopsWithoutToken() async {
        let recorder = RequestRecorder()
        let transport = RecordingClientTransport { request, body, baseURL, operationID in
            await recorder.record(request: request, hasBody: body != nil, baseURL: baseURL, operationID: operationID)
            return (HTTPResponse(status: .noContent), nil)
        }

        await assertAPIError(.authenticationRequired) {
            try await self.makeTransportClient(tokenStore: MemoryAccessTokenStore(), transport: transport).deleteAccount()
        }

        let requests = await recorder.requests()
        XCTAssertTrue(requests.isEmpty)
    }

    // MARK: - Activity agent

    private func agentQuestionJSON(conversationID: String = "33333333-3333-3333-3333-333333333333",
                                   evidence: String = "[]", stopped: Bool = false) -> String {
        #"{"id":"11111111-1111-1111-1111-111111111111","conversationId":""# + conversationID
            + #"","text":"요즘 뭐가 집중을 깨?","askedAt":"2026-12-01T00:00:00Z","answer":{"text":"메신저 알림이에요.","stopped":\#(stopped),"insufficientEvidence":false,"evidence":"#
            + evidence + "}}"
    }

    private func agentTokenStore() -> MemoryAccessTokenStore {
        MemoryAccessTokenStore(token: .init(value: "agent-token", expiresAt: now.addingTimeInterval(60)))
    }

    func testAgentQuestionSendsExplicitNullConversationAndMapsAnswer() async throws {
        let recorder = JSONBodyRecorder()
        let json = agentQuestionJSON()
        let transport = RecordingClientTransport { request, body, _, operationID in
            let data = try await Data(collecting: body!, upTo: 1 << 20)
            await recorder.record(request: request, operationID: operationID, body: data)
            return (HTTPResponse(status: .ok, headerFields: [.contentType: "application/json"]), HTTPBody(Data(json.utf8)))
        }
        let client = makeTransportClient(tokenStore: agentTokenStore(), transport: transport)
        let questionID = UUID(uuidString: "11111111-1111-1111-1111-111111111111")!

        let question = try await client.askAgentQuestion(id: questionID, conversationID: nil, text: "요즘 뭐가 집중을 깨?")

        XCTAssertEqual(question, AgentQuestion(
            id: questionID, conversationID: UUID(uuidString: "33333333-3333-3333-3333-333333333333")!,
            text: "요즘 뭐가 집중을 깨?", askedAt: Date(timeIntervalSince1970: 1_796_083_200), answerText: "메신저 알림이에요."))
        let sentRequests = await recorder.requests()
        let sent = try XCTUnwrap(sentRequests.first)
        XCTAssertEqual(sent.operationID, Operations.AgentQuestionsAsk.id)
        XCTAssertEqual(sent.request.headerFields[.authorization], "Bearer agent-token")
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: sent.body) as? [String: Any])
        XCTAssertTrue(object.keys.contains("conversationId"))
        XCTAssertTrue(object["conversationId"] is NSNull)
        XCTAssertEqual(object["id"] as? String, "11111111-1111-1111-1111-111111111111")
        XCTAssertEqual(object["text"] as? String, "요즘 뭐가 집중을 깨?")

        let conversationID = UUID(uuidString: "33333333-3333-3333-3333-333333333333")!
        _ = try await client.askAgentQuestion(id: questionID, conversationID: conversationID, text: "이어서")
        let allRequests = await recorder.requests()
        let followUp = try XCTUnwrap(allRequests.last)
        let followUpObject = try XCTUnwrap(JSONSerialization.jsonObject(with: followUp.body) as? [String: Any])
        XCTAssertEqual(followUpObject["conversationId"] as? String, "33333333-3333-3333-3333-333333333333")
    }

    func testAgentAnswerToleratesUnknownEvidenceKind() async throws {
        let evidence = #"[{"kind":"futureKind","anything":[1,2]},{"kind":"targetTransitions","period":{"from":"2026-11-30","to":"2026-12-01"},"count":3,"shortDwellCount":1}]"#
        let json = agentQuestionJSON(evidence: evidence)
        let client = makeTransportClient(tokenStore: agentTokenStore(), transport: RecordingClientTransport { _, _, _, _ in
            (HTTPResponse(status: .ok, headerFields: [.contentType: "application/json"]), HTTPBody(Data(json.utf8)))
        })

        let question = try await client.askAgentQuestion(id: UUID(), conversationID: nil, text: "요즘 뭐가 집중을 깨?")

        XCTAssertEqual(question.text, "요즘 뭐가 집중을 깨?")
        XCTAssertEqual(question.answerText, "메신저 알림이에요.")
        // The follow-up issue reads evidence through these generated schemas.
        let schemas: [any Decodable.Type] = [
            Components.Schemas.LapsePatternEvidenceResponse.self,
            Components.Schemas.LapseContextEvidenceResponse.self,
            Components.Schemas.UsageEvidenceResponse.self,
            Components.Schemas.TargetTransitionsEvidenceResponse.self,
        ]
        XCTAssertEqual(schemas.count, 4)
    }

    private static let lapsePatternJSON = #"{"kind":"lapsePattern","period":{"from":"2026-11-24","to":"2026-11-30"},"labelId":"55555555-5555-5555-5555-555555555555","sessionCount":4,"composition":{"analysisUs":7200000000,"focusUs":5400000000,"lapseUs":900000000,"unclassifiedUs":300000000,"pendingUs":600000000,"opaqueUs":0,"unobservedUs":120000000,"lapseCount":3},"entryTargets":[{"target":{"kind":"site","key":"youtube.com","displayName":"YouTube"},"count":2},{"target":null,"count":1}],"distractions":[{"target":{"kind":"app","key":"com.tinyspeck.slackmacgap","displayName":"Slack"},"entries":3,"lapseUs":480000000},{"target":null,"entries":1,"lapseUs":60000000}],"previousFocusTargets":[{"target":{"kind":"app","key":"com.apple.dt.Xcode","displayName":"Xcode"},"count":2},{"target":null,"count":1}],"elapsed":{"binMinutes":30,"bins":[{"fromMinutes":0,"toMinutes":30,"count":1},{"fromMinutes":30,"toMinutes":60,"count":0},{"fromMinutes":60,"toMinutes":null,"count":2}]},"returns":{"returnedCount":2,"returnedLapseUs":600000000,"unreturnedCount":1,"unreturnedLapseUs":300000000},"insufficientEvidence":true}"#
    private static let lapseContextJSON = #"{"kind":"lapseContext","period":{"from":"2026-11-30","to":"2026-11-30"},"labelId":null,"entryTarget":null,"items":[{"focusSessionId":"66666666-6666-6666-6666-666666666666","startedAt":"2026-11-30T01:02:03.5Z","previousFocus":{"target":{"kind":"app","key":"com.apple.dt.Xcode","displayName":"Xcode"},"host":null,"windowTitle":"Package.swift","tabTitle":null,"labelId":"55555555-5555-5555-5555-555555555555"},"entry":{"target":{"kind":"site","key":"youtube.com","displayName":"YouTube"},"host":"www.youtube.com","windowTitle":"YouTube","tabTitle":"영상","labelId":null}},{"focusSessionId":"77777777-7777-7777-7777-777777777777","startedAt":"2026-11-30T02:00:00Z","previousFocus":null,"entry":{"target":null,"host":null,"windowTitle":null,"tabTitle":null,"labelId":null}}]}"#
    private static let usageJSON = #"{"kind":"usage","period":{"from":"2026-11-30","to":"2026-12-01"},"apps":[{"bundleId":"com.google.Chrome","displayName":"Chrome","durationUs":3600000000}],"targets":[{"target":{"kind":"site","key":"github.com","displayName":"GitHub"},"durationUs":1800000000}],"unknownAppUs":60000000,"opaqueUs":0,"observedUs":7200000000,"browserWithoutUrlUs":120000000}"#
    private static let transitionsJSON = #"{"kind":"targetTransitions","period":{"from":"2026-11-30","to":"2026-12-01"},"count":3,"shortDwellCount":1}"#

    private func agentEvidence(_ items: [String]) async throws -> [AgentEvidence] {
        let json = agentQuestionJSON(evidence: "[" + items.joined(separator: ",") + "]")
        let client = makeTransportClient(tokenStore: agentTokenStore(), transport: RecordingClientTransport { _, _, _, _ in
            (HTTPResponse(status: .ok, headerFields: [.contentType: "application/json"]), HTTPBody(Data(json.utf8)))
        })
        return try await client.askAgentQuestion(id: UUID(), conversationID: nil, text: "질문").evidence
    }

    // Issue #64 AC-1
    func testAgentAnswerMapsFourEvidenceKindsInServerOrder() async throws {
        let evidence = try await agentEvidence([Self.usageJSON, Self.lapsePatternJSON, Self.transitionsJSON, Self.lapseContextJSON])

        let youtube = EvidenceTarget(kind: .site, key: "youtube.com", displayName: "YouTube")
        let xcode = EvidenceTarget(kind: .app, key: "com.apple.dt.Xcode", displayName: "Xcode")
        let label = UUID(uuidString: "55555555-5555-5555-5555-555555555555")!
        XCTAssertEqual(evidence, [
            .usage(.init(period: .init(from: "2026-11-30", to: "2026-12-01"),
                         apps: [.init(bundleID: "com.google.Chrome", displayName: "Chrome", durationUs: 3_600_000_000)],
                         targets: [.init(target: .init(kind: .site, key: "github.com", displayName: "GitHub"),
                                         durationUs: 1_800_000_000)],
                         unknownAppUs: 60_000_000, opaqueUs: 0, observedUs: 7_200_000_000, browserWithoutURLUs: 120_000_000)),
            .lapsePattern(.init(
                period: .init(from: "2026-11-24", to: "2026-11-30"), labelID: label, sessionCount: 4,
                composition: .init(analysisUs: 7_200_000_000, focusUs: 5_400_000_000, lapseUs: 900_000_000,
                                   unclassifiedUs: 300_000_000, pendingUs: 600_000_000, opaqueUs: 0,
                                   unobservedUs: 120_000_000, lapseCount: 3),
                entryTargets: [.init(target: youtube, count: 2), .init(target: nil, count: 1)],
                distractions: [.init(target: .init(kind: .app, key: "com.tinyspeck.slackmacgap", displayName: "Slack"),
                                     entries: 3, lapseUs: 480_000_000),
                               .init(target: nil, entries: 1, lapseUs: 60_000_000)],
                previousFocusTargets: [.init(target: xcode, count: 2), .init(target: nil, count: 1)],
                elapsedBinMinutes: 30,
                elapsedBins: [.init(fromMinutes: 0, toMinutes: 30, count: 1), .init(fromMinutes: 30, toMinutes: 60, count: 0),
                              .init(fromMinutes: 60, toMinutes: nil, count: 2)],
                returns: .init(returnedCount: 2, returnedLapseUs: 600_000_000, unreturnedCount: 1, unreturnedLapseUs: 300_000_000),
                insufficientEvidence: true)),
            .targetTransitions(.init(period: .init(from: "2026-11-30", to: "2026-12-01"), count: 3, shortDwellCount: 1)),
            .lapseContext(.init(
                period: .init(from: "2026-11-30", to: "2026-11-30"), labelID: nil, entryTarget: nil,
                items: [
                    .init(focusSessionID: UUID(uuidString: "66666666-6666-6666-6666-666666666666")!,
                          startedAt: Date(timeIntervalSince1970: 1_796_000_523.5),
                          previousFocus: .init(target: xcode, host: nil, windowTitle: "Package.swift", tabTitle: nil, labelID: label),
                          entry: .init(target: youtube, host: "www.youtube.com", windowTitle: "YouTube", tabTitle: "영상", labelID: nil)),
                    .init(focusSessionID: UUID(uuidString: "77777777-7777-7777-7777-777777777777")!,
                          startedAt: Date(timeIntervalSince1970: 1_796_004_000),
                          previousFocus: nil,
                          entry: .init(target: nil, host: nil, windowTitle: nil, tabTitle: nil, labelID: nil)),
                ])),
        ])
    }

    // Issue #64 AC-2
    func testAgentAnswerSkipsUnknownAndMalformedEvidenceKeepingOrder() async throws {
        let unknown = #"{"kind":"futureKind","anything":[1,2]}"#
        let malformed = #"{"kind":"targetTransitions","period":{"from":"2026-11-30","to":"2026-12-01"},"count":"many"}"#
        let evidence = try await agentEvidence([unknown, Self.transitionsJSON, malformed, unknown, Self.usageJSON])
        XCTAssertEqual(evidence.count, 2)
        guard case .targetTransitions = evidence[0], case .usage = evidence[1] else {
            return XCTFail("Unexpected evidence order: \(evidence)")
        }
    }

    // Issue #64 AC-3
    func testAgentAnswerMapsNullEvidenceValues() async throws {
        let nullPattern = Self.lapsePatternJSON.replacingOccurrences(
            of: #""labelId":"55555555-5555-5555-5555-555555555555","sessionCount""#, with: #""labelId":null,"sessionCount""#)
        let evidence = try await agentEvidence([nullPattern, Self.lapseContextJSON])
        guard evidence.count == 2, case .lapsePattern(let pattern) = evidence[0], case .lapseContext(let context) = evidence[1] else {
            return XCTFail("Null values were not mapped: \(evidence)")
        }
        XCTAssertNil(pattern.labelID)
        XCTAssertNil(pattern.entryTargets[1].target)
        XCTAssertNil(pattern.distractions[1].target)
        XCTAssertNil(pattern.previousFocusTargets[1].target)
        XCTAssertNil(pattern.elapsedBins[2].toMinutes)
        XCTAssertNil(context.labelID)
        XCTAssertNil(context.entryTarget)
        XCTAssertNil(context.items[1].previousFocus)
        XCTAssertEqual(context.items[1].entry, .init(target: nil, host: nil, windowTitle: nil, tabTitle: nil, labelID: nil))
        XCTAssertNil(context.items[0].previousFocus?.host)
        XCTAssertNil(context.items[0].previousFocus?.tabTitle)
    }

    func testAgentQuestionUsesSixtySecondSession() {
        let configuration = LiveMosemoAPIClient.agentQuestionSessionConfiguration()
        XCTAssertGreaterThanOrEqual(configuration.timeoutIntervalForRequest, 60)
        XCTAssertGreaterThanOrEqual(configuration.timeoutIntervalForResource, 60)
        XCTAssertNil(configuration.urlCache)
    }

    func testAgentErrorsMapByErrorStatus() async throws {
        func response(_ status: HTTPResponse.Status, _ code: String) -> (HTTPResponse, HTTPBody?) {
            (HTTPResponse(status: status, headerFields: [.contentType: "application/json"]),
             HTTPBody(Data(#"{"error":{"code":\#(status.code),"status":"\#(code)","message":"m","details":[]}}"#.utf8)))
        }
        let cases: [((HTTPResponse, HTTPBody?), MosemoAPIError)] = [
            (response(.notFound, "AGENT_CONVERSATION_NOT_FOUND"), .agentConversationNotFound),
            (response(.conflict, "AGENT_QUESTION_CONFLICT"), .agentQuestionConflict),
            (response(.conflict, "AGENT_CONVERSATION_BUSY"), .agentConversationBusy),
            (response(.init(code: 402), "AGENT_USAGE_DENIED"), .agentUsageDenied),
            (response(.serviceUnavailable, "AGENT_ANSWER_UNAVAILABLE"), .agentAnswerUnavailable),
            (response(.unprocessableContent, "INVALID_ARGUMENT"), .validationFailed),
            (response(.unauthorized, "AUTH_INVALID_ACCESS_TOKEN"), .authenticationRequired),
            (response(.internalServerError, "INTERNAL_SERVER_ERROR"), .serverError(statusCode: 500)),
        ]
        for (output, expected) in cases {
            let client = makeTransportClient(tokenStore: agentTokenStore(), transport: RecordingClientTransport { _, _, _, _ in output })
            await assertAPIError(expected) {
                try await client.askAgentQuestion(id: UUID(), conversationID: nil, text: "질문")
            }
        }
        let conversationID = UUID()
        let notFound = makeTransportClient(tokenStore: agentTokenStore(), transport: RecordingClientTransport { _, _, _, _ in
            response(.notFound, "AGENT_CONVERSATION_NOT_FOUND")
        })
        await assertAPIError(.agentConversationNotFound) { try await notFound.agentConversation(id: conversationID) }
        await assertAPIError(.agentConversationNotFound) { try await notFound.deleteAgentConversation(id: conversationID) }
        let busy = makeTransportClient(tokenStore: agentTokenStore(), transport: RecordingClientTransport { _, _, _, _ in
            response(.conflict, "AGENT_CONVERSATION_BUSY")
        })
        await assertAPIError(.agentConversationBusy) { try await busy.deleteAgentConversation(id: conversationID) }
        let tokenStore = agentTokenStore()
        let unauthorized = makeTransportClient(tokenStore: tokenStore, transport: RecordingClientTransport { _, _, _, _ in
            response(.unauthorized, "AUTH_INVALID_ACCESS_TOKEN")
        })
        await assertAPIError(.authenticationRequired) { try await unauthorized.listAgentConversations() }
        let token = await tokenStore.currentToken()
        XCTAssertNil(token)
        await assertAPIError(.timedOut) {
            try await self.makeTransportClient(tokenStore: self.agentTokenStore(), transport: RecordingClientTransport { _, _, _, _ in
                throw URLError(.timedOut)
            }).askAgentQuestion(id: UUID(), conversationID: nil, text: "질문")
        }
    }

    func testAgentConversationListGetAndDelete() async throws {
        let recorder = RequestRecorder()
        let listJSON = #"[{"id":"33333333-3333-3333-3333-333333333333","title":"요즘 뭐가 집중을 깨?","createdAt":"2026-12-01T00:00:00Z","lastAskedAt":"2026-12-02T00:00:00Z"},{"id":"44444444-4444-4444-4444-444444444444","title":"둘째","createdAt":"2026-11-01T00:00:00Z","lastAskedAt":"2026-11-02T00:00:00Z"}]"#
        let conversationJSON = #"{"id":"33333333-3333-3333-3333-333333333333","title":"요즘 뭐가 집중을 깨?","createdAt":"2026-12-01T00:00:00Z","questions":["# + agentQuestionJSON() + "]}"
        let transport = RecordingClientTransport { request, body, baseURL, operationID in
            await recorder.record(request: request, hasBody: body != nil, baseURL: baseURL, operationID: operationID)
            let json: HTTPFields = [.contentType: "application/json"]
            switch operationID {
            case Operations.AgentConversationsList.id: return (HTTPResponse(status: .ok, headerFields: json), HTTPBody(Data(listJSON.utf8)))
            case Operations.AgentConversationGet.id: return (HTTPResponse(status: .ok, headerFields: json), HTTPBody(Data(conversationJSON.utf8)))
            default: return (HTTPResponse(status: .noContent), nil)
            }
        }
        let client = makeTransportClient(tokenStore: agentTokenStore(), transport: transport)
        let id = UUID(uuidString: "33333333-3333-3333-3333-333333333333")!

        let list = try await client.listAgentConversations()
        let conversation = try await client.agentConversation(id: id)
        try await client.deleteAgentConversation(id: id)

        XCTAssertEqual(list.map(\.title), ["요즘 뭐가 집중을 깨?", "둘째"])
        XCTAssertEqual(conversation.questions.map(\.answerText), ["메신저 알림이에요."])
        XCTAssertEqual(conversation.questions.map(\.evidence), [[]])
        let requests = await recorder.requests()
        XCTAssertEqual(requests.map(\.request.path), [
            "/api/v1/agent/conversations",
            "/api/v1/agent/conversations/33333333-3333-3333-3333-333333333333",
            "/api/v1/agent/conversations/33333333-3333-3333-3333-333333333333",
        ])
        XCTAssertEqual(requests.last?.request.method, .delete)
    }

    // MARK: - Streaming question and answer stop (Issue #70)

    private static let questionID = UUID(uuidString: "11111111-1111-1111-1111-111111111111")!
    private static let conversationID = UUID(uuidString: "33333333-3333-3333-3333-333333333333")!

    private func sse(_ event: String, _ data: String) -> String { "event: \(event)\ndata: \(data)\n\n" }

    private func streamResponse(_ body: String) -> (HTTPResponse, HTTPBody?) {
        (HTTPResponse(status: .ok, headerFields: [.contentType: "text/event-stream"]), HTTPBody(Data(body.utf8)))
    }

    private func collect(_ events: AsyncThrowingStream<AgentQuestionEvent, any Error>)
        async -> (events: [AgentQuestionEvent], error: Error?) {
        var received: [AgentQuestionEvent] = []
        do {
            for try await event in events { received.append(event) }
            return (received, nil)
        } catch {
            return (received, error)
        }
    }

    // Issue #70 AC-1, AC-2
    func testAgentQuestionStreamYieldsEventsInOrderAndSkipsUnknownOnes() async throws {
        let recorder = JSONBodyRecorder()
        let unknownEvidence = #"{"kind":"futureKind","anything":[1,2]}"#
        let body = sse("accepted", #"{"id":"11111111-1111-1111-1111-111111111111","conversationId":"33333333-3333-3333-3333-333333333333","askedAt":"2026-12-01T00:00:00Z"}"#)
            + ": keep-alive\n\n"
            + sse("evidence", Self.usageJSON)
            + sse("evidence", unknownEvidence)
            + sse("evidence", "not json")
            + sse("text", #"{"delta":"메신저 "}"#)
            + sse("futureEvent", #"{"anything":true}"#)
            + sse("textRollback", "{}")
            + sse("evidence", Self.transitionsJSON)
            + sse("text", #"{"delta":"알림"}"#)
            + sse("text", #"{"delta":"이에요."}"#)
            + sse("done", agentQuestionJSON(evidence: "[" + unknownEvidence + "," + Self.transitionsJSON + "]"))
        let transport = RecordingClientTransport { request, requestBody, _, operationID in
            let data = try await Data(collecting: requestBody!, upTo: 1 << 20)
            await recorder.record(request: request, operationID: operationID, body: data)
            return self.streamResponse(body)
        }
        let client = makeTransportClient(tokenStore: agentTokenStore(), transport: transport)

        let stream = try await client.streamAgentQuestion(id: Self.questionID, conversationID: nil, text: "요즘 뭐가 집중을 깨?")
        let result = await collect(stream)

        XCTAssertNil(result.error)
        let transitions = AgentEvidence.targetTransitions(.init(period: .init(from: "2026-11-30", to: "2026-12-01"), count: 3, shortDwellCount: 1))
        guard result.events.count == 8, case .evidence(.usage) = result.events[1] else {
            return XCTFail("Unexpected events: \(result.events)")
        }
        XCTAssertEqual(result.events[0], .accepted(id: Self.questionID, conversationID: Self.conversationID,
                                                   askedAt: Date(timeIntervalSince1970: 1_796_083_200)))
        XCTAssertEqual(Array(result.events[2...]), [
            .text("메신저 "), .textRollback, .evidence(transitions), .text("알림"), .text("이에요."),
            .done(AgentQuestion(id: Self.questionID, conversationID: Self.conversationID, text: "요즘 뭐가 집중을 깨?",
                                askedAt: Date(timeIntervalSince1970: 1_796_083_200), answerText: "메신저 알림이에요.",
                                evidence: [transitions], stopped: false)),
        ])
        let sentRequests = await recorder.requests()
        let sent = try XCTUnwrap(sentRequests.first)
        XCTAssertEqual(sent.operationID, Operations.AgentQuestionsStream.id)
        XCTAssertEqual(sent.request.path, "/api/v1/agent/questions/stream")
        XCTAssertEqual(sent.request.method, .post)
        XCTAssertEqual(sent.request.headerFields[.authorization], "Bearer agent-token")
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: sent.body) as? [String: Any])
        XCTAssertTrue(object.keys.contains("conversationId"))
        XCTAssertTrue(object["conversationId"] is NSNull)
        XCTAssertEqual(object["id"] as? String, "11111111-1111-1111-1111-111111111111")
        XCTAssertEqual(object["text"] as? String, "요즘 뭐가 집중을 깨?")

        _ = try await client.streamAgentQuestion(id: Self.questionID, conversationID: Self.conversationID, text: "이어서")
        let allRequests = await recorder.requests()
        let followUp = try XCTUnwrap(allRequests.last)
        let followUpObject = try XCTUnwrap(JSONSerialization.jsonObject(with: followUp.body) as? [String: Any])
        XCTAssertEqual(followUpObject["conversationId"] as? String, "33333333-3333-3333-3333-333333333333")
    }

    // Issue #70 AC-1
    func testAgentQuestionStreamEndsWithCancelledOrError() async throws {
        let cancelled = makeTransportClient(tokenStore: agentTokenStore(), transport: RecordingClientTransport { _, _, _, _ in
            self.streamResponse(self.sse("cancelled", #"{"id":"11111111-1111-1111-1111-111111111111"}"#)
                + self.sse("text", #"{"delta":"늦게 온 조각"}"#))
        })
        let cancelledResult = await collect(try await cancelled.streamAgentQuestion(id: Self.questionID, conversationID: nil, text: "질문"))
        XCTAssertNil(cancelledResult.error)
        XCTAssertEqual(cancelledResult.events, [.cancelled(id: Self.questionID)])

        let failed = makeTransportClient(tokenStore: agentTokenStore(), transport: RecordingClientTransport { _, _, _, _ in
            self.streamResponse(self.sse("text", #"{"delta":"조각"}"#)
                + self.sse("error", #"{"error":{"code":503,"status":"AGENT_ANSWER_UNAVAILABLE","message":"Answer unavailable","details":[]}}"#))
        })
        let failedResult = await collect(try await failed.streamAgentQuestion(id: Self.questionID, conversationID: nil, text: "질문"))
        XCTAssertNil(failedResult.error)
        XCTAssertEqual(failedResult.events, [.text("조각"), .error(.agentAnswerUnavailable)])
    }

    // Issue #70 AC-2
    func testAgentQuestionStreamMapsErrorsBeforeTheStreamOpens() async throws {
        func response(_ status: HTTPResponse.Status, _ code: String) -> (HTTPResponse, HTTPBody?) {
            (HTTPResponse(status: status, headerFields: [.contentType: "application/json"]),
             HTTPBody(Data(#"{"error":{"code":\#(status.code),"status":"\#(code)","message":"m","details":[]}}"#.utf8)))
        }
        let cases: [((HTTPResponse, HTTPBody?), MosemoAPIError)] = [
            (response(.init(code: 402), "AGENT_USAGE_DENIED"), .agentUsageDenied),
            (response(.notFound, "AGENT_CONVERSATION_NOT_FOUND"), .agentConversationNotFound),
            (response(.conflict, "AGENT_QUESTION_CONFLICT"), .agentQuestionConflict),
            (response(.conflict, "AGENT_CONVERSATION_BUSY"), .agentConversationBusy),
            (response(.serviceUnavailable, "AGENT_ANSWER_UNAVAILABLE"), .agentAnswerUnavailable),
            (response(.unprocessableContent, "INVALID_ARGUMENT"), .validationFailed),
            (response(.unauthorized, "AUTH_INVALID_ACCESS_TOKEN"), .authenticationRequired),
        ]
        for (output, expected) in cases {
            let tokenStore = agentTokenStore()
            let client = makeTransportClient(tokenStore: tokenStore, transport: RecordingClientTransport { _, _, _, _ in output })
            await assertAPIError(expected) {
                _ = try await client.streamAgentQuestion(id: UUID(), conversationID: nil, text: "질문")
            }
            let token = await tokenStore.currentToken()
            XCTAssertEqual(token == nil, expected == .authenticationRequired, "\(expected)")
        }
    }

    // Issue #70 AC-3
    func testAgentQuestionStreamSeparatesFailuresBeforeAndAfterOpening() async throws {
        for (thrown, expected) in [(URLError(.timedOut), MosemoAPIError.timedOut),
                                   (URLError(.notConnectedToInternet), .networkUnavailable)] {
            let client = makeTransportClient(tokenStore: agentTokenStore(), transport: RecordingClientTransport { _, _, _, _ in
                throw thrown
            })
            await assertAPIError(expected) {
                _ = try await client.streamAgentQuestion(id: UUID(), conversationID: nil, text: "질문")
            }
        }

        let ended = makeTransportClient(tokenStore: agentTokenStore(), transport: RecordingClientTransport { _, _, _, _ in
            self.streamResponse(self.sse("text", #"{"delta":"조각"}"#))
        })
        let endedResult = await collect(try await ended.streamAgentQuestion(id: UUID(), conversationID: nil, text: "질문"))
        XCTAssertEqual(endedResult.events, [.text("조각")])
        XCTAssertEqual(endedResult.error as? MosemoAPIError, .agentStreamInterrupted)

        let chunk = ArraySlice(Data(sse("text", #"{"delta":"조각"}"#).utf8))
        let broken = makeTransportClient(tokenStore: agentTokenStore(), transport: RecordingClientTransport { _, _, _, _ in
            let bytes = AsyncThrowingStream<ArraySlice<UInt8>, any Error> { continuation in
                continuation.yield(chunk)
                continuation.finish(throwing: URLError(.networkConnectionLost))
            }
            return (HTTPResponse(status: .ok, headerFields: [.contentType: "text/event-stream"]),
                    HTTPBody(bytes, length: .unknown, iterationBehavior: .single))
        })
        let brokenResult = await collect(try await broken.streamAgentQuestion(id: UUID(), conversationID: nil, text: "질문"))
        XCTAssertEqual(brokenResult.events, [.text("조각")])
        XCTAssertEqual(brokenResult.error as? MosemoAPIError, .agentStreamInterrupted)

        let waiting = makeTransportClient(tokenStore: agentTokenStore(), transport: RecordingClientTransport { _, _, _, _ in
            try await Task.sleep(for: .seconds(30))
            throw URLError(.cancelled)
        })
        let attempt = Task { try await waiting.streamAgentQuestion(id: UUID(), conversationID: nil, text: "질문") }
        attempt.cancel()
        do {
            _ = try await attempt.value
            XCTFail("A cancelled attempt opened a stream")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
    }

    // Issue #70 AC-4
    func testAgentQuestionStopMapsResponses() async throws {
        let recorder = RequestRecorder()
        let stoppedJSON = agentQuestionJSON(stopped: true)
        let stopped = makeTransportClient(tokenStore: agentTokenStore(), transport: RecordingClientTransport { request, body, baseURL, operationID in
            await recorder.record(request: request, hasBody: body != nil, baseURL: baseURL, operationID: operationID)
            return (HTTPResponse(status: .ok, headerFields: [.contentType: "application/json"]), HTTPBody(Data(stoppedJSON.utf8)))
        })
        let answer = try await stopped.stopAgentQuestion(id: Self.questionID)
        XCTAssertEqual(answer?.stopped, true)
        XCTAssertEqual(answer?.answerText, "메신저 알림이에요.")
        let requests = await recorder.requests()
        let sent = try XCTUnwrap(requests.first)
        XCTAssertEqual(sent.operationID, Operations.AgentQuestionStop.id)
        XCTAssertEqual(sent.request.method, .post)
        XCTAssertEqual(sent.request.path, "/api/v1/agent/questions/11111111-1111-1111-1111-111111111111/stop")
        XCTAssertFalse(sent.hasBody)
        XCTAssertEqual(sent.request.headerFields[.authorization], "Bearer agent-token")

        let finishedJSON = agentQuestionJSON(stopped: false)
        let finished = makeTransportClient(tokenStore: agentTokenStore(), transport: RecordingClientTransport { _, _, _, _ in
            (HTTPResponse(status: .ok, headerFields: [.contentType: "application/json"]), HTTPBody(Data(finishedJSON.utf8)))
        })
        let finishedAnswer = try await finished.stopAgentQuestion(id: Self.questionID)
        XCTAssertEqual(finishedAnswer?.stopped, false)

        let nothing = makeTransportClient(tokenStore: agentTokenStore(), transport: RecordingClientTransport { _, _, _, _ in
            (HTTPResponse(status: .noContent), nil)
        })
        let nothingStored = try await nothing.stopAgentQuestion(id: Self.questionID)
        XCTAssertNil(nothingStored)

        func error(_ status: HTTPResponse.Status, _ code: String) -> (HTTPResponse, HTTPBody?) {
            (HTTPResponse(status: status, headerFields: [.contentType: "application/json"]),
             HTTPBody(Data(#"{"error":{"code":\#(status.code),"status":"\#(code)","message":"m","details":[]}}"#.utf8)))
        }
        let cases: [((HTTPResponse, HTTPBody?), MosemoAPIError)] = [
            (error(.unprocessableContent, "INVALID_ARGUMENT"), .validationFailed),
            (error(.unauthorized, "AUTH_INVALID_ACCESS_TOKEN"), .authenticationRequired),
            (error(.internalServerError, "INTERNAL_SERVER_ERROR"), .serverError(statusCode: 500)),
            (error(.badGateway, "BAD_GATEWAY"), .serverError(statusCode: 502)),
        ]
        for (output, expected) in cases {
            let tokenStore = agentTokenStore()
            let client = makeTransportClient(tokenStore: tokenStore, transport: RecordingClientTransport { _, _, _, _ in output })
            await assertAPIError(expected) { _ = try await client.stopAgentQuestion(id: Self.questionID) }
            let token = await tokenStore.currentToken()
            XCTAssertEqual(token == nil, expected == .authenticationRequired, "\(expected)")
        }
        for (thrown, expected) in [(URLError(.timedOut), MosemoAPIError.timedOut),
                                   (URLError(.networkConnectionLost), .networkUnavailable)] {
            let client = makeTransportClient(tokenStore: agentTokenStore(), transport: RecordingClientTransport { _, _, _, _ in
                throw thrown
            })
            await assertAPIError(expected) { _ = try await client.stopAgentQuestion(id: Self.questionID) }
        }
    }

    // Issue #70 AC-5
    func testAgentStreamAndStopSessionTimeouts() {
        let stream = LiveMosemoAPIClient.agentQuestionSessionConfiguration()
        XCTAssertEqual(stream.timeoutIntervalForRequest, 60)
        XCTAssertEqual(stream.timeoutIntervalForResource, 120)
        let stop = LiveMosemoAPIClient.agentStopSessionConfiguration()
        XCTAssertEqual(stop.timeoutIntervalForRequest, 15)
        XCTAssertEqual(stop.timeoutIntervalForResource, 15)
        XCTAssertNil(stop.urlCache)
    }

    // Issue #70 AC-6
    func testAgentAnswersReadStoppedFromQuestionAndConversation() async throws {
        let conversationJSON = #"{"id":"33333333-3333-3333-3333-333333333333","title":"제목","createdAt":"2026-12-01T00:00:00Z","questions":["#
            + agentQuestionJSON(stopped: true) + "," + agentQuestionJSON(stopped: false) + "]}"
        let questionJSON = agentQuestionJSON(stopped: true)
        let client = makeTransportClient(tokenStore: agentTokenStore(), transport: RecordingClientTransport { _, _, _, operationID in
            let json = operationID == Operations.AgentConversationGet.id ? conversationJSON : questionJSON
            return (HTTPResponse(status: .ok, headerFields: [.contentType: "application/json"]), HTTPBody(Data(json.utf8)))
        })

        let conversation = try await client.agentConversation(id: Self.conversationID)
        let asked = try await client.askAgentQuestion(id: Self.questionID, conversationID: nil, text: "질문")

        XCTAssertEqual(conversation.questions.map(\.stopped), [true, false])
        XCTAssertTrue(asked.stopped)
    }

    private func makeClient(
        tokenStore: any AccessTokenStoring = MemoryAccessTokenStore(),
        exchange: @escaping MockGeneratedAPI.Exchange = { _ in
            .undocumented(statusCode: 500, .init())
        },
        getMe: @escaping MockGeneratedAPI.GetMe = { _ in
            .undocumented(statusCode: 500, .init())
        },
        devicesCreate: @escaping MockGeneratedAPI.DevicesCreate = { _ in
            .undocumented(statusCode: 500, .init())
        },
        createActivity: @escaping MockGeneratedAPI.CreateActivity = { _ in
            .undocumented(statusCode: 500, .init())
        }
    ) -> LiveMosemoAPIClient {
        LiveMosemoAPIClient(
            baseURL: baseURL,
            anonymousClient: MockGeneratedAPI(
                exchange: exchange,
                getMe: getMe,
                createDevice: devicesCreate,
                createActivity: createActivity
            ),
            authenticatedClient: MockGeneratedAPI(
                exchange: exchange,
                getMe: getMe,
                createDevice: devicesCreate,
                createActivity: createActivity
            ),
            tokenStore: tokenStore,
            now: { self.now }
        )
    }

    private func makeTransportClient(
        tokenStore: MemoryAccessTokenStore,
        transport: any ClientTransport
    ) -> LiveMosemoAPIClient {
        LiveMosemoAPIClient(
            baseURL: baseURL,
            anonymousClient: MockGeneratedAPI(
                exchange: { _ in .undocumented(statusCode: 500, .init()) },
                getMe: { _ in .undocumented(statusCode: 500, .init()) },
                createDevice: { _ in .undocumented(statusCode: 500, .init()) },
                createActivity: { _ in .undocumented(statusCode: 500, .init()) }
            ),
            authenticatedClient: Client(
                serverURL: baseURL,
                configuration: .init(dateTranscoder: MosemoDateTranscoder()),
                transport: transport,
                middlewares: [BearerAuthenticationMiddleware(
                    tokenStore: tokenStore,
                    now: { self.now }
                )]
            ),
            tokenStore: tokenStore,
            now: { self.now }
        )
    }

    private func makeActivityMetadata() -> ActivityRecordMetadata {
        ActivityRecordMetadata(
            deviceRegistrationID: UUID(uuidString: "11111111-1111-1111-1111-111111111111")!,
            eventID: UUID(uuidString: "22222222-2222-2222-2222-222222222222")!,
            sequence: 7,
            observedAt: Date(timeIntervalSince1970: 1_800_000_100),
            timezoneID: "Asia/Seoul",
            utcOffsetMinutes: 540
        )
    }

    private func assertAPIError<T>(
        _ expected: MosemoAPIError,
        operation: () async throws -> T
    ) async {
        do {
            _ = try await operation()
            XCTFail("Expected \(expected)")
        } catch {
            XCTAssertEqual(error as? MosemoAPIError, expected)
        }
    }
}

private func makeErrorResponse(
    code: Int,
    status: String,
    message: String
) -> Components.Schemas.ErrorResponse {
    .init(error: .init(
        code: code,
        details: [],
        message: message,
        status: status
    ))
}

private func makeDeviceResponse(id: String) -> Data {
    Data(#"{"id":"\#(id)"}"#.utf8)
}

private func deviceOutput(statusCode: Int) -> Operations.DevicesCreate.Output {
    let error = makeErrorResponse(
        code: statusCode,
        status: "TEST_ERROR",
        message: "test error"
    )
    switch statusCode {
    case 404:
        return .notFound(.init(body: .json(error)))
    case 405:
        return .methodNotAllowed(.init(body: .json(error)))
    case 500:
        return .internalServerError(.init(body: .json(error)))
    default:
        return .undocumented(statusCode: statusCode, .init())
    }
}

private struct MockGeneratedAPI: APIProtocol {
    var createFocus: @Sendable (Operations.FocusSessionsCreate.Input) async throws -> Operations.FocusSessionsCreate.Output = { _ in .undocumented(statusCode: 500, .init()) }
    var completeFocus: @Sendable (Operations.FocusSessionsComplete.Input) async throws -> Operations.FocusSessionsComplete.Output = { _ in .undocumented(statusCode: 500, .init()) }
    var listFocus: @Sendable (Operations.FocusSessionsList.Input) async throws -> Operations.FocusSessionsList.Output = { _ in .undocumented(statusCode: 500, .init()) }
    func focusSessionsCreate(_ input: Operations.FocusSessionsCreate.Input) async throws -> Operations.FocusSessionsCreate.Output { try await createFocus(input) }
    func focusSessionsComplete(_ input: Operations.FocusSessionsComplete.Input) async throws -> Operations.FocusSessionsComplete.Output { try await completeFocus(input) }
    func focusSessionsList(_ input: Operations.FocusSessionsList.Input) async throws -> Operations.FocusSessionsList.Output { try await listFocus(input) }

    typealias Exchange = @Sendable (
        Operations.AuthExchangeToken.Input
    ) async throws -> Operations.AuthExchangeToken.Output
    typealias GetMe = @Sendable (
        Operations.AccountsGetMe.Input
    ) async throws -> Operations.AccountsGetMe.Output
    typealias DevicesCreate = @Sendable (
        Operations.DevicesCreate.Input
    ) async throws -> Operations.DevicesCreate.Output
    typealias CreateActivity = @Sendable (
        Operations.ActivitiesAcceptBatch.Input
    ) async throws -> Operations.ActivitiesAcceptBatch.Output
    typealias GetTimeline = @Sendable (
        Operations.ActivitiesGetTimeline.Input
    ) async throws -> Operations.ActivitiesGetTimeline.Output

    let exchange: Exchange
    let getMe: GetMe
    let createDevice: DevicesCreate
    let createActivity: CreateActivity
    let getTimeline: GetTimeline = { _ in .undocumented(statusCode: 500, .init()) }

    func authExchangeToken(
        _ input: Operations.AuthExchangeToken.Input
    ) async throws -> Operations.AuthExchangeToken.Output {
        try await exchange(input)
    }

    func accountsGetMe(
        _ input: Operations.AccountsGetMe.Input
    ) async throws -> Operations.AccountsGetMe.Output {
        try await getMe(input)
    }

    func devicesCreate(
        _ input: Operations.DevicesCreate.Input
    ) async throws -> Operations.DevicesCreate.Output {
        try await createDevice(input)
    }
    func activitiesAcceptBatch(
        _ input: Operations.ActivitiesAcceptBatch.Input
    ) async throws -> Operations.ActivitiesAcceptBatch.Output {
        try await createActivity(input)
    }
    func activitiesGetTimeline(
        _ input: Operations.ActivitiesGetTimeline.Input
    ) async throws -> Operations.ActivitiesGetTimeline.Output {
        try await getTimeline(input)
    }

    func activitiesGetLabelTimeline(
        _ input: Operations.ActivitiesGetLabelTimeline.Input
    ) async throws -> Operations.ActivitiesGetLabelTimeline.Output {
        .undocumented(statusCode: 500, .init())
    }

    func activitiesGetSegmentLabelState(
        _ input: Operations.ActivitiesGetSegmentLabelState.Input
    ) async throws -> Operations.ActivitiesGetSegmentLabelState.Output {
        .undocumented(statusCode: 500, .init())
    }

    func activitiesConfirmSegmentLabels(
        _ input: Operations.ActivitiesConfirmSegmentLabels.Input
    ) async throws -> Operations.ActivitiesConfirmSegmentLabels.Output {
        .undocumented(statusCode: 500, .init())
    }

    func labelsList(
        _ input: Operations.LabelsList.Input
    ) async throws -> Operations.LabelsList.Output {
        .undocumented(statusCode: 500, .init())
    }

    func accountsDeleteMe(
        _ input: Operations.AccountsDeleteMe.Input
    ) async throws -> Operations.AccountsDeleteMe.Output {
        .undocumented(statusCode: 500, .init())
    }

    func agentQuestionsAsk(_ input: Operations.AgentQuestionsAsk.Input) async throws -> Operations.AgentQuestionsAsk.Output {
        .undocumented(statusCode: 500, .init())
    }
    func agentQuestionsStream(_ input: Operations.AgentQuestionsStream.Input) async throws -> Operations.AgentQuestionsStream.Output {
        .undocumented(statusCode: 500, .init())
    }
    func agentQuestionStop(_ input: Operations.AgentQuestionStop.Input) async throws -> Operations.AgentQuestionStop.Output {
        .undocumented(statusCode: 500, .init())
    }
    func agentConversationsList(_ input: Operations.AgentConversationsList.Input) async throws -> Operations.AgentConversationsList.Output {
        .undocumented(statusCode: 500, .init())
    }
    func agentConversationGet(_ input: Operations.AgentConversationGet.Input) async throws -> Operations.AgentConversationGet.Output {
        .undocumented(statusCode: 500, .init())
    }
    func agentConversationDelete(_ input: Operations.AgentConversationDelete.Input) async throws -> Operations.AgentConversationDelete.Output {
        .undocumented(statusCode: 500, .init())
    }
}

private struct RecordedRequest: Sendable {
    let request: HTTPRequest
    let hasBody: Bool
    let baseURL: URL
    let operationID: String
}

private actor RequestRecorder {
    private var values: [RecordedRequest] = []

    func record(
        request: HTTPRequest,
        hasBody: Bool,
        baseURL: URL,
        operationID: String
    ) {
        values.append(RecordedRequest(
            request: request,
            hasBody: hasBody,
            baseURL: baseURL,
            operationID: operationID
        ))
    }

    func requests() -> [RecordedRequest] {
        values
    }
}

private actor JSONBodyRecorder {
    struct Entry: Sendable {
        let request: HTTPRequest
        let operationID: String
        let body: Data
    }
    private var entries: [Entry] = []

    func record(request: HTTPRequest, operationID: String, body: Data) {
        entries.append(.init(request: request, operationID: operationID, body: body))
    }

    func requests() -> [Entry] { entries }
}

private struct RecordingClientTransport: ClientTransport {
    let sendBlock: @Sendable (
        HTTPRequest,
        HTTPBody?,
        URL,
        String
    ) async throws -> (HTTPResponse, HTTPBody?)

    func send(
        _ request: HTTPRequest,
        body: HTTPBody?,
        baseURL: URL,
        operationID: String
    ) async throws -> (HTTPResponse, HTTPBody?) {
        try await sendBlock(request, body, baseURL, operationID)
    }
}

private actor MemoryAccessTokenStore: AccessTokenStoring {
    private var token: StoredAccessToken?

    init(token: StoredAccessToken? = nil) {
        self.token = token
    }

    func load() -> StoredAccessToken? {
        token
    }

    func save(_ token: StoredAccessToken) {
        self.token = token
    }

    func delete() {
        token = nil
    }

    func currentToken() -> StoredAccessToken? {
        token
    }
}

private actor FailingDeleteTokenStore: AccessTokenStoring {
    private var deleteCalls = 0

    func load() -> StoredAccessToken? {
        StoredAccessToken(
            value: "expired-token",
            expiresAt: Date().addingTimeInterval(60)
        )
    }

    func save(_ token: StoredAccessToken) {}

    func delete() throws {
        deleteCalls += 1
        throw MosemoAPIError.credentialStorageFailed
    }

    func deleteCallCount() -> Int {
        deleteCalls
    }
}

private actor HeaderRecorder {
    private var value: String?

    func record(_ value: String?) {
        self.value = value
    }

    func authorization() -> String? {
        value
    }
}

private actor CallCounter {
    private var count = 0

    func increment() {
        count += 1
    }

    func value() -> Int {
        count
    }
}

private struct TestTransportError: Error {}

extension MosemoAPITests {
    func testFocusSessionTransportPreservesNullableFieldsAndSendsAuthenticatedCompletion() async throws {
        let id = UUID(), deviceID = UUID(), labelID = UUID()
        let store = MemoryAccessTokenStore()
        await store.save(.init(value: "test-focus-token", expiresAt: now.addingTimeInterval(3600)))
        let recorder = JSONBodyRecorder()
        let transport = RecordingClientTransport { request, body, _, operation in
            XCTAssertEqual(request.headerFields[.authorization], "Bearer test-focus-token")
            if let body { await recorder.record(request: request, operationID: operation, body: Data(try await Array(collecting: body, upTo: 10000))) }
            let completed = operation != "focusSessionsCreate"
            let value: [String: Any] = ["id": id.uuidString, "deviceId": deviceID.uuidString, "startedAt": "2026-10-07T00:00:00.123456Z", "endedAt": completed ? "2026-10-07T00:20:00.123456Z" : NSNull(), "targetSeconds": 1200, "workSeconds": completed ? 1100 : NSNull(), "labelId": completed ? labelID.uuidString : NSNull(), "description": ""]
            let response = try JSONSerialization.data(withJSONObject: operation == "focusSessionsList" ? [value] : value)
            return (HTTPResponse(status: operation == "focusSessionsCreate" ? .created : .ok, headerFields: [.contentType: "application/json"]), HTTPBody(response))
        }
        let client = makeTransportClient(tokenStore: store, transport: transport)
        let started = try await client.startFocusSession(id: id, deviceID: deviceID, startedAt: now, targetSeconds: 1200)
        XCTAssertNil(started.endedAt)
        XCTAssertNil(started.workSeconds)
        XCTAssertNil(started.labelID)
        let finished = try await client.completeFocusSession(id: id, endedAt: now.addingTimeInterval(1200), workSeconds: 1100, labelID: labelID, description: "")
        XCTAssertEqual(finished.labelID, labelID)
        XCTAssertEqual(finished.workSeconds, 1100)
        let history = try await client.listFocusSessions(date: TimelineDate(year: 2026, month: 10, day: 7))
        XCTAssertEqual(history, [finished])
        let requests = await recorder.requests()
        XCTAssertEqual(requests[0].request.path, "/api/v1/focus-sessions")
        let createBody = try XCTUnwrap(JSONSerialization.jsonObject(with: requests[0].body) as? [String: Any])
        XCTAssertEqual(createBody["id"] as? String, id.uuidString)
        XCTAssertNil(createBody["sessionId"])
        XCTAssertEqual(requests[1].request.path, "/api/v1/focus-sessions/\(id.uuidString)/completion")
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: requests[1].body) as? [String: Any])
        XCTAssertEqual(body["workSeconds"] as? Int, 1100)
        XCTAssertEqual(body["labelId"] as? String, labelID.uuidString)
        XCTAssertEqual(body["description"] as? String, "")
    }

    func testFocusSessionLiveServerLifecycleAndActivityLink() async throws {
        guard let path = ProcessInfo.processInfo.environment["MOSEMO_FOCUS_E2E_FIXTURE"] else { throw XCTSkip("Requires disposable focus-session API fixture") }
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: path))) as? [String: String])
        let baseURL = try XCTUnwrap(URL(string: json["url"] ?? ""))
        let deviceID = try XCTUnwrap(UUID(uuidString: json["deviceID"] ?? ""))
        let labelID = try XCTUnwrap(UUID(uuidString: json["labelID"] ?? ""))
        let store = MemoryAccessTokenStore()
        let token = try XCTUnwrap(json["token"])
        await store.save(.init(value: token, expiresAt: .now.addingTimeInterval(3600)))
        let generated = Client(serverURL: baseURL, configuration: .init(dateTranscoder: MosemoDateTranscoder()), transport: URLSessionTransport(), middlewares: [BearerAuthenticationMiddleware(tokenStore: store, now: { .now })])
        let client = LiveMosemoAPIClient(baseURL: baseURL, anonymousClient: generated, authenticatedClient: generated, tokenStore: store, now: { .now })
        let id = UUID()
        let start = Date.now.addingTimeInterval(-120)
        let started = try await client.startFocusSession(id: id, deviceID: deviceID, startedAt: start, targetSeconds: 120)
        XCTAssertEqual(started.id, id)
        XCTAssertNil(started.endedAt)
        let retry = try await client.startFocusSession(id: id, deviceID: deviceID, startedAt: start, targetSeconds: 120)
        XCTAssertEqual(retry, started)
        let metadata = ActivityRecordMetadata(deviceRegistrationID: deviceID, eventID: UUID(), sequence: 1, observedAt: start.addingTimeInterval(10), timezoneID: "Asia/Seoul", utcOffsetMinutes: 540)
        let activity = ActivityRecord.observation(.init(metadata: metadata, context: .opaque, focusSessionID: id))
        _ = try await client.createActivity(activity)
        let finished = try await client.completeFocusSession(id: id, endedAt: start.addingTimeInterval(120), workSeconds: 100, labelID: labelID, description: "Swift client end-to-end")
        XCTAssertEqual(finished.workSeconds, 100)
        _ = try await client.createActivity(activity)
        let history = try await client.listFocusSessions(date: TimelineDate(start, timeZone: TimeZone(identifier: "Asia/Seoul")!))
        XCTAssertEqual(history, [finished])
        let labels = try await client.listLabels()
        XCTAssertTrue(labels.contains { $0.id == labelID })
    }
}

// Test convenience: exercise original-record mapping through the real batch API.
private extension LiveMosemoAPIClient {
    func createActivity(_ record: ActivityRecord) async throws -> ActivityBatchResult {
        let metadata: ActivityRecordMetadata
        switch record {
        case .observation(let value): metadata = value.metadata
        case .collectionStateChanged(let value): metadata = value.metadata
        }
        let item = QueuedActivity(accountID: UUID(), deviceID: metadata.deviceRegistrationID,
            sequence: metadata.sequence, eventID: metadata.eventID, record: record)
        let batch = try XCTUnwrap(ActivityBatchPolicy.select([item], batchID: metadata.eventID)?.batch)
        return try await createActivityBatch(batch)
    }
}
