// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Base} from "./Base.t.sol";
import {StealthForwarder} from "../src/StealthForwarder.sol";
import {RelayerRegistry} from "../src/RelayerRegistry.sol";
import {RelayerParams} from "../src/RelayerParams.sol";

/// @notice Boundary tests for the challenge and receipt time windows of RelayerRegistry (C-098). Each test puts
///         one side of an edge at the last second that is still inside it and the other side one second later,
///         with the policy window W fuzzed from 0 to CHALLENGE_WINDOW_MAX and, where it matters, LATE_GRACE
///         fuzzed inside its bounds through the timelock. Edges covered:
///         - setPolicy: W == CHALLENGE_WINDOW_MAX accepted, one more rejected.
///         - challenge: deadline == now + W accepted, one less rejected; notBefore == now accepted, one more
///           rejected; another relayer's exclusivity ending now accepted, ending one second later rejected.
///         - slashCensored: execution at challengedAt + W + LATE_GRACE is on time, one second later is a fault;
///           the claim is open until challengedAt + W + CLAIM_WINDOW inclusive.
///         - proveUnexecutable: a rebuttal lands until challengedAt + W + LATE_GRACE inclusive, not after; a
///           re-challenge after a rebuttal measures the window from the new challenge.
///         - slashLate: execution at relayBy + LATE_GRACE is on time, one later is a fault; claim open until
///           relayBy + CLAIM_WINDOW inclusive; an unfunded excuse at relayBy + LATE_GRACE blocks the slash and one
///           second later does not.
///         Test code only, no contract change.
contract ChallengeTimingTest is Base {
    uint256 constant AMOUNT = 10_000e18;
    uint256 constant FEE = 50e18; // 0.5%, the policy minimum used below

    address side = makeAddr("side");

    function setUp() public override {
        super.setUp();
        _register(relayer);
        vm.signAndAttachDelegation(address(delegate), stealthPk);
    }

    // ------------------------------------------------------------ helpers

    function _grace() internal view returns (uint256) {
        return params.get(RelayerParams.Param.LATE_GRACE);
    }

    function _claimWindow() internal view returns (uint256) {
        return params.get(RelayerParams.Param.CLAIM_WINDOW);
    }

    function _windowMax() internal view returns (uint256) {
        return params.get(RelayerParams.Param.CHALLENGE_WINDOW_MAX);
    }

    /// @dev Moves LATE_GRACE to g through the timelock (inside its bounds; consistent with the default unbond delay).
    function _setGrace(uint256 g) internal {
        (uint256 lo, uint256 hi) = params.bounds(uint8(RelayerParams.Param.LATE_GRACE));
        g = bound(g, lo, hi);
        vm.prank(gov);
        bytes32 id = params.queue(RelayerParams.Kind.SET_PARAM, uint8(RelayerParams.Param.LATE_GRACE), address(0), g, 0);
        _skip(params.get(RelayerParams.Param.TIMELOCK_DELAY));
        params.execute(id);
        assertEq(_grace(), g);
    }

    function _policy(uint256 w) internal returns (uint32 win) {
        win = uint32(bound(w, 0, _windowMax()));
        vm.prank(relayer);
        registry.setPolicy(address(eph), 50, win);
    }

    function _withdrawal(uint256 nonce)
        internal
        view
        returns (StealthForwarder.Withdrawal memory w, bytes memory sig, bytes32 d)
    {
        w = _w(address(eph), AMOUNT, FEE);
        w.nonce = nonce;
        sig = _signW(w);
        d = fwd.hashWithdrawal(w);
    }

    function _challenge(StealthForwarder.Withdrawal memory w, bytes memory sig) internal returns (uint256 at) {
        vm.prank(watcher);
        registry.challenge(relayer, w, sig, _delegatePull());
        at = _now();
    }

    function _execute(StealthForwarder.Withdrawal memory w, bytes memory sig) internal {
        vm.prank(watcher);
        fwd.withdraw(w, sig, _delegatePull(), FEE, _noSponsor());
    }

    function _drain() internal {
        uint256 bal = eph.balanceOf(stealth);
        vm.prank(stealth);
        eph.transfer(side, bal);
    }

    function _bond() internal view returns (uint256 b) {
        (uint128 bond,,,,,) = registry.relayers(relayer);
        b = bond;
    }

    function _slashAmount() internal view returns (uint256) {
        return params.get(RelayerParams.Param.MIN_BOND) * params.get(RelayerParams.Param.LIVENESS_SLASH_BPS) / 10_000;
    }

    // ------------------------------------------------------------ 1. setPolicy and challenge admission

    /// @notice A policy window of exactly CHALLENGE_WINDOW_MAX is accepted, one second more is not, for any
    ///         governed value of the cap.
    function testFuzz_policyWindow_capEdge(uint256 cap) public {
        (uint256 lo, uint256 hi) = params.bounds(uint8(RelayerParams.Param.CHALLENGE_WINDOW_MAX));
        cap = bound(cap, lo, hi);
        vm.prank(gov);
        bytes32 id = params.queue(
            RelayerParams.Kind.SET_PARAM, uint8(RelayerParams.Param.CHALLENGE_WINDOW_MAX), address(0), cap, 0
        );
        _skip(2 days);
        params.execute(id);
        vm.startPrank(relayer);
        registry.setPolicy(address(eph), 50, uint32(cap));
        (, uint32 stored) = registry.policies(relayer, address(eph));
        assertEq(stored, cap);
        vm.expectRevert(RelayerRegistry.WindowTooLong.selector);
        registry.setPolicy(address(eph), 50, uint32(cap + 1));
        vm.stopPrank();
    }

    /// @notice The user's deadline must leave the whole window: deadline == now + W is accepted, now + W - 1 is not.
    function testFuzz_challenge_deadlineEdge(uint256 w, bool short) public {
        uint32 win = _policy(w);
        vm.assume(!short || win > 0);
        StealthForwarder.Withdrawal memory wd = _w(address(eph), AMOUNT, FEE);
        wd.deadline = uint64(_now() + win - (short ? 1 : 0));
        bytes memory sig = _signW(wd);
        if (short) vm.expectRevert(RelayerRegistry.PolicyNotMet.selector);
        vm.prank(watcher);
        registry.challenge(relayer, wd, sig, _delegatePull());
        if (!short) assertEq(registry.challengedAt(fwd.hashWithdrawal(wd), relayer), _now());
    }

    /// @notice notBefore == now is accepted; any later notBefore is not, since the relayer could not execute yet.
    function testFuzz_challenge_notBeforeEdge(uint256 w, uint256 later) public {
        _policy(w);
        later = bound(later, 0, 1 hours);
        StealthForwarder.Withdrawal memory wd = _w(address(eph), AMOUNT, FEE);
        wd.notBefore = uint64(_now() + later);
        bytes memory sig = _signW(wd);
        if (later > 0) vm.expectRevert(RelayerRegistry.PolicyNotMet.selector);
        vm.prank(watcher);
        registry.challenge(relayer, wd, sig, _delegatePull());
    }

    /// @notice Another relayer's exclusivity that ends now does not block a challenge; ending one second later (or
    ///         more) does. Exclusivity for the challenged relayer itself never blocks. The registry and the
    ///         forwarder agree on the edge (no NotExecutable from the dry run at exclusiveUntil == now).
    function testFuzz_challenge_exclusiveEdge(uint256 w, uint256 until, bool own) public {
        _policy(w);
        until = bound(until, 0, 1 hours);
        StealthForwarder.Withdrawal memory wd = _w(address(eph), AMOUNT, FEE);
        wd.exclusiveRelayer = own ? relayer : relayer2;
        wd.exclusiveUntil = uint64(_now() + until);
        bytes memory sig = _signW(wd);
        if (!own && until > 0) vm.expectRevert(RelayerRegistry.PolicyNotMet.selector);
        vm.prank(watcher);
        registry.challenge(relayer, wd, sig, _delegatePull());
    }

    // ------------------------------------------------------------ 2. slashCensored edges

    /// @notice Execution at challengedAt + W + LATE_GRACE is on time (NotLate); one second later is a fault and the
    ///         bond loses exactly one liveness slash.
    function testFuzz_censored_executionEdge(uint256 w, uint256 g, bool late) public {
        _setGrace(g);
        uint32 win = _policy(w);
        (StealthForwarder.Withdrawal memory wd, bytes memory sig, bytes32 d) = _withdrawal(1);
        uint256 at = _challenge(wd, sig);
        vm.warp(at + win + _grace() + (late ? 1 : 0));
        _execute(wd, sig);
        uint256 before = _bond();
        if (!late) vm.expectRevert(RelayerRegistry.NotLate.selector);
        registry.slashCensored(d, relayer);
        assertEq(_bond(), late ? before - _slashAmount() : before);
    }

    /// @notice A late execution can be claimed up to challengedAt + W + CLAIM_WINDOW inclusive, not one second after.
    function testFuzz_censored_claimWindowEdge(uint256 w, bool closed) public {
        uint32 win = _policy(w);
        (StealthForwarder.Withdrawal memory wd, bytes memory sig, bytes32 d) = _withdrawal(2);
        uint256 at = _challenge(wd, sig);
        vm.warp(at + win + _grace() + 1);
        _execute(wd, sig);
        vm.warp(at + win + _claimWindow() + (closed ? 1 : 0));
        if (closed) vm.expectRevert(RelayerRegistry.ClaimWindowClosed.selector);
        registry.slashCensored(d, relayer);
        assertEq(registry.slashed(d, relayer), !closed);
    }

    // ------------------------------------------------------------ 3. rebuttal edges

    /// @notice An unfunded rebuttal lands up to challengedAt + W + LATE_GRACE inclusive and then blocks the slash.
    ///         One second later it no longer rebuts the challenge (only the receipt excuse is recorded), and the
    ///         later execution stays slashable.
    function testFuzz_rebuttal_windowEdge(uint256 w, uint256 g, bool tooLate) public {
        _setGrace(g);
        uint32 win = _policy(w);
        (StealthForwarder.Withdrawal memory wd, bytes memory sig, bytes32 d) = _withdrawal(3);
        uint256 at = _challenge(wd, sig);
        uint256 edge = at + win + _grace();
        vm.warp(edge + (tooLate ? 1 : 0));
        _drain();
        vm.expectEmit(true, true, false, true, address(registry));
        emit RelayerRegistry.Rebutted(d, relayer, true, !tooLate);
        vm.prank(relayer);
        registry.proveUnexecutable(relayer, wd, sig, _delegatePull());
        assertEq(registry.challengeRebutted(d, relayer), !tooLate);
        assertEq(registry.excusedAt(d, relayer), _now());

        // Funds come back and a watcher executes; the fault is slashable only if the rebuttal came too late.
        uint256 bal = eph.balanceOf(side);
        vm.prank(side);
        eph.transfer(stealth, bal);
        _skip(1);
        _execute(wd, sig);
        uint256 before = _bond();
        if (!tooLate) vm.expectRevert(RelayerRegistry.Rebuttal.selector);
        registry.slashCensored(d, relayer);
        assertEq(_bond(), tooLate ? before - _slashAmount() : before);
    }

    /// @notice A funded rebuttal (probe of the posted pull) has the same edge: at challengedAt + W + LATE_GRACE a
    ///         revoked delegation rebuts; one second later the stealth is still funded, so there is nothing to record
    ///         and the call reverts StillExecutable.
    function testFuzz_probeRebuttal_windowEdge(uint256 w, bool tooLate) public {
        uint32 win = _policy(w);
        (StealthForwarder.Withdrawal memory wd, bytes memory sig, bytes32 d) = _withdrawal(4);
        uint256 at = _challenge(wd, sig);
        vm.warp(at + win + _grace() + (tooLate ? 1 : 0));
        // The stealth key removes its delegation, so the posted DELEGATE pull can no longer run.
        vm.signAndAttachDelegation(address(0), stealthPk);
        if (tooLate) vm.expectRevert(RelayerRegistry.StillExecutable.selector);
        vm.prank(relayer);
        registry.proveUnexecutable(relayer, wd, sig, _delegatePull());
        assertEq(registry.challengeRebutted(d, relayer), !tooLate);
        assertEq(registry.excusedAt(d, relayer), 0, "funded: no receipt excuse");
    }

    /// @notice After a rebuttal, a fresh challenge at t1 measures its window from t1: execution at t1 + W + grace
    ///         is on time, one second later is a fault. The first challenge time no longer counts.
    function testFuzz_rechallenge_freshWindowEdge(uint256 w, uint256 gap, bool late) public {
        uint32 win = _policy(w);
        gap = bound(gap, 1, 6 hours);
        (StealthForwarder.Withdrawal memory wd, bytes memory sig, bytes32 d) = _withdrawal(5);
        _challenge(wd, sig);
        _drain();
        registry.proveUnexecutable(relayer, wd, sig, _delegatePull());
        assertTrue(registry.challengeRebutted(d, relayer));
        uint256 bal = eph.balanceOf(side);
        vm.prank(side);
        eph.transfer(stealth, bal);
        _skip(gap);
        uint256 t1 = _challenge(wd, sig);
        assertEq(registry.challengedAt(d, relayer), t1);
        vm.warp(t1 + win + _grace() + (late ? 1 : 0));
        _execute(wd, sig);
        if (!late) vm.expectRevert(RelayerRegistry.NotLate.selector);
        registry.slashCensored(d, relayer);
        assertEq(registry.slashed(d, relayer), late);
    }

    // ------------------------------------------------------------ 4. receipt (slashLate) edges

    /// @notice Execution at relayBy + LATE_GRACE is on time; one second later is a fault.
    function testFuzz_receipt_executionEdge(uint256 relayIn, uint256 g, bool late) public {
        _setGrace(g);
        relayIn = bound(relayIn, 0, 6 hours);
        (StealthForwarder.Withdrawal memory wd, bytes memory sig, bytes32 d) = _withdrawal(6);
        uint64 relayBy = uint64(_now() + relayIn);
        (RelayerRegistry.Receipt memory rc, bytes memory rs) = _receipt(relayer, relayerPk, d, relayBy);
        vm.warp(relayBy + _grace() + (late ? 1 : 0));
        _execute(wd, sig);
        if (!late) vm.expectRevert(RelayerRegistry.NotLate.selector);
        registry.slashLate(rc, rs);
        assertEq(registry.slashed(d, relayer), late);
    }

    /// @notice A late receipt can be claimed up to relayBy + CLAIM_WINDOW inclusive, not one second after.
    function testFuzz_receipt_claimWindowEdge(uint256 relayIn, bool closed) public {
        relayIn = bound(relayIn, 0, 6 hours);
        (StealthForwarder.Withdrawal memory wd, bytes memory sig, bytes32 d) = _withdrawal(7);
        uint64 relayBy = uint64(_now() + relayIn);
        (RelayerRegistry.Receipt memory rc, bytes memory rs) = _receipt(relayer, relayerPk, d, relayBy);
        vm.warp(relayBy + _grace() + 1);
        _execute(wd, sig);
        vm.warp(relayBy + _claimWindow() + (closed ? 1 : 0));
        if (closed) vm.expectRevert(RelayerRegistry.ClaimWindowClosed.selector);
        registry.slashLate(rc, rs);
        assertEq(registry.slashed(d, relayer), !closed);
    }

    /// @notice An unfunded excuse recorded at relayBy + LATE_GRACE blocks the receipt slash (Rebuttal); recorded
    ///         one second later it does not, and the late execution is slashed.
    function testFuzz_receipt_excuseEdge(uint256 relayIn, uint256 g, bool tooLate) public {
        _setGrace(g);
        relayIn = bound(relayIn, 0, 6 hours);
        (StealthForwarder.Withdrawal memory wd, bytes memory sig, bytes32 d) = _withdrawal(8);
        uint64 relayBy = uint64(_now() + relayIn);
        (RelayerRegistry.Receipt memory rc, bytes memory rs) = _receipt(relayer, relayerPk, d, relayBy);
        vm.warp(relayBy + _grace() + (tooLate ? 1 : 0));
        _drain();
        vm.prank(relayer);
        registry.proveUnexecutable(relayer, wd, sig, _delegatePull());
        assertEq(registry.excusedAt(d, relayer), _now());
        uint256 bal = eph.balanceOf(side);
        vm.prank(side);
        eph.transfer(stealth, bal);
        _skip(1);
        _execute(wd, sig);
        if (!tooLate) vm.expectRevert(RelayerRegistry.Rebuttal.selector);
        registry.slashLate(rc, rs);
        assertEq(registry.slashed(d, relayer), tooLate);
    }
}
