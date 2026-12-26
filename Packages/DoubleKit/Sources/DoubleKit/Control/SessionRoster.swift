/// Who is connected and who drives. Pure state machine; time is passed in.
///
/// Rules (architecture plan, decision 5):
/// - The first client that joins with `wantControl` while nobody drives becomes the driver.
/// - When the driver leaves, nobody is promoted. Its `clientKey` may reclaim the driver role
///   within `reclaimGrace`, if nobody else has taken control meanwhile.
/// - A join with the `clientKey` of a member that's still connected (a reload before the old
///   socket timed out) replaces that member, and inherits the driver role if it had it.
/// - `takeControl` is immediate when `allowTakeover` is on or nobody drives.
/// - With `requireCode`, a wrong code is rejected; 5 wrong codes from one address within
///   60 s lock that address out for the rest of the window. More than 20 wrong codes within 60 s
///   from all addresses together (an attacker with many addresses) refuse every code-checked join,
///   right code or not, for the next 60 s.
public struct SessionRoster: Sendable {
    public typealias Instant = ContinuousClock.Instant

    public struct Member: Sendable, Equatable {
        public var id: ClientID
        public var clientKey: String
        public var name: String?
        public var isLocal: Bool
        public var joinedAt: Instant
    }

    public struct Access: Sendable, Equatable {
        public var requireCode: Bool
        public var code: String

        public init(requireCode: Bool, code: String) {
            self.requireCode = requireCode
            self.code = code
        }
    }

    public struct DriverChange: Sendable, Equatable {
        public var previous: ClientID?
        public var current: ClientID?
        public var reason: RoleReason
    }

    public enum JoinResult: Sendable, Equatable {
        /// `replaced` is an older member with the same `clientKey` that was removed; close it.
        case accepted(role: Role, change: DriverChange?, replaced: ClientID?)
        case rejected(ErrorCode)
    }

    public var reclaimGrace: Duration
    public var maxCodeFailures = 5
    /// Wrong codes from all addresses together within `codeFailureWindow` before every attempt
    /// is refused.
    public var maxGlobalCodeFailures = 20
    public var codeFailureWindow: Duration = .seconds(60)
    /// Members in join order.
    public private(set) var members: [Member] = []
    public private(set) var driverID: ClientID?
    private var reclaimTicket: (clientKey: String, until: Instant)?
    private var codeFailures: [String: [Instant]] = [:]
    private var globalCodeFailures: [Instant] = []
    private var codeEntryLockedUntil: Instant?

    public init(reclaimGrace: Duration = .seconds(15)) {
        self.reclaimGrace = reclaimGrace
    }

    public func member(_ id: ClientID) -> Member? {
        members.first { $0.id == id }
    }

    public func role(of id: ClientID) -> Role? {
        guard member(id) != nil else { return nil }
        return id == driverID ? .driver : .viewer
    }

    /// Remote (non-local) members.
    public var remoteCount: Int { members.count { !$0.isLocal } }

    public mutating func join(
        id: ClientID, clientKey: String, name: String?, code: String?, wantControl: Bool,
        access: Access, remoteAddress: String? = nil, now: Instant
    ) -> JoinResult {
        if access.requireCode {
            pruneCodeFailures(now: now)
            if codeEntryLocked(now: now) { return .rejected(.badCode) }
            let key = remoteAddress ?? "?"
            var failures = codeFailures[key] ?? []
            if failures.count >= maxCodeFailures { return .rejected(.badCode) }
            guard let code, !access.code.isEmpty, code == access.code else {
                failures.append(now)
                codeFailures[key] = failures
                globalCodeFailures.append(now)
                if globalCodeFailures.count > maxGlobalCodeFailures {
                    codeEntryLockedUntil = now + codeFailureWindow
                    globalCodeFailures = []
                }
                return .rejected(.badCode)
            }
            codeFailures[key] = nil
        }

        var replaced: ClientID?
        var replacedWasDriver = false
        if let old = members.first(where: { $0.clientKey == clientKey && !$0.isLocal && $0.id != id }) {
            replaced = old.id
            replacedWasDriver = old.id == driverID
            members.removeAll { $0.id == old.id }
            if replacedWasDriver { driverID = nil }
        }
        members.append(Member(id: id, clientKey: clientKey, name: name, isLocal: false, joinedAt: now))

        var change: DriverChange?
        if replacedWasDriver {
            change = setDriver(id, reason: .reclaimed, previous: replaced)
        } else if driverID == nil, let ticket = reclaimTicket, ticket.clientKey == clientKey, now <= ticket.until {
            change = setDriver(id, reason: .reclaimed)
        } else if driverID == nil, wantControl {
            change = setDriver(id, reason: .joined)
        }
        return .accepted(role: id == driverID ? .driver : .viewer, change: change, replaced: replaced)
    }

    /// `true` while too many wrong codes (from all addresses) arrived within `codeFailureWindow`:
    /// every code-checked join is refused.
    public func codeEntryLocked(now: Instant) -> Bool {
        codeEntryLockedUntil.map { now < $0 } ?? false
    }

    /// Forgets failures older than the window, and addresses left without any.
    private mutating func pruneCodeFailures(now: Instant) {
        let window = codeFailureWindow
        globalCodeFailures.removeAll { now - $0 >= window }
        if let until = codeEntryLockedUntil, now >= until { codeEntryLockedUntil = nil }
        for (key, times) in codeFailures {
            let recent = times.filter { now - $0 < window }
            codeFailures[key] = recent.isEmpty ? nil : recent
        }
    }

    /// Adds the iPad's own debug pad as a member (no code check). No-op if present.
    public mutating func joinLocal(id: ClientID, name: String, now: Instant) {
        guard member(id) == nil else { return }
        members.append(Member(id: id, clientKey: "local:\(id.rawValue)", name: name, isLocal: true, joinedAt: now))
    }

    /// Keep code failures and lockouts when a mode change closes the sessions.
    mutating func clearMembers() {
        members.removeAll()
        driverID = nil
        reclaimTicket = nil
    }

    /// Removes a member. Returns the driver change if it was the driver.
    @discardableResult
    public mutating func leave(_ id: ClientID, now: Instant) -> DriverChange? {
        guard let member = member(id) else { return nil }
        members.removeAll { $0.id == id }
        guard driverID == id else { return nil }
        driverID = nil
        if !member.isLocal { reclaimTicket = (member.clientKey, now + reclaimGrace) }
        return DriverChange(previous: id, current: nil, reason: .left)
    }

    /// Makes `id` the driver. `nil` change if it already drives.
    public mutating func takeControl(_ id: ClientID, allowTakeover: Bool) -> Result<DriverChange?, ErrorCode> {
        guard member(id) != nil else { return .failure(.badMessage) }
        if driverID == id { return .success(nil) }
        if driverID != nil && !allowTakeover { return .failure(.takeoverDisabled) }
        return .success(setDriver(id, reason: .takeover))
    }

    /// Gives up the driver role. `nil` if `id` wasn't driving.
    public mutating func releaseControl(_ id: ClientID) -> DriverChange? {
        guard driverID == id else { return nil }
        driverID = nil
        return DriverChange(previous: id, current: nil, reason: .released)
    }

    private mutating func setDriver(_ id: ClientID, reason: RoleReason, previous: ClientID? = nil) -> DriverChange {
        let change = DriverChange(previous: previous ?? driverID, current: id, reason: reason)
        driverID = id
        reclaimTicket = nil
        return change
    }
}
