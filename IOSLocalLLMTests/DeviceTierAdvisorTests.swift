import XCTest
@testable import IOSLocalLLM

// MARK: - DeviceTierAdvisorTests
//
// Pins the device-tier classification logic. Since `DeviceTierAdvisor.current`
// reads `ProcessInfo.processInfo.physicalMemory` at runtime, we test the tier
// boundaries and the derived recommendations independently by validating the
// tier-specific outputs for each known tier.

final class DeviceTierAdvisorTests: XCTestCase {
    func testSyntheticMemoryCeilingRequiresEntitlementAndNormalPowerMode() {
        for entitled in [false, true] {
            for lowPower in [false, true] {
                let ceiling = MemoryAdvisor.resolvedProcessCeilingCandidate(
                    kernelCeiling: 4_000_000_000, entitlementCeiling: 8_000_000_000,
                    hasIncreasedMemoryEntitlement: entitled, lowPowerMode: lowPower
                )
                XCTAssertEqual(ceiling, 4_000_000_000, "a reported kernel limit always wins")
                let unreported = MemoryAdvisor.resolvedProcessCeilingCandidate(
                    kernelCeiling: 0, entitlementCeiling: 8_000_000_000,
                    hasIncreasedMemoryEntitlement: entitled, lowPowerMode: lowPower
                )
                XCTAssertEqual(unreported, entitled && !lowPower ? 8_000_000_000 : 0)
            }
        }
        XCTAssertEqual(MemoryAdvisor.resolvedProcessCeilingCandidate(
            kernelCeiling: 0, entitlementCeiling: 8_000_000_000,
            hasIncreasedMemoryEntitlement: false, lowPowerMode: false), 0)
    }


    // MARK: - Tier labels

    func test_tierLabels_areDistinct() {
        let labels = Set(DeviceTier.allCases.map(\.label))
        XCTAssertEqual(labels.count, DeviceTier.allCases.count,
                       "Every tier should have a unique label")
    }

    // MARK: - Model recommendations are non-empty

    func test_recommendedModelID_isNonEmptyForAllTiers() {
        // We can't inject physical RAM in tests, but we can validate that
        // every tier's recommendation is a non-empty, sensible string.
        // The runtime tier is whatever this device is — the recommendation
        // is always a known preset ID.
        let id = DeviceTierAdvisor.recommendedModelID
        XCTAssertFalse(id.isEmpty, "recommendedModelID must not be empty")
        // It must be one of the actual catalog presets. Validate against the
        // live catalog rather than a frozen list so this test doesn't drift
        // when the recommended flagship is refreshed (e.g. qwen3-4b → 2507).
        let known = Set(AssistantModelCatalog.presets.map(\.id))
        XCTAssertTrue(known.contains(id),
                      "\(id) is not a known preset model ID")
    }

    // MARK: - Rationale is non-empty

    func test_rationale_isNonEmpty() {
        let r = DeviceTierAdvisor.rationale
        XCTAssertFalse(r.isEmpty)
        XCTAssertTrue(r.count > 10, "Rationale should be a meaningful sentence")
    }

    // MARK: - Max tokens are in sensible range

    func test_recommendedMaxTokens_isInSensibleRange() {
        let tokens = DeviceTierAdvisor.recommendedMaxTokens
        XCTAssertGreaterThanOrEqual(tokens, 256, "Min tokens too low")
        XCTAssertLessThanOrEqual(tokens, 4096, "Max tokens too high")
    }

    // MARK: - RAM budget is positive

    func test_singleModelRAMBudget_isPositive() {
        let budget = DeviceTierAdvisor.singleModelRAMBudget
        XCTAssertGreaterThan(budget, 0)
    }

    // MARK: - Heavy features gating is consistent

    func test_shouldHideHeavyFeatures_isConsistentWithTier() {
        // On any real device the tier is .pro or .max. The flag must be
        // consistent: only .max keeps heavy features visible.
        let hide = DeviceTierAdvisor.shouldHideHeavyFeatures
        let tier = DeviceTierAdvisor.current
        if tier == .max {
            XCTAssertFalse(hide, ".max tier should NOT hide heavy features")
        } else {
            XCTAssertTrue(hide, "Non-.max tier SHOULD hide heavy features")
        }
    }

    // MARK: - Visual model recommendation

    func test_recommendedVisualModelRepoID_isNonEmpty() {
        let repo = DeviceTierAdvisor.recommendedVisualModelRepoID
        XCTAssertFalse(repo.isEmpty)
    }

    func test_visualModelFallbacks_isNonEmptyForCurrentTier() {
        let fallbacks = DeviceTierAdvisor.visualModelFallbackRepoIDs
        XCTAssertFalse(fallbacks.isEmpty)
        // All fallback IDs should be non-empty strings.
        for fb in fallbacks {
            XCTAssertFalse(fb.isEmpty)
        }
    }

    // MARK: - MemoryAdvisor load-spike headroom (high-RAM crash fix)

    func test_loadSpikeMultiplier_isAtLeastValidatedValue() {
        // loadSpikeMultiplier is the single weights->peak factor used by
        // callers that start from RAW weight bytes (e.g. LensInferenceLoop's
        // VLM sizing). 1.4x previously produced EXC_RESOURCE on load, so it
        // must stay >= 1.6x. NOTE: it is applied exactly ONCE on that path and
        // is NOT used by safetyBlocker — estimatedFootprint already returns a
        // peak, and the gate adds a fixed reserve instead of multiplying again.
        XCTAssertGreaterThanOrEqual(MemoryAdvisor.loadSpikeMultiplier, 1.6,
            "Weights->peak factor must stay >= 1.6x or high-RAM models OOM on load")
    }

    func test_footprintFactors_doNotCompoundToDoubleCount() {
        // Regression guard for the "everything reports ~2.5x the RAM it needs"
        // bug: a downloaded model was sized at on-disk x workingSetOverhead in
        // estimatedFootprint and then multiplied AGAIN by the spike factor in
        // the gate. The gate now adds loadHeadroomReserve (a fixed byte amount,
        // not a multiplier), and the on-disk factor stays a single modest value.
        XCTAssertLessThanOrEqual(MemoryAdvisor.workingSetOverhead, 1.4,
            "On-disk->peak factor must stay modest; it is the ONLY multiplier on the downloaded path")
        XCTAssertGreaterThanOrEqual(MemoryAdvisor.workingSetOverhead, 1.0)
        // A fixed reserve, not a fraction of model size — keep it bounded so it
        // neither over-blocks small models nor vanishes for large ones.
        XCTAssertGreaterThan(MemoryAdvisor.loadHeadroomReserve, 0)
        XCTAssertLessThanOrEqual(MemoryAdvisor.loadHeadroomReserve, 1_500_000_000)
    }

    func test_highMemoryIPhoneProcessCeiling_keepsReserved12GBBudget() {
        let totalRAM: Int64 = 12_260_000_000
        let optimisticEntitledEstimate: Int64 = 9_230_000_000

        XCTAssertEqual(
            MemoryAdvisor.clampedProcessCeiling(
                candidate: optimisticEntitledEstimate,
                totalRAM: totalRAM,
                isPhone: true
            ),
            MemoryAdvisor.maximumHighMemoryIPhoneProcessCeiling,
            "A 12 GB iPhone should admit larger models while retaining several GB for iOS"
        )
    }

    func test_standardIPhoneProcessCeiling_staysConservative() {
        XCTAssertEqual(
            MemoryAdvisor.clampedProcessCeiling(
                candidate: 7_000_000_000,
                totalRAM: 8_000_000_000,
                isPhone: true
            ),
            MemoryAdvisor.maximumIPhoneProcessCeiling
        )
    }

    func test_ornithEnvelopeFitsOnlyHighMemoryIPhoneTier() {
        let ornithRequired: Int64 = 7_800_000_000
        let highMemoryCeiling = MemoryAdvisor.clampedProcessCeiling(
            candidate: 9_230_000_000,
            totalRAM: 12_260_000_000,
            isPhone: true
        )
        let standardCeiling = MemoryAdvisor.clampedProcessCeiling(
            candidate: 7_000_000_000,
            totalRAM: 8_000_000_000,
            isPhone: true
        )

        XCTAssertGreaterThan(highMemoryCeiling, ornithRequired)
        XCTAssertLessThan(standardCeiling, ornithRequired)
    }

    func test_nonPhoneProcessCeiling_keepsScalableEstimate() {
        let totalRAM: Int64 = 12_260_000_000
        let candidate: Int64 = 9_230_000_000

        XCTAssertEqual(
            MemoryAdvisor.clampedProcessCeiling(
                candidate: candidate,
                totalRAM: totalRAM,
                isPhone: false
            ),
            candidate,
            "High-memory iPad and Mac targets should retain their scalable ceiling"
        )
    }

    func test_gemmaPhasePeakDoesNotAddNonOverlappingLoadAndInference() {
        let weights: UInt64 = 3_200_000_000
        let activations: UInt64 = 1_200_000_000
        // Load peak: 3.2 GB × 1.6 = 5.12 GB.
        // Inference peak: 3.2 GB + 1.2 GB = 4.4 GB.
        // They do not coexist, so the envelope is 5.12 GB, not 6.32 GB.
        let gemmaPeak = LensInferenceLoop.phaseAwarePeakBytes(
            weightBytes: weights,
            activationReserveBytes: activations
        )
        XCTAssertEqual(gemmaPeak, 5_120_000_000)
        XCTAssertEqual(
            LensInferenceLoop.requiredLoadBytes(peakBytes: gemmaPeak),
            5_620_000_000
        )
    }

