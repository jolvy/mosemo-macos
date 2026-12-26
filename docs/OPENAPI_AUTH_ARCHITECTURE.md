# macOS OpenAPI·인증 아키텍처

이 문서는 서버가 제공한 OpenAPI artifact를 Mosemo macOS 앱에서 사용하는
구조와 Kakao 로그인 경계를 설명한다. 서버 계약의 설계·변경·배포는 이 저장소의
범위가 아니다. 상위 `openapi.json`을 클라이언트 계약으로 사용하며, 생성 전에
형제 저장소의 `mosemo-server/openapi/openapi.json`과 일치하는지 확인한다.

관련 결정의 배경은 다음 ADR에 보존한다.

- [ADR-0001: OpenAPI 생성 코드를 MosemoAPI 내부에 둔다](adr/0001-keep-generated-openapi-inside-mosemo-api.md)
- [ADR-0002: 브라우저 OAuth와 generated API 호출을 분리한다](adr/0002-separate-browser-oauth-from-generated-api.md)

## 목표와 범위

이번 설계의 목표는 다음 세 가지다.

1. `CollectorCore`가 서버·전송 기술을 모르는 수집 도메인으로 남는다.
2. OpenAPI 생성 코드는 앱 전체에 노출하지 않고 손으로 작성한 API 경계 뒤에 둔다.
3. 브라우저 OAuth, 일회용 코드 교환, Bearer 인증과 자격 증명 보관의 책임을
   분리한다.

현재 서버 통신 범위는 Kakao 로그인 시작, access token 교환, 현재 계정 조회,
Device 등록, 활동 레코드 등록과 날짜별 관찰 타임라인 조회 API다. 앱은 Collector 관찰을
개인정보 필터 후 암호화 로컬 대기열에 먼저 저장하고 이 API로 순차 전송한다.

## 모듈 구조

```mermaid
flowchart LR
    App[MosemoApp] --> Core[CollectorCore]
    App --> PublicAPI[MosemoAPIClient]

    subgraph API[MosemoAPI Swift module]
        PublicAPI --> Live[LiveMosemoAPIClient]
        Live --> Anonymous[Anonymous generated Client]
        Live --> Authenticated[Authenticated generated Client]
        Authenticated --> Middleware[Bearer middleware]
        Middleware --> Storage[Debug SQLite / Release Keychain storage]
        Anonymous --> Transport[OpenAPI URLSession transport]
        Authenticated --> Transport
        Generated[Generated APIProtocol and DTOs] --- Anonymous
        Generated --- Authenticated
    end

    Boundary[CollectorCore has no network or API dependency] -.-> Core
```

SwiftPM이 구조의 단일 기준이다.

| 대상 | 역할 | 의존성 |
| --- | --- | --- |
| `CollectorCore` | 수집 상태와 안전 이벤트를 다루는 순수 도메인 | 없음 |
| `MosemoAPI` | 생성 client, transport, 인증, 저장 adapter, 오류·모델 변환 | OpenAPI runtime, URLSession transport, HTTPTypes |
| `MosemoApp` | SwiftUI/AppKit UI와 `AuthCoordinator` | `CollectorCore`, `MosemoAPI` |

Xcode 프로젝트에는 `Mosemo` 앱 target만 둔다. `CollectorCore`와 `MosemoAPI`는
루트 local package의 library product를 연결하며, 중복 Xcode target과 테스트
target을 만들지 않는다. 패키지 테스트는 `swift test`로 실행한다.

## 공개 API 경계

앱이 의존하는 인터페이스는 다음과 같다.

```swift
public protocol MosemoAPIClient: TimelineFetching, Sendable {
    func makeKakaoLoginURL(codeChallenge: String) throws -> URL

    func authenticate(
        authorizationCode: String,
        codeVerifier: String
    ) async throws -> Account

    func currentAccount() async throws -> Account
    func registerDevice(idempotencyKey: UUID) async throws -> Device
    func createActivity(_ record: ActivityRecord) async throws -> ActivityCreateResult
    func deleteAccount() async throws
    func signOut() async throws
}

public protocol TimelineFetching: Sendable {
    func fetch(day: TimelineDate, timeZoneID: String) async throws -> TimelineDay
}
```

