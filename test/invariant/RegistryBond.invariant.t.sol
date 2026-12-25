// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {Base} from "../Base.t.sol";
import {RelayerParams} from "../../src/RelayerParams.sol";
import {RelayerRegistry} from "../../src/RelayerRegistry.sol";
import {MockEPH} from "../mocks/Mocks.sol";
import {RegistryHandler} from "../Registry.invariant.t.sol";

/// @notice Bond and slashing ledger around RegistryHandler. Every action of the registry handler (register, addBond,
///         setPolicy, requestExit, withdrawBond, timelocked ejection, withdrawals, receipts, slashLate, challenge,
///         proveUnexecutable, slashCensored, drains, refills, warps) is forwarded through this ledger, which snapshots
///         every relayer record and every EPH holder before and after the call and classifies each bond movement:
///         - a bond only grows by EPH its own relayer paid in, one for one;
///         - a bond only shrinks by a withdrawal of the full bond to its own relayer after exitAt, or by a slash
///           whose EPH lands entirely at the bounty pool and the claimant, never at the relayer or anywhere else;
///         - one call slashes at most one relayer, a liveness slash takes at most the liveness amount, an ejection at
///           most EVIDENCE_SLASH_MAX_BPS of the bond;
///         - ejected and exitAt only move forward while a relayer is registered.
///         It also keeps a lifetime ledger per relayer (paid in - withdrawn - slashed == bond).
/// @author Sirius (@siriusthemaster)
contract BondLedger is Test {
    struct Snap {
        uint128[3] bond;
        uint64[3] exitAt;
        bool[3] registered;
        bool[3] ejected;
        uint256[3] wallet;
        uint256 pool;
        uint256 claimants;
        uint256 registryBal;
    }

    RegistryHandler public h;
    RelayerRegistry public registry;
    RelayerParams public params;
    MockEPH public eph;
    address public bountyPool;

    mapping(address => uint256) public paidIn;
    mapping(address => uint256) public withdrawn;
    mapping(address => uint256) public slashedTotal;
    uint256 public bondIns;
    uint256 public bondOuts;
    uint256 public slashEvents;
    uint256 public ejections;

    // ghost flags
    bool public bondInMismatch; // a bond grew by something other than what its relayer paid in
    bool public bondOutLeak; // a bond shrank and the EPH did not go to the relayer (exit) or the pool and claimant (slash)
    bool public earlyOrPartialExit; // a relayer got EPH back before exitAt, or not the whole bond
    bool public multiSlash; // one call slashed more than one relayer
    bool public slashTooLarge; // a liveness slash above the liveness amount, an ejection above the evidence cap
    bool public flagWentBack; // ejected cleared or exitAt moved back while still registered
    bool public registryBalanceDrift; // registry balance moved by something other than the sum of bond moves
    bool public strayEph; // pool or claimants received EPH that no bond lost

    constructor(RegistryHandler h_, RelayerRegistry registry_, RelayerParams params_, MockEPH eph_, address pool_) {
        h = h_;
        registry = registry_;
        params = params_;
        eph = eph_;
        bountyPool = pool_;
    }

    // ------------------------------------------------------------------ forwarded actions
    // Index seeds for execute, slashLate and slashCensored are reduced below 2**128 first: RegistryHandler adds a
    // loop counter to them before taking the modulus, which overflows for seeds near 2**256. The ledger runs with
    // fail-on-revert, so no call can revert and slip past the checks.

    function register(uint256 i, uint256 bond) external {
        Snap memory s = _snap();
        h.register(i, bond);
        _check(s, false);
    }

    function addBond(uint256 i, uint256 amount) external {
        Snap memory s = _snap();
        h.addBond(i, amount);
        _check(s, false);
    }

    function setPolicy(uint256 i, uint256 minFeeBps, uint256 window) external {
        Snap memory s = _snap();
        h.setPolicy(i, minFeeBps, window);
        _check(s, false);
    }

    function requestExit(uint256 i) external {
        Snap memory s = _snap();
        h.requestExit(i);
        _check(s, false);
    }

    function withdrawBond(uint256 i, uint256 secs) external {
        Snap memory s = _snap();
        h.withdrawBond(i, secs);
        _check(s, false);
    }

    function eject(uint256 i, uint256 bps) external {
        Snap memory s = _snap();
        h.eject(i, bps);
        _check(s, true);
    }

    function newWithdrawal(uint256 amount) external {
        Snap memory s = _snap();
        h.newWithdrawal(amount);
        _check(s, false);
    }

    function issueReceipt(uint256 i, uint256 k, uint256 relayIn) external {
        Snap memory s = _snap();
        h.issueReceipt(i, k, relayIn);
        _check(s, false);
    }

    function execute(uint256 k, uint256 secs) external {
        Snap memory s = _snap();
        h.execute(k % 2 ** 128, secs);
        _check(s, false);
    }

    function drainStealth(uint256 seed) external {
        Snap memory s = _snap();
        h.drainStealth(seed);
        _check(s, false);
    }

    function refillStealth() external {
        Snap memory s = _snap();
        h.refillStealth();
        _check(s, false);
    }

    function warp(uint256 secs) external {
        Snap memory s = _snap();
        h.warp(secs);
        _check(s, false);
    }

    function slashLate(uint256 r, uint256 c) external {
        Snap memory s = _snap();
        h.slashLate(r % 2 ** 128, c);
        _check(s, false);
    }

    function challenge(uint256 i, uint256 k) external {
        Snap memory s = _snap();
        h.challenge(i, k);
        _check(s, false);
    }

    function proveUnexecutable(uint256 i, uint256 k) external {
        Snap memory s = _snap();
        h.proveUnexecutable(i, k);
        _check(s, false);
    }

    function slashCensored(uint256 i, uint256 k, uint256 c) external {
        Snap memory s = _snap();
        h.slashCensored(i % 2 ** 128, k % 2 ** 128, c);
        _check(s, false);
    }

    // ------------------------------------------------------------------ ledger

    function _snap() internal view returns (Snap memory s) {
        for (uint256 i = 0; i < 3; i++) {
            address a = h.actors(i);
            (s.bond[i], s.exitAt[i], s.registered[i], s.ejected[i],,) = registry.relayers(a);
            s.wallet[i] = eph.balanceOf(a);
        }
        s.pool = eph.balanceOf(bountyPool);
        s.claimants = eph.balanceOf(h.claimants(0)) + eph.balanceOf(h.claimants(1));
        s.registryBal = eph.balanceOf(address(registry));
    }

    function _check(Snap memory b, bool ejection) internal {
        Snap memory a = _snap();
        uint256 slashedNow;
        uint256 slashedRelayers;
        int256 bondDelta;
        uint256 liveness =
            params.get(RelayerParams.Param.MIN_BOND) * params.get(RelayerParams.Param.LIVENESS_SLASH_BPS) / 10_000;
        uint256 evidenceMax = params.get(RelayerParams.Param.EVIDENCE_SLASH_MAX_BPS);

        for (uint256 i = 0; i < 3; i++) {
            address who = h.actors(i);
            bondDelta += int256(uint256(a.bond[i])) - int256(uint256(b.bond[i]));
            if (a.bond[i] > b.bond[i]) {
                uint256 inAmt = a.bond[i] - b.bond[i];
                if (b.wallet[i] < a.wallet[i] || b.wallet[i] - a.wallet[i] != inAmt) bondInMismatch = true;
                paidIn[who] += inAmt;
                bondIns++;
            } else if (a.bond[i] < b.bond[i]) {
                uint256 outAmt = b.bond[i] - a.bond[i];
                if (!a.registered[i] && b.registered[i]) {
                    // exit: whole bond back to the relayer, only after exitAt
                    if (a.bond[i] != 0 || a.wallet[i] - b.wallet[i] != outAmt) earlyOrPartialExit = true;
                    if (b.exitAt[i] == 0 || block.timestamp < b.exitAt[i]) earlyOrPartialExit = true;
                    withdrawn[who] += outAmt;
                    bondOuts++;
                } else {
                    // slash: the relayer's wallet is untouched, the EPH goes to the pool and the claimant
                    if (a.wallet[i] != b.wallet[i]) bondOutLeak = true;
                    if (ejection) {
                        if (outAmt > uint256(b.bond[i]) * evidenceMax / 10_000) slashTooLarge = true;
                    } else if (outAmt > liveness) {
                        slashTooLarge = true;
                    }
                    slashedNow += outAmt;
                    slashedRelayers++;
                    slashedTotal[who] += outAmt;
                }
            } else if (b.registered[i] && a.registered[i] && a.wallet[i] != b.wallet[i]) {
                // no bond move: the relayer's EPH must not move either (relayers are not paid by the registry)
                bondOutLeak = true;
            } else if (b.registered[i] && !a.registered[i] && b.bond[i] == 0) {
                // a fully slashed bond exits with nothing
                if (b.exitAt[i] == 0 || block.timestamp < b.exitAt[i]) earlyOrPartialExit = true;
            }
            if (b.registered[i] && a.registered[i]) {
                if (b.ejected[i] && !a.ejected[i]) flagWentBack = true;
                if (b.exitAt[i] != 0 && a.exitAt[i] != b.exitAt[i]) flagWentBack = true;
            }
        }
        if (slashedRelayers > 1) multiSlash = true;
        if (slashedRelayers != 0) slashEvents++;
        if (ejection && slashedRelayers != 0) ejections++;
        uint256 gained = (a.pool - b.pool) + (a.claimants - b.claimants);
        if (gained != slashedNow) strayEph = true;
        if (int256(a.registryBal) - int256(b.registryBal) != bondDelta) registryBalanceDrift = true;
    }
}

