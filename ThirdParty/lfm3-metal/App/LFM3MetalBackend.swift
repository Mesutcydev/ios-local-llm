// Connects Liquid AI's lfm3-metal engine (../Engine) to OnDevice LLM's Metal 4 LFM3 layer.
// Part of ThirdParty/lfm3-metal: LFM Open License v1.0, see ../LICENSE. Not covered by the project's MIT license.

import Foundation

struct LFM3MetalError: LocalizedError {
    let errorDescription: String?

    init(_ message: String) { errorDescription = message }

    /// Runs an engine call that returns nonzero and writes its reason on failure.
    static func check(_ call: (UnsafeMutablePointer<CChar>, Int) -> Int32) throws {
        var reason = [CChar](repeating: 0, count: 512)
        let status = reason.withUnsafeMutableBufferPointer { call($0.baseAddress!, $0.count) }
        guard status == 0 else { throw LFM3MetalError(String(cString: reason)) }
    }
}

struct LFM3MetalBackend: Metal4LFM3BackendProvider {
    static let engineID = "lfm3-metal"

    let identifier = Self.engineID
    let supportedArchitectures: Set<String> = ["lfm3"]
    let supportedQuantizations: Set<String> = ["q4_0"]
    let packingLayout: Metal4WeightPackingLayout = LFM3MetalPackingLayout()

    /// The build compiles the kernels for iOS 27 devices only, so the Simulator and Mac builds have none.
    func isMetal4LibraryAvailable() -> Bool {
        Bundle.main.url(forResource: "lfm3", withExtension: "metallib") != nil
    }

    func openSession(
        artifacts: Metal4PackedArtifacts,
        request: Metal4SessionOpenRequest,
        cancellation: Metal4CancellationToken,
        onProgress: @Sendable (Double) -> Void
    ) throws -> Metal4LFM3EngineSession {
        guard let draft = artifacts.draftBinaryURL else { throw LFM3MetalError("The DFlash2 drafter is missing.") }
        let session = try LFM3MetalSession(
            target: artifacts.targetBinaryURL,
            draft: draft,
            packedBytes: artifacts.manifest.totalPackedBytes,
            vocabulary: request.targetGGUF,
            contextSize: request.contextSize
        )
        do {
            onProgress(0.8)
            try session.selfCheck(cancellation: cancellation)
        } catch {
            session.close()
            throw error
        }
        return session
    }
}

// MARK: - Weights

/// Writes the published GGUFs in the engine's own layout, once per download.
struct LFM3MetalPackingLayout: Metal4WeightPackingLayout {
    let layoutIdentifier = LFM3MetalBackend.engineID
    let layoutVersion = 1
    var draftVocabulary = Bundle.main.url(forResource: "lfm3-draft-vocab", withExtension: "i32")

    /// The real files come to 1.43x (model) and 1.33x (drafter) of their GGUFs.
    func estimatedPackedBytes(target: GGUFModelSummary, draft: GGUFModelSummary?, vision: GGUFModelSummary?) -> UInt64 {
        (target.fileSizeBytes + (draft?.fileSizeBytes ?? 0)) / 2 * 3
    }

    func packTarget(
        summary: GGUFModelSummary,
        destinationURL: URL,
        cancellation: Metal4CancellationToken,
        onProgress: @Sendable (Double) -> Void
    ) throws {
        FileManager.excludeFromBackup(destinationURL.deletingLastPathComponent())
        try convert(cancellation, onProgress) { step, user, reason, size in
            lfm_convert_target(summary.url.path, destinationURL.path, step, user, reason, size)
        }
    }

    func packDraft(
        summary: GGUFModelSummary,
        targetSummary: GGUFModelSummary,
        destinationURL: URL,
        cancellation: Metal4CancellationToken,
        onProgress: @Sendable (Double) -> Void
    ) throws {
        guard let draftVocabulary else { throw LFM3MetalError("The drafter's vocabulary is missing.") }
        try convert(cancellation, onProgress) { step, user, reason, size in
            lfm_convert_draft(
                summary.url.path, targetSummary.url.path, draftVocabulary.path, destinationURL.path,
                step, user, reason, size
            )
        }
    }

    func packVision(
        summary: GGUFModelSummary,
        destinationURL: URL,
        cancellation: Metal4CancellationToken,
        onProgress: @Sendable (Double) -> Void
    ) throws {
        throw LFM3MetalError("Vision models are not supported.")
    }

    private typealias Step = @convention(c) (UnsafeMutableRawPointer?, Double) -> Int32

    private final class Progress {
        let cancellation: Metal4CancellationToken
        let report: @Sendable (Double) -> Void

        init(_ cancellation: Metal4CancellationToken, _ report: @escaping @Sendable (Double) -> Void) {
            self.cancellation = cancellation
            self.report = report
        }
    }

