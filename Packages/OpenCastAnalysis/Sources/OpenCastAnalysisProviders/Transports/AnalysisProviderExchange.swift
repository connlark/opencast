import Foundation
import OpenCastAnalysis
import Synchronization

struct AnalysisProviderInterpretation: Sendable {
    var reply: AnalysisProviderReply
    var finishReason: AnalysisFinishReason?
    var usage: AnalysisBilledUsage?
    var failure: AnalysisProviderErrorClassification?
}

/// Records and logs each send without any body, header or key.
struct AnalysisProviderExchange: Sendable {
    let provider: AnalysisProvider
    let client: any AnalysisHTTPClient
    let pacer: AnalysisKeyPacer?
    let observer: (any AnalysisProviderSendObserver)?
    let logger: RedactingLogger
    let clock: any AnalysisClock
    /// Holds the transport's key: every record passes it before an observer or the logger sees it.
    let verifier: SecretVerifier
    var preDispatch: AnalysisPreDispatchCheck? = nil

    func send(
        _ request: AnalysisProviderRequest,
        http: AnalysisHTTPRequest?,
        interpret: (String) -> AnalysisProviderInterpretation,
        classify: (_ status: Int, _ retryAfter: String?, _ body: String) -> AnalysisProviderErrorClassification
    ) async throws(AnalysisTransportError) -> AnalysisProviderReply {
        // `http` is nil when the payload or model id maps to no request for this provider.
        let refusal = http == nil ? AnalysisProviderErrorClassification(transport: .rejected(status: 0), listener: .requestRejected) : nil
        return try await send(
            request,
            refusal: refusal,
            perform: { (deadline, _) throws(AnalysisHTTPFailure) -> AnalysisHTTPResponse in
                guard !Task.isCancelled, let http else { throw AnalysisHTTPFailure.network }
                return try await client.send(
                    http,
                    timeoutSeconds: deadline - clock.now(),
                    maximumBodyBytes: AnalysisProviderLimits.maxResponseBytes
                )
            },
            interpret: interpret,
            classify: classify
        )
    }

    /// `perform` gets the deadline in clock time; waits it reports to the meter count as paced, not
    /// as exchange time.
    func send(
        _ request: AnalysisProviderRequest,
        refusal: AnalysisProviderErrorClassification?,
        perform: (_ deadline: Double, _ waits: AnalysisSendWaitMeter) async throws(AnalysisHTTPFailure) -> AnalysisHTTPResponse,
        interpret: (String) -> AnalysisProviderInterpretation,
        classify: (_ status: Int, _ retryAfter: String?, _ body: String) -> AnalysisProviderErrorClassification
    ) async throws(AnalysisTransportError) -> AnalysisProviderReply {
        do throws(AnalysisProviderErrorClassification) {
            return try await exchange(
                timeoutSeconds: request.timeoutSeconds,
                refusal: refusal,
                perform: perform,
                interpret: { text in
                    let interpretation = interpret(text)
                    return Interpreted(
                        value: interpretation.reply, finishReason: interpretation.finishReason,
                        usage: interpretation.usage, failure: interpretation.failure
                    )
                },
                classify: classify,
                record: { measures, failure, cancelled in record(request, measures, failure: failure, cancelled: cancelled) }
            )
        } catch {
            throw error.transport
        }
    }

    struct Interpreted<Value> {
        var value: Value
        var finishReason: AnalysisFinishReason?
        var usage: AnalysisBilledUsage?
        var failure: AnalysisProviderErrorClassification?
    }

    /// One send: admission, the pre-dispatch check, the exchange, classification, and exactly one
    /// `record` call whatever the ending.
    func exchange<Value>(
        timeoutSeconds: Double,
        refusal: AnalysisProviderErrorClassification?,
        perform: (_ deadline: Double, _ waits: AnalysisSendWaitMeter) async throws(AnalysisHTTPFailure) -> AnalysisHTTPResponse,
        interpret: (String) -> Interpreted<Value>,
        classify: (_ status: Int, _ retryAfter: String?, _ body: String) -> AnalysisProviderErrorClassification,
        record: (_ measures: Measures, _ failure: AnalysisProviderFailure?, _ cancelled: Bool) -> Void
    ) async throws(AnalysisProviderErrorClassification) -> Value {
        let start = clock.now()
        let deadline = start + AnalysisProviderLimits.waitSeconds(timeoutSeconds)
        var measures = Measures()
        /// A send the run cancelled carries no listener-facing failure: the provider said nothing.
        func finish(_ classification: AnalysisProviderErrorClassification) -> AnalysisProviderErrorClassification {
            measures.freeTier = classification.freeTier
            if Task.isCancelled, measures.status == nil {
                record(measures, nil, true)
            } else {
                record(measures, classification.listener, false)
            }
            return classification
        }
        if let refusal {
            throw finish(refusal)
        }
        if let pacer {
            switch await pacer.admit(deadline: deadline) {
            case .admitted(let waited):
                measures.pacedSeconds = waited
            case .deadlinePassed:
                measures.pacedSeconds = clock.now() - start
                let listener: AnalysisProviderFailure = await pacer.isSerial ? .rateLimited : .timeout
                throw finish(.init(transport: .timeout, listener: listener))
            case .cancelled:
                throw finish(.init(.network))
            }
        }
        // After admission, so what the send waited for cannot outlast it.
        if let preDispatch, let refusal = await preDispatch() {
            await pacer?.release()
            throw finish(refusal)
        }
        let admitted = clock.now()
        let waits = AnalysisSendWaitMeter()
        let response: AnalysisHTTPResponse
        do throws(AnalysisHTTPFailure) {
            guard deadline - admitted > 0 else { throw AnalysisHTTPFailure.timeout }
            response = try await perform(deadline, waits)
        } catch {
            await pacer?.release()
            measures.note(exchangeFrom: admitted, to: clock.now(), waits: waits.seconds)
            throw finish(.init(error))
        }
        measures.note(exchangeFrom: admitted, to: clock.now(), waits: waits.seconds)
        measures.status = response.status
        // The body must be UTF-8 whatever the status.
        guard let text = String(validating: response.body, as: UTF8.self) else {
            await pacer?.release()
            throw finish(.invalidEncoding)
        }
        let classification: AnalysisProviderErrorClassification
        if (200..<300).contains(response.status) {
            let interpretation = interpret(text)
            measures.finishReason = interpretation.finishReason
            measures.usage = interpretation.usage
            guard let failure = interpretation.failure else {
                await pacer?.release()
                record(measures, nil, false)
                return interpretation.value
            }
            classification = failure
        } else {
            classification = classify(response.status, response.retryAfter, text)
        }
        if classification.listener == .rateLimited, case .retryable(_, let retryAfter) = classification.transport {
            // Publish the cooldown before a queued call can take the released slot.
            await pacer?.release(rateLimited: true, retryAfterSeconds: retryAfter)
            logger.log("pacing provider=\(provider.rawValue) serial=true retry_after=\(retryAfter.map(String.init) ?? "none")")
        } else {
            await pacer?.release()
        }
        throw finish(classification)
    }

