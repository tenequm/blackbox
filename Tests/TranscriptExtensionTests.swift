import Foundation
import Testing

@testable import Blackbox

/// One word per second from `start`, 0.8s long, speakers alternating every 10s.
private func words(
  _ range: Range<Int>, prefix: String = "w", offset: Int = 0, speakers: (Int, Int) = (1, 2)
) -> [TranscriptToken] {
  range.map { second in
    let start = Double(second - offset) * 1000
    return TranscriptToken(
      text: " \(prefix)\(second)", startMs: start, endMs: start + 800,
      speaker: (second / 10).isMultiple(of: 2) ? speakers.0 : speakers.1)
  }
}

private func texts(_ tokens: [TranscriptToken]) -> [String] { tokens.map(\.text) }

@MainActor
@Suite("Transcript Extension")
struct TranscriptExtensionTests {
  @Test("merging keeps every word once, in order, on the recording's clock")
  func mergeIsSeamless() {
    let merged = TranscriptExtension.merge(
      words(0..<300), words(180..<400, offset: 180), offsetMs: 180_000)
    #expect(merged == words(0..<400))
  }

  @Test("renumbered speakers map back, and a newcomer gets an unused number")
  func mapsSpeakers() {
    var new = words(180..<400, offset: 180, speakers: (2, 1))
    new.append(TranscriptToken(text: " hi", startMs: 221_000, endMs: 221_500, speaker: 3))
    let merged = TranscriptExtension.merge(words(0..<300), new, offsetMs: 180_000)
    #expect(merged.dropLast() == words(0..<400)[...])
    #expect(merged.last?.speaker == 3)

    let clash = TranscriptExtension.merge(
      words(0..<300, speakers: (1, 3)),
      words(180..<400, offset: 180, speakers: (1, 2))
        + [TranscriptToken(text: " hi", startMs: 221_000, endMs: 221_500, speaker: 3)],
      offsetMs: 180_000)
    #expect(clash.last?.speaker == 4)
  }

  @Test("the join lands on the longest pause in the overlap")
  func seamPrefersPause() {
    let paused = { (tokens: [TranscriptToken], offset: Double) in
      tokens.filter { !(230_000..<235_000).contains($0.startMs! + offset) }
    }
    let merged = TranscriptExtension.merge(
      paused(words(0..<300, prefix: "old"), 0),
      paused(words(180..<400, prefix: "new", offset: 180), 180_000), offsetMs: 180_000)
    #expect(texts(merged)[228...231] == [" old228", " old229", " new235", " new236"])
  }

  @Test("an empty tail leaves the transcript as it was")
  func emptyTailKeepsOld() {
    let old = words(0..<300)
    #expect(TranscriptExtension.merge(old, words(180..<185, offset: 180), offsetMs: 180_000) == old)
  }

  private func transcribedLive() async throws -> (
    TranscriptionHarness, TranscriptionCoordinator, URL
  ) {
    let harness = try TranscriptionHarness()
    let directory = try harness.makeRecording("live")
    let coordinator = harness.makeCoordinator()
    harness.duration = 305
    await harness.service.setDocument(
      TranscriptDocument(tokens: words(0..<300), createdAt: Date(timeIntervalSince1970: 1)))
    coordinator.transcribe(recordingDirectory: directory)
    await harness.wait { TranscriptionJob.load(for: directory) == nil }
    // The words end at 299.8s, so a new part starts its upload at 179.8s.
    let tail = words(180..<400, offset: 180).map {
      TranscriptToken(
        text: $0.text, startMs: $0.startMs! + 200, endMs: $0.endMs! + 200, speaker: $0.speaker)
    }
    await harness.service.setDocument(
      TranscriptDocument(tokens: tail, createdAt: Date(timeIntervalSince1970: 2)))
    return (harness, coordinator, directory)
  }

