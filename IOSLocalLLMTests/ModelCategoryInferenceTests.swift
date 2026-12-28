import UIKit
import XCTest
@testable import IOSLocalLLM

// MARK: - ModelCategoryInferenceTests
//
// Pins the category inference that decides whether a model is an assistant,
// a vision/VLM, a voice, or an image-generation (diffusion) model — the logic
// behind "recognize image models at download and when downloaded" and the
// per-category headers in the Models tab.

final class ModelCategoryInferenceTests: XCTestCase {
    /// Cold launch: the saved imported selection resolves before the download
    /// center lists the import (empty catalog). A GGUF whose name lacks "gguf"
    /// must still load through llama.cpp, not MLX (config.json error on device).
    func test_savedImportedGGUFWithoutGGUFInNameResolvesToLlamaCpp() throws {
        let folder = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("HFModels/local_TestImport-1B-Q6_K", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data("GGUF....".utf8).write(to: folder.appendingPathComponent("TestImport-1B-Q6_K.gguf"))

        let stored = LocalModelRegistry.assistantSelectionID(for: "local/local_TestImport-1B-Q6_K", origin: .imported)
        let descriptor = try XCTUnwrap(LocalModelRegistry.descriptor(forStoredAssistantID: stored, catalog: []))
        XCTAssertEqual(descriptor.runtime, .llamaCpp)
        XCTAssertEqual(LocalModelRegistry.inferredRuntime(forRepoID: "local/local_NoSuchFolder"), .mlx)
    }

    func test_lfm3UsesPinnedGGUFWithoutChangingDefault() throws {
        let model = try XCTUnwrap(AssistantModelCatalog.model(forID: "lfm3-1.7b-gguf"))
        XCTAssertEqual(AssistantModelCatalog.presets.first?.id, "qwen3-4b-2507")
        XCTAssertEqual(model.runtime, .llamaCpp)
        XCTAssertEqual(model.contextWindowTokens, 4_096)
        XCTAssertEqual(model.downloadRevision, "b3f2ae5d73cd3c91bf40e8ba752c648aa05dffdf")
        XCTAssertEqual(model.downloadFiles, ["LFM3-1.7B-QAD-Q4_0.gguf", "LICENSE"])
        XCTAssertTrue(model.supportsTools)
        XCTAssertTrue(model.supportsThinking)
        XCTAssertTrue(model.usesChatML)
    }

    func test_lfm3AudioAndOmniUseNonReasoningPromptsAndProjectors() throws {
        for id in ["lfm3-audio-2b-gguf", "lfm3-omni-2b-gguf"] {
            let model = try XCTUnwrap(AssistantModelCatalog.model(forID: id))
            XCTAssertTrue(model.supportsNativeAudio)
            XCTAssertTrue(model.supportsTools)
            XCTAssertFalse(model.supportsThinking)
            XCTAssertEqual(model.runtime, .llamaCpp)
            XCTAssertEqual(model.downloadFiles?.filter { $0.hasPrefix("mmproj") }.count, 1)
            let prompt = model.chatTemplate.format(messages: [ChatMessage(role: .user, content: "Hello")], enableThinking: true)
            XCTAssertTrue(prompt.hasPrefix("<|startoftext|>"))
            XCTAssertFalse(prompt.contains("<think>\n"))
            if id == "lfm3-audio-2b-gguf" {
                // The shipped Audio checkpoint has no reasoning cue at all.
                XCTAssertTrue(prompt.hasSuffix("<|im_start|>assistant\n"))
                XCTAssertFalse(prompt.contains("<think>"))
            } else {
                XCTAssertTrue(prompt.hasSuffix("<|im_start|>assistant\n<think></think>"))
            }
        }
        XCTAssertTrue(AssistantModelCatalog.model(forID: "lfm3-omni-2b-gguf")?.supportsVision == true)
        XCTAssertFalse(AssistantModelCatalog.model(forID: "lfm3-audio-2b-gguf")?.supportsVision == true)
        XCTAssertEqual(ChatTemplate.detect(for: "LiquidAI/LFM3-Audio-2B-GGUF"), .lfm3Audio)
        XCTAssertEqual(ChatTemplate.detect(for: "LiquidAI/LFM3-Omni-2B-GGUF"), .lfm3Omni)
    }

    func test_lfm3ReplaysAPIPreviousToolCallsAsNativeHistory() {
        let prompt = ChatTemplate.lfm3.format(messages: [
            ChatMessage(role: .user, content: "What is 2 + 2?"),
            ChatMessage(role: .assistant, content: "Let me check.\n\n[Previous tool calls]\ncall_id=call_1 name=calculator arguments={\"expression\":\"2+2\"}"),
            ChatMessage(role: .user, content: "[Tool result for call_id=call_1]\n4"),
            ChatMessage(role: .user, content: "Thanks"),
        ])
        XCTAssertTrue(prompt.contains(
            "<|im_start|>assistant\n<think></think>Let me check.\n\n"
            + "<tool_call>\n<function=calculator>\n"
            + "<parameter=expression>\n2+2\n</parameter>\n"
            + "</function>\n</tool_call><|im_end|>"
        ))
        XCTAssertTrue(prompt.contains(
            "<|im_start|>tool\n<tool_response>\n[Tool result for call_id=call_1]\n4\n</tool_response><|im_end|>"
        ))
        XCTAssertFalse(prompt.contains("[Previous tool calls]"))
        XCTAssertFalse(prompt.contains("call_id=call_1 name=calculator"))
    }

    func test_lfm3ClosedAssistantTurnsReplayNonReasoningCue() {        let textTemplate = ChatTemplate.lfm3
        let history = textTemplate.format(messages: [
            ChatMessage(role: .user, content: "First question"),
            ChatMessage(role: .assistant, content: "<think>hidden</think>First answer"),
            ChatMessage(role: .user, content: "Second question"),
        ])
        XCTAssertTrue(history.contains("<|im_start|>assistant\n<think></think>First answer<|im_end|>"))
        XCTAssertFalse(history.contains("hidden"))

        let audioTemplate = ChatTemplate.lfm3Audio
        let audioHistory = audioTemplate.format(messages: [
            ChatMessage(role: .user, content: "First question"),
            ChatMessage(role: .assistant, content: "First answer"),
            ChatMessage(role: .user, content: "Second question"),
        ])
        XCTAssertTrue(audioHistory.contains("<|im_start|>assistant\nFirst answer<|im_end|>"))
        XCTAssertFalse(audioHistory.contains("<think></think>First answer"))

        let omniHistory = ChatTemplate.lfm3Omni.format(messages: [
            ChatMessage(role: .user, content: "First question"),
            ChatMessage(role: .assistant, content: "First answer"),
            ChatMessage(role: .user, content: "Second question"),
        ])
        XCTAssertTrue(omniHistory.contains("<|im_start|>assistant\n<think></think>First answer<|im_end|>"))
    }

    func test_lfm3NativeToolInstructionsAndResponsesKeepTheirRoles() {
        let prompt = ChatTemplate.lfm3.format(messages: [
            ChatMessage(role: .system, content: ToolRunner.systemPromptAddendum),
            ChatMessage(role: .user, content: "What time is it?"),
            ChatMessage(role: .tool, content: "12:30"),
        ])
        XCTAssertTrue(prompt.contains("<tools>"))
        // The released template's tool_to_json key order and separators.
        XCTAssertTrue(prompt.contains(#"{"name": "calculator", "description": "Evaluate an arithmetic expression.", "parameters": "#))
        XCTAssertFalse(prompt.contains("PARAMETER_NAME"))
        XCTAssertFalse(prompt.contains("emit a fenced"))
        XCTAssertTrue(prompt.contains("<|im_start|>tool\n<tool_response>\n12:30\n</tool_response>"))
    }

    func test_lfm3ThinkingTemplateDoesNotSendQwenCommands() {
        let template = ChatTemplate.detect(for: "LiquidAI/LFM3-1.7B-GGUF")
        let messages = [ChatMessage(role: .user, content: "Hello")]
        let thinking = template.format(messages: messages, enableThinking: true)
        let direct = template.format(messages: messages, enableThinking: false)
        XCTAssertEqual(thinking, "<|startoftext|><|im_start|>user\nHello<|im_end|>\n<|im_start|>assistant\n<think>")
        XCTAssertEqual(direct, "<|startoftext|><|im_start|>user\nHello<|im_end|>\n<|im_start|>assistant\n<think></think>")
        XCTAssertFalse(thinking.contains("/think"))
        XCTAssertFalse(direct.contains("/no_think"))
        XCTAssertEqual(ChatTemplate.detect(for: "mlx-community/Qwen3-4B-4bit"), .chatML)
        XCTAssertEqual(ChatTemplate.detect(for: "mlx-community/Llama-3.2-3B-Instruct-4bit"), .llama3)
    }

    func test_lfm3VisionMarkerAndContinuationKeepOneBOS() {
        let template = ChatTemplate.lfm3
        let messages = [
            ChatMessage(role: .user, content: "<__media__>\nDescribe this image."),
            ChatMessage(role: .assistant, content: "A red"),
        ]
        let prompt = template.format(messages: messages, leaveLastAssistantOpen: true)
        XCTAssertTrue(prompt.hasPrefix("<|startoftext|><|im_start|>user\n<__media__>"))
        // The continuation replays the cue the reply was generated after.
        XCTAssertTrue(prompt.hasSuffix("<|im_start|>assistant\n<think></think>A red"))
        XCTAssertEqual(prompt.components(separatedBy: "<|startoftext|>").count, 2)
        let midReasoning = template.format(messages: [
            ChatMessage(role: .user, content: "Why?"),
            ChatMessage(role: .assistant, content: "Because"),
        ], enableThinking: true, leaveLastAssistantOpen: true)
        XCTAssertTrue(midReasoning.hasSuffix("<|im_start|>assistant\n<think>Because"))
    }

    func test_lfm3ToolStepsAfterTheUserKeepReasoningAndCue() {
        // Chat feeds tool results as user-role "TOOL RESULT:" turns; LFM3
        // renders them as tool turns, so the call step stays in the current turn.
        let chat = ChatTemplate.lfm3.format(messages: [
            ChatMessage(role: .user, content: "Weather?"),
            ChatMessage(role: .assistant, content: "plan it</think><tool_call>\n<function=web_search>\n<parameter=query>\nweather\n</parameter>\n</function>\n</tool_call>"),
            ChatMessage(role: .user, content: "TOOL RESULT: web_search\n\nSunny"),
        ], enableThinking: true)
        XCTAssertTrue(chat.contains("<|im_start|>assistant\n<think>plan it</think><tool_call>"))
        XCTAssertTrue(chat.contains("<|im_start|>tool\n<tool_response>\nTOOL RESULT: web_search"))
        XCTAssertTrue(chat.hasSuffix("<|im_start|>assistant\n<think>"))

        let voice = ChatTemplate.lfm3Omni.format(messages: [
            ChatMessage(role: .user, content: "Time?"),
            ChatMessage(role: .assistant, content: "<tool_call>\n<function=datetime>\n</function>\n</tool_call>"),
            ChatMessage(role: .tool, content: "12:30"),
        ])
        XCTAssertTrue(voice.contains("<|im_start|>assistant\n<think></think><tool_call>"))
    }

    func test_lfm3ReplaysChatToolCallBeforeItsResult() throws {
        // Chat removes the call turn from the transcript and keeps the call on the result.
        var result = ChatMessage(role: .user, content: "TOOL RESULT: web_search\n\nSunny")
        result.toolCallJSON = try XCTUnwrap(ToolCall(name: "web_search", args: ["query": "weather"]).json)
        let messages = [ChatMessage(role: .user, content: "Weather?"), result]
        XCTAssertTrue(ChatTemplate.lfm3.format(messages: messages).contains(
            "<|im_start|>user\nWeather?<|im_end|>\n"
            + "<|im_start|>assistant\n<think></think><tool_call>\n<function=web_search>\n"
            + "<parameter=query>\nweather\n</parameter>\n</function>\n</tool_call><|im_end|>\n"
            + "<|im_start|>tool\n<tool_response>\nTOOL RESULT: web_search"))
        XCTAssertFalse(ChatTemplate.chatML.format(messages: messages).contains("<tool_call>"))
        // Voice and the API keep their own call turn; never duplicate it.
        let voice = ChatTemplate.lfm3Omni.format(messages: [
            messages[0], ChatMessage(role: .assistant, content: "<tool_call>\n</tool_call>"), result,
        ])
        XCTAssertEqual(voice.components(separatedBy: "<tool_call>").count, 2)
    }

    func test_lfm3NativePromptSplitsAtCueAndKeepsMediaInUserTurn() throws {
        let template = ChatTemplate.lfm3Omni
        let afterTool = template.format(messages: [
            ChatMessage(role: .user, content: "What time is it?"),
            ChatMessage(role: .assistant, content: "<tool_call>\n<function=datetime>\n</function>\n</tool_call>"),
            ChatMessage(role: .tool, content: "12:30"),
        ])
        let split = try XCTUnwrap(LlamaCppVLM.splitLFM3Prompt(afterTool, template: template, mediaMarkers: "\n<__media__>"))
        XCTAssertEqual(split.cue, "<|im_start|>assistant\n<think></think>")
        XCTAssertTrue(split.body.contains("<|im_start|>user\nWhat time is it?\n<__media__><|im_end|>"))
        XCTAssertTrue(split.body.hasSuffix("<tool_response>\n12:30\n</tool_response><|im_end|>\n"))

        let resumed = template.format(messages: [
            ChatMessage(role: .user, content: "Tell me a story"),
            ChatMessage(role: .assistant, content: "Once upon"),
        ], leaveLastAssistantOpen: true)
        let continued = try XCTUnwrap(LlamaCppVLM.splitLFM3Prompt(resumed, template: template, mediaMarkers: ""))
        XCTAssertEqual(continued.cue, "<|im_start|>assistant\n<think></think>Once upon")
        XCTAssertTrue(continued.body.hasSuffix("Tell me a story<|im_end|>\n"))
    }

    @MainActor
    func test_lfm3CatalogDownloadsOnlyOneQuantizationAndProjector() throws {
        let catalog = ModelDownloadCenter.shared.models
        let text = try XCTUnwrap(catalog.first { $0.id == "lfm3-1.7b-gguf" })
        XCTAssertEqual(text.runtime, .llamaCpp)
        XCTAssertEqual(text.downloader?.branch, "b3f2ae5d73cd3c91bf40e8ba752c648aa05dffdf")
        XCTAssertEqual(text.downloader?.fileAllowlist, ["LFM3-1.7B-QAD-Q4_0.gguf", "LICENSE"])
        let vision = try XCTUnwrap(catalog.first { $0.id == "LiquidAI/LFM3-VL-2B-GGUF" })
        XCTAssertEqual(vision.category, .vlm)
        XCTAssertEqual(vision.runtime, .llamaCpp)
        XCTAssertEqual(vision.downloader?.branch, "7c3b4a43c9023e80bf234fec5e826a3365c8dda8")
        XCTAssertEqual(vision.downloader?.fileAllowlist, [
            "LFM3-VL-2B-QAD-Q4_0.gguf", "mmproj-LFM3-VL-2B-Q8_0.gguf", "LICENSE",
        ])
        XCTAssertTrue(vision.capabilities.contains(.vision))
    }

    @MainActor
    func test_lfm3DFlash2CatalogEntriesPinDraftersAndReuseBaseDirectories() throws {
        let catalog = ModelDownloadCenter.shared.models
        let baseText = try XCTUnwrap(catalog.first { $0.id == "lfm3-1.7b-gguf" })
        let specText = try XCTUnwrap(catalog.first { $0.id == "lfm3-1.7b-dflash2-gguf" })
        XCTAssertEqual(specText.runtime, .llamaCpp)
        XCTAssertEqual(specText.sourceRepoID, "LiquidAI/LFM3-1.7B-GGUF")
        XCTAssertEqual(specText.downloader?.destination.standardizedFileURL.path,
                       baseText.downloader?.destination.standardizedFileURL.path)
        XCTAssertNotEqual(specText.downloader?.resumeKey, baseText.downloader?.resumeKey)
        XCTAssertEqual(specText.downloader?.companionSources.count, 1)
        XCTAssertEqual(specText.downloader?.companionSources.first?.repoID, "LiquidAI/LFM3-1.7B-DFlash2-GGUF")
        XCTAssertEqual(specText.downloader?.companionSources.first?.branch, "d061c25fbbc1c516a1e0ff077e0195bf860d2277")
        XCTAssertEqual(specText.downloader?.companionSources.first?.subdirectory, "DFlash2")
        XCTAssertEqual(specText.downloader?.companionSources.first?.fileAllowlist, [
            "LFM3-1.7B-DFlash2-Q4_0.gguf", "LICENSE",
        ])

        let baseVision = try XCTUnwrap(catalog.first { $0.id == "LiquidAI/LFM3-VL-2B-GGUF" })
        let specVision = try XCTUnwrap(catalog.first { $0.id == "LiquidAI/LFM3-VL-2B-DFlash2-GGUF" })
        XCTAssertEqual(specVision.category, .vlm)
        XCTAssertEqual(specVision.runtime, .llamaCpp)
        XCTAssertNotEqual(specVision.sourceRepoID, baseVision.sourceRepoID)
        XCTAssertEqual(specVision.downloader?.repoID, "LiquidAI/LFM3-VL-2B-GGUF")
        XCTAssertEqual(specVision.downloader?.destination.standardizedFileURL.path,
                       baseVision.downloader?.destination.standardizedFileURL.path)
        XCTAssertNotEqual(specVision.downloader?.resumeKey, baseVision.downloader?.resumeKey)
        XCTAssertEqual(specVision.downloader?.companionSources.first?.repoID, "LiquidAI/LFM3-VL-2B-DFlash2-GGUF")
        XCTAssertEqual(specVision.downloader?.companionSources.first?.branch, "029d22bdaef815fd6ec44e9a6b01521b947a1729")
        XCTAssertTrue(specVision.capabilities.contains(.vision))
        XCTAssertTrue(specVision.capabilities.contains(.fast))
        XCTAssertEqual(baseVision.contextWindowTokens, 4_096)
        XCTAssertEqual(specVision.contextWindowTokens, 4_096)
        XCTAssertEqual(ModelFamily.inferID(from: specText.sourceRepoID), "lfm3")
        XCTAssertEqual(ModelFamily.displayName(forID: "lfm3"), "LFM3")
        XCTAssertEqual(ModelFamily.inferID(from: specVision.sourceRepoID), "lfm3-vl")
        XCTAssertEqual(ModelFamily.displayName(forID: "lfm3-vl"), "LFM3 VL")
        XCTAssertEqual(
            WorkspaceModelSpec.cells(model: baseVision).first { $0.label == "QUANT" }?.value,
            "Q4_0"
        )
        XCTAssertEqual(
            WorkspaceModelSpec.cells(model: specVision).first { $0.label == "QUANT" }?.value,
            "Q4_0"
        )
        XCTAssertTrue(
            LocalModelRegistry.descriptor(for: specVision, forcedRole: .assistant).supportsTools
        )

        XCTAssertTrue(try XCTUnwrap(AssistantModelCatalog.model(forID: "lfm3-1.7b-dflash2-gguf")).isDFlash2)
        XCTAssertFalse(try XCTUnwrap(AssistantModelCatalog.model(forID: "lfm3-1.7b-gguf")).isDFlash2)
        XCTAssertFalse(try XCTUnwrap(AssistantModelCatalog.model(forID: "lfm3-audio-2b-gguf")).isDFlash2)
        XCTAssertFalse(try XCTUnwrap(AssistantModelCatalog.model(forID: "lfm3-omni-2b-gguf")).isDFlash2)

        XCTAssertTrue(specText.isDFlash2)
        XCTAssertTrue(specVision.isDFlash2)
        XCTAssertFalse(baseText.isDFlash2)
        XCTAssertFalse(baseVision.isDFlash2)
        XCTAssertFalse(try XCTUnwrap(catalog.first { $0.id == "lfm3-audio-2b-gguf" }).isDFlash2)
        XCTAssertFalse(try XCTUnwrap(catalog.first { $0.id == "lfm3-omni-2b-gguf" }).isDFlash2)
        XCTAssertEqual(
            LocalModelRegistry.visionRuntime(forStoredSelectionID: "LiquidAI/LFM3-VL-2B-GGUF", catalog: catalog),
            .llamaCpp
        )
        XCTAssertEqual(
            LocalModelRegistry.visionRuntime(forStoredSelectionID: "LiquidAI/LFM3-VL-2B-DFlash2-GGUF", catalog: catalog),
            .llamaCpp
        )
        XCTAssertEqual(
            LocalModelRegistry.visionRuntime(forStoredSelectionID: "mlx-community/Qwen3-VL-2B-Instruct-4bit", catalog: catalog),
            .mlx
        )
    }

    /// Build 240 installed the Q8_0 Qwen 4 drafter; later builds download Q4_K_M.
    @MainActor
    func test_olderCompanionDrafterStillCountsAsInstalled() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("dflash2-alt-test-\(UUID().uuidString)", isDirectory: true)
        let draftDir = root.appendingPathComponent("DFlash2", isDirectory: true)
        try FileManager.default.createDirectory(at: draftDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let spec = Qwen4DFlash2Catalog.spec
        let manager = HFModelDownloadManager(
            repoID: "test/alternate-drafter-\(UUID().uuidString)",
            destination: root,
            branch: "main",
            fileAllowlist: ["base.gguf"],
            companionSources: [.init(
                repoID: spec.repoID,
                branch: spec.revision,
                fileAllowlist: spec.files,
                subdirectory: spec.subdirectory,
                alternatePaths: spec.alternateGGUFRelativePaths
            )]
        )
        let base = root.appendingPathComponent("base.gguf")
        let old = root.appendingPathComponent(try XCTUnwrap(spec.alternateGGUFRelativePaths.first))
        let current = root.appendingPathComponent(spec.primaryGGUFRelativePath)

        try Data("GGUF".utf8).write(to: old)
        manager.checkIfReady()
        XCTAssertEqual(manager.state, .idle, "the drafter alone is not an install")

        try Data("GGUF".utf8).write(to: base)
        manager.checkIfReady()
        XCTAssertEqual(manager.state, .ready)
        XCTAssertTrue(FileManager.default.fileExists(atPath: old.path))

        // Only a complete new drafter replaces the old one.
        try Data("GGUF".utf8).write(to: current)
        manager.checkIfReady()
        XCTAssertTrue(FileManager.default.fileExists(atPath: old.path))
        try Data("card".utf8).write(to: draftDir.appendingPathComponent("README.md"))
        manager.checkIfReady()
        XCTAssertEqual(manager.state, .ready)
        XCTAssertFalse(FileManager.default.fileExists(atPath: old.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: current.path))

        // Deleting the preset takes the old drafter with it, not the shared base.
        try Data("GGUF".utf8).write(to: old)
        try await manager.delete(preservingSharedPaths: ["base.gguf"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: draftDir.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: base.path))
    }

    @MainActor
    func test_hfDownloaderCompanionReadinessAndSharedDeletion() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("dflash2-dl-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let companion = HFModelDownloadManager.CompanionSource(
            repoID: "LiquidAI/LFM3-1.7B-DFlash2-GGUF",
            branch: "d061c25fbbc1c516a1e0ff077e0195bf860d2277",
            fileAllowlist: ["LFM3-1.7B-DFlash2-Q4_0.gguf", "LICENSE"],
            subdirectory: "DFlash2"
        )
        let manager = HFModelDownloadManager(
            repoID: "LiquidAI/LFM3-1.7B-GGUF",
            destination: root,
            branch: "b3f2ae5d73cd3c91bf40e8ba752c648aa05dffdf",
            fileAllowlist: ["LFM3-1.7B-QAD-Q4_0.gguf", "LICENSE"],
            companionSources: [companion]
        )

        let baseFile = root.appendingPathComponent("LFM3-1.7B-QAD-Q4_0.gguf")
        let baseLicense = root.appendingPathComponent("LICENSE")
        let draftDir = root.appendingPathComponent("DFlash2", isDirectory: true)
        let draftFile = draftDir.appendingPathComponent("LFM3-1.7B-DFlash2-Q4_0.gguf")
        let draftLicense = draftDir.appendingPathComponent("LICENSE")

        try Data("GGUF".utf8).write(to: baseFile)
        try Data("LFM".utf8).write(to: baseLicense)
        manager.checkIfReady()
        XCTAssertEqual(manager.state, .idle)

        try FileManager.default.createDirectory(at: draftDir, withIntermediateDirectories: true)
        try Data("GGUF".utf8).write(to: draftFile)
        try Data("LFM".utf8).write(to: draftLicense)
        manager.checkIfReady()
        XCTAssertEqual(manager.state, .ready)

        try await manager.delete(preservingSharedPaths: ["LFM3-1.7B-QAD-Q4_0.gguf", "LICENSE"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: baseFile.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: baseLicense.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: draftFile.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: draftLicense.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: draftDir.path))
        XCTAssertEqual(manager.state, .idle)
    }

    func test_importedGGUFVLMTailDirectoryIsRecognized() throws {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let folder = "local_LFM3-VL-import-test-\(UUID().uuidString)"
        let dir = docs.appendingPathComponent("HFModels").appendingPathComponent(folder)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let bytes = Data([0x47, 0x47, 0x55, 0x46]) + Data(repeating: 1, count: 60)
        try bytes.write(to: dir.appendingPathComponent("LFM3-VL-2B-QAD-Q4_0.gguf"))
        try bytes.write(to: dir.appendingPathComponent("mmproj-LFM3-VL-2B-Q8_0.gguf"))

        let found = LlamaCppVLMService.stagedDirectory(for: "local/\(folder)")
        XCTAssertNotNil(found)
        XCTAssertEqual(found?.lastPathComponent, folder)
        XCTAssertEqual(found?.resolvingSymlinksInPath().path, dir.resolvingSymlinksInPath().path)
    }

    @MainActor
    func test_curatedAssistantDoesNotTreatAnotherGGUFVariantAsInstalled() throws {
        let folder = "curated-gguf-test-\(UUID().uuidString)"
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let dir = docs.appendingPathComponent("LLMModels").appendingPathComponent(folder)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let magic = Data("GGUF".utf8)
        try magic.write(to: dir.appendingPathComponent("another-Q4_K_M.gguf"))
        var model = AssistantModel(
            id: folder, repoID: "test/\(folder)", displayName: "Test", subtitle: "",
            approxRAMBytes: 1, tags: [], contextWindowTokens: 4096,
            downloadFiles: ["selected-Q2_0.gguf"], runtime: .llamaCpp
        )
        XCTAssertNil(CodingAssistantService.preStagedDirectory(for: model))
        XCTAssertFalse(CodingAssistantService.isInstalled(model))
        try magic.write(to: dir.appendingPathComponent("selected-Q2_0.gguf"))
        XCTAssertEqual(CodingAssistantService.preStagedDirectory(for: model)?.lastPathComponent, folder)
        XCTAssertTrue(CodingAssistantService.isInstalled(model))
        model.downloadFiles = nil
        try FileManager.default.removeItem(at: dir.appendingPathComponent("selected-Q2_0.gguf"))
        XCTAssertTrue(CodingAssistantService.isInstalled(model), "Generic imports still accept their valid GGUF")
    }

    func test_explicitConversationSwitchPreservesItsLoadTarget() {
        let savedDefault = AssistantModel(
            id: "downloaded:MercuriusDream/Nanbeige4.2-3B-mlx-4bit",
            repoID: "MercuriusDream/Nanbeige4.2-3B-mlx-4bit",
            displayName: "Nanbeige 3B",
            subtitle: "4-bit",
            approxRAMBytes: 3_000_000_000,
            tags: [],
            contextWindowTokens: 4_096
        )
        let conversationSelection = AssistantModel(
            id: "downloaded:Jackrong/MLX-Qwen3.5-9B-Claude-4.6-Opus-Reasoning-Distilled-4bit",
            repoID: "Jackrong/MLX-Qwen3.5-9B-Claude-4.6-Opus-Reasoning-Distilled-4bit",
            displayName: "Qwen3.5 9B",
            subtitle: "4-bit",
            approxRAMBytes: 6_500_000_000,
            tags: [],
            contextWindowTokens: 4_096
        )

        let resolved = CodingAssistantService.loadTarget(
            activeModel: conversationSelection,
            savedDefault: savedDefault,
            reselectFromSettings: false
        )

        XCTAssertEqual(resolved.id, conversationSelection.id)
        XCTAssertNotEqual(resolved.id, savedDefault.id)
    }

    func test_normalLoadStillUsesSavedDefault() {
        let savedDefault = AssistantModel(
            id: "downloaded:MercuriusDream/Nanbeige4.2-3B-mlx-4bit",
            repoID: "MercuriusDream/Nanbeige4.2-3B-mlx-4bit",
            displayName: "Nanbeige 3B",
            subtitle: "4-bit",
            approxRAMBytes: 3_000_000_000,
            tags: [],
            contextWindowTokens: 4_096
        )
        let currentSelection = AssistantModel(
            id: "downloaded:Jackrong/MLX-Qwen3.5-9B-Claude-4.6-Opus-Reasoning-Distilled-4bit",
            repoID: "Jackrong/MLX-Qwen3.5-9B-Claude-4.6-Opus-Reasoning-Distilled-4bit",
            displayName: "Qwen3.5 9B",
            subtitle: "4-bit",
            approxRAMBytes: 6_500_000_000,
            tags: [],
            contextWindowTokens: 4_096
        )

        let resolved = CodingAssistantService.loadTarget(
            activeModel: currentSelection,
            savedDefault: savedDefault,
            reselectFromSettings: true
        )

        XCTAssertEqual(resolved.id, savedDefault.id)
    }

    @MainActor
    func test_installedRegistryModelIsReconciledIntoModelsTabSource() throws {
        let repoID = "Jackrong/test-\(UUID().uuidString)"
        let directory = ModelStoragePaths.modelRoots[1]
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true
        )
        defer {
            try? FileManager.default.removeItem(at: directory)
            ModelDownloadCenter.shared.unregisterCustom(repoID: repoID)
        }
        try Data(#"{"architectures":["Qwen3ForCausalLM"]}"#.utf8)
            .write(to: directory.appendingPathComponent("config.json"))
        try Data(#"{"model_max_length":4096}"#.utf8)
            .write(to: directory.appendingPathComponent("tokenizer_config.json"))
        try Data([0x01])
            .write(to: directory.appendingPathComponent("model.safetensors"))

        let record = try XCTUnwrap(
            InstalledModelRegistry.validateDirectory(directory, repoID: repoID)
        )
        XCTAssertTrue(record.validationState.isActivatable)

        ModelDownloadCenter.shared.reconcileInstalledRegistry(records: [record])

        let installed = ModelDownloadCenter.shared.models.first {
            $0.sourceRepoID.caseInsensitiveCompare(repoID) == .orderedSame
        }
        XCTAssertNotNil(installed)
        XCTAssertTrue(installed?.isReady == true)
        XCTAssertEqual(installed?.category, .assistant)
    }

    @MainActor
    func test_installedRegistryAcceptsStandaloneGGUFWithoutConfigJSON() throws {
        // A GGUF text model embeds its tokenizer and metadata, so it ships
        // WITHOUT config.json / tokenizer.json. The installed registry must
        // admit it as a llamaCpp activatable model; otherwise the model shows
        // as ready in the catalog but the conversation picker (registry-backed)
        // reports "download model first".
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true
        )
        defer {
            try? FileManager.default.removeItem(at: directory)
        }
        // Minimal GGUF: the 4 magic bytes are all LocalModelFileValidator
        // checks to confirm a file is a real GGUF.
        try Data([0x47, 0x47, 0x55, 0x46])
            .write(to: directory.appendingPathComponent("model.Q4_K_M.gguf"))

        let record = try XCTUnwrap(
            InstalledModelRegistry.validateDirectory(directory, repoID: "local/Qwen3-4B-Q4")
        )
        XCTAssertEqual(record.engine, .llamaCpp)
        XCTAssertTrue(record.validationState.isActivatable)
    }


    private func cat(_ repo: String, pipeline: String? = nil, tags: [String] = []) -> DownloadableModel.Category {
        LocalModelRegistry.category(repoID: repo, pipelineTag: pipeline, tags: tags)
    }

    // MARK: Pipeline tags are authoritative

    func test_textToImagePipeline_isImageGen() {
        XCTAssertEqual(cat("some/repo", pipeline: "text-to-image"), .imageGen)
        XCTAssertEqual(cat("some/repo", pipeline: "image-to-image"), .imageGen)
        XCTAssertEqual(cat("some/repo", pipeline: "unconditional-image-generation"), .imageGen)
    }

    func test_visionPipeline_isVLM() {
        XCTAssertEqual(cat("some/repo", pipeline: "image-text-to-text"), .vlm)
        XCTAssertEqual(cat("some/repo", pipeline: "image-to-text"), .vlm)
        XCTAssertEqual(cat("some/repo", pipeline: "visual-question-answering"), .vlm)
    }

    func test_speechPipeline_isVoice() {
        XCTAssertEqual(cat("some/repo", pipeline: "text-to-speech"), .voice)
        XCTAssertEqual(cat("some/repo", pipeline: "automatic-speech-recognition"), .voice)
    }

    // MARK: Keyword / tag fallback when pipeline is missing

    func test_diffusionKeywords_isImageGen() {
        XCTAssertEqual(cat("stabilityai/stable-diffusion-2-1-base"), .imageGen)
        XCTAssertEqual(cat("stabilityai/sdxl-turbo"), .imageGen)
        XCTAssertEqual(cat("black-forest-labs/FLUX.1-schnell"), .imageGen)
    }

    func test_diffusersTag_isImageGen() {
        XCTAssertEqual(cat("anyorg/anymodel", tags: ["diffusers"]), .imageGen)
    }

    func test_visionKeywords_isVLM() {
        XCTAssertEqual(cat("Qwen/Qwen2.5-VL-3B-Instruct"), .vlm)
        XCTAssertEqual(cat("HuggingFaceTB/SmolVLM-Instruct"), .vlm)
    }

    func test_voiceKeywords_isVoice() {
        XCTAssertEqual(cat("openai/whisper-base"), .voice)
        XCTAssertEqual(cat("KittenML/kitten-tts"), .voice)
    }

    func test_plainLLM_isAssistant() {
        XCTAssertEqual(cat("Qwen/Qwen2.5-Coder-1.5B-Instruct"), .assistant)
        XCTAssertEqual(cat("meta-llama/Llama-3.2-1B-Instruct"), .assistant)
    }

    // MARK: Image-gen must not be misread as a vision (VLM) model

    func test_imageGenDoesNotCollideWithVision() {
        // A diffusion repo must land in imageGen, never vlm — the bug this fixes.
        XCTAssertNotEqual(cat("stabilityai/stable-diffusion-2-1-base"), .vlm)
        XCTAssertNotEqual(cat("stabilityai/stable-diffusion-2-1-base"), .assistant)
    }

    // MARK: Role mapping stays consistent

    func test_roleMapping() {
        XCTAssertEqual(LocalModelRegistry.role(for: .assistant), .assistant)
        XCTAssertEqual(LocalModelRegistry.role(for: .vlm), .vision)
        XCTAssertEqual(LocalModelRegistry.role(for: .voice), .voice)
        XCTAssertEqual(LocalModelRegistry.role(for: .imageGen), .image)
    }

    // MARK: - Capability inference (Tools / Coder / Fast / Multilingual pills)

    func test_inferred_supportsTools_addsToolsPill() {
        let caps = ModelCapability.inferred(repoID: "mlx-community/Qwen3-4B-4bit",
                                            supportsTools: true)
        XCTAssertTrue(caps.contains(.tools))
    }

    func test_inferred_withoutTools_omitsToolsPill() {
        let caps = ModelCapability.inferred(repoID: "mlx-community/Llama-3.2-1B-Instruct-4bit",
                                            supportsTools: false)
        XCTAssertFalse(caps.contains(.tools))
    }

    func test_inferred_coderRepo_addsCoderPill() {
        let caps = ModelCapability.inferred(repoID: "mlx-community/Qwen2.5-Coder-1.5B-Instruct-4bit")
        XCTAssertTrue(caps.contains(.coder))
    }

    func test_inferred_codeTag_addsCoderPill() {
        let caps = ModelCapability.inferred(repoID: "some/model", tags: ["code"])
        XCTAssertTrue(caps.contains(.coder))
    }

    func test_inferred_fastTag_addsFastPill() {
        XCTAssertTrue(ModelCapability.inferred(repoID: "some/model", tags: ["fast"]).contains(.fast))
        XCTAssertTrue(ModelCapability.inferred(repoID: "some/model", tags: ["light"]).contains(.fast))
    }

    func test_inferred_multilingualFamilies() {
        XCTAssertTrue(ModelCapability.inferred(repoID: "Qwen/Qwen3-4B").contains(.multilingual))
        XCTAssertTrue(ModelCapability.inferred(repoID: "prism-ml/Bonsai-27B-mlx-1bit").contains(.multilingual))
        XCTAssertTrue(ModelCapability.inferred(repoID: "google/gemma-2-2b-it").contains(.multilingual))
    }

    func test_bonsaiCatalog_containsAllPublishedMLXVariants() {
        let bonsai = AssistantModelCatalog.presets.filter { $0.repoID.lowercased().contains("bonsai") }
        XCTAssertEqual(bonsai.count, 9)
        XCTAssertEqual(Set(bonsai.map(\.id)), [
            "bonsai-2.5-27b-ternary-gguf",
            "bonsai-27b-1bit", "bonsai-27b-ternary",
            "bonsai-8b-1bit", "bonsai-8b-ternary",
            "bonsai-4b-1bit", "bonsai-4b-ternary",
            "bonsai-1.7b-1bit", "bonsai-1.7b-ternary",
        ])
        XCTAssertTrue(bonsai.allSatisfy { $0.downloadSizeBytes != nil })
        XCTAssertTrue(bonsai.allSatisfy { $0.supportsThinking })
    }

    func test_ternaryBonsai25_isAHighMemoryPTQ1_0Preset() throws {
        let model = try XCTUnwrap(AssistantModelCatalog.model(forID: "bonsai-2.5-27b-ternary-gguf"))
        XCTAssertEqual(model.runtime, .llamaCpp)
        XCTAssertEqual(model.platformCompatibility, .highMemoryMobileAndMac)
        XCTAssertEqual(model.downloadRevision, "f71afa90d5f8f07f0518b6105eaf9b50e2c6d210")
        // PTQ1_0 (6.0 GB) needs Patches/llama.cpp-ptq1_0.patch; Q2_0 (7.7 GB) misses the iPhone Metal budget.
        XCTAssertEqual(model.downloadFiles, ["Ternary-Bonsai-2.5-27B-PTQ1_0.gguf", "LICENSE", "NOTICE.txt"])
        XCTAssertEqual(model.downloadSizeBytes, 5_993_834_848)
        XCTAssertFalse(model.supportsVision)
        XCTAssertTrue(model.supportsThinking)
        XCTAssertTrue(model.supportsTools)
        XCTAssertEqual(ChatTemplate.detect(for: model.repoID), .qwen35)
    }

    func test_ornithIsAFirstClassHighMemoryAssistantPreset() throws {
        let ornith = try XCTUnwrap(
            AssistantModelCatalog.model(forID: "ornith-1.0-9b-4bit")
        )
        XCTAssertEqual(ornith.repoID, "mlx-community/Ornith-1.0-9B-4bit")
        XCTAssertEqual(ornith.platformCompatibility, .highMemoryMobileAndMac)
        XCTAssertEqual(ornith.contextWindowTokens, 4_096)
        XCTAssertLessThanOrEqual(
            ornith.approxRAMBytes + MemoryAdvisor.loadHeadroomReserve,
            MemoryAdvisor.maximumHighMemoryIPhoneProcessCeiling
        )
    }

    func test_bonsaiMetadata_resolvesVendorFamilyAndTemplates() {
        XCTAssertEqual(ModelVendor.infer(from: "prism-ml/Bonsai-27B-mlx-1bit"), .prism)
        XCTAssertEqual(ModelFamily.inferID(from: "prism-ml/Ternary-Bonsai-8B-mlx-2bit"), "bonsai")
        XCTAssertEqual(ModelFamily.displayName(forID: "bonsai"), "Bonsai")
        XCTAssertEqual(ChatTemplate.detect(for: "prism-ml/Bonsai-27B-mlx-1bit").format, "qwen35")
        XCTAssertEqual(ChatTemplate.detect(for: "prism-ml/Bonsai-4B-mlx-1bit").format, "chatml")
    }

    func test_qwen4CompactIQ1PresetSupportsHighMemoryMobileAndMac() throws {
        let model = try XCTUnwrap(AssistantModelCatalog.model(forID: "qwen4-35b-a3b-iq1-gguf"))
        XCTAssertEqual(AssistantModelCatalog.presets.first?.id, "qwen3-4b-2507")
        XCTAssertEqual(model.repoID, "unsloth/Qwen4-35B-A3B-GGUF")
        XCTAssertEqual(model.runtime, .llamaCpp)
        XCTAssertEqual(model.platformCompatibility, .highMemoryMobileAndMac)
        XCTAssertEqual(model.contextWindowTokens, 32_768)
        XCTAssertEqual(model.downloadRevision, "85a51187d937d87d799be9a10fa30732ee31432c")
        XCTAssertEqual(model.downloadFiles, [
            "UD-IQ1_S/Qwen4-35B-A3B-UD-IQ1_S-00001-of-00002.gguf",
            "UD-IQ1_S/Qwen4-35B-A3B-UD-IQ1_S-00002-of-00002.gguf",
            "LICENSE",
        ])
        XCTAssertEqual(model.downloadSizeBytes, 21_272_346_168)
        XCTAssertTrue(model.supportsThinking)
        XCTAssertTrue(model.supportsTools)
        XCTAssertTrue(model.usesChatML)
        XCTAssertEqual(ModelFamily.inferID(from: model.repoID), "qwen4")
    }

    func test_qwen4PresetUsesPinnedSplitGGUFWithoutChangingDefault() throws {
        let model = try XCTUnwrap(AssistantModelCatalog.model(forID: "qwen4-35b-a3b-gguf"))
        XCTAssertEqual(AssistantModelCatalog.presets.first?.id, "qwen3-4b-2507")
        XCTAssertEqual(model.repoID, "ggml-org/Qwen4-35B-A3B-GGUF")
        XCTAssertEqual(model.runtime, .llamaCpp)
        XCTAssertEqual(model.platformCompatibility, .macOnly)
        XCTAssertEqual(model.contextWindowTokens, 32_768)
        XCTAssertEqual(model.downloadRevision, "d41263c4956a3c8eaec6b6f3b7139b0f82fb7f2e")
        XCTAssertEqual(model.downloadFiles, [
            "Qwen4-35B-A3B-Q4_K_M-00001-of-00003.gguf",
            "Qwen4-35B-A3B-Q4_K_M-00002-of-00003.gguf",
            "Qwen4-35B-A3B-Q4_K_M-00003-of-00003.gguf",
        ])
        XCTAssertEqual(model.downloadSizeBytes, 32_897_838_496)
        XCTAssertTrue(model.supportsThinking)
        XCTAssertTrue(model.supportsTools)
        XCTAssertTrue(model.usesChatML)
        XCTAssertEqual(ModelFamily.inferID(from: model.repoID), "qwen4")
        XCTAssertEqual(ModelFamily.displayName(forID: "qwen4"), "Qwen 4")
    }

    func test_qwen4ChatTemplateUsesCompactThinkAndToolRole() {
        let template = ChatTemplate.detect(for: "ggml-org/Qwen4-35B-A3B-GGUF")
        XCTAssertEqual(template, .qwen4)
        XCTAssertEqual(ChatTemplate.detect(for: "Qwen/Qwen4-35B-A3B"), .qwen4)
        XCTAssertEqual(ChatTemplate.detect(for: "mlx-community/Qwen3-4B-4bit"), .chatML)

        let noThink = template.format(
            messages: [ChatMessage(role: .user, content: "Hi")],
            enableThinking: false
        )
        XCTAssertTrue(noThink.hasPrefix("<|im_start|>system\nReasoning effort is set to off.<|im_end|>\n"))
        XCTAssertTrue(noThink.hasSuffix("<|im_start|>assistant\n<think></think>"))
        XCTAssertFalse(noThink.contains("/no_think"))

        let withThink = template.format(
            messages: [
                ChatMessage(role: .user, content: "First"),
                ChatMessage(role: .assistant, content: "<think>old</think>Done"),
                ChatMessage(role: .user, content: "Second"),
                ChatMessage(role: .tool, content: "42"),
            ],
            enableThinking: true
        )
        XCTAssertTrue(withThink.contains("<|im_start|>assistant\n<think></think>Done<|im_end|>\n"))
        XCTAssertFalse(withThink.contains("old"))
        XCTAssertTrue(withThink.contains("<|im_start|>tool\n42\n<|im_end|>\n"))
        XCTAssertTrue(withThink.hasSuffix("<|im_start|>assistant\n<think>"))
        XCTAssertTrue(withThink.hasPrefix("<|im_start|>system\nReasoning effort is set to high.<|im_end|>\n"))
    }

    func test_qwen4CompatibilityBlocksMLXAndRecognizesGGUF() {
        let mlxQwen4 = HFModelSummary(json: [
            "id": "mlx-community/Qwen4-35B-A3B-4bit",
            "pipeline_tag": "image-text-to-text",
            "tags": ["mlx", "safetensors", "qwen4_moe", "image-text-to-text"],
            "downloads": 1000,
            "likes": 10,
        ])
        if case .blocked(let reason) = OnDeviceCompatibility.verdict(for: mlxQwen4) {
            XCTAssertTrue(reason.lowercased().contains("gguf"))
        } else {
            XCTFail("MLX Qwen 4 should be blocked until mlx-swift-lm supports qwen4_moe")
        }

        XCTAssertEqual(
            OnDeviceCompatibility.recognizedFamily(repoID: "ggml-org/Qwen4-35B-A3B-GGUF", kind: .text),
            "qwen4"
        )
        XCTAssertEqual(
            OnDeviceCompatibility.recognizedFamily(repoID: "ggml-org/Qwen4-35B-A3B-GGUF", kind: .vlm),
            "qwen4"
        )
        XCTAssertEqual(
            OnDeviceCompatibility.recognizedFamily(repoID: "unsloth/Qwen4-35B-A3B-GGUF", kind: .text),
            "qwen4"
        )
    }

    func test_minicpm5PresetUsesPinnedGGUFWithoutChangingDefault() throws {
        let model = try XCTUnwrap(AssistantModelCatalog.model(forID: "minicpm5-15b-a2.5b-gguf"))
        XCTAssertEqual(AssistantModelCatalog.presets.first?.id, "qwen3-4b-2507")
        XCTAssertEqual(model.repoID, "openbmb/MiniCPM5-15B-A2.5B-GGUF")
        XCTAssertEqual(model.runtime, .llamaCpp)
        XCTAssertEqual(model.platformCompatibility, .highMemoryMobileAndMac)
        XCTAssertEqual(model.contextWindowTokens, 32_768)
        XCTAssertEqual(model.downloadRevision, "9f0e57b2c67d789c4d746ea10090653fa37886c9")
        XCTAssertEqual(model.downloadFiles, ["MiniCPM5-15B-A2.5B-Q4_K_M.gguf"])
        XCTAssertEqual(model.downloadSizeBytes, 9_115_883_936)
        XCTAssertTrue(model.supportsThinking)
        XCTAssertTrue(model.supportsTools)
        XCTAssertTrue(model.usesChatML)
        XCTAssertEqual(ModelFamily.inferID(from: model.repoID), "minicpm5")
        XCTAssertEqual(ModelFamily.displayName(forID: "minicpm5"), "MiniCPM 5")
    }

    func test_minicpm5ChatTemplateUsesThinkAndToolResponse() {
        let template = ChatTemplate.detect(for: "openbmb/MiniCPM5-15B-A2.5B-GGUF")
        XCTAssertEqual(template, .minicpm5)
        XCTAssertEqual(ChatTemplate.detect(for: "bartowski/MiniCPM5-15B-A2.5B-GGUF"), .minicpm5)
        XCTAssertEqual(ChatTemplate.detect(for: "mlx-community/Qwen3-4B-4bit"), .chatML)

        let noThink = template.format(
            messages: [ChatMessage(role: .user, content: "Hi")],
            enableThinking: false
        )
        XCTAssertTrue(noThink.hasSuffix("<|im_start|>assistant\n<think>\n\n</think>\n\n"))
        XCTAssertFalse(noThink.hasPrefix("<s>"))

        let withThink = template.format(
            messages: [
                ChatMessage(role: .user, content: "First"),
                ChatMessage(role: .assistant, content: "<think>\nold\n</think>\n\nDone"),
                ChatMessage(role: .user, content: "Second"),
                ChatMessage(role: .tool, content: "42"),
            ],
            enableThinking: true
        )
        XCTAssertTrue(withThink.contains("<|im_start|>assistant\n<think>\n\n</think>\n\nDone<|im_end|>\n"))
        XCTAssertFalse(withThink.contains("old"))
        XCTAssertTrue(withThink.contains("<|im_start|>user\n<tool_response>\n42\n</tool_response><|im_end|>\n"))
        XCTAssertTrue(withThink.hasSuffix("<|im_start|>assistant\n<think>\n"))
    }

    func test_minicpm5CompatibilityBlocksMLXRecognizesGGUFAndSkipsCompanionFiles() {
        let mlxMiniCPM5 = HFModelSummary(json: [
            "id": "openbmb/MiniCPM5-15B-A2.5B-MLX",
            "pipeline_tag": "text-generation",
            "tags": ["mlx", "safetensors", "minicpm5_moe", "text-generation"],
            "downloads": 1000,
            "likes": 10,
        ])
        if case .blocked(let reason) = OnDeviceCompatibility.verdict(for: mlxMiniCPM5) {
            XCTAssertTrue(reason.lowercased().contains("gguf"))
        } else {
            XCTFail("MLX MiniCPM 5 should be blocked until mlx-swift-lm supports minicpm5_moe")
        }

        XCTAssertEqual(
            OnDeviceCompatibility.recognizedFamily(repoID: "openbmb/MiniCPM5-15B-A2.5B-GGUF", kind: .text),
            "minicpm5"
        )
        XCTAssertEqual(
            OnDeviceCompatibility.recognizedFamily(repoID: "bartowski/MiniCPM5-15B-A2.5B-GGUF", kind: .text),
            "minicpm5"
        )
        XCTAssertTrue(LocalModelFileValidator.isAuxiliaryGGUFName("MiniCPM5-15B-A2.5B-DSpark.gguf"))
        XCTAssertTrue(LocalModelFileValidator.isAuxiliaryGGUFName("MiniCPM5-15B-A2.5B-imatrix.gguf"))
        XCTAssertFalse(LocalModelFileValidator.isAuxiliaryGGUFName("MiniCPM5-15B-A2.5B-Q4_K_M.gguf"))
    }

    func test_chatTemplateReadsThinkingSwitchInspectsOnDiskTemplates() throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent("thinking-switch-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: base) }

        let emptyDir = base.appendingPathComponent("gguf-only")
        try fm.createDirectory(at: emptyDir, withIntermediateDirectories: true)
        XCTAssertNil(ChatTemplate.readsThinkingSwitch(in: emptyDir))

        let switchableDir = base.appendingPathComponent("switchable")
        try fm.createDirectory(at: switchableDir, withIntermediateDirectories: true)
        try "{%- if enable_thinking is defined %}<think>{% endif %}".write(
            to: switchableDir.appendingPathComponent("chat_template.jinja"),
            atomically: true,
            encoding: .utf8
        )
        XCTAssertEqual(ChatTemplate.readsThinkingSwitch(in: switchableDir), true)

        let fixedDir = base.appendingPathComponent("fixed")
        try fm.createDirectory(at: fixedDir, withIntermediateDirectories: true)
        let jsonData = try JSONSerialization.data(withJSONObject: [
            "chat_template": "{% for m in messages %}{{ m.content }}{% endfor %}"
        ])
        try jsonData.write(to: fixedDir.appendingPathComponent("tokenizer_config.json"))
        XCTAssertEqual(ChatTemplate.readsThinkingSwitch(in: fixedDir), false)

        // Imported GGUF models like Ternary-Bonsai-2.5-27B must expose the
        // reasoning switch even when selected as `imported:local/...`.
        let importedBonsai = AssistantModel(
            id: "imported:local/local_Ternary-Bonsai-2.5-27B-PTQ1_0",
            repoID: "local/local_Ternary-Bonsai-2.5-27B-PTQ1_0",
            displayName: "Ternary-Bonsai-2.5-27B-PTQ1_0",
            subtitle: "GGUF",
            approxRAMBytes: 6_000_000_000,
            tags: ["gguf"],
            contextWindowTokens: 4_096,
            capabilities: [],
            supportsTools: true,
            runtime: .llamaCpp
        )
        XCTAssertTrue(CodingAssistantService.thinkingSwitch(for: importedBonsai))
        let instruct2507 = try XCTUnwrap(AssistantModelCatalog.model(forID: "qwen3-4b-2507"))
        XCTAssertFalse(CodingAssistantService.thinkingSwitch(for: instruct2507))
    }

    func test_chatTemplateUsesModelContextWithoutExposingItAsDisplayText() {
        let message = ChatMessage(
            role: .user,
            content: "Summarize this.",
            modelContent: "[FILE]\nSource text\nSummarize this."
        )

        let prompt = ChatTemplate.chatML.format(messages: [message])

        XCTAssertTrue(prompt.contains("[FILE]\nSource text\nSummarize this."))
        XCTAssertEqual(message.content, "Summarize this.")
    }

    func test_gemmaTemplate_foldsSystemIntoFirstUserTurnOnce() {
        let messages = [
            ChatMessage(role: .system, content: "Be brief."),
            ChatMessage(role: .user, content: "Hello"),
        ]
        let prompt = ChatTemplate.gemma.format(messages: messages)
        XCTAssertTrue(prompt.contains("<start_of_turn>user\nBe brief.\n\nHello<end_of_turn>"))
        XCTAssertEqual(prompt.components(separatedBy: "Be brief.").count - 1, 1)
        XCTAssertFalse(prompt.contains("System: Be brief."))
        XCTAssertTrue(prompt.hasSuffix("<start_of_turn>model\n"))
    }

    func test_chatMLTemplate_keepsDedicatedSystemTurn() {
        let messages = [
            ChatMessage(role: .system, content: "Be brief."),
            ChatMessage(role: .user, content: "Hello"),
        ]
        let prompt = ChatTemplate.chatML.format(messages: messages)
        XCTAssertTrue(prompt.contains("<|im_start|>system\nBe brief.<|im_end|>"))
        XCTAssertTrue(prompt.contains("<|im_start|>user\nHello<|im_end|>"))
        XCTAssertFalse(prompt.contains("Be brief.\n\nHello"))
    }

    func test_chatMLTemplate_leaveLastAssistantOpen_skipsGenerationCue() {
        let messages = [
            ChatMessage(role: .user, content: "Write a story"),
            ChatMessage(role: .assistant, content: "Once upon a time"),
        ]
        let open = ChatTemplate.chatML.format(
            messages: messages,
            leaveLastAssistantOpen: true
        )
        XCTAssertEqual(open, "<|im_start|>user\nWrite a story<|im_end|>\n<|im_start|>assistant\nOnce upon a time")
        let closed = ChatTemplate.chatML.format(messages: messages)
        XCTAssertTrue(closed.contains("<|im_end|>\n<|im_start|>assistant\n /no_think"))
    }

    func test_assistantOutputSanitizer_removesKnownQwenBoundaryLeaks() {
        XCTAssertEqual(
            AssistantOutputSanitizer.clean("\nassistant: off.\n\n### Result\n**Done**"),
            "### Result\n**Done**"
        )
        XCTAssertEqual(
            AssistantOutputSanitizer.clean(".\n\nThis is the answer."),
            "This is the answer."
        )
    }

    func test_assistantOutputSanitizer_preservesNormalAnswerText() {
        let answer = "Assistant: configure the setting to off.\n\nThen retry."
        XCTAssertEqual(AssistantOutputSanitizer.clean(answer), answer)
    }

    func test_assistantMarkdown_preservesSingleLineBreaks() {
        let source = AssistantOutputSanitizer.preservingLineBreaksForMarkdown(
            "Whether it's:\nSolving a problem\nCalculations\n\nDone"
        )
        XCTAssertEqual(
            source,
            "Whether it's:  \nSolving a problem  \nCalculations\n\nDone"
        )

        let rendered = try? AttributedString(
            markdown: source,
            options: .init(interpretedSyntax: .full)
        )
        XCTAssertTrue(
            String(rendered?.characters ?? AttributedString().characters)
                .hasPrefix("Whether it's:\nSolving a problem\nCalculations")
        )
    }

    func test_assistantMarkdown_repairsRunTogetherProseBoundaries() {
        let source = AssistantOutputSanitizer.preservingLineBreaksForMarkdown(
            "Please provide:Your name (full name)Any other detail.Ask again"
        )

        XCTAssertEqual(
            source,
            "Please provide:  \nYour name (full name)  \nAny other detail.\n\nAsk again"
        )
    }

    func test_assistantMarkdown_repairsRunTogetherHeadingsFromLocalModels() {
        let source = AssistantOutputSanitizer.preservingLineBreaksForMarkdown(
            "Document Title: OpusJakePurpose: A workflowDraft Removals — instructionsSubmit Them For MeKeep Me Gone"
        )

        XCTAssertEqual(
            source,
            "Document Title: OpusJake  \nPurpose: A workflow  \nDraft Removals — instructions  \nSubmit Them For Me  \nKeep Me Gone"
        )
    }

    func test_assistantMarkdown_repairsImageDescriptionLabels() {
        let source = AssistantOutputSanitizer.preservingLineBreaksForMarkdown(
            "Image DescriptionThis appears to be a listing.What's Visible:Product: Apple Mac Studio M4 MaxModel number: MU963Chip: 14-core CPU / 32-core GPUMemory: 36GB RAMStorage: 512GB SSDPricing:Original price: EGP 320,600Current price: EGP 153,950 (52% off)Stock Status: 1 item in stockWebsite Elements:Instagram iconNavigation menu: Home.Note: No reviews yet.——The image shows an online store."
        )

        XCTAssertFalse(source.contains("DescriptionThis"))
        XCTAssertFalse(source.contains("MaxModel"))
        XCTAssertFalse(source.contains("MU963Chip"))
        XCTAssertFalse(source.contains("GPUMemory"))
        XCTAssertFalse(source.contains("RAMStorage"))
        XCTAssertFalse(source.contains("SSDPricing"))
        XCTAssertFalse(source.contains("stockWebsite"))
        XCTAssertTrue(source.contains("Description  \nThis"))
        XCTAssertTrue(source.contains("RAM  \nStorage"))
        XCTAssertTrue(source.contains("yet.\n\n—The image"))
    }

    /// Regression: `Text` drops Markdown block structure, so headings,
    /// paragraphs and list items ran together ("Trench WarfareWhat it was").
    func test_assistantMarkdownBlocks_keepHeadingsParagraphsAndListsApart() {
        let blocks = AssistantMarkdownBlocks.parse(
            AssistantOutputSanitizer.preservingLineBreaksForMarkdown(
                "## Trench Warfare\n### What it was\nIt was the main style.\n\n### How it worked\n- **Trenches**: Long channels.\n- **Barbed wire**: Fences.\n\n1. First\n2. Second\n   - nested"
            )
        )
        XCTAssertEqual(blocks.map(\.kind), [
            .header(2), .header(3), .paragraph, .header(3),
            .listItem(ordered: false, ordinal: 1, depth: 1),
            .listItem(ordered: false, ordinal: 2, depth: 1),
            .listItem(ordered: true, ordinal: 1, depth: 1),
            .listItem(ordered: true, ordinal: 2, depth: 1),
            .listItem(ordered: false, ordinal: 1, depth: 2),
        ])
        XCTAssertEqual(blocks.map { String($0.text.characters) }, [
            "Trench Warfare", "What it was", "It was the main style.", "How it worked",
            "Trenches: Long channels.", "Barbed wire: Fences.", "First", "Second", "nested",
        ])
    }

    func test_assistantMarkdownBlocks_keepSoftBreaksAndTableRows() {
        let plain = AssistantMarkdownBlocks.parse(
            AssistantOutputSanitizer.preservingLineBreaksForMarkdown("One.\nTwo.\n\nThree.")
        )
        XCTAssertEqual(plain.map { String($0.text.characters) }, ["One.\nTwo.", "Three."])

        let table = AssistantMarkdownBlocks.parse("| Name | Year |\n|---|---|\n| Verdun | 1916 |")
        XCTAssertEqual(table.map { String($0.text.characters) }, ["Name  |  Year", "Verdun  |  1916"])
    }

    func test_imageGroundingSanitizer_removesCrossModelControlTokens() {
        let raw = """
        <|im_start|>assistant
        Assistant: The image shows a magnetic phone holder.<end_of_utterance>
        It includes a product listing.<|im_end|>
        """

        XCTAssertEqual(
            ImageGroundingSanitizer.clean(raw),
            "The image shows a magnetic phone holder.\nIt includes a product listing."
        )
    }

    func test_bonsai27_isTheOnlyDualTextAndVisionBonsaiFamily() throws {
        let binary27 = try XCTUnwrap(AssistantModelCatalog.model(forID: "bonsai-27b-1bit"))
        let ternary27 = try XCTUnwrap(AssistantModelCatalog.model(forID: "bonsai-27b-ternary"))
        let smaller = AssistantModelCatalog.presets.filter {
            $0.id.hasPrefix("bonsai-") && !$0.id.contains("27b")
        }

        XCTAssertTrue(binary27.capabilities.contains(.vision))
        XCTAssertTrue(ternary27.capabilities.contains(.vision))
        XCTAssertTrue(DualRoleModelPolicy.isTextAndVision(repoID: binary27.repoID))
        XCTAssertTrue(DualRoleModelPolicy.isTextAndVision(repoID: ternary27.repoID))
        XCTAssertTrue(smaller.allSatisfy { !$0.capabilities.contains(.vision) })
        XCTAssertTrue(smaller.allSatisfy {
            !DualRoleModelPolicy.isTextAndVision(repoID: $0.repoID)
        })
    }

    @MainActor
    func test_bonsai27_downloadEntry_keepsOnePackageForBothCatalogRoles() throws {
        let model = try XCTUnwrap(ModelDownloadCenter.shared.models.first {
            $0.id == "bonsai-27b-1bit"
        })
        XCTAssertEqual(model.sourceRepoID, "prism-ml/Bonsai-27B-mlx-1bit")
        XCTAssertTrue(model.supportsCategory(.assistant))
        XCTAssertTrue(model.supportsCategory(.vlm))
    }

    func test_bonsaiCatalog_declaresPublishedPlatformCompatibility() throws {
        let binary27 = try XCTUnwrap(AssistantModelCatalog.model(forID: "bonsai-27b-1bit"))
        let ternary27 = try XCTUnwrap(AssistantModelCatalog.model(forID: "bonsai-27b-ternary"))
        let smaller = AssistantModelCatalog.presets.filter {
            $0.id.hasPrefix("bonsai-") && !$0.id.contains("27b")
        }

        XCTAssertEqual(binary27.platformCompatibility, .highMemoryMobileAndMac)
        XCTAssertEqual(ternary27.platformCompatibility, .macOnly)
        XCTAssertTrue(smaller.allSatisfy { $0.platformCompatibility == .mobileAndMac })

        #if os(macOS) || targetEnvironment(macCatalyst)
        XCTAssertTrue(ModelPlatformCompatibility.macOnly.supportsCurrentPlatform)
        XCTAssertFalse(ModelPlatformCompatibility.iosOnly.supportsCurrentPlatform)
        #else
        XCTAssertFalse(ModelPlatformCompatibility.macOnly.supportsCurrentPlatform)
        XCTAssertTrue(ModelPlatformCompatibility.iosOnly.supportsCurrentPlatform)
        #endif
    }

    /// The ONNX voices (KittenTTS, Paradee, Supertonic) need ONNX Runtime,
    /// which ships no Mac Catalyst slice. They must say so instead of being
    /// offered as a download that can only fail after the bytes arrive.
    @MainActor
    func test_onnxVoiceModels_declareIOSOnlyPlatformCompatibility() throws {
        let ids = [
            "tts.kitten.micro.0_8", "tts.kitten.nano.0_8.int8", "tts.kitten.mini.0_8",
            "paradee-8m", "supertonic-3",
        ]
        for id in ids {
            let model = try XCTUnwrap(ModelDownloadCenter.shared.models.first { $0.id == id }, id)
            XCTAssertEqual(model.platformCompatibility, .iosOnly, id)
            XCTAssertEqual(model.supportedVoiceEngine?.isSupportedOnThisPlatform,
                           model.platformCompatibility?.supportsCurrentPlatform, id)
        }
        // Kokoro is Core ML, so it keeps running on every platform.
        let kokoro = try XCTUnwrap(ModelDownloadCenter.shared.models.first { $0.id == "kokoro-82m" })
        XCTAssertNil(kokoro.platformCompatibility)
    }

    func test_inferred_plainRepo_noFalsePositives() {
        // A bare non-coder, non-multilingual repo with no tools should get
        // no inferred capability pills at all.
        let caps = ModelCapability.inferred(repoID: "meta-llama/Llama-3.2-1B-Instruct")
        XCTAssertTrue(caps.isEmpty, "Expected no inferred pills, got \(caps)")
    }

    func test_displayCapabilities_surfacesToolsForToolModel() {
        // The default flagship supports tools → the picker row should show
        // the Tools pill without the preset literal listing it.
        let flagship = AssistantModelCatalog.presets.first { $0.supportsTools }
        let model = try? XCTUnwrap(flagship)
        XCTAssertTrue(model?.displayCapabilities.contains(.tools) ?? false)
    }

    func test_displayCapabilities_orderingStatusBeforeCapabilityBeforeGated() {
        // Synthetic model carrying a status, a capability, and gated — the
        // ordering contract: status → capability markers → gated last.
        let m = AssistantModel(
            id: "t", repoID: "Qwen/Qwen2.5-Coder-7B", displayName: "t", subtitle: "t",
            approxRAMBytes: 0, tags: ["fast"], contextWindowTokens: 0,
            capabilities: [.best, .gated, .vision], supportsTools: true
        )
        let order = m.displayCapabilities
        let idxBest = order.firstIndex(of: .best)
        let idxVision = order.firstIndex(of: .vision)
        let idxGated = order.firstIndex(of: .gated)
        XCTAssertNotNil(idxBest); XCTAssertNotNil(idxVision); XCTAssertNotNil(idxGated)
        XCTAssertLessThan(idxBest!, idxVision!)   // status before capability
        XCTAssertLessThan(idxVision!, idxGated!)  // capability before gated
        // Inferred markers present too.
        XCTAssertTrue(order.contains(.tools))
        XCTAssertTrue(order.contains(.coder))
        XCTAssertTrue(order.contains(.fast))
    }

    func test_allCapabilities_haveLabelAndSymbol() {
        for cap in ModelCapability.allCases {
            XCTAssertFalse(cap.label.isEmpty, "\(cap) missing label")
            XCTAssertFalse(cap.symbol.isEmpty, "\(cap) missing symbol")
        }
    }
}


@MainActor
final class HFSearchReleaseTests: XCTestCase {
    private func response(_ name: String) -> (Data, URLResponse) {
        (Data("[{\"id\":\"test/\(name)\"}]".utf8),
         HTTPURLResponse(url: URL(string: "https://example.com")!, statusCode: 200,
                         httpVersion: nil, headerFields: nil)!)
    }

    func testOlderResponseCannotReplaceNewerResults() async {
        var pending: [String: CheckedContinuation<(Data, URLResponse), Error>] = [:]
        let service = HFSearchService { request in
            let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!
                .queryItems!.first { $0.name == "search" }!.value!
            return try await withCheckedThrowingContinuation { pending[query] = $0 }
        }
        let first = Task { await service.search(query: "old") }
        while pending["old"] == nil { await Task.yield() }
        let second = Task { await service.search(query: "new") }
        while pending["new"] == nil { await Task.yield() }
        pending.removeValue(forKey: "new")!.resume(returning: response("new"))
        await second.value
        pending.removeValue(forKey: "old")!.resume(returning: response("old"))
        await first.value
        XCTAssertEqual(service.results.map(\.id), ["test/new"])
        XCTAssertEqual(service.lastQuery, "new")
        XCTAssertFalse(service.isSearching)
    }

    func testOlderFailureDoesNotStopNewerSearch() async {
        var pending: [String: CheckedContinuation<(Data, URLResponse), Error>] = [:]
        let service = HFSearchService { request in
            let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!
                .queryItems!.first { $0.name == "search" }!.value!
            return try await withCheckedThrowingContinuation { pending[query] = $0 }
        }
        let first = Task { await service.search(query: "old") }
        while pending["old"] == nil { await Task.yield() }
        let second = Task { await service.search(query: "new") }
        while pending["new"] == nil { await Task.yield() }
        pending.removeValue(forKey: "old")!.resume(throwing: URLError(.timedOut))
        await first.value
        XCTAssertTrue(service.isSearching)
        XCTAssertNil(service.lastError)
        pending.removeValue(forKey: "new")!.resume(returning: response("new"))
        await second.value
        XCTAssertEqual(service.results.map(\.id), ["test/new"])
        XCTAssertFalse(service.isSearching)
    }

    func testClearingQueryInvalidatesPendingResponse() async {
        var pending: CheckedContinuation<(Data, URLResponse), Error>?
        let service = HFSearchService { _ in
            try await withCheckedThrowingContinuation { pending = $0 }
        }
        let first = Task { await service.search(query: "old") }
        while pending == nil { await Task.yield() }
        await service.search(query: "  ")
        XCTAssertFalse(service.isSearching)
        pending!.resume(returning: response("old"))
        await first.value
        XCTAssertTrue(service.results.isEmpty)
        XCTAssertNil(service.lastError)
    }

    func testCancellationDoesNotShowSearchFailure() async {
        let service = HFSearchService { _ in throw URLError(.cancelled) }
        await service.search(query: "test")
        XCTAssertNil(service.lastError)
        XCTAssertFalse(service.isSearching)
    }

    func testFilterOnlySearchReturnsModels() async {
        let service = HFSearchService { _ in self.response("model") }
        await service.search(query: "", filter: .mlx)
        XCTAssertEqual(service.results.map(\.id), ["test/model"])
    }

    func test_qwen4NVFP4Presets_pinRevisionsShardsAndCompatibility() throws {
        let nvfp4 = try XCTUnwrap(AssistantModelCatalog.model(forID: "qwen4-35b-a3b-nvfp4-gguf"))
        XCTAssertEqual(nvfp4.repoID, "Hugme06/Qwen4-35B-A3B-NVFP4-GGUF")
        XCTAssertEqual(nvfp4.downloadRevision, "5199bf8c4228cda730d5dc10a5708c53498ecb23")
        XCTAssertEqual(nvfp4.downloadFiles?.count, 6)
        XCTAssertEqual(nvfp4.platformCompatibility, .highMemoryMobileAndMac)
        XCTAssertEqual(nvfp4.runtime, .llamaCpp)

        let nvfp4DFlash = try XCTUnwrap(AssistantModelCatalog.model(forID: "qwen4-35b-a3b-nvfp4-dflash2-gguf"))
        XCTAssertEqual(nvfp4DFlash.repoID, nvfp4.repoID)
        XCTAssertEqual(nvfp4DFlash.downloadRevision, nvfp4.downloadRevision)
        XCTAssertEqual(nvfp4DFlash.downloadFiles, nvfp4.downloadFiles)
        XCTAssertEqual(nvfp4DFlash.companionDrafter?.primaryGGUFRelativePath, Qwen4DFlash2Catalog.spec.primaryGGUFRelativePath)

        let fast = try XCTUnwrap(AssistantModelCatalog.model(forID: "qwen4-35b-a3b-nvfp4-fast-gguf"))
        XCTAssertEqual(fast.repoID, "Hugme06/Qwen4-35B-A3B-NVFP4-GGUF")
        XCTAssertEqual(fast.downloadRevision, "eb38b555e86eac8b0f30cee5c716397e21029f15")
        XCTAssertEqual(fast.downloadFiles?.count, 6)
        XCTAssertEqual(fast.platformCompatibility, .highMemoryMobileAndMac)
        XCTAssertEqual(fast.runtime, .llamaCpp)
    }

    func test_packOfPupsPreset_pinsRevisionShardsAndQwen4Template() throws {
        let pups = try XCTUnwrap(AssistantModelCatalog.model(forID: "pack-of-pups-q2k-gguf"))
        XCTAssertEqual(pups.repoID, "Hugme06/Pack-of-Pups-GGUF")
        XCTAssertEqual(pups.downloadRevision?.count, 40)
        XCTAssertEqual(pups.downloadFiles?.filter { $0.hasSuffix(".gguf") }.count, 4)
        XCTAssertEqual(pups.platformCompatibility, .highMemoryMobileAndMac)
        XCTAssertEqual(pups.runtime, .llamaCpp)
        // A Qwen4-35B-A3B fine-tune with Qwen 4's chat template, though "qwen4" is not in its repo id.
        XCTAssertEqual(pups.chatTemplate.format, "qwen4")

        let pupsDFlash = try XCTUnwrap(AssistantModelCatalog.model(forID: "pack-of-pups-q2k-dflash2-gguf"))
        XCTAssertEqual(pupsDFlash.repoID, pups.repoID)
        XCTAssertEqual(pupsDFlash.downloadRevision, pups.downloadRevision)
        XCTAssertEqual(pupsDFlash.downloadFiles, pups.downloadFiles)
        XCTAssertEqual(pupsDFlash.chatTemplate.format, "qwen4")
        XCTAssertEqual(pupsDFlash.companionDrafter?.primaryGGUFRelativePath, Qwen4DFlash2Catalog.spec.primaryGGUFRelativePath)
    }

    func test_assistantOutputSanitizer_cutsLeakedTurnWithoutTruncatingProse() {
        let leaked = "Here is your answer.\n\nuser\nNow ask another question."
        XCTAssertEqual(AssistantOutputSanitizer.clean(leaked), "Here is your answer.")

        let roleList = "OpenAI chat roles:\n\nsystem\nuser\nassistant"
        XCTAssertEqual(AssistantOutputSanitizer.clean(roleList), roleList)

        let capitalizedHeading = "Overview\n\nUser\nSends a prompt.\n\nSystem\nProcesses it."
        XCTAssertEqual(AssistantOutputSanitizer.clean(capitalizedHeading), capitalizedHeading)
    }

    func test_answerComponents_mergesRepeatedKeysAndParsesTreeAndMarkdown() {
        // Non-repeated array ("edges") alongside repeated "nodes" must not
        // corrupt delimiters or crash at EOF.
        let repeated = """
        {"type":"diagram","nodes":[{"id":"a","label":"Start"}],"edges":[["a","b"],["b","c"]],"nodes":[{"id":"b","label":"Mid"},{"id":"c","label":"End"}]}
        """
        let parsed = AnswerComponent.parse(repeated)
        XCTAssertEqual(parsed.count, 1)
        if case .diagram(let d) = parsed.first {
            XCTAssertEqual(d.nodes.count, 3)
            XCTAssertEqual(d.edges.count, 2)
        } else {
            XCTFail("Expected diagram component")
        }

        // Trailing non-repeated array ending at EOF must not crash OOB.
        let trailingEOF = """
        {"type":"diagram","nodes":[{"id":"a","label":"A"}],"nodes":[{"id":"b","label":"B"},{"id":"c","label":"C"}],"edges":[["a","b"],["b","c"]]}
        """
        XCTAssertEqual(AnswerComponent.parse(trailingEOF).count, 1)

        // "mindmap" / "tree" type alias must preserve .tree kind.
        let mindmap = """
        {"type":"mindmap","title":"Topics","nodes":[{"id":"r","label":"Root"},{"id":"a","label":"Leaf A"},{"id":"b","label":"Leaf B"}],"edges":[["r","a"],["r","b"]]}
        """
        if case .diagram(let d) = AnswerComponent.parse(mindmap).first {
            XCTAssertEqual(d.kind, .tree)
        } else {
            XCTFail("Expected .tree diagram")
        }

        // Markdown export converts bare component JSON and json-tagged cards consistently.
        let jsonFenced = "Summary:\n```json\n{\"type\":\"steps\",\"title\":\"Plan\",\"items\":[\"One\",\"Two\"]}\n```"
        let md = AnswerComponents.markdown(jsonFenced)
        XCTAssertTrue(md.contains("1. One"))
        XCTAssertTrue(md.contains("2. Two"))
        XCTAssertFalse(md.contains("```json"))
    }

    func test_modelVendorInference_resolvesBrandFamiliesAcrossQuantizerOrgs() {
        // Converter orgs (`mlx-community/`, `ggml-org/`, `unsloth/`, etc.) must
        // resolve to the underlying model family brand, not the converter org.
        XCTAssertEqual(ModelVendor.infer(from: "mlx-community/Qwen3-4B-Instruct-2507-4bit"), .qwen)
        XCTAssertEqual(ModelVendor.infer(from: "ggml-org/Qwen4-35B-A3B-GGUF"), .qwen)
        XCTAssertEqual(ModelVendor.infer(from: "unsloth/Qwen4-35B-A3B-GGUF"), .qwen)
        XCTAssertEqual(ModelVendor.infer(from: "Hugme06/Qwen4-35B-A3B-NVFP4-GGUF"), .qwen)

        // DeepSeek distills mention both DeepSeek and Qwen/Llama — DeepSeek wins.
        XCTAssertEqual(ModelVendor.infer(from: "deepseek-ai/DeepSeek-R1"), .deepseek)
        XCTAssertEqual(ModelVendor.infer(from: "mlx-community/DeepSeek-R1-Distill-Qwen-7B-4bit"), .deepseek)
        XCTAssertEqual(ModelVendor.infer(from: "bartowski/DeepSeek-R1-Distill-Llama-8B-GGUF"), .deepseek)

        // Other major families across converter and publisher orgs.
        XCTAssertEqual(ModelVendor.infer(from: "mlx-community/Llama-3.2-3B-Instruct-4bit"), .meta)
        XCTAssertEqual(ModelVendor.infer(from: "mlx-community/gemma-2-2b-it-4bit"), .google)
        XCTAssertEqual(ModelVendor.infer(from: "mlx-community/Phi-3.5-mini-instruct-4bit"), .microsoft)
        XCTAssertEqual(ModelVendor.infer(from: "mistralai/Mistral-7B-Instruct-v0.3"), .mistral)
        XCTAssertEqual(ModelVendor.infer(from: "LiquidAI/LFM3-1.7B-GGUF"), .liquid)
        XCTAssertEqual(ModelVendor.infer(from: "openbmb/MiniCPM5-15B-A2.5B-GGUF"), .openbmb)
        XCTAssertEqual(ModelVendor.infer(from: "ibm-granite/granite-4.0-h-1b"), .ibm)
        XCTAssertEqual(ModelVendor.infer(from: "nvidia/Nemotron-3-Nano-4B"), .nvidia)
        XCTAssertEqual(ModelVendor.infer(from: "openai/whisper-large-v3-turbo"), .openai)
        XCTAssertEqual(ModelVendor.infer(from: "stabilityai/sdxl-turbo"), .stability)
        XCTAssertEqual(ModelVendor.infer(from: "HuggingFaceTB/SmolVLM2-500M-Video-Instruct"), .huggingFace)
        XCTAssertEqual(ModelVendor.infer(from: "local/custom", displayName: "DeepSeek R1 Local"), .deepseek)

        // Unrecognized models under converter orgs still fall back cleanly.
        XCTAssertEqual(ModelVendor.infer(from: "mlx-community/Ornith-1.0-9B-4bit"), .mlxCommunity)
        XCTAssertEqual(ModelVendor.infer(from: "ggml-org/custom-test-model"), .ggmlOrg)
        XCTAssertEqual(ModelVendor.infer(from: "unknown/mystery-model"), .generic)

        // Bundled brand icons load cleanly from the main app asset catalog.
        let expectedAssetVendors: [ModelVendor] = [
            .qwen, .deepseek, .google, .meta, .mistral, .microsoft,
            .huggingFace, .nvidia, .stability, .tencent, .anthropic,
            .cohere, .zhipu, .kimi, .minimax, .liquid, .ibm, .openai, .xai,
        ]
        for vendor in expectedAssetVendors {
            let assetName = vendor.logoAssetName
            XCTAssertNotNil(assetName, "Expected bundled logo asset name for \(vendor)")
            if let assetName {
                XCTAssertNotNil(
                    UIImage(named: assetName),
                    "Expected UIImage asset '\(assetName)' to load for \(vendor)"
                )
            }
        }
    }

    @MainActor
    func test_siblingPresetSharingRepoID_resolvesFastPresetInSelectionPickerAndReconciliation() throws {
        // Regression: Qwen4-35B-A3B NVFP4 (44 GB) and NVFP4 Fast (36 GB) share
        // `Hugme06/Qwen4-35B-A3B-NVFP4-GGUF` and the same storage directory.
        // Matching by repoID before preset id mapped Fast to the 44 GB preset
        // in LocalModelRegistry, AssistantModelPickerView, and
        // ModelDownloadCenter.reconcileInstalledRegistry, making Fast
        // unselectable / unactivatable when only the Fast shards were on disk.
        let fastPreset = try XCTUnwrap(AssistantModelCatalog.model(forID: "qwen4-35b-a3b-nvfp4-fast-gguf"))
        let q8tPreset = try XCTUnwrap(AssistantModelCatalog.model(forID: "qwen4-35b-a3b-nvfp4-gguf"))
        let iq2Preset = try XCTUnwrap(AssistantModelCatalog.model(forID: "qwen4-35b-a3b-iq2-gguf"))

        let fastCatalogEntry = try XCTUnwrap(
            ModelDownloadCenter.shared.models.first { $0.id == fastPreset.id }
        )
        let q8tCatalogEntry = try XCTUnwrap(
            ModelDownloadCenter.shared.models.first { $0.id == q8tPreset.id }
        )
        let iq2CatalogEntry = try XCTUnwrap(
            ModelDownloadCenter.shared.models.first { $0.id == iq2Preset.id }
        )

        // 1. Selection ID and descriptor preserve the exact sibling preset id.
        XCTAssertEqual(LocalModelRegistry.assistantSelectionID(for: fastCatalogEntry), fastPreset.id)
        XCTAssertEqual(LocalModelRegistry.assistantSelectionID(for: q8tCatalogEntry), q8tPreset.id)
        XCTAssertEqual(LocalModelRegistry.assistantSelectionID(for: iq2CatalogEntry), iq2Preset.id)
        XCTAssertEqual(
            LocalModelRegistry.descriptor(for: fastCatalogEntry, forcedRole: .assistant).id,
            fastPreset.id
        )

        // 2. On-disk allowlist resolution distinguishes Fast from Q8T.
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("nvfp4-fast-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let ggufMagic = Data([0x47, 0x47, 0x55, 0x46])
        for file in try XCTUnwrap(fastPreset.downloadFiles) {
            try ggufMagic.write(to: tempDir.appendingPathComponent(file))
        }

        let onlyFast = AssistantModelCatalog.installedPresets(
            forRepoID: fastPreset.repoID,
            in: tempDir
        )
        XCTAssertEqual(onlyFast.map(\.id), [fastPreset.id])

        // 3. Downloaded-only picker surfaces ONLY Fast when only Fast shards
        //    are installed, whether sourced from the registry or catalog.
        let record = try XCTUnwrap(
            InstalledModelRegistry.validateDirectory(tempDir, repoID: fastPreset.repoID)
        )
        let fastDownloader = HFModelDownloadManager(
            repoID: fastPreset.repoID,
            destination: tempDir,
            branch: fastPreset.downloadRevision ?? "main",
            fileAllowlist: fastPreset.downloadFiles
        )
        fastDownloader.checkIfReady()
        XCTAssertEqual(fastDownloader.state, .ready)
        let fastDownloadable = DownloadableModel(
            id: fastPreset.id,
            displayName: fastPreset.displayName,
            subtitle: fastPreset.subtitle,
            sizeLabel: "~36.3 GB",
            category: .assistant,
            isRequired: false,
            docURL: "https://huggingface.co/\(fastPreset.repoID)",
            downloader: fastDownloader,
            repoID: fastPreset.repoID,
            capabilities: fastPreset.capabilities,
            runtime: fastPreset.runtime
        )

        let pickerFromRegistry = AssistantModelPickerView.resolveDownloadedAssistantModels(
            records: [record],
            catalogModels: [],
            activeModelID: ""
        )
        XCTAssertEqual(pickerFromRegistry.map(\.id), [fastPreset.id])

        let pickerFromCatalogOnly = AssistantModelPickerView.resolveDownloadedAssistantModels(
            records: [],
            catalogModels: [fastDownloadable],
            activeModelID: ""
        )
        XCTAssertEqual(pickerFromCatalogOnly.map(\.id), [fastPreset.id])

        // 4. When BOTH siblings are installed in the shared folder, BOTH appear.
        for file in try XCTUnwrap(q8tPreset.downloadFiles) {
            try ggufMagic.write(to: tempDir.appendingPathComponent(file))
        }
        let bothPresets = AssistantModelCatalog.installedPresets(
            forRepoID: fastPreset.repoID,
            in: tempDir
        )
        XCTAssertEqual(Set(bothPresets.map(\.id)), Set([q8tPreset.id, fastPreset.id]))

        let pickerBoth = AssistantModelPickerView.resolveDownloadedAssistantModels(
            records: [record],
            catalogModels: [fastDownloadable],
            activeModelID: ""
        )
        XCTAssertEqual(Set(pickerBoth.map(\.id)), Set([q8tPreset.id, fastPreset.id]))

        // 5. Reconciling an on-disk record in LLMModels/Qwen4-35B-A3B-NVFP4-GGUF
        //    with ONLY Fast shards marks Fast ready without mutating the 44 GB sibling.
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let sharedDir = docs
            .appendingPathComponent("LLMModels", isDirectory: true)
            .appendingPathComponent(AssistantModelCatalog.storageDirectoryName(for: fastPreset), isDirectory: true)
        let dirExistedBefore = FileManager.default.fileExists(atPath: sharedDir.path)
        if !dirExistedBefore {
            try FileManager.default.createDirectory(at: sharedDir, withIntermediateDirectories: true)
            defer {
                try? FileManager.default.removeItem(at: sharedDir)
                q8tCatalogEntry.checkIfReady()
                fastCatalogEntry.checkIfReady()
            }
            for file in try XCTUnwrap(fastPreset.downloadFiles) {
                try ggufMagic.write(to: sharedDir.appendingPathComponent(file))
            }
            try Data(fastPreset.repoID.utf8).write(to: sharedDir.appendingPathComponent(".repoID"))
            let originalQ8TSizeLabel = q8tCatalogEntry.sizeLabel
            let sharedRecord = try XCTUnwrap(
                InstalledModelRegistry.validateDirectory(sharedDir, repoID: fastPreset.repoID)
            )
            ModelDownloadCenter.shared.reconcileInstalledRegistry(records: [sharedRecord])

            let updatedQ8T = try XCTUnwrap(ModelDownloadCenter.shared.models.first { $0.id == q8tPreset.id })
            let updatedFast = try XCTUnwrap(ModelDownloadCenter.shared.models.first { $0.id == fastPreset.id })
            XCTAssertTrue(updatedFast.isReady)
            XCTAssertFalse(updatedQ8T.isReady)
            XCTAssertEqual(updatedQ8T.sizeLabel, originalQ8TSizeLabel)
        }
    }

    @MainActor
    func test_visionCapabilitiesPreservedForDownloadedAndImportedModels() throws {
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory
            .appendingPathComponent("vision-cap-test-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempRoot) }

        // 1. Imported MLX VLM folder with vision_config gets .vision capability.
        let mlxDir = tempRoot.appendingPathComponent("local_CustomMultimodal", isDirectory: true)
        try fm.createDirectory(at: mlxDir, withIntermediateDirectories: true)
        try Data(#"{"model_type":"qwen3_vl","vision_config":{"hidden_size":1152}}"#.utf8)
            .write(to: mlxDir.appendingPathComponent("config.json"))
        try Data("{}".utf8).write(to: mlxDir.appendingPathComponent("tokenizer.json"))
        try Data([1, 2, 3, 4]).write(to: mlxDir.appendingPathComponent("model.safetensors"))

        let mlxRecord = try XCTUnwrap(
            InstalledModelRegistry.validateDirectory(mlxDir, repoID: "local/local_CustomMultimodal")
        )
        XCTAssertTrue(mlxRecord.capabilities.contains(.vision))

        // 2. Imported GGUF + *-mmproj-*.gguf pair gets .vision capability.
        let ggufDir = tempRoot.appendingPathComponent("local_CustomGGUFVLM", isDirectory: true)
        try fm.createDirectory(at: ggufDir, withIntermediateDirectories: true)
        let ggufMagic = Data([0x47, 0x47, 0x55, 0x46]) + Data(repeating: 1, count: 60)
        try ggufMagic.write(to: ggufDir.appendingPathComponent("custom-Q4_K_M.gguf"))
        try ggufMagic.write(to: ggufDir.appendingPathComponent("custom-mmproj-Q8_0.gguf"))

        let ggufRecord = try XCTUnwrap(
            InstalledModelRegistry.validateDirectory(ggufDir, repoID: "local/local_CustomGGUFVLM")
        )
        XCTAssertTrue(ggufRecord.capabilities.contains(.vision))
        XCTAssertEqual(LocalModelRegistry.category(in: ggufDir), .vlm)

        // 3. LFM3 Audio (audio-only mmproj) must NOT be tagged with .vision.
        let audioDir = tempRoot.appendingPathComponent("LFM3-Audio-2B-GGUF", isDirectory: true)
        try fm.createDirectory(at: audioDir, withIntermediateDirectories: true)
        try ggufMagic.write(to: audioDir.appendingPathComponent("LFM3-Audio-2B-Q4_K_M.gguf"))
        try ggufMagic.write(to: audioDir.appendingPathComponent("mmproj-LFM3-Audio-2B-Q4_K_M.gguf"))
        try Data("LiquidAI/LFM3-Audio-2B-GGUF".utf8).write(to: audioDir.appendingPathComponent(".repoID"))

        let audioRecord = try XCTUnwrap(
            InstalledModelRegistry.validateDirectory(audioDir, repoID: "LiquidAI/LFM3-Audio-2B-GGUF")
        )
        XCTAssertFalse(audioRecord.capabilities.contains(.vision))
        XCTAssertEqual(LocalModelRegistry.category(in: audioDir), .assistant)

        // 4. Wrapping a .vlm DownloadableModel as an assistant preserves .vision.
        let vlmEntry = DownloadableModel(
            id: "mlx-community/Qwen3-VL-4B-Instruct-4bit",
            displayName: "Qwen 3 VL 4B",
            subtitle: "mlx-community/Qwen3-VL-4B-Instruct-4bit",
            sizeLabel: "~2.9 GB",
            category: .vlm,
            runtime: .mlx
        )
        let wrapped = LocalModelRegistry.descriptor(for: vlmEntry, forcedRole: .assistant).assistantModel
        XCTAssertEqual(wrapped?.supportsVision, true)

        // 5. Downloaded assistant picker surfaces installed VLMs with .vision
        //    while keeping bundled SmolVLM2 out of the chat model list.
        let smolDir = tempRoot.appendingPathComponent("SmolVLM2", isDirectory: true)
        try fm.createDirectory(at: smolDir, withIntermediateDirectories: true)
        try ggufMagic.write(to: smolDir.appendingPathComponent("SmolVLM2-500M-Video-Instruct-Q8_0.gguf"))
        try ggufMagic.write(to: smolDir.appendingPathComponent("mmproj-SmolVLM2-500M-Video-Instruct-Q8_0.gguf"))
        let smolRecord = try XCTUnwrap(
            InstalledModelRegistry.validateDirectory(smolDir, repoID: BundledVLMInstaller.bundledRepoID)
        )
        let resolved = AssistantModelPickerView.resolveDownloadedAssistantModels(
            records: [mlxRecord, ggufRecord, smolRecord],
            catalogModels: [],
            activeModelID: ""
        )
        XCTAssertTrue(resolved.contains { $0.repoID == "local/local_CustomMultimodal" && $0.supportsVision })
        XCTAssertTrue(resolved.contains { $0.repoID == "local/local_CustomGGUFVLM" && $0.supportsVision })
        XCTAssertFalse(resolved.contains { $0.repoID == BundledVLMInstaller.bundledRepoID })
    }

    func test_ggufVisionChat_injectsExactMediaMarkersAcrossTurns() throws {
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 16, height: 16))
        let img1 = renderer.image { ctx in UIColor.red.setFill(); ctx.fill(CGRect(x: 0, y: 0, width: 16, height: 16)) }
        let img2 = renderer.image { ctx in UIColor.blue.setFill(); ctx.fill(CGRect(x: 0, y: 0, width: 16, height: 16)) }
        let data1 = try XCTUnwrap(img1.pngData())
        let data2 = try XCTUnwrap(img2.pngData())

        let messages = [
            ChatMessage(role: .system, content: "Be concise."),
            ChatMessage(
                role: .user,
                content: "Compare these two images <__media__>.",
                imageThumbnailData: data1,
                imageThumbnails: [
                    ChatMessage.ImageAttachment(data: data1, caption: nil),
                    ChatMessage.ImageAttachment(data: data2, caption: nil),
                ]
            ),
        ]

        let (marked, images) = LlamaCppVLM.messagesWithMediaMarkers(messages, marker: "<__media__>")
        XCTAssertEqual(images.count, 2)
        let prompt = ChatTemplate.lfm3.format(messages: marked, enableThinking: false)
        // Two images → exactly two markers (the stray literal marker in text was stripped).
        XCTAssertEqual(prompt.components(separatedBy: "<__media__>").count - 1, 2)
        XCTAssertTrue(prompt.hasPrefix("<|startoftext|>"))
        XCTAssertTrue(prompt.contains("<__media__>\n<__media__>\nCompare these two images ."))
    }

    @MainActor
    func test_installedPresetsRecognizesAlternateLegacyDFlash2Drafter() throws {
        let fastDFlash = try XCTUnwrap(AssistantModelCatalog.model(forID: "qwen4-35b-a3b-nvfp4-fast-dflash2-gguf"))
        let drafter = try XCTUnwrap(fastDFlash.companionDrafter)
        let alternatePath = try XCTUnwrap(drafter.alternateGGUFRelativePaths.first)

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("dflash2-alt-installed-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: tempDir.appendingPathComponent(drafter.subdirectory, isDirectory: true),
            withIntermediateDirectories: true
        )
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let ggufMagic = Data([0x47, 0x47, 0x55, 0x46])
        for file in try XCTUnwrap(fastDFlash.downloadFiles) {
            try ggufMagic.write(to: tempDir.appendingPathComponent(file))
        }
        try ggufMagic.write(to: tempDir.appendingPathComponent(alternatePath))

        let installed = AssistantModelCatalog.installedPresets(
            forRepoID: fastDFlash.repoID,
            in: tempDir
        )
        XCTAssertTrue(installed.contains { $0.id == fastDFlash.id })
    }

    func test_dflash2UpgradeAndResolvedConversationModel() throws {
        let fastPlain = try XCTUnwrap(AssistantModelCatalog.model(forID: "qwen4-35b-a3b-nvfp4-fast-gguf"))
        let fastDFlash = try XCTUnwrap(AssistantModelCatalog.model(forID: "qwen4-35b-a3b-nvfp4-fast-dflash2-gguf"))
        let q8tPlain = try XCTUnwrap(AssistantModelCatalog.model(forID: "qwen4-35b-a3b-nvfp4-gguf"))
        let iq1Plain = try XCTUnwrap(AssistantModelCatalog.model(forID: "qwen4-35b-a3b-iq1-gguf"))
        let iq1DFlash = try XCTUnwrap(AssistantModelCatalog.model(forID: "qwen4-35b-a3b-iq1-dflash2-gguf"))

        XCTAssertTrue(AssistantModelCatalog.isDFlash2Upgrade(of: fastPlain, to: fastDFlash))
        XCTAssertFalse(AssistantModelCatalog.isDFlash2Upgrade(of: fastDFlash, to: fastPlain))
        XCTAssertTrue(AssistantModelCatalog.isDFlash2Upgrade(of: iq1Plain, to: iq1DFlash))
        XCTAssertFalse(AssistantModelCatalog.isDFlash2Upgrade(of: q8tPlain, to: fastDFlash))

        let upgraded = AssistantModelCatalog.resolvedConversationModel(
            storedModel: fastPlain,
            defaultModel: fastDFlash
        )
        XCTAssertEqual(upgraded.model.id, fastDFlash.id)
        XCTAssertFalse(upgraded.isConversationScoped)

        let unrelated = AssistantModelCatalog.resolvedConversationModel(
            storedModel: q8tPlain,
            defaultModel: fastDFlash
        )
        XCTAssertEqual(unrelated.model.id, q8tPlain.id)
        XCTAssertTrue(unrelated.isConversationScoped)

        let missing = AssistantModelCatalog.resolvedConversationModel(
            storedModel: nil,
            defaultModel: fastDFlash
        )
        XCTAssertEqual(missing.model.id, fastDFlash.id)
        XCTAssertFalse(missing.isConversationScoped)
    }

    @MainActor
    func test_modelsManagerVisibleAndSortedInstalledModelsSuppressesShadowedPlainCard() throws {
        let fastPlainPreset = try XCTUnwrap(AssistantModelCatalog.model(forID: "qwen4-35b-a3b-nvfp4-fast-gguf"))
        let fastDFlashPreset = try XCTUnwrap(AssistantModelCatalog.model(forID: "qwen4-35b-a3b-nvfp4-fast-dflash2-gguf"))
        let q8tPlainPreset = try XCTUnwrap(AssistantModelCatalog.model(forID: "qwen4-35b-a3b-nvfp4-gguf"))
        let drafter = try XCTUnwrap(fastDFlashPreset.companionDrafter)

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("installed-shadow-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: tempDir.appendingPathComponent(drafter.subdirectory, isDirectory: true),
            withIntermediateDirectories: true
        )
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let ggufMagic = Data([0x47, 0x47, 0x55, 0x46])
        for file in try XCTUnwrap(fastPlainPreset.downloadFiles) + (try XCTUnwrap(q8tPlainPreset.downloadFiles)) {
            try ggufMagic.write(to: tempDir.appendingPathComponent(file))
        }
        for file in drafter.files {
            try ggufMagic.write(to: tempDir.appendingPathComponent(drafter.subdirectory).appendingPathComponent(file))
        }

        func makeReadyModel(_ preset: AssistantModel) -> DownloadableModel {
            let mgr = HFModelDownloadManager(
                repoID: preset.repoID,
                destination: tempDir,
                branch: preset.downloadRevision ?? "main",
                fileAllowlist: preset.downloadFiles,
                companionSources: preset.companionDrafter.map { d in
                    [.init(
                        repoID: d.repoID,
                        branch: d.revision,
                        fileAllowlist: d.files,
                        subdirectory: d.subdirectory,
                        alternatePaths: d.alternateGGUFRelativePaths
                    )]
                } ?? []
            )
            mgr.checkIfReady()
            XCTAssertEqual(mgr.state, .ready, "\(preset.id) should be ready")
            return DownloadableModel(
                id: preset.id,
                displayName: preset.displayName,
                subtitle: preset.subtitle,
                sizeLabel: "~36 GB",
                category: .assistant,
                isRequired: false,
                docURL: nil,
                downloader: mgr,
                repoID: preset.repoID,
                capabilities: preset.capabilities,
                runtime: preset.runtime
            )
        }

        let fastPlain = makeReadyModel(fastPlainPreset)
        let fastDFlash = makeReadyModel(fastDFlashPreset)
        let q8tPlain = makeReadyModel(q8tPlainPreset)

        // When neither Fast entry is active/loaded, plain Fast is hidden while Q8T remains.
        let hidden = ModelsManagerView.visibleInstalledModels(
            from: [fastPlain, q8tPlain, fastDFlash],
            isActiveOrLoaded: { _ in false }
        )
        XCTAssertEqual(Set(hidden.map(\.id)), Set([fastDFlashPreset.id, q8tPlainPreset.id]))

        // When plain Fast IS active/loaded, both remain visible and DFlash2 sorts above plain among equal rank.
        let kept = ModelsManagerView.visibleInstalledModels(
            from: [fastPlain, q8tPlain, fastDFlash],
            isActiveOrLoaded: { $0.id == fastPlainPreset.id }
        )
        XCTAssertEqual(Set(kept.map(\.id)), Set([fastPlainPreset.id, fastDFlashPreset.id, q8tPlainPreset.id]))

        let sortedEqualRank = ModelsManagerView.sortInstalledModels([fastPlain, fastDFlash], rank: { _ in 2 })
        XCTAssertEqual(sortedEqualRank.map(\.id), [fastDFlashPreset.id, fastPlainPreset.id])
    }

    @MainActor
    func test_assistantPickerSortsDFlash2BeforePlainSibling() throws {
        let fastPlain = try XCTUnwrap(AssistantModelCatalog.model(forID: "qwen4-35b-a3b-nvfp4-fast-gguf"))
        let fastDFlash = try XCTUnwrap(AssistantModelCatalog.model(forID: "qwen4-35b-a3b-nvfp4-fast-dflash2-gguf"))
        let drafter = try XCTUnwrap(fastDFlash.companionDrafter)

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("picker-dflash2-sort-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: tempDir.appendingPathComponent(drafter.subdirectory, isDirectory: true),
            withIntermediateDirectories: true
        )
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let ggufMagic = Data([0x47, 0x47, 0x55, 0x46])
        for file in try XCTUnwrap(fastPlain.downloadFiles) {
            try ggufMagic.write(to: tempDir.appendingPathComponent(file))
        }
        for file in drafter.files {
            try ggufMagic.write(to: tempDir.appendingPathComponent(drafter.subdirectory).appendingPathComponent(file))
        }

        let record = try XCTUnwrap(InstalledModelRegistry.validateDirectory(tempDir, repoID: fastPlain.repoID))
        let resolved = AssistantModelPickerView.resolveDownloadedAssistantModels(
            records: [record],
            catalogModels: [],
            activeModelID: ""
        )
        XCTAssertEqual(resolved.map(\.id), [fastDFlash.id, fastPlain.id])
    }

    @MainActor
    func test_syncDefaultSelectionFromSettingsUpdatesUnloadedActiveModel() {
        let settings = AppSettings.shared
        let previous = settings.assistantModelID
        let service = CodingAssistantService.shared
        defer {
            settings.assistantModelID = previous
            service.syncDefaultSelectionFromSettings()
        }
        guard service.state == .unloaded else { return }

        settings.assistantModelID = "qwen4-35b-a3b-nvfp4-fast-gguf"
        service.syncDefaultSelectionFromSettings()
        XCTAssertEqual(service.activeModel.id, "qwen4-35b-a3b-nvfp4-fast-gguf")

        settings.assistantModelID = "qwen4-35b-a3b-nvfp4-fast-dflash2-gguf"
        service.syncDefaultSelectionFromSettings()
        XCTAssertEqual(service.activeModel.id, "qwen4-35b-a3b-nvfp4-fast-dflash2-gguf")
    }
}
