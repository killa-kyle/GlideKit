import Foundation

/// Optional read-only hint for adapters streaming GlideEngineCommand JSON.
/// Never authorizes a launch, focus change, input, or sharing. Discard on
/// cancellation and independently resolve the committed destination.
public struct GlideDestinationPreview: Sendable {
    private struct Header: Decodable {
        let command: GlideEngineCommand.Kind
        let destination: String
    }
    private var prefix = Data()
    private var depth = 0
    private var quoted = false
    private var escaped = false
    private var finished = false
    public init() {}

    /// At most one hint per response. Inspect only the early header. The
    /// original stream and the complete decision are never truncated.
    public mutating func append(_ fragment: String) -> String? {
        guard !finished else { return nil }
        defer { if finished { prefix = Data() } }
        for byte in fragment.utf8 {
            guard prefix.count < 4096 else { finished = true; return nil }
            if quoted {
                if escaped { escaped = false }
                else if byte == 92 { escaped = true }
                else if byte == 34 { quoted = false }
            } else {
                if depth == 1 && (byte == 44 || byte == 125),
                   let header = try? JSONDecoder().decode(Header.self, from: prefix + Data([125])) {
                    finished = true
                    let name = header.destination
                    guard [.open, .inspect, .openKeys, .openKeysAndReturn, .openKeySeries,
                           .draft, .draftAndFinish].contains(header.command),
                          !name.isEmpty, name.count <= 120, !name.contains("/"),
                          name.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
                    return name
                }
                switch byte {
                case 34: quoted = true
                case 123, 91: depth += 1
                case 125, 93:
                    depth -= 1
                    if depth <= 0 { finished = true; return nil }
                default: break
                }
            }
            prefix.append(byte)
        }
        return nil
    }
}