    func test_gemmaMLXProfileBoundsCacheAndGeneration() {
        let profile = MLXVLMExecutionProfile.resolve(
            repoID: "local/imported-model",
            architecture: "gemma3"
        )
        XCTAssertEqual(profile.cacheLimitBytes, 0)
        XCTAssertNil(
            profile.maxOutputTokens,
            "The rotating 512-token KV cache bounds memory; answer length follows the caller and thermal advisor"
        )
        XCTAssertEqual(profile.maxKVSize, 512)
        XCTAssertEqual(profile.kvBits, 4)
        XCTAssertTrue(profile.requiresSingleResidency)
    }

    func test_bonsai27AssistantProfileBoundsTextWithoutDisablingChat() throws {
        let model = try XCTUnwrap(
            AssistantModelCatalog.model(forID: "bonsai-27b-1bit")
        )
        let profile = MLXAssistantExecutionProfile.resolve(repoID: model.repoID)

        XCTAssertEqual(profile.maxContextTokens, 2_048)
        XCTAssertNil(
            profile.maxOutputTokens,
            "The rotating 2K KV cache bounds memory on its own; a fixed output cap truncated every Bonsai 27B reply mid-sentence"
        )
        XCTAssertEqual(profile.maxKVSize, 2_048)
        XCTAssertEqual(profile.kvBits, 4)
        XCTAssertEqual(profile.prefillStepSize, 128)
        XCTAssertEqual(profile.cacheLimitBytes, 0)
        XCTAssertEqual(
            profile.inputBudget(
                modelContextWindowTokens: 32_768,
                deviceContextCap: 8_192,
                requestedOutputTokens: 2_048
            ),
            1_536,
            "Uncapped output must not shrink the prompt budget below the rotating-cache reserve"
        )
        XCTAssertLessThanOrEqual(
            model.approxRAMBytes + MemoryAdvisor.loadHeadroomReserve,
            MemoryAdvisor.maximumIPhoneProcessCeiling,
            "The bounded text role should remain admissible on a high-memory iPhone"
        )
    }

    func test_ornithAssistantProfileBoundsKVForHighMemoryIPhone() {
        let profile = MLXAssistantExecutionProfile.resolve(
            repoID: "mlx-community/Ornith-1.0-9B-4bit"
        )

        XCTAssertEqual(profile.maxContextTokens, 4_096)
        XCTAssertNil(
            profile.maxOutputTokens,
            "The rotating 4K KV cache bounds memory; answer length follows the user's response-length setting"
        )
        XCTAssertEqual(profile.maxKVSize, 4_096)
        XCTAssertEqual(profile.kvBits, 4)
        XCTAssertEqual(profile.prefillStepSize, 128)
        XCTAssertEqual(profile.cacheLimitBytes, 0)
    }

    func test_dottedQwen35AssistantProfileBoundsMemoryWithoutTruncatingReplies() {
        let profile = MLXAssistantExecutionProfile.resolve(
            repoID: "local/MLX-Qwen3.5-9B-Claude-Reasoning-Distilled-v2-4bit"
        )

        XCTAssertEqual(profile.maxContextTokens, 2_048)
        XCTAssertNil(
            profile.maxOutputTokens,
            "Reasoning and visible answer tokens must follow the user's response-length setting"
        )
        XCTAssertEqual(profile.maxKVSize, 2_048)
        XCTAssertEqual(profile.kvBits, 4)
        XCTAssertEqual(profile.prefillStepSize, 128)
        XCTAssertEqual(profile.cacheLimitBytes, 0)
        XCTAssertEqual(
            profile.inputBudget(
                modelContextWindowTokens: 32_768,
                deviceContextCap: 8_192,
                requestedOutputTokens: 2_048
            ),
            1_536,
            "A rotating cache must retain meaningful prompt history even when the response allowance is 2K"
        )
    }

    func test_qwen35InputBudget_keepsImmediateFollowUpContext() {
        let profile = MLXAssistantExecutionProfile.resolve(
            repoID: "local/MLX-Qwen3.5-4B-Claude-Reasoning-Distilled-6bit"
        )
        let messages = [
            ChatMessage(role: .system, content: String(repeating: "instruction ", count: 80)),
            ChatMessage(role: .user, content: "Can you apply the attached protocol?"),
            ChatMessage(
                role: .assistant,
                content: String(repeating: "analysis ", count: 250)
                    + "\nWould you like me to apply the first step?"
            ),
            ChatMessage(role: .user, content: "Yes"),
        ]
        let budget = profile.inputBudget(
            modelContextWindowTokens: 32_768,
            deviceContextCap: 8_192,
            requestedOutputTokens: 2_048
        )
        let trimmed = CodingAssistantService.trimToInputBudget(
            messages,
            maxTokens: budget
        )

        XCTAssertEqual(trimmed.last?.content, "Yes")
        XCTAssertTrue(trimmed.contains {
            $0.role == .user
                && $0.content == "Can you apply the attached protocol?"
        })
        XCTAssertTrue(trimmed.contains {
            $0.role == .assistant
                && $0.content.contains("Would you like me to apply the first step?")
        })
    }

    func test_inputTrimming_keepsPriorVisibleRequestWhenGroundingIsTooLarge() {
        let priorRequest = "Need important parts summarized as a short list."
        let messages = [
            ChatMessage(
                role: .system,
                content: String(repeating: "instruction ", count: 240)
            ),
            ChatMessage(
                role: .user,
                content: priorRequest,
                modelContent: "[ATTACHED APPLE STYLE GUIDE]\n"
                    + String(repeating: "source material ", count: 2_000)
                    + "\n\(priorRequest)"
            ),
            ChatMessage(
                role: .assistant,
                content: String(repeating: "summary detail ", count: 800)
                    + "\nWould you like examples for particular rules?"
            ),
            ChatMessage(role: .user, content: "Have you summarized all?"),
        ]

        let trimmed = CodingAssistantService.trimToInputBudget(
            messages,
            maxTokens: 1_536
        )

        let retainedPriorRequest = trimmed.first {
            $0.role == .user && $0.content == priorRequest
        }
        XCTAssertNotNil(retainedPriorRequest)
        XCTAssertNil(
            retainedPriorRequest?.modelContent,
            "When the attachment no longer fits, retain its visible request as the follow-up antecedent"
        )
        XCTAssertTrue(trimmed.contains {
            $0.role == .assistant
                && $0.content.hasSuffix("Would you like examples for particular rules?")
        })
        XCTAssertEqual(trimmed.last?.content, "Have you summarized all?")
    }

    func test_inputTrimming_preservesTailOfLongPriorAssistantReply() {
        let messages = [
            ChatMessage(role: .system, content: String(repeating: "instruction ", count: 80)),
            ChatMessage(role: .user, content: "Can you apply the attached protocol?"),
            ChatMessage(
                role: .assistant,
                content: String(repeating: "analysis ", count: 500)
                    + "\nWould you like me to apply the first step?"
            ),
            ChatMessage(role: .user, content: "Yes"),
        ]

        let trimmed = CodingAssistantService.trimToInputBudget(
            messages,
            maxTokens: 512
        )

        XCTAssertEqual(trimmed.last?.content, "Yes")
        XCTAssertTrue(trimmed.contains {
            $0.role == .assistant
                && $0.content.hasPrefix("…\n")
                && $0.content.hasSuffix("Would you like me to apply the first step?")
        })
    }

    @MainActor
    func test_perModelSettings_persistByCanonicalRepositoryAndResetToDefaults() throws {
        let suiteName = "AssistantModelSettingsStoreTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let storageKey = "profiles"
        let profile = AssistantModelGenerationSettings(
            maxTokens: 1_024,
            temperature: 0.25,
            topP: 0.9,
            topK: 40,
            minP: 0.05,
            repetitionPenalty: 1.1,
            thinkingEnabled: true
        )

        let store = AssistantModelSettingsStore(
            defaults: defaults,
            storageKey: storageKey
        )
        XCTAssertNil(store.settings(for: "mlx-community/Qwen3-4B-4bit"))

        store.save(
            profile,
            for: " MLX-COMMUNITY/Qwen3-4B-4bit ",
            supportsThinking: true
        )

        let reloaded = AssistantModelSettingsStore(
            defaults: defaults,
            storageKey: storageKey
        )
        XCTAssertEqual(
            reloaded.settings(for: "mlx-community/qwen3-4b-4bit"),
            profile
        )

        reloaded.reset(repositoryID: "MLX-COMMUNITY/QWEN3-4B-4BIT")
        XCTAssertNil(
            AssistantModelSettingsStore(
                defaults: defaults,
                storageKey: storageKey
            ).settings(for: "mlx-community/qwen3-4b-4bit")
        )
    }

    @MainActor
    func test_perModelSettings_clampUnsupportedThinkingAndUnsafeValues() throws {
        let suiteName = "AssistantModelSettingsClampTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = AssistantModelSettingsStore(
            defaults: defaults,
            storageKey: "profiles"
        )