모듈 밖에 공개하는 주요 타입은 `MosemoAPIClient`, `LiveMosemoAPIClient`, `Account`,
`AccountProvider`, `Device`, `DeviceRegistrationState`,
`DeviceRegistrationStateStoring`, `KeychainDeviceRegistrationStateStore`,
`SQLiteDeviceRegistrationStateStore`, `MosemoAPIStorage`,
`DeviceRegistrationManager`, `ActivityRecord`, `ActivityRecordMetadata`,
`ActivityRecordMetadataResolver`, `ActivityCreateResult`, `TimelineDay`,
`TimelineSegment`, `TimelineFetching`, `MosemoAPIError`와 앱
인증에 필요한 PKCE·callback 처리 타입이다. 생성된 `Client`, `APIProtocol`,
`Components.Schemas.*`는
`internal`이며 앱 UI와
`CollectorCore`에서 직접 사용할 수 없다. raw access token도 public API의
반환값이 아니다.

서버 DTO의 account UUID, provider, 계정 시간대, 생성 시각과 마지막 인증 시각은
라벨 검토 경계는 `LabelReviewReading`과 값 타입
`LabelCatalogEntry`, `PendingLabelTimelineSegment`, `RemoteLabelProposal`,
`RemoteSegmentLabelState`를 공개한다. 생성 DTO는 `LiveMosemoAPIClient` 안에서 이
값 타입으로 변환된다.

`LiveMosemoAPIClient`가 앱의 `Account`로 명시적으로 변환한다. 서버 스키마가
바뀌면 생성 타입을 사용하는 이 변환 경계까지 수정 범위를 제한한다.
활동 모델은 `ActivityRecordMetadata`에 서버 발급 Device UUID, event ID, sequence,
관측 시각, timezone ID와 UTC offset을 담는다. `ActivityRequestMapper`가 이 공개
모델과 상세·opaque 컨텍스트를 generated DTO로 변환하며, Collector와 네트워크
계층을 분리한다. `ActivityRecordMetadataResolver`는 인증된 `Account`의 UUID로
저장 상태를 매번 조회하고, 확인된 Device UUID가 있을 때만 메타데이터를 만든다.
저장된 Device가 없으면 `deviceRegistrationRequired`를 반환하며 임의 UUID 생성이나
Device 등록 API 호출은 하지 않는다. Device 등록은 호출자가 제공한 UUID
`Idempotency-Key`를 그대로 보내고 서버의 `deviceId`를 UUIDv7으로 검증한 뒤
`Device(id:)`로 반환한다. 이 API 계층은
`DeviceRegistrationManager`가 계정 UUID별 저장 상태를 읽고, pending 멱등 키를
API 호출 전에 저장하며, 성공한 `deviceId`와 함께 pending 키를 정리한다. Debug
빌드는 SQLite 저장 adapter를 사용하고 Release 빌드는 Keychain adapter를 사용한다.
`LiveMosemoAPIClient` 자체는 멱등 키를 생성하거나 재시도하지 않는다.
`EncryptedActivityQueue`는 계정·Device별 event ID와 sequence를 원자적으로 배정하고
AES-GCM으로 본문을 암호화한다. 암호화 키는 Debug·Release 모두 Keychain에 저장한다.
앱의 `OfflineActivityCoordinator`가 필터 완료 명령을 FIFO로 저장한 뒤 선두 레코드의
일치하는 ACK를 확인할 때만 제거하며, 재시도와 계정 세대 격리를 맡는다.
타임라인은 계정의 시간대로 선택한 날짜를 `date` 쿼리로 보낸다. 서버 응답은
날짜·시간대 필드가 없는 구간 배열이므로 요청 날짜, 계정 시간대와 배열 순서를
그대로 `TimelineDay`에 담는다. 미전송 로컬 이벤트는 합치지 않는다.

## OpenAPI 계약과 생성 코드

| 항목 | 현재 값 |
| --- | --- |
| 입력 | 기본값 `../openapi.json`; `MOSEMO_SERVER_OPENAPI_SNAPSHOT` 설정 시 지정한 서버 스냅샷 |
| 설정 | `Sources/MosemoAPI/openapi-generator-config.yaml` |
| 생성 모드 | `types`, `client` |
| 접근 수준 | `internal` |
| 이름 전략 | `idiomatic` |
| 포함 operation | token 교환, 현재 계정 조회, 라벨 목록·검토 타임라인·구간 상태 조회, Device 등록, 활동 레코드 생성, 관찰 타임라인 조회, 활동 에이전트 스트리밍 질문·답변 중단·대화 목록·대화 조회·대화 삭제 |
| 포함 schema | 활동 에이전트 근거 형식 4개(`LapsePatternEvidenceResponse`, `LapseContextEvidenceResponse`, `UsageEvidenceResponse`, `TargetTransitionsEvidenceResponse`), 스트리밍 질문 이벤트 형식 4개(`QuestionAcceptedEvent`, `AnswerTextEvent`, `AnswerTextRollbackEvent`, `QuestionCancelledEvent`) |
| generator | `1.13.0` |
| runtime | `1.12.0` |
| URLSession transport | `1.3.0` |

