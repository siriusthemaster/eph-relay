// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Base} from "./Base.t.sol";
import {StealthForwarder} from "../src/StealthForwarder.sol";
import {PrivacyPoolsSink} from "../src/sinks/PrivacyPoolsSink.sol";
import {RelayerRegistry} from "../src/RelayerRegistry.sol";

/// @dev balanceOf works, every transfer burns all gas it is given.
contract GasBurnerToken {
    mapping(address => uint256) public balanceOf;

    function mint(address to, uint256 a) external {
        balanceOf[to] += a;
    }

    function transferFrom(address, address, uint256) external pure returns (bool) {
        while (true) {}
        return true;
    }

    function transfer(address, uint256) external pure returns (bool) {
        while (true) {}
        return true;
    }
}

/// GB-352: the five GB-347 RELAY-01 PoCs, adapted to the fix. Every attack vector must now be blocked.
contract Relay01FixTest is Base {
    function _policy() internal {
        _register(relayer);
        vm.prank(relayer);
        registry.setPolicy(address(eph), 50, 10 minutes);
    }

    // ---------------------------------------------------------------- the 5 PoCs, now blocked

    /// PoC 1 (variant A): garbage PERMIT pull. challenge() now dry runs the pull and refuses.
    function test_poc1_garbagePull_challengeRejected() public {
        _policy();
        StealthForwarder.Withdrawal memory w = _w(address(eph), 10_000e18, 50e18);
        bytes memory sig = _signW(w);
        StealthForwarder.Pull memory bad;
        bad.mode = StealthForwarder.Mode.PERMIT;
        bad.v = 27;
        bad.r = bytes32(uint256(1));
        bad.s = bytes32(uint256(1));
        bad.permitDeadline = _now() + 1 days;
        vm.prank(stealth);
        vm.expectRevert(RelayerRegistry.NotExecutable.selector);
        registry.challenge(relayer, w, sig, bad);
        // a forged stealth signature is refused the same way
        bytes memory forged = _sign(relayerPk, fwd.hashWithdrawal(w));
        StealthForwarder.Pull memory good = _permitPull(10_000e18);
        vm.expectRevert(RelayerRegistry.NotExecutable.selector);
        registry.challenge(relayer, w, forged, good);
        // with the real signature and a real permit the same challenge is accepted
        registry.challenge(relayer, w, sig, good);
    }

    /// PoC 2 (variant B): valid pull, owner drains during the window, restores after. Relayer rebuts in window.
    function test_poc2_drainDuringWindow_rebutted() public {
        _policy();
        vm.signAndAttachDelegation(address(delegate), stealthPk);
        StealthForwarder.Withdrawal memory w = _w(address(eph), 10_000e18, 50e18);
        bytes memory sig = _signW(w);
        bytes32 d = fwd.hashWithdrawal(w);
        vm.prank(watcher);
        registry.challenge(relayer, w, sig, _delegatePull());
        address side = makeAddr("side");
        uint256 bal = eph.balanceOf(stealth);
        vm.prank(stealth);
        eph.transfer(side, bal);
        _skip(120);
        vm.prank(relayer);
        registry.proveUnexecutable(relayer, w, sig, _delegatePull());
        assertTrue(registry.challengeRebutted(d, relayer));
        _skip(10 minutes + 1);
        vm.prank(side);
        eph.transfer(stealth, bal);
        vm.prank(relayer);
        fwd.withdraw(w, sig, _delegatePull(), 50e18, _noSponsor());
        vm.expectRevert(RelayerRegistry.Rebuttal.selector);
        registry.slashCensored(d, relayer);
        (uint128 bond,,,,,) = registry.relayers(relayer);
        assertEq(bond, BOND);
    }

    /// PoC 3: setPolicy(0) after the challenge does not cancel it, but the drain is still rebuttable.
    function test_poc3_setPolicyZero_drainRebutted() public {
        _policy();
        vm.signAndAttachDelegation(address(delegate), stealthPk);
        StealthForwarder.Withdrawal memory w = _w(address(eph), 10_000e18, 50e18);
        bytes memory sig = _signW(w);
        bytes32 d = fwd.hashWithdrawal(w);
        vm.prank(watcher);
        registry.challenge(relayer, w, sig, _delegatePull());
        vm.prank(relayer);
        registry.setPolicy(address(eph), 0, 0);
        uint256 bal = eph.balanceOf(stealth);
        vm.prank(stealth);
        eph.transfer(watcher, bal);
        vm.prank(relayer);
        registry.proveUnexecutable(relayer, w, sig, _delegatePull());
        _skip(10 minutes + 121);
        vm.prank(watcher);
        eph.transfer(stealth, bal);
        vm.prank(watcher);
        fwd.withdraw(w, sig, _delegatePull(), 50e18, _noSponsor());
        vm.expectRevert(RelayerRegistry.Rebuttal.selector);
        registry.slashCensored(d, relayer);
    }

    /// PoC 4 (mitigation kept): no standing policy => challenge() is impossible.
    function test_poc4_noPolicy_challengeImpossible() public {
        _register(relayer);
        vm.signAndAttachDelegation(address(delegate), stealthPk);
        StealthForwarder.Withdrawal memory w = _w(address(eph), 10_000e18, 50e18);
        bytes memory sig = _signW(w);
        vm.expectRevert(RelayerRegistry.PolicyNotMet.selector);
        registry.challenge(relayer, w, sig, _delegatePull());
    }

    /// PoC 5: same gap on signed Receipts (slashLate). Drain after the receipt: relayer is excused.
    function test_poc5_receipt_drain_excused() public {
        _register(relayer);
        vm.signAndAttachDelegation(address(delegate), stealthPk);
        StealthForwarder.Withdrawal memory w = _w(address(eph), 10_000e18, 50e18);
        bytes memory sig = _signW(w);
        bytes32 d = fwd.hashWithdrawal(w);
        (RelayerRegistry.Receipt memory rc, bytes memory rsig) =
            _receipt(relayer, relayerPk, d, uint64(_now() + 5 minutes));
        uint256 bal = eph.balanceOf(stealth);
        vm.prank(stealth);
        eph.transfer(watcher, bal);
        vm.prank(relayer);
        registry.proveUnexecutable(relayer, w, sig, _delegatePull());
        assertEq(registry.excusedAt(d, relayer), _now());
        _skip(5 minutes + 121);
        vm.prank(watcher);
        eph.transfer(stealth, bal);
        vm.prank(watcher);
        fwd.withdraw(w, sig, _delegatePull(), 50e18, _noSponsor());
        vm.prank(watcher);
        vm.expectRevert(RelayerRegistry.Rebuttal.selector);
        registry.slashLate(rc, rsig);
    }

    // ---------------------------------------------------------------- isActive buffer

    function test_oneSlash_keepsMinBondRelayerActive_twoDoNot() public {
        _register(relayer);
        vm.signAndAttachDelegation(address(delegate), stealthPk);
        for (uint256 i = 1; i <= 2; i++) {
            StealthForwarder.Withdrawal memory w = _w(address(eph), 1_000e18, 0);
            w.nonce = i;
            bytes memory sig = _signW(w);
            bytes32 d = fwd.hashWithdrawal(w);
            (RelayerRegistry.Receipt memory rc, bytes memory rs) = _receipt(relayer, relayerPk, d, uint64(_now()));
            _skip(1 hours);
            vm.prank(watcher);
            fwd.withdraw(w, sig, _delegatePull(), 0, _noSponsor());
            registry.slashLate(rc, rs);
            if (i == 1) assertTrue(registry.isActive(relayer), "one slash: still active");
            else assertFalse(registry.isActive(relayer), "second slash before top up: inactive");
        }
        vm.prank(relayer);
        registry.addBond(BOND);
        assertTrue(registry.isActive(relayer));
    }

    // ---------------------------------------------------------------- rebuttal soundness

    function test_rebut_stillExecutable_reverts() public {
        _policy();
        vm.signAndAttachDelegation(address(delegate), stealthPk);
        StealthForwarder.Withdrawal memory w = _w(address(eph), 10_000e18, 50e18);
        bytes memory sig = _signW(w);
        registry.challenge(relayer, w, sig, _delegatePull());
        vm.prank(relayer);
        vm.expectRevert(RelayerRegistry.StillExecutable.selector);
        registry.proveUnexecutable(relayer, w, sig, _delegatePull());
    }

    function test_rebut_mustUsePostedPull() public {
        _policy();
        vm.signAndAttachDelegation(address(delegate), stealthPk);
        StealthForwarder.Withdrawal memory w = _w(address(eph), 10_000e18, 50e18);
        bytes memory sig = _signW(w);
        registry.challenge(relayer, w, sig, _delegatePull());
        StealthForwarder.Pull memory garbage;
        garbage.mode = StealthForwarder.Mode.PERMIT;
        vm.prank(relayer);
        vm.expectRevert(RelayerRegistry.ChallengeMismatch.selector);
        registry.proveUnexecutable(relayer, w, sig, garbage);
    }

    /// Balance stays, but the owner burns the permit nonce and revokes the allowance: the bound dry run fails.
    function test_rebut_permitRevoked_probeFails() public {
        _policy();
        StealthForwarder.Withdrawal memory w = _w(address(eph), 10_000e18, 50e18);
        bytes memory sig = _signW(w);
        bytes32 d = fwd.hashWithdrawal(w);
        StealthForwarder.Pull memory p = _permitPull(10_000e18);
        vm.prank(watcher);
        registry.challenge(relayer, w, sig, p);
        eph.permit(stealth, address(fwd), 10_000e18, p.permitDeadline, p.v, p.r, p.s);
        vm.prank(stealth);
        eph.approve(address(fwd), 0);
        vm.prank(relayer);
        registry.proveUnexecutable(relayer, w, sig, p);
        assertTrue(registry.challengeRebutted(d, relayer));
        assertEq(registry.excusedAt(d, relayer), 0, "balance intact: receipts are not excused");
    }

    function test_rebut_afterWindow_tooLate() public {
        _policy();
        vm.signAndAttachDelegation(address(delegate), stealthPk);
        StealthForwarder.Withdrawal memory w = _w(address(eph), 10_000e18, 50e18);
        bytes memory sig = _signW(w);
        registry.challenge(relayer, w, sig, _delegatePull());
        _skip(10 minutes + 121);
        uint256 bal = eph.balanceOf(stealth);
        vm.prank(stealth);
        eph.transfer(watcher, bal);
        // window over: only the receipt excuse is recorded, the challenge stays open for slashing
        registry.proveUnexecutable(relayer, w, sig, _delegatePull());
        assertFalse(registry.challengeRebutted(fwd.hashWithdrawal(w), relayer));
    }

    function test_rechallenge_afterRebuttal_opensFreshWindow() public {
        _policy();
        vm.signAndAttachDelegation(address(delegate), stealthPk);
        StealthForwarder.Withdrawal memory w = _w(address(eph), 10_000e18, 50e18);
        bytes memory sig = _signW(w);
        bytes32 d = fwd.hashWithdrawal(w);
        registry.challenge(relayer, w, sig, _delegatePull());
        uint256 bal = eph.balanceOf(stealth);
        vm.prank(stealth);
        eph.transfer(watcher, bal);
        registry.proveUnexecutable(relayer, w, sig, _delegatePull());
        vm.expectRevert(RelayerRegistry.NotExecutable.selector);
        registry.challenge(relayer, w, sig, _delegatePull());
        vm.prank(watcher);
        eph.transfer(stealth, bal);
        _skip(30);
        registry.challenge(relayer, w, sig, _delegatePull());
        assertEq(registry.challengedAt(d, relayer), _now());
        assertFalse(registry.challengeRebutted(d, relayer));
        // genuine censorship on the fresh challenge is still slashable
        _skip(10 minutes + 121);
        vm.prank(watcher);
        fwd.withdraw(w, sig, _delegatePull(), 50e18, _noSponsor());
        registry.slashCensored(d, relayer);
        (uint128 bond,,,,,) = registry.relayers(relayer);
        assertEq(bond, BOND - BOND * 200 / 10_000);
    }

    // ---------------------------------------------------------------- gas guard

    function test_gasGuard_lowGasRebuttalRejected() public {
        _policy();
        StealthForwarder.Withdrawal memory w = _w(address(eph), 10_000e18, 50e18);
        bytes memory sig = _signW(w);
        StealthForwarder.Pull memory p = _permitPull(10_000e18);
        registry.challenge(relayer, w, sig, p);
        // executable withdrawal + starved gas: the probe runs out of gas, which must not count as a rebuttal
        vm.prank(relayer);
        vm.expectRevert(RelayerRegistry.ProbeGas.selector);
        registry.proveUnexecutable{gas: 120_000}(relayer, w, sig, p);
        assertFalse(registry.challengeRebutted(fwd.hashWithdrawal(w), relayer));
        // with normal gas the same call is refused because the withdrawal is executable
        vm.prank(relayer);
        vm.expectRevert(RelayerRegistry.StillExecutable.selector);
        registry.proveUnexecutable(relayer, w, sig, p);
    }

    /// A pull that burns the whole fixed probe budget is inconclusive, never proof of anything.
    function test_gasGuard_outOfGasProbeProvesNothing() public {
        GasBurnerToken t = new GasBurnerToken();
        t.mint(stealth, 1_000e18);
        _register(relayer);
        vm.prank(relayer);
        registry.setPolicy(address(t), 50, 10 minutes);
        StealthForwarder.Withdrawal memory w = _w(address(t), 1_000e18, 5e18);
        bytes memory sig = _signW(w);
        StealthForwarder.Pull memory p;
        p.mode = StealthForwarder.Mode.PERMIT;
        vm.expectRevert(RelayerRegistry.ProbeGas.selector);
        registry.challenge{gas: 3_000_000}(relayer, w, sig, p);
    }

    function test_probe_onlyRegistry() public {
        StealthForwarder.Withdrawal memory w = _w(address(eph), 1e18, 0);
        vm.expectRevert(StealthForwarder.OnlyRegistry.selector);
        fwd.probe(w, "", _delegatePull(), relayer);
    }

    // ---------------------------------------------------------------- HIGH-01 & MED-04 regressions

    /// HIGH-01: Attacker keeps full token balance at stealth S, obtains signed Receipt(pullHash),
    /// revokes the ERC-2612 permit without reducing balanceOf(S), waits past relayBy + LATE_GRACE,
    /// restores pull and executes late. Honest relayer proves receipt unexecutable via
    /// proveReceiptUnexecutable(), blocking the 20,000 EPH grief-slash.
    function test_high01_pullRevocationOnReceipt_rebuttedAndSlashBlocked() public {
        _register(relayer);
        StealthForwarder.Withdrawal memory w = _w(address(eph), 10_000e18, 50e18);
        bytes memory sig = _signW(w);
        bytes32 d = fwd.hashWithdrawal(w);
        StealthForwarder.Pull memory p1 = _permitPull(10_000e18);
        (RelayerRegistry.Receipt memory rc, bytes memory rsig) =
            _receiptWithPull(relayer, relayerPk, d, uint64(_now() + 5 minutes), sig, p1);

        // Attacker bumps permit nonce and clears allowance while keeping full EPH balance at stealth.
        eph.permit(stealth, address(fwd), 10_000e18, p1.permitDeadline, p1.v, p1.r, p1.s);
        vm.prank(stealth);
        eph.approve(address(fwd), 0);
        assertGe(eph.balanceOf(stealth), w.amount);

        // Old proveUnexecutable() still reverts StillExecutable (no open challenge, balance intact),
        // while proveReceiptUnexecutable() probes the committed pullHash and records pullExcusedAt.
        vm.prank(relayer);
        registry.proveReceiptUnexecutable(rc, rsig, w, sig, p1);
        assertEq(registry.pullExcusedAt(d, relayer, rc.pullHash), _now());

        // Attacker waits past relayBy + LATE_GRACE, restores pull via fresh permit, executes late.
        _skip(10 minutes);
        StealthForwarder.Pull memory p2 = _permitPull(10_000e18);
        vm.prank(watcher);
        fwd.withdraw(w, sig, p2, 50e18, _noSponsor());

        // Grief-slash reverts with Rebuttal; honest relayer bond is untouched.
        (uint128 bondBefore,,,,,) = registry.relayers(relayer);
        vm.prank(watcher);
        vm.expectRevert(RelayerRegistry.Rebuttal.selector);
        registry.slashLate(rc, rsig);
        (uint128 bondAfter,,,,,) = registry.relayers(relayer);
        assertEq(bondAfter, bondBefore);
    }

    /// HIGH-01 soundness: a dishonest relayer cannot excuse a real Receipt by self-signing a second
    /// fake Receipt with a broken pullHash and calling proveReceiptUnexecutable on the fake one.
    function test_high01_dishonestRelayerCannotSelfExcuseViaFakePullHash() public {
        _register(relayer);
        StealthForwarder.Withdrawal memory w = _w(address(eph), 10_000e18, 50e18);
        bytes memory sig = _signW(w);
        bytes32 d = fwd.hashWithdrawal(w);
        StealthForwarder.Pull memory realPull = _permitPull(10_000e18);
        (RelayerRegistry.Receipt memory realRc, bytes memory realSig) =
            _receiptWithPull(relayer, relayerPk, d, uint64(_now() + 5 minutes), sig, realPull);

        // Dishonest relayer self-signs a second Receipt with a garbage pull and rebuts it.
        StealthForwarder.Pull memory garbage;
        garbage.mode = StealthForwarder.Mode.PERMIT;
        (RelayerRegistry.Receipt memory fakeRc, bytes memory fakeSig) =
            _receiptWithPull(relayer, relayerPk, d, uint64(_now() + 5 minutes), sig, garbage);
        vm.prank(relayer);
        registry.proveReceiptUnexecutable(fakeRc, fakeSig, w, sig, garbage);

        // Real receipt is NOT excused: late execution still slashes the dishonest relayer.
        _skip(10 minutes);
        vm.prank(watcher);
        fwd.withdraw(w, sig, realPull, 50e18, _noSponsor());
        (uint128 bondBefore,,,,,) = registry.relayers(relayer);
        vm.prank(watcher);
        registry.slashLate(realRc, realSig);
        (uint128 bondAfter,,,,,) = registry.relayers(relayer);
        assertLt(bondAfter, bondBefore);
    }

    /// MED-04: PrivacyPoolsSink rejects recovery == address(0) and malformed params length.
    function test_med04_privacyPoolsSinkRejectsZeroRecoveryAndBadParams() public {
        PrivacyPoolsSink ppSink = new PrivacyPoolsSink(address(0x1234));
        vm.expectRevert(PrivacyPoolsSink.BadParams.selector);
        ppSink.sinkAddress(abi.encode(uint256(12345), address(0)));

        vm.expectRevert(PrivacyPoolsSink.BadParams.selector);
        ppSink.sinkAddress(hex"1234");

        address ok = ppSink.sinkAddress(abi.encode(uint256(12345), address(0xBEEF)));
        assertTrue(ok != address(0));
    }

    /// HIGH-01 (client side): a Receipt signed with the zero pullHash (the old client default) can never be rebutted
    /// with the real (stealthSig, pull): proveReceiptUnexecutable reverts ChallengeMismatch, and once the pull is
    /// restored and executed late, slashLate still takes the bond. The same Receipt signed with the committed
    /// pullHash is rebutted and the slash is blocked.
    function test_high01_clientZeroPullHashReceiptCannotBeRebutted() public {
        _register(relayer);
        StealthForwarder.Withdrawal memory w = _w(address(eph), 10_000e18, 50e18);
        bytes memory sig = _signW(w);
        bytes32 d = fwd.hashWithdrawal(w);
        StealthForwarder.Pull memory p1 = _permitPull(10_000e18);

        RelayerRegistry.Receipt memory zeroRc = RelayerRegistry.Receipt(relayer, d, uint64(_now() + 5 minutes), bytes32(0));
        bytes memory zeroSig = _sign(relayerPk, registry.hashReceipt(zeroRc));

        // Attacker bumps the permit nonce while keeping the full balance at the stealth address.
        eph.permit(stealth, address(fwd), 10_000e18, p1.permitDeadline, p1.v, p1.r, p1.s);
        vm.prank(stealth);
        eph.approve(address(fwd), 0);

        vm.prank(relayer);
        vm.expectRevert(RelayerRegistry.ChallengeMismatch.selector);
        registry.proveReceiptUnexecutable(zeroRc, zeroSig, w, sig, p1);
        vm.prank(relayer);
        vm.expectRevert(RelayerRegistry.StillExecutable.selector);
        registry.proveUnexecutable(relayer, w, sig, p1);

        // Control: the Receipt committed to the real pull is rebutted.
        (RelayerRegistry.Receipt memory rc, bytes memory rsig) =
            _receiptWithPull(relayer, relayerPk, d, uint64(_now() + 5 minutes), sig, p1);
        vm.prank(relayer);
        registry.proveReceiptUnexecutable(rc, rsig, w, sig, p1);
        assertEq(registry.pullExcusedAt(d, relayer, rc.pullHash), _now());
        assertEq(registry.pullExcusedAt(d, relayer, bytes32(0)), 0);

        _skip(10 minutes);
        StealthForwarder.Pull memory p2 = _permitPull(10_000e18);
        vm.prank(watcher);
        fwd.withdraw(w, sig, p2, 50e18, _noSponsor());

        (uint128 bondBefore,,,,,) = registry.relayers(relayer);
        vm.prank(watcher);
        registry.slashLate(zeroRc, zeroSig);
        (uint128 bondAfter,,,,,) = registry.relayers(relayer);
        assertLt(bondAfter, bondBefore, "zero pullHash receipt is slashable");
    }
}
