// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Base} from "./Base.t.sol";
import {StealthForwarder} from "../src/StealthForwarder.sol";
import {RelayerRegistry} from "../src/RelayerRegistry.sol";

/// @notice PROPOSAL, NOT DEPLOYED. Tests for the draft revoke function and the draft frame guard.
contract ProposalRevokeAndFrameGuardTest is Base {
    function setUp() public override {
        super.setUp();
        vm.signAndAttachDelegation(address(delegate), stealthPk);
    }

    function _revokeSig(address st, bytes32 withdrawal, uint64 deadline, uint256 pk) internal view returns (bytes memory) {
        return _sign(pk, fwd.hashRevocation(st, withdrawal, deadline));
    }

    // ------------------------------------------------------------ revoke

    function test_revoke_byAnyoneWithStealthSignature_blocksWithdraw() public {
        StealthForwarder.Withdrawal memory w = _w(address(plain), 100e6, 0);
        bytes memory ws = _signW(w);
        bytes32 d = fwd.hashWithdrawal(w);
        uint64 deadline = uint64(_now() + 1 hours);
        bytes memory rs = _revokeSig(stealth, d, deadline, stealthPk);

        vm.prank(watcher); // anyone can submit the revocation, the stealth address needs no ETH
        fwd.revoke(stealth, d, deadline, rs);
        assertEq(fwd.revokedAt(d), _now());
        assertEq(fwd.executedAt(d), 0, "revoked is not executed");

        vm.prank(relayer);
        vm.expectRevert(StealthForwarder.RevokedWithdrawal.selector);
        fwd.withdraw(w, ws, _delegatePull(), 0, _noSponsor());
        assertEq(plain.balanceOf(recipient), 0);
    }

    function test_revoke_wrongSignerReverts() public {
        bytes32 d = fwd.hashWithdrawal(_w(address(plain), 100e6, 0));
        uint64 deadline = uint64(_now() + 1 hours);
        bytes memory rs = _revokeSig(stealth, d, deadline, relayerPk);
        vm.expectRevert(StealthForwarder.BadSigner.selector);
        fwd.revoke(stealth, d, deadline, rs);
    }

    function test_revoke_signatureForAnotherDigestDoesNotRevokeThisOne() public {
        StealthForwarder.Withdrawal memory a = _w(address(plain), 100e6, 0);
        StealthForwarder.Withdrawal memory b = _w(address(plain), 100e6, 0);
        b.nonce = 2;
        bytes32 da = fwd.hashWithdrawal(a);
        bytes32 db = fwd.hashWithdrawal(b);
        uint64 deadline = uint64(_now() + 1 hours);
        bytes memory rsForB = _revokeSig(stealth, db, deadline, stealthPk);
        vm.expectRevert(StealthForwarder.BadSigner.selector);
        fwd.revoke(stealth, da, deadline, rsForB);
    }

    function test_revoke_expiredReverts() public {
        bytes32 d = fwd.hashWithdrawal(_w(address(plain), 100e6, 0));
        uint64 deadline = uint64(_now() + 1 hours);
        bytes memory rs = _revokeSig(stealth, d, deadline, stealthPk);
        vm.warp(_now() + 1 hours + 1);
        vm.expectRevert(StealthForwarder.RevocationExpired.selector);
        fwd.revoke(stealth, d, deadline, rs);
    }

    function test_revoke_twiceReverts() public {
        bytes32 d = fwd.hashWithdrawal(_w(address(plain), 100e6, 0));
        uint64 deadline = uint64(_now() + 1 hours);
        bytes memory rs = _revokeSig(stealth, d, deadline, stealthPk);
        fwd.revoke(stealth, d, deadline, rs);
        vm.expectRevert(StealthForwarder.AlreadyRevoked.selector);
        fwd.revoke(stealth, d, deadline, rs);
    }

    function test_revoke_afterExecutionReverts() public {
        StealthForwarder.Withdrawal memory w = _w(address(plain), 100e6, 0);
        bytes memory ws = _signW(w);
        vm.prank(relayer);
        fwd.withdraw(w, ws, _delegatePull(), 0, _noSponsor());
        bytes32 d = fwd.hashWithdrawal(w);
        uint64 deadline = uint64(_now() + 1 hours);
        bytes memory rs = _revokeSig(stealth, d, deadline, stealthPk);
        vm.expectRevert(StealthForwarder.AlreadyExecuted.selector);
        fwd.revoke(stealth, d, deadline, rs);
    }

    function test_revoke_doesNotBlockAnotherWithdrawal() public {
        StealthForwarder.Withdrawal memory a = _w(address(plain), 100e6, 0);
        StealthForwarder.Withdrawal memory b = _w(address(plain), 100e6, 0);
        b.nonce = 2;
        bytes32 da = fwd.hashWithdrawal(a);
        uint64 deadline = uint64(_now() + 1 hours);
        fwd.revoke(stealth, da, deadline, _revokeSig(stealth, da, deadline, stealthPk));
        bytes memory sb = _signW(b);
        vm.prank(relayer);
        fwd.withdraw(b, sb, _delegatePull(), 0, _noSponsor());
        assertEq(plain.balanceOf(recipient), 100e6);
    }

    // ------------------------------------------------------------ frame guard

    /// @dev Replaces the TXPARAM helper with code that returns (txType, sigHash).
    function _mockHelper(uint256 txType, bytes32 sigHash) internal {
        bytes memory runtime = abi.encodePacked(hex"7f", sigHash, hex"60", uint8(0x20), hex"52", hex"7f", bytes32(txType), hex"60", uint8(0x00), hex"52", hex"60", uint8(0x40), hex"60", uint8(0x00), hex"f3");
        vm.etch(fwd.txParamProbe(), runtime);
    }

    function _withdrawNew(uint256 nonce) internal {
        StealthForwarder.Withdrawal memory w = _w(address(plain), 100e6, 0);
        w.nonce = nonce;
        bytes memory s = _signW(w);
        vm.prank(relayer);
        fwd.withdraw(w, s, _delegatePull(), 0, _noSponsor());
    }

    /// @dev Two frames of one frame transaction: same signature hash, transient storage cleared between them.
    ///      isolate = true makes each top-level call its own transaction, which clears transient storage.
    function test_frameGuard_secondWithdrawalInSameFrameTransactionReverts() public {
        _mockHelper(0x06, keccak256("frame tx A"));
        _withdrawNew(1);
        assertEq(fwd.lastFrameSigHash(), keccak256("frame tx A"));
        StealthForwarder.Withdrawal memory w = _w(address(plain), 100e6, 0);
        w.nonce = 2;
        bytes memory s = _signW(w);
        vm.prank(relayer);
        vm.expectRevert(StealthForwarder.OneWithdrawalPerTx.selector);
        fwd.withdraw(w, s, _delegatePull(), 0, _noSponsor());
        assertEq(plain.balanceOf(recipient), 100e6);
    }

    function test_frameGuard_anotherFrameTransactionIsNotBlocked() public {
        _mockHelper(0x06, keccak256("frame tx A"));
        _withdrawNew(1);
        _mockHelper(0x06, keccak256("frame tx B"));
        _withdrawNew(2);
        assertEq(plain.balanceOf(recipient), 200e6);
    }

    function test_frameGuard_nonFrameTypeKeepsTodaysBehaviour() public {
        _mockHelper(0x02, keccak256("same"));
        _withdrawNew(1);
        _withdrawNew(2);
        assertEq(fwd.lastFrameSigHash(), bytes32(0), "persistent slot untouched outside frame transactions");
        assertEq(plain.balanceOf(recipient), 200e6);
    }

    /// @dev Before EIP-8141 the helper hits an invalid opcode. The guard must fall back to the transient flag.
    function test_frameGuard_beforeEip8141FallsBackToTransientFlag() public {
        assertEq(fwd.txParamProbe().code.length, 14);
        _withdrawNew(1);
        _withdrawNew(2);
        assertEq(fwd.lastFrameSigHash(), bytes32(0));
        assertEq(plain.balanceOf(recipient), 200e6);
    }

    /// @dev A challenge posted before the revocation can still be rebutted: executedAt stays 0, and the dry run
    ///      through probe() fails with RevokedWithdrawal, so proveUnexecutable() rebuts instead of reverting.
    function test_revoke_openChallengeCanBeRebutted() public {
        _register(relayer);
        vm.prank(relayer);
        registry.setPolicy(address(plain), 50, 10 minutes);
        StealthForwarder.Withdrawal memory w = _w(address(plain), 100e6, 1e6);
        w.deadline = uint64(_now() + 3 hours);
        bytes memory ws = _signW(w);
        vm.prank(watcher);
        registry.challenge(relayer, w, ws, _delegatePull());
        bytes32 d = fwd.hashWithdrawal(w);
        uint64 deadline = uint64(_now() + 1 hours);
        fwd.revoke(stealth, d, deadline, _revokeSig(stealth, d, deadline, stealthPk));
        vm.prank(relayer);
        registry.proveUnexecutable(relayer, w, ws, _delegatePull());
        vm.expectRevert(RelayerRegistry.Rebuttal.selector);
        registry.slashCensored(d, relayer);
    }

    function test_revoke_challengeAfterRevocationIsRejected() public {
        _register(relayer);
        vm.prank(relayer);
        registry.setPolicy(address(plain), 50, 10 minutes);
        StealthForwarder.Withdrawal memory w = _w(address(plain), 100e6, 1e6);
        w.deadline = uint64(_now() + 3 hours);
        bytes memory ws = _signW(w);
        bytes32 d = fwd.hashWithdrawal(w);
        uint64 deadline = uint64(_now() + 1 hours);
        fwd.revoke(stealth, d, deadline, _revokeSig(stealth, d, deadline, stealthPk));
        vm.prank(watcher);
        vm.expectRevert(RelayerRegistry.NotExecutable.selector);
        registry.challenge(relayer, w, ws, _delegatePull());
    }
}
