import Foundation

/// Shared local voice controls. A spoken confirmation is never an approval.
public enum GlideSpokenCommand: Equatable {
    case stopListening, cancel, newConversation, confirmation, request

    public init(_ words: String) {
        switch words.lowercased().trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters)) {
        case "stop listening", "stop voice", "turn off voice": self = .stopListening
        case "stop", "stop glide", "cancel": self = .cancel
        case "new conversation", "forget this conversation", "clear conversation": self = .newConversation
        case "yes", "approve", "apply", "apply this step", "go ahead", "send once": self = .confirmation
        default: self = .request
        }
    }
}
