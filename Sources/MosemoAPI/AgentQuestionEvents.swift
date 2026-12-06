import Foundation
import OpenAPIRuntime

/// Reads a question stream's `text/event-stream` body as `AgentQuestionEvent`s, choosing the `data` type by `event` name.
enum AgentQuestionEventReader {
    static func events(_ body: HTTPBody) -> AsyncThrowingStream<AgentQuestionEvent, any Error> {
        let reader = Reader(events: body.asDecodedServerSentEvents().makeAsyncIterator())
        return AsyncThrowingStream { try await reader.next() }
    }

    /// `AsyncThrowingStream(unfolding:)` calls `next()` one at a time, so the iterator is never used concurrently.
    private final class Reader<Events: AsyncIteratorProtocol>: @unchecked Sendable where Events.Element == ServerSentEvent {
        private var events: Events?

        init(events: Events) {
            self.events = events
        }

        func next() async throws -> AgentQuestionEvent? {
            while events != nil {
                let received: ServerSentEvent?
                do {
                    received = try await events?.next()
                } catch {
                    events = nil
                    if Task.isCancelled { throw CancellationError() }
                    throw MosemoAPIError.agentStreamInterrupted
                }
                guard let received else {
                    events = nil
                    throw MosemoAPIError.agentStreamInterrupted
                }
                guard let event = try AgentQuestionEventReader.event(received) else { continue }
                // Nothing follows an end event; dropping the iterator closes the connection.
                if event.isTerminal { events = nil }
                return event
            }
            return nil
        }
    }

    /// Returns nil for comments, unknown event names and evidence this client cannot read.
    static func event(_ event: ServerSentEvent) throws -> AgentQuestionEvent? {
        guard let name = event.event, let data = event.data.map({ Data($0.utf8) }) else { return nil }
        do {
            switch name {
            case "accepted":
                let accepted = try decoder.decode(Components.Schemas.QuestionAcceptedEvent.self, from: data)
                guard let id = UUID(uuidString: accepted.id),
                      let conversationID = UUID(uuidString: accepted.conversationId) else {
                    throw MosemoAPIError.unexpectedResponse(statusCode: 200)
                }
                return .accepted(id: id, conversationID: conversationID, askedAt: accepted.askedAt)
            case "evidence":
                guard let item = try? decoder.decode(OpenAPIValueContainer.self, from: data) else { return nil }
                return AgentEvidenceMapper.evidence([item]).first.map(AgentQuestionEvent.evidence)
            case "text":
                return .text(try decoder.decode(Components.Schemas.AnswerTextEvent.self, from: data).delta)
            case "textRollback":
                return .textRollback
            case "done":
                return .done(try LiveMosemoAPIClient.agentQuestion(
                    decoder.decode(Components.Schemas.QuestionResponse.self, from: data)))
            case "cancelled":
                let cancelled = try decoder.decode(Components.Schemas.QuestionCancelledEvent.self, from: data)
                guard let id = UUID(uuidString: cancelled.id) else { throw MosemoAPIError.unexpectedResponse(statusCode: 200) }
                return .cancelled(id: id)
            case "error":
                let response = try decoder.decode(Components.Schemas.ErrorResponse.self, from: data)
                return .error(LiveMosemoAPIClient.agentError(response.error.status, statusCode: response.error.code))
            default:
                return nil
            }
        } catch let error as MosemoAPIError {
            throw error
        } catch {
            throw MosemoAPIError.unexpectedResponse(statusCode: 200)
        }
    }

    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        let dates = MosemoDateTranscoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            try dates.decode(try decoder.singleValueContainer().decode(String.self))
        }
        return decoder
    }()
}
