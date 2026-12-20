// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {Base} from "../Base.t.sol";
import {StealthForwarder, Sponsor} from "../../src/StealthForwarder.sol";
import {StealthDelegate} from "../../src/StealthDelegate.sol";
import {GasTank} from "../../src/GasTank.sol";
import {RelayerParams} from "../../src/RelayerParams.sol";
import {IStealthSink} from "../../src/sinks/IStealthSink.sol";
import {PrivacyPoolsSink, PPForwarder} from "../../src/sinks/PrivacyPoolsSink.sol";
import {MockEPH} from "../mocks/Mocks.sol";
import {MockPPEntrypoint} from "../mocks/MockPPEntrypoint.sol";
import {RogueSink} from "../mocks/RogueSink.sol";

/// @notice C-181 handler. Each sweep uses a fresh stealth key that is EIP-7702 delegated to StealthDelegate, funds it,
///         sets a random block basefee, signs a GasTank voucher capped at basefee + 2 gwei and has the registered
///         relayer call withdrawToSink (DELEGATE pull) at a random gas price around that cap, through either the
///         honest PrivacyPoolsSink or one of four substitution attempts. Before each call it predicts the outcome and
///         after it records any deviation as a ghost flag. Integrators deposit, refund and the relayer claims in
///         between, and a poke action tries to leave ETH at the forwarder, the delegate or a delegated stealth.
/// @author Sirius (@siriusthemaster)
contract GasCapDelegateSinkHandler is Test {
    uint256 internal constant TIP_CAP = 2 gwei;
    /// @dev Window for the gas the forwarder spends outside its metered span (dispatch before gasStart, the call
    ///      into GasTank.settle beyond the dry-run cost, and the return), as r = spent - settleGas - metered
    ///      execution. Measured on this suite: about -1.2k in the concrete smoke test and about +7k in isolated
    ///      invariant calls. The window is kept well under the calldata term (about 21.5k gas per sweep here), so
    ///      dropping that term, or any reduction of the metered span of that size or more, falls outside it.
    int256 internal constant OUTSIDE_MIN = -4_000;
    int256 internal constant OUTSIDE_MAX = 14_000;
    uint256 internal constant SECP_N = 0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEBAAEDCE6AF48A03BBFD25E8CD0364141;

    // sink modes
    uint256 internal constant HONEST = 0;
    uint256 internal constant PADDED = 1;
    uint256 internal constant OTHER_SINK = 2;
    uint256 internal constant ROGUE_WRONG = 3;
    uint256 internal constant ROGUE_LYING = 4;

    StealthForwarder public immutable fwd;
    GasTank public immutable tank;
    StealthDelegate public immutable delegate;
    MockEPH public immutable eph;
    PrivacyPoolsSink public immutable sink;
    PrivacyPoolsSink public immutable otherSink;
    MockPPEntrypoint public immutable ep;
    RelayerParams public immutable params;
    address public immutable relayer;
    uint256 internal immutable overhead;

    uint256[2] internal integratorPks;
    address[2] public integrators;

    address[] public stealths;
    address[] public clones;
    /// @dev One rogue sink for the whole run, re-aimed per sweep. Deploying one per sweep from the handler hits
    ///      CreateCollision under isolate mode, so settle calls are checked by delta and stealOk stays sticky.
    RogueSink public immutable rogue;
    uint256 internal keyNonce;

    // ghosts
    uint256 public fundedTotal; // EPH sent to stealth accounts
    uint256 public sweptTotal; // EPH that reached the entrypoint through a successful sweep
    uint256 public chargedTotal; // ETH credits moved to the relayer by successful sweeps
    uint256 public refundedEth;
    uint256 public claimedEth;
    uint256 public depositedEth;

    uint256 public capViolations; // accepted at gasprice > basefee + 2 gwei, or rejected with the wrong error
    uint256 public chargeViolations; // charge outside min((metered + overhead) * gasprice, maxCharge) for the
    // independently observed metered window, above the cap ceiling, or not the formula
    uint256 public creditViolations; // NoCredits although the credits covered this sweep's exact charge (measured by
    // replay), or the replayed boundary (credits == charge settles, charge - 1 is NoCredits) broke
    uint256 public bindingViolations; // substitution not refused with SinkMismatch, or a rogue moved funds
    uint256 public stateOnRevertViolations; // something moved on a reverted sweep
    uint256 public ethAcceptViolations; // forwarder, delegate or a delegated stealth accepted ETH
    uint256 public strayPullViolations; // pull() ran for someone other than the forwarder
    uint256 public unexpectedReverts;
    bytes public lastUnexpected;

    uint256 public okSweeps;
    uint256 public capRejects;
    uint256 public mismatches;
    uint256 public lyingSettled;
    uint256 public atCapExact;
    uint256 public noCreditRejects;
    uint256 public affordableBelowMax; // settled with credits below maxCharge but above the actual charge
    uint256 public boundaryChecks; // NoCredits sweeps whose exact charge boundary was replayed
    uint256 public lastReplayCharge;
    uint256 public lastReplaySpent;
    uint256 public lastReplaySettleGas;
    uint256 public lastReplayDataLen;
    uint256 public strayPullsFunded; // stray pulls against a stealth that still held tokens

    // last sweep, for the concrete regression tests
    uint256 public lastGp;
    uint256 public lastCap;
    uint256 public lastCharge;
    uint256 public lastSpent;
    uint256 public lastSettleGas;
    uint256 public lastDataLen;
    uint256 public lastMaxCharge;

    constructor(
        StealthForwarder fwd_,
        GasTank tank_,
        StealthDelegate delegate_,
        MockEPH eph_,
        PrivacyPoolsSink sink_,
        PrivacyPoolsSink otherSink_,
        MockPPEntrypoint ep_,
        RelayerParams params_,
        address relayer_,
        uint256[2] memory integratorPks_
    ) {
        fwd = fwd_;
        tank = tank_;
        delegate = delegate_;
        eph = eph_;
        sink = sink_;
        otherSink = otherSink_;
        ep = ep_;
        params = params_;
        relayer = relayer_;
        overhead = params_.get(RelayerParams.Param.SPONSOR_OVERHEAD_GAS);
        integratorPks = integratorPks_;
        integrators = [vm.addr(integratorPks_[0]), vm.addr(integratorPks_[1])];
        rogue = new RogueSink();
    }

    // ------------------------------------------------------------------ views for the invariant contract

    function stealthCount() external view returns (uint256) {
        return stealths.length;
    }

    function cloneCount() external view returns (uint256) {
        return clones.length;
    }

    function ethCredits(uint256 i) public view returns (uint256 c) {
        (c,,,,) = tank.accounts(integrators[i]);
    }

    // ------------------------------------------------------------------ integrator and relayer actions

    function depositEth(uint256 i, uint256 amt) external {
        _deposit(i % 2, bound(amt, 1, 2 ether));
    }

    /// @dev Refunds an integrator in full and deposits a small amount back, so later sweeps run with credits around
    ///      the actual charge: some below it (NoCredits is right), some between it and maxCharge (must settle).
    function lowCredits(uint256 i, uint256 amt) external {
        i = i % 2;
        _refund(i);
        _deposit(i, bound(amt, 1, 0.02 ether));
    }

    function refund(uint256 i) external {
        _refund(i % 2);
    }

    function _deposit(uint256 i, uint256 amt) internal {
        (,,,, uint64 refundAt) = tank.accounts(integrators[i]);
        if (refundAt != 0) return; // a pending refund would sweep it right back; keep the books simple
        vm.deal(integrators[i], amt);
        vm.prank(integrators[i]);
        tank.depositEth{value: amt}(integrators[i]);
        depositedEth += amt;
    }

    function _refund(uint256 i) internal {
        address a = integrators[i];
        (,,,, uint64 refundAt) = tank.accounts(a);
        if (refundAt == 0) {
            vm.prank(a);
            tank.requestRefund();
        }
        vm.warp(block.timestamp + tank.REFUND_DELAY());
        uint256 before = a.balance;
        uint256 c = ethCredits(i);
        vm.prank(a);
        tank.refund();
        if (a.balance - before != c) stateOnRevertViolations++;
        refundedEth += c;
    }

    function claim() external {
        uint256 owed = tank.owedEth(relayer);
        uint256 before = relayer.balance;
        vm.prank(relayer);
        tank.claim();
        if (relayer.balance - before != owed || tank.owedEth(relayer) != 0) chargeViolations++;
        claimedEth += owed;
    }

    // ------------------------------------------------------------------ the sweep

    struct Sweep {
        uint256 pk;
        address stealth;
        uint256 amount;
        uint256 pre;
        bytes signedParams;
        uint256 cap;
        uint256 gp;
        uint256 maxCharge;
        uint256 who;
        uint256 mode;
    }

    function sweep(uint256 amtSeed, uint256 baseSeed, uint256 tipSeed, uint256 chargeSeed, uint256 who, uint256 mode)
        external
    {
        Sweep memory s;
        s.mode = mode % 5;
        s.who = who % 2;
        s.pk = uint256(keccak256(abi.encode("c181.stealth", keyNonce++))) % (SECP_N - 1) + 1;
        s.stealth = vm.addr(s.pk);
        s.amount = bound(amtSeed, 1, 100_000e18);
        s.pre = uint256(keccak256(abi.encode("c181.pre", s.pk)));
        s.signedParams = abi.encode(s.pre, s.stealth);

        // fresh delegated stealth account holding exactly `amount`
        vm.signAndAttachDelegation(address(delegate), s.pk);
        eph.transfer(s.stealth, s.amount);
        fundedTotal += s.amount;
        stealths.push(s.stealth);
        clones.push(sink.sinkAddress(s.signedParams));

        // basefee and gas price: about a third of the sweeps land above the cap
        uint256 baseFee = bound(baseSeed, 1, 300 gwei);
        vm.fee(baseFee);
        s.cap = block.basefee + TIP_CAP;
        s.gp = bound(tipSeed, baseFee, s.cap + 1 gwei);
        if (tipSeed % 7 == 0) s.gp = s.cap; // the boundary itself, often
        vm.txGasPrice(s.gp);
        // Up to 0.2 ether: most sweeps are charged by the metered formula, some hit maxCharge.
        s.maxCharge = bound(chargeSeed, 1, 0.2 ether);
        lastGp = s.gp;
        lastCap = s.cap;

        _run(s);
    }

    function _run(Sweep memory s) internal {
        StealthForwarder.Withdrawal memory w = StealthForwarder.Withdrawal({
            stealth: s.stealth,
            token: address(eph),
            amount: s.amount,
            recipient: sink.sinkAddress(s.signedParams),
            maxFee: 0,
            nonce: 1,
            notBefore: uint64(block.timestamp),
            deadline: uint64(block.timestamp + 1 days),
            exclusiveRelayer: address(0),
            exclusiveUntil: 0
        });
        bytes32 digest = fwd.hashWithdrawal(w);
        bytes memory sig = _sign(s.pk, digest);
        Sponsor memory sp = Sponsor(integrators[s.who], s.maxCharge, s.cap, 0, uint64(block.timestamp + 1 hours), "");
        sp.signature = _sign(integratorPks[s.who], tank.hashVoucher(sp, digest));

        (IStealthSink route, bytes memory routeParams) = _route(s, w.recipient);
        uint256 rogueCalls0 = rogue.settleCalls();
        StealthForwarder.Pull memory p;
        p.mode = StealthForwarder.Mode.DELEGATE;
        bytes memory data = abi.encodeCall(StealthForwarder.withdrawToSink, (w, sig, p, 0, sp, route, routeParams));

        uint256 credits0 = ethCredits(s.who);
        uint256 owed0 = tank.owedEth(relayer);
        uint256 ep0 = eph.balanceOf(address(ep));

        // Independent observation of what GasTank.settle itself burns for this voucher, so the metered span of the
        // forwarder can be bounded from both sides by what the relayer actually spent.
        uint256 settleGas = _drySettleGas(sp, digest);

        vm.prank(relayer);
        uint256 g0 = gasleft();
        (bool ok, bytes memory ret) = address(fwd).call(data);
        uint256 spent = g0 - gasleft();
        bytes4 sel = _sel(ret);

        // ---- substitution attempts: refused with SinkMismatch whatever the gas price
        if (s.mode == PADDED || s.mode == OTHER_SINK || s.mode == ROGUE_WRONG) {
            if (ok || sel != StealthForwarder.SinkMismatch.selector) bindingViolations++;
            else mismatches++;
            _checkUntouched(s, w.recipient, digest, credits0, owed0, ep0);
            return;
        }

        // ---- honest or lying sink: the gas cap decides first
        if (s.gp > s.cap) {
            if (ok || sel != GasTank.GasPriceAboveCap.selector) {
                capViolations++;
                lastUnexpected = abi.encode(ok, ret, s.gp, s.cap, s.mode);
            } else {
                capRejects++;
            }
            _checkUntouched(s, w.recipient, digest, credits0, owed0, ep0);
            return;
        }
        if (!ok) {
            if (sel == GasTank.NoCredits.selector) {
                // Only a short tank may refuse a sweep at or under the cap. The oracle is the exact charge this very
                // call produces once it can pay: replay the same calldata on a state snapshot with the credits topped
                // up (the forwarder meters before it touches the tank, so the credits cannot change the metered gas)
                // and read the charge. NoCredits is right only if credits0 is below it. Then check the boundary
                // itself on two more replays: credits equal to the charge settle and leave zero, one wei less is
                // NoCredits. The funded replay is also held to the independent metering window, so an inflated
                // metering that turns an affordable sweep into NoCredits fails even though its replay is consistent.
                noCreditRejects++;
                _checkNoCredits(data, sp, digest, s, credits0);
            } else if (sel == GasTank.GasPriceAboveCap.selector) {
                capViolations++;
                lastUnexpected = abi.encode(ok, ret, s.gp, s.cap, s.mode);
            } else {
                unexpectedReverts++;
                lastUnexpected = ret;
            }
            _checkUntouched(s, w.recipient, digest, credits0, owed0, ep0);
            return;
        }

        okSweeps++;
        if (s.gp == s.cap) atCapExact++;
        uint256 charge = tank.owedEth(relayer) - owed0;
        if (credits0 < s.maxCharge) affordableBelowMax++;
        if (credits0 - ethCredits(s.who) != charge) chargeViolations++;
        // Cap ceiling: gp <= cap and metered <= spent + calldata * 16, so charge <= (spent + calldata*16 + overhead)
        // * (basefee + 2 gwei).
        if (charge > (spent + data.length * 16 + overhead) * s.cap) chargeViolations++;
        // Exact formula on an independently observed window: charge = min((metered + overhead) * gp, maxCharge)
        // with metered = span + calldata * 16 and span = spent - settleGas - r, r in [OUTSIDE_MIN, OUTSIDE_MAX].
        // A zero charge, or a metered value short by the calldata term or more, falls below lo.
        (uint256 lo, uint256 hi) = chargeWindow(spent, settleGas, data.length, s.gp, s.maxCharge);
        if (settleGas == 0 || charge < lo || charge > hi) {
            chargeViolations++;
            lastUnexpected = abi.encode(charge, lo, hi, spent, settleGas, data.length, s.gp, s.maxCharge);
        }
        if (charge != s.maxCharge && charge % s.gp != 0) chargeViolations++;
        chargedTotal += charge;
        lastCharge = charge;
        lastSpent = spent;
        lastSettleGas = settleGas;
        lastDataLen = data.length;
        lastMaxCharge = s.maxCharge;

        if (eph.balanceOf(s.stealth) != 0) stateOnRevertViolations++;
        if (fwd.executedAt(digest) == 0) stateOnRevertViolations++;

        if (s.mode == ROGUE_LYING) {
            // The lying sink passed the binding because it named the signed clone. Funds sit at that clone, the
            // rogue could not move them, and the honest sink deposits them under the signed precommitment.
            if (rogue.stealOk() || rogue.settleCalls() != rogueCalls0 + 1) bindingViolations++;
            if (eph.balanceOf(w.recipient) != s.amount) bindingViolations++;
            address[] memory tokens = new address[](1);
            tokens[0] = address(eph);
            sink.settle(s.signedParams, tokens);
            lyingSettled++;
        }
        if (eph.balanceOf(address(ep)) - ep0 != s.amount || ep.notes(s.pre, address(eph)) != s.amount) {
            bindingViolations++;
        }
        if (ep.depositor(s.pre) != w.recipient) bindingViolations++;
        sweptTotal += s.amount;
    }

    /// @dev Replays the reverted NoCredits sweep `data` with the integrator's ETH credits set to `credits` on a state
    ///      snapshot that is rolled back right after. Returns whether it settled, the revert selector and the charge
    ///      moved to the relayer.
    function _replayWithCredits(bytes memory data, uint256 who, uint256 credits)
        internal
        returns (bool ok, bytes4 sel, uint256 charge, uint256 left)
    {
        uint256 snap = vm.snapshotState();
        vm.store(address(tank), keccak256(abi.encode(integrators[who], uint256(1))), bytes32(credits));
        uint256 owed0 = tank.owedEth(relayer);
        vm.prank(relayer);
        bytes memory ret;
        (ok, ret) = address(fwd).call(data);
        sel = _sel(ret);
        charge = tank.owedEth(relayer) - owed0;
        left = ethCredits(who);
        vm.revertToState(snap);
    }

    /// @dev Funded replay of a NoCredits sweep, metered like a live sweep: on one rolled-back snapshot it sets the
    ///      credits, measures the settle cost with a dry run, then times the forwarder call at the relayer.
    function _replayMetered(bytes memory data, Sponsor memory sp, bytes32 digest, uint256 who, uint256 credits)
        internal
        returns (bool ok, bytes4 sel, uint256 charge, uint256 spent, uint256 settleGas)
    {
        uint256 snap = vm.snapshotState();
        vm.store(address(tank), keccak256(abi.encode(integrators[who], uint256(1))), bytes32(credits));
        settleGas = _drySettleGas(sp, digest);
        uint256 owed0 = tank.owedEth(relayer);
        vm.prank(relayer);
        uint256 g0 = gasleft();
        bytes memory ret;
        (ok, ret) = address(fwd).call(data);
        spent = g0 - gasleft();
        sel = _sel(ret);
        charge = tank.owedEth(relayer) - owed0;
        vm.revertToState(snap);
    }

    function _checkNoCredits(bytes memory data, Sponsor memory sp, bytes32 digest, Sweep memory s, uint256 credits0)
        internal
    {
        uint256 who = s.who;
        uint256 maxCharge = s.maxCharge;
        // Credits that cover maxCharge cover any charge, so this replay must settle.
        (bool ok, bytes4 sel, uint256 charge, uint256 spent, uint256 settleGas) =
            _replayMetered(data, sp, digest, who, credits0 + maxCharge);
        if (!ok || charge == 0 || charge > maxCharge) {
            unexpectedReverts++;
            lastUnexpected = abi.encode("replay", ok, sel, charge, maxCharge);
            return;
        }
        lastReplayCharge = charge;
        // The replayed charge is not trusted as is: like a settled sweep it must be the formula on the independently
        // observed metering window, so an inflated (or short) metering fails here and not only on settled sweeps.
        (uint256 lo, uint256 hi) = chargeWindow(spent, settleGas, data.length, s.gp, maxCharge);
        lastReplaySpent = spent;
        lastReplaySettleGas = settleGas;
        lastReplayDataLen = data.length;
        if (settleGas == 0 || charge < lo || charge > hi || (charge != maxCharge && charge % s.gp != 0)) {
            chargeViolations++;
            lastUnexpected = abi.encode("replay window", charge, lo, hi, spent, settleGas, data.length, s.gp);
        }
        if (credits0 >= charge) {
            creditViolations++;
            lastUnexpected = abi.encode(credits0, charge, maxCharge);
        }
        uint256 left;
        (ok, sel, charge, left) = _replayWithCredits(data, who, lastReplayCharge);
        if (!ok || charge != lastReplayCharge || left != 0) {
            creditViolations++;
            lastUnexpected = abi.encode("at charge", ok, sel, charge, lastReplayCharge, left);
        }
        (ok, sel, charge,) = _replayWithCredits(data, who, lastReplayCharge - 1);
        if (ok || sel != GasTank.NoCredits.selector) {
            creditViolations++;
            lastUnexpected = abi.encode("charge - 1", ok, sel, lastReplayCharge);
        }
        boundaryChecks++;
    }

    /// @notice Bounds on a correct charge for a sweep that spent `spent` gas at the relayer, given the measured
    ///         settle cost: lo and hi are min((metered + overhead) * gp, maxCharge) at the two ends of the window.
    function chargeWindow(uint256 spent, uint256 settleGas, uint256 dataLen, uint256 gp, uint256 maxCharge)
        public
        view
        returns (uint256 lo, uint256 hi)
    {
        int256 base = int256(spent) - int256(settleGas);
        int256 spanLo = base - OUTSIDE_MAX;
        int256 spanHi = base - OUTSIDE_MIN;
        if (spanLo < 0) spanLo = 0;
        if (spanHi > int256(spent)) spanHi = int256(spent);
        lo = (uint256(spanLo) + dataLen * 16 + overhead) * gp;
        hi = (uint256(spanHi) + dataLen * 16 + overhead) * gp;
        if (lo > maxCharge) lo = maxCharge;
        if (hi > maxCharge) hi = maxCharge;
    }

    /// @dev Gas GasTank.settle burns for this voucher, measured as the forwarder with gasUsed 0 on a state snapshot
    ///      that is rolled back right after. 0 if the dry run reverts (the real sweep then cannot settle either: a
    ///      zero gasUsed asks for the smallest charge).
    function _drySettleGas(Sponsor memory sp, bytes32 digest) internal returns (uint256 g) {
        uint256 snap = vm.snapshotState();
        vm.prank(address(fwd));
        uint256 g0 = gasleft();
        (bool ok,) = address(tank).call(abi.encodeCall(GasTank.settle, (sp, digest, relayer, 0)));
        g = ok ? g0 - gasleft() : 0;
        vm.revertToState(snap);
    }

    function _route(Sweep memory s, address signedClone)
        internal
        returns (IStealthSink route, bytes memory routeParams)
    {
        routeParams = s.signedParams;
        route = IStealthSink(address(sink));
        if (s.mode == PADDED) {
            routeParams = bytes.concat(s.signedParams, new bytes(1 + s.pk % 64));
        } else if (s.mode == OTHER_SINK) {
            route = IStealthSink(address(otherSink));
        } else if (s.mode == ROGUE_WRONG || s.mode == ROGUE_LYING) {
            address claimed = s.mode == ROGUE_LYING ? signedClone : address(uint160(uint256(keccak256(abi.encode(s.pk)))));
            rogue.set(claimed, address(eph));
            rogue.setVictim(s.stealth);
            route = IStealthSink(address(rogue));
        }
    }

    function _checkUntouched(
        Sweep memory s,
        address signedClone,
        bytes32 digest,
        uint256 credits0,
        uint256 owed0,
        uint256 ep0
    ) internal {
        if (
            eph.balanceOf(s.stealth) != s.amount || eph.balanceOf(signedClone) != 0 || fwd.executedAt(digest) != 0
                || ethCredits(s.who) != credits0 || tank.owedEth(relayer) != owed0 || eph.balanceOf(address(ep)) != ep0
        ) stateOnRevertViolations++;
    }

    // ------------------------------------------------------------------ zero stuck ETH and stray pulls

    /// @dev Tries to park ETH where nobody could get it back: the forwarder, the delegate and a delegated stealth.
    function pokeEth(uint256 target, uint256 v) external {
        v = bound(v, 1, 1 ether);
        address to;
        uint256 t = target % 3;
        if (t == 0) to = address(fwd);
        else if (t == 1) to = address(delegate);
        else if (stealths.length != 0) to = stealths[target % stealths.length];
        else to = address(delegate);
        vm.deal(address(this), v);
        (bool ok,) = to.call{value: v}("");
        if (ok) ethAcceptViolations++;
    }

    /// @dev Anyone but the forwarder calling pull() on a delegated stealth must be refused with OnlyForwarder, and
    ///      the stealth balance must not move. On a funded stealth the pull asks for the whole balance, so only the
    ///      authorization check can stop it.
    ///      Callers come from a fixed set of real actors: pranking as an arbitrary address under isolate mode bumps
    ///      its nonce, and if that address is a not yet deployed clone the later CREATE2 collides (a harness artifact,
    ///      no key exists for a CREATE2 address).
    function strayPull(uint256 i, uint256 who, address to) external {
        if (stealths.length == 0) return;
        address st = stealths[i % stealths.length];
        address[5] memory callers = [relayer, integrators[0], integrators[1], st, address(0xBAD)];
        address caller = callers[who % 5];
        uint256 bal = eph.balanceOf(st);
        vm.prank(caller);
        (bool ok, bytes memory ret) =
            st.call(abi.encodeCall(StealthDelegate.pull, (address(eph), to, bal == 0 ? 1 : bal)));
        if (ok || _sel(ret) != StealthDelegate.OnlyForwarder.selector || eph.balanceOf(st) != bal) {
            strayPullViolations++;
        }
        if (bal != 0) strayPullsFunded++;
    }

    function warp(uint256 secs) external {
        vm.warp(block.timestamp + bound(secs, 1, 3 days));
    }

    // ------------------------------------------------------------------ helpers

    function _sign(uint256 pk, bytes32 digest) internal pure returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, digest);
        return abi.encodePacked(r, s, v);
    }

    function _sel(bytes memory ret) internal pure returns (bytes4 sel) {
        if (ret.length < 4) return bytes4(0);
        assembly {
            sel := mload(add(ret, 32))
        }
    }
}