브라우저가 소유하는 login/callback endpoint는 생성 operation에서 제외한다.
`/api/v1/auth/kakao/login` URL은 wrapper가 만들고 callback은
`ASWebAuthenticationSession`이 수신한다. 생성 client가 호출하는 endpoint는
`POST /api/v1/auth/token`, `GET /api/v1/accounts/me`,
`POST /api/v1/devices`, `POST /api/v1/activities`,
`GET /api/v1/labels`, `GET /api/v1/activities/label-timeline`,
`GET /api/v1/activities/segments/{segment_id}/label-state`,
`GET /api/v1/activities/timeline`,
`POST /api/v1/agent/questions/stream`, `POST /api/v1/agent/questions/{question_id}/stop`,
`GET /api/v1/agent/conversations`, `GET`·`DELETE /api/v1/agent/conversations/{conversation_id}`이다.

초기에는 build-tool plugin에서 빌드할 때마다 코드를 생성하려 했다. 실제 Xcode
Debug build에서 plugin 검증 단계가 실패해 command plugin으로 미리 생성한
`GeneratedSources`를 커밋하는 방식으로 전환했다. 일반 Xcode build와 archive는
generator plugin 실행 권한에 의존하지 않는다.

CI는 서버 저장소를 형제 디렉터리에 checkout해 상위 계약 파일을 준비하고,
command plugin을 다시 실행한 뒤 committed `GeneratedSources`와 diff를 비교한다.
루트 `Package.resolved`와 Xcode
workspace의 `Package.resolved`를 함께 커밋해 SwiftPM과 Xcode의 의존성 해석을
고정한다.

## Kakao 로그인 흐름

```mermaid
sequenceDiagram
    actor User
    participant Auth as AuthCoordinator
    participant Browser as ASWebAuthenticationSession
    participant Server as Mosemo server
    participant API as LiveMosemoAPIClient
    participant Storage as Debug SQLite / Release Keychain

    User->>Auth: 카카오 로그인
    Auth->>Auth: verifier 생성, S256 challenge 계산
    Auth->>API: makeKakaoLoginURL(challenge)
    API-->>Auth: /auth/kakao/login URL
    Auth->>Browser: 로그인 URL 열기
    Browser->>Server: 브라우저 OAuth 흐름
    Server-->>Browser: io.mosemo.app:/auth/callback?code=...
    Browser-->>Auth: callback URL
    Auth->>Auth: scheme, host, path, code 검증
    Auth->>API: authenticate(code, verifier)
    API->>Server: POST /api/v1/auth/token
    Server-->>API: access token, expires_in
    API->>Storage: token과 expiresAt 저장
    API->>Server: GET /api/v1/accounts/me + Bearer
    Server-->>API: account DTO
    API-->>Auth: Account
    Auth->>Storage: account별 Device 상태 조회
    alt 저장된 deviceId 없음
        Storage-->>Auth: pending key 또는 없음
        Auth->>Storage: 없으면 UUID 멱등 키 저장
        Auth->>API: registerDevice(idempotencyKey)
        API->>Server: POST /api/v1/devices + Bearer
        Server-->>API: deviceId
        API-->>Auth: Device
        Auth->>Storage: deviceId 저장 및 pending key 정리
    else 저장된 deviceId 있음
        Storage-->>Auth: Device 재사용
    end
    Auth-->>User: 로그인 및 Device 등록 상태 표시
```

고정 식별자는 다음과 같다.

| 항목 | 값 |
| --- | --- |
| bundle ID | `io.mosemo.app` |
| callback | `io.mosemo.app:/auth/callback` |
| callback scheme | `io.mosemo.app` |
| callback host | 없음 |
| callback path | `/auth/callback` |

`AuthCoordinator`는 `@MainActor`에서 browser session과 화면 상태를 관리한다.
동시에 두 로그인을 시작하지 않으며 두 번째 요청에는 진행 중 상태를 알린다.
`code_verifier`는 파일, UserDefaults, Keychain에 저장하지 않고 로그인 처리 동안
메모리에만 유지한다. 성공, 실패, 취소 후 session과 verifier 참조를 제거한다.

callback은 scheme·host·path가 모두 정확히 일치해야 한다. `code`는 정확히 한
개이며 비어 있지 않아야 한다. `error=access_denied`는 취소, 다른 단일 `error`는
인증 실패로 처리하고 중복 code/error는 잘못된 callback으로 거절한다.

