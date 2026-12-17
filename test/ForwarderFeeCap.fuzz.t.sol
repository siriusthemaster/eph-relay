// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {ForwarderFuzzHarness} from "./ForwarderFuzzHarness.sol";
import {StealthForwarder} from "../src/StealthForwarder.sol";

/// @notice Fee cap boundary tests for StealthForwarder._withdraw (C-075). Forwarder.fuzz.t.sol covers random fees and
///         the exact min(maxFee, bps share) edge at the default MAX_FEE_BPS. This file adds the edges that suite
///         leaves out: amount zero, the whole governable MAX_FEE_BPS range, maxFee at type(uint256).max, the bps
///         rounding edge, fees larger than the amount and the checked-multiplication edge of the fee itself.
contract ForwarderFeeCapFuzzTest is ForwarderFuzzHarness {
    /// @dev Fee that both caps allow: min(maxFee, floor(amount * bps / 10_000)).
    function _cap(uint256 amount, uint256 maxFee, uint256 bps) internal pure returns (uint256) {
        uint256 b = amount * bps / 10_000;
        return maxFee < b ? maxFee : b;
    }

    // ------------------------------------------------------------ amount zero

    /// @notice amount == 0: fee 0 executes (a zero transfer, recorded once), any fee above 0 reverts FeeTooHigh,
    ///         whatever maxFee the stealth key signed.
    /// forge-config: default.fuzz.runs = 1000
    function testFuzz_zeroAmount(uint256 maxFee, uint256 fee) public {
        fee = bound(fee, 1, type(uint256).max / 10_000);
        StealthForwarder.Withdrawal memory w = _w(address(plain), 0, maxFee);
        bytes memory sig = _signW(w);
        uint256 bal = plain.balanceOf(stealth);

        vm.expectRevert(StealthForwarder.FeeTooHigh.selector);
        vm.prank(relayer);
        fwd.withdraw(w, sig, _delegatePull(), fee, _noSponsor());
        _assertNoExecution(w, bal);

        vm.prank(relayer);
        fwd.withdraw(w, sig, _delegatePull(), 0, _noSponsor());
        assertEq(fwd.executedAt(fwd.hashWithdrawal(w)), _now());
        assertEq(plain.balanceOf(stealth), bal, "zero moved");
        assertEq(plain.balanceOf(recipient), 0);
    }

    /// @notice A small amount whose bps share rounds down to zero allows only fee 0.
    /// forge-config: default.fuzz.runs = 1000
    function testFuzz_dustAmountRoundsCapToZero(uint256 amount, uint256 maxFee) public {
        amount = bound(amount, 1, 10_000 / _bps() - (10_000 % _bps() == 0 ? 1 : 0));
        assertEq(amount * _bps() / 10_000, 0);
        StealthForwarder.Withdrawal memory w = _w(address(plain), amount, maxFee);
        bytes memory sig = _signW(w);
        vm.expectRevert(StealthForwarder.FeeTooHigh.selector);
        vm.prank(relayer);
        fwd.withdraw(w, sig, _delegatePull(), 1, _noSponsor());
        vm.prank(relayer);
        fwd.withdraw(w, sig, _delegatePull(), 0, _noSponsor());
        assertEq(plain.balanceOf(recipient), amount);
    }

    // ------------------------------------------------------------ maxFee at type(uint256).max

    /// @notice A signed maxFee of type(uint256).max leaves only the bps cap: the bps edge passes, one unit more
    ///         reverts FeeTooHigh.
    /// forge-config: default.fuzz.runs = 1000
    function testFuzz_unboundedMaxFee_bpsCapStillHolds(uint256 amount) public {
        amount = bound(amount, 1, 50_000e18);
        StealthForwarder.Withdrawal memory w = _w(address(eph), amount, type(uint256).max);
        bytes memory sig = _signW(w);
        uint256 cap = amount * _bps() / 10_000;

        vm.expectRevert(StealthForwarder.FeeTooHigh.selector);
        vm.prank(relayer);
        fwd.withdraw(w, sig, _delegatePull(), cap + 1, _noSponsor());

        vm.prank(relayer);
        fwd.withdraw(w, sig, _delegatePull(), cap, _noSponsor());
        assertEq(eph.balanceOf(relayer), 10 * BOND + cap);
        assertEq(eph.balanceOf(recipient), amount - cap);
    }

    /// @notice A fee above the amount never executes, whatever maxFee says: the bps cap (at most 10%) always catches
    ///         it, or the checked fee * 10_000 product panics for a fee above type(uint256).max / 10_000. Either way
    ///         there is no state change.
    /// forge-config: default.fuzz.runs = 1000
    function testFuzz_feeAboveAmountNeverExecutes(uint256 amount, uint256 fee) public {
        amount = bound(amount, 0, 50_000e18);
        fee = bound(fee, amount + 1, type(uint256).max);
        StealthForwarder.Withdrawal memory w = _w(address(eph), amount, type(uint256).max);
        bytes memory sig = _signW(w);
        uint256 bal = eph.balanceOf(stealth);
        (bool ok, bytes memory ret) = _call(relayer, w, sig, fee);
        assertFalse(ok);
        if (fee > type(uint256).max / 10_000) assertTrue(_isPanic(ret, 0x11), "overflow panics");
        else assertEq(_selector(ret), StealthForwarder.FeeTooHigh.selector);
        _assertNoExecution(w, bal);
    }

    /// @notice The fee * 10_000 product: fee = floor(max / 10_000) is evaluated (FeeTooHigh), one more panics 0x11.
    ///         Both fail closed with no state change.
    function test_feeMultiplicationEdge() public {
        StealthForwarder.Withdrawal memory w = _w(address(eph), 1e18, type(uint256).max);
        bytes memory sig = _signW(w);
        uint256 bal = eph.balanceOf(stealth);
        uint256 edge = type(uint256).max / 10_000;

        (bool ok, bytes memory ret) = _call(relayer, w, sig, edge);
        assertFalse(ok);
        assertEq(_selector(ret), StealthForwarder.FeeTooHigh.selector);

        (ok, ret) = _call(relayer, w, sig, edge + 1);
        assertFalse(ok);
        assertTrue(_isPanic(ret, 0x11));

        (ok, ret) = _call(relayer, w, sig, type(uint256).max);
        assertFalse(ok);
        assertTrue(_isPanic(ret, 0x11));
        _assertNoExecution(w, bal);
    }

    /// @notice fee > maxFee is checked first, so a fee above a small signed maxFee is FeeTooHigh even when the fee
    ///         itself would overflow the bps product.
    /// forge-config: default.fuzz.runs = 1000
    function testFuzz_maxFeeShortCircuitsBeforeProduct(uint256 maxFee, uint256 fee) public {
        maxFee = bound(maxFee, 0, type(uint256).max / 10_000);
        fee = bound(fee, type(uint256).max / 10_000 + 1, type(uint256).max);
        StealthForwarder.Withdrawal memory w = _w(address(eph), 1e18, maxFee);
        bytes memory sig = _signW(w);
        (bool ok, bytes memory ret) = _call(relayer, w, sig, fee);
        assertFalse(ok);
        assertEq(_selector(ret), StealthForwarder.FeeTooHigh.selector);
    }

    // ------------------------------------------------------------ the governable MAX_FEE_BPS range

    /// @notice For every MAX_FEE_BPS inside the hard bounds [1, 1000], the min(maxFee, bps share) edge passes and one
    ///         unit more reverts FeeTooHigh. Covers the lowest and highest values governance can set.
    /// forge-config: default.fuzz.runs = 1000
    function testFuzz_capEdgeAcrossGovernableBps(uint256 bps, uint256 amount, uint256 maxFee) public {
        bps = bound(bps, 1, 1000);
        if (bps != _bps()) _setMaxFeeBps(bps);
        amount = bound(amount, 1, 50_000e18);
        maxFee = bound(maxFee, 0, amount);
        uint256 cap = _cap(amount, maxFee, bps);
        StealthForwarder.Withdrawal memory w = _w(address(eph), amount, maxFee);
        bytes memory sig = _signW(w);

        vm.expectRevert(StealthForwarder.FeeTooHigh.selector);
        vm.prank(relayer);
        fwd.withdraw(w, sig, _delegatePull(), cap + 1, _noSponsor());

        uint256 before = eph.balanceOf(relayer);
        vm.prank(relayer);
        fwd.withdraw(w, sig, _delegatePull(), cap, _noSponsor());
        assertEq(eph.balanceOf(relayer) - before, cap);
        assertEq(eph.balanceOf(recipient), amount - cap);
    }

    /// @notice The bps rule is exact: fee * 10_000 == amount * bps passes when the share is a whole number.
    /// forge-config: default.fuzz.runs = 1000
    function testFuzz_exactWholeShare(uint256 bps, uint256 units) public {
        bps = bound(bps, 1, 1000);
        if (bps != _bps()) _setMaxFeeBps(bps);
        units = bound(units, 1, 5e18);
        uint256 amount = units * 10_000;
        uint256 fee = units * bps;
        StealthForwarder.Withdrawal memory w = _w(address(eph), amount, fee);
        bytes memory sig = _signW(w);
        vm.prank(relayer);
        fwd.withdraw(w, sig, _delegatePull(), fee, _noSponsor());
        assertEq(eph.balanceOf(recipient), amount - fee);
    }

    /// @notice Lowering MAX_FEE_BPS after signing applies to a withdrawal signed earlier: the old edge now reverts.
    /// forge-config: default.fuzz.runs = 1000
    function testFuzz_loweredBpsAppliesToSignedWithdrawal(uint256 newBps, uint256 amount) public {
        newBps = bound(newBps, 1, _bps() - 1);
        amount = bound(amount, 10_000, 50_000e18);
        StealthForwarder.Withdrawal memory w = _w(address(eph), amount, type(uint256).max);
        w.deadline = uint64(_now() + 30 days);
        bytes memory sig = _signW(w);
        uint256 oldCap = amount * _bps() / 10_000;
        _setMaxFeeBps(newBps);
        uint256 newCap = amount * newBps / 10_000;
        vm.assume(oldCap > newCap);

        vm.expectRevert(StealthForwarder.FeeTooHigh.selector);
        vm.prank(relayer);
        fwd.withdraw(w, sig, _delegatePull(), oldCap, _noSponsor());

        vm.prank(relayer);
        fwd.withdraw(w, sig, _delegatePull(), newCap, _noSponsor());
        assertEq(eph.balanceOf(recipient), amount - newCap);
    }
}
