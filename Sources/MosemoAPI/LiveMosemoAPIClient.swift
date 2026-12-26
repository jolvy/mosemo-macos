import Foundation
import HTTPTypes
import OpenAPIRuntime
import OpenAPIURLSession

public struct LiveMosemoAPIClient: MosemoAPIClient, LabelConfirmationWriting {
    private let baseURL: URL
    private let anonymousClient: any APIProtocol
    private let authenticatedClient: any APIProtocol
    private let tokenStore: any AccessTokenStoring
    private let batchClient: @Sendable (Data) -> any APIProtocol
    private let agentQuestionClient: any APIProtocol
    private let agentStopClient: any APIProtocol
    private let now: @Sendable () -> Date

    public init(
        baseURL: URL,
        storage: MosemoAPIStorage = .keychain
    ) throws {
        guard ["http", "https"].contains(baseURL.scheme?.lowercased()),
              baseURL.host != nil else {
            throw URLError(.badURL)
        }

        let tokenStore = try storage.makeAccessTokenStore()
        let sessionConfiguration = URLSessionConfiguration.ephemeral
        sessionConfiguration.timeoutIntervalForRequest = 30
        sessionConfiguration.timeoutIntervalForResource = 60
        sessionConfiguration.requestCachePolicy = .reloadIgnoringLocalCacheData
        sessionConfiguration.urlCache = nil
        sessionConfiguration.httpCookieStorage = nil
        sessionConfiguration.httpShouldSetCookies = false
        let session = URLSession(configuration: sessionConfiguration)
        let transport = URLSessionTransport(configuration: .init(session: session))
        let now: @Sendable () -> Date = { Date() }
        let configuration = Configuration(dateTranscoder: MosemoDateTranscoder())
        let batchTransport = URLSessionTransport(configuration: .init(
            session: URLSession(configuration: Self.batchSessionConfiguration()), httpBodyProcessingMode: .buffered))

        self.init(
            baseURL: baseURL,
            anonymousClient: Client(serverURL: baseURL, configuration: configuration, transport: transport),
            authenticatedClient: Client(
                serverURL: baseURL,
                configuration: configuration,
                transport: transport,
                middlewares: [BearerAuthenticationMiddleware(
                    tokenStore: tokenStore,
                    now: now
                )]
            ),
            tokenStore: tokenStore,
            now: now,
            batchClient: { body in
                Client(serverURL: baseURL, configuration: configuration,
                    transport: ExactActivityBatchTransport(underlying: batchTransport, body: body, now: now),
                    middlewares: [BearerAuthenticationMiddleware(tokenStore: tokenStore, now: now)])
            },
            agentQuestionClient: Client(
                serverURL: baseURL,
                configuration: configuration,
                transport: URLSessionTransport(configuration: .init(
                    session: URLSession(configuration: Self.agentQuestionSessionConfiguration()))),
                middlewares: [BearerAuthenticationMiddleware(tokenStore: tokenStore, now: now)]
            ),
            agentStopClient: Client(
                serverURL: baseURL,
                configuration: configuration,
                transport: URLSessionTransport(configuration: .init(
                    session: URLSession(configuration: Self.agentStopSessionConfiguration()))),
                middlewares: [BearerAuthenticationMiddleware(tokenStore: tokenStore, now: now)]
            )
        )
    }

    init(
        baseURL: URL,
        anonymousClient: any APIProtocol,
        authenticatedClient: any APIProtocol,
        tokenStore: any AccessTokenStoring,
        now: @escaping @Sendable () -> Date,
        batchClient: (@Sendable (Data) -> any APIProtocol)? = nil,
        agentQuestionClient: (any APIProtocol)? = nil,
        agentStopClient: (any APIProtocol)? = nil
    ) {
        self.baseURL = baseURL
        self.anonymousClient = anonymousClient
        self.authenticatedClient = authenticatedClient
        self.tokenStore = tokenStore
        self.now = now
        self.batchClient = batchClient ?? { _ in authenticatedClient }
        self.agentQuestionClient = agentQuestionClient ?? authenticatedClient
        self.agentStopClient = agentStopClient ?? authenticatedClient
    }

