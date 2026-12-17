// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {ForwarderFuzzHarness} from "./ForwarderFuzzHarness.sol";
import {StealthForwarder} from "../src/StealthForwarder.sol";

/// @notice Time boundary tests for StealthForwarder._withdraw (C-076): exactly at notBefore and deadline, one second
///         before and one second after each, a one-second window, the uint64 extremes and the exclusivity edge.
///         The rules under test: block.timestamp < notBefore reverts NotYet, block.timestamp > deadline reverts
///         Expired, so both ends of [notBefore, deadline] are inclusive. Forwarder.fuzz.t.sol fuzzes random times in
///         a window; this file pins the six neighbouring seconds of each edge for any window position.
contract ForwarderDeadlineTest is ForwarderFuzzHarness {
    uint256 constant T0 = 1_765_000_000; // Base.setUp warps here

    function _window(uint256 notBefore, uint256 deadline) internal view returns (StealthForwarder.Withdrawal memory w) {
        w = _w(address(plain), 100e6, 0);
        w.notBefore = uint64(notBefore);
        w.deadline = uint64(deadline);
    }

    /// @dev Warps to `at` and asserts the outcome: 0 executes, otherwise the expected selector with no state change.
    function _expectAt(StealthForwarder.Withdrawal memory w, uint256 at, bytes4 err) internal {
        bytes memory sig = _signW(w);
        uint256 bal = plain.balanceOf(stealth);
        vm.warp(at);
        (bool ok, bytes memory ret) = _call(relayer, w, sig, 0);
        if (err == bytes4(0)) {
            assertTrue(ok, "executes");
            assertEq(fwd.executedAt(fwd.hashWithdrawal(w)), at);
            assertEq(plain.balanceOf(stealth), bal - w.amount);
        } else {
            assertFalse(ok, "reverts");
            assertEq(_selector(ret), err);
            _assertNoExecution(w, bal);
        }
    }

    // ------------------------------------------------------------ notBefore

    /// forge-config: default.fuzz.runs = 1000
    function testFuzz_notBefore_oneSecondBefore(uint256 start, uint256 len) public {
        start = bound(start, T0 + 1, T0 + 365 days);
        len = bound(len, 0, 30 days);
        _expectAt(_window(start, start + len), start - 1, StealthForwarder.NotYet.selector);
    }

    /// forge-config: default.fuzz.runs = 1000
    function testFuzz_notBefore_exactly(uint256 start, uint256 len) public {
        start = bound(start, T0, T0 + 365 days);
        len = bound(len, 0, 30 days);
        _expectAt(_window(start, start + len), start, bytes4(0));
    }

    /// forge-config: default.fuzz.runs = 1000
    function testFuzz_notBefore_oneSecondAfter(uint256 start, uint256 len) public {
        start = bound(start, T0, T0 + 365 days);
        len = bound(len, 1, 30 days);
        _expectAt(_window(start, start + len), start + 1, bytes4(0));
    }

    // ------------------------------------------------------------ deadline

    /// forge-config: default.fuzz.runs = 1000
    function testFuzz_deadline_oneSecondBefore(uint256 start, uint256 len) public {
        start = bound(start, T0, T0 + 365 days);
        len = bound(len, 1, 30 days);
        _expectAt(_window(start, start + len), start + len - 1, bytes4(0));
    }

    /// forge-config: default.fuzz.runs = 1000
    function testFuzz_deadline_exactly(uint256 start, uint256 len) public {
        start = bound(start, T0, T0 + 365 days);
        len = bound(len, 0, 30 days);
        _expectAt(_window(start, start + len), start + len, bytes4(0));
    }

    /// forge-config: default.fuzz.runs = 1000
    function testFuzz_deadline_oneSecondAfter(uint256 start, uint256 len) public {
        start = bound(start, T0, T0 + 365 days);
        len = bound(len, 0, 30 days);
        _expectAt(_window(start, start + len), start + len + 1, StealthForwarder.Expired.selector);
    }

    // ------------------------------------------------------------ one-second and inverted windows

    /// @notice notBefore == deadline: executable in exactly that second, NotYet one second before, Expired after.
    /// forge-config: default.fuzz.runs = 1000
    function testFuzz_singleSecondWindow(uint256 t, uint256 which) public {
        t = bound(t, T0 + 1, T0 + 365 days);
        which = which % 3;
        StealthForwarder.Withdrawal memory w = _window(t, t);
        if (which == 0) _expectAt(w, t - 1, StealthForwarder.NotYet.selector);
        else if (which == 1) _expectAt(w, t, bytes4(0));
        else _expectAt(w, t + 1, StealthForwarder.Expired.selector);
    }

    /// @notice deadline == notBefore - 1: NotYet before notBefore and Expired from notBefore on, so no second
    ///         executes. Checked at the two seconds of the seam.
    /// forge-config: default.fuzz.runs = 1000
    function testFuzz_invertedByOneSecond(uint256 t) public {
        t = bound(t, T0 + 1, T0 + 365 days);
        StealthForwarder.Withdrawal memory w = _window(t, t - 1);
        _expectAt(w, t - 1, StealthForwarder.NotYet.selector);
        _expectAt(w, t, StealthForwarder.Expired.selector);
    }

    // ------------------------------------------------------------ uint64 extremes

    /// @notice notBefore = 0 is never NotYet, and deadline = type(uint64).max never expires before the year 584e9.
    function test_extremes_openWindow() public {
        _expectAt(_window(0, type(uint64).max), T0, bytes4(0));
    }

    /// @notice deadline = 0 is always Expired for any real timestamp.
    function test_extremes_zeroDeadline() public {
        _expectAt(_window(0, 0), T0, StealthForwarder.Expired.selector);
    }

    /// @notice notBefore = type(uint64).max is NotYet at the last second before it and executes at it.
    function test_extremes_maxNotBefore() public {
        StealthForwarder.Withdrawal memory w = _window(type(uint64).max, type(uint64).max);
        _expectAt(w, uint256(type(uint64).max) - 1, StealthForwarder.NotYet.selector);
        _expectAt(w, type(uint64).max, bytes4(0));
    }

    /// @notice A timestamp above type(uint64).max (not reachable on a real chain) is Expired for every deadline.
    function test_extremes_timestampAboveUint64() public {
        _expectAt(_window(0, type(uint64).max), uint256(type(uint64).max) + 1, StealthForwarder.Expired.selector);
    }

    // ------------------------------------------------------------ exclusivity edge

    /// @notice exclusiveUntil is exclusive: another relayer gets Exclusive one second before and passes exactly at it.
    /// forge-config: default.fuzz.runs = 1000
    function testFuzz_exclusiveUntil_edge(uint256 until, bool atEdge) public {
        until = bound(until, T0 + 1, T0 + 7 days);
        StealthForwarder.Withdrawal memory w = _window(T0, T0 + 30 days);
        w.exclusiveRelayer = relayer;
        w.exclusiveUntil = uint64(until);
        bytes memory sig = _signW(w);
        uint256 bal = plain.balanceOf(stealth);
        vm.warp(atEdge ? until : until - 1);
        (bool ok, bytes memory ret) = _call(relayer2, w, sig, 0);
        if (atEdge) {
            assertTrue(ok);
            (, address by) = fwd.executions(fwd.hashWithdrawal(w));
            assertEq(by, relayer2);
        } else {
            assertFalse(ok);
            assertEq(_selector(ret), StealthForwarder.Exclusive.selector);
            _assertNoExecution(w, bal);
        }
    }

    /// @notice Time checks run before exclusivity: outside the window the exclusive relayer and others both get the
    ///         time error, not Exclusive.
    /// forge-config: default.fuzz.runs = 1000
    function testFuzz_timeCheckedBeforeExclusivity(uint256 start, bool early) public {
        start = bound(start, T0 + 1, T0 + 30 days);
        StealthForwarder.Withdrawal memory w = _window(start, start + 1 hours);
        w.exclusiveRelayer = relayer;
        w.exclusiveUntil = type(uint64).max;
        bytes memory sig = _signW(w);
        vm.warp(early ? start - 1 : start + 1 hours + 1);
        bytes4 want = early ? StealthForwarder.NotYet.selector : StealthForwarder.Expired.selector;
        (bool ok, bytes memory ret) = _call(relayer2, w, sig, 0);
        assertFalse(ok);
        assertEq(_selector(ret), want);
        (ok, ret) = _call(relayer, w, sig, 0);
        assertFalse(ok);
        assertEq(_selector(ret), want);
    }
}
