import Foundation

/// Extends a transcript with the audio recorded after it was made.
///
/// Soniox numbers speakers from scratch in every file, so the new upload
/// re-sends the last `overlapSeconds` of transcribed speech. Both transcripts
/// cover that stretch, which is what maps new speaker numbers to old ones.
nonisolated enum TranscriptExtension {
  static let overlapSeconds: Double = 120
  /// Shorter tails are the recorder's stop delay, not speech worth a request.
  static let minimumNewSeconds: Double = 2

  struct Base: Sendable {
    let document: TranscriptDocument
    let tokens: TranscriptTokens
    let speechEndSeconds: Double

    /// Counted back from the last word, not the end of the audio, so a silent
    /// stretch cannot leave the overlap with nobody to match.
    var resumeSeconds: Double? {
      let start = speechEndSeconds - overlapSeconds
      return start > 0 ? start : nil
    }

    func newSeconds(in duration: Double?) -> Double {
      guard let duration else { return 0 }
      let new = duration - (tokens.coveredSeconds ?? speechEndSeconds)
      return new >= minimumNewSeconds ? new : 0
    }
  }

  @concurrent
  static func loadBase(in directory: URL) async -> Base? {
    guard let document = TranscriptDocument.load(for: directory),
      let tokens = TranscriptTokens.load(for: directory), tokens.belongs(to: document),
      let endMs = tokens.tokens.last(where: { $0.endMs != nil })?.endMs
    else { return nil }
    return Base(document: document, tokens: tokens, speechEndSeconds: endMs / 1000)
  }

  @concurrent
  static func extend(
    in directory: URL, with new: TranscriptDocument, from startSeconds: Double
  ) async throws -> TranscriptDocument {
    // Saving the tail alone would replace a good transcript with a fragment.
    guard let base = await loadBase(in: directory), let newTokens = new.fetchedTokens else {
      throw TranscriptionError.transcriptionFailed("the transcript to extend is gone")
    }
    var document = TranscriptDocument(
      tokens: merge(base.tokens.tokens, newTokens.tokens, offsetMs: startSeconds * 1000),
      language: base.document.language ?? new.language, createdAt: new.createdAt)
    document.provider = new.provider
    document.model = new.model
    return document
  }

  static func merge(
    _ old: [TranscriptToken], _ new: [TranscriptToken], offsetMs: Double
  ) -> [TranscriptToken] {
    let speakers = speakerMap(old: old, new: new, offsetMs: offsetMs)
    let shifted = new.map {
      TranscriptToken(
        text: $0.text, startMs: $0.startMs.map { $0 + offsetMs },
        endMs: $0.endMs.map { $0 + offsetMs }, speaker: speakers[$0.speaker] ?? $0.speaker)
    }
    let seam = seamMs(in: old, overlapStartMs: offsetMs)
    func fromSeam(_ token: TranscriptToken) -> Bool { (token.startMs ?? -1) >= seam }
    guard let resume = shifted.firstIndex(where: fromSeam) else { return old }
    let kept = old.prefix(upTo: old.firstIndex(where: fromSeam) ?? old.endIndex)
    return Array(kept + shifted.suffix(from: resume))
  }

  /// The longest pause in the overlap, clear of both edges: the old transcript
  /// may end mid-word and the new one may start mid-word.
  private static func seamMs(in old: [TranscriptToken], overlapStartMs: Double) -> Double {
    let overlapMs = overlapSeconds * 1000
    let window = (overlapStartMs + overlapMs * 0.1)...(overlapStartMs + overlapMs * 0.9)
    var seam = overlapStartMs + overlapMs / 2
    var longest = 0.0
    for (previous, next) in zip(old, old.dropFirst()) {
      guard let end = previous.endMs, let start = next.startMs, window.contains(end),
        window.contains(start), start - end > longest
      else { continue }
      longest = start - end
      seam = (start + end) / 2
    }
    return seam
  }

  /// Pairs speakers by how long they talk at the same moment in both
  /// transcripts, best match first. Anyone unmatched gets an unused number.
  private static func speakerMap(
    old: [TranscriptToken], new: [TranscriptToken], offsetMs: Double
  ) -> [Int: Int] {
    struct Pair: Hashable { let new, old: Int }
    var shared: [Pair: Double] = [:]
    let overlap = old.filter { ($0.endMs ?? 0) > offsetMs }
    let oldEnd = overlap.compactMap(\.endMs).max() ?? 0
    for token in new {
      guard let start = token.startMs.map({ $0 + offsetMs }), start < oldEnd,
        let end = token.endMs.map({ $0 + offsetMs })
      else { continue }
      for other in overlap {
        guard let otherStart = other.startMs, let otherEnd = other.endMs else { continue }
        let common = min(end, otherEnd) - max(start, otherStart)
        if common > 0 { shared[Pair(new: token.speaker, old: other.speaker), default: 0] += common }
      }
    }
    var map: [Int: Int] = [:]
    var taken = Set<Int>()
    let ranked = shared.sorted {
      ($0.value, $1.key.new, $1.key.old) > ($1.value, $0.key.new, $0.key.old)
    }
    for (pair, _) in ranked where map[pair.new] == nil && !taken.contains(pair.old) {
      map[pair.new] = pair.old
      taken.insert(pair.old)
    }
    var next = (old.map(\.speaker).max() ?? 0) + 1
    for speaker in Set(new.map(\.speaker)).sorted() where map[speaker] == nil {
      map[speaker] = next
      next += 1
    }
    return map
  }
}
