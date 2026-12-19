import Foundation

/// A provider selects an operation, never supplies its operands. Only use
/// readings with comparable units and unambiguous decimal notation.
public struct GlideReadingReduction:Sendable {
    public enum Operation:String,CaseIterable,Sendable {
        case highest,lowest,absoluteDifference,sum
    }
    public let values:[String:Decimal]

    /// Accept one plain decimal per source. Reject ranges, multiple numbers,
    /// abbreviated magnitudes, percentages, and ambiguous separators.
    public init?(readings:[String:String],locale:Locale = .current) {
        guard readings.count >= 2 else {return nil}
        var parsed = [String:Decimal]()
        for (name,line) in readings {
            guard let value = Self.value(line,locale:locale) else {return nil}
            parsed[name] = value
        }
        values = parsed
    }

    private static func value(_ line:String,locale:Locale) -> Decimal? {
        let point = locale.decimalSeparator ?? "."
        let group = locale.groupingSeparator ?? ","
        guard point != group, !point.isEmpty, !group.isEmpty else {return nil}
        let d = NSRegularExpression.escapedPattern(for:point)
        let g = NSRegularExpression.escapedPattern(for:group)
        let pattern = #"(?<![\p{L}\d.,+\-])[-+]?(?:[0-9]{1,3}(?:"# + g +
            #"[0-9]{3})+|[0-9]+)(?:"# + d + #"[0-9]+)?(?![\p{L}\d.,%])"#
        let text = line.replacingOccurrences(of:"−",with:"-")
        guard let range = text.range(of:pattern,options:.regularExpression) else {return nil}
        let rest = text.replacingCharacters(in:range,with:" ")
        guard rest.rangeOfCharacter(from:.decimalDigits) == nil,
              !rest.contains("%"), !rest.contains("-"), !rest.contains("+") else {return nil}
        let token = String(text[range]).replacingOccurrences(of:group,with:"")
            .replacingOccurrences(of:point,with:".")
        guard token.count <= 32, let value = Decimal(string:token,locale:Locale(identifier:"en_US_POSIX")),
              !value.isNaN else {return nil}
        return value
    }

    public func result(_ operation:Operation) -> String? {
        guard var low = values.values.min(), var high = values.values.max() else {return nil}
        var total = Decimal.zero
        switch operation {
        case .highest,.lowest:
            let selected = operation == .highest ? high : low
            let labels = values.keys.filter {values[$0] == selected}.sorted().joined(separator:", ")
            return (operation == .highest ? "Highest" : "Lowest")+" — "+labels+" ("+String(describing:selected)+")"
        case .absoluteDifference:
            guard values.count == 2, NSDecimalSubtract(&total,&high,&low,.plain) == .noError else {return nil}
            return "Absolute difference — "+String(describing:total)
        case .sum:
            for var value in values.values {
                var previous = total
                guard NSDecimalAdd(&total,&previous,&value,.plain) == .noError else {return nil}
            }
            return "Sum — "+String(describing:total)
        }
    }
}

extension GlideReadingReduction {
    /// Independent numerical evidence only. The provider determines relevance,
    /// units and what the user requested. Never use comparisons as commands.
    public struct VisibleNumbers:Sendable {
        private let anchors:[Decimal]
        private let locale:Locale

        /// Require agreement between visible OCR tokens and local document
        /// text. Never expose the rest of the document to the provider.
        public init?(visible:[String],document:String,locale:Locale = .current) {
            guard let regex = try? NSRegularExpression(pattern:#"(?<![\p{L}\d.,+\-])[-+]?[0-9]+(?:[.,][0-9]+)*(?![\p{L}\d%]|[.,]\d)"#) else {return nil}
            func tokens(_ text:String) -> Set<String> {
                let text = text.replacingOccurrences(of:"−",with:"-")
                return Set(regex.matches(in:text,range:NSRange(text.startIndex...,in:text)).compactMap {
                    guard let range = Range($0.range,in:text) else {return nil}
                    return String(text[range])
                })
            }
            let common = tokens(visible.joined(separator:"\n")).intersection(tokens(document))
            guard (1...12).contains(common.count) else {return nil}
            let values = common.compactMap {Self.value($0,locale:locale)}
            guard values.count == common.count else {return nil}
            anchors = Set(values).sorted()
            self.locale = locale
        }

        private static func value(_ text:String,locale:Locale) -> Decimal? {
            GlideReadingReduction.value(text,locale:locale)
        }

        /// Accept a single static reading. Omit ambiguous or mixed sources.
        public func comparisons(source:[String]) -> String? {
            let lines = source.filter {$0.contains(where:{$0.isNumber})}
            guard lines.count == 1, let number = Self.value(lines[0],locale:locale) else {return nil}
            return anchors.map { value in
                let relation = number == value ? "=" : (number < value ? "<" : ">")
                return "\(number) \(relation) \(value)"
            }.joined(separator:", ")
        }
    }
}
