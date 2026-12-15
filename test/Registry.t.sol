// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Base} from "./Base.t.sol";
import {StealthForwarder} from "../src/StealthForwarder.sol";
import {RelayerRegistry} from "../src/RelayerRegistry.sol";
import {RelayerParams} from "../src/RelayerParams.sol";
import {ISignatureTransfer} from "../src/interfaces/IExternal.sol";

contract RegistryTest is Base {
    function _signedEph(uint256 amount, uint256 maxFee)
        internal
        returns (StealthForwarder.Withdrawal memory w, bytes memory sig, bytes32 d)
    {
        vm.signAndAttachDelegation(address(delegate), stealthPk);
        w = _w(address(eph), amount, maxFee);
        sig = _signW(w);
        d = fwd.hashWithdrawal(w);
    }

    // ------------------------------------------------------------ admission and bond

    function test_register_needsAdmissionWhileClosed() public {
        vm.startPrank(relayer);
        eph.approve(address(registry), type(uint256).max);
        vm.expectRevert(RelayerRegistry.NotAdmitted.selector);
        registry.register(BOND, relayer, bytes32(0));
        vm.stopPrank();
    }

    function test_register_bondTooLow() public {
        _admit(relayer);
        vm.startPrank(relayer);
        eph.approve(address(registry), type(uint256).max);
        vm.expectRevert(RelayerRegistry.BondTooLow.selector);
        registry.register(BOND - 1, relayer, bytes32(0));
        vm.stopPrank();
    }

    function test_register_ok_and_active() public {
        _register(relayer);
        assertTrue(registry.isActive(relayer));
        assertEq(eph.balanceOf(address(registry)), BOND);
        (uint128 bond,, bool reg,, address signer,) = registry.relayers(relayer);
        assertEq(bond, BOND);
        assertTrue(reg);
        assertEq(signer, relayer);
    }

    function test_register_twiceReverts() public {
        _register(relayer);
        vm.prank(relayer);
        vm.expectRevert(RelayerRegistry.AlreadyRegistered.selector);
        registry.register(BOND, relayer, bytes32(0));
    }

    /// @dev Launch-day path: admitInitial before wire(), then register in the same block as the deploy. No timelock wait.
    function test_initialRelayers_registerRightAfterDeploy_noTimelock() public {
        RelayerParams p = new RelayerParams(gov, bountyPool, 2 days, 30 days, false);
        StealthForwarder f = new StealthForwarder(p, ISignatureTransfer(permit2));
        RelayerRegistry r = new RelayerRegistry(address(eph), p, f);
        address[] memory a = new address[](2);
        a[0] = relayer;
        a[1] = relayer2;
        p.admitInitial(a);
        p.wire(address(r));
        // right away, no skip
        vm.startPrank(relayer);
        eph.approve(address(r), type(uint256).max);
        r.register(BOND, relayer, bytes32(0));
        vm.stopPrank();
        assertTrue(r.isActive(relayer));
        // a stranger is still refused
        address stranger = makeAddr("stranger");
        vm.prank(stranger);
        vm.expectRevert(RelayerRegistry.NotAdmitted.selector);
        r.register(BOND, stranger, bytes32(0));
        // and the deployer can no longer admit anyone
        address[] memory b = new address[](1);
        b[0] = stranger;
        vm.expectRevert(RelayerParams.AlreadyClosed.selector);
        p.admitInitial(b);
    }

    function test_openAdmission_anyoneWithBond() public {
        vm.prank(gov);
        bytes32 id = params.queue(RelayerParams.Kind.SET_PARAM, uint8(RelayerParams.Param.ADMISSION_OPEN), address(0), 1, 0);
        _skip(2 days);
        params.execute(id);
        vm.startPrank(relayer2);
        eph.approve(address(registry), type(uint256).max);
        registry.register(BOND, relayer2, bytes32(0));
        vm.stopPrank();
        assertTrue(registry.isActive(relayer2));
    }

    function test_addBond() public {
        _register(relayer);
        vm.prank(relayer);
        registry.addBond(5e18);
        (uint128 bond,,,,,) = registry.relayers(relayer);
        assertEq(bond, BOND + 5e18);
    }

    function test_exit_delayThenWithdraw() public {
        _register(relayer);
        uint256 before = eph.balanceOf(relayer);
        vm.prank(relayer);
        registry.requestExit();
        assertFalse(registry.isActive(relayer));
        vm.prank(relayer);
        vm.expectRevert(RelayerRegistry.TooEarly.selector);
        registry.withdrawBond();
        _skip(7 days);
        vm.prank(relayer);
        registry.withdrawBond();
        assertEq(eph.balanceOf(relayer), before + BOND);
        (,, bool reg,,,) = registry.relayers(relayer);
        assertFalse(reg);
    }

    function test_withdrawBond_withoutExitReverts() public {
        _register(relayer);
        vm.prank(relayer);
        vm.expectRevert(RelayerRegistry.NotExiting.selector);
        registry.withdrawBond();
    }

    function test_policy_windowCapped() public {
        _register(relayer);
        vm.prank(relayer);
        vm.expectRevert(RelayerRegistry.WindowTooLong.selector);
        registry.setPolicy(address(eph), 50, 2 hours);
        vm.prank(relayer);
        registry.setPolicy(address(eph), 50, 10 minutes);
        (uint16 bps, uint32 win) = registry.policies(relayer, address(eph));
        assertEq(bps, 50);
        assertEq(win, 10 minutes);
    }

    // ------------------------------------------------------------ fault 1: broken receipt

    function test_slashLate_proofByExecution() public {
        _register(relayer);
        (StealthForwarder.Withdrawal memory w, bytes memory sig, bytes32 d) = _signedEph(10_000e18, 100e18);
        (RelayerRegistry.Receipt memory rc, bytes memory rs) = _receipt(relayer, relayerPk, d, uint64(_now() + 5 minutes));
        // Relayer goes silent. After relayBy + grace a watcher executes it and earns the fee.
        _skip(5 minutes + 121);
        vm.prank(watcher);
        fwd.withdraw(w, sig, _delegatePull(), 100e18, _noSponsor());
        uint256 poolBefore = eph.balanceOf(bountyPool);
        vm.prank(watcher);
        registry.slashLate(rc, rs);
        uint256 slash = BOND * 200 / 10_000; // 2% of MIN_BOND
        (uint128 bond,,,,,) = registry.relayers(relayer);
        assertEq(bond, BOND - slash);
        assertEq(eph.balanceOf(watcher), 100e18 + slash / 10);
        assertEq(eph.balanceOf(bountyPool) - poolBefore, slash - slash / 10);
        assertEq(eph.balanceOf(0x000000000000000000000000000000000000dEaD), 0, "nothing is burned");
        assertTrue(registry.isActive(relayer), "RELAY-01: one slash keeps a MIN_BOND relayer active (activeFloor)");
    }

    function test_slashLate_onTimeIsNotAFault() public {
        _register(relayer);
        (StealthForwarder.Withdrawal memory w, bytes memory sig, bytes32 d) = _signedEph(10_000e18, 0);
        (RelayerRegistry.Receipt memory rc, bytes memory rs) = _receipt(relayer, relayerPk, d, uint64(_now() + 5 minutes));
        _skip(4 minutes);
        vm.prank(relayer);
        fwd.withdraw(w, sig, _delegatePull(), 0, _noSponsor());
        vm.expectRevert(RelayerRegistry.NotLate.selector);
        registry.slashLate(rc, rs);
    }

    function test_slashLate_withinGraceIsNotAFault() public {
        _register(relayer);
        (StealthForwarder.Withdrawal memory w, bytes memory sig, bytes32 d) = _signedEph(10_000e18, 0);
        (RelayerRegistry.Receipt memory rc, bytes memory rs) = _receipt(relayer, relayerPk, d, uint64(_now() + 5 minutes));
        _skip(5 minutes + 120);
        vm.prank(watcher);
        fwd.withdraw(w, sig, _delegatePull(), 0, _noSponsor());
        vm.expectRevert(RelayerRegistry.NotLate.selector);
        registry.slashLate(rc, rs);
    }

    function test_slashLate_neverExecutedProvesNothing() public {
        _register(relayer);
        (,, bytes32 d) = _signedEph(10_000e18, 0);
        (RelayerRegistry.Receipt memory rc, bytes memory rs) = _receipt(relayer, relayerPk, d, uint64(_now() + 5 minutes));
        _skip(1 hours);
        vm.expectRevert(RelayerRegistry.NotLate.selector);
        registry.slashLate(rc, rs);
    }

    function test_slashLate_relayerLateItselfIsStillLate() public {
        _register(relayer);
        (StealthForwarder.Withdrawal memory w, bytes memory sig, bytes32 d) = _signedEph(10_000e18, 0);
        (RelayerRegistry.Receipt memory rc, bytes memory rs) = _receipt(relayer, relayerPk, d, uint64(_now() + 5 minutes));
        _skip(30 minutes);
        vm.prank(relayer);
        fwd.withdraw(w, sig, _delegatePull(), 0, _noSponsor());
        vm.prank(watcher);
        registry.slashLate(rc, rs);
        (uint128 bond,,,,,) = registry.relayers(relayer);
        assertLt(bond, BOND);
    }

    function test_slashLate_forgedReceipt() public {
        _register(relayer);
        (StealthForwarder.Withdrawal memory w, bytes memory sig, bytes32 d) = _signedEph(10_000e18, 0);
        (RelayerRegistry.Receipt memory rc, bytes memory rs) = _receipt(relayer, relayer2Pk, d, uint64(_now()));
        _skip(1 hours);
        vm.prank(watcher);
        fwd.withdraw(w, sig, _delegatePull(), 0, _noSponsor());
        vm.expectRevert(RelayerRegistry.BadReceipt.selector);
        registry.slashLate(rc, rs);
    }

    function test_slashLate_onlyOnce() public {
        _register(relayer);
        (StealthForwarder.Withdrawal memory w, bytes memory sig, bytes32 d) = _signedEph(10_000e18, 0);
        (RelayerRegistry.Receipt memory rc, bytes memory rs) = _receipt(relayer, relayerPk, d, uint64(_now()));
        _skip(1 hours);
        vm.prank(watcher);
        fwd.withdraw(w, sig, _delegatePull(), 0, _noSponsor());
        registry.slashLate(rc, rs);
        vm.expectRevert(RelayerRegistry.AlreadySlashed.selector);
        registry.slashLate(rc, rs);
    }

    function test_slashLate_claimWindowCloses() public {
        _register(relayer);
        (StealthForwarder.Withdrawal memory w, bytes memory sig, bytes32 d) = _signedEph(10_000e18, 0);
        (RelayerRegistry.Receipt memory rc, bytes memory rs) = _receipt(relayer, relayerPk, d, uint64(_now()));
        _skip(1 hours);
        vm.prank(watcher);
        fwd.withdraw(w, sig, _delegatePull(), 0, _noSponsor());
        _skip(1 days);
        vm.expectRevert(RelayerRegistry.ClaimWindowClosed.selector);
        registry.slashLate(rc, rs);
    }

    function test_slashLate_exitingRelayerStillSlashable() public {
        _register(relayer);
        (StealthForwarder.Withdrawal memory w, bytes memory sig, bytes32 d) = _signedEph(10_000e18, 0);
        (RelayerRegistry.Receipt memory rc, bytes memory rs) = _receipt(relayer, relayerPk, d, uint64(_now()));
        vm.prank(relayer);
        registry.requestExit();
        _skip(1 hours);
        vm.prank(watcher);
        fwd.withdraw(w, sig, _delegatePull(), 0, _noSponsor());
        registry.slashLate(rc, rs);
        (uint128 bond,,,,,) = registry.relayers(relayer);
        assertEq(bond, BOND - BOND * 200 / 10_000);
    }

    // ------------------------------------------------------------ fault 2: censorship against a policy

    function test_challenge_thenCensoredSlash() public {
        _register(relayer);
        vm.prank(relayer);
        registry.setPolicy(address(eph), 50, 10 minutes); // 0.5% minimum
        (StealthForwarder.Withdrawal memory w, bytes memory sig, bytes32 d) = _signedEph(10_000e18, 50e18);
        vm.prank(watcher);
        registry.challenge(relayer, w, sig, _delegatePull());
        assertEq(registry.challengedAt(d, relayer), _now());
        _skip(10 minutes + 121);
        vm.prank(watcher);
        fwd.withdraw(w, sig, _delegatePull(), 50e18, _noSponsor());
        vm.prank(watcher);
        registry.slashCensored(d, relayer);
        (uint128 bond,,,,,) = registry.relayers(relayer);
        assertEq(bond, BOND - BOND * 200 / 10_000);
    }

    function test_challenge_relayerDeliversInTime() public {
        _register(relayer);
        vm.prank(relayer);
        registry.setPolicy(address(eph), 50, 10 minutes);
        (StealthForwarder.Withdrawal memory w, bytes memory sig, bytes32 d) = _signedEph(10_000e18, 50e18);
        vm.prank(watcher);
        registry.challenge(relayer, w, sig, _delegatePull());
        _skip(3 minutes);
        vm.prank(relayer);
        fwd.withdraw(w, sig, _delegatePull(), 50e18, _noSponsor());
        vm.expectRevert(RelayerRegistry.NotLate.selector);
        registry.slashCensored(d, relayer);
    }

    function test_challenge_feeBelowPolicy() public {
        _register(relayer);
        vm.prank(relayer);
        registry.setPolicy(address(eph), 50, 10 minutes);
        (StealthForwarder.Withdrawal memory w, bytes memory sig,) = _signedEph(10_000e18, 49e18);
        vm.expectRevert(RelayerRegistry.PolicyNotMet.selector);
        registry.challenge(relayer, w, sig, _delegatePull());
    }

    function test_challenge_tokenNotOffered() public {
        _register(relayer);
        (StealthForwarder.Withdrawal memory w, bytes memory sig,) = _signedEph(10_000e18, 500e18);
        vm.expectRevert(RelayerRegistry.PolicyNotMet.selector);
        registry.challenge(relayer, w, sig, _delegatePull());
    }

    function test_challenge_deadlineTooShort() public {
        _register(relayer);
        vm.prank(relayer);
        registry.setPolicy(address(eph), 50, 10 minutes);
        vm.signAndAttachDelegation(address(delegate), stealthPk);
        StealthForwarder.Withdrawal memory w = _w(address(eph), 10_000e18, 50e18);
        w.deadline = uint64(_now() + 5 minutes);
        bytes memory sig = _signW(w);
        vm.expectRevert(RelayerRegistry.PolicyNotMet.selector);
        registry.challenge(relayer, w, sig, _delegatePull());
    }

    function test_challenge_twiceReverts() public {
        _register(relayer);
        vm.prank(relayer);
        registry.setPolicy(address(eph), 50, 10 minutes);
        (StealthForwarder.Withdrawal memory w, bytes memory sig,) = _signedEph(10_000e18, 50e18);
        registry.challenge(relayer, w, sig, _delegatePull());
        vm.expectRevert(RelayerRegistry.AlreadyChallenged.selector);
        registry.challenge(relayer, w, sig, _delegatePull());
    }

    function test_challenge_windowFrozenAtChallengeTime() public {
        _register(relayer);
        vm.prank(relayer);
        registry.setPolicy(address(eph), 50, 10 minutes);
        (StealthForwarder.Withdrawal memory w, bytes memory sig, bytes32 d) = _signedEph(10_000e18, 50e18);
        registry.challenge(relayer, w, sig, _delegatePull());
        // Relayer tries to stretch its own window after the fact.
        vm.prank(relayer);
        registry.setPolicy(address(eph), 50, 1 hours);
        _skip(10 minutes + 121);
        vm.prank(watcher);
        fwd.withdraw(w, sig, _delegatePull(), 50e18, _noSponsor());
        registry.slashCensored(d, relayer);
        (uint128 bond,,,,,) = registry.relayers(relayer);
        assertLt(bond, BOND);
    }

    // ------------------------------------------------------------ fault 3: governance ejection

    function test_eject_slashesAndForcesExit() public {
        _register(relayer);
        vm.prank(gov);
        bytes32 id = params.queue(RelayerParams.Kind.EJECT, 0, relayer, 2500, keccak256("evidence bundle"));
        _skip(2 days);
        uint256 poolBefore = eph.balanceOf(bountyPool);
        params.execute(id);
        (uint128 bond, uint64 exitAt,, bool ejected,,) = registry.relayers(relayer);
        assertTrue(ejected);
        assertEq(bond, BOND * 7500 / 10_000);
        assertEq(eph.balanceOf(bountyPool) - poolBefore, BOND / 4);
        assertGt(exitAt, 0);
        assertFalse(registry.isActive(relayer));
        assertFalse(params.admitted(relayer));
    }

    function test_eject_aboveCapRejected() public {
        vm.prank(gov);
        vm.expectRevert();
        params.queue(RelayerParams.Kind.EJECT, 0, relayer, 5001, 0);
    }

    function test_governanceSlash_onlyParams() public {
        _register(relayer);
        vm.expectRevert(RelayerRegistry.OnlyParams.selector);
        registry.governanceSlash(relayer, 10_000, 0);
    }

    // ------------------------------------------------------------ decision 2: bounty pool, timelocked

    function test_bountyPool_changeIsTimelockedAndUsedForNextSlash() public {
        _register(relayer);
        address newPool = makeAddr("newPool");
        vm.prank(gov);
        bytes32 id = params.queue(RelayerParams.Kind.SET_BOUNTY_POOL, 0, newPool, 0, 0);
        assertEq(params.bountyPool(), bountyPool, "unchanged while queued");
        vm.expectRevert(RelayerParams.TooEarly.selector);
        params.execute(id);
        _skip(2 days);
        params.execute(id);
        assertEq(params.bountyPool(), newPool);
        (StealthForwarder.Withdrawal memory w, bytes memory sig, bytes32 d) = _signedEph(10_000e18, 0);
        (RelayerRegistry.Receipt memory rc, bytes memory rs) = _receipt(relayer, relayerPk, d, uint64(_now()));
        _skip(1 hours);
        vm.prank(watcher);
        fwd.withdraw(w, sig, _delegatePull(), 0, _noSponsor());
        registry.slashLate(rc, rs);
        assertEq(eph.balanceOf(newPool), BOND * 200 / 10_000 * 9 / 10);
        assertEq(eph.balanceOf(bountyPool), 0);
    }

    function test_bountyPool_cannotBeZeroOrRegistry() public {
        vm.startPrank(gov);
        vm.expectRevert(RelayerParams.BadTarget.selector);
        params.queue(RelayerParams.Kind.SET_BOUNTY_POOL, 0, address(0), 0, 0);
        vm.expectRevert(RelayerParams.BadTarget.selector);
        params.queue(RelayerParams.Kind.SET_BOUNTY_POOL, 0, address(registry), 0, 0);
        vm.stopPrank();
    }

    function test_bountyPool_onlyGovernorQueues() public {
        vm.expectRevert(RelayerParams.NotGovernor.selector);
        params.queue(RelayerParams.Kind.SET_BOUNTY_POOL, 0, watcher, 0, 0);
    }

    // ------------------------------------------------------------ decision 3: both slash paths in phase 1

    function test_bothSlashPaths_sameRelayer_bothFundThePool() public {
        _register(relayer);
        // automatic 2% on a provable fault
        (StealthForwarder.Withdrawal memory w, bytes memory sig, bytes32 d) = _signedEph(10_000e18, 0);
        (RelayerRegistry.Receipt memory rc, bytes memory rs) = _receipt(relayer, relayerPk, d, uint64(_now()));
        _skip(1 hours);
        vm.prank(watcher);
        fwd.withdraw(w, sig, _delegatePull(), 0, _noSponsor());
        registry.slashLate(rc, rs);
        uint256 afterAuto = eph.balanceOf(bountyPool);
        assertEq(afterAuto, BOND * 200 / 10_000 * 9 / 10);
        // governance vote slash of 10% of what is left
        (uint128 bondLeft,,,,,) = registry.relayers(relayer);
        vm.prank(gov);
        bytes32 id = params.queue(RelayerParams.Kind.EJECT, 0, relayer, 1000, keccak256("evidence"));
        _skip(2 days);
        params.execute(id);
        assertEq(eph.balanceOf(bountyPool) - afterAuto, uint256(bondLeft) / 10);
    }

    // ------------------------------------------------------------ decision 4: ephemeral runs a relayer with no privileges

    function test_ephemeralRelayer_sameAdmissionSameBondSameSlash() public {
        address ephemeralRelayer = relayer2; // stands for the relayer ephemeral runs itself
        // 1. Not admitted by default: no special case for the team.
        vm.startPrank(ephemeralRelayer);
        eph.approve(address(registry), type(uint256).max);
        vm.expectRevert(RelayerRegistry.NotAdmitted.selector);
        registry.register(BOND, ephemeralRelayer, bytes32(0));
        vm.stopPrank();
        // 2. Same timelocked admission, same bond.
        _register(ephemeralRelayer);
        vm.prank(ephemeralRelayer);
        vm.expectRevert(RelayerRegistry.AlreadyRegistered.selector);
        registry.register(BOND, ephemeralRelayer, bytes32(0));
        (uint128 b2,,,,,) = registry.relayers(ephemeralRelayer);
        assertEq(b2, BOND);
        // 3. Same slash: late delivery costs exactly what it costs anyone else.
        _register(relayer);
        for (uint256 i = 0; i < 2; i++) {
            address r = i == 0 ? relayer : ephemeralRelayer;
            uint256 pk = i == 0 ? relayerPk : relayer2Pk;
            vm.signAndAttachDelegation(address(delegate), stealthPk);
            StealthForwarder.Withdrawal memory w = _w(address(eph), 1_000e18, 0);
            w.nonce = 50 + i;
            bytes memory sig = _signW(w);
            bytes32 d = fwd.hashWithdrawal(w);
            (RelayerRegistry.Receipt memory rc, bytes memory rs) = _receipt(r, pk, d, uint64(_now()));
            _skip(1 hours);
            vm.prank(watcher);
            fwd.withdraw(w, sig, _delegatePull(), 0, _noSponsor());
            registry.slashLate(rc, rs);
        }
        (uint128 bA,,,,,) = registry.relayers(relayer);
        (uint128 bB,,,,,) = registry.relayers(ephemeralRelayer);
        assertEq(bA, bB);
        assertEq(bA, BOND - BOND * 200 / 10_000);
        // 4. Governance can eject it like any other.
        vm.prank(gov);
        bytes32 id = params.queue(RelayerParams.Kind.EJECT, 0, ephemeralRelayer, 100, bytes32(0));
        _skip(2 days);
        params.execute(id);
        assertFalse(registry.isActive(ephemeralRelayer));
    }

    function test_noAddressIsHardcodedAsPrivileged() public view {
        // Admission, bond, fee cap and slash all read RelayerParams. The registry has no owner and no allowlist of its own.
        assertEq(params.admitted(relayer), false);
        assertEq(params.admitted(relayer2), false);
    }
}
