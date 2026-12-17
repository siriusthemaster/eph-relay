// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Base} from "./Base.t.sol";
import {StealthForwarder} from "../src/StealthForwarder.sol";
import {ECDSA} from "../src/lib/ECDSA.sol";

/// @notice C-136: withdraw() calldata decoding under malformed lengths, offsets, narrow words and stealth signatures.
///         Each test starts from one honest withdraw calldata (EIP-7702 delegate pull, no sponsor, fee 0), changes
///         it in one place, sends the raw bytes, and checks the exact outcome class:
///         - a malformed stealth signature reverts with a named error (ECDSA.BadSignature or BadSigner);
///         - malformed ABI framing (truncation, a length or offset that leaves the calldata, a narrow word with
///           dirty high bits on a field that is read) is refused by the Solidity ABI decoder, which reverts with
///           empty data (no named error), before any state changes;
///         - framing the decoder does not look at (trailing bytes, a missing or cut length word of the unread
///           Sponsor.signature, a narrow field the delegate path never reads) runs the exact withdrawal the
///           stealth key signed: same digest, recipient, amount and executor.
///         In every case nothing runs that the stealth key did not sign, and a refused call does not use up the
///         signed withdrawal: the honest calldata still executes afterwards. `isolate = true` makes each top-level
///         call its own transaction, so the once-per-tx flag does not carry over.
contract WithdrawDecodeFuzzTest is Base {
    uint256 constant AMOUNT = 100e18;
    // head word indexes after the 4 byte selector: Withdrawal is 10 static words, then the three offsets and fee
    uint256 constant W_SIG_OFFSET = 10;
    uint256 constant W_PULL_OFFSET = 11;
    uint256 constant W_SP_OFFSET = 13;

    StealthForwarder.Withdrawal w;
    bytes32 digest;
    bytes honest;

    function setUp() public override {
        super.setUp();
        vm.signAndAttachDelegation(address(delegate), stealthPk);
        w = _w(address(eph), AMOUNT, 0);
        digest = fwd.hashWithdrawal(w);
        honest = abi.encodeCall(fwd.withdraw, (w, _signW(w), _delegatePull(), 0, _noSponsor()));
        // layout sanity: sig tail right after the 14 head words, a 65 byte signature padded to 96
        require(_word(honest, W_SIG_OFFSET) == 14 * 32, "sig offset");
        require(_word(honest, 14) == 65, "sig length");
        require(_word(honest, W_PULL_OFFSET) == 14 * 32 + 32 + 96, "pull offset");
    }

    // ------------------------------------------------------------------ malformed lengths

    /// @notice Truncation anywhere before the last word, including inside the selector, reverts with empty data.
    /// forge-config: default.fuzz.runs = 10000
    function testFuzz_truncatedCalldata(uint256 len) public {
        len = bound(len, 0, honest.length - 33);
        _assertRefused(_prefix(len), "");
        _assertHonestStillRuns();
    }

    /// @notice The last word of the encoding is the length of Sponsor.signature (0 here). The decoder checks a
    ///         dynamic calldata field only when the code reads it, and the unsponsored path never reads
    ///         sp.signature, so cutting any part of that word still runs exactly the signed withdrawal.
    /// forge-config: default.fuzz.runs = 10000
    function testFuzz_truncatedUnreadSponsorSigLength(uint256 cut) public {
        cut = bound(cut, 1, 32);
        assertEq(_word(honest, _spWord(6)), 0, "last word is the empty sponsor signature length");
        assertEq(honest.length, 4 + 32 * (_spWord(6) + 1), "and it is the last word");
        _assertRunsAsSigned(_prefix(honest.length - cut));
    }

    /// @notice Bytes appended after the ABI encoding are ignored: the signed withdrawal runs unchanged.
    /// forge-config: default.fuzz.runs = 10000
    function testFuzz_trailingBytesIgnored(bytes calldata extra) public {
        vm.assume(extra.length != 0 && extra.length <= 512);
        _assertRunsAsSigned(bytes.concat(honest, extra));
    }

    /// @notice The stealthSig length word says L != 65. If L bytes still fit inside the calldata the decoder hands
    ///         over an L byte signature and the forwarder refuses it with ECDSA.BadSignature; if they do not fit the
    ///         decoder reverts with empty data.
    /// forge-config: default.fuzz.runs = 10000
    function testFuzz_sigLengthWordLies(uint256 len) public {
        vm.assume(len != 65);
        bytes memory cd = _withWord(honest, 14, len);
        uint256 room = honest.length - 4 - (14 * 32 + 32);
        _assertRefused(cd, len <= room ? abi.encodeWithSelector(ECDSA.BadSignature.selector) : bytes(""));
        _assertHonestStillRuns();
    }

    /// @notice The stealthSig offset points anywhere else. Out of bounds: empty revert. In bounds: whatever bytes
    ///         sit there are read as the signature and refused by name (BadSignature or BadSigner). Never executes.
    /// forge-config: default.fuzz.runs = 10000
    function testFuzz_sigOffsetLies(uint256 off) public {
        off = off % 4 == 0 ? bound(off, 0, honest.length + 64) : off;
        vm.assume(off != 14 * 32);
        bytes memory cd = _withWord(honest, W_SIG_OFFSET, off);
        (bool ok, bytes memory ret) = _send(cd);
        assertFalse(ok, "executed with a moved signature");
        assertTrue(
            ret.length == 0 || _is(ret, ECDSA.BadSignature.selector) || _is(ret, StealthForwarder.BadSigner.selector),
            "unnamed revert data"
        );
        _assertNothingRan();
        _assertHonestStillRuns();
    }

    /// @notice The Pull or Sponsor offset points anywhere else. The signed Withdrawal is in the static head, so the
    ///         call either reverts with no effect or runs exactly the signed withdrawal through some pull mode.
    /// forge-config: default.fuzz.runs = 10000
    function testFuzz_pullOrSponsorOffsetLies(bool pull, uint256 off) public {
        off = off % 4 == 0 ? bound(off, 0, honest.length + 64) : off;
        bytes memory cd = _withWord(honest, pull ? W_PULL_OFFSET : W_SP_OFFSET, off);
        (bool ok,) = _send(cd);
        if (ok) _assertSignedEffect();
        else _assertNothingRan();
    }

    // ------------------------------------------------------------------ narrow words with dirty high bits

    /// @notice Pull.mode outside the enum (3 and above) is refused by the decoder with empty data.
    /// forge-config: default.fuzz.runs = 10000
    function testFuzz_pullModeOutOfRange(uint256 mode) public {
        mode = bound(mode, 3, type(uint256).max);
        _assertRefused(_withWord(honest, _pullWord(0), mode), "");
        _assertHonestStillRuns();
    }

    /// @notice Sponsor.integrator with any bit above 160 set is refused by the decoder with empty data (the field
    ///         is read on every call).
    /// forge-config: default.fuzz.runs = 10000
    function testFuzz_sponsorIntegratorDirty(uint256 bit) public {
        bit = bound(bit, 160, 255);
        _assertRefused(_withWord(honest, _spWord(0), uint256(1) << bit), "");
        _assertHonestStillRuns();
    }

    /// @notice Narrow Pull and Sponsor fields that the delegate path without a sponsor never reads (Pull.v,
    ///         Sponsor.payIn, Sponsor.deadline) are not validated: a dirty word there still runs exactly the signed
    ///         withdrawal. They are not part of the stealth signature, so nothing the user signed changes.
    /// forge-config: default.fuzz.runs = 10000
    function testFuzz_unreadNarrowFieldsDirty(uint256 which, uint256 value) public {
        which = bound(which, 0, 2);
        uint256 idx = which == 0 ? _pullWord(2) : which == 1 ? _spWord(3) : _spWord(4);
        uint256 width = which == 0 ? 8 : which == 1 ? 8 : 64;
        value |= uint256(1) << bound(value, width, 255); // at least one bit above the type width
        _assertRunsAsSigned(_withWord(honest, idx, value));
    }

    // ------------------------------------------------------------------ malformed stealth signatures

    /// @notice Random signature bytes of any length up to 200: length != 65 is BadSignature, a random 65 byte
    ///         signature is BadSignature (bad v, high s, no recovery) or BadSigner (recovers another address).
    /// forge-config: default.fuzz.runs = 10000
    function testFuzz_randomStealthSig(bytes calldata sig) public {
        vm.assume(sig.length <= 200);
        bytes memory cd = abi.encodeCall(fwd.withdraw, (w, sig, _delegatePull(), 0, _noSponsor()));
        (bool ok, bytes memory ret) = _send(cd);
        assertFalse(ok, "random signature executed");
        if (sig.length != 65) {
            assertEq(ret, abi.encodeWithSelector(ECDSA.BadSignature.selector));
        } else {
            assertTrue(
                _is(ret, ECDSA.BadSignature.selector) || _is(ret, StealthForwarder.BadSigner.selector), "unnamed"
            );
        }
        _assertNothingRan();
        _assertHonestStillRuns();
    }

    /// @notice The honest signature with one byte changed, or cut to 64 bytes, or with bytes appended inside the
    ///         length: refused by name, never executed.
    /// forge-config: default.fuzz.runs = 10000
    function testFuzz_mangledStealthSig(uint256 pos, uint8 delta, uint8 kind) public {
        bytes memory sig = _signW(w);
        kind = kind % 3;
        if (kind == 0) {
            vm.assume(delta != 0);
            pos = bound(pos, 0, 64);
            sig[pos] = bytes1(uint8(sig[pos]) ^ delta);
        } else if (kind == 1) {
            assembly {
                mstore(sig, 64)
            }
        } else {
            sig = bytes.concat(sig, new bytes(bound(pos, 1, 64)));
        }
        bytes memory cd = abi.encodeCall(fwd.withdraw, (w, sig, _delegatePull(), 0, _noSponsor()));
        (bool ok, bytes memory ret) = _send(cd);
        assertFalse(ok, "mangled signature executed");
        assertTrue(_is(ret, ECDSA.BadSignature.selector) || _is(ret, StealthForwarder.BadSigner.selector), "unnamed");
        _assertNothingRan();
        _assertHonestStillRuns();
    }

    /// @notice Control: the honest calldata runs once, and a second copy is AlreadyExecuted.
    function test_honestControl() public {
        _assertRunsAsSigned(honest);
        (bool ok, bytes memory ret) = _send(honest);
        assertFalse(ok);
        assertEq(ret, abi.encodeWithSelector(StealthForwarder.AlreadyExecuted.selector));
    }

    // ------------------------------------------------------------------ helpers

    function _send(bytes memory cd) internal returns (bool ok, bytes memory ret) {
        vm.prank(relayer);
        (ok, ret) = address(fwd).call(cd);
    }

    function _assertRefused(bytes memory cd, bytes memory want) internal {
        (bool ok, bytes memory ret) = _send(cd);
        assertFalse(ok, "malformed calldata executed");
        assertEq(ret, want, "revert data");
        _assertNothingRan();
    }

    function _assertNothingRan() internal view {
        assertEq(fwd.executedAt(digest), 0, "withdrawal recorded");
        assertEq(eph.balanceOf(recipient), 0, "recipient paid");
        assertEq(eph.balanceOf(stealth), 50_000e18, "stealth debited");
    }

    function _assertRunsAsSigned(bytes memory cd) internal {
        (bool ok, bytes memory ret) = _send(cd);
        assertTrue(ok, "signed withdrawal did not run");
        assertEq(abi.decode(ret, (bytes32)), digest, "digest");
        _assertSignedEffect();
    }

    function _assertSignedEffect() internal view {
        (uint64 at, address by) = fwd.executions(digest);
        assertEq(at, _now(), "executedAt");
        assertEq(by, relayer, "executor");
        assertEq(eph.balanceOf(recipient), AMOUNT, "recipient");
        assertEq(eph.balanceOf(stealth), 50_000e18 - AMOUNT, "stealth");
        assertEq(eph.balanceOf(relayer), 10 * BOND, "relayer took a fee");
    }

    function _assertHonestStillRuns() internal {
        _assertRunsAsSigned(honest);
    }

    function _prefix(uint256 len) internal view returns (bytes memory cd) {
        cd = new bytes(len);
        for (uint256 i = 0; i < len; i++) {
            cd[i] = honest[i];
        }
    }

    function _pullWord(uint256 k) internal view returns (uint256) {
        return _word(honest, W_PULL_OFFSET) / 32 + k;
    }

    function _spWord(uint256 k) internal view returns (uint256) {
        return _word(honest, W_SP_OFFSET) / 32 + k;
    }

    function _word(bytes memory cd, uint256 idx) internal pure returns (uint256 v) {
        uint256 at = 4 + 32 * idx;
        assembly {
            v := mload(add(add(cd, 32), at))
        }
    }

    function _withWord(bytes memory cd, uint256 idx, uint256 v) internal pure returns (bytes memory out) {
        out = bytes.concat(cd);
        uint256 at = 4 + 32 * idx;
        assembly {
            mstore(add(add(out, 32), at), v)
        }
    }

    function _is(bytes memory ret, bytes4 sel) internal pure returns (bool) {
        return ret.length == 4 && bytes4(ret) == sel;
    }
}
