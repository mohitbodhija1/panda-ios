//
//  AddFriendViewModel.swift
//  PandaSplit - Bill Splitter & Group Expense Tracker
//

import Foundation
import Observation

@Observable
@MainActor
final class AddFriendViewModel {
    enum InviteMode: String, CaseIterable, Identifiable {
        case email = "Email"
        case phone = "Phone"

        var id: String { rawValue }
    }

    var inviteMode: InviteMode = .email
    var name: String = ""
    var email: String = ""
    var phone: String = ""
    var isSubmitting: Bool = false
    var errorMessage: String?

    var canSubmit: Bool {
        guard !isSubmitting else { return false }
        switch inviteMode {
        case .email:
            let trimmed = email.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.contains("@") && trimmed.contains(".")
        case .phone:
            return (try? PhoneNumberNormalizer.normalize(phone)) != nil
        }
    }

    var successMessage: String {
        switch inviteMode {
        case .email: return "Invite sent successfully"
        case .phone: return "Friend request created"
        }
    }

    private let service = FriendsService.shared

    func submit() async -> Bool {
        guard canSubmit else { return false }
        isSubmitting = true
        errorMessage = nil
        defer { isSubmitting = false }

        do {
            switch inviteMode {
            case .email:
                try await service.invite(channel: .email, target: email.trimmingCharacters(in: .whitespacesAndNewlines))
            case .phone:
                guard let normalizedPhone = try PhoneNumberNormalizer.normalize(phone) else {
                    throw AppError.validation("Enter a phone number.")
                }
                try await service.invite(channel: .phone, target: normalizedPhone)
            }
            return true
        } catch {
            errorMessage = AppError.wrap(error).errorDescription
            return false
        }
    }
}