    public func makeKakaoLoginURL(codeChallenge: String) throws -> URL {
        guard PKCE.isValidCodeChallenge(codeChallenge) else {
            throw URLError(.badURL)
        }

        let endpoint = baseURL.appendingPathComponent("api/v1/auth/kakao/login")
        guard var components = URLComponents(
            url: endpoint,
            resolvingAgainstBaseURL: false
        ) else {
            throw URLError(.badURL)
        }
        components.queryItems = [
            URLQueryItem(name: "code_challenge", value: codeChallenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
        ]
        guard let url = components.url else {
            throw URLError(.badURL)
        }
        return url
    }

    public func authenticate(
        authorizationCode: String,
        codeVerifier: String
    ) async throws -> Account {
        do {
            let request = Components.Schemas.TokenRequest(
                code: authorizationCode,
                codeVerifier: codeVerifier,
                grantType: .authorizationCode
            )
            let response = try await anonymousClient
                .authExchangeToken(body: .json(request))

            switch response {
            case .ok(let response):
                let token = try response.body.json
                guard !token.accessToken.isEmpty, token.expiresIn > 0 else {
                    throw MosemoAPIError.unexpectedResponse(statusCode: 200)
                }
                try await tokenStore.save(StoredAccessToken(
                    value: token.accessToken,
                    expiresAt: now().addingTimeInterval(TimeInterval(token.expiresIn))
                ))
            case .badRequest:
                throw MosemoAPIError.invalidAuthorizationCode
            case .forbidden(let response):
                guard try response.body.json.error.status == "AUTH_ACCOUNT_DELETION_PENDING" else {
                    throw Self.error(forHTTPStatus: 403)
                }
                throw MosemoAPIError.accountDeletionPending
            case .unprocessableContent:
                throw MosemoAPIError.validationFailed
            case .notFound:
                throw Self.error(forHTTPStatus: 404)
            case .methodNotAllowed:
                throw Self.error(forHTTPStatus: 405)
            case .internalServerError:
                throw Self.error(forHTTPStatus: 500)
            case .undocumented(let statusCode, _):
                throw Self.error(forHTTPStatus: statusCode)
            }

            return try await currentAccount()
        } catch {
            throw Self.mapTokenExchange(error)
        }
    }

    public func currentAccount() async throws -> Account {
        do {
            let response = try await authenticatedClient.accountsGetMe()
            switch response {
            case .ok(let response):
                return try Self.account(from: response.body.json)
            case .unauthorized:
                throw MosemoAPIError.authenticationRequired
            case .notFound:
                throw Self.error(forHTTPStatus: 404)
            case .methodNotAllowed:
                throw Self.error(forHTTPStatus: 405)
            case .internalServerError:
                throw Self.error(forHTTPStatus: 500)
            case .undocumented(let statusCode, _):
                throw Self.error(forHTTPStatus: statusCode)
            }
        } catch {
            let mappedError = Self.mapCurrentAccount(error)
            if mappedError == .authenticationRequired {
                try? await tokenStore.delete()
            }
            throw mappedError
        }
    }

    public func deleteAccount() async throws {
        do {
            let response = try await authenticatedClient.accountsDeleteMe()
            switch response {
            case .noContent:
                return
            case .unauthorized:
                throw MosemoAPIError.authenticationRequired
            case .serviceUnavailable(let response):
                throw MosemoAPIError.retryableServerError(
                    statusCode: 503,
                    retryAfter: response.headers.retryAfter == ._1 ? 1 : nil
                )
            case .notFound:
                throw Self.error(forHTTPStatus: 404)
            case .methodNotAllowed:
                throw Self.error(forHTTPStatus: 405)
            case .internalServerError:
                throw Self.error(forHTTPStatus: 500)
            case .undocumented(let statusCode, _):
                throw Self.error(forHTTPStatus: statusCode)
            }
        } catch {
            let mappedError = Self.mapCurrentAccount(error)
            if mappedError == .authenticationRequired {
                try? await tokenStore.delete()
            }
            throw mappedError
        }
    }

    public func registerDevice(
        idempotencyKey: UUID
    ) async throws -> Device {
        do {
            let response = try await authenticatedClient.devicesCreate(
                headers: .init(idempotencyKey: idempotencyKey.uuidString)
            )
            switch response {
            case .created(let response):
                guard let id = UUID(uuidString: try response.body.json.id),
                    Self.isVersion7(id)
                else {
                    throw MosemoAPIError.unexpectedResponse(statusCode: 201)
                }
                return Device(id: id)
            case .unauthorized:
                throw MosemoAPIError.authenticationRequired
            case .unprocessableContent:
                throw MosemoAPIError.validationFailed
            case .notFound:
                throw Self.error(forHTTPStatus: 404)
            case .methodNotAllowed:
                throw Self.error(forHTTPStatus: 405)
            case .internalServerError:
                throw Self.error(forHTTPStatus: 500)
            case .undocumented(let statusCode, _):
                throw Self.error(forHTTPStatus: statusCode)
            }
        } catch {
            let mappedError = Self.mapDeviceCreate(error)
            if mappedError == .authenticationRequired {
                try? await tokenStore.delete()
            }
            throw mappedError
        }
    }

    static func batchSessionConfiguration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        // Resource timeout bounds upload, headers and the entire response body, including trickle traffic.
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 15
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        return configuration
    }

