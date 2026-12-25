#if SWIFT_PACKAGE
import GlideCore
#endif
import Foundation

/// Pure arithmetic for the assistant. No expression interpreter, desktop state or input.
struct DecimalCalculation: Decodable {
    enum Operation: String, Decodable, CaseIterable { case add, subtract, multiply, divide }
    let operation: Operation
    let left, right: String

    static let tool = try! GlideToolDefinition(
        name: "calculate",
        description: "Compute left operation right. Use before writing or reporting derived quantities, including unit conversions. Pass plain decimal strings without separators or units. Round only the final result.",
        parameters: [
            "type": "object",
            "properties": [
                "operation": ["type": "string", "enum": Operation.allCases.map(\.rawValue)] as [String: Any],
                "left": ["type": "string"], "right": ["type": "string"]
            ] as [String: Any],
            "required": ["operation", "left", "right"], "additionalProperties": false
        ], isReadOnly: true)

    private func number(_ text: String) throws -> Decimal {
        guard text.utf8.count <= 40, text.wholeMatch(of: #/-?[0-9]+(?:\.[0-9]+)?/#) != nil,
              text.filter(\.isNumber).count <= 38,
              let value = Decimal(string: text, locale: Locale(identifier: "en_US_POSIX"))
        else { throw Problem("Use a plain decimal number with at most 38 digits.") }
        return value
    }

    func evaluate() throws -> String {
        var a = try number(left), b = try number(right), result = Decimal()
        let status: Decimal.CalculationError
        switch operation {
        case .add: status = NSDecimalAdd(&result, &a, &b, .plain)
        case .subtract: status = NSDecimalSubtract(&result, &a, &b, .plain)
        case .multiply: status = NSDecimalMultiply(&result, &a, &b, .plain)
        case .divide:
            guard b != 0 else { throw Problem("Cannot divide by zero.") }
            status = NSDecimalDivide(&result, &a, &b, .plain)
        }
        guard status == .noError || status == .lossOfPrecision, !result.isNaN else {
            throw Problem("Result outside decimal range.")
        }
        return (status == .lossOfPrecision ? "Approximately " : "") + NSDecimalNumber(decimal: result).stringValue
    }
}
