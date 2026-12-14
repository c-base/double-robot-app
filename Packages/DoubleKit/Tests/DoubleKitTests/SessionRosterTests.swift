import Testing
@testable import DoubleKit

@Suite struct SessionRosterTests {
    let t0 = ContinuousClock.now
    let open = SessionRoster.Access(requireCode: false, code: "")
    let coded = SessionRoster.Access(requireCode: true, code: "1234")

    private func join(
        _ roster: inout SessionRoster, _ id: ClientID, key: String? = nil, code: String? = nil, want: Bool = true,
        access: SessionRoster.Access? = nil, remote: String? = "10.0.0.2", at offset: Duration = .zero
    ) -> SessionRoster.JoinResult {
        roster.join(id: id, clientKey: key ?? "key-\(id)", name: "n-\(id)", code: code, wantControl: want,
                    access: access ?? open, remoteAddress: remote, now: t0 + offset)
    }

    @Test func firstWantingControlDrives() {
        var roster = SessionRoster()
        #expect(join(&roster, "a", want: false) == .accepted(role: .viewer, change: nil, replaced: nil))
        #expect(join(&roster, "b") == .accepted(role: .driver, change: .init(previous: nil, current: "b", reason: .joined), replaced: nil))
        #expect(join(&roster, "c") == .accepted(role: .viewer, change: nil, replaced: nil))
        #expect(roster.driverID == "b")
        #expect(roster.role(of: "c") == .viewer)
        #expect(roster.remoteCount == 3)
    }

    @Test func driverLeavingPromotesNobody() {
        var roster = SessionRoster()
        _ = join(&roster, "a")
        _ = join(&roster, "b")
        #expect(roster.leave("a", now: t0) == .init(previous: "a", current: nil, reason: .left))
        #expect(roster.driverID == nil)
        #expect(roster.role(of: "b") == .viewer)
        #expect(roster.leave("b", now: t0) == nil)
    }

    @Test func takeover() {
        var roster = SessionRoster()
        _ = join(&roster, "a")
        _ = join(&roster, "b")
        #expect(roster.takeControl("b", allowTakeover: false) == .failure(.takeoverDisabled))
        #expect(roster.driverID == "a")
        #expect(roster.takeControl("b", allowTakeover: true) == .success(.init(previous: "a", current: "b", reason: .takeover)))
        #expect(roster.takeControl("b", allowTakeover: true) == .success(nil))
        #expect(roster.releaseControl("a") == nil)
        #expect(roster.releaseControl("b") == .init(previous: "b", current: nil, reason: .released))
        // Nobody drives: taking control is allowed even with takeover off.
        #expect(roster.takeControl("a", allowTakeover: false) == .success(.init(previous: nil, current: "a", reason: .takeover)))
    }