    /// The server takes up to 45 seconds to answer, so questions do not use the shared 30-second session.
    /// A question stream waits up to 60 seconds between events and 120 seconds in all.
    static func agentQuestionSessionConfiguration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 60
        configuration.timeoutIntervalForResource = 120
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        return configuration
    }

    /// The server answers an answer stop once it has finished stopping, usually within about five seconds.
    static func agentStopSessionConfiguration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 15
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        return configuration
    }

    public func createActivityBatch(_ batch: ActivityBatch) async throws -> ActivityBatchResult {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            try MosemoDateTranscoder().decode(decoder.singleValueContainer().decode(String.self))
        }
        let request = try decoder.decode(Components.Schemas.ActivityBatchRequest.self, from: batch.body)
        guard UUID(uuidString: request.batchId) == batch.id, UUID(uuidString: request.deviceId) == batch.deviceID,
              request.records.count == batch.items.count, !request.records.isEmpty,
              request.records.count <= 200, batch.body.count <= ActivityBatchPolicy.maximumBytes else {
            throw MosemoAPIError.validationFailed
        }
        do {
            let response = try await batchClient(batch.body).activitiesAcceptBatch(body: .json(request))
            switch response {
            case .accepted(let response):
                let result = try response.body.json
                guard result.status == .accepted, let id = UUID(uuidString: result.batchId), id == batch.id else {
                    throw MosemoAPIError.unexpectedResponse(statusCode: 202)
                }
                return ActivityBatchResult(batchID: id)
            case .unauthorized: throw MosemoAPIError.authenticationRequired
            case .notFound(let response):
                guard try response.body.json.error.status == "ACTIVITY_DEVICE_NOT_FOUND" else {
                    throw MosemoAPIError.unexpectedResponse(statusCode: 404)
                }
                throw MosemoAPIError.activityDeviceNotFound
            case .contentTooLarge(let response):
                guard try response.body.json.error.status == "ACTIVITY_BATCH_TOO_LARGE" else {
                    throw MosemoAPIError.unexpectedResponse(statusCode: 413)
                }
                throw MosemoAPIError.activityBatchRejectedTooLarge
            case .unprocessableContent(let response):
                throw Self.activityBatchRejection((try? response.body.json)?.error, recordCount: batch.items.count)
            case .methodNotAllowed: throw MosemoAPIError.unexpectedResponse(statusCode: 405)
            case .internalServerError: throw MosemoAPIError.retryableServerError(statusCode: 500, retryAfter: nil)
            case .serviceUnavailable(let response):
                throw MosemoAPIError.retryableServerError(statusCode: 503, retryAfter: response.headers.retryAfter == ._1 ? 1 : nil)
            case .undocumented(let statusCode, let payload):
                if statusCode == 408 || statusCode == 429 || (500...599).contains(statusCode) {
                    throw MosemoAPIError.retryableServerError(statusCode: statusCode,
                        retryAfter: Self.retryAfter(payload.headerFields[HTTPField.Name("Retry-After")!]))
                }
                throw Self.error(forHTTPStatus: statusCode)
            }
        } catch {
            // Token ownership is handled by the existing auth coordinator; a late batch response
            // must not delete a token belonging to a newer authentication generation.
            throw Self.mapActivity(error)
        }
    }

    public func fetch(day: TimelineDate, timeZoneID: String) async throws -> TimelineDay {
        do {
            let response = try await authenticatedClient.activitiesGetLabelTimeline(
                query: .init(date: day.description)
            )
            switch response {
            case .ok(let output):
                return TimelineDay(
                    date: day,
                    timeZoneID: timeZoneID,
                    segments: try TimelineResponseMapper.segments(from: output.body.json)
                )
            case .unauthorized:
                throw MosemoAPIError.authenticationRequired
            case .unprocessableContent:
                throw MosemoAPIError.validationFailed
            case .notFound:
                throw Self.error(forHTTPStatus: 404)
            case .methodNotAllowed:
                throw Self.error(forHTTPStatus: 405)
            case .internalServerError:
                throw Self.error(forHTTPStatus: 500)
            case .undocumented(let statusCode, _):
                throw Self.error(forHTTPStatus: statusCode)
            }
        } catch {
            // Polling can outlive an account/authentication switch. Report the error;
            // the generation-aware view/auth coordinator owns token invalidation.
            throw Self.mapActivity(error)
        }
    }

    public func signOut() async throws {
        do {
            try await tokenStore.delete()
        } catch {
            throw Self.mapCommon(error, statusCode: nil)
        }
    }

    private static func account(
        from response: Components.Schemas.AccountResponse
    ) throws -> Account {
        guard let id = UUID(uuidString: response.id) else {
            throw MosemoAPIError.unexpectedResponse(statusCode: 200)
        }
        let provider: AccountProvider
        switch response.provider {
        case .kakao:
            provider = .kakao
        }
        return Account(
            id: id,
            provider: provider,
            createdAt: response.createdAt,
            lastAuthenticatedAt: response.lastAuthenticatedAt,
            timeZoneID: response.timezone.rawValue
        )
    }

    private static func error(
        forHTTPStatus statusCode: Int
    ) -> MosemoAPIError {
        if (500...599).contains(statusCode) {
            return MosemoAPIError.serverError(statusCode: statusCode)
        }
        return MosemoAPIError.unexpectedResponse(statusCode: statusCode)
    }

    private static func mapTokenExchange(_ error: Error) -> MosemoAPIError {
        if let clientError = error as? ClientError,
           let statusCode = clientError.response?.status.code {
            switch statusCode {
            case 400:
                return .invalidAuthorizationCode
            case 422:
                return .validationFailed
            default:
                return mapCommon(clientError, statusCode: statusCode)
            }
        }
        return mapCommon(error, statusCode: nil)
    }

    private static func mapCurrentAccount(_ error: Error) -> MosemoAPIError {
        if let clientError = error as? ClientError,
           let statusCode = clientError.response?.status.code {
            if statusCode == 401 {
                return .authenticationRequired
            }
            return mapCommon(clientError, statusCode: statusCode)
        }
        return mapCommon(error, statusCode: nil)
    }

    private static func mapDeviceCreate(_ error: Error) -> MosemoAPIError {
        if let clientError = error as? ClientError,
           let statusCode = clientError.response?.status.code {
            switch statusCode {
            case 401:
                return .authenticationRequired
            case 422:
                return .validationFailed
            default:
                return mapCommon(clientError, statusCode: statusCode)
            }
        }
        return mapCommon(error, statusCode: nil)
    }

    private static func mapActivity(_ error: Error) -> MosemoAPIError {
        if let clientError = error as? ClientError,
           let statusCode = clientError.response?.status.code {
            if statusCode == 408 || statusCode == 429 || (500...599).contains(statusCode) {
                return .retryableServerError(
                    statusCode: statusCode,
                    retryAfter: retryAfter(clientError.response?.headerFields[HTTPField.Name("Retry-After")!])
                )
            }
            switch statusCode {
            case 401:
                return .authenticationRequired
            case 422:
                return .validationFailed
            default:
                return mapCommon(clientError, statusCode: statusCode)
            }
        }
        return mapCommon(error, statusCode: nil)
    }

    /// An acceptance-window rejection with any unreadable or out-of-range index keeps the whole batch.
    private static func activityBatchRejection(_ error: Components.Schemas.ErrorPayload?, recordCount: Int) -> MosemoAPIError {
        guard let error else { return .validationFailed }
        if error.status == "INVALID_ARGUMENT" {
            return .activityBatchRejectedAsInvalid(indices: invalidRecordIndices(error.details, recordCount: recordCount))
        }
        guard error.status == "ACTIVITY_RECORD_OUTSIDE_ACCEPTANCE_WINDOW", !error.details.isEmpty else {
            return .validationFailed
        }
        var indices: [Int] = []
        for detail in error.details {
            guard detail.loc.count == 4,
                  detail.loc[0].value1 == "body", detail.loc[1].value1 == "records",
                  let index = detail.loc[2].value2, (0..<recordCount).contains(index),
                  detail.loc[3].value1 == "observedAt" else { return .validationFailed }
            indices.append(index)
        }
        return .activityRecordsOutsideAcceptanceWindow(indices: Array(Set(indices)).sorted())
    }

    /// `nil` unless there is at least one detail and every detail points at a record in the batch.
    private static func invalidRecordIndices(_ details: [Components.Schemas.ValidationDetail], recordCount: Int) -> [Int]? {
        var indices: Set<Int> = []
        for detail in details {
            guard detail.loc.count >= 3,
                  detail.loc[0].value1 == "body", detail.loc[1].value1 == "records",
                  let index = detail.loc[2].value2, (0..<recordCount).contains(index) else { return nil }
            indices.insert(index)
        }
        return indices.isEmpty ? nil : indices.sorted()
    }

    private static func retryAfter(_ value: String?) -> TimeInterval? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
        if let seconds = TimeInterval(value), seconds >= 0 { return seconds }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss z"
        guard let date = formatter.date(from: value) else { return nil }
        return max(0, date.timeIntervalSinceNow)
    }

    private static func mapCommon(
        _ error: Error,
        statusCode: Int?
    ) -> MosemoAPIError {
        if let apiError = error as? MosemoAPIError {
            return apiError
        }
        if let clientError = error as? ClientError {
            if let apiError = clientError.underlyingError as? MosemoAPIError {
                return apiError
            }
            if let urlError = clientError.underlyingError as? URLError {
                return mapURL(urlError)
            }
            if let statusCode {
                return Self.error(forHTTPStatus: statusCode)
            }
            return .unexpectedResponse(
                statusCode: clientError.response?.status.code ?? 0
            )
        }
        if let urlError = error as? URLError {
            return mapURL(urlError)
        }
        if let statusCode {
            return Self.error(forHTTPStatus: statusCode)
        }
        return .unexpectedResponse(statusCode: 0)
    }

    private static func mapURL(_ error: URLError) -> MosemoAPIError {
        error.code == .timedOut ? .timedOut : .networkUnavailable
    }

    private static func isVersion7(_ id: UUID) -> Bool {
        withUnsafeBytes(of: id.uuid) { bytes in
            bytes[6] >> 4 == 7 && bytes[8] >> 6 == 2
        }
    }
}