## token과 HTTP 처리

token 교환에는 익명 generated client를, 현재 계정 조회와 Device 등록에는 인증
generated client를 사용한다. 인증 middleware는 매 요청마다 현재 빌드의 저장 adapter에서
값을 읽어 유효기간을 확인하고 `Authorization: Bearer ...` 헤더를 추가한다.

저장 adapter에는 raw token과 서버의 `expires_in`으로 계산한 `expiresAt`을 함께
저장한다. Debug에서는 이 값이 앱 전용 SQLite에 저장되고 Release에서는 Keychain에
저장된다. 만료된 token 또는 인증 요청의 401 응답에서는 현재 저장소의 token을 비우고
`authenticationRequired`를 반환한다. 로그아웃도 서버 호출 없이 로컬 자격 증명을
삭제하지만, 계정별 Device 등록 상태는 유지해 같은 계정의 재로그인에서 Device를
재사용한다. Device 등록 상태의 pending 멱등 키는
전송 실패·응답 유실·앱 재시작 뒤에도 같은 계정과 함께 보존한다.

### 계정 삭제

`deleteAccount()`는 인증 generated client로 `DELETE /api/v1/accounts/me`를 보낸다.
사이드바의 「계정 삭제」는 확인 대화상자만 띄우고, 사용자가 대화상자의 「계정 삭제」를
눌렀을 때만 `AuthCoordinator.confirmAccountDeletion()`이 요청을 보낸다.

- `204`: `AuthCoordinator`가 로컬 정리를 한 곳에서 수행한다. 순서는 활동 수집·전송
  중지(`OfflineActivityCoordinator.activate(nil)`) → 대기 중인 쓰기 완료 → 그 계정의
  암호화 대기열 삭제(미전송 기록 포함) → 계정별 Device 등록 상태 삭제 → token 삭제다.
  서버가 그 계정을 더 받지 않으므로 각 단계는 실패해도 다음 단계로 진행하고 로그아웃한다.
  로그인 화면에 「계정이 삭제되었습니다.」를 보여 준다.
- `401`: 「이미 삭제됨」과 「token 만료」를 구분할 수 없으므로 평소 401처럼 로그아웃
  상태로만 바꾸고 대기열과 Device 등록 상태는 보존한다. token이 없거나 만료되어 요청이
  나가지 않은 경우도 같다.
- `503 AUTH_ACCOUNT_BUSY`: `Retry-After`(없으면 1초)를 기다려 최대 3번 다시 보낸다.
  그래도 503이면 「잠시 뒤 다시 시도해 주세요.」를 보여 주고 아무것도 지우지 않는다.
- 네트워크 오류·timeout·그 밖의 5xx와 예상하지 못한 응답: 「계정 삭제를 요청하지
  못했습니다. 다시 시도해 주세요.」를 보여 주고 자동 재시도하지 않으며 아무것도 지우지
  않는다.

token 교환이 `403 AUTH_ACCOUNT_DELETION_PENDING`이면 로그인 상태가 되지 않고
「계정 삭제를 처리하고 있습니다. 삭제가 끝난 뒤 다시 가입할 수 있습니다.」를 보여 준다.
자동 재시도하지 않는다.

초기 버전에는 refresh token이 없다. 따라서 401을 재시도하지 않으며 사용자가
다시 로그인해야 한다. 일회용 authorization code를 사용하는 token 교환도 자동
재시도하지 않는다. 별도 범용 재시도 계층은 두지 않는다.

API용 `URLSession`은 ephemeral configuration을 사용한다. request timeout은
30초, resource timeout은 60초이며 URL cache와 cookie storage를 사용하지 않는다.
OAuth cookie는 API transport가 아니라 시스템 browser session의 책임이다.

### 활동 에이전트

`ActivityAgentServing`이 스트리밍 질문 보내기, 답변 중단, 대화 목록·조회·삭제를
공개한다. 답변 하나의 처리 상한이 45초이므로 질문은 이벤트 사이(request) 60초, 전체(resource)
120초의 별도 ephemeral 세션(`agentQuestionSessionConfiguration()`)으로 보낸다. 답변 중단은
서버가 중단 처리를 끝낸 뒤 응답하므로 15초 세션(`agentStopSessionConfiguration()`)으로 보낸다.
한 번에 받는 질문(`POST /api/v1/agent/questions`)은 쓰지 않으며 생성 코드에도 없다.