        store.save(
            AssistantModelGenerationSettings(
                maxTokens: 99_999,
                temperature: 4,
                topP: -1,
                topK: 500,
                minP: 2,
                repetitionPenalty: 4,
                thinkingEnabled: true
            ),
            for: "local/plain-model",
            supportsThinking: false
        )

        let saved = try XCTUnwrap(store.settings(for: "local/plain-model"))
        XCTAssertEqual(saved.maxTokens, 4_096)
        XCTAssertEqual(saved.temperature, 1.5)
        XCTAssertEqual(saved.topP, 0.05)
        XCTAssertEqual(saved.topK, 100)
        XCTAssertEqual(saved.minP, 0.5)
        XCTAssertEqual(saved.repetitionPenalty, 1.3)
        XCTAssertFalse(saved.thinkingEnabled)
    }

    func test_enabledMLXLowMemoryPolicyUsesTokenAILimitAndNoCache() {
        let policy = MLXLowMemoryPolicy.resolve(
            enabled: true,
            physicalMemoryBytes: 8_000_000_000,
            processCeilingBytes: 6_200_000_000
        )

        XCTAssertEqual(policy.memoryLimitBytes, 5_920_000_000)
        XCTAssertEqual(policy.cacheLimitBytes, 0)
    }

    func test_MLXLowMemoryPolicyNeverExceedsProcessCeiling() {
        let policy = MLXLowMemoryPolicy.resolve(
            enabled: true,
            physicalMemoryBytes: 12_000_000_000,
            processCeilingBytes: 8_500_000_000
        )

        XCTAssertEqual(policy.memoryLimitBytes, 8_500_000_000)
        XCTAssertEqual(policy.cacheLimitBytes, 0)
    }

    func test_disabledMLXLowMemoryPolicyLeavesAllocatorUntouched() {
        let policy = MLXLowMemoryPolicy.resolve(
            enabled: false,
            physicalMemoryBytes: 8_000_000_000,
            processCeilingBytes: 6_200_000_000
        )

        XCTAssertNil(policy.memoryLimitBytes)
        XCTAssertNil(policy.cacheLimitBytes)
    }

    func test_MLXHardCeilingMessageExplainsGGUFOnlyPaging() {
        let message = MemoryAdvisor.hardCeilingMessage(
            neededBytes: 6_600_000_000,
            ceilingBytes: 6_200_000_000,
            runtime: .mlx,
            lowMemoryEnabled: true
        )

        XCTAssertTrue(message.contains("needs ~6.6 GB"))
        XCTAssertTrue(message.contains("cannot page MLX weights"))
        XCTAssertTrue(message.contains("GGUF quantization"))
        XCTAssertTrue(MemoryAdvisor.isHardCapacityFailure(message))
    }

    func test_normalHardCeilingMessageDoesNotClaimPagingIsEnabled() {
        let message = MemoryAdvisor.hardCeilingMessage(
            neededBytes: 6_600_000_000,
            ceilingBytes: 6_200_000_000,
            runtime: .mlx,
            lowMemoryEnabled: false
        )

        XCTAssertTrue(message.contains("too large for this device"))
        XCTAssertFalse(message.contains("storage-backed paging"))
        XCTAssertTrue(MemoryAdvisor.isHardCapacityFailure(message))
    }

    func test_transientLoadFailureRemainsRetryable() {
        XCTAssertFalse(
            MemoryAdvisor.isHardCapacityFailure(
                "Not enough memory right now. Close other apps, then retry."
            )
        )
    }

    func test_tightFitKeepsPositiveReserveAndRejectsOversizedFootprint() {
        let available: Int64 = 4_000_000_000
        XCTAssertGreaterThan(MemoryAdvisor.edgeHeadroomReserve, 0)
        XCTAssertLessThan(MemoryAdvisor.edgeHeadroomReserve, MemoryAdvisor.loadHeadroomReserve)
        XCTAssertGreaterThan(
            MemoryAdvisor.requiredLoadMemory(footprint: available + 1, reserve: MemoryAdvisor.edgeHeadroomReserve),
            available
        )
        XCTAssertLessThanOrEqual(
            MemoryAdvisor.requiredLoadMemory(footprint: 3_800_000_000, reserve: MemoryAdvisor.edgeHeadroomReserve),
            available
        )
        XCTAssertGreaterThan(
            MemoryAdvisor.requiredLoadMemory(footprint: 3_800_000_000, reserve: MemoryAdvisor.loadHeadroomReserve),
            available
        )
    }

    func test_unknownAndOverflowingFootprintsCannotBypassAdmission() {
        XCTAssertEqual(
            MemoryAdvisor.requiredLoadMemory(footprint: 0, reserve: MemoryAdvisor.edgeHeadroomReserve),
            MemoryAdvisor.unknownFootprintFloor + MemoryAdvisor.edgeHeadroomReserve
        )
        XCTAssertEqual(
            MemoryAdvisor.requiredLoadMemory(footprint: Int64.max, reserve: MemoryAdvisor.edgeHeadroomReserve),
            Int64.max
        )
    }

    func test_dualRoleRuntimeIsSharedOnlyWhenVisionEnvelopeFits() {
        XCTAssertFalse(
            DualRoleModelPolicy.shouldShareRuntime(
                isDualRole: true,
                selectionsMatch: true,
                requiredVisionBytes: 8_700_000_000,
                availableBytes: 6_080_000_000
            ),
            "Matching picker selections must not force an unsafe VLM runtime onto Assistant"
        )
        XCTAssertTrue(
            DualRoleModelPolicy.shouldShareRuntime(
                isDualRole: true,
                selectionsMatch: true,
                requiredVisionBytes: 5_100_000_000,
                availableBytes: 6_080_000_000
            )
        )
        XCTAssertFalse(
            DualRoleModelPolicy.shouldShareRuntime(
                isDualRole: true,
                selectionsMatch: false,
                requiredVisionBytes: 5_100_000_000,
                availableBytes: 6_080_000_000
            ),
            "Different Assistant and Lens selections should keep independent runtimes"
        )
    }

    func test_bonsai27VisionEnvelopeStillExceedsIPhoneCeiling() {
        let visionPeak = LensInferenceLoop.phaseAwarePeakBytes(
            weightBytes: 5_130_000_000,
            activationReserveBytes: 800_000_000
        )
        let required = LensInferenceLoop.requiredLoadBytes(peakBytes: visionPeak)

        XCTAssertGreaterThan(
            required,
            UInt64(MemoryAdvisor.maximumIPhoneProcessCeiling)
        )
    }

    func test_gemmaGGUFProfileUsesLensSizedContext() {
        let profile = LlamaCppVLMExecutionProfile.resolve(
            repoID: "ggml-org/gemma-3-4b-it-GGUF"
        )
        XCTAssertEqual(profile.contextSize, 1_024)
        XCTAssertNil(
            profile.maxOutputTokens,
            "The preallocated 1K context bounds memory; answer length follows the caller and thermal advisor"
        )
        XCTAssertTrue(profile.requiresSingleResidency)
    }

    @MainActor
    func test_curatedGemmaIsCompleteGGUFPairNotWholeRepository() {
        let gemma = ModelDownloadCenter.shared.models.first {
            $0.id == "ggml-org/gemma-3-4b-it-GGUF"
        }
        XCTAssertEqual(gemma?.runtime, .llamaCpp)
        XCTAssertEqual(
            gemma?.downloader?.fileAllowlist,
            ["gemma-3-4b-it-Q4_K_M.gguf", "mmproj-model-f16.gguf"]
        )
    }

    @MainActor
    func test_legacyGemmaSelectionMigratesToBoundedGGUFBackend() {
        let legacy = "mlx-community/gemma-3-4b-it-4bit"
        let migrated = LocalModelRegistry.storedVisionSelectionID(legacy)

        XCTAssertEqual(migrated, "ggml-org/gemma-3-4b-it-GGUF")
        XCTAssertEqual(
            LocalModelRegistry.visionRuntime(
                forStoredSelectionID: legacy,
                catalog: ModelDownloadCenter.shared.models
            ),
            .llamaCpp
        )
    }

    func test_unknownFootprintFloor_isConservative() {
        // An unsized model must fail safe: assume at least 3.5 GB so a large
        // custom/imported model can't slip through the gate as "fits".
        XCTAssertGreaterThanOrEqual(MemoryAdvisor.unknownFootprintFloor, 3_500_000_000,
            "Unknown-footprint floor must stay high enough to block unsized large models")
    }

    func test_estimatedFootprint_knownPresets() {
        // Hand-tuned built-in footprints — pin them so a careless edit to the
        // table is caught (the gate's correctness depends on these).
        XCTAssertEqual(MemoryAdvisor.estimatedFootprint(for: "qwen3-8b"), 6_500_000_000)
        XCTAssertEqual(MemoryAdvisor.estimatedFootprint(for: "qwen3-4b"), 3_800_000_000)
        XCTAssertEqual(MemoryAdvisor.estimatedFootprint(for: "qwen3-1.7b"), 1_500_000_000)
    }

    func test_verdict_unknownModel_fitsComfortably() {
        // Unknown footprint (== 0) must not be treated as huge — it returns
        // fits (the per-process ceiling in safetyBlocker is the real backstop).
        XCTAssertFalse(MemoryAdvisor.verdict(for: "totally/unknown-model-xyz").isBlocking)
    }

    func test_verdict_oversizedStack_isBlocking() {
        // Stacking many copies of the largest model far exceeds any device's
        // 70%-of-physical budget, so the verdict must block regardless of the
        // test host's RAM.
        let huge = Array(repeating: "qwen3-8b", count: 20)
        XCTAssertTrue(MemoryAdvisor.verdict(for: "qwen3-8b", alreadyLoaded: huge).isBlocking,
                      "20x 8B models must exceed budget and block")
    }

    func test_normalGGUFModeKeepsSmallModelsFullyAccelerated() {
        let policy = GGUFLoadPolicy.resolve(
            fileBytes: 2 * 1_024 * 1_024 * 1_024,
            pagingEnabled: false,
            metalBudget: 0
        )

        XCTAssertEqual(policy.gpuLayers, 999)
        XCTAssertFalse(policy.storageBacked)
        XCTAssertGreaterThan(policy.minimumAvailableBytes, 2_000_000_000)
    }

    func test_normalGGUFModeBoundsMetalOffloadForLargeModels() {
        let policy = GGUFLoadPolicy.resolve(
            fileBytes: 8 * 1_024 * 1_024 * 1_024,
            pagingEnabled: false,
            metalBudget: 0
        )

        #if targetEnvironment(macCatalyst)
        // Mac keeps all layers on Metal; the partial-offload cap is iOS-only.
        XCTAssertEqual(policy.gpuLayers, 999)
        #else
        XCTAssertEqual(policy.gpuLayers, 12)
        #endif
        XCTAssertFalse(policy.storageBacked)
    }

    func test_ggufWithinMetalBudgetRunsFullyOnGPUFromTheMappedFile() {
        // Bonsai 2.5 PTQ1_0 (6.0 GB) against a 12 GB iPhone's 6.8 GB budget.
        for paging in [false, true] {
            let policy = GGUFLoadPolicy.resolve(
                fileBytes: 5_993_834_848,
                pagingEnabled: paging,
                metalBudget: 6_800_000_000
            )
            XCTAssertEqual(policy.gpuLayers, 999)
            XCTAssertTrue(policy.storageBacked)
            XCTAssertEqual(policy.minimumAvailableBytes, GGUFLoadPolicy.storageBackedHeadroom)
        }
    }

    func test_ggufKVBytesPerTokenCountsOnlyLayersWithAttention() {
        // LFM3 1.7B header: 24 blocks, KV heads [0,0,4,0,4,…], key/value 128.
        let lfm3 = [0, 0] + Array(repeating: [4, 0], count: 11).flatMap { $0 }
        XCTAssertEqual(lfm3.count, 24)
        let perToken = LlamaCppVLM.kvBytesPerToken(kvHeadsPerLayer: lfm3, keyLength: 128, valueLength: 128)
        XCTAssertEqual(perToken, 11_968)
        // A 12 GB iPhone's budget takes it to the 16K cap instead of the 4K floor.
        XCTAssertEqual(LlamaCppVLM.kvSizedContext(perTokenBytes: perToken, kvBudgetBytes: 2_000_000_000,
                                                  floor: 4_096, ceiling: 16_384, trainedContext: 262_144), 16_384)
        // Same count in every layer, as before: 36 layers × 8 heads.
        XCTAssertEqual(LlamaCppVLM.kvBytesPerToken(
            kvHeadsPerLayer: Array(repeating: 8, count: 36), keyLength: 128, valueLength: 128), 78_336)
        XCTAssertEqual(LlamaCppVLM.kvBytesPerToken(kvHeadsPerLayer: [], keyLength: 128, valueLength: 128), 0)
    }

    func test_ggufPromptThatFitsTheWindowIsNotCut() {
        // 2,204- and 3,581-token prompts in a 4K window (phone log, 2026-11-29)
        // were both cut to 2,047, losing the system header.
        XCTAssertEqual(GGUFPrefixCache.promptTokenLimit(contextSize: 4_096, maxTokens: 2_048), 3_583)
        XCTAssertEqual(GGUFPrefixCache.promptTokenLimit(contextSize: 4_096, maxTokens: 16), 4_079)
        XCTAssertEqual(GGUFPrefixCache.promptTokenLimit(contextSize: 16_384, maxTokens: 8_192), 14_335)
        XCTAssertEqual(GGUFPrefixCache.promptTokenLimit(contextSize: 0, maxTokens: 0), 1)
    }

    func test_ggufKVBudgetOnMetalIsHalfWhatTheWeightsLeave() {
        // Bonsai 2.5 on a 12 GB iPhone: 4.9 GB of process memory spare, but
        // only 1.3 GB of the 7.3 GB Metal budget left after the weights.
        XCTAssertEqual(GGUFLoadPolicy.kvBudget(
            spareMemory: 4_900_000_000, spareMetal: 7_301_444_403 - 5_993_834_848), 653_804_777)
        XCTAssertEqual(GGUFLoadPolicy.kvBudget(spareMemory: 300_000_000, spareMetal: 2_000_000_000), 300_000_000)
        XCTAssertEqual(GGUFLoadPolicy.kvBudget(spareMemory: 4_900_000_000, spareMetal: nil), 4_900_000_000)
        XCTAssertEqual(GGUFLoadPolicy.kvBudget(spareMemory: -1, spareMetal: nil), 0)
        XCTAssertEqual(GGUFLoadPolicy.kvBudget(spareMemory: 4_900_000_000, spareMetal: -1), 0)
    }

    func test_storageBackedGGUFModeUsesFixedHeadroomAndNoMetalLayers() {
        let policy = GGUFLoadPolicy.resolve(
            fileBytes: 18 * 1_024 * 1_024 * 1_024,
            pagingEnabled: true,
            metalBudget: 0
        )

        XCTAssertEqual(policy.gpuLayers, 0)
        XCTAssertTrue(policy.storageBacked)
        XCTAssertEqual(
            policy.minimumAvailableBytes,
            GGUFLoadPolicy.storageBackedHeadroom
        )
    }

    func test_qwen4NVFP4KeepsHotExpertCacheOn12GBiPhone() {
        // Logged on iPhone19,3 (build 195): Hugme06/Qwen4-35B-A3B-NVFP4-GGUF has a
        // BF16 trunk whose 1.02 GB input embedding stays on the CPU.
        let layout = GGUFWeightLayout(
            totalFileBytes: 46_025_671_072,
            lazyTensorBytes: 20_480_458_752,
            moeExpertBytes: 19_730_251_776,
            denseNonExpertBytes: 5_803_941_380,
            cpuInputEmbeddingBytes: 1_017_118_720
        )
        let metalBudget: Int64 = 7_301_458_328
        let policy = GGUFLoadPolicy.resolve(
            layout: layout, pagingEnabled: false,
            allowsAutomaticMoEStreaming: true, metalBudget: metalBudget
        )
        XCTAssertTrue(policy.streamMoEExpertsFromStorage)
        let spare = metalBudget - policy.gpuResidentWeightBytes(for: layout)
        // Build 195 charged the embedding to Metal: 1.4975 GB spare, no cache.
        XCTAssertEqual(spare, metalBudget - layout.denseNonExpertBytes + layout.cpuInputEmbeddingBytes)
        XCTAssertGreaterThan(GGUFLoadPolicy.moeCacheBudget(spareMetal: spare), 1_500_000_000)
        // Full-Metal accounting is unchanged.
        let fullMetal = GGUFLoadPolicy(minimumAvailableBytes: 0, gpuLayers: 999, storageBacked: true)
        XCTAssertEqual(fullMetal.gpuResidentWeightBytes(for: layout), layout.residentWeightBytes)
    }

    func test_qwen4MoEStreamsExpertsAndLazyPLEOn12GBiPhoneAndRunsFullMetalOnMac() {
        // Mirrors unsloth/Qwen4-35B-A3B-GGUF UD-IQ1_S:
        // 9.75 GB MoE trunk (~2.2 GB dense + ~7.55 GB routed experts) + 11.52 GB lazy PLE.
        let layout = GGUFWeightLayout(
            totalFileBytes: 21_272_334_624,
            lazyTensorBytes: 11_520_258_240,
            moeExpertBytes: 7_550_000_000,
            denseNonExpertBytes: 2_202_076_384
        )
        XCTAssertEqual(layout.residentWeightBytes, 9_752_076_384)

        // 12 GB iPhone (~6.8 GiB Metal budget): dense layers stay on Metal,
        // routed experts stream from clean mmap'd storage, PLE is lazy.
        let iPhone12GB = GGUFLoadPolicy.resolve(
            layout: layout,
            pagingEnabled: false,
            allowsAutomaticMoEStreaming: true,
            metalBudget: 7_301_444_403
        )
        XCTAssertEqual(iPhone12GB.gpuLayers, 999)
        XCTAssertTrue(iPhone12GB.storageBacked)
        XCTAssertTrue(iPhone12GB.streamMoEExpertsFromStorage)
        XCTAssertTrue(iPhone12GB.lazyModeOn)
        XCTAssertEqual(iPhone12GB.minimumAvailableBytes, GGUFLoadPolicy.storageBackedHeadroom)
        XCTAssertEqual(iPhone12GB.gpuResidentWeightBytes(for: layout), layout.denseNonExpertBytes)
        let spareMetal = 7_301_444_403 - layout.denseNonExpertBytes
        let moeCache = GGUFLoadPolicy.moeCacheBudget(
            spareMetal: spareMetal,
            physicalMemoryBytes: 12_000_000_000
        )
        // 3/4 of spare Metal plain (4/5 DFlash2), capped at 3,584 MiB plain /
        // 3,328 MiB DFlash2 on 12 GB iOS, 4,096 MiB on 16 GB+ devices, zero
        // below a 1e9-byte floor.
        XCTAssertEqual(moeCache, min(spareMetal * 3 / 4, 3_758_096_384))
        XCTAssertEqual(GGUFLoadPolicy.moeCacheBudget(spareMetal: 999_999_999, physicalMemoryBytes: 12_000_000_000), 0)
        XCTAssertEqual(GGUFLoadPolicy.moeCacheBudget(spareMetal: 1_000_000_000, physicalMemoryBytes: 12_000_000_000), 750_000_000)
        XCTAssertEqual(GGUFLoadPolicy.moeCacheBudget(spareMetal: 4_000_000_000, physicalMemoryBytes: 12_000_000_000), 3_000_000_000)
        XCTAssertEqual(GGUFLoadPolicy.moeCacheBudget(spareMetal: 4_000_000_000, hasDFlashDraft: true, physicalMemoryBytes: 12_000_000_000), 3_200_000_000)
        XCTAssertEqual(GGUFLoadPolicy.moeCacheBudget(spareMetal: 8_000_000_000, physicalMemoryBytes: 12_000_000_000), 3_758_096_384)
        XCTAssertEqual(GGUFLoadPolicy.moeCacheBudget(spareMetal: 8_000_000_000, hasDFlashDraft: true, physicalMemoryBytes: 12_000_000_000), 3_489_660_928)
        XCTAssertEqual(GGUFLoadPolicy.moeCacheBudget(spareMetal: 8_000_000_000, physicalMemoryBytes: 16_000_000_000), 4_294_967_296)
        XCTAssertEqual(GGUFLoadPolicy.moeStreamingDFlashContextCap(physicalMemoryBytes: 12_000_000_000), 8_192)
        XCTAssertNil(GGUFLoadPolicy.moeStreamingDFlashContextCap(physicalMemoryBytes: 16_000_000_000))

        // 16 GB+ Mac (~10.5 GiB Metal budget): entire 9.75 GB trunk fits Metal
        // without expert offload; PLE still stays lazy on SSD.
        let mac16GB = GGUFLoadPolicy.resolve(
            layout: layout,
            pagingEnabled: false,
            allowsAutomaticMoEStreaming: true,
            metalBudget: 11_274_289_152
        )
        XCTAssertEqual(mac16GB.gpuLayers, 999)
        XCTAssertTrue(mac16GB.storageBacked)
        XCTAssertFalse(mac16GB.streamMoEExpertsFromStorage)
        XCTAssertTrue(mac16GB.lazyModeOn)
        XCTAssertEqual(mac16GB.gpuResidentWeightBytes(for: layout), layout.residentWeightBytes)

        // Lower-memory iPhone with paging off refuses automatically.
        let iPhone8GB = GGUFLoadPolicy.resolve(
            layout: layout,
            pagingEnabled: false,
            allowsAutomaticMoEStreaming: false,
            metalBudget: 4_500_000_000
        )
        XCTAssertFalse(iPhone8GB.storageBacked)
        XCTAssertFalse(iPhone8GB.streamMoEExpertsFromStorage)
        XCTAssertFalse(iPhone8GB.admits(availableBytes: 4_000_000_000))
    }
}

