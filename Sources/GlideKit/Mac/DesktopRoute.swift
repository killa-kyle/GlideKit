#if SWIFT_PACKAGE
import GlideCore
#endif
import Foundation

enum Connection: String, CaseIterable {
    case ollama = "Ollama", studio = "LM Studio", localServer = "Other local"
    case chatStream = "Streaming Chat Completions"
    case duplex = "GlideKit streaming"
    case openai = "OpenAI", router = "OpenRouter", hosted = "Other HTTPS"
    var local: Bool { self == .ollama || self == .studio || self == .localServer }
    var url: String {
        switch self {
        case .ollama: return "http://127.0.0.1:11434/v1/chat/completions"
        case .studio: return "http://127.0.0.1:1234/v1/chat/completions"
        case .openai: return "https://api.openai.com/v1/chat/completions"
        case .router: return "https://openrouter.ai/api/v1/chat/completions"
        default: return ""
        }
    }
}

struct TaskRoute:Equatable {
    var pictures = false
    var apple = true
    var provider = Connection.ollama
    var custom = ""
    var model = ""
    var key = ""
    var desktopEngine = false
    var planSession:String?
}
