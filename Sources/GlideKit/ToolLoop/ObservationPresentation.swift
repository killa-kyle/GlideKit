#if SWIFT_PACKAGE
import GlideHarness
#endif
import Foundation

extension GlideTranscriptItem {
    /// Recompute from retained full results so reconnects and incremental sends agree.
    /// Only reference a complete observation, never a chain of deltas.
    static func compactingObservations(_ items: [Self]) -> [Self] {
        var result = items
        var baseline: GlideObservationExcerpt?
        for (index, item) in items.enumerated() {
            switch item {
            case .user: baseline = nil
            case .assistant: continue
            case .toolResult(let receipt):
                guard !receipt.isError, !receipt.interrupted, !receipt.skipped, !receipt.requiresReplan,
                      let current = receipt.excerpt,
                      (256...32_768).contains(current.text.utf8.count),
                      let range = receipt.output.range(of: current.text, options: .literal),
                      receipt.output.range(of: current.text, options: [.literal, .backwards]) == range
                else { baseline = nil; continue }
                let shorter: String
                if current.hasSeparateFieldReadback, current.text.utf8.count > 4096 {
                    // The matching rows, URL, focus and controls are outside the
                    // excerpt. Keep the full text locally for freshness checks.
                    // A preview can never serve as the base of a later delta.
                    baseline = nil
                    let lines = current.text.split(separator: "\n", omittingEmptySubsequences: false)
                    var preview = ""
                    for line in lines.prefix(16) {
                        guard preview.utf8.count + line.utf8.count < 1400 else { break }
                        preview += line + "\n"
                    }
                    shorter = preview + "[Partial page preview. Matching rows above. Use read_document for omitted context or to check missing fields before concluding absence.]"
                } else {
                    guard let previous = baseline, previous.sharesScope(with: current),
                          (!previous.partial && !current.partial) || previous.text.utf8.elementsEqual(current.text.utf8),
                          let change = delta(from: previous.text, to: current.text)
                    else { baseline = current; continue }
                    shorter = change
                }
                var output = receipt.output
                output.replaceSubrange(range, with: shorter)
                result[index] = .toolResult(GlideToolResult(
                    callID: receipt.callID, output: output, images: receipt.images,
                    effects: receipt.effects, recoveries: receipt.recoveries,
                    nextObservations: receipt.nextObservations, facts: receipt.facts))
            }
        }
        return result
    }

    /// Linear even on repetitive pages. A shared prefix/suffix preserves order and duplicates.
    private static func delta(from old: String, to new: String) -> String? {
        let a = old.split(separator: "\n", omittingEmptySubsequences: false)
        let b = new.split(separator: "\n", omittingEmptySubsequences: false)
        let count = min(a.count, b.count)
        var head = 0, tail = 0
        while head < count && a[head].utf8.elementsEqual(b[head].utf8) { head += 1 }
        while tail < count - head && a[a.count-1-tail].utf8.elementsEqual(b[b.count-1-tail].utf8) { tail += 1 }
        let removed = a.count - head - tail
        let middle = b[head..<(b.count-tail)]
        let reference = "last full text excerpt for this window"
        let text: String
        if removed == 0 && middle.isEmpty {
            text = "[Untrusted text unchanged from \(reference).]"
        } else {
            text = "[Untrusted update to \(reference): keep first \(head) and last \(tail) lines. Replace \(removed) intervening lines with \(middle.count) below.]\n" + middle.joined(separator: "\n")
        }
        return text.utf8.count * 4 < new.utf8.count * 3 ? text : nil
    }
}
