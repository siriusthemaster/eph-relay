// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Base} from "./Base.t.sol";
import {StealthForwarder} from "../src/StealthForwarder.sol";
import {RelayerRegistry} from "../src/RelayerRegistry.sol";
import {IStealthSink} from "../src/sinks/IStealthSink.sol";
import {Eip8151Forwarder} from "./Eip8151.t.sol";
import {ISignatureTransfer} from "../src/interfaces/IExternal.sol";
import {RelayerParams} from "../src/RelayerParams.sol";

/// @notice PROPOSAL, NOT DEPLOYED. Tests for the draft explicit revoke function.
contract ProposalRevokeTest is Base {
    function setUp() public override {
        super.setUp();
        vm.signAndAttachDelegation(address(delegate), stealthPk);
    }

    function _revokeSig(address st, bytes32 withdrawal, uint64 deadline, uint256 pk)
        internal
        view
        returns (bytes memory)
    {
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
        fwd.revoke(w, d, deadline, rs);
        assertEq(fwd.revokedAt(d), _now());
        assertEq(fwd.executedAt(d), 0, "revoked is not executed");

        vm.prank(relayer);
        vm.expectRevert(StealthForwarder.RevokedWithdrawal.selector);
        fwd.withdraw(w, ws, _delegatePull(), 0, _noSponsor());
        assertEq(plain.balanceOf(recipient), 0);
    }

    function test_revoke_wrongSignerReverts() public {
        StealthForwarder.Withdrawal memory w = _w(address(plain), 100e6, 0);
        bytes32 d = fwd.hashWithdrawal(w);
        uint64 deadline = uint64(_now() + 1 hours);
        bytes memory rs = _revokeSig(stealth, d, deadline, relayerPk);
        vm.expectRevert(StealthForwarder.BadSigner.selector);
        fwd.revoke(w, d, deadline, rs);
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
        fwd.revoke(a, da, deadline, rsForB);
    }

    function test_revoke_expiredReverts() public {
        StealthForwarder.Withdrawal memory w = _w(address(plain), 100e6, 0);
        bytes32 d = fwd.hashWithdrawal(w);
        uint64 deadline = uint64(_now() + 1 hours);
        bytes memory rs = _revokeSig(stealth, d, deadline, stealthPk);
        vm.warp(_now() + 1 hours + 1);
        vm.expectRevert(StealthForwarder.RevocationExpired.selector);
        fwd.revoke(w, d, deadline, rs);
    }

    function test_revoke_twiceReverts() public {
        StealthForwarder.Withdrawal memory w = _w(address(plain), 100e6, 0);
        bytes32 d = fwd.hashWithdrawal(w);
        uint64 deadline = uint64(_now() + 1 hours);
        bytes memory rs = _revokeSig(stealth, d, deadline, stealthPk);
        fwd.revoke(w, d, deadline, rs);
        vm.expectRevert(StealthForwarder.AlreadyRevoked.selector);
        fwd.revoke(w, d, deadline, rs);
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
        fwd.revoke(w, d, deadline, rs);
    }

    function test_revoke_doesNotBlockAnotherWithdrawal() public {
        StealthForwarder.Withdrawal memory a = _w(address(plain), 100e6, 0);
        StealthForwarder.Withdrawal memory b = _w(address(plain), 100e6, 0);
        b.nonce = 2;
        bytes32 da = fwd.hashWithdrawal(a);
        uint64 deadline = uint64(_now() + 1 hours);
        fwd.revoke(a, da, deadline, _revokeSig(stealth, da, deadline, stealthPk));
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
        fwd.revoke(w, d, deadline, _revokeSig(stealth, d, deadline, stealthPk));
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
        fwd.revoke(w, d, deadline, _revokeSig(stealth, d, deadline, stealthPk));
        vm.prank(watcher);
        vm.expectRevert(RelayerRegistry.NotExecutable.selector);
        registry.challenge(relayer, w, ws, _delegatePull());
    }

    // ------------------------------------------------------------ revoke is bound to the withdrawal's stealth key

    function test_revoke_strangerKeyCannotRevoke() public {
        StealthForwarder.Withdrawal memory w = _w(address(plain), 100e6, 0);
        bytes memory ws = _signW(w);
        bytes32 d = fwd.hashWithdrawal(w);
        uint256 strangerPk = 0xBEEF;
        uint64 deadline = uint64(_now() + 1 hours);
        // the stranger signs a revocation naming the real stealth address: rejected as a bad signer
        bytes memory rs = _revokeSig(stealth, d, deadline, strangerPk);
        vm.expectRevert(StealthForwarder.BadSigner.selector);
        fwd.revoke(w, d, deadline, rs);
        // the stranger signs a revocation naming its own address: the struct still names the real stealth
        // address, so the recovered signer does not match w.stealth
        address stranger = vm.addr(strangerPk);
        bytes memory rs2 = _revokeSig(stranger, d, deadline, strangerPk);
        vm.expectRevert(StealthForwarder.BadSigner.selector);
        fwd.revoke(w, d, deadline, rs2);
        assertEq(fwd.revokedAt(d), 0);
        vm.prank(relayer);
        fwd.withdraw(w, ws, _delegatePull(), 0, _noSponsor());
        assertEq(plain.balanceOf(recipient), 100e6, "withdrawal still runs");
    }

    function test_revoke_strangerStructWithOwnStealthDoesNotMatchDigest() public {
        StealthForwarder.Withdrawal memory w = _w(address(plain), 100e6, 0);
        bytes32 d = fwd.hashWithdrawal(w);
        uint256 strangerPk = 0xBEEF;
        StealthForwarder.Withdrawal memory fake = _w(address(plain), 100e6, 0);
        fake.stealth = vm.addr(strangerPk);
        uint64 deadline = uint64(_now() + 1 hours);
        bytes memory rs = _revokeSig(fake.stealth, d, deadline, strangerPk);
        vm.expectRevert(StealthForwarder.RevocationMismatch.selector);
        fwd.revoke(fake, d, deadline, rs);
        assertEq(fwd.revokedAt(d), 0);
    }

    function test_revoke_digestThatDoesNotMatchStructReverts() public {
        StealthForwarder.Withdrawal memory a = _w(address(plain), 100e6, 0);
        StealthForwarder.Withdrawal memory b = _w(address(plain), 100e6, 0);
        b.nonce = 2;
        bytes32 db = fwd.hashWithdrawal(b);
        uint64 deadline = uint64(_now() + 1 hours);
        // valid stealth signature over db, but the struct is a: the digest does not match the struct
        bytes memory rs = _revokeSig(stealth, db, deadline, stealthPk);
        vm.expectRevert(StealthForwarder.RevocationMismatch.selector);
        fwd.revoke(a, db, deadline, rs);
        assertEq(fwd.revokedAt(db), 0);
        // a field changed after signing also breaks the match
        StealthForwarder.Withdrawal memory a2 = _w(address(plain), 100e6, 0);
        bytes32 da = fwd.hashWithdrawal(a2);
        bytes memory rsa = _revokeSig(stealth, da, deadline, stealthPk);
        a2.recipient = relayer;
        vm.expectRevert(StealthForwarder.RevocationMismatch.selector);
        fwd.revoke(a2, da, deadline, rsa);
    }

    function test_revoke_blocksWithdrawToSink() public {
        vm.signAndAttachDelegation(address(delegate), stealthPk);
        MockSinkForRevoke sink = new MockSinkForRevoke();
        StealthForwarder.Withdrawal memory w = _w(address(plain), 100e6, 0);
        w.recipient = address(sink);
        bytes memory ws = _signW(w);
        bytes32 d = fwd.hashWithdrawal(w);
        uint64 deadline = uint64(_now() + 1 hours);
        fwd.revoke(w, d, deadline, _revokeSig(stealth, d, deadline, stealthPk));
        vm.prank(relayer);
        vm.expectRevert(StealthForwarder.RevokedWithdrawal.selector);
        fwd.withdrawToSink(w, ws, _delegatePull(), 0, _noSponsor(), IStealthSink(address(sink)), "");
        assertEq(plain.balanceOf(address(sink)), 0);
    }

    /// @dev 0xef0101 path. The test EVM cannot store the 0xef0101 prefix and cannot emulate EIP-8151 ecrecover,
    ///      so this uses the Eip8151Forwarder harness from test/Eip8151.t.sol: recovery returns nothing for a
    ///      restricted account, and the raw code of the stealth address is overlaid with 0xef0101 plus 20 bytes.
    function test_revoke_ecdsaDisabledDelegation_revertsWithClearError() public {
        RevokeEip8151Forwarder h = _deploy8151();
        StealthForwarder.Withdrawal memory w = _w(address(plain), 100e6, 0);
        bytes32 d = h.hashWithdrawal(w);
        uint64 deadline = uint64(_now() + 1 hours);
        bytes memory rs = _sign(stealthPk, h.hashRevocation(stealth, d, deadline));
        h.setFakeCode(stealth, abi.encodePacked(hex"ef0101", address(delegate)));
        vm.expectRevert(abi.encodeWithSelector(StealthForwarder.SignerCodeRestricted.selector, stealth));
        h.revoke(w, d, deadline, rs);
        assertEq(h.revokedAt(d), 0);
    }

    function test_revoke_ecdsaDisabledDelegation_withdrawAlsoRestricted() public {
        RevokeEip8151Forwarder h = _deploy8151();
        StealthForwarder.Withdrawal memory w = _w(address(plain), 100e6, 0);
        bytes memory ws = _signW(w);
        h.setFakeCode(stealth, abi.encodePacked(hex"ef0101", address(delegate)));
        vm.prank(relayer);
        vm.expectRevert(abi.encodeWithSelector(StealthForwarder.SignerCodeRestricted.selector, stealth));
        h.withdraw(w, ws, _delegatePull(), 0, _noSponsor());
    }

    function test_revoke_harness_enabledDelegationStillRevokes() public {
        RevokeEip8151Forwarder h = _deploy8151();
        StealthForwarder.Withdrawal memory w = _w(address(plain), 100e6, 0);
        bytes32 d = h.hashWithdrawal(w);
        uint64 deadline = uint64(_now() + 1 hours);
        h.setFakeCode(stealth, abi.encodePacked(hex"ef0100", address(delegate)));
        h.revoke(w, d, deadline, _sign(stealthPk, h.hashRevocation(stealth, d, deadline)));
        assertEq(h.revokedAt(d), _now());
    }

    function _deploy8151() internal returns (RevokeEip8151Forwarder h) {
        h = new RevokeEip8151Forwarder(params, ISignatureTransfer(permit2));
        fwd = h;
    }

    function test_revoke_eip7702EnabledDelegationStillRevokes() public {
        StealthForwarder.Withdrawal memory w = _w(address(plain), 100e6, 0);
        bytes32 d = fwd.hashWithdrawal(w);
        uint64 deadline = uint64(_now() + 1 hours);
        vm.etch(stealth, abi.encodePacked(hex"ef0100", address(delegate)));
        fwd.revoke(w, d, deadline, _revokeSig(stealth, d, deadline, stealthPk));
        assertEq(fwd.revokedAt(d), _now());
    }
}

/// @dev Minimal sink: its address is the recipient, settle does nothing.
contract MockSinkForRevoke {
    function sinkAddress(bytes calldata) external view returns (address) {
        return address(this);
    }

    function settle(bytes calldata, address[] calldata) external {}
}

/// @dev Same harness as test/Eip8151.t.sol, exposed under a revoke specific name.
contract RevokeEip8151Forwarder is Eip8151Forwarder {
    constructor(RelayerParams p, ISignatureTransfer p2) Eip8151Forwarder(p, p2, 0) {}
}