// MARK: - Model limit maximization (measured peaks, memory-sized context)

final class ModelLimitSizingTests: XCTestCase {
    func test_measuredPeak_exactReplacesEstimateBoundOnlyLowersIt() {
        // Lifetime peak rose during the run → exact peak (raises or lowers).
        let exact = MemoryAdvisor.updatedMeasurement(
            [:], baseline: 500, peakBefore: 1_000, peakAfter: 5_500)
        XCTAssertEqual(exact["exact"], 5_000)
        // Peak did not rise → only an upper bound; keeps the smallest.
        let bound = MemoryAdvisor.updatedMeasurement(
            ["bound": 4_000], baseline: 1_000, peakBefore: 9_000, peakAfter: 9_000)
        XCTAssertEqual(bound["bound"], 4_000)

        let gb: Int64 = 1_000_000_000
        // Exact peak above the estimate raises it (with margin).
        XCTAssertEqual(MemoryAdvisor.footprint(staticEstimate: 4 * gb, measurement: ["exact": 5 * gb]),
                       5_500_000_000)
        // A bound never raises an estimate.
        XCTAssertEqual(MemoryAdvisor.footprint(staticEstimate: 4 * gb, measurement: ["bound": 6 * gb]), 4 * gb)
        // Lowering stops at 75% of the estimate.
        XCTAssertEqual(MemoryAdvisor.footprint(staticEstimate: 8 * gb, measurement: ["exact": 1 * gb]), 6 * gb)
        // No measurement: estimate unchanged.
        XCTAssertEqual(MemoryAdvisor.footprint(staticEstimate: 3 * gb, measurement: [:]), 3 * gb)
    }