extension LiveMosemoAPIClient: LabelReviewReading {
    public func listLabels() async throws -> [LabelCatalogEntry] {
        do {
            let response = try await authenticatedClient.labelsList()
            switch response {
            case .ok(let result):
                return try result.body.json.map { label in
                    guard let id = UUID(uuidString: label.id) else {
                        throw MosemoAPIError.unexpectedResponse(statusCode: 200)
                    }
                    return LabelCatalogEntry(
                        id: id,
                        displayName: label.displayName,
                        archivedAt: label.archivedAt
                    )
                }
            case .unauthorized:
                throw MosemoAPIError.authenticationRequired
            case .notFound:
                throw Self.error(forHTTPStatus: 404)
            case .methodNotAllowed:
                throw Self.error(forHTTPStatus: 405)
            case .internalServerError:
                throw Self.error(forHTTPStatus: 500)
            case .undocumented(let statusCode, _):
                throw Self.error(forHTTPStatus: statusCode)
            }
        } catch {
            let mappedError = Self.mapCommon(error, statusCode: nil)
            if mappedError == .authenticationRequired { try? await tokenStore.delete() }
            throw mappedError
        }
    }

    public func pendingLabelSegments(day: TimelineDate) async throws -> [PendingLabelTimelineSegment] {
        do {
            let response = try await authenticatedClient.activitiesGetLabelTimeline(
                query: .init(date: day.description)
            )
            switch response {
            case .ok(let result):
                return try result.body.json.flatMap { item -> [PendingLabelTimelineSegment] in
                    guard case .activityGroup(let group) = item, group.state == .pending else {
                        return []
                    }
                    return try group.segments.map { segment in
                        guard let id = UUID(uuidString: segment.id) else {
                            throw MosemoAPIError.unexpectedResponse(statusCode: 200)
                        }
                        return PendingLabelTimelineSegment(
                            id: id,
                            version: segment.segmentVersion,
                            sourceGroupVersion: group.groupVersion,
                            startedAt: segment.startedAt,
                            endedAt: segment.endedAt,
                            appName: Self.appName(from: segment.context),
                            context: Self.reviewContext(from: segment.context)
                        )
                    }
                }
            case .unauthorized:
                throw MosemoAPIError.authenticationRequired
            case .unprocessableContent:
                throw MosemoAPIError.validationFailed
            case .notFound:
                throw Self.error(forHTTPStatus: 404)
            case .methodNotAllowed:
                throw Self.error(forHTTPStatus: 405)
            case .internalServerError:
                throw Self.error(forHTTPStatus: 500)
            case .undocumented(let statusCode, _):
                throw Self.error(forHTTPStatus: statusCode)
            }
        } catch {
            let mappedError = Self.mapCommon(error, statusCode: nil)
            if mappedError == .authenticationRequired { try? await tokenStore.delete() }
            throw mappedError
        }
    }

