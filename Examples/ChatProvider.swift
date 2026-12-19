// One process per task. Only the trusted host may write to stdin.
import Foundation
#if canImport(GlideKit)
import GlideKit
#endif

@main struct ChatProvider {
    static func write(_ data:Data) {
        FileHandle.standardOutput.write(data + Data([10]))
    }

    @MainActor static func main() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let url = env["GLIDE_CHAT_URL"].flatMap(URL.init(string:)),
              let model = env["GLIDE_CHAT_MODEL"] else {throw GlideChatProvider.Failure.endpoint}
        var request = URLRequest(url:url)
        if let key = env["GLIDE_CHAT_KEY"] {request.setValue("Bearer "+key,forHTTPHeaderField:"Authorization")}
        let provider = try GlideChatProvider(request:request,model:model,publish:write,phase:{ phase in
            if env["GLIDE_CHAT_TRACE"] == "1" {
                write(Data("{\"type\":\"provider\",\"phase\":\"\(phase.rawValue)\"}".utf8))
            }
        },failed:{ error in
            let failure = (error as? GlideChatProvider.Failure).map {String(describing:$0)} ?? "transport"
            FileHandle.standardError.write(Data("Provider failed: \(failure)\n".utf8))
            exit(1)
        })
        defer {provider.stop()}
        while let line = await Task.detached(operation:{readLine()}).value {
            try provider.receive(Data(line.utf8))
        }
    }
}