    func test_kvShape_qwen3AndHybridConfigs() throws {
        let qwen3 = try XCTUnwrap(KVCacheShape(config: [
            "num_hidden_layers": 36, "num_attention_heads": 32,
            "num_key_value_heads": 8, "head_dim": 128, "hidden_size": 2560,
        ]))
        XCTAssertEqual(qwen3, KVCacheShape(attentionLayers: 36, kvHeads: 8, headDim: 128))
        // 36 × 8 × 128 × 2 = 73,728 elements/token; fp16 2 B, 8-bit 1.0625 B.
        XCTAssertEqual(qwen3.bytesPerToken(kvBits: nil), 147_456)
        XCTAssertEqual(qwen3.bytesPerToken(kvBits: 8), 78_336)
        XCTAssertEqual(qwen3.bytesPerToken(kvBits: 4), 41_472)

        let hybrid = try XCTUnwrap(KVCacheShape(config: ["text_config": [
            "num_hidden_layers": 8, "num_attention_heads": 16, "num_key_value_heads": 4,
            "head_dim": 256,
            "layer_types": ["linear_attention", "linear_attention", "linear_attention", "full_attention",
                            "linear_attention", "linear_attention", "linear_attention", "full_attention"],
        ] as [String: Any]]))
        XCTAssertEqual(hybrid.attentionLayers, 2)
        let interval = try XCTUnwrap(KVCacheShape(config: [
            "num_hidden_layers": 48, "num_attention_heads": 16, "head_dim": 128, "full_attention_interval": 4,
        ]))
        XCTAssertEqual(interval.attentionLayers, 12)
        XCTAssertEqual(interval.kvHeads, 16)
        XCTAssertNil(KVCacheShape(config: ["hidden_size": 1024]))
    }

    func test_sizedProfile_followsMemoryWithinCaps() {
        let shape = KVCacheShape(attentionLayers: 36, kvHeads: 8, headDim: 128)
        let base = MLXAssistantExecutionProfile.resolve(repoID: "mlx-community/Qwen3-4B-4bit")
        // Plenty of memory: full cap at 8-bit.
        let roomy = base.sized(shape: shape, headroomBytes: 3_000_000_000, contextCap: 16_384)
        XCTAssertEqual(roomy.maxContextTokens, 16_384)
        XCTAssertEqual(roomy.kvBits, 8)
        XCTAssertNil(roomy.maxKVSize)
        // Tight: 8-bit can't reach the cap → 4-bit, window from memory.
        let tight = base.sized(shape: shape, headroomBytes: 400_000_000, contextCap: 16_384)
        XCTAssertEqual(tight.kvBits, 4)
        XCTAssertEqual(tight.maxContextTokens, 9_472)  // 400 MB / 41,472 B → 9,645 → 256-aligned
        // No memory left: never below the 2K floor.
        XCTAssertEqual(base.sized(shape: shape, headroomBytes: -5, contextCap: 16_384).maxContextTokens, 2_048)
        // Unknown shape: profile unchanged.
        XCTAssertEqual(base.sized(shape: nil, headroomBytes: 9_000_000_000, contextCap: 16_384), base)

        // Rotating profile: window grows with memory but never below its own.
        let qwen35 = MLXAssistantExecutionProfile.resolve(repoID: "local/MLX-Qwen3.5-4B-4bit")
        let hybrid = KVCacheShape(attentionLayers: 8, kvHeads: 4, headDim: 256)
        let grown = qwen35.sized(shape: hybrid, headroomBytes: 1_000_000_000, contextCap: 16_384)
        XCTAssertEqual(grown.maxContextTokens, 16_384)
        XCTAssertEqual(grown.maxKVSize, 16_384)
        XCTAssertEqual(qwen35.sized(shape: hybrid, headroomBytes: 0, contextCap: 16_384).maxKVSize, 2_048)
    }