    public func labelState(segmentID: UUID) async throws -> RemoteSegmentLabelState {
        do {
            let response = try await authenticatedClient.activitiesGetSegmentLabelState(
                path: .init(segmentId: segmentID.uuidString.lowercased())
            )
            switch response {
            case .ok(let result):
                switch try result.body.json {
                case .confirmed(let state):
                    guard let id = UUID(uuidString: state.segmentId) else {
                        throw MosemoAPIError.unexpectedResponse(statusCode: 200)
                    }
                    let selection: LabelConfirmationSelection
                    switch state.selection {
                    case .label(let label):
                        guard let labelID = UUID(uuidString: label.labelId) else {
                            throw MosemoAPIError.unexpectedResponse(statusCode: 200)
                        }
                        selection = .label(labelID)
                    case .unclassified:
                        selection = .unclassified
                    }
                    return .confirmed(id: id, version: state.segmentVersion, selection: selection)
                case .pending(let state):
                    guard let id = UUID(uuidString: state.segmentId) else {
                        throw MosemoAPIError.unexpectedResponse(statusCode: 200)
                    }
                    let proposal: RemoteLabelProposal
                    switch state.proposal {
                    case .ready(let ready):
                        switch ready.selection {
                        case .label(let label):
                            guard let labelID = UUID(uuidString: label.labelId) else {
                                throw MosemoAPIError.unexpectedResponse(statusCode: 200)
                            }
                            // null or an unknown strength reads as a regular proposal.
                            let isWeak = ready.strength.value as? String == "weak"
                            proposal = .readyLabel(labelID, strength: isWeak ? .weak : .strong)
                        case .unclassified:
                            proposal = .readyUnclassified
                        }
                    case .waiting: proposal = .waiting
                    case .processing: proposal = .processing
                    case .failed: proposal = .failed
                    }
                    return .pending(id: id, version: state.segmentVersion, proposal: proposal)
                }
            case .unauthorized:
                throw MosemoAPIError.authenticationRequired
            case .notFound:
                throw Self.error(forHTTPStatus: 404)
            case .methodNotAllowed:
                throw Self.error(forHTTPStatus: 405)
            case .conflict:
                throw Self.error(forHTTPStatus: 409)
            case .unprocessableContent:
                throw MosemoAPIError.validationFailed
            case .internalServerError:
                throw Self.error(forHTTPStatus: 500)
            case .undocumented(let statusCode, _):
                throw Self.error(forHTTPStatus: statusCode)
            }
        } catch {
            let mappedError = Self.mapCommon(error, statusCode: nil)
            if mappedError == .authenticationRequired { try? await tokenStore.delete() }
            throw mappedError
        }
    }

