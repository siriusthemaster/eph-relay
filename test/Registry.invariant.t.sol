// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {console2} from "forge-std/console2.sol";
import {Base} from "./Base.t.sol";
import {RelayerParams} from "../src/RelayerParams.sol";
import {RelayerRegistry} from "../src/RelayerRegistry.sol";
import {StealthForwarder, Sponsor} from "../src/StealthForwarder.sol";
import {MockEPH} from "./mocks/Mocks.sol";

/// @notice Drives RelayerRegistry with three relayers, two claimants and one watcher through register, addBond,
///         setPolicy, requestExit, withdrawBond, receipts and slashLate, challenge, proveUnexecutable, slashCensored
///         and timelocked ejections, with bounded random inputs and time warps. Every withdrawal is an EPH
///         withdrawal from one EIP-7702 delegated stealth address, executed late or on time by a separate executor.
///         Checks that need the state right before and after a call are recorded as ghost flags and asserted by
///         the invariant contract.
contract RegistryHandler is Test {
    struct Rc {
        uint8 relayer;
        uint16 wIdx;
        uint64 relayBy;
    }

    RelayerRegistry public registry;
    StealthForwarder public fwd;
    RelayerParams public params;
    MockEPH public eph;
    address public gov;
    address public bountyPool;
    uint256 internal stealthPk;
    address public stealth;
    address public recipient = makeAddr("inv.recipient");
    address public executor = makeAddr("inv.executor");
    address public watcher = makeAddr("inv.watcher");
    address public side = makeAddr("inv.side");
    address[2] public claimants = [makeAddr("inv.claimant0"), makeAddr("inv.claimant1")];

    uint256[3] internal pks;
    address[3] public actors;

    StealthForwarder.Withdrawal[] internal ws;
    bytes[] internal sigs;
    Rc[] internal receipts;
    uint256 internal nonce;

    // ghost state
    uint256 public ghostPool; // EPH the bounty pool received from slashes
    uint256 public ghostRewards; // EPH claimants received from slashes
    uint256 public slashCount;
    uint256 public challengeCount;
    uint256 public rebutCount;
    uint256 public executions;
    mapping(bytes32 => mapping(address => uint256)) public slashesOf;
    mapping(bytes32 => mapping(address => uint64)) public lastChallengedAt;
    // every (digest, relayer) pair that was challenged or slashed
    mapping(bytes32 => mapping(address => bool)) internal tracked;
    bytes32[] internal pairDigests;
    address[] internal pairRelayers;

    // ghost flags: each one is a broken property seen inside a handler call
    bool public slashOverBond; // a slash took more than the bond, or not min(livenessSlash, bond)
    bool public splitBroken; // reward + pool share != slash amount, or reward != amount * CLAIMANT_REWARD_BPS
    bool public secondSlashNotRefused; // a second slash of the same (digest, relayer) did not revert AlreadySlashed
    bool public earlyWithdrawPassed; // withdrawBond succeeded before exitAt, or without an exit request
    bool public challengeWentBack; // challengedAt moved backwards
    bool public rechallengeWithoutRebuttal; // an open, unrebutted challenge was overwritten
    bool public rechallengeUnfunded; // a challenge (first or fresh) went through while the stealth balance was short

    // T039: per relayer bond ledger and exit timing
    uint256[3] public ghostBond; // register + addBond - slashes - ejections - withdrawBond, per relayer
    uint64[3] public ghostExitAt; // set by requestExit (or an ejection) to now + UNBOND_DELAY, cleared by withdrawBond
    uint256 public withdrawCount;
    uint256 public registerCount; // successful register calls (setUp included)
    uint256 public withdrawalCount; // withdrawals signed by newWithdrawal (setUp included)
    uint256 public exitingSlashes; // slashes that landed while the relayer was exiting and before exitAt
    bool public payoutMismatch; // withdrawBond paid something other than the ledger bond, or kept the record
    bool public bondMovedOffRules; // a register or addBond moved a different amount than it booked
    bool public exitAtMoved; // a second requestExit went through, or exitAt != request time + UNBOND_DELAY
    bool public withdrawWrongReason; // withdrawBond reverted with a reason other than NotExiting / TooEarly
    bool public withdrawBlocked; // withdrawBond reverted at or after exitAt
    bool public exitingNotSlashable; // a slash on a registered relayer was refused with NotRegistered or Exiting

    constructor(
        RelayerRegistry registry_,
        StealthForwarder fwd_,
        RelayerParams params_,
        MockEPH eph_,
        address gov_,
        address bountyPool_,
        uint256 stealthPk_,
        uint256[3] memory pks_
    ) {
        registry = registry_;
        fwd = fwd_;
        params = params_;
        eph = eph_;
        gov = gov_;
        bountyPool = bountyPool_;
        stealthPk = stealthPk_;
        stealth = vm.addr(stealthPk_);
        pks = pks_;
        for (uint256 i = 0; i < 3; i++) {
            actors[i] = vm.addr(pks_[i]);
        }
    }

    // ------------------------------------------------------------------ lifecycle

    function register(uint256 i, uint256 bond) external {
        i = bound(i, 0, 2);
        uint256 minBond = params.get(RelayerParams.Param.MIN_BOND);
        bond = bound(bond, minBond, 3 * minBond);
        uint256 balBefore = eph.balanceOf(actors[i]);
        vm.prank(actors[i]);
        try registry.register(bond, actors[i], keccak256(abi.encode(i))) {
            if (balBefore - eph.balanceOf(actors[i]) != bond) bondMovedOffRules = true;
            ghostBond[i] = bond;
            ghostExitAt[i] = 0;
            registerCount++;
        } catch {}
    }

    function addBond(uint256 i, uint256 amount) external {
        i = bound(i, 0, 2);
        amount = bound(amount, 0, params.get(RelayerParams.Param.MIN_BOND));
        uint256 balBefore = eph.balanceOf(actors[i]);
        vm.prank(actors[i]);
        try registry.addBond(amount) {
            if (balBefore - eph.balanceOf(actors[i]) != amount) bondMovedOffRules = true;
            ghostBond[i] += amount;
        } catch {}
    }

    function setPolicy(uint256 i, uint256 minFeeBps, uint256 window) external {
        i = bound(i, 0, 2);
        minFeeBps = bound(minFeeBps, 0, 60); // withdrawals offer 50 bps; above that the policy is not met
        window = bound(window, 0, params.get(RelayerParams.Param.CHALLENGE_WINDOW_MAX));
        vm.prank(actors[i]);
        try registry.setPolicy(address(eph), uint16(minFeeBps), uint32(window)) {} catch {}
    }

    function requestExit(uint256 i) external {
        i = bound(i, 0, 2);
        (, uint64 prevExitAt,,,,) = registry.relayers(actors[i]);
        vm.prank(actors[i]);
        try registry.requestExit() {
            (, uint64 exitAt,,,,) = registry.relayers(actors[i]);
            uint256 expected = block.timestamp + params.get(RelayerParams.Param.UNBOND_DELAY);
            if (prevExitAt != 0 || exitAt != expected) exitAtMoved = true;
            ghostExitAt[i] = exitAt;
        } catch {}
    }

    function withdrawBond(uint256 i, uint256 secs) external {
        i = bound(i, 0, 2);
        // one call in four jumps far enough to pass UNBOND_DELAY; that also expires every open withdrawal
        _warp(secs % 4 == 0 ? bound(secs, 0, 8 days) : bound(secs, 0, 2 hours));
        (, uint64 exitAt,,,,) = registry.relayers(actors[i]);
        uint256 balBefore = eph.balanceOf(actors[i]);
        vm.prank(actors[i]);
        try registry.withdrawBond() {
            if (exitAt == 0 || block.timestamp < exitAt) earlyWithdrawPassed = true;
            (uint128 bondLeft,, bool reg,,,) = registry.relayers(actors[i]);
            if (eph.balanceOf(actors[i]) - balBefore != ghostBond[i] || reg || bondLeft != 0) payoutMismatch = true;
            ghostBond[i] = 0;
            ghostExitAt[i] = 0;
            withdrawCount++;
        } catch (bytes memory ret) {
            bytes4 want = exitAt == 0 ? RelayerRegistry.NotExiting.selector : RelayerRegistry.TooEarly.selector;
            if (ret.length != 4 || bytes4(ret) != want) withdrawWrongReason = true;
            if (exitAt != 0 && block.timestamp >= exitAt) withdrawBlocked = true;
        }
    }

    /// @dev Timelocked EJECT through RelayerParams, the only path to governanceSlash.
    function eject(uint256 i, uint256 bps) external {
        // rare: the 2 day timelock expires every open withdrawal, and an ejected relayer cannot register again
        if (i % 16 != 5) return;
        i = bound(i / 16, 0, 2);
        (uint128 bondBefore,, bool reg,,,) = registry.relayers(actors[i]);
        if (!reg) return;
        bps = bound(bps, 0, params.get(RelayerParams.Param.EVIDENCE_SLASH_MAX_BPS));
        vm.prank(gov);
        bytes32 id = params.queue(RelayerParams.Kind.EJECT, 0, actors[i], bps, keccak256(abi.encode("evidence", i)));
        _warp(2 days);
        uint256 poolBefore = eph.balanceOf(bountyPool);
        params.execute(id);
        (uint128 bondAfter,,,,,) = registry.relayers(actors[i]);
        uint256 amount = uint256(bondBefore) * bps / 10_000;
        if (bondBefore - bondAfter != amount) slashOverBond = true;
        if (eph.balanceOf(bountyPool) - poolBefore != amount) splitBroken = true;
        ghostPool += amount;
        ghostBond[i] -= amount;
        if (ghostExitAt[i] == 0) {
            ghostExitAt[i] = uint64(block.timestamp + params.get(RelayerParams.Param.UNBOND_DELAY));
        }
    }

    // ------------------------------------------------------------------ withdrawals and receipts

    function newWithdrawal(uint256 amount) external {
        amount = bound(amount, 1, 2_000) * 1e18;
        StealthForwarder.Withdrawal memory w = StealthForwarder.Withdrawal({
            stealth: stealth,
            token: address(eph),
            amount: amount,
            recipient: recipient,
            maxFee: amount * 50 / 10_000,
            nonce: ++nonce,
            notBefore: uint64(block.timestamp),
            deadline: uint64(block.timestamp + 1 days),
            exclusiveRelayer: address(0),
            exclusiveUntil: 0
        });
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(stealthPk, fwd.hashWithdrawal(w));
        withdrawalCount++;
        // keep at most 8 live withdrawals; the oldest slot is reused once they have expired or run
        if (ws.length < 8) {
            ws.push(w);
            sigs.push(abi.encodePacked(r, s, v));
        } else {
            uint256 slot = nonce % 8;
            ws[slot] = w;
            sigs[slot] = abi.encodePacked(r, s, v);
            // receipts that point at the reused slot would now name a different withdrawal
            for (uint256 j = 0; j < receipts.length; j++) {
                if (receipts[j].wIdx == slot) receipts[j].relayBy = 0;
            }
        }
    }

    function issueReceipt(uint256 i, uint256 k, uint256 relayIn) external {
        if (ws.length == 0) return;
        Rc memory rc = Rc(
            uint8(bound(i, 0, 2)),
            uint16(bound(k, 0, ws.length - 1)),
            uint64(block.timestamp + bound(relayIn, 0, 1 hours))
        );
        if (receipts.length < 24) receipts.push(rc);
        else receipts[relayIn % 24] = rc;
    }

    /// @dev Anyone executes the withdrawal, fee 0, no sponsor. Late or on time depending on the warps before it.
    function execute(uint256 k, uint256 secs) external {
        if (ws.length == 0) return;
        _warp(bound(secs, 0, 2 hours));
        k = k % ws.length; // keeps k + n from overflowing on huge fuzz inputs
        // the first withdrawal from a random start that has not run yet
        for (uint256 n = 0; n < ws.length; n++) {
            if (fwd.executedAt(fwd.hashWithdrawal(ws[(k + n) % ws.length])) == 0) {
                k = (k + n) % ws.length;
                break;
            }
        }
        k = k % ws.length;
        StealthForwarder.Pull memory p;
        p.mode = StealthForwarder.Mode.DELEGATE;
        Sponsor memory sp;
        vm.prank(executor);
        try fwd.withdraw(ws[k], sigs[k], p, 0, sp) {
            executions++;
        } catch {}
    }

    /// @dev The stealth owner moves funds away (makes withdrawals unexecutable) or back.
    function drainStealth(uint256 seed) external {
        if (seed % 3 != 0) return; // rarer than refills, so most of the time withdrawals are executable
        uint256 bal = eph.balanceOf(stealth);
        vm.prank(stealth);
        eph.transfer(side, bal);
    }

    function refillStealth() external {
        uint256 bal = eph.balanceOf(side);
        vm.prank(side);
        eph.transfer(stealth, bal);
    }

    function warp(uint256 secs) external {
        _warp(bound(secs, 0, 2 hours));
    }

    // ------------------------------------------------------------------ faults

    /// @dev Tries the receipts from a random start and stops at the first slash that goes through, so the slash
    ///      path is reached often enough; a refused slash changes nothing.
    function slashLate(uint256 r, uint256 c) external {
        address claimant = claimants[bound(c, 0, 1)];
        r = r % 64; // keeps r + n from overflowing on huge fuzz inputs
        for (uint256 n = 0; n < receipts.length; n++) {
            Rc memory rc = receipts[(r + n) % receipts.length];
            if (rc.relayBy == 0) continue; // its withdrawal slot was reused
            address who = actors[rc.relayer];
            bytes32 digest = fwd.hashWithdrawal(ws[rc.wIdx]);
            RelayerRegistry.Receipt memory receipt = RelayerRegistry.Receipt(who, digest, rc.relayBy);
            (uint8 v, bytes32 rr, bytes32 s) = vm.sign(pks[rc.relayer], registry.hashReceipt(receipt));
            bytes memory sig = abi.encodePacked(rr, s, v);
            if (_slash(who, digest, claimant, abi.encodeCall(RelayerRegistry.slashLate, (receipt, sig)))) return;
        }
    }

    function challenge(uint256 i, uint256 k) external {
        if (ws.length == 0) return;
        i = bound(i, 0, 2);
        k = bound(k, 0, ws.length - 1);
        address who = actors[i];
        bytes32 digest = fwd.hashWithdrawal(ws[k]);
        uint64 prev = registry.challengedAt(digest, who);
        bool wasRebutted = registry.challengeRebutted(digest, who);
        bool funded = eph.balanceOf(stealth) >= ws[k].amount;
        StealthForwarder.Pull memory p;
        p.mode = StealthForwarder.Mode.DELEGATE;
        vm.prank(watcher);
        try registry.challenge(who, ws[k], sigs[k], p) {
            uint64 at = registry.challengedAt(digest, who);
            if (at < prev || at != block.timestamp) challengeWentBack = true;
            if (prev != 0 && !wasRebutted) rechallengeWithoutRebuttal = true;
            if (!funded) rechallengeUnfunded = true;
            _track(digest, who);
            lastChallengedAt[digest][who] = at;
            challengeCount++;
        } catch {}
    }

    function proveUnexecutable(uint256 i, uint256 k) external {
        if (ws.length == 0) return;
        i = bound(i, 0, 2);
        k = bound(k, 0, ws.length - 1);
        StealthForwarder.Pull memory p;
        p.mode = StealthForwarder.Mode.DELEGATE;
        vm.prank(actors[i]);
        try registry.proveUnexecutable(actors[i], ws[k], sigs[k], p) {
            rebutCount++;
        } catch {}
    }

    /// @dev Same search as slashLate, over every (withdrawal, relayer) pair.
    function slashCensored(uint256 i, uint256 k, uint256 c) external {
        address claimant = claimants[bound(c, 0, 1)];
        (i, k) = (i % 3, k % 8); // keeps i + n and k + n / 3 from overflowing on huge fuzz inputs
        for (uint256 n = 0; n < ws.length * 3; n++) {
            address who = actors[(i + n) % 3];
            bytes32 digest = fwd.hashWithdrawal(ws[(k + n / 3) % ws.length]);
            if (_slash(who, digest, claimant, abi.encodeCall(RelayerRegistry.slashCensored, (digest, who)))) return;
        }
    }

    // ------------------------------------------------------------------ views for the invariants

    function pairs() external view returns (uint256) {
        return pairDigests.length;
    }

    function pair(uint256 n) external view returns (bytes32, address) {
        return (pairDigests[n], pairRelayers[n]);
    }

    // ------------------------------------------------------------------ internals

    function _warp(uint256 secs) internal {
        vm.warp(block.timestamp + secs);
    }

    function _slash(address who, bytes32 digest, address claimant, bytes memory call) internal returns (bool) {
        (uint128 bondBefore, uint64 exitAt, bool reg,,,) = registry.relayers(who);
        uint256 poolBefore = eph.balanceOf(bountyPool);
        uint256 claimantBefore = eph.balanceOf(claimant);
        vm.prank(claimant);
        (bool ok, bytes memory why) = address(registry).call(call);
        if (!ok) {
            // an exit request never shields a registered relayer from a proven fault
            if (
                reg && why.length == 4
                    && (bytes4(why) == RelayerRegistry.NotRegistered.selector
                        || bytes4(why) == RelayerRegistry.Exiting.selector)
            ) exitingNotSlashable = true;
            return false;
        }

        slashCount++;
        if (exitAt != 0 && block.timestamp < exitAt) exitingSlashes++;
        _track(digest, who);
        slashesOf[digest][who]++;
        (uint128 bondAfter,,,,,) = registry.relayers(who);
        uint256 liveness =
            params.get(RelayerParams.Param.MIN_BOND) * params.get(RelayerParams.Param.LIVENESS_SLASH_BPS) / 10_000;
        uint256 expected = liveness < bondBefore ? liveness : bondBefore;
        uint256 amount = bondBefore - bondAfter;
        if (bondAfter > bondBefore || amount != expected) slashOverBond = true;
        uint256 reward = eph.balanceOf(claimant) - claimantBefore;
        uint256 toPool = eph.balanceOf(bountyPool) - poolBefore;
        if (reward + toPool != amount) splitBroken = true;
        if (reward != amount * params.get(RelayerParams.Param.CLAIMANT_REWARD_BPS) / 10_000) splitBroken = true;
        ghostRewards += reward;
        ghostPool += toPool;
        ghostBond[_idx(who)] -= amount;

        // the same fault again, in the same block, must be refused with AlreadySlashed
        vm.prank(claimant);
        (bool again, bytes memory ret) = address(registry).call(call);
        if (again || ret.length != 4 || bytes4(ret) != RelayerRegistry.AlreadySlashed.selector) {
            secondSlashNotRefused = true;
        }
        return true;
    }

    function _idx(address who) internal view returns (uint256) {
        for (uint256 i = 0; i < 3; i++) {
            if (actors[i] == who) return i;
        }
        revert("unknown relayer");
    }

    function _track(bytes32 digest, address who) internal {
        if (tracked[digest][who]) return;
        tracked[digest][who] = true;
        pairDigests.push(digest);
        pairRelayers.push(who);
    }
}