    @Test func reclaimWithinGrace() {
        var roster = SessionRoster(reclaimGrace: .seconds(15))
        _ = join(&roster, "a", key: "tab-1")
        _ = join(&roster, "b", key: "tab-2")
        roster.leave("a", now: t0 + .seconds(1))
        // Even without wantControl, the same clientKey gets the driver role back.
        #expect(join(&roster, "a2", key: "tab-1", want: false, at: .seconds(10))
            == .accepted(role: .driver, change: .init(previous: nil, current: "a2", reason: .reclaimed), replaced: nil))
    }

    @Test func noReclaimAfterGraceOrIfSomeoneElseDrives() {
        var late = SessionRoster(reclaimGrace: .seconds(15))
        _ = join(&late, "a", key: "tab-1")
        late.leave("a", now: t0)
        #expect(join(&late, "a2", key: "tab-1", want: false, at: .seconds(16)) == .accepted(role: .viewer, change: nil, replaced: nil))

        var taken = SessionRoster(reclaimGrace: .seconds(15))
        _ = join(&taken, "a", key: "tab-1")
        _ = join(&taken, "b", key: "tab-2")
        taken.leave("a", now: t0)
        _ = taken.takeControl("b", allowTakeover: true)
        #expect(join(&taken, "a2", key: "tab-1", at: .seconds(2)) == .accepted(role: .viewer, change: nil, replaced: nil))
        #expect(taken.driverID == "b")
    }

    @Test func sameKeyReplacesStaleConnection() {
        var roster = SessionRoster()
        _ = join(&roster, "a", key: "tab-1")
        _ = join(&roster, "b", key: "tab-2")
        // Tab 1 reconnects before its old socket timed out.
        #expect(join(&roster, "a2", key: "tab-1", at: .seconds(1))
            == .accepted(role: .driver, change: .init(previous: "a", current: "a2", reason: .reclaimed), replaced: "a"))
        #expect(roster.member("a") == nil)
        #expect(roster.remoteCount == 2)
        // A replaced viewer just goes away.
        #expect(join(&roster, "b2", key: "tab-2", want: false) == .accepted(role: .viewer, change: nil, replaced: "b"))
    }

    @Test func accessCode() {
        var roster = SessionRoster()
        #expect(join(&roster, "a", code: nil, access: coded) == .rejected(.badCode))
        #expect(join(&roster, "a", code: "0000", access: coded) == .rejected(.badCode))
        #expect(join(&roster, "a", code: "1234", access: coded) == .accepted(role: .driver, change: .init(previous: nil, current: "a", reason: .joined), replaced: nil))
        #expect(roster.remoteCount == 1)
        // An empty configured code never matches.
        #expect(join(&roster, "b", code: "", access: .init(requireCode: true, code: "")) == .rejected(.badCode))
    }

    @Test func wrongCodesLockOutAnAddress() {
        var roster = SessionRoster()
        for i in 0..<5 {
            #expect(join(&roster, ClientID("x\(i)"), code: "0000", access: coded, remote: "10.0.0.66", at: .seconds(Double(i))) == .rejected(.badCode))
        }
        // Now even the right code is refused from that address, but not from another one.
        #expect(join(&roster, "x5", code: "1234", access: coded, remote: "10.0.0.66", at: .seconds(10)) == .rejected(.badCode))
        #expect(join(&roster, "y", code: "1234", access: coded, remote: "10.0.0.7", at: .seconds(10)) != .rejected(.badCode))
        // After the window, it works again.
        #expect(join(&roster, "x6", code: "1234", access: coded, remote: "10.0.0.66", at: .seconds(70)) != .rejected(.badCode))
    }

    @Test func manyWrongCodesFromManyAddressesLockEveryone() {
        var roster = SessionRoster()
        // 21 wrong codes from 21 addresses: none of them hits the per-address limit.
        for i in 0...20 {
            #expect(join(&roster, ClientID("x\(i)"), code: "0000", access: coded, remote: "10.0.1.\(i)", at: .seconds(Double(i))) == .rejected(.badCode))
        }
        #expect(roster.codeEntryLocked(now: t0 + .seconds(21)))
        // Locked for 60 s: even the right code from a fresh address is refused.
        #expect(join(&roster, "y", code: "1234", access: coded, remote: "10.0.2.1", at: .seconds(25)) == .rejected(.badCode))
        #expect(join(&roster, "y", code: "1234", access: coded, remote: "10.0.2.1", at: .seconds(79)) == .rejected(.badCode))
        // Joins without a code check aren't affected.
        #expect(join(&roster, "z", access: open, at: .seconds(30)) != .rejected(.badCode))
        // Afterwards the right code works again.
        #expect(!roster.codeEntryLocked(now: t0 + .seconds(81)))
        #expect(join(&roster, "y", code: "1234", access: coded, remote: "10.0.2.1", at: .seconds(81)) != .rejected(.badCode))
    }

    @Test func twentyWrongCodesAMinuteDontLock() {
        var roster = SessionRoster()
        for i in 0..<20 {
            _ = join(&roster, ClientID("x\(i)"), code: "0000", access: coded, remote: "10.0.1.\(i)", at: .seconds(Double(i)))
        }
        #expect(!roster.codeEntryLocked(now: t0 + .seconds(20)))
        // Old failures age out of the window, so a slow trickle never locks.
        _ = join(&roster, "late", code: "0000", access: coded, remote: "10.0.3.1", at: .seconds(65))
        #expect(!roster.codeEntryLocked(now: t0 + .seconds(65)))
        #expect(join(&roster, "y", code: "1234", access: coded, remote: "10.0.2.1", at: .seconds(66)) != .rejected(.badCode))
    }

    @Test func localPad() {
        var roster = SessionRoster()
        _ = join(&roster, "a")
        roster.joinLocal(id: .localPad, name: "iPad", now: t0)
        #expect(roster.remoteCount == 1)
        #expect(roster.takeControl(.localPad, allowTakeover: true) == .success(.init(previous: "a", current: .localPad, reason: .takeover)))
        // The local pad leaving leaves no reclaim ticket.
        roster.leave(.localPad, now: t0)
        #expect(join(&roster, "b", key: "local:local-ipad", want: false) == .accepted(role: .viewer, change: nil, replaced: nil))
    }
}
