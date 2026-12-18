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
        let point = locale.decimalSeparator ?? "."
        let group = locale.groupingSeparator ?? ","
        guard point != group, !point.isEmpty, !group.isEmpty else {return nil}
        let d = NSRegularExpression.escapedPattern(for:point)
        let g = NSRegularExpression.escapedPattern(for:group)
        let pattern = #"(?<![\p{L}\d.,+\-])[-+]?(?:[0-9]{1,3}(?:"# + g +
            #"[0-9]{3})+|[0-9]+)(?:"# + d + #"[0-9]+)?(?![\p{L}\d.,%])"#
        var parsed = [String:Decimal]()
        for (name,line) in readings {
            let text = line.replacingOccurrences(of:"−",with:"-")
            guard let range = text.range(of:pattern,options:.regularExpression) else {return nil}
            let rest = text.replacingCharacters(in:range,with:" ")
            guard rest.rangeOfCharacter(from:.decimalDigits) == nil,
                  !rest.contains("%"), !rest.contains("-"), !rest.contains("+") else {return nil}
            let token = String(text[range]).replacingOccurrences(of:group,with:"")
                .replacingOccurrences(of:point,with:".")
            guard token.count <= 32, let value = Decimal(string:token,locale:Locale(identifier:"en_US_POSIX")),
                  !value.isNaN else {return nil}
            parsed[name] = value
        }
        values = parsed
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
