import Foundation
import CoreFoundation

nonisolated enum AnkiConnectResponse {
    enum Failure: LocalizedError {
        case invalidResponse, unsupportedVersion, missingOptions, rejected(String)
        var errorDescription: String? {
            switch self {
            case .invalidResponse: "AnkiConnect returned an invalid response."
            case .unsupportedVersion: "AnkiConnect version 6 or newer is required. Update the add-on and restart Anki."
            case .missingOptions: "No usable decks or note types were returned. Open your profile in Anki and try again."
            case .rejected(let reason): reason
            }
        }
    }
    static func result(data: Data, response: URLResponse) throws -> Any {
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              let envelope = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let error = envelope["error"], let result = envelope["result"] else { throw Failure.invalidResponse }
        if let reason = error as? String { throw Failure.rejected(reason) }
        guard error is NSNull else { throw Failure.invalidResponse }
        return result
    }
    static func requireVersionSix(_ result: Any?) throws {
        guard try positiveInteger(result) >= 6 else { throw Failure.unsupportedVersion }
    }
    static func noteID(_ result: Any?) throws -> Int64 { try positiveInteger(result) }

    static func isDuplicate(_ result: Any?) -> Bool {
        // A missing model, an invalid field and a duplicate all return canAdd=false.
        guard let entries = result as? [[String: Any]], entries.count == 1,
              let item = entries.first, item["canAdd"] as? Bool == false,
              let reason = item["error"] as? String else { return false }
        return reason.localizedCaseInsensitiveContains("duplicate")
    }

    private static func positiveInteger(_ result: Any?) throws -> Int64 {
        guard let number = result as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              number.int64Value > 0, number.decimalValue == Decimal(number.int64Value) else { throw Failure.invalidResponse }
        return number.int64Value
    }
    static func storedFilename(_ result: Any?, expected: String) throws {
        guard !expected.isEmpty, let filename = result as? String, filename == expected else { throw Failure.invalidResponse }
    }
}