    public func confirmSegmentLabels(_ decisions: [LabelConfirmationDecision]) async throws {
        guard !decisions.isEmpty, Set(decisions.map(\.segmentID)).count == decisions.count else {
            throw MosemoAPIError.validationFailed
        }
        let items = decisions.map { decision in
            let selection: Components.Schemas.SegmentLabelConfirmationItemRequest.SelectionPayload
            switch decision.selection {
            case .label(let id):
                selection = .label(.init(kind: .label, labelId: id.uuidString.lowercased()))
            case .unclassified:
                selection = .unclassified(.init(kind: .unclassified))
            }
            return Components.Schemas.SegmentLabelConfirmationItemRequest(
                segmentId: decision.segmentID.uuidString.lowercased(),
                segmentVersion: decision.segmentVersion,
                selection: selection
            )
        }
        do {
            let response = try await authenticatedClient.activitiesConfirmSegmentLabels(
                body: .json(.init(items: items))
            )
            switch response {
            case .ok(let result):
                let confirmed = try result.body.json.items
                guard confirmed.count == decisions.count else {
                    throw MosemoAPIError.unexpectedResponse(statusCode: 200)
                }
                for (state, decision) in zip(confirmed, decisions) {
                    guard state.segmentId.lowercased() == decision.segmentID.uuidString.lowercased(),
                          state.segmentVersion == decision.segmentVersion else {
                        throw MosemoAPIError.unexpectedResponse(statusCode: 200)
                    }
                    switch (state.selection, decision.selection) {
                    case (.label(let actual), .label(let expected))
                        where actual.labelId.lowercased() == expected.uuidString.lowercased(): break
                    case (.unclassified, .unclassified): break
                    default: throw MosemoAPIError.unexpectedResponse(statusCode: 200)
                    }
                }
            case .unauthorized:
                throw MosemoAPIError.authenticationRequired
            case .conflict(let result):
                throw Self.labelConfirmationRejection(try result.body.json.error)
            case .notFound(let result):
                throw Self.labelConfirmationRejection(try result.body.json.error)
            case .unprocessableContent(let result):
                throw Self.labelConfirmationRejection(try result.body.json.error)
            case .serviceUnavailable(let result):
                let error = try result.body.json.error
                let retryAfter: TimeInterval? = result.headers.retryAfter == ._1 ? 1 : nil
                throw Self.labelConfirmationRejection(error, retryAfter: retryAfter)
            case .methodNotAllowed:
                throw Self.error(forHTTPStatus: 405)
            case .internalServerError:
                throw Self.error(forHTTPStatus: 500)
            case .undocumented(let statusCode, _):
                throw Self.error(forHTTPStatus: statusCode)
            }
        } catch {
            if let rejection = error as? LabelConfirmationRejection { throw rejection }
            let mappedError = Self.mapCommon(error, statusCode: nil)
            if mappedError == .authenticationRequired { try? await tokenStore.delete() }
            throw mappedError
        }
    }

    private static func labelConfirmationRejection(
        _ error: Components.Schemas.ErrorPayload,
        retryAfter: TimeInterval? = nil
    ) -> LabelConfirmationRejection {
        let index = error.details.lazy.compactMap { detail -> Int? in
            guard detail.loc.count >= 3,
                  detail.loc[0].value1 == "body",
                  detail.loc[1].value1 == "items" else { return nil }
            return detail.loc[2].value2
        }.first
        let reason: LabelConfirmationRejectionReason
        switch error.status {
        case "LABELING_CONFIRMATION_CONFLICT": reason = .priorConfirmationConflict
        case "LABELING_SEGMENT_CHANGED": reason = .segmentChanged
        case "LABELING_SEGMENT_NOT_FOUND": reason = .segmentNotFound
        case "LABELING_SEGMENT_NOT_LABELABLE": reason = .segmentNotLabelable
        case "LABEL_NOT_AVAILABLE": reason = .labelNotAvailable
        case "ACTIVITY_TIMELINE_BUSY": reason = .timelineBusy
        case "INVALID_ARGUMENT": reason = .validationFailed
        default: reason = .other(error.status)
        }
        return LabelConfirmationRejection(reason: reason, failedIndex: index, retryAfter: retryAfter)
    }

    private static func appName(from context: Components.Schemas.DetailedActivityContext) -> String {
        if case .captured(let name) = context.app.name, !name.value.isEmpty { return name.value }
        if case .captured(let bundle) = context.app.bundleId, !bundle.value.isEmpty { return bundle.value }
        return "알 수 없는 앱"
    }

    private static func reviewContext(from context: Components.Schemas.DetailedActivityContext) -> LabelReviewActivityContext {
        if case .browser(let web) = context.web {
            let title: String? = if case .captured(let value) = web.tabTitle { value.value } else { nil }
            let url: String? = if case .captured(let value) = web.url { value.value } else { nil }
            return .web(title: title, url: url)
        }
        let title: String? = if case .captured(let window) = context.window { window.title.value } else { nil }
        return .app(title: title)
    }
}

extension LiveMosemoAPIClient: FocusSessionServing {
    public func startFocusSession(id: UUID, deviceID: UUID, startedAt: Date, targetSeconds: Int) async throws -> FocusSessionRecord {
        do {
            let output = try await authenticatedClient.focusSessionsCreate(body: .json(.init(deviceId: deviceID.uuidString, id: id.uuidString, startedAt: startedAt, targetSeconds: targetSeconds)))
            switch output {
            case .created(let response): return try Self.focusRecord(response.body.json)
            case .unauthorized: throw MosemoAPIError.authenticationRequired
            case .unprocessableContent: throw MosemoAPIError.validationFailed
            case .conflict: throw MosemoAPIError.focusSessionConflict
            case .notFound: throw MosemoAPIError.focusSessionNotFound
            case .methodNotAllowed: throw Self.error(forHTTPStatus: 405)
            case .internalServerError: throw Self.error(forHTTPStatus: 500)
            case .undocumented(let code, _): throw Self.error(forHTTPStatus: code)
            }
        } catch { throw await mappedFocusError(error) }
    }

