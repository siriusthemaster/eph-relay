// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Base} from "./Base.t.sol";
import {StealthForwarder} from "../src/StealthForwarder.sol";
import {StealthDelegate} from "../src/StealthDelegate.sol";
import {SafeERC20} from "../src/lib/SafeERC20.sol";
import {ECDSA} from "../src/lib/ECDSA.sol";

/// @dev ERC-20 stand-in whose transfer answers in a chosen way: 0 true, 1 false, 2 revert, 3 one byte,
///      4 true plus an extra word, 5 the word 2 (not a bool), 6 nothing. Only modes 0, 4 and 6 move the balance.
contract ModeToken {
    mapping(address => uint256) public balanceOf;
    uint8 public mode;

    function setMode(uint8 m) external {
        mode = m;
    }

    function mint(address to, uint256 a) external {
        balanceOf[to] += a;
    }

    function transfer(address to, uint256 a) external returns (bool) {
        uint8 m = mode;
        if (m == 2) revert("no");
        if (m == 0 || m == 4 || m == 6) {
            balanceOf[msg.sender] -= a;
            balanceOf[to] += a;
        }
        assembly {
            switch m
            case 0 {
                mstore(0, 1)
                return(0, 32)
            }
            case 1 {
                mstore(0, 0)
                return(0, 32)
            }
            case 3 {
                mstore(0, 0x0100000000000000000000000000000000000000000000000000000000000000)
                return(0, 1)
            }
            case 4 {
                mstore(0, 1)
                mstore(32, 0xdead)
                return(0, 64)
            }
            case 5 {
                mstore(0, 2)
                return(0, 32)
            }
            default { return(0, 0) }
        }
    }
}

