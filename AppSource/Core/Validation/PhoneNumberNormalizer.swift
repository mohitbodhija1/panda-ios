//
//  PhoneNumberNormalizer.swift
//  PandaSplit - Bill Splitter & Group Expense Tracker
//
//  Shared phone cleanup for profile storage and phone-based friend invites.
//

import Foundation

enum PhoneNumberNormalizer {
    static func normalize(_ raw: String) throws -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        var result = ""
        var digitCount = 0

        for (index, character) in trimmed.enumerated() {
            if character.isNumber {
                result.append(character)
                digitCount += 1
            } else if character == "+", index == 0, result.isEmpty {
                result.append(character)
            } else if character == " " || character == "-" || character == "(" || character == ")" || character == "." {
                continue
            } else {
                throw AppError.validation("Enter a valid phone number.")
            }
        }

        guard digitCount >= 7 else {
            throw AppError.validation("Enter a valid phone number.")
        }
        return result
    }
}