    func test_outputCap_growingCacheKeepsHalfTheWindow() {
        let growing = MLXAssistantExecutionProfile.resolve(repoID: "mlx-community/Qwen3-4B-4bit")
        XCTAssertEqual(growing.outputCap(contextLimit: 4_096), 2_048)
        XCTAssertEqual(
            growing.inputBudget(modelContextWindowTokens: 32_768, deviceContextCap: 4_096,
                                requestedOutputTokens: 8_192),
            1_792)
        let rotating = MLXAssistantExecutionProfile.resolve(repoID: "mlx-community/Ornith-1.0-9B-4bit")
        XCTAssertNil(rotating.outputCap(contextLimit: 4_096), "a rotating window doesn't grow with the reply")
    }

    func test_ggufContext_sizedFromBudgetWithinFloorAndTrainedLength() {
        // 1 MB/token, 6 GB budget → 6,000 → 5,888; under the 16K cap.
        XCTAssertEqual(LlamaCppVLM.kvSizedContext(perTokenBytes: 1_000_000, kvBudgetBytes: 6_000_000_000,
                                                  floor: 4_096, ceiling: 16_384, trainedContext: 32_768), 5_888)
        XCTAssertEqual(LlamaCppVLM.kvSizedContext(perTokenBytes: 1_000, kvBudgetBytes: 6_000_000_000,
                                                  floor: 4_096, ceiling: 16_384, trainedContext: 8_192), 8_192)
        XCTAssertEqual(LlamaCppVLM.kvSizedContext(perTokenBytes: 1_000_000, kvBudgetBytes: 0,
                                                  floor: 4_096, ceiling: 16_384, trainedContext: 32_768), 4_096)
    }

    func test_pccInputBudget_longReplySettingKeepsPromptRoom() {
        XCTAssertEqual(ApplePrivateCloud.inputBudget(contextSize: 4_096, maximumResponseTokens: 8_192), 1_536)
    }

    func test_memoryAdvisor_zeroAvailableAtPhysicalOOMWallDoesNotInvertToEntitlementCeiling() {
        let sixPointSixGB: Int64 = 6_600_000_000
        let twelveGB: Int64 = 12_000_000_000
        // Physical iOS: avail == 0 with live footprint means 0 bytes left before Jetsam.
        let physicalCeiling = MemoryAdvisor.resolvedKernelCeiling(
            avail: 0,
            footprint: sixPointSixGB,
            totalRAM: twelveGB,
            isPhysicalIOS: true
        )
        XCTAssertEqual(physicalCeiling, sixPointSixGB)
        let resolved = MemoryAdvisor.resolvedProcessCeilingCandidate(
            kernelCeiling: physicalCeiling,
            entitlementCeiling: 8_500_000_000,
            hasIncreasedMemoryEntitlement: true,
            lowPowerMode: false
        )
        XCTAssertEqual(resolved, sixPointSixGB)
        XCTAssertEqual(max(0, resolved - sixPointSixGB), 0)

        // Simulator / non-physical: avail == 0 falls back to 0 so entitlement/synthetic estimate applies.
        let simCeiling = MemoryAdvisor.resolvedKernelCeiling(
            avail: 0,
            footprint: sixPointSixGB,
            totalRAM: twelveGB,
            isPhysicalIOS: false
        )
        XCTAssertEqual(simCeiling, 0)
    }

    func test_ggufLoadPolicy_zeroFileBytesDoesNotMatchMetalBudget() {
        let policy = GGUFLoadPolicy.resolve(fileBytes: 0, pagingEnabled: false, metalBudget: 0)
        XCTAssertFalse(policy.storageBacked)
    }

    /// A cut-off GGUF must fail import; a whole one must pass.
    func test_ggufFileIsComplete_rejectsTruncatedData() throws {
        // GGUF v3, 1 tensor, 0 KVs: "t" F32 [32] at offset 0, 32-byte aligned.
        var d = Data("GGUF".utf8)
        func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        func u64(_ v: UInt64) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        u32(3); u64(1); u64(0)
        u64(1); d.append(contentsOf: Array("t".utf8))   // name
        u32(1); u64(32); u32(0); u64(0)                   // dims, ne0, F32, offset
        while d.count % 32 != 0 { d.append(0) }
        d.append(Data(count: 32 * 4))
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let whole = dir.appendingPathComponent("whole.gguf")
        let cut = dir.appendingPathComponent("cut.gguf")
        try d.write(to: whole)
        try d.dropLast(1).write(to: cut)
        XCTAssertTrue(LlamaCppVLM.ggufFileIsComplete(whole))
        XCTAssertFalse(LlamaCppVLM.ggufFileIsComplete(cut))
        try Data("GGUF".utf8).write(to: cut)
        XCTAssertFalse(LlamaCppVLM.ggufFileIsComplete(cut))
    }

    func test_moeCacheOverride_clampsToDirtyAndMetalCeilings() {
        // 0 = Auto → nil
        XCTAssertNil(GGUFLoadPolicy.moeCacheOverride(
            overrideGiB: 0, available: 6_000_000_000, minimumNeeded: 1_500_000_000,
            gpuWeightBytes: 3_000_000_000, metalBudget: 7_300_000_000
        ))
        // Requested 2 GiB fits cleanly inside both ceilings.
        let twoGiB: Int64 = 2 * 1_073_741_824
        XCTAssertEqual(
            GGUFLoadPolicy.moeCacheOverride(
                overrideGiB: 2, available: 6_000_000_000, minimumNeeded: 1_500_000_000,
                gpuWeightBytes: 3_000_000_000, metalBudget: 7_300_000_000
            ),
            twoGiB
        )
        // Oversized 4 GiB clamps to dirtyCap = available - minimumNeeded - 250 MB.
        XCTAssertEqual(
            GGUFLoadPolicy.moeCacheOverride(
                overrideGiB: 4, available: 4_000_000_000, minimumNeeded: 1_500_000_000,
                gpuWeightBytes: 2_000_000_000, metalBudget: 7_300_000_000
            ),
            2_250_000_000
        )
        // Oversized 4 GiB clamps to metalCap = metalBudget - gpuWeightBytes - 250 MB.
        XCTAssertEqual(
            GGUFLoadPolicy.moeCacheOverride(
                overrideGiB: 4, available: 8_000_000_000, minimumNeeded: 1_500_000_000,
                gpuWeightBytes: 5_000_000_000, metalBudget: 6_500_000_000
            ),
            1_250_000_000
        )
        // 5 GiB override fits when headroom allows, and clamps cleanly otherwise.
        let fiveGiB: Int64 = 5 * 1_073_741_824
        XCTAssertEqual(
            GGUFLoadPolicy.moeCacheOverride(
                overrideGiB: 5, available: 8_000_000_000, minimumNeeded: 1_500_000_000,
                gpuWeightBytes: 1_500_000_000, metalBudget: 7_300_000_000
            ),
            fiveGiB
        )
        XCTAssertEqual(
            GGUFLoadPolicy.moeCacheOverride(
                overrideGiB: 5, available: 5_000_000_000, minimumNeeded: 1_500_000_000,
                gpuWeightBytes: 1_500_000_000, metalBudget: 7_300_000_000
            ),
            3_250_000_000
        )
        XCTAssertEqual(
            GGUFLoadPolicy.moeCacheOverride(
                overrideGiB: 5, available: 9_000_000_000, minimumNeeded: 1_500_000_000,
                gpuWeightBytes: 3_000_000_000, metalBudget: 7_300_000_000
            ),
            4_050_000_000
        )
        // Exhausted headroom returns nil instead of negative/zero.
        XCTAssertNil(GGUFLoadPolicy.moeCacheOverride(
            overrideGiB: 2, available: 1_600_000_000, minimumNeeded: 1_500_000_000,
            gpuWeightBytes: 3_000_000_000, metalBudget: 7_300_000_000
        ))
        // DFlash2 reserve is preserved on manual overrides too.
        let dflashReserve: Int64 = 640 * 1_024 * 1_024
        XCTAssertEqual(
            GGUFLoadPolicy.moeCacheOverride(
                overrideGiB: 4, available: 5_000_000_000, minimumNeeded: 1_500_000_000,
                gpuWeightBytes: 2_000_000_000, metalBudget: 7_300_000_000,
                dflashReserve: dflashReserve
            ),
            5_000_000_000 - 1_500_000_000 - 250_000_000 - dflashReserve
        )
        XCTAssertEqual(
            GGUFLoadPolicy.moeCacheOverride(
                overrideGiB: 4, available: 9_000_000_000, minimumNeeded: 1_500_000_000,
                gpuWeightBytes: 4_000_000_000, metalBudget: 7_000_000_000,
                dflashReserve: dflashReserve
            ),
            7_000_000_000 - 4_000_000_000 - 250_000_000 - dflashReserve
        )
        XCTAssertNil(GGUFLoadPolicy.moeCacheOverride(
            overrideGiB: 2, available: 2_300_000_000, minimumNeeded: 1_500_000_000,
            gpuWeightBytes: 2_000_000_000, metalBudget: 7_300_000_000,
            dflashReserve: dflashReserve
        ))
        // Picker options cap at 2–4 GiB on <16 GB iOS while preserving saved overrides.
        XCTAssertEqual(GGUFLoadPolicy.expertCacheOverrideOptionsGiB(physicalMemoryBytes: 12_000_000_000), [2, 3, 4])
        XCTAssertEqual(GGUFLoadPolicy.expertCacheOverrideOptionsGiB(physicalMemoryBytes: 12_000_000_000, selectedGiB: 5), [2, 3, 4, 5])
        XCTAssertEqual(GGUFLoadPolicy.expertCacheOverrideOptionsGiB(physicalMemoryBytes: 16_000_000_000), [2, 3, 4, 5])
    }

