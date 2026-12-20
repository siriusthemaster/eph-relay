// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {Base} from "../Base.t.sol";
import {StealthForwarder, Sponsor} from "../../src/StealthForwarder.sol";
import {StealthDelegate} from "../../src/StealthDelegate.sol";
import {GasTank} from "../../src/GasTank.sol";
import {RelayerParams} from "../../src/RelayerParams.sol";
import {IStealthSink} from "../../src/sinks/IStealthSink.sol";
import {PrivacyPoolsSink} from "../../src/sinks/PrivacyPoolsSink.sol";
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
    uint256 public chargeViolations; // charge above min((metered + overhead) * cap, maxCharge) or not the formula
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
        i = i % 2;
        amt = bound(amt, 1, 2 ether);
        (,,,, uint64 refundAt) = tank.accounts(integrators[i]);
        if (refundAt != 0) return; // a pending refund would sweep it right back; keep the books simple
        vm.deal(integrators[i], amt);
        vm.prank(integrators[i]);
        tank.depositEth{value: amt}(integrators[i]);
        depositedEth += amt;
    }

    function refund(uint256 i) external {
        i = i % 2;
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
        s.maxCharge = bound(chargeSeed, 1, 0.05 ether);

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
            // Only a short tank may refuse a sweep at or under the cap.
            if (sel != GasTank.NoCredits.selector || credits0 >= s.maxCharge) {
                if (sel == GasTank.GasPriceAboveCap.selector) {
                    capViolations++;
                    lastUnexpected = abi.encode(ok, ret, s.gp, s.cap, s.mode);
                } else {
                    unexpectedReverts++;
                    lastUnexpected = ret;
                }
            }
            _checkUntouched(s, w.recipient, digest, credits0, owed0, ep0);
            return;
        }

        okSweeps++;
        if (s.gp == s.cap) atCapExact++;
        uint256 charge = tank.owedEth(relayer) - owed0;
        if (credits0 - ethCredits(s.who) != charge) chargeViolations++;
        // charge = min(metered * gp, maxCharge), metered <= spent + calldata * 16 + overhead, gp <= cap
        uint256 ceiling = (spent + data.length * 16 + overhead) * s.cap;
        if (charge > s.maxCharge || charge > ceiling) chargeViolations++;
        if (charge != s.maxCharge && charge % s.gp != 0) chargeViolations++;
        chargedTotal += charge;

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

    /// @dev Anyone but the forwarder calling pull() on a delegated stealth with a balance must be refused.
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
        (bool ok,) = st.call(abi.encodeCall(StealthDelegate.pull, (address(eph), to, bal == 0 ? 1 : bal)));
        if (ok) strayPullViolations++;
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
///      GasPriceAboveCap, and every charge is min(metered * gasprice, maxCharge) with metered gas bounded by what the
///      relayer actually spent, so no charge exceeds (gas + overhead) * (basefee + 2 gwei)
///   2. IStealthSink binding: padded params, another honest sink and a rogue sink that names another address are all
///      refused with SinkMismatch and move nothing; a rogue sink that names the signed clone cannot take the funds,
///      which reach the entrypoint under the signed precommitment and from the signed clone only
///   3. zero stuck ETH: the tank holds exactly integrator credits plus relayer claims, the forwarder, the delegate,
///      the sinks, every clone and every stealth hold no ETH, nothing accepts a plain ETH send, and after the run
///      every integrator refund and the relayer claim leave the tank at exactly zero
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
        bytes4[] memory sel = new bytes4[](8);
        sel[0] = GasCapDelegateSinkHandler.sweep.selector;
        sel[1] = GasCapDelegateSinkHandler.sweep.selector; // weighted: sweeps are the point
        sel[2] = GasCapDelegateSinkHandler.depositEth.selector;
        sel[3] = GasCapDelegateSinkHandler.refund.selector;
        sel[4] = GasCapDelegateSinkHandler.claim.selector;
        sel[5] = GasCapDelegateSinkHandler.pokeEth.selector;
        sel[6] = GasCapDelegateSinkHandler.strayPull.selector;
        sel[7] = GasCapDelegateSinkHandler.warp.selector;
        targetSelector(FuzzSelector(address(h), sel));
    }

    // ------------------------------------------------------------------ 1. fee cap

    function invariant_gasCapHeld() public {
        assertEq(h.capViolations(), 0, "sweep accepted above basefee + 2 gwei or rejected with the wrong error");
        assertEq(h.chargeViolations(), 0, "charge broke min(metered * gasprice, maxCharge) or the cap ceiling");
        if (h.unexpectedReverts() != 0 || h.capViolations() != 0) emit log_bytes(h.lastUnexpected());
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
        // one wei over the cap: refused, nothing moves
        h.sweep(5e18, 30 gwei, type(uint256).max, 0.01 ether, 0, 0);
        assertEq(h.capRejects() + h.okSweeps(), 3);
        h.depositEth(0, 1 ether);
        h.pokeEth(0, 1);
        h.pokeEth(1, 1);
        h.pokeEth(2, 1);
        h.strayPull(0, 4, address(0xBAD));
        h.strayPull(0, 3, address(0xBAD));
        h.claim();
        h.warp(1 hours);
        invariant_gasCapHeld();
        invariant_sinkBindingHeld();
        invariant_tokensConserved();
        invariant_tankEthExact();
        invariant_noEthElsewhere();
        afterInvariant();
    }
}