/// @notice C-181. Stateful invariants for GasTank and StealthDelegate on the sponsored withdrawToSink path:
///   1. fee cap: no sweep is ever charged at a gas price above basefee + 2 gwei, a sweep above it always reverts
///      GasPriceAboveCap, and every charge is min((metered + overhead) * gasprice, maxCharge) with the metered span
///      bounded from both sides by what the relayer spent minus an independently measured settle cost, so a zero or
///      short metering fails and no charge exceeds (gas + overhead) * (basefee + 2 gwei). NoCredits is accepted only
///      when the credits are below the exact charge of that same call, measured by replaying it with the credits
///      topped up, and every NoCredits sweep also replays its boundary: credits equal to the charge settle to zero,
///      one wei less is NoCredits
///   2. IStealthSink binding: padded params, another honest sink and a rogue sink that names another address are all
///      refused with SinkMismatch and move nothing; a rogue sink that names the signed clone cannot take the funds,
///      which reach the entrypoint under the signed precommitment and from the signed clone only
///   3. zero stuck ETH: the tank holds exactly integrator credits plus relayer claims, the forwarder, the delegate,
///      the sinks, every clone and every stealth hold no ETH, the forwarder, the delegate and every delegated stealth
///      reject a plain ETH send (pokeEth probes only those three), and after the run every integrator refund and the
///      relayer claim leave the tank at exactly zero. A deployed PrivacyPoolsSink clone does accept ETH by design
///      (PPForwarder.receive); test_cloneEthRecoverable checks that its recovery address can take such ETH back
/// @author Sirius (@siriusthemaster)
/// forge-config: default.invariant.runs = 256
/// forge-config: default.invariant.depth = 64
/// forge-config: default.invariant.fail-on-revert = true
contract GasCapDelegateSinkInvariant is Base {
    GasCapDelegateSinkHandler h;
    MockPPEntrypoint ep;
    PrivacyPoolsSink sink;
    PrivacyPoolsSink otherSink;
    uint256 constant INTEGRATOR2_PK = 0xD00E;

    function setUp() public override {
        super.setUp();
        _goLiveEth();
        _register(relayer);
        ep = new MockPPEntrypoint();
        sink = new PrivacyPoolsSink(address(ep));
        otherSink = new PrivacyPoolsSink(address(ep));
        h = new GasCapDelegateSinkHandler(
            fwd, tank, delegate, eph, sink, otherSink, ep, params, relayer, [integratorPk, INTEGRATOR2_PK]
        );
        vm.prank(launcher);
        eph.transfer(address(h), 100_000_000e18);
        // Both integrators start with credits so most sweeps under the cap settle.
        vm.deal(integrator, 5 ether);
        vm.prank(integrator);
        tank.depositEth{value: 5 ether}(integrator);
        address integrator2 = vm.addr(INTEGRATOR2_PK);
        vm.deal(integrator2, 5 ether);
        vm.prank(integrator2);
        tank.depositEth{value: 5 ether}(integrator2);

        targetContract(address(h));
        // Fixed senders keep the fuzzer from sending as addresses the handler later deploys to or delegates.
        targetSender(address(0x5E4D01));
        targetSender(address(0x5E4D02));
        bytes4[] memory sel = new bytes4[](9);
        sel[0] = GasCapDelegateSinkHandler.sweep.selector;
        sel[1] = GasCapDelegateSinkHandler.sweep.selector; // weighted: sweeps are the point
        sel[2] = GasCapDelegateSinkHandler.depositEth.selector;
        sel[3] = GasCapDelegateSinkHandler.refund.selector;
        sel[4] = GasCapDelegateSinkHandler.claim.selector;
        sel[5] = GasCapDelegateSinkHandler.pokeEth.selector;
        sel[6] = GasCapDelegateSinkHandler.strayPull.selector;
        sel[7] = GasCapDelegateSinkHandler.warp.selector;
        sel[8] = GasCapDelegateSinkHandler.lowCredits.selector;
        targetSelector(FuzzSelector(address(h), sel));
    }

    // ------------------------------------------------------------------ 1. fee cap

    function invariant_gasCapHeld() public {
        assertEq(h.capViolations(), 0, "sweep accepted above basefee + 2 gwei or rejected with the wrong error");
        if (h.unexpectedReverts() + h.capViolations() + h.chargeViolations() + h.creditViolations() != 0) {
            emit log_bytes(h.lastUnexpected());
        }
        assertEq(h.chargeViolations(), 0, "charge broke min((metered + overhead) * gasprice, maxCharge) or the cap");
        assertEq(h.creditViolations(), 0, "NoCredits although the credits covered any possible charge");
        assertEq(h.unexpectedReverts(), 0, "sweep under the cap with enough credits reverted");
    }

    // ------------------------------------------------------------------ 2. sink binding

    function invariant_sinkBindingHeld() public view {
        assertEq(h.bindingViolations(), 0, "a substituted sink was accepted or moved funds");
        assertFalse(h.rogue().stealOk(), "rogue sink took tokens");
        assertEq(eph.balanceOf(address(h.rogue())), 0, "rogue sink holds tokens");
        assertEq(h.strayPullViolations(), 0, "pull() ran for a caller other than the forwarder");
    }

    /// @notice Every EPH unit sent to a stealth is either still at that stealth (its sweep reverted) or at the
    ///         entrypoint (its sweep went through). None sits at a clone, a sink, the forwarder or a rogue.
    function invariant_tokensConserved() public view {
        uint256 atStealths;
        for (uint256 i = 0; i < h.stealthCount(); i++) {
            atStealths += eph.balanceOf(h.stealths(i));
        }
        for (uint256 i = 0; i < h.cloneCount(); i++) {
            assertEq(eph.balanceOf(h.clones(i)), 0, "clone holds tokens");
        }
        assertEq(eph.balanceOf(address(ep)), h.sweptTotal(), "entrypoint total != successful sweeps");
        assertEq(atStealths + h.sweptTotal(), h.fundedTotal(), "EPH conservation");
        assertEq(eph.balanceOf(address(fwd)), 0);
        assertEq(eph.balanceOf(address(delegate)), 0);
        assertEq(eph.balanceOf(address(sink)), 0);
        assertEq(eph.balanceOf(address(otherSink)), 0);
        assertEq(h.stateOnRevertViolations(), 0, "a reverted sweep or a refund moved something");
    }

    // ------------------------------------------------------------------ 3. zero stuck ETH

    function invariant_tankEthExact() public view {
        uint256 owed = tank.owedEth(relayer);
        assertEq(address(tank).balance, h.ethCredits(0) + h.ethCredits(1) + owed, "tank ETH != credits + claims");
        assertEq(
            address(tank).balance,
            10 ether + h.depositedEth() - h.refundedEth() - h.claimedEth(),
            "tank ETH != deposits - refunds - claims"
        );
        assertEq(owed + h.claimedEth(), h.chargedTotal(), "relayer claims != sum of charges");
    }

    function invariant_noEthElsewhere() public view {
        assertEq(address(fwd).balance, 0, "forwarder holds ETH");
        assertEq(address(delegate).balance, 0, "delegate holds ETH");
        assertEq(address(sink).balance, 0, "sink holds ETH");
        assertEq(address(otherSink).balance, 0, "other sink holds ETH");
        assertEq(address(ep).balance, 0, "entrypoint holds ETH");
        for (uint256 i = 0; i < h.stealthCount(); i++) {
            assertEq(h.stealths(i).balance, 0, "stealth holds ETH");
        }
        for (uint256 i = 0; i < h.cloneCount(); i++) {
            assertEq(h.clones(i).balance, 0, "clone holds ETH");
        }
        assertEq(h.ethAcceptViolations(), 0, "forwarder, delegate or a delegated stealth accepted ETH");
    }

    /// @notice After any sequence, both integrators can take back their credits and the relayer its claim, and the tank
    ///         is then empty: no ETH is ever stuck in it.
    function afterInvariant() public {
        for (uint256 i = 0; i < 2; i++) {
            h.refund(i);
        }
        h.claim();
        assertEq(address(tank).balance, 0, "ETH stuck in the tank after full drain");
        assertEq(h.stateOnRevertViolations(), 0);
        assertEq(h.chargeViolations(), 0);
        assertEq(h.creditViolations(), 0);
    }

    /// @dev Concrete walk through every handler path so a broken harness fails even if the fuzzer misses one.
    function test_handlerPathsSmoke() public {
        for (uint256 mode = 0; mode < 5; mode++) {
            // at the cap, enough credits: honest and lying settle, the three substitutions are refused
            h.sweep(1_000e18 + mode, 30 gwei, 0, 0.01 ether, mode, mode);
        }
        assertEq(h.mismatches(), 3);
        assertEq(h.okSweeps(), 2);
        assertEq(h.lyingSettled(), 1);
        // exactly one wei over the cap (cap + 1 is inside the bound range and not a multiple of 7): refused
        h.sweep(5e18, 30 gwei, 32 gwei + 1, 0.01 ether, 0, 0);
        assertEq(h.lastCap(), 32 gwei);
        assertEq(h.lastGp(), 32 gwei + 1);
        assertEq(h.capRejects(), 1);
        assertEq(h.okSweeps(), 2);

        // credits below maxCharge but above the actual charge: must settle (0.005 ETH credits, maxCharge 0.01 ETH,
        // gas price 3 gwei, so the charge is about 0.0015 ETH)
        h.lowCredits(0, 0.005 ether);
        assertEq(h.ethCredits(0), 0.005 ether);
        h.sweep(2e18, 1 gwei, 7, 0.01 ether, 0, 0);
        assertEq(h.lastGp(), 3 gwei);
        assertEq(h.okSweeps(), 3);
        assertEq(h.affordableBelowMax(), 1);
        assertLt(h.lastCharge(), 0.005 ether);
        assertEq(h.ethCredits(0), 0.005 ether - h.lastCharge());
        // credits below the actual charge: NoCredits, nothing moves
        h.lowCredits(1, 1);
        h.sweep(2e18, 1 gwei, 7, 0.01 ether, 1, 0);
        assertEq(h.noCreditRejects(), 1);
        assertEq(h.okSweeps(), 3);
        // the exact charge of that call was replayed: above the 1 wei of credits, and its boundary held
        assertEq(h.boundaryChecks(), 1);
        assertGt(h.lastReplayCharge(), 1);
        assertEq(h.creditViolations(), 0);
        assertEq(h.unexpectedReverts(), 0);

        h.depositEth(0, 1 ether);
        h.pokeEth(0, 1);
        h.pokeEth(1, 1);
        h.pokeEth(2, 1);
        // stealth 1 was the padded substitution: its sweep was refused, so it still holds its tokens and a stray
        // pull asks for all of them; only OnlyForwarder can stop it
        uint256 bal1 = eph.balanceOf(h.stealths(1));
        assertEq(bal1, 1_000e18 + 1);
        h.strayPull(1, 4, address(0xBAD));
        h.strayPull(1, 3, address(0xBAD));
        h.strayPull(1, 0, address(0xBAD));
        assertEq(h.strayPullsFunded(), 3);
        assertEq(h.strayPullViolations(), 0);
        assertEq(eph.balanceOf(h.stealths(1)), bal1);
        assertEq(eph.balanceOf(address(0xBAD)), 0);
        h.claim();
        h.warp(1 hours);
        invariant_gasCapHeld();
        invariant_sinkBindingHeld();
        invariant_tokensConserved();
        invariant_tankEthExact();
        invariant_noEthElsewhere();
        afterInvariant();
    }

    /// @dev Regression for the metering check: on a real uncapped sweep, the observed charge sits inside the window,
    ///      and the charges a broken forwarder would produce (no metering at all, the calldata term dropped, the
    ///      calldata term counted twice, or a metered span short by 20k gas) all fall outside it.
    function test_meteringWindowRejectsShortMetering() public {
        h.sweep(1_000e18, 10 gwei, 7, 0.2 ether, 0, 0); // honest, gp = cap = 12 gwei, maxCharge far above the charge
        assertEq(h.okSweeps(), 1);
        uint256 gp = h.lastGp();
        uint256 charge = h.lastCharge();
        assertLt(charge, h.lastMaxCharge(), "sweep was capped, pick a larger maxCharge");
        (uint256 lo, uint256 hi) =
            h.chargeWindow(h.lastSpent(), h.lastSettleGas(), h.lastDataLen(), gp, h.lastMaxCharge());
        assertGe(charge, lo);
        assertLe(charge, hi);
        uint256 calldataCharge = h.lastDataLen() * 16 * gp;
        assertGt(calldataCharge, 20_000 * gp);
        // gasUsed = 0 still pays the overhead, so that is the charge a forwarder that meters nothing produces
        uint256 zeroMetered = params.get(RelayerParams.Param.SPONSOR_OVERHEAD_GAS) * gp;
        if (zeroMetered > h.lastMaxCharge()) zeroMetered = h.lastMaxCharge();
        assertLt(zeroMetered, lo, "zero metering");
        assertLt(charge - calldataCharge, lo, "calldata term dropped");
        assertGt(charge + calldataCharge, hi, "calldata term counted twice");
        assertLt(charge - 20_000 * gp, lo, "metered span short by 20k gas");
        assertEq(h.chargeViolations(), 0);
    }

    /// @dev Regression for the NoCredits oracle: credits a few wei below and at the exact charge. The handler replays
    ///      every NoCredits sweep at credits == charge (must settle to zero) and charge - 1 (must be NoCredits), so a
    ///      tank that refused an affordable sweep, or charged a different amount on the replay, fails here.
    function test_noCreditsBoundaryIsExactCharge() public {
        for (uint256 k = 0; k < 4; k++) {
            h.lowCredits(0, 1 + k * 1e9);
            h.sweep(2e18 + k, 1 gwei, 7, 0.01 ether, 0, 0);
        }
        assertEq(h.noCreditRejects(), 4);
        assertEq(h.boundaryChecks(), 4);
        assertEq(h.okSweeps(), 0);
        assertGt(h.lastReplayCharge(), 3e9 + 1);
        assertLt(h.lastReplayCharge(), 0.01 ether);
        assertEq(h.creditViolations(), 0);
        assertEq(h.unexpectedReverts(), 0);
        assertEq(h.stateOnRevertViolations(), 0);
        // The last funded replay sat inside the independent metering window, and a charge inflated by the calldata
        // term or by 20k gas (enough to turn an affordable sweep into NoCredits) would not.
        uint256 gp = 3 gwei;
        (uint256 lo, uint256 hi) =
            h.chargeWindow(h.lastReplaySpent(), h.lastReplaySettleGas(), h.lastReplayDataLen(), gp, 0.01 ether);
        assertGt(h.lastReplaySettleGas(), 0);
        assertGe(h.lastReplayCharge(), lo);
        assertLe(h.lastReplayCharge(), hi);
        assertGt(h.lastReplayCharge() + h.lastReplayDataLen() * 16 * gp, hi, "calldata term counted twice");
        assertGt(h.lastReplayCharge() + 20_000 * gp, hi, "metering inflated by 20k gas");
        assertEq(h.chargeViolations(), 0);
    }

    /// @dev A deployed PrivacyPoolsSink clone accepts ETH (PPForwarder.receive), so the zero stuck ETH claim does not
    ///      cover it by rejection. This checks the other half: only the clone's recovery address can pull that ETH,
    ///      and it gets all of it.
    function test_cloneEthRecoverable() public {
        address recovery = address(0x7EC0);
        bytes memory p = abi.encode(uint256(keccak256("c181.clone.eth")), recovery);
        address clone = sink.deploy(p);
        assertEq(clone, sink.sinkAddress(p));
        vm.deal(address(this), 1 ether);
        (bool ok,) = clone.call{value: 1 ether}("");
        assertTrue(ok, "clone accepts ETH by design");
        assertEq(clone.balance, 1 ether);

        vm.prank(relayer);
        vm.expectRevert(PPForwarder.OnlyRecovery.selector);
        PPForwarder(payable(clone)).refund(address(0));

        vm.prank(recovery);
        PPForwarder(payable(clone)).refund(address(0));
        assertEq(clone.balance, 0, "ETH stuck in the clone");
        assertEq(recovery.balance, 1 ether);
    }
}