- 스트리밍 질문(`streamAgentQuestion`)은 200 `text/event-stream` 본문을
  `asDecodedServerSentEvents()`로 읽고 `event` 이름으로 `data`의 형식을 골라
  `AgentQuestionEvent`의 비동기 순서열로 내준다(`AgentQuestionEventReader`). 생성기는 이벤트
  형식들을 묶은 union 타입을 만들지 않으므로 이벤트 형식 4개는 `filter.schemas`로 생성한다.

  | `event` | `data` | `AgentQuestionEvent` |
  | --- | --- | --- |
  | `accepted` | `QuestionAcceptedEvent` | `.accepted(id:conversationID:askedAt:)` |
  | `evidence` | 답변 근거 항목 하나 | `.evidence(AgentEvidence)`, 모르는 `kind`·읽지 못한 항목은 건너뜀 |
  | `text` | `AnswerTextEvent` | `.text(delta)` |
  | `textRollback` | `AnswerTextRollbackEvent` | `.textRollback` |
  | `done` | `QuestionResponse` | `.done(AgentQuestion)`, 끝 |
  | `cancelled` | `QuestionCancelledEvent` | `.cancelled(id:)`, 끝 |
  | `error` | `ErrorResponse` | `.error(MosemoAPIError)`, 끝 |

  모르는 `event` 이름과 SSE 주석 줄은 건너뛴다. 끝 이벤트 뒤에는 더 읽지 않고 연결을 닫는다.
- 스트림이 열리기 전의 실패(시간 초과·네트워크 오류·접수 전 오류 응답)는 `streamAgentQuestion`
  호출이 던진다. 열린 스트림이 끝 이벤트 없이 끝나거나 끊기면 순서열을 읽는 쪽이
  `agentStreamInterrupted`를 받는다. 알려진 이벤트의 `data`가 형식에 맞지 않으면
  `unexpectedResponse(statusCode: 200)`을 받는다.
- 답변 중단(`stopAgentQuestion`)은 본문 없이 보내고, 200이면 저장된 질문·답변, 204면 `nil`
  ("저장된 것이 없음")을 돌려준다.
- 모든 답변 모델(`AgentQuestion`)은 `stopped`를 가진다. 중단으로 끝난 답변이면 true다.

- 새 대화의 첫 질문은 요청 본문에 `"conversationId": null`을 실어 보낸다. 생성기가
  null 분기가 있는 `anyOf`를 건너뛰므로 `update_openapi.sh`가 이 속성을 타입 없는 값
  (`OpenAPIValueContainer`)으로 정규화해 필수 키를 유지한다.
- `answer.evidence` 항목은 서버가 종류를 늘릴 수 있으므로 생성기 입력에서 타입 없는 값으로
  읽는다. 모르는 `kind`가 섞여도 답변 전체가 실패하지 않는다. 근거 형식 4개는
  `filter.schemas`로 생성 코드에 남긴다. `AgentEvidenceMapper`가 항목마다 `kind`를 보고 해당 생성
  형식으로 다시 읽어 `AgentQuestion.evidence`(`AgentEvidence`)로 옮기며, 모르는 `kind`나 형식이 맞지
  않는 항목은 건너뛰고 나머지는 서버 순서를 지킨다. 근거 형식의 null 허용 필수 필드(대상, `host`,
  창·탭 제목, `labelId`, `previousFocus`, `toMinutes`, `entryTarget`)는 `update_openapi.sh`가
  optional로 정규화한다.
- 화면은 답변 아래에 근거를 카드로 그린다(`AnswerEvidencePresentation.swift`의 순수 표시 규칙,
  `AnswerEvidenceView.swift`의 Swift Charts 그래프와 표). 값은 다시 계산하지 않고, 순위 목록은 앞의
  5개와 나머지를 합한 「그 밖 N개」 한 줄로 줄인다.
- 자동 재전송은 화면 모델(`ActivityChatViewModel`)이 맡는다. 스트림이 열리기 전의 timeout·네트워크
  오류와 끝 이벤트 없는 끊김(`agentStreamInterrupted`)은 2초 뒤 최대 3번,
  `AGENT_CONVERSATION_BUSY`는 2초 간격 최대 50번 다시 보내며 같은 질문 `id`·`text`·`conversationId`를
  쓴다. 두 횟수는 따로 센다.
- 화면 모델은 이벤트를 받는 대로 답변 자리에 반영한다. `text`는 이어 붙이고, `textRollback`은 글을
  비우고, `accepted`는 글과 조회 단계를 비운다(재접수면 답변이 처음부터 다시 온다). `evidence`는 근거
  종류별 문구 한 줄을 조회 단계로 쌓는다. `done`의 본문으로 확정하고 그 `conversationId`를 대화의
  서버 식별자로 정한다.
