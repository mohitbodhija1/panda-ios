//
//  FriendsService.swift
//  PandaSplit - Bill Splitter & Group Expense Tracker
//

import Foundation
import Supabase

struct FriendWithBalance: Identifiable, Hashable {
    let profile: ProfileDTO
    let netOwed: Decimal
    let status: FriendshipStatus
    var id: UUID { profile.id }

    var isPending: Bool { status == .pending }
}

@MainActor
final class FriendsService {
    static let shared = FriendsService()

    private var db: PostgrestClient { SupabaseProvider.db }

    func friendships(status: FriendshipStatus = .accepted) async throws -> [FriendshipDTO] {
        try await db.from("friendships")
            .select()
            .eq("status", value: status.rawValue)
            .execute()
            .value
    }

    func balances() async throws -> [FriendBalanceDTO] {
        try await db.from("v_user_friend_balance")
            .select()
            .execute()
            .value
    }

    /// Pending invites that target an email/phone for which no profile exists yet.
    func pendingInvites() async throws -> [FriendInviteDTO] {
        try await db.from("friend_invites")
            .select()
            .eq("status", value: "pending")
            .order("created_at", ascending: false)
            .execute()
            .value
    }

    /// Returns counterparties for the current user, optionally including pending
    /// friendships. Balances default to zero for pending rows (no expenses yet).
    func friendsWithBalances(status: FriendshipStatus = .accepted) async throws -> [FriendWithBalance] {
        guard let me = await SupabaseProvider.currentUserId() else { throw AppError.notAuthenticated }

        async let f = friendships(status: status)
        async let b: [FriendBalanceDTO] = (status == .accepted ? balances() : .init())
        let (rels, bals) = try await (f, b)

        let counterpartIds = rels.map { $0.counterparty(of: me) }
        guard !counterpartIds.isEmpty else { return [] }

        let profiles = try await db.from("profiles")
            .select()
            .in("id", values: counterpartIds.map { $0.uuidString })
            .execute()
            .value as [ProfileDTO]
        let profileById = Dictionary(uniqueKeysWithValues: profiles.map { ($0.id, $0) })

        let balanceForCounterpart: (UUID) -> Decimal = { other in
            let pair = bals.first(where: {
                ($0.userA == me && $0.userB == other) ||
                ($0.userB == me && $0.userA == other)
            })
            return pair?.balance(for: me) ?? 0
        }

        return counterpartIds.compactMap { other in
            guard let profile = profileById[other] else { return nil }
            return FriendWithBalance(
                profile: profile,
                netOwed: balanceForCounterpart(other),
                status: status
            )
        }
    }

    /// Pending friend requests where the current user is the recipient.
    /// Routed through `rpc_friend_requests_received` (SECURITY DEFINER) so a
    /// missing `profiles_pending_friend_read` grant cannot silently empty the
    /// recipient's "Friend Requests" list.
    func incomingFriendRequests() async throws -> [FriendWithBalance] {
        let rows: [FriendRequestDTO] = try await db
            .rpc("rpc_friend_requests_received")
            .execute()
            .value

        return rows.map { req in
            let profile = ProfileDTO(
                id: req.userId,
                username: req.username,
                fullName: req.fullName,
                email: req.email,
                phone: req.phone,
                avatarUrl: req.avatarUrl,
                defaultCurrency: req.defaultCurrency,
                locale: "en_US",
                createdAt: req.createdAt,
                updatedAt: nil
            )
            return FriendWithBalance(profile: profile, netOwed: 0, status: .pending)
        }
    }

    /// Defensive sweep: ask the server to materialise any pending
    /// `friend_invites` targeting our email/phone into pending friendships.
    /// Idempotent; safe to call on every Friends-tab load. Catches cases
    /// where the `link_pending_friend_invites` auth trigger did not fire
    /// (OAuth signups, late invites, etc.).
    @discardableResult
    func claimMyFriendInvites() async throws -> Int {
        let claimed: Int = try await db
            .rpc("rpc_claim_friend_invites")
            .execute()
            .value
        return claimed
    }