    public func completeFocusSession(id: UUID, endedAt: Date, workSeconds: Int, pauses: [FocusSessionPause], labelID: UUID, description: String) async throws -> FocusSessionRecord {
        do {
            let output = try await authenticatedClient.focusSessionsComplete(path: .init(focusSessionId: id.uuidString), body: .json(.init(description: description, endedAt: endedAt, labelId: labelID.uuidString, pauses: pauses.map { .init(endedAt: $0.endedAt, startedAt: $0.startedAt) }, workSeconds: workSeconds)))
            switch output {
            case .ok(let response): return try Self.focusRecord(response.body.json)
            case .unauthorized: throw MosemoAPIError.authenticationRequired
            case .unprocessableContent(let response): throw Self.completionError(try? response.body.json.error.status, statusCode: 422)
            case .conflict(let response): throw Self.completionError(try? response.body.json.error.status, statusCode: 409)
            case .notFound(let response): throw Self.completionError(try? response.body.json.error.status, statusCode: 404)
            case .methodNotAllowed: throw Self.error(forHTTPStatus: 405)
            case .internalServerError: throw Self.error(forHTTPStatus: 500)
            case .serviceUnavailable(let response):
                throw MosemoAPIError.retryableServerError(statusCode: 503, retryAfter: response.headers.retryAfter == ._1 ? 1 : nil)
            case .undocumented(let code, _): throw Self.error(forHTTPStatus: code)
            }
        } catch { throw await mappedFocusError(error) }
    }

    /// The client discards a session on some of these, so only the documented `error.status` may name them.
    private static func completionError(_ status: String?, statusCode: Int) -> MosemoAPIError {
        switch status {
        case "INVALID_ARGUMENT": .validationFailed
        case "FOCUS_SESSION_NOT_FOUND": .focusSessionNotFound
        case "FOCUS_SESSION_CONFLICT": .focusSessionConflict
        case "LABEL_NOT_AVAILABLE": .labelNotAvailable
        default: .unexpectedResponse(statusCode: statusCode)
        }
    }

    public func listFocusSessions(date: TimelineDate) async throws -> [FocusSessionRecord] {
        do {
            let output = try await authenticatedClient.focusSessionsList(query: .init(date: date.description))
            switch output {
            case .ok(let response): return try response.body.json.map(Self.focusRecord)
            case .unauthorized: throw MosemoAPIError.authenticationRequired
            case .unprocessableContent: throw MosemoAPIError.validationFailed
            case .conflict: throw MosemoAPIError.focusSessionConflict
            case .notFound: throw MosemoAPIError.focusSessionNotFound
            case .methodNotAllowed: throw Self.error(forHTTPStatus: 405)
            case .internalServerError: throw Self.error(forHTTPStatus: 500)
            case .undocumented(let code, _): throw Self.error(forHTTPStatus: code)
            }
        } catch { throw await mappedFocusError(error) }
    }

    private static func focusRecord(_ response: Components.Schemas.FocusSessionResponse) throws -> FocusSessionRecord {
        guard let id = UUID(uuidString: response.id), let deviceID = UUID(uuidString: response.deviceId) else { throw MosemoAPIError.unexpectedResponse(statusCode: 200) }
        let labelID = response.labelId.flatMap(UUID.init(uuidString:))
        guard response.labelId == nil || labelID != nil else { throw MosemoAPIError.unexpectedResponse(statusCode: 200) }
        return FocusSessionRecord(id: id, deviceID: deviceID, startedAt: response.startedAt, endedAt: response.endedAt, targetSeconds: response.targetSeconds, workSeconds: response.workSeconds, labelID: labelID, description: response.description)
    }

    private func mappedFocusError(_ error: Error) async -> MosemoAPIError {
        let mapped = Self.mapCommon(error, statusCode: nil)
        if mapped == .authenticationRequired { try? await tokenStore.delete() }
        return mapped
    }
}

extension LiveMosemoAPIClient: ActivityAgentServing {
    public func streamAgentQuestion(id: UUID, conversationID: UUID?, text: String) async throws
        -> AsyncThrowingStream<AgentQuestionEvent, any Error> {
        let conversation: OpenAPIValueContainer = if let conversationID {
            .init(stringLiteral: conversationID.uuidString.lowercased())
        } else {
            nil
        }
        do {
            let output = try await agentQuestionClient.agentQuestionsStream(body: .json(.init(
                conversationId: conversation, id: id.uuidString.lowercased(), text: text)))
            switch output {
            case .ok(let response): return AgentQuestionEventReader.events(try response.body.textEventStream)
            case .unauthorized: throw MosemoAPIError.authenticationRequired
            case .code402(let response): throw Self.agentError(try? response.body.json.error.status, statusCode: 402)
            case .notFound(let response): throw Self.agentError(try? response.body.json.error.status, statusCode: 404)
            case .conflict(let response): throw Self.agentError(try? response.body.json.error.status, statusCode: 409)
            case .unprocessableContent: throw MosemoAPIError.validationFailed
            case .serviceUnavailable(let response): throw Self.agentError(try? response.body.json.error.status, statusCode: 503)
            case .methodNotAllowed: throw Self.error(forHTTPStatus: 405)
            case .internalServerError: throw Self.error(forHTTPStatus: 500)
            case .undocumented(let code, _): throw Self.error(forHTTPStatus: code)
            }
        } catch {
            let mapped = await mappedAgentError(error)
            // A cancelled attempt must not read as a network failure that the caller would send again.
            if Task.isCancelled { throw CancellationError() }
            throw mapped
        }
    }