- 한 질문은 `done`, `cancelled`, `error`, 중단 응답 200·204 가운데 처음 온 것 하나로 끝난다. 보내기와
  「다시 보내기」마다 시도 식별자를 새로 두고, 끝난 질문이나 이전 시도의 이벤트·중단 응답은 무시한다.
- 「중단」은 `accepted`를 받았거나 재전송이 `AGENT_CONVERSATION_BUSY`를 받은 뒤 누를 수 있다. 중단
  응답을 기다리는 동안 열린 스트림은 그대로 받고 자동 재전송은 보내지 않는다. 중단 요청이 실패하면
  질문이 끝나지 않았을 때만 문구를 보이고, 멈춰 둔 재전송을 다시 시작한다.
- 대화, 질문·답변 문장, 답변 근거(창·탭 제목과 호스트 포함), 입력 중인 글은 메모리에만 두고
  파일·DB·UserDefaults·로그에 쓰지 않는다.

## 오류 변환

UI는 HTTP status나 생성 response enum을 직접 판단하지 않는다.

| operation/상황 | 앱 오류 | 추가 처리 |
| --- | --- | --- |
| token 400 | `invalidAuthorizationCode` | 재시도하지 않음 |
| token 422 | `validationFailed` | 재시도하지 않음 |
| token 403 `AUTH_ACCOUNT_DELETION_PENDING` | `accountDeletionPending` | 재시도하지 않음. 그 밖의 403은 `unexpectedResponse(statusCode: 403)` |
| 계정 삭제 401 | `authenticationRequired` | token 삭제, 대기열·Device 등록 상태 보존 |
| 계정 삭제 503 | `retryableServerError(statusCode: 503, retryAfter:)` | `AuthCoordinator`가 최대 3번 재시도 |
| account 401 | `authenticationRequired` | 현재 저장소의 token 삭제 |
| Device 등록 401 | `authenticationRequired` | token 삭제, pending 등록 상태 보존 |
| Device 등록 422 | `validationFailed` | 재시도하지 않음 |
| Device 등록 201의 잘못된 `deviceId` | `unexpectedResponse(statusCode: 201)` | UUIDv7 검증 |
| 활동 메타데이터 준비 시 저장된 Device 없음 | `deviceRegistrationRequired` | 활동 요청을 보내지 않음 |
| 5xx | `serverError(statusCode:)` | 인증 및 pending 등록 상태 보존 |
| timeout | `timedOut` | 인증 및 pending 등록 상태 보존 |
| 기타 URL 오류 | `networkUnavailable` | 인증 및 pending 등록 상태 보존 |
| 예상하지 못한 HTTP 응답 | `unexpectedResponse(statusCode:)` | status 보존 |
| 저장소 실패 | `credentialStorageFailed` | 자격 증명 상태를 성공으로 표시하지 않음 |
| 에이전트 401 | `authenticationRequired` | token 삭제, 화면은 `authenticationFailed`로 로그아웃 |
| 에이전트 404 `AGENT_CONVERSATION_NOT_FOUND` | `agentConversationNotFound` | 대화를 목록에서 뺌 |
| 에이전트 409 `AGENT_QUESTION_CONFLICT` | `agentQuestionConflict` | 「다시 보내기」는 새 질문 `id` 사용 |
| 에이전트 409 `AGENT_CONVERSATION_BUSY` | `agentConversationBusy` | 질문은 2초 간격 최대 50번 재전송, 삭제는 재시도하지 않음 |
| 에이전트 402 `AGENT_USAGE_DENIED` | `agentUsageDenied` | 재시도하지 않음 |
| 에이전트 503 `AGENT_ANSWER_UNAVAILABLE` | `agentAnswerUnavailable` | 재시도하지 않음 |
| 에이전트 422 | `validationFailed` | 재시도하지 않음 |
| 스트리밍 질문이 열린 뒤 끝 이벤트 없이 끝남·끊김 | `agentStreamInterrupted` | 순서열을 읽을 때 받음. 재전송은 화면 모델이 판단 |
| 스트리밍 질문의 `error` 이벤트 `AGENT_ANSWER_UNAVAILABLE` | `.error(.agentAnswerUnavailable)` 이벤트 | 순서열의 끝 이벤트. 자동 재전송하지 않음 |
| 답변 중단 204 | `nil` | 저장된 것이 없음 |
| 답변 중단 401·422·5xx·timeout·네트워크 오류 | `authenticationRequired`·`validationFailed`·`serverError(statusCode:)`·`timedOut`·`networkUnavailable` | 401은 token 삭제 |

