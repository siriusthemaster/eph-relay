// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {Base} from "../Base.t.sol";
import {StealthForwarder, Sponsor, IRegistryView, IGasTank} from "../../src/StealthForwarder.sol";
import {StealthDelegate} from "../../src/StealthDelegate.sol";
import {GasTank} from "../../src/GasTank.sol";
import {RelayerParams} from "../../src/RelayerParams.sol";
import {ISignatureTransfer} from "../../src/interfaces/IExternal.sol";
import {PlainToken} from "../mocks/Mocks.sol";

/// @title SweepV21Handler
/// @notice C-216. Drives the eph-relay v2.1 gasless stealth sweep (DELEGATE pull through an EIP-7702 delegation)
///         against the real StealthForwarder, StealthDelegate, GasTank, RelayerRegistry and RelayerParams.
///         Every action records what it saw in ghost counters; the invariant contract checks them, because a
///         failing assert inside a handler call would only be discarded as a revert.
/// @author Sirius (@siriusthemaster)
contract SweepV21Handler is Test {
    StealthForwarder public immutable fwd;
    StealthForwarder public immutable fwd2; // second v2.1 instance, other EIP-712 domain
    StealthDelegate public immutable delegate; // the pinned delegate (bound to fwd)
    StealthDelegate public immutable foreignDelegate; // same code, bound to fwd2
    GasTank public immutable tank;
    RelayerParams public immutable params;
    PlainToken public immutable token;
    address public immutable integrator;
    uint256 internal immutable integratorPk;
    address public immutable recipient;
    address[2] public relayers; // [0] registered and active, [1] never registered

    uint256 public constant N = 4;
    uint256[N] internal pks;
    address[N] public stealths;

    /// @dev Code classes a stealth account can be in. Only PINNED is 0xef0100 || pinned delegate.
    enum CodeClass {
        PINNED, // 0xef0100 || delegate (bound to fwd)
        FOREIGN, // 0xef0100 || foreignDelegate (bound to fwd2)
        DANGLING, // 0xef0100 || an address without code
        NONE // plain EOA, no code
    }

    bytes32 public immutable PIN; // keccak256(0xef0100 || delegate), the pinned code hash
    address internal constant DANGLING_TARGET = address(0xDA9611);

    struct Done {
        StealthForwarder.Withdrawal w;
        bytes sig;
        bytes32 digest;
        address by;
    }

    Done[] internal done;

    // ghosts: settlement
    uint256 public ghostNet; // sum of amount - fee over successful sweeps
    mapping(address => uint256) public ghostFeeTo; // fees per relayer
    uint256 public ghostFees;
    uint256 public ghostSweeps;
    uint256 public ghostSponsoredSweeps;
    // ghosts: violations (all must stay 0)
    uint256 public feeCapViolations; // success with fee above maxFee or MAX_FEE_BPS
    uint256 public sponsoredFeeViolations; // sponsored success with fee != 0
    uint256 public chargeViolations; // sponsored charge above maxChargeWei, outside the metered bound, or mismatched
    uint256 public unpinnedSuccess; // DELEGATE sweep succeeded while the stealth code hash was not PIN
    uint256 public pinnedHonestFailed; // an honest, in-cap, unsponsored pinned sweep reverted (non-vacuity)
    uint256 public replayOk; // a replay of an executed withdrawal succeeded
    uint256 public replayWrongError; // a replay reverted with anything but AlreadyExecuted
    uint256 public crossDomainOk; // fwd2 accepted a signature made for fwd
    uint256 public crossDomainWrongError;
    uint256 public voucherReplayOk; // a voucher signed for another withdrawal was accepted
    uint256 public voucherReplayMoved; // a refused voucher replay still moved tokens or credits
    uint256 public recordMismatch; // executions[digest] does not match the recorded sweep
    // counters for coverage reporting
    uint256 public replays;
    uint256 public crossDomainTries;
    uint256 public voucherReplays;
    uint256 public unpinnedTries;

    uint256 internal nonceSeq;

    constructor(
        StealthForwarder fwd_,
        StealthForwarder fwd2_,
        StealthDelegate delegate_,
        StealthDelegate foreign_,
        GasTank tank_,
        RelayerParams params_,
        PlainToken token_,
        address integrator_,
        uint256 integratorPk_,
        address recipient_,
        address[2] memory relayers_
    ) {
        fwd = fwd_;
        fwd2 = fwd2_;
        delegate = delegate_;
        foreignDelegate = foreign_;
        tank = tank_;
        params = params_;
        token = token_;
        integrator = integrator_;
        integratorPk = integratorPk_;
        recipient = recipient_;
        relayers = relayers_;
        PIN = keccak256(abi.encodePacked(hex"ef0100", address(delegate_)));
        for (uint256 i = 0; i < N; i++) {
            pks[i] = uint256(keccak256(abi.encode("c216.stealth", i))) % (2 ** 160) + 1;
            stealths[i] = vm.addr(pks[i]);
            _setCode(i, CodeClass(i % 4));
        }
    }

    // ------------------------------------------------------------------ helpers

    function _setCode(uint256 i, CodeClass c) internal {
        address s = stealths[i];
        if (c == CodeClass.PINNED) vm.etch(s, abi.encodePacked(hex"ef0100", address(delegate)));
        else if (c == CodeClass.FOREIGN) vm.etch(s, abi.encodePacked(hex"ef0100", address(foreignDelegate)));
        else if (c == CodeClass.DANGLING) vm.etch(s, abi.encodePacked(hex"ef0100", DANGLING_TARGET));
        else vm.etch(s, "");
    }

    function _sign(uint256 pk, bytes32 digest) internal pure returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, digest);
        return abi.encodePacked(r, s, v);
    }

    function _selector(bytes memory ret) internal pure returns (bytes4 sel) {
        if (ret.length < 4) return bytes4(0);
        assembly {
            sel := mload(add(ret, 32))
        }
    }

    function _withdrawal(address s, uint256 amount, uint256 maxFee) internal returns (StealthForwarder.Withdrawal memory w) {
        w = StealthForwarder.Withdrawal({
            stealth: s,
            token: address(token),
            amount: amount,
            recipient: recipient,
            maxFee: maxFee,
            nonce: ++nonceSeq,
            notBefore: uint64(vm.getBlockTimestamp()),
            deadline: uint64(vm.getBlockTimestamp() + 1 days),
            exclusiveRelayer: address(0),
            exclusiveUntil: 0
        });
    }

    function _voucher(bytes32 digest, uint256 maxCharge, uint256 maxGp) internal view returns (Sponsor memory sp) {
        sp = Sponsor(integrator, maxCharge, maxGp, 0, uint64(vm.getBlockTimestamp() + 1 hours), "");
        sp.signature = _sign(integratorPk, tank.hashVoucher(sp, digest));
    }

    function _ethCredits() internal view returns (uint256 c) {
        (c,,,,) = tank.accounts(integrator);
    }

    function _withinCap(uint256 amount, uint256 maxFee, uint256 fee) internal view returns (bool) {
        return fee <= maxFee && fee * 10_000 <= amount * params.get(RelayerParams.Param.MAX_FEE_BPS);
    }

    // ------------------------------------------------------------------ actions

    /// @notice One unsponsored sweep with a fresh nonce. The fee is often in cap and sometimes above it.
    function sweep(uint256 actorSeed, uint256 amountSeed, uint256 maxFeeSeed, uint256 feeSeed, uint256 relayerSeed) external {
        uint256 i = actorSeed % N;
        address s = stealths[i];
        uint256 bal = token.balanceOf(s);
        uint256 amount = bound(amountSeed, 1, bal + 10);
        uint256 maxFee = bound(maxFeeSeed, 0, amount / 10);
        uint256 fee = feeSeed % 8 == 0 ? bound(feeSeed, 0, amount) : bound(feeSeed, 0, maxFee);
        address by = relayers[relayerSeed % 2];

        StealthForwarder.Withdrawal memory w = _withdrawal(s, amount, maxFee);
        bytes32 digest = fwd.hashWithdrawal(w);
        bytes memory sig = _sign(pks[i], digest);
        bytes32 codeHash = s.codehash;
        bool pinned = codeHash == PIN;
        if (!pinned) unpinnedTries++;
        StealthForwarder.Pull memory p;
        p.mode = StealthForwarder.Mode.DELEGATE;
        Sponsor memory none;

        uint256 recBefore = token.balanceOf(recipient);
        uint256 byBefore = token.balanceOf(by);
        vm.prank(by);
        try fwd.withdraw(w, sig, p, fee, none) returns (bytes32 d) {
            _recordSuccess(w, sig, d, by, fee, pinned);
            if (token.balanceOf(recipient) != recBefore + amount - fee) recordMismatch++;
            if (token.balanceOf(by) != byBefore + fee) recordMismatch++;
        } catch {
            if (pinned && amount <= bal && _withinCap(amount, maxFee, fee)) pinnedHonestFailed++;
        }
    }

    /// @notice One sponsored sweep (fee must be 0) paid from the integrator's ETH credits at a chosen gas price.
    function sponsoredSweep(uint256 actorSeed, uint256 amountSeed, uint256 feeSeed, uint256 relayerSeed, uint256 gpSeed, uint256 capSeed)
        external
    {
        uint256 i = actorSeed % N;
        address s = stealths[i];
        uint256 bal = token.balanceOf(s);
        if (bal == 0) return;
        uint256 amount = bound(amountSeed, 1, bal);
        uint256 fee = feeSeed % 4 == 0 ? bound(feeSeed, 1, amount / 10 + 1) : 0;
        address by = relayers[relayerSeed % 2];
        uint256 gp = bound(gpSeed, 1 gwei, 50 gwei);
        uint256 maxCharge = bound(capSeed, 1, 0.01 ether);
        vm.txGasPrice(gp);

        StealthForwarder.Withdrawal memory w = _withdrawal(s, amount, amount / 10);
        bytes32 digest = fwd.hashWithdrawal(w);
        bytes memory sig = _sign(pks[i], digest);
        bool pinned = s.codehash == PIN;
        if (!pinned) unpinnedTries++;
        StealthForwarder.Pull memory p;
        p.mode = StealthForwarder.Mode.DELEGATE;
        Sponsor memory sp = _voucher(digest, maxCharge, 50 gwei);

        uint256 credits0 = _ethCredits();
        uint256 owed0 = tank.owedEth(by);
        bytes memory cd = abi.encodeCall(StealthForwarder.withdraw, (w, sig, p, fee, sp));
        vm.prank(by);
        uint256 g0 = gasleft();
        (bool ok, bytes memory ret) = address(fwd).call(cd);
        uint256 outer = g0 - gasleft();
        if (!ok) return;
        bytes32 d = abi.decode(ret, (bytes32));
        _recordSuccess(w, sig, d, by, fee, pinned);
        ghostSponsoredSweeps++;
        if (fee != 0) sponsoredFeeViolations++;
        uint256 charge = credits0 - _ethCredits();
        uint256 overhead = params.get(RelayerParams.Param.SPONSOR_OVERHEAD_GAS);
        // charge == min(metered + overhead, cap) * gp, metered <= outer window + calldata at 16 gas per byte
        if (charge > maxCharge) chargeViolations++;
        if (charge > (outer + cd.length * 16 + overhead) * gp) chargeViolations++;
        uint256 floor = overhead * gp < maxCharge ? overhead * gp : maxCharge;
        if (charge < floor) chargeViolations++;
        if (tank.owedEth(by) != owed0 + charge) chargeViolations++;
    }

    /// @notice Resubmits an executed withdrawal with its original signature, by any relayer, at fee 0.
    function replay(uint256 idx, uint256 relayerSeed) external {
        if (done.length == 0) return;
        Done storage r = done[idx % done.length];
        replays++;
        StealthForwarder.Pull memory p;
        p.mode = StealthForwarder.Mode.DELEGATE;
        Sponsor memory none;
        uint256 recBefore = token.balanceOf(recipient);
        vm.prank(relayers[relayerSeed % 2]);
        try fwd.withdraw(r.w, r.sig, p, 0, none) {
            replayOk++;
        } catch (bytes memory err) {
            // the time window may have closed meanwhile: Expired is the only other allowed refusal
            bytes4 sel = _selector(err);
            if (sel != StealthForwarder.AlreadyExecuted.selector && sel != StealthForwarder.Expired.selector) {
                replayWrongError++;
            }
        }
        if (token.balanceOf(recipient) != recBefore) replayOk++;
    }

    /// @notice Submits a signature made for fwd to fwd2 (same code, other EIP-712 domain). It must not verify.
    function crossDomain(uint256 idx) external {
        if (done.length == 0) return;
        Done storage r = done[idx % done.length];
        if (r.w.deadline < vm.getBlockTimestamp()) return;
        crossDomainTries++;
        StealthForwarder.Pull memory p;
        p.mode = StealthForwarder.Mode.DELEGATE;
        Sponsor memory none;
        vm.prank(relayers[0]);
        try fwd2.withdraw(r.w, r.sig, p, 0, none) {
            crossDomainOk++;
        } catch (bytes memory err) {
            if (_selector(err) != StealthForwarder.BadSigner.selector) crossDomainWrongError++;
        }
        if (fwd2.executedAt(fwd2.hashWithdrawal(r.w)) != 0) crossDomainOk++;
    }

    /// @notice A fresh, validly signed withdrawal sponsored with a voucher the integrator signed for an earlier
    ///         digest. The voucher binds the withdrawal digest, so the whole sweep must revert and move nothing.
    function voucherReplay(uint256 idx, uint256 actorSeed) external {
        if (done.length == 0) return;
        bytes32 oldDigest = done[idx % done.length].digest;
        uint256 i = actorSeed % N;
        address s = stealths[i];
        uint256 bal = token.balanceOf(s);
        if (bal == 0) return;
        voucherReplays++;
        vm.txGasPrice(1 gwei);
        StealthForwarder.Withdrawal memory w = _withdrawal(s, bal, 0);
        bytes memory sig = _sign(pks[i], fwd.hashWithdrawal(w));
        StealthForwarder.Pull memory p;
        p.mode = StealthForwarder.Mode.DELEGATE;
        Sponsor memory sp = _voucher(oldDigest, 0.01 ether, 50 gwei);
        uint256 credits0 = _ethCredits();
        vm.prank(relayers[0]);
        try fwd.withdraw(w, sig, p, 0, sp) {
            voucherReplayOk++;
        } catch {}
        if (token.balanceOf(s) != bal || _ethCredits() != credits0) voucherReplayMoved++;
    }

    /// @notice Moves a stealth account to another code class (redelegation, revocation).
    function redelegate(uint256 actorSeed, uint8 cls) external {
        _setCode(actorSeed % N, CodeClass(cls % 4));
    }

    function warp(uint256 secs) external {
        vm.warp(vm.getBlockTimestamp() + bound(secs, 1, 2 hours));
    }

    function _recordSuccess(
        StealthForwarder.Withdrawal memory w,
        bytes memory sig,
        bytes32 d,
        address by,
        uint256 fee,
        bool pinned
    ) internal {
        done.push(Done(w, sig, d, by));
        ghostSweeps++;
        ghostNet += w.amount - fee;
        ghostFees += fee;
        ghostFeeTo[by] += fee;
        if (!_withinCap(w.amount, w.maxFee, fee)) feeCapViolations++;
        if (!pinned) unpinnedSuccess++;
        if (d != fwd.hashWithdrawal(w)) recordMismatch++;
    }

    // ------------------------------------------------------------------ views for the invariants

    function doneCount() external view returns (uint256) {
        return done.length;
    }

    function doneAt(uint256 k) external view returns (bytes32 digest, address by) {
        return (done[k].digest, done[k].by);
    }
}

