// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {ForwarderFuzzHarness, TwoInOneTx} from "./ForwarderFuzzHarness.sol";
import {StealthForwarder} from "../src/StealthForwarder.sol";
import {ECDSA} from "../src/lib/ECDSA.sol";

/// @notice Fuzz tests for the withdrawal rules in StealthForwarder._withdraw and the digest in hashWithdrawal.
///         Helpers live in ForwarderFuzzHarness. Every fuzz test runs at least 1,000 cases (inline forge-config).
contract ForwarderFuzzTest is ForwarderFuzzHarness {
    // ------------------------------------------------------------ 1. fee caps

    /// @notice Any fee above maxFee or above the MAX_FEE_BPS share reverts FeeTooHigh; anything else passes.
    /// forge-config: default.fuzz.runs = 1000
    function testFuzz_feeCap(uint256 amount, uint256 maxFee, uint256 fee) public {
        amount = bound(amount, 1, 50_000e18);
        maxFee = bound(maxFee, 0, amount);
        fee = bound(fee, 0, amount);
        StealthForwarder.Withdrawal memory w = _w(address(eph), amount, maxFee);
        bytes memory sig = _signW(w);
        bool tooHigh = fee > maxFee || fee * 10_000 > amount * _bps();
        if (tooHigh) {
            vm.expectRevert(StealthForwarder.FeeTooHigh.selector);
            vm.prank(relayer);
            fwd.withdraw(w, sig, _delegatePull(), fee, _noSponsor());
        } else {
            uint256 before = eph.balanceOf(relayer);
            vm.prank(relayer);
            fwd.withdraw(w, sig, _delegatePull(), fee, _noSponsor());
            assertEq(eph.balanceOf(relayer) - before, fee);
            assertEq(eph.balanceOf(recipient), amount - fee);
        }
    }

    /// @notice The largest fee both caps allow passes; one unit more reverts FeeTooHigh.
    /// forge-config: default.fuzz.runs = 1000
    function testFuzz_feeAtExactBound(uint256 amount, uint256 maxFee) public {
        amount = bound(amount, 1, 50_000e18);
        maxFee = bound(maxFee, 0, amount);
        uint256 bpsCap = amount * _bps() / 10_000;
        uint256 cap = maxFee < bpsCap ? maxFee : bpsCap;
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

    // ------------------------------------------------------------ 2. time window

    /// @notice Before notBefore reverts NotYet, after deadline reverts Expired, inside [notBefore, deadline] passes.
    /// forge-config: default.fuzz.runs = 1000
    function testFuzz_timeWindow(uint256 startOffset, uint256 length, uint256 at) public {
        uint256 t0 = _now();
        startOffset = bound(startOffset, 0, 30 days);
        length = bound(length, 0, 30 days);
        at = bound(at, t0, t0 + 70 days);
        StealthForwarder.Withdrawal memory w = _w(address(plain), 100e6, 0);
        w.notBefore = uint64(t0 + startOffset);
        w.deadline = uint64(t0 + startOffset + length);
        bytes memory sig = _signW(w);
        vm.warp(at);
        vm.prank(relayer);
        if (at < w.notBefore) {
            vm.expectRevert(StealthForwarder.NotYet.selector);
        } else if (at > w.deadline) {
            vm.expectRevert(StealthForwarder.Expired.selector);
        }
        fwd.withdraw(w, sig, _delegatePull(), 0, _noSponsor());
        if (at >= w.notBefore && at <= w.deadline) assertEq(fwd.executedAt(fwd.hashWithdrawal(w)), at);
    }

    /// @notice A window that closes before it opens can never execute.
    /// forge-config: default.fuzz.runs = 1000
    function testFuzz_invertedWindowNeverExecutes(uint256 notBefore, uint256 deadline, uint256 at) public {
        uint256 t0 = _now();
        notBefore = bound(notBefore, t0 + 1, t0 + 30 days);
        deadline = bound(deadline, t0, notBefore - 1);
        at = bound(at, t0, t0 + 60 days);
        StealthForwarder.Withdrawal memory w = _w(address(plain), 100e6, 0);
        w.notBefore = uint64(notBefore);
        w.deadline = uint64(deadline);
        bytes memory sig = _signW(w);
        vm.warp(at);
        (bool ok, bytes memory ret) = _call(relayer, w, sig, 0);
        assertFalse(ok);
        bytes4 sel = _selector(ret);
        assertTrue(sel == StealthForwarder.NotYet.selector || sel == StealthForwarder.Expired.selector);
    }

    // ------------------------------------------------------------ 3. exclusivity

    /// @notice Another caller reverts Exclusive strictly before exclusiveUntil and passes from exclusiveUntil on.
    /// forge-config: default.fuzz.runs = 1000
    function testFuzz_exclusivity_otherCaller(address caller, uint256 window, uint256 at) public {
        vm.assume(caller != relayer && caller != address(0));
        uint256 t0 = _now();
        window = bound(window, 0, 7 days);
        at = bound(at, t0, t0 + 14 days);
        StealthForwarder.Withdrawal memory w = _w(address(plain), 100e6, 0);
        w.deadline = uint64(t0 + 30 days);
        w.exclusiveRelayer = relayer;
        w.exclusiveUntil = uint64(t0 + window);
        bytes memory sig = _signW(w);
        vm.warp(at);
        if (at < w.exclusiveUntil) vm.expectRevert(StealthForwarder.Exclusive.selector);
        vm.prank(caller);
        fwd.withdraw(w, sig, _delegatePull(), 0, _noSponsor());
    }

    /// @notice The exclusive relayer itself is never blocked by the window.
    /// forge-config: default.fuzz.runs = 1000
    function testFuzz_exclusivity_exclusiveRelayerAlwaysPasses(uint256 window, uint256 at) public {
        uint256 t0 = _now();
        window = bound(window, 0, 7 days);
        at = bound(at, t0, t0 + 14 days);
        StealthForwarder.Withdrawal memory w = _w(address(plain), 100e6, 0);
        w.deadline = uint64(t0 + 30 days);
        w.exclusiveRelayer = relayer;
        w.exclusiveUntil = uint64(t0 + window);
        bytes memory sig = _signW(w);
        vm.warp(at);
        vm.prank(relayer);
        fwd.withdraw(w, sig, _delegatePull(), 0, _noSponsor());
        (, address by) = fwd.executions(fwd.hashWithdrawal(w));
        assertEq(by, relayer);
    }

    /// @notice exclusiveRelayer == address(0) means no exclusivity, whatever exclusiveUntil says.
    /// forge-config: default.fuzz.runs = 1000
    function testFuzz_exclusivity_zeroRelayerIsOpen(address caller, uint64 exclusiveUntil) public {
        vm.assume(caller != address(0));
        StealthForwarder.Withdrawal memory w = _w(address(plain), 100e6, 0);
        w.exclusiveUntil = exclusiveUntil;
        bytes memory sig = _signW(w);
        vm.prank(caller);
        fwd.withdraw(w, sig, _delegatePull(), 0, _noSponsor());
    }

    // ------------------------------------------------------------ 4. replay and once per transaction

    /// @notice A withdrawal that ran once reverts AlreadyExecuted for any later caller at any later time.
    /// forge-config: default.fuzz.runs = 1000
    function testFuzz_replay(uint256 nonce, address second, uint256 later) public {
        vm.assume(second != address(0));
        StealthForwarder.Withdrawal memory w = _w(address(plain), 100e6, 0);
        w.nonce = nonce;
        bytes memory sig = _signW(w);
        vm.prank(relayer);
        bytes32 d = fwd.withdraw(w, sig, _delegatePull(), 0, _noSponsor());
        (uint64 at, address by) = fwd.executions(d);
        later = bound(later, 0, 1 days);
        _skip(later);
        vm.expectRevert(StealthForwarder.AlreadyExecuted.selector);
        vm.prank(second);
        fwd.withdraw(w, sig, _delegatePull(), 0, _noSponsor());
        (uint64 at2, address by2) = fwd.executions(d);
        assertEq(at2, at, "first execution record is kept");
        assertEq(by2, by);
        assertEq(plain.balanceOf(recipient), 100e6, "paid once");
    }

    /// @notice Two withdrawals in one transaction revert OneWithdrawalPerTx, whatever their nonces (also when equal).
    /// forge-config: default.fuzz.runs = 1000
    function testFuzz_oneWithdrawalPerTx(uint256 nonceA, uint256 nonceB) public {
        StealthForwarder.Withdrawal memory a = _w(address(plain), 100e6, 0);
        StealthForwarder.Withdrawal memory b = _w(address(plain), 100e6, 0);
        a.nonce = nonceA;
        b.nonce = nonceB;
        bytes memory sa = _signW(a);
        bytes memory sb = _signW(b);
        TwoInOneTx h = new TwoInOneTx();
        vm.expectRevert(StealthForwarder.OneWithdrawalPerTx.selector);
        h.run(fwd, a, sa, b, sb, _delegatePull());
        assertEq(fwd.executedAt(fwd.hashWithdrawal(a)), 0, "first withdrawal rolled back too");
        assertEq(plain.balanceOf(recipient), 0);
    }

    // ------------------------------------------------------------ 5. digest binding

    /// @notice hashWithdrawal is the EIP-712 digest of all ten fields under this forwarder's domain.
    /// forge-config: default.fuzz.runs = 1000
    function testFuzz_hashMatchesEip712(StealthForwarder.Withdrawal memory w) public view {
        bytes32 structHash = keccak256(
            abi.encode(
                fwd.WITHDRAWAL_TYPEHASH(),
                w.stealth,
                w.token,
                w.amount,
                w.recipient,
                w.maxFee,
                w.nonce,
                w.notBefore,
                w.deadline,
                w.exclusiveRelayer,
                w.exclusiveUntil
            )
        );
        bytes32 domain = keccak256(
            abi.encode(
                keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"),
                keccak256("ephemeral StealthForwarder"),
                keccak256("1"),
                block.chainid,
                address(fwd)
            )
        );
        assertEq(fwd.hashWithdrawal(w), keccak256(abi.encodePacked("\x19\x01", domain, structHash)));
    }

    /// @notice Changing any single field changes the digest.
    /// forge-config: default.fuzz.runs = 1000
    function testFuzz_everyFieldIsBound(StealthForwarder.Withdrawal memory w, uint256 field, uint256 seed) public view {
        StealthForwarder.Withdrawal memory m = _flip(w, field, seed);
        assertTrue(fwd.hashWithdrawal(m) != fwd.hashWithdrawal(w));
    }

    /// @notice The same withdrawal hashes differently on another chain id and on another forwarder.
    /// forge-config: default.fuzz.runs = 1000
    function testFuzz_chainAndContractBound(StealthForwarder.Withdrawal memory w, uint64 otherChain) public {
        vm.assume(otherChain != block.chainid && otherChain != 0);
        bytes32 here = fwd.hashWithdrawal(w);
        StealthForwarder other = new StealthForwarder(params, fwd.permit2());
        assertTrue(other.hashWithdrawal(w) != here, "other forwarder");
        vm.chainId(otherChain);
        assertTrue(fwd.hashWithdrawal(w) != here, "other chain");
    }

    // ------------------------------------------------------------ 6. a signature is bound to one digest

    /// @notice A stealth signature over withdrawal A never authorizes a withdrawal B that differs in one field.
    ///         B is kept inside the time, fee and exclusivity rules so the signature check is what rejects it.
    /// forge-config: default.fuzz.runs = 1000
    function testFuzz_signatureDoesNotTransfer(uint256 field, uint256 seed) public {
        StealthForwarder.Withdrawal memory a = _w(address(plain), 100e6, 1e6);
        a.nonce = seed;
        bytes memory sigA = _signW(a);
        StealthForwarder.Withdrawal memory b = _w(address(plain), 100e6, 1e6);
        b.nonce = seed;
        field = field % N_FIELDS;
        uint256 v = uint256(keccak256(abi.encode(seed, field)));
        if (field == 0) b.stealth = address(uint160(v));
        else if (field == 1) b.token = address(uint160(v));
        else if (field == 2) b.amount = bound(v, 0, 1e30);
        else if (field == 3) b.recipient = address(uint160(v));
        else if (field == 4) b.maxFee = v;
        else if (field == 5) b.nonce = v;
        else if (field == 6) b.notBefore = uint64(bound(v, 0, a.notBefore - 1));
        else if (field == 7) b.deadline = uint64(bound(v, uint256(a.deadline) + 1, type(uint64).max));
        else if (field == 8) b.exclusiveRelayer = address(uint160(v));
        else b.exclusiveUntil = uint64(v);
        if (field == 0) vm.assume(b.stealth != a.stealth && b.stealth.code.length == 0);
        if (field == 1) vm.assume(b.token != a.token);
        if (field == 2) vm.assume(b.amount != a.amount);
        if (field == 3) vm.assume(b.recipient != a.recipient);
        if (field == 4) vm.assume(b.maxFee != a.maxFee);
        if (field == 5) vm.assume(b.nonce != a.nonce);
        if (field == 8) vm.assume(b.exclusiveRelayer != a.exclusiveRelayer);
        if (field == 9) vm.assume(b.exclusiveUntil != a.exclusiveUntil);

        (bool ok, bytes memory ret) = _call(relayer, b, sigA, 0);
        assertFalse(ok);
        bytes4 sel = _selector(ret);
        assertTrue(sel == StealthForwarder.BadSigner.selector || sel == ECDSA.BadSignature.selector);
        assertEq(fwd.executedAt(fwd.hashWithdrawal(b)), 0);
        assertEq(plain.balanceOf(recipient), 0);
    }

    // ------------------------------------------------------------ 7. replay does not depend on fee, pull or caller

    /// @notice Once a withdrawal ran, a replay is rejected with AlreadyExecuted whatever fee (inside the caps), pull
    ///         mode, pull payload or caller the replayer picks. The digest binds none of those, so replay protection
    ///         must not depend on them either.
    /// forge-config: default.fuzz.runs = 1000
    function testFuzz_replayAnyFeeAnyPull(uint256 fee, uint8 mode, bytes32 junk, address second) public {
        vm.assume(second != address(0));
        StealthForwarder.Withdrawal memory w = _w(address(plain), 100e6, 3e6);
        bytes memory sig = _signW(w);
        vm.prank(relayer);
        bytes32 d = fwd.withdraw(w, sig, _delegatePull(), 1e6, _noSponsor());
        uint256 stealthAfter = plain.balanceOf(stealth);

        fee = bound(fee, 0, 3e6);
        StealthForwarder.Pull memory p;
        p.mode = StealthForwarder.Mode(bound(mode, 0, 2));
        p.permitDeadline = uint256(junk);
        p.r = junk;
        p.s = junk;
        p.permit2Nonce = uint256(junk);
        p.permit2Signature = abi.encodePacked(junk, junk, uint8(27));
        vm.expectRevert(StealthForwarder.AlreadyExecuted.selector);
        vm.prank(second);
        fwd.withdraw(w, sig, p, fee, _noSponsor());
        (uint64 at, address by) = fwd.executions(d);
        assertEq(at, _now());
        assertEq(by, relayer, "first executor kept");
        assertEq(plain.balanceOf(stealth), stealthAfter, "nothing pulled on replay");
    }
}
