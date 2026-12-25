// Embed this in a macOS app. Keep one instance per authorized conversation.
// All decisions about user consent, credentials and storage stay with the host.
import Foundation
import GlideKit

@MainActor final class EmbeddedAssistant {
    let session: GlideAssistantSession
    private let disclosure: String

    init(provider: any GlideAgentProvider, providerName: String, instructions: String,
         authorized: @escaping @MainActor () -> Bool,
         review: @escaping @MainActor (UUID, String) -> Void,
         event: @escaping @MainActor (GlideAgentEvent) -> Void) {
        let message = "Share this request, app names, window titles and observed text with \(providerName)?"
        disclosure = message
        session = GlideAssistantSession(
            provider: provider, instructions: instructions,
            voice: GlideVoiceSession(wakePhrase: "Hey Example"),
            settingsValid: authorized, onRequestApproval: review, onEvent: event
        )
        session.connectVoice { message }
    }

    func startListening() { session.voice.start() }
    func submit(_ text: String) { session.submit(text, sharingReview: disclosure) }

    // Preserve the original ID in the review UI so an old click can't approve a new request.
    func decide(_ id: UUID, allow: Bool) { session.resolveApproval(id, approved: allow) }

    func close() {
        session.voice.stop()
        session.reset()
    }
}