    // MARK: - Vision routing policy

    func test_nativeMLXVisionLoadsIndependentlyOfLensSelection() {
        XCTAssertTrue(
            DualRoleModelPolicy.shouldLoadNativeMLXVision(
                supportsVision: true,
                isCompatibleWithMLXVLM: true,
                requiredVisionBytes: 3_200_000_000,
                availableBytes: 5_500_000_000
            ),
            "Vision-capable MLX assistant should load with VLM runtime even when Lens uses SmolVLM2"
        )
        XCTAssertFalse(
            DualRoleModelPolicy.shouldLoadNativeMLXVision(
                supportsVision: true,
                isCompatibleWithMLXVLM: false,
                requiredVisionBytes: 900_000_000,
                availableBytes: 5_500_000_000
            ),
            "Incompatible MLX architectures (SmolVLM/Idefics3) must stay blocked"
        )
        XCTAssertFalse(
            DualRoleModelPolicy.shouldLoadNativeMLXVision(
                supportsVision: true,
                isCompatibleWithMLXVLM: true,
                requiredVisionBytes: 8_700_000_000,
                availableBytes: 6_080_000_000
            ),
            "Oversized vision models must degrade to bounded text runtime instead of OOMing"
        )
        XCTAssertFalse(
            DualRoleModelPolicy.shouldLoadNativeMLXVision(
                supportsVision: false,
                isCompatibleWithMLXVLM: true,
                requiredVisionBytes: 2_000_000_000,
                availableBytes: 6_000_000_000
            )
        )
    }

    func test_chatImageRoute_prefersNativeVisionAndLoadsUnloadedVisionModelFirst() {
        XCTAssertEqual(
            VisionRoutingPolicy.chatImageRoute(
                isVisionChatCapable: true,
                isLocalDownloaded: true,
                isResident: true,
                activeModelSupportsVision: true
            ),
            .nativeActiveModel
        )
        XCTAssertEqual(
            VisionRoutingPolicy.chatImageRoute(
                isVisionChatCapable: false,
                isLocalDownloaded: true,
                isResident: false,
                activeModelSupportsVision: true
            ),
            .loadActiveModelFirst,
            "An unloaded vision-capable local model must load first instead of falling back to SmolVLM2"
        )
        XCTAssertEqual(
            VisionRoutingPolicy.chatImageRoute(
                isVisionChatCapable: false,
                isLocalDownloaded: true,
                isResident: true,
                activeModelSupportsVision: true
            ),
            .externalGrounding,
            "A resident vision model that had to load text-only should ground externally"
        )
        XCTAssertEqual(
            VisionRoutingPolicy.chatImageRoute(
                isVisionChatCapable: false,
                isLocalDownloaded: true,
                isResident: false,
                activeModelSupportsVision: false
            ),
            .externalGrounding
        )
        XCTAssertEqual(
            VisionRoutingPolicy.chatImageRoute(
                isVisionChatCapable: false,
                isLocalDownloaded: false,
                isResident: false,
                activeModelSupportsVision: true
            ),
            .externalGrounding
        )
    }

    func test_groundingCandidates_deprioritizeBundledSmolVLMBelowFittingInstalledVLMs() {
        let smol = VisionRoutingPolicy.VisionCandidate(
            repoID: BundledVLMInstaller.bundledRepoID,
            runtime: .llamaCpp,
            requiredBytes: 900_000_000,
            isBundledFallback: true,
            isSelectedLensModel: true
        )
        let lfm3VL = VisionRoutingPolicy.VisionCandidate(
            repoID: "LiquidAI/LFM3-VL-2B-GGUF",
            runtime: .llamaCpp,
            requiredBytes: 1_900_000_000,
            isBundledFallback: false,
            isSelectedLensModel: false
        )
        let qwen4B = VisionRoutingPolicy.VisionCandidate(
            repoID: "mlx-community/Qwen3-VL-4B-Instruct-4bit",
            runtime: .mlx,
            requiredBytes: 4_600_000_000,
            isBundledFallback: false,
            isSelectedLensModel: false
        )
        let bonsai27 = VisionRoutingPolicy.VisionCandidate(
            repoID: "prism-ml/Bonsai-27B-mlx-1bit",
            runtime: .mlx,
            requiredBytes: 8_700_000_000,
            isBundledFallback: false,
            isSelectedLensModel: false
        )
        let brokenMLXSmol = VisionRoutingPolicy.VisionCandidate(
            repoID: "HuggingFaceTB/SmolVLM2-500M-Video-Instruct-mlx",
            runtime: .mlx,
            requiredBytes: 1_200_000_000,
            isBundledFallback: false,
            isSelectedLensModel: false,
            isMLXVLMCompatible: false
        )

        // Even when SmolVLM2 is the stored Lens default, installed fitting VLMs
        // take priority; oversized Bonsai 27B and broken MLX SmolVLM are skipped.
        let ordered = VisionRoutingPolicy.orderedGroundingCandidates(
            candidates: [smol, lfm3VL, qwen4B, bonsai27, brokenMLXSmol],
            availableBytes: 5_500_000_000
        )
        XCTAssertEqual(ordered.map(\.repoID), [
            "mlx-community/Qwen3-VL-4B-Instruct-4bit",
            "LiquidAI/LFM3-VL-2B-GGUF",
            BundledVLMInstaller.bundledRepoID,
        ])

        // When user explicitly selected LFM3-VL in Lens, it beats Qwen3-VL-4B.
        let lfm3Selected = VisionRoutingPolicy.VisionCandidate(
            repoID: "LiquidAI/LFM3-VL-2B-GGUF",
            runtime: .llamaCpp,
            requiredBytes: 1_900_000_000,
            isBundledFallback: false,
            isSelectedLensModel: true
        )
        let orderedWithSelection = VisionRoutingPolicy.orderedGroundingCandidates(
            candidates: [smol, lfm3Selected, qwen4B],
            availableBytes: 5_500_000_000
        )
        XCTAssertEqual(orderedWithSelection.map(\.repoID), [
            "LiquidAI/LFM3-VL-2B-GGUF",
            "mlx-community/Qwen3-VL-4B-Instruct-4bit",
            BundledVLMInstaller.bundledRepoID,
        ])

        // Tight memory: only SmolVLM2 fits, so it serves cleanly as fallback.
        let tightOrdered = VisionRoutingPolicy.orderedGroundingCandidates(
            candidates: [smol, lfm3VL, qwen4B],
            availableBytes: 1_200_000_000
        )
        XCTAssertEqual(tightOrdered.map(\.repoID), [BundledVLMInstaller.bundledRepoID])
    }

    func test_lensMemoryFallback_prefersFittingInstalledVLMOverSmolVLM() {
        let smol = VisionRoutingPolicy.VisionCandidate(
            repoID: BundledVLMInstaller.bundledRepoID,
            runtime: .llamaCpp,
            requiredBytes: 900_000_000,
            isBundledFallback: true
        )
        let qwen2B = VisionRoutingPolicy.VisionCandidate(
            repoID: "mlx-community/Qwen3-VL-2B-Instruct-4bit",
            runtime: .mlx,
            requiredBytes: 3_000_000_000
        )
        let bonsai27 = VisionRoutingPolicy.VisionCandidate(
            repoID: "prism-ml/Bonsai-27B-mlx-1bit",
            runtime: .mlx,
            requiredBytes: 8_700_000_000
        )

        XCTAssertEqual(
            VisionRoutingPolicy.lensMemoryFallbackSelection(
                requestedRepoID: bonsai27.repoID,
                candidates: [bonsai27, smol, qwen2B],
                availableBytes: 4_000_000_000,
                defaultVisionSelectionID: LocalModelRegistry.defaultVisionSelectionID
            ),
            qwen2B.repoID
        )
        XCTAssertEqual(
            VisionRoutingPolicy.lensMemoryFallbackSelection(
                requestedRepoID: bonsai27.repoID,
                candidates: [bonsai27, smol, qwen2B],
                availableBytes: 1_200_000_000,
                defaultVisionSelectionID: LocalModelRegistry.defaultVisionSelectionID
            ),
            BundledVLMInstaller.bundledRepoID
        )
        XCTAssertEqual(
            VisionRoutingPolicy.lensMemoryFallbackSelection(
                requestedRepoID: bonsai27.repoID,
                candidates: [bonsai27],
                availableBytes: 1_200_000_000,
                defaultVisionSelectionID: LocalModelRegistry.defaultVisionSelectionID
            ),
            LocalModelRegistry.defaultVisionSelectionID
        )
    }

