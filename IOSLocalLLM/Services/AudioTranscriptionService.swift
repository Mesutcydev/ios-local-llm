import Foundation
import os
import Speech
import AVFoundation

// MARK: - AudioTranscriptionService
// Transcribes a local audio file using Apple's SFSpeechRecognizer in
// on-device mode. Unsupported devices/locales fail without sending audio.
// Whisper-Core ML can later be wired in here without changing the public API.
//
// Usage:
//   let text = try await AudioTranscriptionService.shared.transcribe(fileURL: url)
//   chatComposer.text = text

@MainActor
final class AudioTranscriptionService {

    static let shared = AudioTranscriptionService()

    private let recognizer = SFSpeechRecognizer(locale: Locale.current)
        ?? SFSpeechRecognizer(locale: Locale(identifier: "en-US"))

    private init() {}

    /// Requests permission then transcribes the file. Returns plain text.
    func transcribe(fileURL: URL) async throws -> String {
        // Permission
        let speechStatus: SFSpeechRecognizerAuthorizationStatus = await withCheckedContinuation { cont in
            SFSpeechRecognizer.requestAuthorization { status in
                cont.resume(returning: status)
            }
        }
        guard speechStatus == .authorized else {
            throw NSError(domain: "Transcription", code: -1, userInfo: [
                NSLocalizedDescriptionKey: "Speech recognition permission denied."
            ])
        }

        guard let recognizer, recognizer.isAvailable else {
            throw NSError(domain: "Transcription", code: -2, userInfo: [
                NSLocalizedDescriptionKey: "Speech recognition not available right now."
            ])
        }

        let request = try OnDeviceSpeechRequests.file(
            url: fileURL, supportsOnDeviceRecognition: recognizer.supportsOnDeviceRecognition
        )

        final class TaskBox: @unchecked Sendable {
            let lock = OSAllocatedUnfairLock(initialState: (
                resumed: false,
                continuation: nil as CheckedContinuation<String, Error>?,
                task: nil as SFSpeechRecognitionTask?
            ))
        }
        let box = TaskBox()

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let preCancelled = box.lock.withLock { state -> Bool in
                    if state.resumed { return true }
                    state.continuation = continuation
                    return false
                }
                if preCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                let recognitionTask = recognizer.recognitionTask(with: request) { result, error in
                    if let error {
                        let cont = box.lock.withLock { state -> CheckedContinuation<String, Error>? in
                            guard !state.resumed else { return nil }
                            state.resumed = true
                            state.task = nil
                            let c = state.continuation
                            state.continuation = nil
                            return c
                        }
                        cont?.resume(throwing: error)
                        return
                    }
                    guard let result, result.isFinal else { return }
                    let cont = box.lock.withLock { state -> CheckedContinuation<String, Error>? in
                        guard !state.resumed else { return nil }
                        state.resumed = true
                        state.task = nil
                        let c = state.continuation
                        state.continuation = nil
                        return c
                    }
                    cont?.resume(returning: result.bestTranscription.formattedString)
                }
                let alreadyCancelled = box.lock.withLock { state -> Bool in
                    if state.resumed { return true }
                    state.task = recognitionTask
                    return false
                }
                if alreadyCancelled {
                    recognitionTask.cancel()
                }
            }
        } onCancel: {
            let (cont, taskToCancel) = box.lock.withLock { state -> (CheckedContinuation<String, Error>?, SFSpeechRecognitionTask?) in
                let t = state.task
                state.task = nil
                guard !state.resumed else { return (nil, t) }
                state.resumed = true
                let c = state.continuation
                state.continuation = nil
                return (c, t)
            }
            taskToCancel?.cancel()
            cont?.resume(throwing: CancellationError())
        }
    }
}