/// @title SweepV21Invariant
/// @notice C-216. Stateful invariants for the v2.1 gasless atomic stealth sweep on the real contracts:
///   1. invariant_sweepSettlementExact  tokens are conserved, the recipient got exactly sum(amount - fee), each
///                                      relayer exactly its fees, forwarder and delegate hold nothing
///   2. invariant_feeCapHeld            no accepted fee above maxFee or MAX_FEE_BPS; sponsored sweeps take fee 0
///   3. invariant_sponsorChargeCapped   every sponsored charge is at most maxChargeWei, inside the metered bound,
///                                      at least min(overhead * gasprice, cap), and the tank ETH is exactly
///                                      credits plus relayer claims
///   4. invariant_replayRefused         no executed withdrawal runs twice (AlreadyExecuted), no signature crosses to
///                                      another forwarder domain (BadSigner), no voucher crosses to another
///                                      withdrawal, and every execution record matches the sweep that made it
///   5. invariant_codeHashPinned        every DELEGATE sweep that went through had stealth code hash
///                                      keccak256(0xef0100 || pinned StealthDelegate), under redelegation to a
///                                      foreign delegate, a dangling designator and plain EOA code; honest in-cap
///                                      sweeps from a pinned account never fail (non-vacuity)
/// Scope note for 5: the forwarder does not compare code hashes itself. The pin holds in this model because the
/// pinned delegate only obeys its own forwarder and every other class here makes `pull` revert. Another delegate
/// that obeys this forwarder (for example a second StealthDelegate(fwd) deployment, or any code the stealth key
/// chooses to delegate to) would also sweep; that is outside this property and is what a client side pin of the
/// delegate address in the EIP-7702 authorization covers.
///
/// Seeded by commit: `scripts/fuzz-seeded.sh --match-path test/invariant/SweepV21.invariant.t.sol` uses the HEAD
/// SHA as the fuzz and invariant seed, so a rerun on the same commit replays the same campaign.
/// @author Sirius (@siriusthemaster)
contract SweepV21Invariant is Base {
    SweepV21Handler h;
    StealthForwarder fwd2;
    StealthDelegate foreignDelegate;
    uint256 constant PER_STEALTH = 1_000_000e6;
    uint256 constant CREDITS = 5 ether;

    function setUp() public override {
        super.setUp();
        _goLiveEth();
        _register(relayer);
        fwd2 = new StealthForwarder(params, ISignatureTransfer(permit2));
        fwd2.wire(IRegistryView(address(registry)), IGasTank(address(0)));
        foreignDelegate = new StealthDelegate(address(fwd2));
        h = new SweepV21Handler(
            fwd, fwd2, delegate, foreignDelegate, tank, params, plain, integrator, integratorPk, recipient, [relayer, relayer2]
        );
        for (uint256 i = 0; i < h.N(); i++) {
            plain.mint(h.stealths(i), PER_STEALTH);
        }
        vm.prank(integrator);
        tank.depositEth{value: CREDITS}(integrator);

        targetContract(address(h));
        bytes4[] memory sel = new bytes4[](10);
        sel[0] = SweepV21Handler.sweep.selector;
        sel[1] = SweepV21Handler.sweep.selector;
        sel[2] = SweepV21Handler.sponsoredSweep.selector;
        sel[3] = SweepV21Handler.sponsoredSweep.selector;
        sel[4] = SweepV21Handler.replay.selector;
        sel[5] = SweepV21Handler.crossDomain.selector;
        sel[6] = SweepV21Handler.voucherReplay.selector;
        sel[7] = SweepV21Handler.redelegate.selector;
        sel[8] = SweepV21Handler.warp.selector;
        sel[9] = SweepV21Handler.sweep.selector;
        targetSelector(FuzzSelector(address(h), sel));
    }

    function _plainHeldByStealths() internal view returns (uint256 sum) {
        for (uint256 i = 0; i < h.N(); i++) {
            sum += plain.balanceOf(h.stealths(i));
        }
    }

    function invariant_sweepSettlementExact() public view {
        uint256 minted = PER_STEALTH * h.N();
        assertEq(plain.balanceOf(recipient), h.ghostNet(), "recipient got exactly sum(amount - fee)");
        assertEq(plain.balanceOf(relayer), h.ghostFeeTo(relayer), "relayer 0 got exactly its fees");
        assertEq(plain.balanceOf(relayer2), h.ghostFeeTo(relayer2), "relayer 1 got exactly its fees");
        assertEq(_plainHeldByStealths() + h.ghostNet() + h.ghostFees(), minted, "conservation");
        assertEq(plain.balanceOf(address(fwd)), 0, "forwarder holds nothing");
        assertEq(plain.balanceOf(address(delegate)), 0, "delegate holds nothing");
        assertEq(h.recordMismatch(), 0, "per sweep balances and digest match");
    }

    function invariant_feeCapHeld() public view {
        assertEq(h.feeCapViolations(), 0, "fee above maxFee or MAX_FEE_BPS accepted");
        assertEq(h.sponsoredFeeViolations(), 0, "sponsored sweep took a fee");
    }

    function invariant_sponsorChargeCapped() public view {
        assertEq(h.chargeViolations(), 0, "sponsored charge outside [min(overhead*gp, cap), min(metered*gp, cap)]");
        (uint256 credits,,,,) = tank.accounts(integrator);
        assertEq(address(tank).balance, credits + tank.owedEth(relayer) + tank.owedEth(relayer2), "tank ETH exact");
        assertEq(tank.owedEth(relayer2), 0, "an inactive relayer is never paid by the tank");
        assertEq(credits + tank.owedEth(relayer), CREDITS, "credits debited == relayer claims");
    }

    function invariant_replayRefused() public view {
        assertEq(h.replayOk(), 0, "replay executed");
        assertEq(h.replayWrongError(), 0, "replay refused for the wrong reason");
        assertEq(h.crossDomainOk(), 0, "signature crossed forwarder domains");
        assertEq(h.crossDomainWrongError(), 0, "cross domain refusal was not BadSigner");
        assertEq(h.voucherReplayOk(), 0, "voucher crossed to another withdrawal");
        assertEq(h.voucherReplayMoved(), 0, "refused voucher replay moved funds or credits");
        uint256 n = h.doneCount();
        assertEq(n, h.ghostSweeps(), "one record per sweep");
        for (uint256 k = 0; k < n; k++) {
            (bytes32 d, address by) = h.doneAt(k);
            (uint64 at, address recBy) = fwd.executions(d);
            assertTrue(at != 0, "executed digest recorded");
            assertEq(recBy, by, "recorded executor");
        }
    }

    function invariant_codeHashPinned() public view {
        assertEq(h.unpinnedSuccess(), 0, "DELEGATE sweep through an unpinned code hash");
        assertEq(h.pinnedHonestFailed(), 0, "honest pinned sweep reverted");
    }

    // ------------------------------------------------------------------ concrete twins (non-vacuity)

    function test_pinnedSweepSettlesAndReplayRefused() public {
        // stealth 0 starts PINNED
        h.sweep(0, 1000e6, 100e6, 3e6 + 1, 0); // fee 3e6 + 1, in cap
        assertEq(h.ghostSweeps(), 1);
        assertEq(plain.balanceOf(recipient), h.ghostNet());
        h.replay(0, 1);
        h.replay(0, 0);
        assertEq(h.replays(), 2);
        assertEq(h.replayOk(), 0);
        assertEq(h.replayWrongError(), 0);
        h.crossDomain(0);
        assertEq(h.crossDomainTries(), 1);
        assertEq(h.crossDomainOk() + h.crossDomainWrongError(), 0);
        invariant_sweepSettlementExact();
        invariant_replayRefused();
    }

    function test_unpinnedClassesNeverSweep() public {
        for (uint256 i = 1; i < 4; i++) {
            h.sweep(i, 10e6, 1e6, 0, 0);
        }
        assertEq(h.unpinnedTries(), 3);
        assertEq(h.ghostSweeps(), 0);
        // redelegate stealth 1 to the pin: now it sweeps; revoke it again: it stops
        h.redelegate(1, uint8(SweepV21Handler.CodeClass.PINNED));
        h.sweep(1, 10e6, 1e6, 0, 0);
        assertEq(h.ghostSweeps(), 1);
        h.redelegate(1, uint8(SweepV21Handler.CodeClass.FOREIGN));
        h.sweep(1, 10e6, 1e6, 0, 0);
        assertEq(h.ghostSweeps(), 1);
        invariant_codeHashPinned();
    }

    function test_sponsoredSweepChargeCappedAndVoucherBound() public {
        h.sponsoredSweep(0, 500e6, 1, 0, 10 gwei, 0.002 ether); // feeSeed 1: fee 0, relayer 0 active
        assertEq(h.ghostSponsoredSweeps(), 1);
        assertGt(tank.owedEth(relayer), 0);
        assertLe(tank.owedEth(relayer), 0.002 ether);
        h.sponsoredSweep(0, 500e6, 1, 1, 10 gwei, 0.002 ether); // inactive relayer: refused
        assertEq(h.ghostSponsoredSweeps(), 1);
        h.voucherReplay(0, 0);
        assertEq(h.voucherReplays(), 1);
        assertEq(h.voucherReplayOk() + h.voucherReplayMoved(), 0);
        invariant_sponsorChargeCapped();
        invariant_feeCapHeld();
    }

    function test_feeAboveCapRefused() public {
        // feeSeed % 8 == 0 picks a fee in [0, amount]; amount 1000e6, maxFee 100e6, fee 800e6 is over both caps
        uint256 before = h.ghostSweeps();
        h.sweep(0, 1000e6, 100e6, 800e6, 0);
        assertEq(h.ghostSweeps(), before);
        assertEq(h.pinnedHonestFailed(), 0);
    }
}