    func test_greedyTopTokenProbability_matchesNaiveDoubleSoftmax() {
        func naive(_ vals: [Float], pMin: Float) -> (token: Int32, probability: Float)? {
            guard !vals.isEmpty else { return nil }
            var bestIdx = 0
            var bestVal = vals[0]
            for i in 1..<vals.count where vals[i] > bestVal {
                bestVal = vals[i]
                bestIdx = i
            }
            guard bestVal.isFinite else { return nil }
            var sum = 0.0
            for v in vals { sum += exp(Double(v) - Double(bestVal)) }
            guard sum > 0 && sum.isFinite else { return nil }
            let p = Float(1.0 / sum)
            return p >= pMin ? (Int32(bestIdx), p) : nil
        }

        let cases: [[Float]] = [
            [1.0, 2.5, 0.2, -1.0, 1.3],                  // normal
            [-5.0, -4.0, -3.5, -10.0],                   // all negative
            [10.0, 1.0, 0.0, -2.0],                      // strongly peaked
            [1.0, 1.0, 1.0, 1.0],                        // flat tie
            [0.9, 0.85, 0.1, 0.0],                       // close top-2
            [42.0],                                      // single element
            [1.0, .nan, 2.0],                            // NaN in non-max
            [.infinity, 1.0, 2.0],                       // Inf max
        ]
        for vals in cases {
            for pMin: Float in [0.0, 0.55, 0.75] {
                let got = vals.withUnsafeBufferPointer { buf in
                    LlamaCppVLM.greedyTopTokenProbability(logits: buf.baseAddress!, count: buf.count, pMin: pMin)
                }
                let expResult = naive(vals, pMin: pMin)
                if vals.contains(where: { !$0.isFinite }) {
                    // Any non-finite max yields nil; NaN non-max yields nil when sum is non-finite.
                    if let g = got {
                        XCTAssertTrue(g.probability.isFinite && g.probability >= pMin)
                    }
                    continue
                }
                XCTAssertEqual(got?.token, expResult?.token, "token mismatch for \(vals) pMin=\(pMin)")
                if let g = got, let e = expResult {
                    XCTAssertEqual(g.probability, e.probability, accuracy: 1e-5, "prob mismatch for \(vals) pMin=\(pMin)")
                } else {
                    XCTAssertNil(got)
                    XCTAssertNil(expResult)
                }
            }
        }
        // Empty input returns nil.
        var dummy: Float = 0
        XCTAssertNil(LlamaCppVLM.greedyTopTokenProbability(logits: &dummy, count: 0, pMin: 0.55))
    }

    func test_dflashDraftMaxTokens_matchesMMATileForSSDStreamedMoE() {
        let spare: Int64 = 3_000_000_000
        let draftBytes: Int64 = 431_124_960
        XCTAssertEqual(
            GGUFLoadPolicy.dflashDraftMaxTokens(
                blockSize: 8,
                nRsSeq: 0,
                usesGPU: true,
                spareMemoryBytes: spare,
                draftFileBytes: draftBytes,
                streamMoEExpertsFromStorage: false
            ),
            7
        )
        XCTAssertEqual(
            GGUFLoadPolicy.dflashDraftMaxTokens(
                blockSize: 8,
                nRsSeq: 0,
                usesGPU: true,
                spareMemoryBytes: spare,
                draftFileBytes: draftBytes,
                streamMoEExpertsFromStorage: true
            ),
            5
        )
        // Coverage-aware cap: NVFP4 Fast (29.7% coverage) keeps 5; 44 GB Q8T (17.9%) uses 4.
        XCTAssertEqual(
            GGUFLoadPolicy.dflashMoEStreamingMaxDraftTokens(
                moeCacheBytes: 3_391_600_557,
                moeExpertBytes: 11_425_529_856
            ),
            5
        )
        XCTAssertEqual(
            GGUFLoadPolicy.dflashMoEStreamingMaxDraftTokens(
                moeCacheBytes: 3_391_600_557,
                moeExpertBytes: 18_975_277_056
            ),
            4
        )
        XCTAssertEqual(
            GGUFLoadPolicy.dflashDraftMaxTokens(
                blockSize: 8,
                nRsSeq: 0,
                usesGPU: true,
                spareMemoryBytes: spare,
                draftFileBytes: draftBytes,
                streamMoEExpertsFromStorage: true,
                moeCacheBytes: 3_391_600_557,
                moeExpertBytes: 11_425_529_856
            ),
            5
        )
        XCTAssertEqual(
            GGUFLoadPolicy.dflashDraftMaxTokens(
                blockSize: 8,
                nRsSeq: 0,
                usesGPU: true,
                spareMemoryBytes: spare,
                draftFileBytes: draftBytes,
                streamMoEExpertsFromStorage: true,
                moeCacheBytes: 3_391_600_557,
                moeExpertBytes: 18_975_277_056
            ),
            4
        )
        XCTAssertEqual(
            GGUFLoadPolicy.dflashDraftMaxTokens(
                blockSize: 8,
                nRsSeq: 0,
                usesGPU: true,
                spareMemoryBytes: draftBytes + 400_000_000,
                draftFileBytes: draftBytes,
                streamMoEExpertsFromStorage: true
            ),
            0
        )
        XCTAssertEqual(
            GGUFLoadPolicy.dflashAdaptiveRoundDraftCap(
                maxDraft: 7,
                frontier: 1024,
                isSampled: true,
                lastAcceptedDrafts: 0,
                ewmaAcceptedDrafts: 0.2,
                preferFullBlock: false
            ),
            GGUFLoadPolicy.dflashBaseDraftTokens
        )
        XCTAssertEqual(
            GGUFLoadPolicy.dflashAdaptiveRoundDraftCap(
                maxDraft: 7,
                frontier: 1024,
                isSampled: true,
                lastAcceptedDrafts: 4,
                ewmaAcceptedDrafts: 2.5,
                preferFullBlock: false
            ),
            7
        )
    }

    func test_qwen4DFlash2CatalogPresets() {
        let expected: [(id: String, baseID: String)] = [
            ("qwen4-35b-a3b-nvfp4-dflash2-gguf", "qwen4-35b-a3b-nvfp4-gguf"),
            ("qwen4-35b-a3b-nvfp4-fast-dflash2-gguf", "qwen4-35b-a3b-nvfp4-fast-gguf"),
            ("pack-of-pups-q2k-dflash2-gguf", "pack-of-pups-q2k-gguf"),
            ("qwen4-35b-a3b-iq2-dflash2-gguf", "qwen4-35b-a3b-iq2-gguf"),
            ("qwen4-35b-a3b-iq1-dflash2-gguf", "qwen4-35b-a3b-iq1-gguf"),
            ("qwen4-35b-a3b-dflash2-gguf", "qwen4-35b-a3b-gguf"),
        ]
        for pair in expected {
            guard let dflash = AssistantModelCatalog.model(forID: pair.id),
                  let base = AssistantModelCatalog.model(forID: pair.baseID) else {
                XCTFail("Missing catalog preset pair \(pair.id) / \(pair.baseID)")
                continue
            }
            XCTAssertTrue(dflash.isDFlash2)
            XCTAssertEqual(dflash.repoID, base.repoID)
            XCTAssertEqual(dflash.downloadRevision, base.downloadRevision)
            XCTAssertEqual(dflash.platformCompatibility, base.platformCompatibility)
            XCTAssertEqual(
                dflash.companionDrafter?.primaryGGUFRelativePath,
                "DFlash2/Qwen4-35B-A3B-DFlash2-Q4_K_M.gguf"
            )
            XCTAssertTrue(
                dflash.companionDrafter?.allowedGGUFRelativePaths.contains("DFlash2/Qwen4-35B-A3B-DFlash2-Q8_0.gguf") == true
            )
            XCTAssertEqual(dflash.companionDrafter?.repoID, Qwen4DFlash2Catalog.repoID)
        }

        XCTAssertEqual(
            GGUFLoadPolicy.dflashMoECacheReserveBytes(draftFileBytes: 240_358_912),
            512 * 1_024 * 1_024
        )
        XCTAssertGreaterThan(
            GGUFLoadPolicy.dflashMoECacheReserveBytes(draftFileBytes: 431_124_960),
            512 * 1_024 * 1_024
        )
        XCTAssertEqual(
            GGUFLoadPolicy.dflashMoECacheReserveBytes(draftFileBytes: 0),
            512 * 1_024 * 1_024
        )
        let metalReserve = GGUFLoadPolicy.dflashMetalRuntimeReserveBytes(draftFileBytes: 240_358_912)
        XCTAssertEqual(metalReserve, 224 * 1_024 * 1_024)
        XCTAssertEqual(
            GGUFLoadPolicy.moeCacheOverride(
                overrideGiB: 4,
                available: 6_500_000_000,
                minimumNeeded: 1_500_000_000,
                gpuWeightBytes: 3_367_420_928,
                metalBudget: 7_301_444_403,
                dflashReserve: 512 * 1_024 * 1_024,
                dflashMetalReserve: metalReserve
            ),
            7_301_444_403 - 3_367_420_928 - 250_000_000 - metalReserve
        )
    }

    func test_moeRoutingBiasLevels() {
        XCTAssertEqual(GGUFLoadPolicy.moeRoutingBias(forLevel: 0), 0.0)
        XCTAssertEqual(GGUFLoadPolicy.moeRoutingBias(forLevel: 1), 0.015)
        XCTAssertEqual(GGUFLoadPolicy.moeRoutingBias(forLevel: 2), 0.030)
        XCTAssertEqual(GGUFLoadPolicy.moeRoutingBias(forLevel: 3), 0.060)
        XCTAssertEqual(GGUFLoadPolicy.moeRoutingBias(forLevel: -1), 0.0)
        XCTAssertEqual(GGUFLoadPolicy.moeRoutingBias(forLevel: 99), 0.0)
    }
}
