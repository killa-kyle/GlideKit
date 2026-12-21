#if SWIFT_PACKAGE
import GlideHarness
#endif
import Foundation
import CoreFoundation

/// Provider-reported quantities for one completed response. Missing fields
/// stay unknown. Token counts are never converted to subscription credits.
public struct GlideResponseUsage:Sendable,Equatable {
    public let inputTokens:Int?
    public let outputTokens:Int?
    public let cachedInputTokens:Int?
    public let reasoningTokens:Int?
    public let totalTokens:Int?
    public let cost:Decimal?
    public let credits:Decimal?
    public let remainingCredits:Decimal?

    public init(response:[String:Any]) {
        let usage = response["usage"] as? [String:Any] ?? [:]
        func decimal(_ value:Any?) -> Decimal? {
            guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                  number.doubleValue.isFinite, number.doubleValue >= 0 else {return nil}
            return Decimal(string:number.stringValue,locale:Locale(identifier:"en_US_POSIX"))
        }
        func count(_ value:Any?) -> Int? {
            guard let n = decimal(value) else {return nil}
            let i = NSDecimalNumber(decimal:n).intValue
            return i >= 0 && Decimal(i) == n ? i : nil
        }
        inputTokens = count(usage["input_tokens"])
        outputTokens = count(usage["output_tokens"])
        totalTokens = count(usage["total_tokens"])
        cachedInputTokens = count((usage["input_tokens_details"] as? [String:Any])?["cached_tokens"])
        reasoningTokens = count((usage["output_tokens_details"] as? [String:Any])?["reasoning_tokens"])
        cost = decimal(usage["cost"])
        credits = decimal(usage["credits"])
        remainingCredits = decimal(usage["remaining_credits"])
    }
}

extension GlideResponseUsage {
    /// The caller supplies one rate card, in a single unit (credits or money).
    /// Cached input is part of input. Reasoning is already included in output.
    public func estimatePerMillion(input:Decimal,cached:Decimal,output:Decimal) -> Decimal? {
        guard let read = inputTokens, let reused = cachedInputTokens, let written = outputTokens,
              reused <= read, input >= 0, cached >= 0, output >= 0 else {return nil}
        let prompt = Decimal(read-reused)*input + Decimal(reused)*cached
        return (prompt + Decimal(written)*output)/1_000_000
    }
}