contract RegistryInvariant is Base {
    RegistryHandler h;
    uint256 relayer3Pk = 0xF00D;
    address relayer3;
    address[] holders;
    uint256 totalEph;

    function setUp() public override {
        super.setUp();
        relayer3 = vm.addr(relayer3Pk);
        vm.prank(launcher);
        eph.transfer(relayer3, 10 * BOND);
        _admit(relayer);
        _admit(relayer2);
        _admit(relayer3);

        // the stealth address delegates to StealthDelegate so the forwarder can pull with Mode.DELEGATE
        vm.signAndAttachDelegation(address(delegate), stealthPk);
        eph.balanceOf(stealth);
        require(stealth.code.length != 0, "delegation not attached");

        h = new RegistryHandler(
            registry, fwd, params, eph, gov, bountyPool, stealthPk, [relayerPk, relayer2Pk, relayer3Pk]
        );
        address[3] memory rs = [relayer, relayer2, relayer3];
        for (uint256 i = 0; i < 3; i++) {
            vm.prank(rs[i]);
            eph.approve(address(registry), type(uint256).max);
        }

        // start from a useful state: all three relayers bonded with a 50 bps, 10 minute policy, two live withdrawals
        for (uint256 i = 0; i < 3; i++) {
            h.register(i, 0);
            h.setPolicy(i, 50, 10 minutes);
        }
        h.newWithdrawal(1_000);
        h.newWithdrawal(250);

        address[15] memory hs = [
            launcher,
            relayer,
            relayer2,
            relayer3,
            integrator,
            stealth,
            address(registry),
            bountyPool,
            h.claimants(0),
            h.claimants(1),
            h.recipient(),
            h.executor(),
            h.watcher(),
            h.side(),
            address(h)
        ];
        for (uint256 i = 0; i < hs.length; i++) {
            holders.push(hs[i]);
        }
        totalEph = eph.totalSupply();

        targetContract(address(h));
        bytes4[] memory sel = new bytes4[](16);
        sel[0] = RegistryHandler.register.selector;
        sel[1] = RegistryHandler.addBond.selector;
        sel[2] = RegistryHandler.setPolicy.selector;
        sel[3] = RegistryHandler.requestExit.selector;
        sel[4] = RegistryHandler.withdrawBond.selector;
        sel[5] = RegistryHandler.eject.selector;
        sel[6] = RegistryHandler.newWithdrawal.selector;
        sel[7] = RegistryHandler.issueReceipt.selector;
        sel[8] = RegistryHandler.execute.selector;
        sel[9] = RegistryHandler.drainStealth.selector;
        sel[10] = RegistryHandler.refillStealth.selector;
        sel[11] = RegistryHandler.warp.selector;
        sel[12] = RegistryHandler.slashLate.selector;
        sel[13] = RegistryHandler.challenge.selector;
        sel[14] = RegistryHandler.proveUnexecutable.selector;
        sel[15] = RegistryHandler.slashCensored.selector;
        targetSelector(FuzzSelector(address(h), sel));
    }

    /// @notice 1. The registry holds exactly the sum of all bonds: no bond is created or lost outside register,
    ///         addBond, withdrawBond and the slashes.
    function invariant_balanceEqualsSumOfBonds() public view {
        uint256 sum;
        for (uint256 i = 0; i < 3; i++) {
            (uint128 bond,,,,,) = registry.relayers(h.actors(i));
            sum += bond;
        }
        assertEq(eph.balanceOf(address(registry)), sum);
    }

    /// @notice 2. A slash takes min(liveness slash, bond) (an ejection exactly bps of the bond) and splits exactly
    ///         into the claimant reward and the bounty pool share. The pool and the claimants hold exactly what the
    ///         slashes paid them, and no EPH is created or lost across all holders.
    function invariant_slashSplitAndConservation() public view {
        assertFalse(h.slashOverBond(), "slash took more than the bond or a wrong amount");
        assertFalse(h.splitBroken(), "slash split does not add up");
        assertEq(eph.balanceOf(bountyPool), h.ghostPool(), "bounty pool");
        assertEq(eph.balanceOf(h.claimants(0)) + eph.balanceOf(h.claimants(1)), h.ghostRewards(), "claimant rewards");
        uint256 sum;
        for (uint256 i = 0; i < holders.length; i++) {
            sum += eph.balanceOf(holders[i]);
        }
        assertEq(sum, totalEph, "EPH conserved");
        assertEq(eph.totalSupply(), totalEph);
    }

    /// @notice 3. A (digest, relayer) fault is slashed at most once, through either path, and a second attempt
    ///         reverts with AlreadySlashed.
    function invariant_slashOncePerFault() public view {
        assertFalse(h.secondSlashNotRefused(), "second slash not refused with AlreadySlashed");
        uint256 n = h.pairs();
        for (uint256 j = 0; j < n; j++) {
            (bytes32 d, address r) = h.pair(j);
            assertLe(h.slashesOf(d, r), 1);
            assertEq(registry.slashed(d, r), h.slashesOf(d, r) == 1);
        }
    }

    /// @notice 4. isActive is false whenever the bond is below activeFloor(), an exit was requested, or the relayer
    ///         was ejected; withdrawBond never succeeds before exitAt.
    function invariant_activeOnlyWhenBondedAndNotExiting() public view {
        uint256 floor = registry.activeFloor();
        for (uint256 i = 0; i < 3; i++) {
            address r = h.actors(i);
            (uint128 bond, uint64 exitAt, bool reg, bool ejected,,) = registry.relayers(r);
            if (bond < floor || exitAt != 0 || !reg || ejected) assertFalse(registry.isActive(r));
            if (ejected) assertTrue(exitAt != 0, "ejected relayer must be exiting");
        }
        assertFalse(h.earlyWithdrawPassed(), "withdrawBond before exitAt");
    }

    /// @notice 5. challengedAt only moves forward. A challenge is re-opened only after a rebuttal and only while the
    ///         withdrawal is funded, and the stored value is exactly the last successful challenge.
    function invariant_challengeOnlyMovesForward() public view {
        assertFalse(h.challengeWentBack(), "challengedAt moved back");
        assertFalse(h.rechallengeWithoutRebuttal(), "open challenge overwritten");
        assertFalse(h.rechallengeUnfunded(), "challenge accepted while unfunded");
        uint256 n = h.pairs();
        for (uint256 j = 0; j < n; j++) {
            (bytes32 d, address r) = h.pair(j);
            assertEq(registry.challengedAt(d, r), h.lastChallengedAt(d, r));
        }
    }

    /// @notice 6 (T039). Per relayer, the stored bond equals the ledger register + addBond - slashes - ejections,
    ///         reset by withdrawBond, and every deposit and payout moves exactly the booked amount. So no bond
    ///         leaves except through withdrawBond (which pays the whole remaining bond and deletes the record) or a
    ///         slash.
    function invariant_bondLeavesOnlyByRules() public view {
        for (uint256 i = 0; i < 3; i++) {
            (uint128 bond,,,,,) = registry.relayers(h.actors(i));
            assertEq(bond, h.ghostBond(i), "bond differs from the ledger");
        }
        assertFalse(h.bondMovedOffRules(), "register or addBond moved an unbooked amount");
        assertFalse(h.payoutMismatch(), "withdrawBond paid other than the remaining bond");
    }

    /// @notice 7 (T039). exitAt is set once, to request time + UNBOND_DELAY (or by an ejection), and does not move
    ///         until withdrawBond deletes the record. withdrawBond reverts NotExiting without an exit request and
    ///         TooEarly before exitAt, and never reverts at or after exitAt.
    function invariant_exitAndWithdrawTiming() public view {
        for (uint256 i = 0; i < 3; i++) {
            (, uint64 exitAt,,,,) = registry.relayers(h.actors(i));
            assertEq(exitAt, h.ghostExitAt(i), "exitAt moved");
        }
        assertFalse(h.exitAtMoved(), "requestExit set a wrong or second exitAt");
        assertFalse(h.withdrawWrongReason(), "withdrawBond reverted with an unexpected reason");
        assertFalse(h.withdrawBlocked(), "withdrawBond reverted at or after exitAt");
    }

    /// @notice 8 (T039). A relayer that requested exit stays slashable until it withdraws: a slash against a
    ///         registered relayer is never refused for its exit state (only for the fault rules).
    function invariant_exitingStillSlashable() public view {
        assertFalse(h.exitingNotSlashable(), "slash refused because of the exit state");
        for (uint256 i = 0; i < 3; i++) {
            (, uint64 exitAt, bool reg,,,) = registry.relayers(h.actors(i));
            if (exitAt != 0) assertTrue(reg, "exiting relayer lost its registration before withdrawBond");
        }
    }

    /// @notice Runs after every invariant run. The counters were only logged before (C-030 open point 3); these are
    ///         the relations between them that hold on every run. Whether a run reaches a path at all depends on the
    ///         random sequence, so reachability is pinned by test_handlerReachesExitingSlashAndWithdraw instead.
    function afterInvariant() public view {
        console2.log("slashes", h.slashCount(), "while exiting", h.exitingSlashes());
        console2.log("withdrawBond ok", h.withdrawCount(), "challenges", h.challengeCount());

        // a slash while exiting is a slash
        assertLe(h.exitingSlashes(), h.slashCount(), "exiting slashes above all slashes");

        // every slash is booked on exactly one tracked (digest, relayer) pair, once
        uint256 n = h.pairs();
        uint256 booked;
        uint256 challenged;
        for (uint256 j = 0; j < n; j++) {
            (bytes32 d, address r) = h.pair(j);
            booked += h.slashesOf(d, r);
            if (h.lastChallengedAt(d, r) != 0) challenged++;
        }
        assertEq(booked, h.slashCount(), "slash count differs from the per pair book");
        assertLe(h.slashCount(), n, "more slashes than slashable pairs");

        // every challenged pair was opened by a counted challenge
        assertLe(challenged, h.challengeCount(), "challenged pairs above successful challenges");

        // a liveness slash on a registered relayer always takes a non zero amount, part of it to the pool
        if (h.slashCount() > 0) assertGt(h.ghostPool(), 0, "slashes paid nothing to the pool");

        // withdrawBond deletes the record: the relayers still registered are the registrations not yet withdrawn
        uint256 registered;
        for (uint256 i = 0; i < 3; i++) {
            (,, bool reg,,,) = registry.relayers(h.actors(i));
            if (reg) registered++;
        }
        assertLe(h.withdrawCount(), h.registerCount(), "more withdrawBond than registrations");
        assertEq(
            registered, h.registerCount() - h.withdrawCount(), "registered set differs from register - withdrawBond"
        );

        // each signed withdrawal runs at most once
        assertLe(h.executions(), h.withdrawalCount(), "more executions than withdrawals");
    }

    /// @notice Pins the paths the afterInvariant counters report, so a handler change that stops reaching them
    ///         fails here rather than going unnoticed in a log line: a receipt broken late while the relayer is
    ///         exiting is slashed (an exit request is no shield), and withdrawBond pays out after UNBOND_DELAY.
    function test_handlerReachesExitingSlashAndWithdraw() public {
        assertEq(h.registerCount(), 3);
        assertEq(h.withdrawalCount(), 2);

        h.issueReceipt(0, 0, 0); // relayer 0 promises withdrawal 0 by now
        h.requestExit(0);
        (, uint64 exitAt,,,,) = registry.relayers(h.actors(0));
        assertGt(exitAt, block.timestamp);

        h.warp(1 hours); // past relayBy + LATE_GRACE
        h.execute(0, 0); // withdrawal 0 runs late
        assertEq(h.executions(), 1);
        h.slashLate(0, 0);
        assertEq(h.slashCount(), 1, "late receipt not slashed");
        assertEq(h.exitingSlashes(), 1, "slash did not land while exiting");

        h.withdrawBond(0, 8 days); // 8 days % 4 == 0: the long jump, past exitAt
        assertEq(h.withdrawCount(), 1, "withdrawBond did not pay out after exitAt");
        (,, bool reg,,,) = registry.relayers(h.actors(0));
        assertFalse(reg);

        afterInvariant();
    }
}