    private func convert(
        _ cancellation: Metal4CancellationToken,
        _ onProgress: @Sendable (Double) -> Void,
        _ call: (Step, UnsafeMutableRawPointer, UnsafeMutablePointer<CChar>, Int) -> Int32
    ) throws {
        try withoutActuallyEscaping(onProgress) { onProgress in
            let progress = Progress(cancellation, onProgress)
            let step: Step = { user, done in
                let progress = Unmanaged<Progress>.fromOpaque(user!).takeUnretainedValue()
                progress.report(done)
                return progress.cancellation.isCancelled ? 1 : 0
            }
            try withExtendedLifetime(progress) {
                do {
                    try LFM3MetalError.check { call(step, Unmanaged.passUnretained(progress).toOpaque(), $0, $1) }
                } catch {
                    try cancellation.throwIfCancelled()
                    throw error
                }
            }
        }
    }
}

// MARK: - Session

/// One loaded engine. The coordinator makes one call at a time and closes it only when none is running.
final class LFM3MetalSession: Metal4LFM3EngineSession, @unchecked Sendable {
    let backendIdentifier = LFM3MetalBackend.engineID
    let contextSize: Int
    let usesSpeculativeDrafter = true
    let supportsVision = false
    /// The engine finds the reusable part of a prompt itself, so it is always handed the whole prompt.
    let supportsPartialStateRollback = false
    let estimatedResidentBytes: UInt64
    let eosTokenIDs: Set<Int32>

    /// `<|im_end|>`, which the engine stops at on the GPU. Any other end token stops the run from the CPU.
    private static let endOfTurn: Int32 = 124_900
    /// The engine keeps this many positions free for drafts that run past the last token.
    private static let draftMargin = 64
    private static let draftNodes: Int32 = 15

    private var engine: OpaquePointer?
    /// llama.cpp's tokenizer without the weights: both runtimes then see the same tokens.
    private var tokenizer: OpaquePointer?
    private let vocab: OpaquePointer
    /// The last completed turn's prompt and reply, which a plan refers to by length.
    private var history: [Int32] = []

    init(target: URL, draft: URL, packedBytes: UInt64, vocabulary: URL, contextSize: Int) throws {
        LlamaCppVLM.warmUpBackend()
        var parameters = llama_model_default_params()
        parameters.vocab_only = true
        guard let tokenizer = llama_model_load_from_file(vocabulary.path, parameters),
              let vocab = llama_model_get_vocab(tokenizer) else {
            throw LFM3MetalError("The tokenizer could not be read.")
        }
        var engine: OpaquePointer?
        do {
            try LFM3MetalError.check { reason, size in
                engine = lfm_open(
                    target.path, draft.path, Int32(contextSize + Self.draftMargin), Int32(contextSize),
                    Self.draftNodes, reason, size
                )
                return engine == nil ? -1 : 0
            }
        } catch {
            llama_model_free(tokenizer)
            throw error
        }
        self.engine = engine
        self.tokenizer = tokenizer
        self.vocab = vocab
        self.contextSize = contextSize
        estimatedResidentBytes = packedBytes
        eosTokenIDs = Set((0..<llama_vocab_n_tokens(vocab)).filter { llama_vocab_is_eog(vocab, $0) })
    }

    deinit { close() }

    /// Runs one known prompt through prefill, drafting and verification. A GPU or iOS version that miscomputes any of
    /// them fails here, and the model then loads on llama.cpp instead. It also compiles the pipelines.
    func selfCheck(cancellation: Metal4CancellationToken) throws {
        let prompt = """
            <|startoftext|><|im_start|>user
            Count from 1 to 10. Reply with only the numbers, separated by commas.<|im_end|>
            <|im_start|>assistant
            <think></think>
            """
        let output = try run(
            prompt: tokenize(prompt, addSpecial: false),
            sampler: Metal4SamplingConfig(temperature: 0, topK: 1, repetitionPenalty: 1, seed: 0, maxTokens: 40),
            warmUp: true,
            cancellation: cancellation,
            onToken: { _, _ in }
        )
        let reply = detokenize(output.generatedTokens)
        guard reply.trimmingCharacters(in: .whitespacesAndNewlines) == "1, 2, 3, 4, 5, 6, 7, 8, 9, 10" else {
            throw LFM3MetalError("The engine failed its self-check on this device.")
        }
    }

    func tokenize(_ text: String, addSpecial: Bool) throws -> [Int32] {
        let bytes = text.utf8CString
        let count = Int32(bytes.count - 1)
        return try bytes.withUnsafeBufferPointer { bytes in
            let needed = -llama_tokenize(vocab, bytes.baseAddress, count, nil, 0, addSpecial, true)
            guard needed > 0 else { throw LFM3MetalError("The prompt could not be tokenized.") }
            var tokens = [Int32](repeating: 0, count: Int(needed))
            let written = llama_tokenize(vocab, bytes.baseAddress, count, &tokens, needed, addSpecial, true)
            guard written > 0 else { throw LFM3MetalError("The prompt could not be tokenized.") }
            return Array(tokens.prefix(Int(written)))
        }
    }

    func detokenize(_ tokens: [Int32]) -> String {
        String(decoding: tokens.flatMap { LlamaCppVLM.tokenPieceBytes(vocab: vocab, token: $0) }, as: UTF8.self)
    }