    /// Date-ordered ledger of every expense + settlement between the current
    /// user and `friendId`, across all groups and 1-to-1 expenses. Powered by
    /// `rpc_friend_ledger` (SECURITY DEFINER).
    func ledger(with friendId: UUID, limit: Int = 100) async throws -> [FriendLedgerEntryDTO] {
        struct Args: Encodable {
            let p_other: UUID
            let p_limit: Int
        }
        return try await db
            .rpc("rpc_friend_ledger",
                 params: Args(p_other: friendId, p_limit: limit))
            .execute()
            .value
    }

    func invite(channel: FriendInviteChannel, target: String) async throws {
        struct Args: Encodable { let channel: String; let target: String }
        struct Result: Decodable {
            let ok: Bool
            let delivered: Bool?
        }

        let trimmedTarget = target.trimmingCharacters(in: .whitespacesAndNewlines)

        if channel == .phone {
            _ = try await db
                .rpc("rpc_invite_friend", params: Args(channel: channel.rawValue, target: trimmedTarget))
                .execute()
            return
        }

        let session: Session
        do {
            session = try await SupabaseProvider.auth.session
        } catch {
            throw AppError.notAuthenticated
        }

        do {
            let result: Result = try await SupabaseProvider.functions.invoke(
                "friend_invite_link",
                options: FunctionInvokeOptions(
                    method: .post,
                    headers: [
                        "Authorization": "Bearer \(session.accessToken)",
                        "apikey": SupabaseEnvironment.anonKey,
                    ],
                    body: Args(channel: channel.rawValue, target: trimmedTarget)
                )
            )

            if !result.ok || result.delivered != true {
                throw AppError.server("Invite email was not delivered.")
            }
        } catch let fnError as FunctionsError {
            throw Self.mapInviteError(fnError)
        } catch {
            throw AppError.wrap(error)
        }
    }

    private static func edgeFunctionJSONMessage(from data: Data) -> String? {
        struct Body: Decodable {
            let error: String?
            let stage: String?
        }
        guard !data.isEmpty else { return nil }
        if let body = try? JSONDecoder().decode(Body.self, from: data) {
            let error = body.error?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let stage = body.stage?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let parts = [stage.isEmpty ? nil : stage, error.isEmpty ? nil : error].compactMap { $0 }
            return parts.isEmpty ? nil : parts.joined(separator: ": ")
        }
        let raw = String(data: data, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return raw.isEmpty ? nil : raw
    }

    private static func mapInviteError(_ error: FunctionsError) -> AppError {
        switch error {
        case .relayError:
            return .server("Could not reach invite delivery. Check your connection and try again.")
        case .httpError(let code, let data):
            let detail = edgeFunctionJSONMessage(from: data)
            switch code {
            case 401:
                return .notAuthenticated
            case 400:
                let suffix = detail.map { ": \($0)" } ?? ""
                return .server("Invite request was rejected\(suffix).")
            case 500...599:
                let suffix = detail.map { " \($0)" } ?? ""
                return .server("Invite delivery failed\(suffix).")
            default:
                let suffix = detail.map { ": \($0)" } ?? ""
                return .server("Invite failed (HTTP \(code))\(suffix).")
            }
        }
    }

    func accept(_ otherUserId: UUID) async throws -> FriendshipDTO {
        struct Args: Encodable { let other: UUID }
        return try await db.rpc("rpc_accept_friend", params: Args(other: otherUserId))
            .single()
            .execute()
            .value
    }

    /// Withdraw an out-of-band invite (email/phone) the current user sent
    /// before the recipient signed up. The `friend_invites_owner_all` RLS
    /// policy already allows the inviter to delete their own pending row.
    func cancelInvite(_ id: UUID) async throws {
        try await db.from("friend_invites")
            .delete()
            .eq("id", value: id)
            .execute()
    }

    /// Reject a pending friend request from `otherUserId`. Implemented as a
    /// direct delete because the `friendships_pair_delete` RLS policy already
    /// allows either party in the pair to drop the row.
    func decline(_ otherUserId: UUID) async throws {
        guard let me = await SupabaseProvider.currentUserId() else { throw AppError.notAuthenticated }
        let pair = [me, otherUserId].sorted { $0.uuidString < $1.uuidString }
        try await db.from("friendships")
            .delete()
            .eq("user_a", value: pair[0])
            .eq("user_b", value: pair[1])
            .eq("status", value: "pending")
            .execute()
    }
}
