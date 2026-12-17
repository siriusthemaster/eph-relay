// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {ForwarderFuzzHarness} from "./ForwarderFuzzHarness.sol";
import {StealthForwarder} from "../src/StealthForwarder.sol";
import {ECDSA} from "../src/lib/ECDSA.sol";

/// @notice Signature malleability tests for the stealth signature on a withdrawal (C-077): high s, the low-s bound,
///         zero r or s, r at or above the group order, wrong v, wrong length. Forwarder.t.sol has one example
///         (test_revert_malleableSignature, permit pull); this file fuzzes the digest and the bad component. Every
///         rejected attempt must leave no execution record and must not burn the withdrawal: the honest signature
///         still executes afterwards.
contract ForwarderSignatureFuzzTest is ForwarderFuzzHarness {
    function _wn(uint256 nonce) internal view returns (StealthForwarder.Withdrawal memory w) {
        w = _w(address(plain), 100e6, 0);
        w.nonce = nonce;
    }

    function _parts(StealthForwarder.Withdrawal memory w) internal view returns (uint8 v, bytes32 r, bytes32 s) {
        (v, r, s) = vm.sign(stealthPk, fwd.hashWithdrawal(w));
        assertLe(uint256(s), HALF_N, "forge signs low-s");
    }

    /// @dev Submits bad, expects one of the allowed selectors and no trace, then proves the honest sig still works.
    function _rejectThenHonest(StealthForwarder.Withdrawal memory w, bytes memory bad, bytes4 want, bytes4 alt) internal {
        uint256 bal = plain.balanceOf(stealth);
        (bool ok, bytes memory ret) = _call(relayer, w, bad, 0);
        assertFalse(ok, "bad signature rejected");
        bytes4 sel = _selector(ret);
        assertTrue(sel == want || (alt != bytes4(0) && sel == alt), "expected error");
        _assertNoExecution(w, bal);

        (ok,) = _call(relayer, w, _signW(w), 0);
        assertTrue(ok, "honest signature still executes");
        assertEq(plain.balanceOf(recipient), w.amount);
    }

    // ------------------------------------------------------------ high s

    /// @notice The malleable twin (r, n - s, v flipped) recovers the same signer on raw ecrecover but is rejected.
    /// forge-config: default.fuzz.runs = 1000
    function testFuzz_highS_malleableTwin(uint256 nonce) public {
        StealthForwarder.Withdrawal memory w = _wn(nonce);
        (uint8 v, bytes32 r, bytes32 s) = _parts(w);
        bytes32 s2 = bytes32(SECP_N - uint256(s));
        uint8 v2 = v == 27 ? 28 : 27;
        assertEq(ecrecover(fwd.hashWithdrawal(w), v2, r, s2), stealth, "twin is a valid raw signature");
        _rejectThenHonest(w, abi.encodePacked(r, s2, v2), ECDSA.BadSignature.selector, bytes4(0));
    }

    /// @notice Any s above HALF_N is rejected with BadSignature, whatever r and v (27 or 28).
    /// forge-config: default.fuzz.runs = 1000
    function testFuzz_highS_any(uint256 nonce, bytes32 r, uint256 s, bool v28) public {
        s = bound(s, HALF_N + 1, type(uint256).max);
        StealthForwarder.Withdrawal memory w = _wn(nonce);
        _rejectThenHonest(w, abi.encodePacked(r, bytes32(s), v28 ? uint8(28) : uint8(27)), ECDSA.BadSignature.selector, bytes4(0));
    }

    /// @notice The low-s bound is inclusive: with a real r, s = HALF_N passes the malleability check and recovers some
    ///         other account (BadSigner); s = HALF_N + 1 fails it (BadSignature).
    /// forge-config: default.fuzz.runs = 1000
    function testFuzz_lowSBoundary(uint256 nonce, bool v28) public {
        StealthForwarder.Withdrawal memory w = _wn(nonce);
        (, bytes32 r,) = _parts(w);
        uint8 v = v28 ? 28 : 27;
        uint256 bal = plain.balanceOf(stealth);
        (bool ok, bytes memory ret) = _call(relayer, w, abi.encodePacked(r, bytes32(HALF_N), v), 0);
        assertFalse(ok);
        assertEq(_selector(ret), StealthForwarder.BadSigner.selector, "s == HALF_N passes the check");
        _assertNoExecution(w, bal);
        _rejectThenHonest(w, abi.encodePacked(r, bytes32(HALF_N + 1), v), ECDSA.BadSignature.selector, bytes4(0));
    }

    // ------------------------------------------------------------ zero r, zero s, r out of range

    /// forge-config: default.fuzz.runs = 1000
    function testFuzz_zeroR(uint256 nonce, uint256 s, bool v28) public {
        s = bound(s, 0, HALF_N);
        StealthForwarder.Withdrawal memory w = _wn(nonce);
        _rejectThenHonest(w, abi.encodePacked(bytes32(0), bytes32(s), v28 ? uint8(28) : uint8(27)), ECDSA.BadSignature.selector, bytes4(0));
    }

    /// forge-config: default.fuzz.runs = 1000
    function testFuzz_zeroS(uint256 nonce, bool keepRealR, bytes32 r, bool v28) public {
        StealthForwarder.Withdrawal memory w = _wn(nonce);
        if (keepRealR) (, r,) = _parts(w);
        _rejectThenHonest(w, abi.encodePacked(r, bytes32(0), v28 ? uint8(28) : uint8(27)), ECDSA.BadSignature.selector, bytes4(0));
    }

    function test_zeroRAndS() public {
        _rejectThenHonest(_wn(7), abi.encodePacked(bytes32(0), bytes32(0), uint8(27)), ECDSA.BadSignature.selector, bytes4(0));
    }

    /// @notice r at or above the group order is not a valid signature: ecrecover returns nothing, BadSignature.
    /// forge-config: default.fuzz.runs = 1000
    function testFuzz_rAtOrAboveOrder(uint256 nonce, uint256 r, bool v28) public {
        r = bound(r, SECP_N, type(uint256).max);
        StealthForwarder.Withdrawal memory w = _wn(nonce);
        (,, bytes32 s) = _parts(w);
        _rejectThenHonest(w, abi.encodePacked(bytes32(r), s, v28 ? uint8(28) : uint8(27)), ECDSA.BadSignature.selector, bytes4(0));
    }

    // ------------------------------------------------------------ wrong v

    /// @notice Any v other than 27 or 28 (including 0, 1 and EIP-155 style values) is BadSignature.
    /// forge-config: default.fuzz.runs = 1000
    function testFuzz_wrongV(uint256 nonce, uint8 v) public {
        vm.assume(v != 27 && v != 28);
        StealthForwarder.Withdrawal memory w = _wn(nonce);
        (, bytes32 r, bytes32 s) = _parts(w);
        _rejectThenHonest(w, abi.encodePacked(r, s, v), ECDSA.BadSignature.selector, bytes4(0));
    }

    function test_wrongV_zeroAndOne() public {
        StealthForwarder.Withdrawal memory w = _wn(9);
        (uint8 v, bytes32 r, bytes32 s) = _parts(w);
        uint256 bal = plain.balanceOf(stealth);
        (bool ok, bytes memory ret) = _call(relayer, w, abi.encodePacked(r, s, v - 27), 0);
        assertFalse(ok);
        assertEq(_selector(ret), ECDSA.BadSignature.selector, "v - 27 form is not accepted");
        _assertNoExecution(w, bal);
        _rejectThenHonest(w, abi.encodePacked(r, s, uint8(v == 27 ? 1 : 0)), ECDSA.BadSignature.selector, bytes4(0));
    }

    /// @notice The other parity (27 <-> 28) with the same low r and s recovers a different account or nothing. It is
    ///         never accepted as the stealth key.
    /// forge-config: default.fuzz.runs = 1000
    function testFuzz_flippedV(uint256 nonce) public {
        StealthForwarder.Withdrawal memory w = _wn(nonce);
        (uint8 v, bytes32 r, bytes32 s) = _parts(w);
        _rejectThenHonest(
            w, abi.encodePacked(r, s, v == 27 ? uint8(28) : uint8(27)), StealthForwarder.BadSigner.selector, ECDSA.BadSignature.selector
        );
    }

    // ------------------------------------------------------------ length

    /// @notice Any length other than 65 is BadSignature, including the 64 byte EIP-2098 compact form and a valid
    ///         65 byte signature with trailing bytes.
    /// forge-config: default.fuzz.runs = 1000
    function testFuzz_wrongLength(uint256 nonce, uint256 len) public {
        len = bound(len, 0, 200);
        vm.assume(len != 65);
        StealthForwarder.Withdrawal memory w = _wn(nonce);
        bytes memory good = _signW(w);
        bytes memory bad = new bytes(len);
        for (uint256 i = 0; i < len; i++) {
            bad[i] = i < 65 ? good[i] : bytes1(0x00);
        }
        _rejectThenHonest(w, bad, ECDSA.BadSignature.selector, bytes4(0));
    }

    function test_eip2098Compact_rejected() public {
        StealthForwarder.Withdrawal memory w = _wn(11);
        (uint8 v, bytes32 r, bytes32 s) = _parts(w);
        bytes32 vs = bytes32(uint256(s) | (uint256(v - 27) << 255));
        _rejectThenHonest(w, abi.encodePacked(r, vs), ECDSA.BadSignature.selector, bytes4(0));
    }
}
