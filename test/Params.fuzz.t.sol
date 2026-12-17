// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Base} from "./Base.t.sol";
import {RelayerParams} from "../src/RelayerParams.sol";

/// @notice Fuzz tests for RelayerParams: every bounded parameter accepts values inside its range and rejects values
///         outside it, only the governor can queue or cancel a change, and queue, cancel and execute emit the
///         expected events. Section 5 adds the deployment gates, the EPH credit delay, GO_LIVE_ETH, the ejection
///         cap at execution, ADMIT and admitInitial. Test code only, no contract change.
contract ParamsFuzzTest is Base {
    uint8 constant N_PARAMS = 14;
    uint8 constant N_KINDS = 8;

    function _set(uint8 p, uint256 v) internal returns (bytes32 id) {
        vm.prank(gov);
        id = params.queue(RelayerParams.Kind.SET_PARAM, p, address(0), v, bytes32(0));
    }

    function _get(RelayerParams.Param p) internal view returns (uint256) {
        return params.get(p);
    }

    /// @dev The cross-parameter rule of RelayerParams._checkConsistency, with parameter p replaced by v.
    function _consistentWith(uint8 p, uint256 v) internal view returns (bool) {
        uint256 unbond = p == uint8(RelayerParams.Param.UNBOND_DELAY) ? v : _get(RelayerParams.Param.UNBOND_DELAY);
        uint256 timelock = p == uint8(RelayerParams.Param.TIMELOCK_DELAY) ? v : _get(RelayerParams.Param.TIMELOCK_DELAY);
        uint256 claim = p == uint8(RelayerParams.Param.CLAIM_WINDOW) ? v : _get(RelayerParams.Param.CLAIM_WINDOW);
        uint256 grace = p == uint8(RelayerParams.Param.LATE_GRACE) ? v : _get(RelayerParams.Param.LATE_GRACE);
        uint256 window =
            p == uint8(RelayerParams.Param.CHALLENGE_WINDOW_MAX) ? v : _get(RelayerParams.Param.CHALLENGE_WINDOW_MAX);
        return unbond >= timelock + 1 days && unbond >= claim + grace + window + 1 days;
    }

    function _assertAllInBoundsAndConsistent() internal view {
        for (uint8 p = 0; p < N_PARAMS; p++) {
            (uint256 lo, uint256 hi) = params.bounds(p);
            uint256 v = params.get(RelayerParams.Param(p));
            assertGe(v, lo, "below the hard bound");
            assertLe(v, hi, "above the hard bound");
        }
        // Replacing a parameter by its own value checks the rule on the current state.
        assertTrue(_consistentWith(0, _get(RelayerParams.Param.MIN_BOND)), "cross-parameter rule");
    }

    // ------------------------------------------------------------ 1. bounds

    /// @notice Every parameter has a non-empty range and its default sits inside it.
    function test_defaultsInsideBounds() public view {
        for (uint8 p = 0; p < N_PARAMS; p++) {
            (uint256 lo, uint256 hi) = params.bounds(p);
            assertLe(lo, hi);
        }
        _assertAllInBoundsAndConsistent();
    }

    /// @notice A value inside the range is accepted by queue, with the Queued event, the stored proposal and the
    ///         eta one timelock ahead.
    function testFuzz_inBounds_queueAccepts(uint8 p, uint256 v, bytes32 evidence) public {
        p = uint8(bound(p, 0, N_PARAMS - 1));
        (uint256 lo, uint256 hi) = params.bounds(p);
        v = bound(v, lo, hi);
        uint64 eta = uint64(_now() + _get(RelayerParams.Param.TIMELOCK_DELAY));
        bytes32 expectedId =
            keccak256(abi.encode(RelayerParams.Kind.SET_PARAM, p, address(0), v, evidence, params.proposalCount() + 1));

        vm.expectEmit(true, false, false, true, address(params));
        emit RelayerParams.Queued(expectedId, RelayerParams.Kind.SET_PARAM, p, address(0), v, evidence, eta);
        vm.prank(gov);
        bytes32 id = params.queue(RelayerParams.Kind.SET_PARAM, p, address(0), v, evidence);

        assertEq(id, expectedId);
        (RelayerParams.Kind kind, uint8 param, address target, uint256 value, bytes32 ev, uint64 storedEta) =
            params.proposals(id);
        assertEq(uint8(kind), uint8(RelayerParams.Kind.SET_PARAM));
        assertEq(param, p);
        assertEq(target, address(0));
        assertEq(value, v);
        assertEq(ev, evidence);
        assertEq(storedEta, eta);
        // Queueing alone changes nothing.
        _assertAllInBoundsAndConsistent();
    }

    /// @notice A value below the range is rejected at queue with OutOfBounds(param, value).
    function testFuzz_belowBounds_queueReverts(uint8 p, uint256 v) public {
        p = uint8(bound(p, 0, N_PARAMS - 1));
        (uint256 lo,) = params.bounds(p);
        if (lo == 0) return; // nothing is below zero
        v = bound(v, 0, lo - 1);
        uint256 before = params.proposalCount();
        vm.expectRevert(abi.encodeWithSelector(RelayerParams.OutOfBounds.selector, p, v));
        vm.prank(gov);
        params.queue(RelayerParams.Kind.SET_PARAM, p, address(0), v, bytes32(0));
        assertEq(params.proposalCount(), before);
    }

    /// @notice A value above the range is rejected at queue with OutOfBounds(param, value).
    function testFuzz_aboveBounds_queueReverts(uint8 p, uint256 v) public {
        p = uint8(bound(p, 0, N_PARAMS - 1));
        (, uint256 hi) = params.bounds(p);
        v = bound(v, hi + 1, type(uint256).max);
        uint256 before = params.proposalCount();
        vm.expectRevert(abi.encodeWithSelector(RelayerParams.OutOfBounds.selector, p, v));
        vm.prank(gov);
        params.queue(RelayerParams.Kind.SET_PARAM, p, address(0), v, bytes32(0));
        assertEq(params.proposalCount(), before);
    }

    /// @notice The exact edges of every range are accepted and one step outside is rejected.
    function test_boundEdges_everyParam() public {
        for (uint8 p = 0; p < N_PARAMS; p++) {
            (uint256 lo, uint256 hi) = params.bounds(p);
            _set(p, lo);
            _set(p, hi);
            vm.expectRevert(abi.encodeWithSelector(RelayerParams.OutOfBounds.selector, p, hi + 1));
            vm.prank(gov);
            params.queue(RelayerParams.Kind.SET_PARAM, p, address(0), hi + 1, bytes32(0));
            if (lo != 0) {
                vm.expectRevert(abi.encodeWithSelector(RelayerParams.OutOfBounds.selector, p, lo - 1));
                vm.prank(gov);
                params.queue(RelayerParams.Kind.SET_PARAM, p, address(0), lo - 1, bytes32(0));
            }
        }
    }

    /// @notice A parameter id that does not exist has no bounds and cannot be queued.
    function testFuzz_unknownParam_reverts(uint8 p, uint256 v) public {
        p = uint8(bound(p, N_PARAMS, type(uint8).max));
        vm.expectRevert(abi.encodeWithSelector(RelayerParams.OutOfBounds.selector, p, 0));
        params.bounds(p);
        vm.expectRevert(abi.encodeWithSelector(RelayerParams.OutOfBounds.selector, p, 0));
        vm.prank(gov);
        params.queue(RelayerParams.Kind.SET_PARAM, p, address(0), v, bytes32(0));
    }

    // ------------------------------------------------------------ 2. execution and events

    /// @notice After the timelock anyone can execute an in-bounds change. It is applied with ParamSet and Executed,
    ///         or rejected with Inconsistent exactly when it breaks the cross-parameter rule. Nothing else happens.
    function testFuzz_execute_appliesOrInconsistent(uint8 p, uint256 v, address executor) public {
        p = uint8(bound(p, 0, N_PARAMS - 1));
        (uint256 lo, uint256 hi) = params.bounds(p);
        v = bound(v, lo, hi);
        uint256 old = params.get(RelayerParams.Param(p));
        bytes32 id = _set(p, v);
        _skip(_get(RelayerParams.Param.TIMELOCK_DELAY));

        if (_consistentWith(p, v)) {
            vm.expectEmit(true, false, false, true, address(params));
            emit RelayerParams.ParamSet(p, v);
            vm.expectEmit(true, false, false, true, address(params));
            emit RelayerParams.Executed(id);
            vm.prank(executor);
            params.execute(id);
            assertEq(params.get(RelayerParams.Param(p)), v);
            (,,,,, uint64 eta) = params.proposals(id);
            assertEq(eta, 0, "proposal is consumed");
        } else {
            vm.expectRevert(RelayerParams.Inconsistent.selector);
            vm.prank(executor);
            params.execute(id);
            assertEq(params.get(RelayerParams.Param(p)), old, "value unchanged");
        }
        _assertAllInBoundsAndConsistent();
    }

    /// @notice A proposal cannot run before its eta, for any parameter, and runs at the eta.
    function testFuzz_timelock_tooEarly(uint256 v, uint256 early) public {
        uint8 p = uint8(RelayerParams.Param.MAX_FEE_BPS);
        (uint256 lo, uint256 hi) = params.bounds(p);
        v = bound(v, lo, hi);
        uint256 delay = _get(RelayerParams.Param.TIMELOCK_DELAY);
        early = bound(early, 0, delay - 1);
        bytes32 id = _set(p, v);
        _skip(early);
        vm.expectRevert(RelayerParams.TooEarly.selector);
        params.execute(id);
        _skip(delay - early);
        params.execute(id);
        assertEq(params.get(RelayerParams.Param.MAX_FEE_BPS), v);
    }

    /// @notice A new TIMELOCK_DELAY applies to proposals queued after it, and the eta of a proposal is fixed when it
    ///         is queued.
    function testFuzz_timelockDelay_appliesToLaterProposals(uint256 newDelay, uint256 fee) public {
        // 7 days of unbond delay allow a timelock of at most 6 days.
        newDelay = bound(newDelay, 2 days, 6 days);
        fee = bound(fee, 1, 1000);
        bytes32 a = _set(uint8(RelayerParams.Param.TIMELOCK_DELAY), newDelay);
        bytes32 before = _set(uint8(RelayerParams.Param.MAX_FEE_BPS), fee);
        _skip(2 days);
        params.execute(a);
        assertEq(_get(RelayerParams.Param.TIMELOCK_DELAY), newDelay);
        params.execute(before); // queued under the old delay, so it is due already

        bytes32 later = _set(uint8(RelayerParams.Param.MAX_FEE_BPS), 1000 - fee + 1);
        _skip(newDelay - 1);
        vm.expectRevert(RelayerParams.TooEarly.selector);
        params.execute(later);
        _skip(1);
        params.execute(later);
        assertEq(_get(RelayerParams.Param.MAX_FEE_BPS), 1000 - fee + 1);
    }

    /// @notice A run of random in-bounds changes never leaves a value outside its bounds or breaks the
    ///         cross-parameter rule, and a rejected change leaves the value as it was.
    function testFuzz_sequence_staysInBoundsAndConsistent(uint256 seed) public {
        for (uint256 i = 0; i < 8; i++) {
            uint8 p = uint8(uint256(keccak256(abi.encode(seed, i, "param"))) % N_PARAMS);
            (uint256 lo, uint256 hi) = params.bounds(p);
            uint256 v = bound(uint256(keccak256(abi.encode(seed, i, "value"))), lo, hi);
            uint256 old = params.get(RelayerParams.Param(p));
            bool expectOk = _consistentWith(p, v);
            bytes32 id = _set(p, v);
            _skip(30 days);
            try params.execute(id) {
                assertTrue(expectOk, "applied although inconsistent");
                assertEq(params.get(RelayerParams.Param(p)), v);
            } catch (bytes memory err) {
                assertFalse(expectOk, "rejected although consistent");
                assertEq(bytes4(err), RelayerParams.Inconsistent.selector);
                assertEq(params.get(RelayerParams.Param(p)), old);
            }
            _assertAllInBoundsAndConsistent();
        }
    }

    // ------------------------------------------------------------ 3. only the governor

    /// @notice Nobody but the governor can queue anything, whatever the arguments.
    function testFuzz_onlyGovernor_queue(address caller, uint8 kind, uint8 p, address target, uint256 v, bytes32 ev)
        public
    {
        vm.assume(caller != gov);
        kind = uint8(bound(kind, 0, N_KINDS - 1));
        vm.expectRevert(RelayerParams.NotGovernor.selector);
        vm.prank(caller);
        params.queue(RelayerParams.Kind(kind), p, target, v, ev);
        assertEq(params.proposalCount(), 0);
    }

    /// @notice Nobody but the governor can cancel. The governor's cancel emits Cancelled and the proposal is gone.
    function testFuzz_onlyGovernor_cancel(address caller, uint256 v) public {
        vm.assume(caller != gov);
        v = bound(v, 1, 1000);
        bytes32 id = _set(uint8(RelayerParams.Param.MAX_FEE_BPS), v);

        vm.expectRevert(RelayerParams.NotGovernor.selector);
        vm.prank(caller);
        params.cancel(id);

        vm.expectEmit(true, false, false, true, address(params));
        emit RelayerParams.Cancelled(id);
        vm.prank(gov);
        params.cancel(id);

        _skip(30 days);
        vm.expectRevert(RelayerParams.UnknownProposal.selector);
        params.execute(id);
        assertEq(_get(RelayerParams.Param.MAX_FEE_BPS), 300, "cancelled change never applies");

        vm.expectRevert(RelayerParams.UnknownProposal.selector);
        vm.prank(gov);
        params.cancel(id);
    }

    /// @notice An id that was never queued cannot be executed or cancelled.
    function testFuzz_unknownProposal(bytes32 id) public {
        vm.expectRevert(RelayerParams.UnknownProposal.selector);
        params.execute(id);
        vm.expectRevert(RelayerParams.UnknownProposal.selector);
        vm.prank(gov);
        params.cancel(id);
    }

    /// @notice The governor role moves only through the timelock. After the move the old governor has no rights
    ///         and the new one has them.
    function testFuzz_setGovernor_movesTheRole(address next, uint256 v) public {
        vm.assume(next != address(0) && next != gov);
        v = bound(v, 1, 1000);
        vm.prank(gov);
        bytes32 id = params.queue(RelayerParams.Kind.SET_GOVERNOR, 0, next, 0, bytes32(0));

        // Until it executes, the new address has no rights.
        vm.expectRevert(RelayerParams.NotGovernor.selector);
        vm.prank(next);
        params.queue(RelayerParams.Kind.SET_PARAM, uint8(RelayerParams.Param.MAX_FEE_BPS), address(0), v, bytes32(0));

        _skip(2 days);
        vm.expectEmit(true, false, false, true, address(params));
        emit RelayerParams.Executed(id);
        params.execute(id);
        assertEq(params.governor(), next);

        vm.expectRevert(RelayerParams.NotGovernor.selector);
        vm.prank(gov);
        params.queue(RelayerParams.Kind.SET_PARAM, uint8(RelayerParams.Param.MAX_FEE_BPS), address(0), v, bytes32(0));

        vm.prank(next);
        bytes32 id2 = params.queue(
            RelayerParams.Kind.SET_PARAM, uint8(RelayerParams.Param.MAX_FEE_BPS), address(0), v, bytes32(0)
        );
        _skip(2 days);
        params.execute(id2);
        assertEq(_get(RelayerParams.Param.MAX_FEE_BPS), v);
    }

    /// @notice The governor and the bounty pool can never be set to the zero address.
    function test_zeroTargets_rejected() public {
        vm.startPrank(gov);
        vm.expectRevert(RelayerParams.BadTarget.selector);
        params.queue(RelayerParams.Kind.SET_GOVERNOR, 0, address(0), 0, bytes32(0));
        vm.expectRevert(RelayerParams.BadTarget.selector);
        params.queue(RelayerParams.Kind.SET_BOUNTY_POOL, 0, address(0), 0, bytes32(0));
        vm.expectRevert(RelayerParams.BadTarget.selector);
        params.queue(RelayerParams.Kind.SET_BOUNTY_POOL, 0, address(registry), 0, bytes32(0));
        vm.stopPrank();
    }

    // ------------------------------------------------------------ 4. bounded values of the other kinds

    /// @notice ADMIT takes 0 or 1 only.
    function testFuzz_admit_valueBound(address who, uint256 v, uint8 p) public {
        v = bound(v, 2, type(uint256).max);
        vm.expectRevert(abi.encodeWithSelector(RelayerParams.OutOfBounds.selector, p, v));
        vm.prank(gov);
        params.queue(RelayerParams.Kind.ADMIT, p, who, v, bytes32(0));
    }

    /// @notice An ejection cannot be queued above EVIDENCE_SLASH_MAX_BPS, and can at or below it.
    function testFuzz_eject_bpsBound(address who, uint256 bps) public {
        uint256 cap = _get(RelayerParams.Param.EVIDENCE_SLASH_MAX_BPS);
        bps = bound(bps, 0, 2 * cap);
        vm.prank(gov);
        if (bps > cap) {
            vm.expectRevert(abi.encodeWithSelector(RelayerParams.OutOfBounds.selector, uint8(0), bps));
            params.queue(RelayerParams.Kind.EJECT, 0, who, bps, bytes32(0));
        } else {
            params.queue(RelayerParams.Kind.EJECT, 0, who, bps, bytes32(0));
            assertEq(params.proposalCount(), 1);
        }
    }

    /// @notice SET_EPH_CREDITS takes 0 or 1 only, and 1 only once ETH credits are live.
    function testFuzz_setEphCredits_valueBound(uint256 v) public {
        v = bound(v, 2, type(uint256).max);
        vm.startPrank(gov);
        vm.expectRevert(abi.encodeWithSelector(RelayerParams.OutOfBounds.selector, uint8(0), v));
        params.queue(RelayerParams.Kind.SET_EPH_CREDITS, 0, address(0), v, bytes32(0));
        vm.expectRevert(RelayerParams.EthNotLive.selector);
        params.queue(RelayerParams.Kind.SET_EPH_CREDITS, 0, address(0), 1, bytes32(0));
        params.queue(RelayerParams.Kind.SET_EPH_CREDITS, 0, address(0), 0, bytes32(0));
        vm.stopPrank();
    }

    /// @notice Two identical proposals get different ids, so one cannot overwrite or cancel the other.
    function testFuzz_identicalProposals_haveDistinctIds(uint256 v) public {
        v = bound(v, 1, 1000);
        bytes32 a = _set(uint8(RelayerParams.Param.MAX_FEE_BPS), v);
        bytes32 b = _set(uint8(RelayerParams.Param.MAX_FEE_BPS), v);
        assertTrue(a != b);
        vm.prank(gov);
        params.cancel(a);
        _skip(2 days);
        params.execute(b);
        assertEq(_get(RelayerParams.Param.MAX_FEE_BPS), v);
    }

    // ------------------------------------------------------------ 5. deployment gates and one-shot switches (C-049)

    /// @notice The constructor refuses a timelock floor or an EPH credit delay under 1 minute on any chain, and under
    ///         2 days or 30 days on chain id 1. Whatever it accepts becomes the lower bound of TIMELOCK_DELAY and its
    ///         starting value, so no vote can take the timelock under the deployment floor.
    function testFuzz_constructor_gates(uint256 minT, uint256 delay, bool mainnet) public {
        minT = bound(minT, 0, 60 days);
        delay = bound(delay, 0, 120 days);
        if (mainnet) vm.chainId(1);
        bool weak = minT < 1 minutes || delay < 1 minutes || (mainnet && (minT < 2 days || delay < 30 days));
        if (weak) {
            vm.expectRevert(RelayerParams.WeakMainnetConfig.selector);
            new RelayerParams(gov, bountyPool, minT, delay, false);
            return;
        }
        RelayerParams q = new RelayerParams(gov, bountyPool, minT, delay, false);
        assertEq(q.minTimelock(), minT);
        assertEq(q.ephCreditDelay(), delay);
        assertEq(q.get(RelayerParams.Param.TIMELOCK_DELAY), minT);
        (uint256 lo, uint256 hi) = q.bounds(uint8(RelayerParams.Param.TIMELOCK_DELAY));
        assertEq(lo, minT);
        assertEq(hi, 30 days);
        if (minT > 0) {
            vm.expectRevert(
                abi.encodeWithSelector(
                    RelayerParams.OutOfBounds.selector, uint8(RelayerParams.Param.TIMELOCK_DELAY), minT - 1
                )
            );
            vm.prank(gov);
            q.queue(RelayerParams.Kind.SET_PARAM, uint8(RelayerParams.Param.TIMELOCK_DELAY), address(0), minT - 1, 0);
        }
    }

    /// @notice EPH credits can be switched on only at or after go-live + ephCreditDelay, checked at execution, for
    ///         any moment the proposal is queued or executed. One second early reverts EphCreditsTooEarly.
    function testFuzz_ephCredits_delayBoundary(uint256 queueAfter, uint256 execAfter) public {
        _goLiveEth();
        uint256 liveAt = params.ethCreditsLiveAt();
        uint256 gate = liveAt + params.ephCreditDelay();
        queueAfter = bound(queueAfter, 0, 40 days);
        _skip(queueAfter);
        vm.prank(gov);
        bytes32 id = params.queue(RelayerParams.Kind.SET_EPH_CREDITS, 0, address(0), 1, 0);
        uint256 eta = _now() + _get(RelayerParams.Param.TIMELOCK_DELAY);
        uint256 earliest = eta > gate ? eta : gate;
        execAfter = bound(execAfter, eta, earliest + 10 days);
        vm.warp(execAfter);
        if (execAfter < gate) {
            vm.expectRevert(RelayerParams.EphCreditsTooEarly.selector);
            params.execute(id);
            assertFalse(params.ephCreditsOpen());
            // The same proposal is still queued and runs exactly at the gate.
            vm.warp(gate - 1);
            vm.expectRevert(RelayerParams.EphCreditsTooEarly.selector);
            params.execute(id);
            vm.warp(gate);
        }
        params.execute(id);
        assertTrue(params.ephCreditsEnabled());
        assertTrue(params.ephCreditsOpen());
    }

    /// @notice GO_LIVE_ETH runs once. A second one cannot be queued after it ran, and one queued before it ran
    ///         reverts AlreadyLive at execution. The go-live time never moves.
    function testFuzz_goLiveEth_once(uint256 gap) public {
        gap = bound(gap, 0, 30 days);
        vm.startPrank(gov);
        bytes32 a = params.queue(RelayerParams.Kind.GO_LIVE_ETH, 0, address(0), 0, 0);
        bytes32 b = params.queue(RelayerParams.Kind.GO_LIVE_ETH, 0, address(0), 0, 0);
        vm.stopPrank();
        _skip(2 days + gap);
        params.execute(a);
        uint64 liveAt = params.ethCreditsLiveAt();
        assertEq(liveAt, _now());
        _skip(1);
        vm.expectRevert(RelayerParams.AlreadyLive.selector);
        params.execute(b);
        vm.expectRevert(RelayerParams.AlreadyLive.selector);
        vm.prank(gov);
        params.queue(RelayerParams.Kind.GO_LIVE_ETH, 0, address(0), 0, 0);
        assertEq(params.ethCreditsLiveAt(), liveAt);
    }

    /// @notice An ejection queued at bps is capped at execution by the EVIDENCE_SLASH_MAX_BPS in force then, so a
    ///         cap lowered while the ejection waits applies to it. The slashed EPH goes to the bounty pool.
    function testFuzz_eject_capAppliedAtExecution(uint256 bps, uint256 newCap) public {
        uint256 cap = _get(RelayerParams.Param.EVIDENCE_SLASH_MAX_BPS);
        bps = bound(bps, 0, cap);
        newCap = bound(newCap, 0, 10_000);
        _register(relayer);
        vm.startPrank(gov);
        bytes32 ej = params.queue(RelayerParams.Kind.EJECT, 0, relayer, bps, keccak256("evidence"));
        bytes32 setCap = params.queue(
            RelayerParams.Kind.SET_PARAM, uint8(RelayerParams.Param.EVIDENCE_SLASH_MAX_BPS), address(0), newCap, 0
        );
        vm.stopPrank();
        _skip(2 days);
        params.execute(setCap);
        uint256 poolBefore = eph.balanceOf(bountyPool);
        params.execute(ej);
        uint256 applied = bps > newCap ? newCap : bps;
        uint256 taken = BOND * applied / 10_000;
        (uint128 bond,,, bool ejected,,) = registry.relayers(relayer);
        assertEq(bond, BOND - taken);
        assertTrue(ejected);
        assertFalse(params.admitted(relayer));
        assertEq(eph.balanceOf(bountyPool) - poolBefore, taken);
    }

    /// @notice ADMIT stores exactly value == 1 for any target, and a later ADMIT with 0 revokes it.
    function testFuzz_admit_setsAndRevokes(address who) public {
        vm.startPrank(gov);
        bytes32 a = params.queue(RelayerParams.Kind.ADMIT, 0, who, 1, 0);
        bytes32 r = params.queue(RelayerParams.Kind.ADMIT, 0, who, 0, 0);
        vm.stopPrank();
        _skip(2 days);
        params.execute(a);
        assertTrue(params.admitted(who));
        params.execute(r);
        assertFalse(params.admitted(who));
    }

    /// @notice admitInitial: deployer only, at most 5 addresses, none zero, and closed for good once wire() ran.
    function testFuzz_admitInitial_rules(address other, uint8 n, uint256 zeroAt) public {
        RelayerParams q = new RelayerParams(gov, bountyPool, 2 days, 30 days, false);
        vm.assume(other != address(this));
        n = uint8(bound(n, 0, 8));
        address[] memory list = new address[](n);
        for (uint256 i = 0; i < n; i++) {
            list[i] = address(uint160(uint256(keccak256(abi.encode("relayer", i)))));
        }

        vm.expectRevert(RelayerParams.AlreadyWired.selector);
        vm.prank(other);
        q.admitInitial(list);

        if (n > 5) {
            vm.expectRevert(RelayerParams.TooMany.selector);
            q.admitInitial(list);
        } else if (n > 0) {
            uint256 z = bound(zeroAt, 0, n - 1);
            address keep = list[z];
            list[z] = address(0);
            vm.expectRevert(RelayerParams.BadTarget.selector);
            q.admitInitial(list);
            list[z] = keep;
            q.admitInitial(list);
            for (uint256 i = 0; i < n; i++) {
                assertTrue(q.admitted(list[i]));
            }
        }

        q.wire(address(registry));
        address[] memory one = new address[](1);
        one[0] = address(0xBEEF);
        vm.expectRevert(RelayerParams.AlreadyClosed.selector);
        q.admitInitial(one);
        assertFalse(q.admitted(address(0xBEEF)));
    }
}