    func runGeneration(
        plan: Metal4PrefillPlan,
        checkpoints: [Metal4PrefixCheckpoint],
        sampler: Metal4SamplingConfig,
        cancellation: Metal4CancellationToken,
        onToken: @Sendable (Int32, String) -> Void
    ) throws -> Metal4RunOutput {
        guard plan.reusedPrefixCount <= history.count else { throw LFM3MetalError("The cached conversation is gone.") }
        let prompt = history.prefix(plan.reusedPrefixCount) + plan.deltaTokens
        history = []
        let output = try run(
            prompt: Array(prompt), sampler: sampler, warmUp: false, cancellation: cancellation, onToken: onToken
        )
        history = prompt + output.generatedTokens
        return output
    }

    /// The engine reads the state just before the prompt's end back by itself.
    func captureRecurrentCheckpoint(for tokens: [Int32]) -> Data? { nil }

    func clearPrefixCache() { history = [] }

    func close() {
        lfm_close(engine)
        engine = nil
        if let tokenizer { llama_model_free(tokenizer) }
        tokenizer = nil
    }

    /// What the engine's callbacks work on. They run on the thread that called `lfm_generate`.
    private final class Run {
        let vocab: OpaquePointer
        let endTokens: Set<Int32>
        let cancellation: Metal4CancellationToken
        let onToken: @Sendable (Int32, String) -> Void
        var tokens: [Int32] = []
        var ended = false
        private var pending: [UInt8] = []

        init(
            vocab: OpaquePointer, endTokens: Set<Int32>, cancellation: Metal4CancellationToken,
            onToken: @escaping @Sendable (Int32, String) -> Void
        ) {
            self.vocab = vocab
            self.endTokens = endTokens
            self.cancellation = cancellation
            self.onToken = onToken
        }

        /// One verify can deliver several tokens at once, also after the one that ends the reply.
        func receive(_ token: Int32) {
            guard !ended, !cancellation.isCancelled else { return }
            if endTokens.contains(token) {
                ended = true
                return
            }
            tokens.append(token)
            pending += LlamaCppVLM.tokenPieceBytes(vocab: vocab, token: token)
            let (text, rest) = LlamaCppVLM.splitCompleteUTF8Prefix(pending)
            pending = rest
            if !text.isEmpty { onToken(token, text) }
        }

        func flush() {
            guard !pending.isEmpty, let last = tokens.last else { return }
            onToken(last, String(decoding: pending, as: UTF8.self))
        }
    }

    private func run(
        prompt: [Int32],
        sampler: Metal4SamplingConfig,
        warmUp: Bool,
        cancellation: Metal4CancellationToken,
        onToken: @Sendable (Int32, String) -> Void
    ) throws -> Metal4RunOutput {
        try cancellation.throwIfCancelled()
        return try withoutActuallyEscaping(onToken) { onToken in
            let run = Run(vocab: vocab, endTokens: eosTokenIDs, cancellation: cancellation, onToken: onToken)
            let limit = min(sampler.maxTokens, contextSize - prompt.count)
            var stats = lfm_stats()
            try withExtendedLifetime(run) {
                try LFM3MetalError.check { reason, size in
                    lfm_generate(
                        engine, prompt, Int32(prompt.count), nil, 0, Int32(clamping: limit),
                        Self.endOfTurn, Self.draftNodes,
                        max(0, sampler.temperature),
                        // The engine ranks at most 64 candidates. 0 means "no limit" in the app's settings.
                        // ponytail: no top-p in the engine; add it to lfm.metal's sampler if replies need it.
                        sampler.topK > 0 ? Int32(min(sampler.topK, 64)) : 64,
                        sampler.seed ?? .random(in: 0 ... .max),
                        sampler.repetitionPenalty > 0 ? sampler.repetitionPenalty : 1,
                        warmUp ? 1 : 0,
                        { token, user in Unmanaged<Run>.fromOpaque(user!).takeUnretainedValue().receive(token) },
                        { user in
                            let run = Unmanaged<Run>.fromOpaque(user!).takeUnretainedValue()
                            return run.ended || run.cancellation.isCancelled ? 1 : 0
                        },
                        Unmanaged.passUnretained(run).toOpaque(), &stats, reason, size
                    )
                }
            }
            try cancellation.throwIfCancelled()
            run.flush()
            return Metal4RunOutput(
                generatedTokens: run.tokens,
                stats: Metal4GenerationStats(
                    backendID: backendIdentifier,
                    promptTokens: prompt.count,
                    reusedPrefixTokens: Int(stats.reused),
                    outputTokens: run.tokens.count,
                    prefillMilliseconds: stats.prefill_ms,
                    decodeMilliseconds: stats.decode_ms,
                    speculativeCycles: Int(stats.cycles),
                    speculativeAccepted: Int(stats.accepted),
                    hitTokenLimit: !run.ended && run.tokens.count >= limit,
                    gpuMilliseconds: stats.gpu_ms
                )
            )
        }
    }
}
