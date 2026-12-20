// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Base} from "./Base.t.sol";
import {Vm} from "forge-std/Vm.sol";
import {StealthForwarder, Sponsor} from "../src/StealthForwarder.sol";
import {GasTank} from "../src/GasTank.sol";
import {RelayerParams} from "../src/RelayerParams.sol";
import {IStealthSink} from "../src/sinks/IStealthSink.sol";
import {PrivacyPoolsSink} from "../src/sinks/PrivacyPoolsSink.sol";
import {LibClone} from "../src/sinks/vendor/LibClone.sol";
import {MockPPEntrypoint} from "./mocks/MockPPEntrypoint.sol";
import {RogueSink} from "./mocks/RogueSink.sol";

/// @notice C-178. Mutation-resistant properties for three edges of the sink and sponsor paths:
///   1. sinkParams zero-byte padding: the clone salt is keccak256 of the raw params bytes, so params that decode to
///      the same (precommitment, recovery) but carry extra zero bytes name a different clone. A relayer cannot pass a
///      padded copy of the signed params, and a padded settle never touches the signed clone.
///   2. unbound IStealthSink substitution: the forwarder trusts no sink. Any sink whose sinkAddress differs from the
///      signed recipient gets SinkMismatch; a sink that lies and returns the signed recipient only causes the net
///      amount to land at that recipient, where the lying sink cannot move it.
///   3. basefee + 2 gwei: an integrator that signs maxGasPrice = basefee + 2 gwei is charged only when
///      tx.gasprice <= basefee + 2 gwei, and never more than (gasUsed + overhead) * (basefee + 2 gwei). The contract
///      has no hardcoded 2 gwei; the cap is the voucher's maxGasPrice, which this suite pins at that policy.
/// Each test names the mutant it is meant to kill.
contract SinkSubstitutionGasCapTest is Base {
    MockPPEntrypoint ep;
    PrivacyPoolsSink sink;
    uint256 constant PRE = 0xC178;
    uint256 constant TIP_CAP = 2 gwei;

    function setUp() public override {
        super.setUp();
        ep = new MockPPEntrypoint();
        sink = new PrivacyPoolsSink(address(ep));
    }

    function _params(uint256 pre) internal view returns (bytes memory) {
        return abi.encode(pre, stealth);
    }

    function _pad(bytes memory p, uint256 k) internal pure returns (bytes memory) {
        return bytes.concat(p, new bytes(k));
    }

    function _wToSink(uint256 amount, uint256 maxFee) internal view returns (StealthForwarder.Withdrawal memory w) {
        w = _w(address(eph), amount, maxFee);
        w.recipient = sink.sinkAddress(_params(PRE));
    }

    // ================================================================== 1. sinkParams zero-byte padding

    /// @dev Kills: salt = keccak256(abi.encode(decoded values)) or salt = keccak256(_args(params)) instead of
    ///      keccak256(params). Under either mutant a padded copy would map to the signed clone.
    function testFuzz_padding_namesDifferentClone(uint256 pre, address rec, uint8 k) public view {
        k = uint8(bound(k, 1, 255));
        bytes memory p = abi.encode(pre, rec);
        bytes memory padded = _pad(p, k);
        (uint256 pre2, address rec2) = abi.decode(padded, (uint256, address));
        assertEq(pre2, pre, "padded params decode to the same precommitment");
        assertEq(rec2, rec, "padded params decode to the same recovery");
        assertTrue(sink.sinkAddress(padded) != sink.sinkAddress(p), "padding must change the clone");
    }

    /// @dev Kills: any change to the clone args layout or to the salt. Pins the exact formula against LibClone.
    function testFuzz_sinkAddress_matchesFormula(uint256 pre, address rec, uint8 k) public view {
        bytes memory p = _pad(abi.encode(pre, rec), k);
        address want = LibClone.predictDeterministicAddress(
            sink.IMPL(), abi.encodePacked(address(sink), address(ep), pre, rec), keccak256(p), address(sink)
        );
        assertEq(sink.sinkAddress(p), want);
    }

    /// @dev Kills: removing or weakening the SinkMismatch check in withdrawToSink. A padded copy of the signed
    ///      params is rejected before any state change: nothing moves, the digest stays unexecuted.
    function testFuzz_padding_withdrawToSinkReverts(uint8 k, uint256 fee) public {
        k = uint8(bound(k, 1, 255));
        StealthForwarder.Withdrawal memory w = _wToSink(1_000e18, 10e18);
        fee = bound(fee, 0, 10e18);
        bytes memory sig = _signW(w);
        StealthForwarder.Pull memory p = _permitPull(w.amount);
        uint256 before = eph.balanceOf(stealth);
        vm.prank(relayer);
        vm.expectRevert(StealthForwarder.SinkMismatch.selector);
        fwd.withdrawToSink(w, sig, p, fee, _noSponsor(), sink, _pad(_params(PRE), k));
        assertEq(eph.balanceOf(stealth), before);
        assertEq(eph.balanceOf(w.recipient), 0);
        assertEq(fwd.executedAt(fwd.hashWithdrawal(w)), 0);
    }

    /// @dev Kills: a settle that ignores params and flushes some fixed or caller-chosen clone. Funds at the signed
    ///      clone survive a padded settle (which deploys and flushes another, empty clone) and then go into the pool
    ///      under the signed precommitment.
    function testFuzz_padding_settleLeavesSignedCloneAlone(uint8 k, uint96 amt) public {
        k = uint8(bound(k, 1, 255));
        uint256 a = bound(amt, 1, 50_000e18);
        address clone = sink.sinkAddress(_params(PRE));
        vm.prank(stealth);
        eph.transfer(clone, a);
        address[] memory tokens = new address[](1);
        tokens[0] = address(eph);
        sink.settle(_pad(_params(PRE), k), tokens);
        assertEq(eph.balanceOf(clone), a, "padded settle must not touch the signed clone");
        assertEq(ep.notes(PRE, address(eph)), 0);
        sink.settle(_params(PRE), tokens);
        assertEq(eph.balanceOf(clone), 0);
        assertEq(ep.notes(PRE, address(eph)), a);
        assertEq(ep.depositor(PRE), clone);
    }

    /// @dev Kills: decoding params leniently. Short params and a recovery word with dirty high bytes do not decode,
    ///      so no clone address exists for them.
    function test_padding_shortParamsRevert() public {
        bytes memory p = _params(PRE);
        bytes memory short = new bytes(p.length - 1);
        for (uint256 i; i < short.length; ++i) {
            short[i] = p[i];
        }
        vm.expectRevert();
        sink.sinkAddress(short);
    }

    function testFuzz_padding_dirtyRecoveryWordReverts(uint96 dirt) public {
        vm.assume(dirt != 0);
        bytes memory p = abi.encode(PRE, (uint256(dirt) << 160) | uint256(uint160(stealth)));
        vm.expectRevert();
        sink.sinkAddress(p);
    }

    // ================================================================== 2. unbound IStealthSink substitution

    /// @dev Kills: dropping the sinkAddress check, or comparing against something other than w.recipient.
    function testFuzz_substitution_rogueAddressReverts(address claimed) public {
        StealthForwarder.Withdrawal memory w = _wToSink(1_000e18, 0);
        vm.assume(claimed != w.recipient);
        RogueSink rogue = new RogueSink();
        rogue.set(claimed, address(eph));
        bytes memory sig = _signW(w);
        StealthForwarder.Pull memory p = _permitPull(w.amount);
        vm.prank(relayer);
        vm.expectRevert(StealthForwarder.SinkMismatch.selector);
        fwd.withdrawToSink(w, sig, p, 0, _noSponsor(), IStealthSink(address(rogue)), _params(PRE));
        assertEq(rogue.settleCalls(), 0);
        assertEq(eph.balanceOf(stealth), 50_000e18);
    }

    /// @dev Kills: binding the clone to the sink by address only. A second honest PrivacyPoolsSink (same entrypoint,
    ///      other deployment) names another clone for the very same params.
    function test_substitution_otherHonestSinkReverts() public {
        PrivacyPoolsSink other = new PrivacyPoolsSink(address(ep));
        assertTrue(other.sinkAddress(_params(PRE)) != sink.sinkAddress(_params(PRE)));
        StealthForwarder.Withdrawal memory w = _wToSink(1_000e18, 0);
        bytes memory sig = _signW(w);
        StealthForwarder.Pull memory p = _permitPull(w.amount);
        vm.prank(relayer);
        vm.expectRevert(StealthForwarder.SinkMismatch.selector);
        fwd.withdrawToSink(w, sig, p, 0, _noSponsor(), other, _params(PRE));
    }

    /// @dev The lying sink case. A sink that returns the signed recipient passes the check, but the net amount lands
    ///      at the signed clone, the lying sink cannot pull it, and the honest sink later deposits it under the signed
    ///      precommitment. Kills: paying the sink, or transferring to anything but w.recipient on this path.
    function testFuzz_substitution_lyingSinkCannotRedirect(uint256 amount, uint256 fee) public {
        amount = bound(amount, 1e6, 50_000e18);
        fee = bound(fee, 0, amount * 300 / 10_000);
        StealthForwarder.Withdrawal memory w = _wToSink(amount, fee);
        RogueSink rogue = new RogueSink();
        rogue.set(w.recipient, address(eph));
        rogue.setVictim(stealth);
        bytes memory sig = _signW(w);
        StealthForwarder.Pull memory p = _permitPull(w.amount);
        uint256 relayerBefore = eph.balanceOf(relayer);
        vm.prank(relayer);
        fwd.withdrawToSink(w, sig, p, fee, _noSponsor(), IStealthSink(address(rogue)), _params(PRE));

        assertEq(rogue.settleCalls(), 1);
        assertFalse(rogue.stealOk(), "rogue sink moved tokens");
        assertEq(eph.balanceOf(address(rogue)), 0);
        assertEq(eph.balanceOf(w.recipient), amount - fee, "net sits at the signed clone");
        assertEq(eph.balanceOf(relayer) - relayerBefore, fee);
        assertEq(eph.balanceOf(stealth), 50_000e18 - amount);
        assertEq(eph.balanceOf(address(fwd)), 0);
        assertEq(eph.allowance(stealth, address(rogue)), 0);

        address[] memory tokens = new address[](1);
        tokens[0] = address(eph);
        sink.settle(_params(PRE), tokens);
        assertEq(ep.notes(PRE, address(eph)), amount - fee);
        assertEq(eph.balanceOf(w.recipient), 0);
    }

    /// @dev Kills: removing the once-per-transaction guard. A sink that re-enters withdraw from settle with a second
    ///      valid signed withdrawal reverts the whole transaction, so neither withdrawal runs. The nested withdrawal is
    ///      first shown to succeed on its own (delegation attached), so the revert can only come from the guard.
    function test_substitution_reentrantSinkRevertsAll() public {
        StealthForwarder.Withdrawal memory w = _wToSink(1_000e18, 0);
        StealthForwarder.Withdrawal memory w2 = _w(address(eph), 500e18, 0);
        w2.nonce = 2;
        bytes memory sig = _signW(w);
        bytes memory sig2 = _signW(w2);
        StealthForwarder.Pull memory p = _permitPull(w.amount);
        StealthForwarder.Pull memory p2 = _delegatePull();
        vm.signAndAttachDelegation(address(delegate), stealthPk);

        // Control: the nested withdrawal is executable by itself.
        uint256 snap = vm.snapshotState();
        uint256 recBefore = eph.balanceOf(w2.recipient);
        vm.prank(relayer);
        fwd.withdraw(w2, sig2, p2, 0, _noSponsor());
        assertEq(eph.balanceOf(w2.recipient) - recBefore, 500e18, "nested withdrawal runs on its own");
        assertGt(fwd.executedAt(fwd.hashWithdrawal(w2)), 0);
        vm.revertToState(snap);
        assertEq(fwd.executedAt(fwd.hashWithdrawal(w2)), 0);

        RogueSink rogue = new RogueSink();
        rogue.set(w.recipient, address(eph));
        rogue.arm(fwd, abi.encodeCall(StealthForwarder.withdraw, (w2, sig2, p2, 0, _noSponsor())));
        vm.prank(relayer);
        vm.expectRevert(StealthForwarder.OneWithdrawalPerTx.selector);
        fwd.withdrawToSink(w, sig, p, 0, _noSponsor(), IStealthSink(address(rogue)), _params(PRE));
        assertEq(eph.balanceOf(stealth), 50_000e18);
        assertEq(fwd.executedAt(fwd.hashWithdrawal(w)), 0);
        assertEq(fwd.executedAt(fwd.hashWithdrawal(w2)), 0);
    }

    // ================================================================== 3. basefee + 2 gwei cap

    function _fundTank() internal {
        _register(relayer);
        _goLiveEth();
        vm.prank(integrator);
        tank.depositEth{value: 5 ether}(integrator);
    }

    function _voucher(bytes32 d, uint256 maxGasPrice, uint256 maxCharge) internal view returns (Sponsor memory sp) {
        sp = Sponsor({
            integrator: integrator,
            maxChargeWei: maxCharge,
            maxGasPrice: maxGasPrice,
            payIn: 0,
            deadline: uint64(_now() + 1 hours),
            signature: ""
        });
        sp.signature = _sign(integratorPk, tank.hashVoucher(sp, d));
    }

    /// @dev Kills: `>` mutated to `>=` (exact cap rejected) or the check removed (cap + 1 wei accepted). Also checks
    ///      the charge formula against the cap: credits == min((gasUsed + overhead) * gasprice, maxCharge).
    function testFuzz_gasCap_basefeePlus2Gwei(uint64 basefee, uint64 tip, uint64 gasUsed, uint96 maxCharge) public {
        _fundTank();
        uint256 bf = bound(basefee, 1, 500 gwei);
        uint256 t = bound(tip, 0, 4 gwei);
        uint256 g = bound(gasUsed, 21_000, 2_000_000);
        uint256 mc = bound(maxCharge, 1, 1 ether);
        vm.fee(bf);
        uint256 cap = block.basefee + TIP_CAP;
        uint256 gp = bf + t;
        vm.txGasPrice(gp);
        bytes32 d = keccak256(abi.encode("c178", basefee, tip));
        Sponsor memory sp = _voucher(d, cap, mc);
        (uint256 credBefore,,,,) = tank.accounts(integrator);
        uint256 owedBefore = tank.owedEth(relayer);

        vm.prank(address(fwd));
        if (gp > cap) {
            vm.expectRevert(GasTank.GasPriceAboveCap.selector);
            tank.settle(sp, d, relayer, g);
            assertEq(tank.owedEth(relayer), owedBefore);
            (uint256 credAfter,,,,) = tank.accounts(integrator);
            assertEq(credAfter, credBefore);
            return;
        }
        tank.settle(sp, d, relayer, g);
        uint256 overhead = params.get(RelayerParams.Param.SPONSOR_OVERHEAD_GAS);
        uint256 want = (g + overhead) * gp;
        if (want > mc) want = mc;
        uint256 charged = tank.owedEth(relayer) - owedBefore;
        assertEq(charged, want);
        assertLe(charged, (g + overhead) * cap, "never above gas * (basefee + 2 gwei)");
        (uint256 credAfter2,,,,) = tank.accounts(integrator);
        assertEq(credBefore - credAfter2, charged, "integrator debit equals relayer credit");
    }

    function test_gasCap_boundary() public {
        _fundTank();
        vm.fee(30 gwei);
        bytes32 d = keccak256("boundary");
        Sponsor memory sp = _voucher(d, block.basefee + TIP_CAP, 1 ether);

        vm.txGasPrice(32 gwei + 1);
        vm.prank(address(fwd));
        vm.expectRevert(GasTank.GasPriceAboveCap.selector);
        tank.settle(sp, d, relayer, 100_000);

        vm.txGasPrice(32 gwei);
        vm.prank(address(fwd));
        tank.settle(sp, d, relayer, 100_000);
        uint256 overhead = params.get(RelayerParams.Param.SPONSOR_OVERHEAD_GAS);
        assertEq(tank.owedEth(relayer), (100_000 + overhead) * 32 gwei);
    }

    /// @dev Upper bound on what the forwarder can meter for one call, established outside the forwarder: the gas the
    ///      whole external call consumed as seen by the caller, plus calldata priced at 16 gas per byte. The forwarder
    ///      measures from its first opcode to just before it calls the tank, which is strictly inside that window.
    function _callBound(uint256 outerGas, bytes memory callData) internal pure returns (uint256) {
        return outerGas + callData.length * 16;
    }

    /// @dev Reads the single GasTank.Charged event of the last call and returns (credits, paid).
    function _charged(bytes32 digest) internal view returns (uint256 credits, uint256 paid) {
        bytes32 topic = keccak256("Charged(address,address,bytes32,uint8,uint256,uint256)");
        uint256 n;
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(tank) || logs[i].topics[0] != topic) continue;
            assertEq(logs[i].topics[1], bytes32(uint256(uint160(integrator))), "Charged.integrator");
            assertEq(logs[i].topics[2], bytes32(uint256(uint160(relayer))), "Charged.relayer");
            assertEq(logs[i].topics[3], digest, "Charged.withdrawal");
            (, credits, paid) = abi.decode(logs[i].data, (uint8, uint256, uint256));
            ++n;
        }
        assertEq(n, 1, "exactly one Charged event");
    }

    /// @dev End to end through withdrawToSink: a sponsored sink withdrawal priced above basefee + 2 gwei reverts as a
    ///      whole (no pool deposit, no stealth debit, no charge), and at exactly the cap it runs and is charged
    ///      (meteredGas + overhead) * cap, where meteredGas is bounded above by the gas the caller saw the call use plus
    ///      calldata at 16 gas per byte. The charge never exceeds the signed maxChargeWei, and the integrator is debited
    ///      exactly what the relayer is credited.
    ///      Kills: overmetering by more than the gas the call spends outside the metered window (for example metering
    ///      the call twice or adding a large constant), charging at a price other than tx.gasprice (whole multiple of
    ///      cap), dropping the maxChargeWei clamp, and debit/credit mismatches.
    ///      Does not kill: a small constant added to the metered gas that stays inside the slack between the metered
    ///      window and the caller-observed call (the tank call, the sink settle tail and call overhead). This test
    ///      bounds metering from above only; it is not an exact gas assertion.
    function test_gasCap_endToEndWithdrawToSink() public {
        _fundTank();
        vm.signAndAttachDelegation(address(delegate), stealthPk);
        vm.fee(20 gwei);
        uint256 cap = block.basefee + TIP_CAP;
        StealthForwarder.Withdrawal memory w = _w(address(plain), 1_000e6, 0);
        w.recipient = sink.sinkAddress(_params(PRE));
        bytes memory sig = _signW(w);
        bytes32 digest = fwd.hashWithdrawal(w);
        uint256 maxCharge = 0.05 ether;
        Sponsor memory sp = _voucher(digest, cap, maxCharge);
        (uint256 credStart,,,,) = tank.accounts(integrator);

        vm.txGasPrice(cap + 1);
        vm.prank(relayer);
        vm.expectRevert(GasTank.GasPriceAboveCap.selector);
        fwd.withdrawToSink(w, sig, _delegatePull(), 0, sp, sink, _params(PRE));
        assertEq(plain.balanceOf(stealth), 1_000e6);
        assertEq(ep.notes(PRE, address(plain)), 0);
        assertEq(tank.owedEth(relayer), 0);
        (uint256 credMid,,,,) = tank.accounts(integrator);
        assertEq(credMid, credStart, "no debit on a rejected call");

        bytes memory callData =
            abi.encodeCall(StealthForwarder.withdrawToSink, (w, sig, _delegatePull(), 0, sp, sink, _params(PRE)));
        vm.txGasPrice(cap);
        vm.recordLogs();
        vm.prank(relayer);
        uint256 g0 = gasleft();
        fwd.withdrawToSink(w, sig, _delegatePull(), 0, sp, sink, _params(PRE));
        uint256 outerGas = g0 - gasleft();
        assertEq(ep.notes(PRE, address(plain)), 1_000e6);

        (uint256 credits, uint256 paid) = _charged(digest);
        uint256 owed = tank.owedEth(relayer);
        uint256 overhead = params.get(RelayerParams.Param.SPONSOR_OVERHEAD_GAS);
        assertEq(owed, credits, "relayer credited the event's credits");
        assertEq(paid, credits, "ETH pay-in pays credits one to one");
        assertEq(owed % cap, 0, "charge is a whole number of gas units at the capped price");
        uint256 meteredGas = owed / cap - overhead;
        assertGt(meteredGas, callData.length * 16, "metered gas covers calldata and some execution");
        assertLe(meteredGas, _callBound(outerGas, callData), "metered gas within what the caller saw plus calldata");
        assertLe(owed, (_callBound(outerGas, callData) + overhead) * cap, "never above gas * (basefee + 2 gwei)");
        assertLe(owed, maxCharge, "never above the signed maxChargeWei");
        (uint256 credEnd,,,,) = tank.accounts(integrator);
        assertEq(credStart - credEnd, owed, "integrator debit equals relayer credit");
    }

    /// @dev Same path with a maxChargeWei below the metered cost: the charge is clamped to exactly maxChargeWei.
    ///      Kills: removing or inverting the maxChargeWei clamp in GasTank.settle.
    function test_gasCap_endToEndClampedToMaxCharge() public {
        _fundTank();
        vm.signAndAttachDelegation(address(delegate), stealthPk);
        vm.fee(20 gwei);
        uint256 cap = block.basefee + TIP_CAP;
        StealthForwarder.Withdrawal memory w = _w(address(plain), 1_000e6, 0);
        w.recipient = sink.sinkAddress(_params(PRE));
        bytes memory sig = _signW(w);
        bytes32 digest = fwd.hashWithdrawal(w);
        uint256 overhead = params.get(RelayerParams.Param.SPONSOR_OVERHEAD_GAS);
        uint256 maxCharge = overhead * cap - 1; // below even the overhead alone, so the clamp must apply
        Sponsor memory sp = _voucher(digest, cap, maxCharge);
        (uint256 credStart,,,,) = tank.accounts(integrator);

        vm.txGasPrice(cap);
        vm.recordLogs();
        vm.prank(relayer);
        fwd.withdrawToSink(w, sig, _delegatePull(), 0, sp, sink, _params(PRE));
        (uint256 credits,) = _charged(digest);
        assertEq(credits, maxCharge);
        assertEq(tank.owedEth(relayer), maxCharge);
        (uint256 credEnd,,,,) = tank.accounts(integrator);
        assertEq(credStart - credEnd, maxCharge);
    }
}