형식이 깨진 오류 본문도 서버의 `detail` 문자열에 의존하지 않고 operation과
HTTP status로 분류한다. HTTP 응답을 받기 전에 발생한 알 수 없는 실패는 현재
`unexpectedResponse(statusCode: 0)`으로 표현한다. status `0`은 실제 HTTP
상태가 아니라 “응답 상태 없음”을 뜻하며, 오류 모델을 세분화할 때 별도 case로
교체할 수 있는 알려진 제한이다.

## base URL 설정

`LiveMosemoAPIClient`는 `baseURL`을 생성자로 받으며 `http` 또는 `https` scheme과
host가 있어야 한다.

- Debug Xcode configuration: `http://localhost:8000`
- SwiftPM Debug 실행의 fallback: `http://localhost:8000`
- Release: `MOSEMO_API_BASE_URL` build setting을 `Info.plist`의
  `MosemoAPIBaseURL`로 전달

Release 설정이 비어 있거나 잘못되면 앱을 crash시키지 않고 로그인 UI에 설정
오류를 표시한다. 저장소에는 실제 운영 URL을 하드코딩하지 않는다.

## Privacy 경계

`CollectorCore`에는 network framework, database framework와 API DTO가 들어갈 수
없다. 네트워크와 저장 adapter는 `MosemoAPI`에서만 허용한다. 인증·Device 상태는
Debug에서 앱 전용 SQLite, Release에서 Keychain에 저장한다. 필터 완료 활동 payload는
두 구성 모두 앱 전용 SQLite에 AES-GCM 암호문으로 저장하고 키는 Keychain에서 관리한다.
application logging 금지는 production source 전체에 적용한다.

access token, callback code, PKCE verifier는 로그와 사용자용 오류 설명에 넣지
않는다. 활동 payload에는 원문 URL·제목·키 입력 내용·클릭 좌표 등의 금지 필드를
추가할 수 없다. 활동 API는 개인정보 필터링이 끝난 공개 활동 모델만 받으며
보호 상태를 확인하지 못한 상세 맥락과 일반 관찰 실패는 영속 활동으로 만들지 않는다.

이 경계는 `scripts/check_collector_privacy.sh`에서 정적으로 확인한다.

## OpenAPI 갱신 절차

기본적으로 상위 `openapi.json`을 계약으로 사용하고 형제 서버 저장소의 스냅샷과
일치하는지 확인한다. 서버 저장소가 다른 위치에 있거나 별도 worktree를 쓸 때는
`MOSEMO_SERVER_OPENAPI_SNAPSHOT`으로 스냅샷 경로를 직접 지정한다.

```sh
cp ../mosemo-server/openapi/openapi.json ../openapi.json
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer \
scripts/update_openapi.sh
```

```sh
MOSEMO_SERVER_OPENAPI_SNAPSHOT=/path/to/mosemo-server/openapi/openapi.json \
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer \
scripts/update_openapi.sh
```

스크립트는 다음 순서로 동작한다.

1. 기본 모드에서는 상위 계약과 서버 스냅샷이 같은지 확인한다. 지정 경로 모드에서는 해당 서버 스냅샷을 직접 읽고, OpenAPI 3.1 및 필수 operation·응답·Device 등록 header·활동 응답을 검증한다.
   `CapturedText.originalByteLength`와 선택 가능한 응답 필드를 생성기 입력에서 정규화한다.
2. 기존 `GeneratedSources`를 임시 위치에 백업한다.
3. generator가 nullable `endedAt`을 누락하지 않도록 임시 입력에서 해당 속성을 optional date-time으로 정규화한다. 질문의 `conversationId`, 라벨 제안의 `strength`, 답변 근거 항목은 타입 없는 값으로, 근거 형식의 null 허용 필수 필드는 optional로 정규화한다. 서버 계약 파일은 수정하지 않는다.
4. generator 입력용 `Sources/MosemoAPI/openapi.json` 링크를 임시로 만든다.
5. command plugin으로 Swift 코드를 생성한다.
6. `MosemoAPI` target build와 전체 `swift test`를 실행한다.
7. 임시 링크를 제거한다.
8. 검증 실패 시 generated source를 이전 상태로 복구한다.

일반 앱 build는 커밋된 generated source를 사용하므로 서버 저장소를 요구하지 않는다.
CI는 실행 중인 서버나 네트워크 endpoint에서 명세를 다운로드하지 않고, 별도로
checkout한 서버 저장소의 계약 파일을 상위 계약으로 복사한다.