    public func stopAgentQuestion(id: UUID) async throws -> AgentQuestion? {
        do {
            let output = try await agentStopClient.agentQuestionStop(path: .init(questionId: id.uuidString.lowercased()))
            switch output {
            case .ok(let response): return try Self.agentQuestion(response.body.json)
            case .noContent: return nil
            case .unauthorized: throw MosemoAPIError.authenticationRequired
            case .unprocessableContent: throw MosemoAPIError.validationFailed
            case .notFound: throw Self.error(forHTTPStatus: 404)
            case .methodNotAllowed: throw Self.error(forHTTPStatus: 405)
            case .internalServerError: throw Self.error(forHTTPStatus: 500)
            case .undocumented(let code, _): throw Self.error(forHTTPStatus: code)
            }
        } catch { throw await mappedAgentError(error) }
    }

    public func listAgentConversations() async throws -> [AgentConversationSummary] {
        do {
            let output = try await authenticatedClient.agentConversationsList()
            switch output {
            case .ok(let response):
                return try response.body.json.map { summary in
                    guard let id = UUID(uuidString: summary.id) else { throw MosemoAPIError.unexpectedResponse(statusCode: 200) }
                    return AgentConversationSummary(id: id, title: summary.title, createdAt: summary.createdAt, lastAskedAt: summary.lastAskedAt)
                }
            case .unauthorized: throw MosemoAPIError.authenticationRequired
            case .notFound(let response): throw Self.agentError(try? response.body.json.error.status, statusCode: 404)
            case .methodNotAllowed: throw Self.error(forHTTPStatus: 405)
            case .internalServerError: throw Self.error(forHTTPStatus: 500)
            case .undocumented(let code, _): throw Self.error(forHTTPStatus: code)
            }
        } catch { throw await mappedAgentError(error) }
    }

    public func agentConversation(id: UUID) async throws -> AgentConversation {
        do {
            let output = try await authenticatedClient.agentConversationGet(path: .init(conversationId: id.uuidString.lowercased()))
            switch output {
            case .ok(let response):
                let conversation = try response.body.json
                guard let conversationID = UUID(uuidString: conversation.id) else {
                    throw MosemoAPIError.unexpectedResponse(statusCode: 200)
                }
                return AgentConversation(id: conversationID, title: conversation.title, createdAt: conversation.createdAt,
                                         questions: try conversation.questions.map(Self.agentQuestion))
            case .unauthorized: throw MosemoAPIError.authenticationRequired
            case .notFound(let response): throw Self.agentError(try? response.body.json.error.status, statusCode: 404)
            case .unprocessableContent: throw MosemoAPIError.validationFailed
            case .methodNotAllowed: throw Self.error(forHTTPStatus: 405)
            case .internalServerError: throw Self.error(forHTTPStatus: 500)
            case .undocumented(let code, _): throw Self.error(forHTTPStatus: code)
            }
        } catch { throw await mappedAgentError(error) }
    }

    public func deleteAgentConversation(id: UUID) async throws {
        do {
            let output = try await authenticatedClient.agentConversationDelete(path: .init(conversationId: id.uuidString.lowercased()))
            switch output {
            case .noContent: return
            case .unauthorized: throw MosemoAPIError.authenticationRequired
            case .notFound(let response): throw Self.agentError(try? response.body.json.error.status, statusCode: 404)
            case .conflict(let response): throw Self.agentError(try? response.body.json.error.status, statusCode: 409)
            case .unprocessableContent: throw MosemoAPIError.validationFailed
            case .methodNotAllowed: throw Self.error(forHTTPStatus: 405)
            case .internalServerError: throw Self.error(forHTTPStatus: 500)
            case .undocumented(let code, _): throw Self.error(forHTTPStatus: code)
            }
        } catch { throw await mappedAgentError(error) }
    }

    static func agentQuestion(_ response: Components.Schemas.QuestionResponse) throws -> AgentQuestion {
        guard let id = UUID(uuidString: response.id), let conversationID = UUID(uuidString: response.conversationId) else {
            throw MosemoAPIError.unexpectedResponse(statusCode: 200)
        }
        return AgentQuestion(id: id, conversationID: conversationID, text: response.text,
                             askedAt: response.askedAt, answerText: response.answer.text,
                             evidence: AgentEvidenceMapper.evidence(response.answer.evidence),
                             stopped: response.answer.stopped)
    }

    /// The two 409 responses share an HTTP status, so `error.status` decides the case.
    static func agentError(_ status: String?, statusCode: Int) -> MosemoAPIError {
        switch status {
        case "AGENT_CONVERSATION_NOT_FOUND": .agentConversationNotFound
        case "AGENT_QUESTION_CONFLICT": .agentQuestionConflict
        case "AGENT_CONVERSATION_BUSY": .agentConversationBusy
        case "AGENT_USAGE_DENIED": .agentUsageDenied
        case "AGENT_ANSWER_UNAVAILABLE": .agentAnswerUnavailable
        default: error(forHTTPStatus: statusCode)
        }
    }

    private func mappedAgentError(_ error: Error) async -> MosemoAPIError {
        let mapped = Self.mapCommon(error, statusCode: nil)
        if mapped == .authenticationRequired { try? await tokenStore.delete() }
        return mapped
    }
}