/// @notice Unit and fuzz tests for StealthDelegate, the EIP-7702 delegation target of a stealth address, and for
///         the forwarder rules that guard it on the delegate path.
///
///         Already covered elsewhere and not repeated here: the happy path per token and the single-caller
///         OnlyForwarder check (Forwarder.t.sol), replay of one digest, the EIP-712 digest and the binding of every
///         field (Forwarder.fuzz.t.sol sections 4 to 6). This file adds what those leave out: pull() itself for any
///         caller, token and amount, that the delegate writes no storage, execution under a wrong chain id or a
///         wrong forwarder, a wrong signing key, and what "replay of a nonce" means. Section 7 (C-050) adds how
///         pull() treats each kind of token answer, end to end through the forwarder, and a delegate built for any
///         forwarder address.
///         Test code only, no contract change.
contract StealthDelegateTest is Base {
    function setUp() public override {
        super.setUp();
        vm.signAndAttachDelegation(address(delegate), stealthPk);
    }

    function _call(StealthForwarder f, address by, StealthForwarder.Withdrawal memory w, bytes memory sig, uint256 fee)
        internal
        returns (bool ok, bytes4 sel)
    {
        vm.prank(by);
        bytes memory ret;
        (ok, ret) = address(f).call(abi.encodeCall(f.withdraw, (w, sig, _delegatePull(), fee, _noSponsor())));
        if (ret.length >= 4) {
            assembly {
                sel := mload(add(ret, 32))
            }
        }
    }

    /// @dev Read through the cheatcode: with via_ir the optimizer may move a block.chainid read past vm.chainId.
    function _chainId() internal view returns (uint256) {
        return vm.getChainId();
    }

    function _rejectedBySignatureCheck(bytes4 sel) internal pure returns (bool) {
        return sel == StealthForwarder.BadSigner.selector || sel == ECDSA.BadSignature.selector;
    }

    // ------------------------------------------------------------ 1. pull(): only the forwarder

    function test_forwarderIsImmutableAndSet() public view {
        assertEq(delegate.forwarder(), address(fwd));
        assertEq(StealthDelegate(stealth).forwarder(), address(fwd), "read through the delegation");
    }

    /// @notice The stealth address carries the plain EIP-7702 indicator of this delegate, 23 bytes.
    function test_stealthCodeIsDelegationIndicator() public view {
        assertEq(stealth.code, abi.encodePacked(hex"ef0100", address(delegate)));
    }

    /// @notice No caller other than the forwarder can pull, on the delegate itself or through a delegated stealth
    ///         address, for any token, recipient and amount. The stealth key itself cannot either.
    function testFuzz_pull_onlyForwarder(address caller, address token, address to, uint256 amount) public {
        vm.assume(caller != address(fwd));
        uint256 before = plain.balanceOf(stealth);

        vm.expectRevert(StealthDelegate.OnlyForwarder.selector);
        vm.prank(caller);
        delegate.pull(token, to, amount);

        vm.expectRevert(StealthDelegate.OnlyForwarder.selector);
        vm.prank(caller);
        StealthDelegate(stealth).pull(token, to, amount);

        vm.expectRevert(StealthDelegate.OnlyForwarder.selector);
        vm.prank(caller);
        StealthDelegate(stealth).pull(address(plain), to, bound(amount, 0, before));

        assertEq(plain.balanceOf(stealth), before);
    }

    function test_pull_stealthKeyItselfCannotPull() public {
        vm.expectRevert(StealthDelegate.OnlyForwarder.selector);
        vm.prank(stealth);
        StealthDelegate(stealth).pull(address(plain), stealth, 1);
    }

    // ------------------------------------------------------------ 2. pull(): what the forwarder gets

    /// @notice Called by the forwarder, pull moves exactly `amount` of a standard token and returns true.
    function testFuzz_pull_movesExactAmount_plain(address to, uint256 amount) public {
        vm.assume(to != stealth);
        uint256 before = plain.balanceOf(stealth);
        uint256 toBefore = plain.balanceOf(to);
        amount = bound(amount, 0, before);
        vm.prank(address(fwd));
        assertTrue(StealthDelegate(stealth).pull(address(plain), to, amount));
        assertEq(plain.balanceOf(stealth), before - amount);
        assertEq(plain.balanceOf(to), toBefore + amount);
    }

    /// @notice The same for a token whose transfer returns nothing.
    function testFuzz_pull_movesExactAmount_noReturnToken(address to, uint256 amount) public {
        vm.assume(to != stealth);
        uint256 before = noret.balanceOf(stealth);
        uint256 toBefore = noret.balanceOf(to);
        amount = bound(amount, 0, before);
        vm.prank(address(fwd));
        assertTrue(StealthDelegate(stealth).pull(address(noret), to, amount));
        assertEq(noret.balanceOf(stealth), before - amount);
        assertEq(noret.balanceOf(to), toBefore + amount);
    }

    /// @notice More than the balance reverts TransferFailed and moves nothing.
    function testFuzz_pull_aboveBalanceReverts(address to, uint256 amount) public {
        uint256 before = plain.balanceOf(stealth);
        amount = bound(amount, before + 1, type(uint256).max);
        vm.expectRevert(abi.encodeWithSelector(SafeERC20.TransferFailed.selector, address(plain)));
        vm.prank(address(fwd));
        StealthDelegate(stealth).pull(address(plain), to, amount);
        assertEq(plain.balanceOf(stealth), before);
    }

    /// @notice A token address without code reverts TransferFailed, it is not a silent success.
    function testFuzz_pull_tokenWithoutCodeReverts(address token, address to, uint256 amount) public {
        vm.assume(token.code.length == 0);
        assumeNotPrecompile(token);
        vm.expectRevert(abi.encodeWithSelector(SafeERC20.TransferFailed.selector, token));
        vm.prank(address(fwd));
        StealthDelegate(stealth).pull(token, to, amount);
    }

    /// @notice The delegate has no storage: a pull writes no slot of the stealth address.
    function testFuzz_pull_writesNoStorage(address to, uint256 amount) public {
        amount = bound(amount, 0, plain.balanceOf(stealth));
        vm.record();
        vm.prank(address(fwd));
        StealthDelegate(stealth).pull(address(plain), to, amount);
        (, bytes32[] memory writes) = vm.accesses(stealth);
        assertEq(writes.length, 0, "stealth storage written");
        (, writes) = vm.accesses(address(delegate));
        assertEq(writes.length, 0, "delegate storage written");
    }

    // ------------------------------------------------------------ 3. only a valid stealth-key signature executes

    /// @notice With the stealth key's signature the withdrawal executes: recipient gets amount minus fee, the
    ///         relayer gets the fee, the stealth address loses exactly the amount.
    function testFuzz_validSignature_executes(uint256 amount, uint256 fee, uint256 nonce) public {
        amount = bound(amount, 1, plain.balanceOf(stealth));
        fee = bound(fee, 0, amount * 300 / 10_000); // MAX_FEE_BPS default
        StealthForwarder.Withdrawal memory w = _w(address(plain), amount, fee);
        w.nonce = nonce;
        uint256 before = plain.balanceOf(stealth);
        bytes memory sig = _signW(w);
        vm.prank(relayer);
        bytes32 d = fwd.withdraw(w, sig, _delegatePull(), fee, _noSponsor());
        assertEq(plain.balanceOf(recipient), amount - fee);
        assertEq(plain.balanceOf(relayer), fee);
        assertEq(plain.balanceOf(stealth), before - amount);
        assertEq(fwd.executedAt(d), _now());
    }

    /// @notice A signature by any other key never executes, even though the delegation is in place.
    function testFuzz_wrongKey_reverts(uint256 otherPk, uint256 nonce) public {
        otherPk = bound(otherPk, 1, 0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEBAAEDCE6AF48A03BBFD25E8CD0364140);
        vm.assume(otherPk != stealthPk);
        StealthForwarder.Withdrawal memory w = _w(address(plain), 100e6, 0);
        w.nonce = nonce;
        bytes memory sig = _sign(otherPk, fwd.hashWithdrawal(w));
        vm.expectRevert(StealthForwarder.BadSigner.selector);
        vm.prank(relayer);
        fwd.withdraw(w, sig, _delegatePull(), 0, _noSponsor());
        assertEq(plain.balanceOf(recipient), 0);
        assertEq(fwd.executedAt(fwd.hashWithdrawal(w)), 0);
    }

    /// @notice Random bytes of signature length never execute.
    function testFuzz_garbageSignature_reverts(bytes32 r, bytes32 s, uint8 v) public {
        StealthForwarder.Withdrawal memory w = _w(address(plain), 100e6, 0);
        (bool ok, bytes4 sel) = _call(fwd, relayer, w, abi.encodePacked(r, s, v), 0);
        assertFalse(ok);
        assertTrue(_rejectedBySignatureCheck(sel));
        assertEq(plain.balanceOf(recipient), 0);
    }

    // ------------------------------------------------------------ 4. replay

    /// @notice Replay of the same digest reverts also after the stealth address is funded again and delegated
    ///         again: the executed mark is kept in the forwarder, not in the stealth account.
    function testFuzz_replay_afterRefundAndRedelegation(uint256 nonce, uint256 later) public {
        StealthForwarder.Withdrawal memory w = _w(address(plain), 1_000e6, 0);
        w.nonce = nonce;
        w.deadline = type(uint64).max;
        bytes memory sig = _signW(w);
        vm.prank(relayer);
        fwd.withdraw(w, sig, _delegatePull(), 0, _noSponsor());
        assertEq(plain.balanceOf(stealth), 0);

        plain.mint(stealth, 1_000e6);
        vm.signAndAttachDelegation(address(delegate), stealthPk);
        _skip(bound(later, 0, 365 days));
        vm.expectRevert(StealthForwarder.AlreadyExecuted.selector);
        vm.prank(relayer2);
        fwd.withdraw(w, sig, _delegatePull(), 0, _noSponsor());
        assertEq(plain.balanceOf(stealth), 1_000e6);
        assertEq(plain.balanceOf(recipient), 1_000e6, "paid once");
    }

    /// @notice What the nonce is: a salt inside the digest, not a counter. The same signed withdrawal runs once.
    ///         A second withdrawal that reuses the nonce but differs in another field is a different digest, needs
    ///         its own stealth-key signature and then runs. The first signature does not cover it.
    function testFuzz_sameNonce_otherDigestNeedsOwnSignature(uint256 nonce, uint256 a, uint256 b) public {
        a = bound(a, 1, 400e6);
        b = bound(b, 1, 400e6);
        vm.assume(a != b);
        StealthForwarder.Withdrawal memory wa = _w(address(plain), a, 0);
        StealthForwarder.Withdrawal memory wb = _w(address(plain), b, 0);
        wa.nonce = nonce;
        wb.nonce = nonce;
        bytes memory sa = _signW(wa);
        vm.prank(relayer);
        fwd.withdraw(wa, sa, _delegatePull(), 0, _noSponsor());

        (bool ok, bytes4 sel) = _call(fwd, relayer, wb, sa, 0);
        assertFalse(ok, "first signature reused for the second withdrawal");
        assertTrue(_rejectedBySignatureCheck(sel));

        bytes memory sb = _signW(wb);
        vm.prank(relayer);
        fwd.withdraw(wb, sb, _delegatePull(), 0, _noSponsor());
        assertEq(plain.balanceOf(recipient), a + b);

        vm.expectRevert(StealthForwarder.AlreadyExecuted.selector);
        vm.prank(relayer);
        fwd.withdraw(wb, sb, _delegatePull(), 0, _noSponsor());
    }

    // ------------------------------------------------------------ 5. wrong chain id

    /// @notice A signature made for this chain does not execute when the chain id differs.
    function testFuzz_wrongChainId_reverts(uint64 otherChain, uint256 nonce) public {
        vm.assume(otherChain != _chainId() && otherChain != 0);
        StealthForwarder.Withdrawal memory w = _w(address(plain), 100e6, 0);
        w.nonce = nonce;
        bytes memory sig = _signW(w);
        uint256 home = _chainId();

        vm.chainId(otherChain);
        (bool ok, bytes4 sel) = _call(fwd, relayer, w, sig, 0);
        assertFalse(ok);
        assertTrue(_rejectedBySignatureCheck(sel));
        assertEq(plain.balanceOf(recipient), 0);

        // Back on the signed chain the same signature works, so the chain id was the only reason.
        vm.chainId(home);
        (ok,) = _call(fwd, relayer, w, sig, 0);
        assertTrue(ok);
        assertEq(plain.balanceOf(recipient), 100e6);
    }

    /// @notice A signature made for another chain id does not execute here.
    function testFuzz_signedForOtherChain_reverts(uint64 otherChain) public {
        vm.assume(otherChain != _chainId() && otherChain != 0);
        StealthForwarder.Withdrawal memory w = _w(address(plain), 100e6, 0);
        uint256 home = _chainId();
        vm.chainId(otherChain);
        bytes memory sig = _signW(w);
        vm.chainId(home);
        (bool ok, bytes4 sel) = _call(fwd, relayer, w, sig, 0);
        assertFalse(ok);
        assertTrue(_rejectedBySignatureCheck(sel));
        assertEq(plain.balanceOf(recipient), 0);
    }

    // ------------------------------------------------------------ 6. wrong forwarder

    /// @notice A signature for this forwarder is not valid on another forwarder (other EIP-712 domain).
    function testFuzz_signatureForThisForwarder_failsOnOther(uint256 nonce) public {
        StealthForwarder other = new StealthForwarder(params, fwd.permit2());
        StealthForwarder.Withdrawal memory w = _w(address(plain), 100e6, 0);
        w.nonce = nonce;
        bytes memory sig = _signW(w);
        (bool ok, bytes4 sel) = _call(other, relayer, w, sig, 0);
        assertFalse(ok);
        assertTrue(_rejectedBySignatureCheck(sel));
        assertEq(plain.balanceOf(recipient), 0);
    }

    /// @notice Even with a valid stealth-key signature for its own domain, another forwarder cannot pull: the
    ///         delegate answers only to the forwarder it was deployed for. The failed call leaves no executed mark.
    function testFuzz_otherForwarder_cannotPull(uint256 amount, uint256 nonce) public {
        StealthForwarder other = new StealthForwarder(params, fwd.permit2());
        amount = bound(amount, 1, plain.balanceOf(stealth));
        StealthForwarder.Withdrawal memory w = _w(address(plain), amount, 0);
        w.nonce = nonce;
        bytes memory sig = _sign(stealthPk, other.hashWithdrawal(w));
        uint256 before = plain.balanceOf(stealth);
        vm.expectRevert(StealthDelegate.OnlyForwarder.selector);
        vm.prank(relayer);
        other.withdraw(w, sig, _delegatePull(), 0, _noSponsor());
        assertEq(plain.balanceOf(stealth), before);
        assertEq(other.executedAt(other.hashWithdrawal(w)), 0);
    }

    /// @notice A stealth address delegated to a delegate of another forwarder cannot be pulled by this forwarder.
    function test_delegateOfOtherForwarder_rejectsThisForwarder() public {
        StealthForwarder other = new StealthForwarder(params, fwd.permit2());
        StealthDelegate otherDelegate = new StealthDelegate(address(other));
        vm.signAndAttachDelegation(address(otherDelegate), stealthPk);
        StealthForwarder.Withdrawal memory w = _w(address(plain), 100e6, 0);
        bytes memory sig = _signW(w);
        vm.expectRevert(StealthDelegate.OnlyForwarder.selector);
        vm.prank(relayer);
        fwd.withdraw(w, sig, _delegatePull(), 0, _noSponsor());
        assertEq(plain.balanceOf(recipient), 0);
        assertEq(fwd.executedAt(fwd.hashWithdrawal(w)), 0);
    }

    // ------------------------------------------------------------ 7. token answers and any forwarder (C-050)

    function _modeToken(uint8 m, uint256 bal) internal returns (ModeToken t) {
        t = new ModeToken();
        t.mint(stealth, bal);
        t.setMode(m);
    }

    /// @notice pull() succeeds and returns true only when the token answers true (one word, or more words with a
    ///         true first word) or answers nothing. False, a revert and a one-byte answer revert TransferFailed; a
    ///         first word that is not a bool reverts. In every failing case the balance does not move.
    function testFuzz_pull_tokenAnswers(uint8 m, address to, uint256 amount) public {
        m = uint8(bound(m, 0, 6));
        vm.assume(to != stealth);
        ModeToken t = _modeToken(m, 1_000e18);
        amount = bound(amount, 0, 1_000e18);
        bool ok = m == 0 || m == 4 || m == 6;
        if (m == 1 || m == 2 || m == 3) {
            vm.expectRevert(abi.encodeWithSelector(SafeERC20.TransferFailed.selector, address(t)));
        } else if (m == 5) {
            vm.expectRevert();
        }
        vm.prank(address(fwd));
        bool ret = StealthDelegate(stealth).pull(address(t), to, amount);
        if (ok) {
            assertTrue(ret);
            assertEq(t.balanceOf(stealth), 1_000e18 - amount);
            assertEq(t.balanceOf(to), amount);
        } else {
            assertEq(t.balanceOf(stealth), 1_000e18);
            assertEq(t.balanceOf(to), 0);
        }
    }

    /// @notice End to end: a signed withdrawal of a token that does not really transfer (false, revert, short or
    ///         non-bool answer) reverts as a whole. The digest stays unexecuted, nobody is paid, and the stealth
    ///         balance is unchanged. With a token that answers true it executes.
    function testFuzz_withdraw_tokenAnswers(uint8 m, uint256 amount, uint256 nonce) public {
        m = uint8(bound(m, 0, 6));
        ModeToken t = _modeToken(m, 1_000e18);
        amount = bound(amount, 1, 1_000e18);
        StealthForwarder.Withdrawal memory w = _w(address(t), amount, 0);
        w.nonce = nonce;
        bytes memory sig = _signW(w);
        bytes32 d = fwd.hashWithdrawal(w);
        (bool ok,) = _call(fwd, relayer, w, sig, 0);
        if (m == 0 || m == 4 || m == 6) {
            assertTrue(ok, "a transferring token executes");
            assertEq(fwd.executedAt(d), _now());
            assertEq(t.balanceOf(recipient), amount);
        } else {
            assertFalse(ok, "a non-transferring token must not execute");
            assertEq(fwd.executedAt(d), 0);
            assertEq(t.balanceOf(stealth), 1_000e18);
            assertEq(t.balanceOf(recipient), 0);
            assertEq(t.balanceOf(relayer), 0);
        }
    }

    /// @notice A delegate built for any forwarder address stores exactly that address, lets only it pull, and
    ///         refuses every other caller, including the forwarder of this deployment.
    function testFuzz_constructor_anyForwarder(address f, address caller, uint256 amount) public {
        vm.assume(f != address(0) && caller != f);
        StealthDelegate d = new StealthDelegate(f);
        assertEq(d.forwarder(), f);
        plain.mint(address(d), 1_000e6);
        amount = bound(amount, 0, 1_000e6);
        vm.expectRevert(StealthDelegate.OnlyForwarder.selector);
        vm.prank(caller);
        d.pull(address(plain), caller, amount);
        if (f != address(fwd)) {
            vm.expectRevert(StealthDelegate.OnlyForwarder.selector);
            vm.prank(address(fwd));
            d.pull(address(plain), caller, amount);
        }
        vm.assume(caller != address(d));
        uint256 before = plain.balanceOf(caller);
        vm.prank(f);
        assertTrue(d.pull(address(plain), caller, amount));
        assertEq(plain.balanceOf(caller), before + amount);
        assertEq(plain.balanceOf(address(d)), 1_000e6 - amount);
    }
}