## 테스트와 완료 기준

`MosemoAPITests`는 실제 네트워크 대신 generated `APIProtocol` fake를 주입한다.
다음 경계를 검증한다.

- token 200·400·422·403과 account 200·401 매핑
- 계정 삭제의 경로·Bearer·204·401·503·5xx·네트워크 오류 매핑과 token 없는 요청 차단
- Device 등록의 요청 경로·Bearer·멱등 키·빈 본문·201 응답과 오류 매핑
- 형식이 깨진 400·401 본문의 status 기반 처리
- Bearer header 삽입, token 만료와 401 정리, 로그아웃
- SQLite Debug 및 Keychain Release 저장소의 실제 round trip
- generated account DTO에서 앱 `Account`로의 변환
- 타임라인 날짜·Bearer 조회, 상세·opaque·공백 매핑, 서버 순서와 열린/0초 구간 보존,
  빈 응답·401·서버/네트워크 오류와 계정 시간대의 날짜 선택
- 활동 observation·collection state DTO 변환, discriminator와 값 상태, 201 event ID 검증
- 활동 401·404·409·422·500 및 네트워크 오류 매핑과 자동 재시도 없음
- RFC 7636 PKCE vector와 무작위 verifier 형식
- login URL과 callback 성공·오류·취소·중복 값 검증
- Device 등록 상태의 최초 저장, 성공 후 재실행, 응답 유실 재시도, 계정별 분리,
  401·일시적 실패 보존
- timeout과 network 오류 변환
- 활동 에이전트 질문의 `conversationId` null 직렬화, 모르는 근거 `kind` 허용, 근거 네 종류의
  서버 순서·필드·null 값 매핑, 60초 세션,
  `error.status`별 오류 매핑과 대화 목록·조회·삭제 경로
- 스트리밍 질문의 이벤트 순서·모르는 이벤트와 주석 건너뛰기·`cancelled`·`error` 이벤트, 접수 전 오류
  일곱 가지 매핑, 열리기 전 실패와 열린 뒤 끊김의 구분, 60초·120초 세션
- 답변 중단의 200(`stopped`)·204·422·401·5xx·네트워크 오류 매핑과 15초 세션, 답변의 `stopped` 읽기

CI 완료 조건은 다음과 같다.

```text
OpenAPI 재생성 결과에 diff 없음
→ swift test
→ privacy 검사
→ Xcode Debug build
→ Xcode Release archive
```

2026-09-05 구현 완료 시점에는 42개 Swift test, privacy 검사, Xcode Debug build와
Release archive가 통과했다. 실제 Kakao 계정을 사용하는 end-to-end 로그인은
자동 검증에 포함하지 않았으며
[Kakao 로그인 수동 runtime 검증](AUTH_RUNTIME_CHECKLIST.md)에 별도로 기록한다.

현재 OpenAPI의 `ValidationDetail`은 `loc`, `msg`, `type`만 공개하며 생성된
Swift 타입도 같은 필드를 반영한다. wrapper는 422 본문을 해석하지 않고 HTTP
status를 `validationFailed`로 매핑한다. 활동 묶음 전송은 예외로 `error.status`와 `loc`을
읽는다. `INVALID_ARGUMENT`는 `activityBatchRejectedAsInvalid(indices:)`로 바꾼다.
`details`가 비어 있거나, 묶음의 레코드를 가리키는 것으로 읽을 수 없는 `loc`이 하나라도 있으면
`indices`는 묶음 전체를 뜻하는 `nil`이다. `ACTIVITY_RECORD_OUTSIDE_ACCEPTANCE_WINDOW`는
`activityRecordsOutsideAcceptanceWindow`로 바꾸되, `details`가 비어 있거나 위치를 읽을 수
없으면 `validationFailed`다. 본문이나 `status`를 읽을 수 없거나 그 밖의 `status`여도
`validationFailed`다.

## 의도적으로 제외한 것

- 서버 OpenAPI 계약의 작성·배포
- refresh token과 token refresh
- 범용 HTTP 재시도 정책
- 활동 API batching
- `ActivitySyncClient` 빈 인터페이스
- 실제 Kakao 계정이 필요한 자동 end-to-end 테스트

Collector 연결과 대기열 전송은 `OfflineActivityCoordinator`가 담당한다. event ID와
sequence, 관찰 시각과 필터 후 본문은 첫 저장에서 확정하며 재전송에서 바꾸지 않는다.