    struct Measures {
        var status: Int?
        var finishReason: AnalysisFinishReason?
        var usage: AnalysisBilledUsage?
        var freeTier = false
        var pacedSeconds = 0.0
        var exchangeSeconds = 0.0

        mutating func note(exchangeFrom admitted: Double, to end: Double, waits: Double) {
            let waited = min(max(waits, 0), max(end - admitted, 0))
            pacedSeconds += waited
            exchangeSeconds = end - admitted - waited
        }
    }

    private func record(_ request: AnalysisProviderRequest, _ measures: Measures, failure: AnalysisProviderFailure?, cancelled: Bool) {
        let send = AnalysisProviderSendRecord(
            provider: provider,
            modelID: Self.observableModelID(request.model.modelID, verifier: verifier),
            feature: request.feature,
            purpose: request.purpose,
            sendIndex: request.sendIndex,
            status: measures.status,
            finishReason: measures.finishReason,
            failure: failure,
            cancelled: cancelled,
            freeTier: measures.freeTier,
            usage: measures.usage,
            pacedSeconds: measures.pacedSeconds,
            exchangeSeconds: measures.exchangeSeconds
        )
        observer?.record(send)
        logger.log(Self.line(send))
    }

    static func observableModelID(_ modelID: String, verifier: SecretVerifier) -> String {
        let scrubbed = AnalysisProviderSendRecord.scrubbedModelID(modelID)
        return verifier.verifyAppText(scrubbed) == .clean ? scrubbed : AnalysisProviderSendRecord.invalidModelID
    }

    static func line(_ send: AnalysisProviderSendRecord) -> String {
        var parts = [
            "send provider=\(send.provider.rawValue)",
            "model=\(send.modelID)",
            "feature=\(send.feature.rawValue)",
            "purpose=\(purposeName(send.purpose))",
            "send_index=\(send.sendIndex)",
            "status=\(send.status.map(String.init) ?? "none")",
        ]
        if send.cancelled {
            parts.append("outcome=cancelled")
        } else if let failure = send.failure {
            parts.append("outcome=failed class=\(failure.rawValue)")
        } else {
            parts.append("outcome=answered finish=\(send.finishReason?.rawValue ?? "none")")
        }
        if let usage = send.usage {
            parts.append("input=\(usage.input) cached=\(usage.cached) output=\(usage.output) reasoning=\(usage.reasoning)")
        }
        parts.append("paced_ms=\(milliseconds(send.pacedSeconds)) exchange_ms=\(milliseconds(send.exchangeSeconds))")
        return parts.joined(separator: " ")
    }

    static func purposeName(_ purpose: AnalysisProviderRequest.Purpose) -> String {
        switch purpose {
        case .adWindow(let index): "ad_window_\(index)"
        case .adRepair(let index): "ad_repair_\(index)"
        case .chapters(let attempt): "chapters_attempt_\(attempt)"
        }
    }

    static func milliseconds(_ seconds: Double) -> Int {
        seconds.isFinite ? Int((max(seconds, 0) * 1000).rounded()) : 0
    }
}

final class AnalysisSendWaitMeter: Sendable {
    private let total = Mutex(0.0)

    func add(_ seconds: Double) {
        guard seconds.isFinite, seconds > 0 else { return }
        total.withLock { $0 += seconds }
    }

    var seconds: Double { total.withLock { $0 } }
}

extension AnalysisProviderExchange {
    /// Unpaced: count and key-test calls run outside any analysis run.
    func auxiliary(_ http: AnalysisHTTPRequest) async -> Result<(status: Int, retryAfter: String?, text: String), AnalysisProviderErrorClassification> {
        do throws(AnalysisHTTPFailure) {
            let response = try await client.send(
                http,
                timeoutSeconds: AnalysisProviderLimits.auxiliaryCallTimeoutSeconds,
                maximumBodyBytes: AnalysisProviderLimits.maxResponseBytes
            )
            guard let text = String(validating: response.body, as: UTF8.self) else { return .failure(.invalidEncoding) }
            return .success((response.status, response.retryAfter, text))
        } catch {
            return .failure(.init(error))
        }
    }
}
