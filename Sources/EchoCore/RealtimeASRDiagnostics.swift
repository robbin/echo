import Foundation

package enum ASRConnectionPhase: String, Equatable, Sendable {
    case idle, connecting, updateSend = "update_send", awaitUpdated = "await_updated", ready
    case paddingSend = "padding_send", finishSend = "finish_send", awaitFinished = "await_finished"
    case finished, cancelled

    var waitingForReady: Bool { self == .connecting || self == .updateSend || self == .awaitUpdated }
}

package enum ASRTerminationReason: String, Equatable, Sendable {
    case confirmed, readyTimeout = "ready_timeout", drainTimeout = "drain_timeout"
    case paddingSendTimeout = "padding_send_timeout", finishSendTimeout = "finish_send_timeout"
    case finishAckTimeout = "finish_ack_timeout", transportError = "transport_error"
    case serverError = "server_error", protocolError = "protocol_error"
    case unexpectedFinish = "unexpected_finish", cancelled
}

package enum ASRReadySource: String, Equatable, Sendable { case none, ack, fallback }
package enum ASRFinishSendState: String, Equatable, Sendable { case none, padding, sending, sent, failed }

package func classifyNetworkError(_ error: Error, httpStatus: Int? = nil) -> String {
    if let httpStatus { return "http_\(httpStatus)" }
    let ns = error as NSError
    switch ns.domain {
    case NSURLErrorDomain: return "url_\(ns.code)"
    case NSPOSIXErrorDomain: return "posix_\(ns.code)"
    default: return "other"
    }
}

package struct ASRDiagnostics: Equatable, Sendable {
    // A live snapshot is used only if the App cancels before the actor reaches a terminal event.
    package var endReason: ASRTerminationReason = .cancelled
    package var phase: ASRConnectionPhase = .idle
    package var attempts = 0
    package var reconnects = 0
    package var openMs: Int?
    package var receivedCreated = false
    package var receivedUpdated = false
    package var readyMs: Int?
    package var readyVia: ASRReadySource = .none
    package var sentAudioBytes = 0
    package var pendingAudioBytes = 0
    package var droppedQueueBytes = 0
    package var feedDroppedBytes = 0
    package var finishTx: ASRFinishSendState = .none
    package var receivedFinished = false
    package var finishAckMs: Int?
    package var speechStartedCount = 0
    package var completedCount = 0
    package var peerCloseCode: Int?
    package var httpStatus: Int?
    package var protocolError = false
    package var reconnectedAfterAudio = false
    package var unexpectedEarlyFinish = false

    // Validate even injected transports. No arbitrary string can reach the log.
    private var networkCode: String?
    package var netError: String? {
        get { networkCode }
        set {
            guard let code = newValue else { networkCode = nil; return }
            switch code {
            case "other", "connect_timeout", "send_timeout": networkCode = code
            default:
                let parts = code.split(separator: "_", maxSplits: 1, omittingEmptySubsequences: false)
                guard parts.count == 2, ["url", "posix", "http"].contains(parts[0]),
                      let number = Int(parts[1]) else { networkCode = "other"; return }
                networkCode = "\(parts[0])_\(number)"
            }
        }
    }

    package init() {}

    package func withFeedDropped(_ bytes: Int) -> Self {
        var copy = self
        copy.feedDroppedBytes = bytes
        return copy
    }
}

package struct WebSocketTransportSnapshot: Equatable, Sendable {
    package var openedAt: ContinuousClock.Instant?
    package var peerCloseCode: Int?
    package var httpStatus: Int?
    package var networkErrorCode: String?

    package init(openedAt: ContinuousClock.Instant? = nil, peerCloseCode: Int? = nil,
                 httpStatus: Int? = nil, networkErrorCode: String? = nil) {
        self.openedAt = openedAt
        self.peerCloseCode = peerCloseCode
        self.httpStatus = httpStatus
        self.networkErrorCode = networkErrorCode
    }
}

// NSObject is not Sendable; delegate callbacks share only this lock-protected state.
package final class WebSocketTaskObserver: NSObject, URLSessionWebSocketDelegate, @unchecked Sendable {
    private struct State {
        var snapshot = WebSocketTransportSnapshot()
        var localCancel = false
    }

    private let state = Locked(State())

    package var snapshot: WebSocketTransportSnapshot { state.withLock { $0.snapshot } }

    package func markLocalCancel() { state.withLock { $0.localCancel = true } }

    package func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask,
                            didOpenWithProtocol protocol: String?) {
        state.withLock { state in
            if !state.localCancel { state.snapshot.openedAt = .now }
        }
    }

    package func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask,
                            didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        state.withLock { state in
            if !state.localCancel { state.snapshot.peerCloseCode = closeCode.rawValue }
        }
    }

    package func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let status = (task.response as? HTTPURLResponse)?.statusCode
        state.withLock { state in
            guard !state.localCancel else { return }
            if let status, status >= 400 { state.snapshot.httpStatus = status }
            if let error {
                state.snapshot.networkErrorCode = classifyNetworkError(error, httpStatus: state.snapshot.httpStatus)
            }
        }
    }
}

public struct ASRResult: Sendable {
    public let transcript: String
    public let segmentCount: Int
    public let reconnectCount: Int
    public let finishLatencyMs: Int

    public let serverConfirmedFinish: Bool
    public let droppedAudioBytes: Int
    public let encounteredTransportError: Bool
    package let diagnostics: ASRDiagnostics

    public init(
        transcript: String, segmentCount: Int, reconnectCount: Int, finishLatencyMs: Int,
        serverConfirmedFinish: Bool = true, droppedAudioBytes: Int = 0, encounteredTransportError: Bool = false
    ) {
        var diagnostics = ASRDiagnostics()
        diagnostics.reconnects = reconnectCount
        diagnostics.receivedFinished = serverConfirmedFinish
        diagnostics.endReason = serverConfirmedFinish ? .confirmed : .transportError
        diagnostics.droppedQueueBytes = droppedAudioBytes
        self.init(transcript: transcript, segmentCount: segmentCount, reconnectCount: reconnectCount,
                  finishLatencyMs: finishLatencyMs, serverConfirmedFinish: serverConfirmedFinish,
                  droppedAudioBytes: droppedAudioBytes, encounteredTransportError: encounteredTransportError,
                  diagnostics: diagnostics)
    }

    package init(
        transcript: String, segmentCount: Int, reconnectCount: Int, finishLatencyMs: Int,
        serverConfirmedFinish: Bool = true, droppedAudioBytes: Int = 0, encounteredTransportError: Bool = false,
        diagnostics: ASRDiagnostics
    ) {
        self.diagnostics = diagnostics
        self.transcript = transcript
        self.segmentCount = segmentCount
        self.reconnectCount = reconnectCount
        self.finishLatencyMs = finishLatencyMs
        self.serverConfirmedFinish = serverConfirmedFinish
        self.droppedAudioBytes = droppedAudioBytes
        self.encounteredTransportError = encounteredTransportError
    }
}

package protocol RealtimeWebSocketTask: AnyObject, Sendable {
    var transportSnapshot: WebSocketTransportSnapshot { get }
    func resume()
    func sendText(_ text: String) async throws
    func sendData(_ data: Data) async throws
    func receiveText() async throws -> String
    func cancel(closeCode: URLSessionWebSocketTask.CloseCode)
}

extension RealtimeWebSocketTask {
    package var transportSnapshot: WebSocketTransportSnapshot { WebSocketTransportSnapshot() }
}