/// @notice RelayerRegistry bond and slashing stateful invariants. 400 runs at depth 256: 102,400 handler calls.
/// @author Sirius (@siriusthemaster)
/// forge-config: default.invariant.runs = 400
/// forge-config: default.invariant.depth = 256
/// forge-config: default.invariant.fail-on-revert = true
contract RegistryBondInvariant is Base {
    RegistryHandler h;
    BondLedger L;
    uint256 relayer3Pk = 0xF00D;
    address relayer3;

    function setUp() public override {
        super.setUp();
        relayer3 = vm.addr(relayer3Pk);
        vm.prank(launcher);
        eph.transfer(relayer3, 10 * BOND);
        _admit(relayer);
        _admit(relayer2);
        _admit(relayer3);

        vm.signAndAttachDelegation(address(delegate), stealthPk);
        require(stealth.code.length != 0, "delegation not attached");

        h = new RegistryHandler(
            registry, fwd, params, eph, gov, bountyPool, stealthPk, [relayerPk, relayer2Pk, relayer3Pk]
        );
        address[3] memory rs = [relayer, relayer2, relayer3];
        for (uint256 i = 0; i < 3; i++) {
            vm.prank(rs[i]);
            eph.approve(address(registry), type(uint256).max);
        }
        L = new BondLedger(h, registry, params, eph, bountyPool);

        // same start as RegistryInvariant, through the ledger so the lifetime ledger sees the first bonds
        for (uint256 i = 0; i < 3; i++) {
            L.register(i, 0);
            L.setPolicy(i, 50, 10 minutes);
        }
        L.newWithdrawal(1_000);
        L.newWithdrawal(250);

        targetContract(address(L));
        bytes4[] memory sel = new bytes4[](16);
        sel[0] = BondLedger.register.selector;
        sel[1] = BondLedger.addBond.selector;
        sel[2] = BondLedger.setPolicy.selector;
        sel[3] = BondLedger.requestExit.selector;
        sel[4] = BondLedger.withdrawBond.selector;
        sel[5] = BondLedger.eject.selector;
        sel[6] = BondLedger.newWithdrawal.selector;
        sel[7] = BondLedger.issueReceipt.selector;
        sel[8] = BondLedger.execute.selector;
        sel[9] = BondLedger.drainStealth.selector;
        sel[10] = BondLedger.refillStealth.selector;
        sel[11] = BondLedger.warp.selector;
        sel[12] = BondLedger.slashLate.selector;
        sel[13] = BondLedger.challenge.selector;
        sel[14] = BondLedger.proveUnexecutable.selector;
        sel[15] = BondLedger.slashCensored.selector;
        targetSelector(FuzzSelector(address(L), sel));
    }

    /// @notice 1. A bond only grows by EPH its relayer paid in, one for one.
    function invariant_bondInExact() public view {
        assertFalse(L.bondInMismatch(), "bond grew without a matching payment");
    }

    /// @notice 2. A bond only shrinks to its own relayer (whole bond, at or after exitAt) or to the bounty pool and
    ///         the claimant (slash). No EPH leaves a bond for anywhere else, and the pool and claimants receive
    ///         exactly what bonds lost to slashes.
    function invariant_bondOutOnlyToRelayerOrSlash() public view {
        assertFalse(L.bondOutLeak(), "bond EPH leaked");
        assertFalse(L.earlyOrPartialExit(), "early or partial exit");
        assertFalse(L.strayEph(), "pool or claimants got EPH no bond lost");
        assertFalse(L.registryBalanceDrift(), "registry balance moved without a bond move");
    }

    /// @notice 3. One call slashes at most one relayer; a liveness slash takes at most MIN_BOND * LIVENESS_SLASH_BPS,
    ///         an ejection at most EVIDENCE_SLASH_MAX_BPS of the bond. Same checks as RegistryHandler's own flags.
    function invariant_slashBounded() public view {
        assertFalse(L.multiSlash(), "one call slashed two relayers");
        assertFalse(L.slashTooLarge(), "slash above its cap");
        assertFalse(h.slashOverBond(), "slash amount");
        assertFalse(h.splitBroken(), "slash split");
        assertFalse(h.secondSlashNotRefused(), "second slash of the same fault");
    }

    /// @notice 4. Ejection and exit only move forward while registered.
    function invariant_flagsForwardOnly() public view {
        assertFalse(L.flagWentBack(), "ejected or exitAt went back");
        for (uint256 i = 0; i < 3; i++) {
            (uint128 bond, uint64 exitAt, bool reg, bool ejected,,) = registry.relayers(h.actors(i));
            if (ejected) assertTrue(reg && exitAt != 0, "ejected implies registered and exiting");
            if (!reg) assertEq(bond, 0, "unregistered relayer holds a bond");
        }
    }

    /// @notice 5. Lifetime ledger per relayer: paid in - withdrawn - slashed == current bond, and the registry holds
    ///         exactly the sum of bonds.
    function invariant_lifetimeLedger() public view {
        uint256 sum;
        for (uint256 i = 0; i < 3; i++) {
            address a = h.actors(i);
            (uint128 bond,,,,,) = registry.relayers(a);
            assertEq(L.paidIn(a) - L.withdrawn(a) - L.slashedTotal(a), bond, "lifetime ledger");
            sum += bond;
        }
        assertEq(eph.balanceOf(address(registry)), sum, "registry balance = sum of bonds");
        assertEq(
            eph.balanceOf(bountyPool) + eph.balanceOf(h.claimants(0)) + eph.balanceOf(h.claimants(1)),
            L.slashedTotal(h.actors(0)) + L.slashedTotal(h.actors(1)) + L.slashedTotal(h.actors(2)),
            "pool + claimants = all slashes"
        );
    }

    /// @dev Plain forge smoke: register, top up, a late execution and its slash, an ejection and an exit.
    function test_ledgerSmoke() public {
        L.addBond(0, 10e18);
        L.issueReceipt(0, 0, 0);
        _skip(1 hours);
        L.execute(0, 0);
        L.slashLate(0, 0);
        L.eject(5, 1_000); // i % 16 == 5 selects relayer 0
        L.requestExit(1);
        L.withdrawBond(1, 8 days);
        assertGt(L.bondIns(), 3);
        assertEq(L.slashEvents(), 2);
        assertEq(L.ejections(), 1);
        assertEq(L.bondOuts(), 1);
        invariant_bondInExact();
        invariant_bondOutOnlyToRelayerOrSlash();
        invariant_slashBounded();
        invariant_flagsForwardOnly();
        invariant_lifetimeLedger();
    }
}