  @Test("a new part uploads only the tail and extends the saved transcript")
  func newPartExtends() async throws {
    let (harness, coordinator, directory) = try await transcribedLive()
    #expect(await coordinator.untranscribedSeconds(in: directory) == 0)
    harness.duration = 405
    #expect(await coordinator.untranscribedSeconds(in: directory) == 100)

    coordinator.transcribe(recordingDirectory: directory, newPartOnly: true)
    await harness.wait { coordinator.finishCount(for: directory) == 2 }

    let starts = await harness.service.uploadStarts
    #expect(starts.count == 2 && starts[0] == 0 && abs(starts[1] - 179.8) < 0.001)
    let tokens = try #require(TranscriptTokens.load(for: directory))
    #expect(texts(tokens.tokens) == texts(words(0..<400)))
    #expect(tokens.coveredSeconds == 405)
    #expect(tokens.belongs(to: try #require(TranscriptDocument.load(for: directory))))
    #expect(await coordinator.untranscribedSeconds(in: directory) == 0)
  }

  @Test("transcribing all still sends the whole recording")
  func allReplaces() async throws {
    let (harness, coordinator, directory) = try await transcribedLive()
    harness.duration = 405
    coordinator.transcribe(recordingDirectory: directory)
    await harness.wait { coordinator.finishCount(for: directory) == 2 }
    #expect(await harness.service.uploadStarts == [0, 0])
    #expect(TranscriptTokens.load(for: directory)?.tokens.count == 220)
  }

  @Test("auto-transcribe extends a transcript made during the call, and skips when nothing is new")
  func automaticExtends() async throws {
    let (harness, coordinator, directory) = try await transcribedLive()
    coordinator.recordingFinished(recordingDirectory: directory)
    await harness.wait { TranscriptionJob.load(for: directory) == nil }
    #expect(await harness.service.uploadCount == 1)

    harness.duration = 405
    coordinator.recordingFinished(recordingDirectory: directory)
    await harness.wait { coordinator.finishCount(for: directory) == 2 }
    #expect(await harness.service.uploadStarts.last ?? 0 > 0)
  }

  @Test("a leftover delete marker does not stop the new part from being sent")
  func deleteMarkerIsNotReused() async throws {
    let (harness, coordinator, directory) = try await transcribedLive()
    await harness.service.setDeleteSucceeds(false)
    var marker = TranscriptionJob(fileId: "old-f", transcriptionId: "old-t")
    marker.awaitingRemoteDelete = true
    marker.save(for: directory)
    harness.duration = 405
    coordinator.recordingFinished(recordingDirectory: directory)
    await harness.wait { coordinator.finishCount(for: directory) == 2 }
    #expect(await harness.service.uploadCount == 2)
    #expect(await harness.service.deletedFileIds.contains("old-f"))
    #expect(TranscriptTokens.load(for: directory)?.coveredSeconds == 405)
  }

  @Test("a call that ends while its live transcript is running still gets its tail")
  func followsUpAfterLiveJob() async throws {
    let (harness, coordinator, directory) = try await transcribedLive()
    harness.duration = 355
    await harness.service.setHoldsUpload(true)
    coordinator.transcribe(recordingDirectory: directory, newPartOnly: true)
    await harness.wait { await harness.service.uploadsInFlight == 1 }
    harness.duration = 405
    coordinator.recordingFinished(recordingDirectory: directory)
    await harness.service.setHoldsUpload(false)
    await harness.wait { coordinator.finishCount(for: directory) == 3 }
    #expect(await harness.service.uploadCount == 3)
    #expect(TranscriptTokens.load(for: directory)?.coveredSeconds == 405)
  }

  @Test("an unreadable length is reported, not treated as nothing new")
  func unreadableLengthFails() async throws {
    let (harness, coordinator, directory) = try await transcribedLive()
    harness.duration = nil
    coordinator.transcribe(recordingDirectory: directory, newPartOnly: true)
    await harness.wait { !coordinator.status(for: directory).isActive }
    #expect(
      coordinator.status(for: directory) == .error("Could not read the recording's length"))
  }

  @Test("a resumed new part never overwrites the transcript when its base is gone")
  func missingBaseFails() async throws {
    let (harness, coordinator, directory) = try await transcribedLive()
    try TranscriptTokens.remove(for: directory)
    var job = TranscriptionJob(fileId: "f", transcriptionId: "t", newPartOnly: true)
    job.startSeconds = 179.8
    job.save(for: directory)
    let before = try Data(contentsOf: TranscriptDocument.sidecarURL(for: directory))

    coordinator.resumePendingJobs()
    await harness.wait {
      if case .error = coordinator.status(for: directory) { return true }
      return false
    }
    #expect(try Data(contentsOf: TranscriptDocument.sidecarURL(for: directory)) == before)
  }
}
