// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Base} from "./Base.t.sol";
import {StealthForwarder} from "../src/StealthForwarder.sol";
import {RelayerRegistry} from "../src/RelayerRegistry.sol";

/// @notice PROPOSAL, NOT DEPLOYED. Tests for the draft explicit revoke function.
contract ProposalRevokeTest is Base {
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
