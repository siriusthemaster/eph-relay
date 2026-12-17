// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Base} from "./Base.t.sol";
import {StealthForwarder} from "../src/StealthForwarder.sol";
import {RelayerRegistry} from "../src/RelayerRegistry.sol";
import {RelayerParams} from "../src/RelayerParams.sol";

/// @notice Bond accounting sequence fuzz (C-079). A seed drives a sequence of register, addBond, requestExit,
///         withdrawBond, liveness slash (slashLate), governance ejection and time jumps over three relayers. A
///         plain model predicts for every step whether it succeeds and what it moves, and after every step the
///         test checks explicit totals:
///         - registry EPH balance == total deposited - total withdrawn - total slashed == sum of live bonds,
///         - every live bond == its own deposits - its own slashes since it registered,
///         - every relayer wallet == start - its deposits + its withdrawals,
///         - bounty pool gain == total slashed - claimant rewards, claimant gain == claimant rewards,
///         - each slash takes min(liveness slash, bond) or bond * bps / 10_000 for an ejection,
///         - withdrawBond pays exactly the remaining bond and nothing else moves.
///         The invariant suite in Registry.invariant.t.sol (C-030) already checks balance == sum of bonds, the
///         per relayer ledger, slash split and exit timing under a random handler. This file adds fixed-length
///         sequences where the model also predicts success or failure of each step, and global totals that
///         include withdrawn and slashed EPH, not only what is still bonded. Test code only.
contract BondAccountingFuzzTest is Base {
    uint256 constant N = 3;
    uint256 constant STEPS = 24;

    address claimant = makeAddr("claimant");

    address[N] who;
    uint256[N] pk;
    uint256[N] startBal;

    // model
    bool[N] mRegistered;
    uint256[N] mBond;
    uint64[N] mExitAt;
    uint256[N] mDeposited; // all time
    uint256[N] mWithdrawn; // all time
    uint256 totalDeposited;
    uint256 totalWithdrawn;
    uint256 totalSlashed;
    uint256 totalRewards;
    uint256 poolStart;
    uint256 nonce;

    function setUp() public override {
        super.setUp();
        // Open admission once, so a relayer that was ejected and withdrew can register again.
        vm.prank(gov);
        bytes32 id = params.queue(
            RelayerParams.Kind.SET_PARAM, uint8(RelayerParams.Param.ADMISSION_OPEN), address(0), 1, bytes32(0)
        );
        _skip(2 days);
        params.execute(id);

        who[0] = relayer;
        pk[0] = relayerPk;
        who[1] = relayer2;
        pk[1] = relayer2Pk;
        pk[2] = 0xF00D;
        who[2] = vm.addr(pk[2]);
        vm.prank(launcher);
        eph.transfer(who[2], 10 * BOND);
        for (uint256 i = 0; i < N; i++) {
            vm.prank(who[i]);
            eph.approve(address(registry), type(uint256).max);
            startBal[i] = eph.balanceOf(who[i]);
        }
        vm.signAndAttachDelegation(address(delegate), stealthPk);
        poolStart = eph.balanceOf(bountyPool);
    }

    function _minBond() internal view returns (uint256) {
        return params.get(RelayerParams.Param.MIN_BOND);
    }

    function _liveness() internal view returns (uint256) {
        return _minBond() * params.get(RelayerParams.Param.LIVENESS_SLASH_BPS) / 10_000;
    }

    function _r(uint256 seed, uint256 step, string memory tag) internal pure returns (uint256) {
        return uint256(keccak256(abi.encode(seed, step, tag)));
    }

    // ------------------------------------------------------------ steps

    function _register(uint256 i, uint256 raw) internal {
        uint256 bond = bound(raw, _minBond(), 3 * _minBond());
        vm.prank(who[i]);
        try registry.register(bond, who[i], bytes32(i)) {
            assertFalse(mRegistered[i], "register succeeded twice");
            mRegistered[i] = true;
            mBond[i] = bond;
            mExitAt[i] = 0;
            mDeposited[i] += bond;
            totalDeposited += bond;
        } catch (bytes memory err) {
            assertTrue(mRegistered[i], "register refused");
            assertEq(bytes4(err), RelayerRegistry.AlreadyRegistered.selector);
        }
    }

    function _addBond(uint256 i, uint256 raw) internal {
        uint256 amount = bound(raw, 0, _minBond());
        vm.prank(who[i]);
        try registry.addBond(amount) {
            assertTrue(mRegistered[i], "addBond without registration");
            mBond[i] += amount;
            mDeposited[i] += amount;
            totalDeposited += amount;
        } catch (bytes memory err) {
            assertFalse(mRegistered[i], "addBond refused");
            assertEq(bytes4(err), RelayerRegistry.NotRegistered.selector);
        }
    }

    function _requestExit(uint256 i) internal {
        vm.prank(who[i]);
        try registry.requestExit() {
            assertTrue(mRegistered[i] && mExitAt[i] == 0, "requestExit should have failed");
            mExitAt[i] = uint64(_now() + params.get(RelayerParams.Param.UNBOND_DELAY));
        } catch (bytes memory err) {
            assertFalse(mRegistered[i] && mExitAt[i] == 0, "requestExit refused");
            bytes4 sel = mRegistered[i] ? RelayerRegistry.Exiting.selector : RelayerRegistry.NotRegistered.selector;
            assertEq(bytes4(err), sel);
        }
    }

    /// @dev For an exiting relayer, x may first move time to exitAt - 1 or exactly exitAt, so both edges are hit.
    function _withdrawBond(uint256 i, uint256 x) internal {
        if (mExitAt[i] > _now()) {
            if (x % 3 == 1) vm.warp(mExitAt[i] - 1);
            else if (x % 3 == 2) vm.warp(mExitAt[i]);
        }
        bool ok = mExitAt[i] != 0 && _now() >= mExitAt[i];
        vm.prank(who[i]);
        try registry.withdrawBond() {
            assertTrue(ok, "withdrawBond should have failed");
            mWithdrawn[i] += mBond[i];
            totalWithdrawn += mBond[i];
            mBond[i] = 0;
            mExitAt[i] = 0;
            mRegistered[i] = false;
        } catch (bytes memory err) {
            assertFalse(ok, "withdrawBond refused after exitAt");
            bytes4 sel = mExitAt[i] == 0 ? RelayerRegistry.NotExiting.selector : RelayerRegistry.TooEarly.selector;
            assertEq(bytes4(err), sel);
        }
    }

    /// @dev A fresh withdrawal, a receipt from relayer i due now, executed by a watcher after the grace, then
    ///      proven by the claimant.
    function _slashLate(uint256 i) internal {
        StealthForwarder.Withdrawal memory w = _w(address(plain), 1, 0);
        w.nonce = ++nonce;
        bytes memory sig = _signW(w);
        bytes32 d = fwd.hashWithdrawal(w);
        (RelayerRegistry.Receipt memory rc, bytes memory rs) = _receipt(who[i], pk[i], d, uint64(_now()));
        _skip(params.get(RelayerParams.Param.LATE_GRACE) + 1);
        vm.prank(watcher);
        fwd.withdraw(w, sig, _delegatePull(), 0, _noSponsor());
        vm.prank(claimant);
        try registry.slashLate(rc, rs) {
            assertTrue(mRegistered[i], "slash of an unregistered relayer");
            uint256 amount = _liveness() < mBond[i] ? _liveness() : mBond[i];
            uint256 reward = amount * params.get(RelayerParams.Param.CLAIMANT_REWARD_BPS) / 10_000;
            mBond[i] -= amount;
            totalSlashed += amount;
            totalRewards += reward;
        } catch (bytes memory err) {
            assertFalse(mRegistered[i], "slash refused");
            assertEq(bytes4(err), RelayerRegistry.NotRegistered.selector);
        }
    }

    function _eject(uint256 i, uint256 raw) internal {
        uint256 bps = bound(raw, 0, params.get(RelayerParams.Param.EVIDENCE_SLASH_MAX_BPS));
        vm.prank(gov);
        bytes32 id = params.queue(RelayerParams.Kind.EJECT, 0, who[i], bps, keccak256(abi.encode("ev", nonce++)));
        _skip(params.get(RelayerParams.Param.TIMELOCK_DELAY));
        try params.execute(id) {
            assertTrue(mRegistered[i], "eject of an unregistered relayer");
            uint256 amount = mBond[i] * bps / 10_000;
            mBond[i] -= amount;
            totalSlashed += amount;
            if (mExitAt[i] == 0) mExitAt[i] = uint64(_now() + params.get(RelayerParams.Param.UNBOND_DELAY));
        } catch (bytes memory err) {
            assertFalse(mRegistered[i], "eject refused");
            assertEq(bytes4(err), RelayerRegistry.NotRegistered.selector);
        }
    }

    // ------------------------------------------------------------ totals

    function _checkTotals() internal view {
        uint256 held = totalDeposited - totalWithdrawn - totalSlashed;
        assertEq(eph.balanceOf(address(registry)), held, "registry balance != deposited - withdrawn - slashed");
        uint256 sum;
        for (uint256 i = 0; i < N; i++) {
            (uint128 bond, uint64 exitAt, bool registered,,,) = registry.relayers(who[i]);
            assertEq(registered, mRegistered[i], "registered flag");
            assertEq(bond, mBond[i], "bond != own deposits - own slashes");
            assertEq(exitAt, mExitAt[i], "exitAt");
            sum += bond;
            assertEq(eph.balanceOf(who[i]), startBal[i] - mDeposited[i] + mWithdrawn[i], "relayer wallet");
        }
        assertEq(sum, held, "sum of bonds != held");
        assertEq(eph.balanceOf(bountyPool) - poolStart, totalSlashed - totalRewards, "bounty pool");
        assertEq(eph.balanceOf(claimant), totalRewards, "claimant rewards");
    }

    /// @notice Random sequences of bond, exit, withdraw and slash steps keep every total exact, and every step
    ///         succeeds or fails exactly as the model says.
    function testFuzz_bondSequence_totals(uint256 seed) public {
        for (uint256 s = 0; s < STEPS; s++) {
            uint256 i = _r(seed, s, "who") % N;
            uint256 op = _r(seed, s, "op") % 7;
            uint256 x = _r(seed, s, "x");
            if (op == 0) _register(i, x);
            else if (op == 1) _addBond(i, x);
            else if (op == 2) _requestExit(i);
            else if (op == 3) _withdrawBond(i, x);
            else if (op == 4) _slashLate(i);
            else if (op == 5) _eject(i, x);
            else _skip(bound(x, 0, 8 days));
            _checkTotals();
        }
    }

    /// @notice A fixed lifecycle with explicit numbers: register, add, two liveness slashes while exiting, an
    ///         ejection, then withdraw at exitAt. The payout is exactly what is left, the registry ends empty, and
    ///         pool plus claimant plus payout equal everything deposited.
    function testFuzz_fullLifecycle_explicit(uint256 bond, uint256 extra, uint256 bps) public {
        bond = bound(bond, _minBond(), 3 * _minBond());
        extra = bound(extra, 0, _minBond());
        _register(0, bond);
        _addBond(0, extra);
        _requestExit(0);
        _slashLate(0);
        _slashLate(0);
        _eject(0, bps);
        _checkTotals();
        uint256 left = mBond[0];
        uint256 l = _liveness();
        uint256 r = l * params.get(RelayerParams.Param.CLAIMANT_REWARD_BPS) / 10_000;
        assertEq(totalRewards, 2 * r);
        assertEq(left + totalSlashed, bond + extra);
        vm.warp(mExitAt[0] - 1);
        _withdrawBond(0, 0); // TooEarly, model checks the selector
        vm.warp(mExitAt[0]);
        uint256 before = eph.balanceOf(who[0]);
        _withdrawBond(0, 0);
        assertEq(eph.balanceOf(who[0]) - before, left, "payout == what is left");
        assertEq(eph.balanceOf(address(registry)), 0, "registry empty");
        assertEq(
            (eph.balanceOf(bountyPool) - poolStart) + eph.balanceOf(claimant) + left, bond + extra, "EPH conserved"
        );
        _checkTotals();
    }
}
