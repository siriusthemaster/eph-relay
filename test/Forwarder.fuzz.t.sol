// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Base} from "./Base.t.sol";
import {RelayerParams} from "../src/RelayerParams.sol";
import {StealthForwarder, Sponsor} from "../src/StealthForwarder.sol";
import {ECDSA} from "../src/lib/ECDSA.sol";

/// @notice Runs two withdrawals from one transaction (one external call into this helper).
contract TwoInOneTx {
    function run(
        StealthForwarder f,
        StealthForwarder.Withdrawal calldata a,
        bytes calldata sa,
        StealthForwarder.Withdrawal calldata b,
        bytes calldata sb,
        StealthForwarder.Pull calldata p
    ) external {
        Sponsor memory none;
        f.withdraw(a, sa, p, 0, none);
        f.withdraw(b, sb, p, 0, none);
    }
}

/// @notice Fuzz tests for the withdrawal rules in StealthForwarder._withdraw and the digest in hashWithdrawal.
///         All tests use the EIP-7702 delegate pull, so no per-test permit signature is needed and only the
///         forwarder's own rules decide whether a call goes through. `isolate = true` in foundry.toml makes every
///         top-level call its own transaction, so the transient once-per-tx flag resets between calls.
contract ForwarderFuzzTest is Base {
    uint256 constant N_FIELDS = 10;

    function setUp() public override {
        super.setUp();
        vm.signAndAttachDelegation(address(delegate), stealthPk);
    }

    function _bps() internal view returns (uint256) {
        return params.get(RelayerParams.Param.MAX_FEE_BPS);
    }

    function _call(address by, StealthForwarder.Withdrawal memory w, bytes memory sig, uint256 fee)
        internal
        returns (bool ok, bytes memory ret)
    {
        vm.prank(by);
        (ok, ret) = address(fwd).call(abi.encodeCall(fwd.withdraw, (w, sig, _delegatePull(), fee, _noSponsor())));
    }

    function _selector(bytes memory ret) internal pure returns (bytes4 sel) {
        if (ret.length < 4) return bytes4(0);
        assembly {
            sel := mload(add(ret, 32))
        }
    }

    /// @dev Returns w with exactly one field changed to a different value (XOR with a non-zero delta).
    function _flip(StealthForwarder.Withdrawal memory w, uint256 field, uint256 seed)
        internal
        pure
        returns (StealthForwarder.Withdrawal memory m)
    {
        m = StealthForwarder.Withdrawal(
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
        );
        uint256 d = seed == 0 ? 1 : seed;
        uint160 da = uint160(d) == 0 ? 1 : uint160(d);
        uint64 d64 = uint64(d) == 0 ? 1 : uint64(d);
        field = field % N_FIELDS;
        if (field == 0) m.stealth = address(uint160(w.stealth) ^ da);
        else if (field == 1) m.token = address(uint160(w.token) ^ da);
        else if (field == 2) m.amount = w.amount ^ d;
        else if (field == 3) m.recipient = address(uint160(w.recipient) ^ da);
        else if (field == 4) m.maxFee = w.maxFee ^ d;
        else if (field == 5) m.nonce = w.nonce ^ d;
        else if (field == 6) m.notBefore = w.notBefore ^ d64;
        else if (field == 7) m.deadline = w.deadline ^ d64;
        else if (field == 8) m.exclusiveRelayer = address(uint160(w.exclusiveRelayer) ^ da);
        else m.exclusiveUntil = w.exclusiveUntil ^ d64;
    }

    // ------------------------------------------------------------ 1. fee caps

    /// @notice Any fee above maxFee or above the MAX_FEE_BPS share reverts FeeTooHigh; anything else passes.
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
    function testFuzz_everyFieldIsBound(StealthForwarder.Withdrawal memory w, uint256 field, uint256 seed) public view {
        StealthForwarder.Withdrawal memory m = _flip(w, field, seed);
        assertTrue(fwd.hashWithdrawal(m) != fwd.hashWithdrawal(w));
    }

    /// @notice The same withdrawal hashes differently on another chain id and on another forwarder.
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
}
