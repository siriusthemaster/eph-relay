// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {RelayerParams} from "../../src/RelayerParams.sol";
import {StealthForwarder, Sponsor} from "../../src/StealthForwarder.sol";
import {StealthDelegate} from "../../src/StealthDelegate.sol";
import {GasTank, ITwap} from "../../src/GasTank.sol";
import {IStealthSink} from "../../src/sinks/IStealthSink.sol";
import {ISignatureTransfer} from "../../src/interfaces/IExternal.sol";
import {ECDSA} from "../../src/lib/ECDSA.sol";

/// @dev Minimal ERC20 for symbolic runs: plain balances, reverts on a short balance.
contract C181Token {
    mapping(address => uint256) public balanceOf;

    function mint(address to, uint256 a) external {
        balanceOf[to] += a;
    }

    function transfer(address to, uint256 a) external returns (bool) {
        require(balanceOf[msg.sender] >= a, "bal");
        balanceOf[msg.sender] -= a;
        balanceOf[to] += a;
        return true;
    }
}

/// @dev An IStealthSink with no binding at all: it reports whatever address it is given and counts settle calls.
contract C181AnySink is IStealthSink {
    address public reported;
    uint256 public settleCalls;

    function set(address a) external {
        reported = a;
    }

    function sinkAddress(bytes calldata) external view returns (address) {
        return reported;
    }

    function settle(bytes calldata, address[] calldata) external {
        settleCalls++;
    }
}

/// @dev An IStealthSink whose sinkAddress always reverts with the 36 bytes it was given (a selector and one word).
contract C181RevertingSink is IStealthSink {
    bytes4 public errSel;
    bytes32 public errWord;
    uint256 public settleCalls;

    function set(bytes4 sel, bytes32 word) external {
        errSel = sel;
        errWord = word;
    }

    function sinkAddress(bytes calldata) external view returns (address) {
        bytes4 sel = errSel;
        bytes32 word = errWord;
        assembly {
            mstore(0, sel)
            mstore(4, word)
            revert(0, 36)
        }
    }

    function settle(bytes calldata, address[] calldata) external {
        settleCalls++;
    }
}

/// @title GasCapSinkDelegateSymbolic
/// @notice C-181. Halmos symbolic equivalence checks for GasTank and StealthDelegate: each check compares the
///         production contract against a short reference model over all inputs in the stated ranges.
/// @author Sirius (@siriusthemaster)
///
/// Run locally:
///   FOUNDRY_DYNAMIC_TEST_LINKING=false halmos --match-contract GasCapSinkDelegateSymbolic --solver-timeout-assertion 60000
///   forge test --match-path test/halmos/GasCapSinkDelegateSymbolic.t.sol   (setUp, the pin and the concrete twins)
///
/// Fee cap (basefee + 2 gwei):
///   1. check_gasCapEquivalence        with a voucher cap of basefee + 2 gwei, settle succeeds exactly when the model
///                                     does (gas price at or under the cap, enough credits), moves exactly the model
///                                     charge min((gas + overhead) * gasprice, maxCharge), and an accepted charge is
///                                     never above (gas + overhead) * (basefee + 2 gwei)
///                                     (this drives settle() directly, so the forwarder's own metering of gasUsed
///                                     is outside it; GasCapDelegateSink.invariant.t.sol checks that metering
///                                     against an independently measured gas window)
/// IStealthSink binding:
///   2. check_sinkNonSubstitutable     for any sink reporting any address other than the signed recipient,
///                                     withdrawToSink reverts SinkMismatch (the whole call reverts, nothing moves)
///   2b. check_sinkBindingIsOnlyGate   a sink reporting exactly the signed recipient passes the binding and stops at
///                                     the stealth signature check (2 and 2b together: for any IStealthSink whose
///                                     sinkAddress returns normally, SinkMismatch if and only if
///                                     sinkAddress(params) != w.recipient)
///   2c. check_sinkRevertPropagates    a sink whose sinkAddress reverts makes withdrawToSink revert with exactly that
///                                     revert data (any selector, SinkMismatch included) before anything runs, so
///                                     such a sink can only fail the call, never route funds. 2, 2b and 2c are
///                                     proved for the harness sinks above; a sink that returns normally is fully
///                                     described by the address it returns, so 2 and 2b cover every such sink
/// StealthDelegate:
///   3. check_delegatePullEquivalence  pull() equals the model "only the forwarder, then transfer(to, amount)":
///                                     same success set, same balances, returns true, OnlyForwarder otherwise
/// Zero stuck ETH:
///   4. check_delegateRejectsEth       any ETH sent to the delegate (empty calldata or pull calldata) reverts, so a
///                                     stealth account delegated to it cannot be left holding ETH by a plain send
///   5. check_forwarderRejectsEth      same for the forwarder
///   6. check_tankEthFullyWithdrawable after any deposits and a settle that matches the model (settles with exactly
///                                     the model charge when the deposit covers it, NoCredits otherwise), the tank
///                                     ETH balance equals credits plus relayer claims exactly, and after both refunds
///                                     and the claim it is zero
///
/// Halmos notes (0.3.3): tx.gasprice is symbolic and vm.txGasPrice is not supported, so the fee cap check reads
/// tx.gasprice and bounds it with vm.assume. The contracts never read block.basefee; the 2 gwei policy lives only in the
/// voucher's maxGasPrice, so the check takes basefee as a symbolic input and signs maxGasPrice = basefee + 2 gwei.
/// RelayerParams constructor writes can read back 0 under Halmos (see BondFeeCapSymbolic), so setUp re-stores the
/// values it relies on; test_pinnedParamsMatchConstructor pins them against a fresh RelayerParams under plain forge.
contract GasCapSinkDelegateSymbolic is Test {
    RelayerParams internal params;
    StealthForwarder internal fwd;
    GasTank internal tank;
    StealthDelegate internal delegate;
    C181Token internal token;

    address internal constant GOV = address(0x6001);
    address internal constant BOUNTY = address(0xB001);
    address internal constant RELAYER = address(0xBEEF);
    address internal constant INTEGRATOR = address(0x1D7E);
    address internal constant INTEGRATOR_B = address(0x1D7F);
    address internal constant STEALTH = address(0x57EA1);
    address internal constant PERMIT2 = address(0x9E2);
    address internal constant REGISTRY = address(0x4E61);
    address internal constant FWD_FOR_DELEGATE = address(0xF0D);

    uint256 internal constant START = 1_765_000_000;
    uint256 internal constant TIP_CAP = 2 gwei;
    uint256 internal constant MAX_FEE_BPS = 300;
    uint256 internal constant SPONSOR_OVERHEAD_GAS = 60_000;

    function setUp() public {
        vm.warp(START);
        token = new C181Token();
        params = new RelayerParams(GOV, BOUNTY, 2 days, 30 days, false);
        fwd = new StealthForwarder(params, ISignatureTransfer(PERMIT2));
        // The tank's forwarder is this contract, so the checks drive settle() directly.
        tank = new GasTank(address(token), params, address(this), ITwap(address(0)));
        delegate = new StealthDelegate(FWD_FOR_DELEGATE);
        _pin(RelayerParams.Param.MAX_FEE_BPS, MAX_FEE_BPS);
        _pin(RelayerParams.Param.SPONSOR_OVERHEAD_GAS, SPONSOR_OVERHEAD_GAS);
        // ETH credits live: RelayerParams slot 3 packs bountyPool (bytes 0..19) and ethCreditsLiveAt (bytes 20..27).
        bytes32 s3 = vm.load(address(params), bytes32(uint256(3)));
        vm.store(address(params), bytes32(uint256(3)), bytes32(uint256(s3) | (uint256(START) << 160)));
    }

    // ------------------------------------------------------------------ helpers

    /// @dev RelayerParams._values is mapping(uint8 => uint256) at slot 5.
    function _pin(RelayerParams.Param p, uint256 v) internal {
        vm.store(address(params), keccak256(abi.encode(uint256(uint8(p)), uint256(5))), bytes32(v));
    }

    function _accountSlot(address a) internal pure returns (uint256) {
        return uint256(keccak256(abi.encode(a, uint256(1)))); // GasTank.accounts at slot 1
    }

    /// @dev Voucher whose ECDSA check passes for symbolic contents: a fixed signature, and the account signer set to
    ///      whatever ecrecover returns for this digest (an uninterpreted term under Halmos, a real address in forge).
    function _voucher(address integrator, uint256 maxCharge, uint256 maxGp, bytes32 d) internal returns (Sponsor memory sp) {
        sp = Sponsor(integrator, maxCharge, maxGp, 0, uint64(START + 1 hours), "");
        bytes32 r = bytes32(uint256(0x1111));
        bytes32 s = bytes32(uint256(0x2222));
        sp.signature = abi.encodePacked(r, s, uint8(27));
        address signer = ecrecover(tank.hashVoucher(sp, d), 27, r, s);
        vm.assume(signer != address(0));
        vm.prank(integrator);
        tank.setSigner(signer);
    }

    /// @dev Concrete twin of _voucher for plain forge: a real key signs, and is set as the account signer.
    function _realVoucher(address integrator, uint256 maxCharge, uint256 maxGp, bytes32 d)
        internal
        returns (Sponsor memory sp)
    {
        uint256 pk = 0xA11CE;
        sp = Sponsor(integrator, maxCharge, maxGp, 0, uint64(START + 1 hours), "");
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, tank.hashVoucher(sp, d));
        sp.signature = abi.encodePacked(r, s, v);
        vm.prank(integrator);
        tank.setSigner(vm.addr(pk));
    }

    function _ethCredits(address a) internal view returns (uint256 ec) {
        (ec,,,,) = tank.accounts(a);
    }

    function _selector(bytes memory ret) internal pure returns (bytes4 sel) {
        if (ret.length < 4) return bytes4(0);
        assembly {
            sel := mload(add(ret, 32))
        }
    }

    /// @dev Reference model of GasTank.settle on the ETH backing for a voucher capped at basefee + 2 gwei.
    function _modelSettle(uint256 credits0, uint256 gasUsed, uint256 gp, uint256 baseFee, uint256 maxCharge)
        internal
        pure
        returns (bool ok, uint256 charge)
    {
        if (gp > baseFee + TIP_CAP) return (false, 0);
        charge = (gasUsed + SPONSOR_OVERHEAD_GAS) * gp;
        if (charge > maxCharge) charge = maxCharge;
        if (credits0 < charge) return (false, 0);
        return (true, charge);
    }

    function _sinkWithdrawal(address recipient_, uint128 amount)
        internal
        view
        returns (StealthForwarder.Withdrawal memory w)
    {
        w = StealthForwarder.Withdrawal({
            stealth: STEALTH,
            token: address(token),
            amount: amount,
            recipient: recipient_,
            maxFee: 0,
            nonce: 1,
            notBefore: uint64(START),
            deadline: uint64(START + 1 days),
            exclusiveRelayer: address(0),
            exclusiveUntil: 0
        });
    }

    // ------------------------------------------------------------------ concrete (forge test)

    function test_pinnedParamsMatchConstructor() public {
        RelayerParams fresh = new RelayerParams(GOV, BOUNTY, 2 days, 30 days, false);
        assertEq(fresh.get(RelayerParams.Param.MAX_FEE_BPS), MAX_FEE_BPS);
        assertEq(fresh.get(RelayerParams.Param.SPONSOR_OVERHEAD_GAS), SPONSOR_OVERHEAD_GAS);
        assertEq(params.ethCreditsLiveAt(), START);
        assertEq(params.bountyPool(), BOUNTY);
    }

    /// @dev Concrete twin of check 1 at both sides of the cap, so a broken harness fails plain forge.
    function test_concrete_gasCapEquivalence() public {
        uint256 baseFee = 7 gwei;
        bytes32 d = keccak256("c181");
        vm.store(address(tank), bytes32(_accountSlot(INTEGRATOR)), bytes32(uint256(1 ether)));
        Sponsor memory sp = _realVoucher(INTEGRATOR, 1 ether, baseFee + TIP_CAP, d);

        vm.txGasPrice(baseFee + TIP_CAP + 1);
        vm.expectRevert(GasTank.GasPriceAboveCap.selector);
        tank.settle(sp, d, RELAYER, 40_000);

        vm.txGasPrice(baseFee + TIP_CAP);
        tank.settle(sp, d, RELAYER, 40_000);
        (, uint256 charge) = _modelSettle(1 ether, 40_000, baseFee + TIP_CAP, baseFee, 1 ether);
        assertEq(tank.owedEth(RELAYER), charge);
        assertEq(_ethCredits(INTEGRATOR), 1 ether - charge);
    }

    /// @dev Concrete twin of check 2c: a sink that reverts with SinkMismatch, and one that reverts with an unrelated
    ///      error, both make withdrawToSink revert with the sink's own bytes.
    function test_concrete_sinkRevertPropagates() public {
        bytes4[2] memory sels = [StealthForwarder.SinkMismatch.selector, bytes4(0xdeadbeef)];
        for (uint256 i = 0; i < 2; i++) {
            (bool ok, bytes memory ret, C181RevertingSink rs, bytes32 digest) =
                _toRevertingSink(sels[i], bytes32(uint256(0xabc + i)), RELAYER);
            assertFalse(ok);
            assertEq(ret, abi.encodePacked(sels[i], bytes32(uint256(0xabc + i))));
            assertEq(rs.settleCalls(), 0);
            assertEq(fwd.executedAt(digest), 0);
        }
    }

    function test_concrete_delegateAndForwarderRejectEth() public {
        vm.deal(address(this), 2);
        (bool a,) = address(delegate).call{value: 1}("");
        (bool b,) = address(fwd).call{value: 1}("");
        assertFalse(a);
        assertFalse(b);
    }

    function test_concrete_tankDrains() public {
        vm.txGasPrice(3 gwei);
        _depositBoth(1 ether, 0.5 ether);
        bytes32 d = keccak256("drain");
        _settleAndDrain(1 ether, 0.5 ether, 50_000, 1 ether, _realVoucher(INTEGRATOR, 1 ether, 10 gwei, d), d);
        assertEq(tank.owedEth(RELAYER), 0);
        assertEq(RELAYER.balance, (50_000 + SPONSOR_OVERHEAD_GAS) * 3 gwei);
    }

    // ------------------------------------------------------------------ 1. fee cap equivalence

    function check_gasCapEquivalence(uint128 credits0, uint32 gasUsed, uint128 maxCharge, uint40 baseFee, bytes32 d)
        public
    {
        uint256 gp = tx.gasprice; // symbolic under Halmos
        vm.assume(gp <= type(uint40).max);
        uint256 cap = uint256(baseFee) + TIP_CAP;
        Sponsor memory sp = _voucher(INTEGRATOR, maxCharge, cap, d);
        vm.store(address(tank), bytes32(_accountSlot(INTEGRATOR)), bytes32(uint256(credits0)));

        (bool wantOk, uint256 want) = _modelSettle(credits0, gasUsed, gp, baseFee, maxCharge);
        (bool ok, bytes memory ret) = address(tank).call(abi.encodeCall(GasTank.settle, (sp, d, RELAYER, gasUsed)));

        assert(ok == wantOk);
        if (ok) {
            assert(_ethCredits(INTEGRATOR) == uint256(credits0) - want);
            assert(tank.owedEth(RELAYER) == want);
            // An accepted charge used a gas price at or under the cap, so with want = min((gas + overhead) * gp,
            // maxCharge) it is at most (gas + overhead) * (basefee + 2 gwei). Stated linearly to keep the query small.
            assert(gp <= cap);
            assert(want <= maxCharge);
        } else {
            bytes4 sel = _selector(ret);
            if (gp > cap) assert(sel == GasTank.GasPriceAboveCap.selector);
            else assert(sel == GasTank.NoCredits.selector);
            assert(_ethCredits(INTEGRATOR) == credits0);
            assert(tank.owedEth(RELAYER) == 0);
        }
        assert(tank.owedEph(RELAYER) == 0);
    }

    // ------------------------------------------------------------------ 2. IStealthSink binding

    /// @dev Mismatch branch: a sink that reports anything but the signed recipient is refused with SinkMismatch. The
    ///      call reverts as a whole, so no transfer, execution record or settle call survives it.
    function check_sinkNonSubstitutable(address signedRecipient, address reported, uint128 amount, address relayer)
        public
    {
        vm.assume(reported != signedRecipient);
        (bool ok, bytes4 sel) = _toAnySink(signedRecipient, reported, amount, relayer);
        assert(!ok);
        assert(sel == StealthForwarder.SinkMismatch.selector);
    }

    /// @dev Match branch: a sink that reports exactly the signed recipient only gets past the binding to the stealth
    ///      signature check (an empty signature here). With the branch above this is the full equivalence for sinks
    ///      whose sinkAddress returns normally: SinkMismatch if and only if sinkAddress(params) != w.recipient. A
    ///      reverting sinkAddress is covered by check_sinkRevertPropagates.
    ///      The amount is concrete: with fee 0 it cannot affect the gate, and a symbolic amount inside the EIP-712
    ///      digest times out the replay-map lookup under Halmos 0.3.3 (recipient and relayer stay symbolic).
    function check_sinkBindingIsOnlyGate(address signedRecipient, address relayer) public {
        (bool ok, bytes4 sel) = _toAnySink(signedRecipient, signedRecipient, 1_000e18, relayer);
        assert(!ok);
        assert(sel == ECDSA.BadSignature.selector);
    }

    /// @dev Reverting branch: whatever a sink reverts with in sinkAddress (a symbolic selector and word, which can
    ///      be SinkMismatch or any other error), withdrawToSink reverts with exactly those bytes, settle never runs
    ///      and the withdrawal is not recorded.
    function check_sinkRevertPropagates(bytes4 errSel, bytes32 errWord, address relayer) public {
        (bool ok, bytes memory ret, C181RevertingSink rs, bytes32 digest) =
            _toRevertingSink(errSel, errWord, relayer);
        assert(!ok);
        assert(keccak256(ret) == keccak256(abi.encodePacked(errSel, errWord)));
        assert(rs.settleCalls() == 0);
        assert(fwd.executedAt(digest) == 0);
    }

    function _toRevertingSink(bytes4 errSel, bytes32 errWord, address relayer)
        internal
        returns (bool ok, bytes memory ret, C181RevertingSink rs, bytes32 digest)
    {
        rs = new C181RevertingSink();
        rs.set(errSel, errWord);
        StealthForwarder.Withdrawal memory w = _sinkWithdrawal(address(0xC10E), 1_000e18);
        digest = fwd.hashWithdrawal(w);
        StealthForwarder.Pull memory p;
        Sponsor memory sp;
        vm.prank(relayer);
        (ok, ret) = address(fwd).call(
            abi.encodeCall(StealthForwarder.withdrawToSink, (w, "", p, 0, sp, IStealthSink(address(rs)), ""))
        );
    }

    function _toAnySink(address signedRecipient, address reported, uint128 amount, address relayer)
        internal
        returns (bool ok, bytes4 sel)
    {
        C181AnySink anySink = new C181AnySink();
        anySink.set(reported);
        StealthForwarder.Withdrawal memory w = _sinkWithdrawal(signedRecipient, amount);
        StealthForwarder.Pull memory p;
        Sponsor memory sp;
        vm.prank(relayer);
        bytes memory ret;
        (ok, ret) = address(fwd).call(
            abi.encodeCall(StealthForwarder.withdrawToSink, (w, "", p, 0, sp, IStealthSink(address(anySink)), ""))
        );
        sel = _selector(ret);
    }

    // ------------------------------------------------------------------ 3. StealthDelegate.pull equivalence

    function check_delegatePullEquivalence(address caller, address to, uint128 bal, uint128 amount) public {
        vm.assume(to != address(delegate));
        token.mint(address(delegate), bal);
        uint256 toBefore = token.balanceOf(to);
        vm.assume(toBefore <= type(uint128).max);

        bool wantOk = caller == FWD_FOR_DELEGATE && amount <= bal;
        vm.prank(caller);
        (bool ok, bytes memory ret) =
            address(delegate).call(abi.encodeCall(StealthDelegate.pull, (address(token), to, amount)));

        assert(ok == wantOk);
        if (ok) {
            assert(abi.decode(ret, (bool)));
            assert(token.balanceOf(address(delegate)) == uint256(bal) - amount);
            assert(token.balanceOf(to) == toBefore + amount);
        } else {
            if (caller != FWD_FOR_DELEGATE) assert(_selector(ret) == StealthDelegate.OnlyForwarder.selector);
            assert(token.balanceOf(address(delegate)) == bal);
            assert(token.balanceOf(to) == toBefore);
        }
    }

    // ------------------------------------------------------------------ 4-6. zero stuck ETH

    function check_delegateRejectsEth(address from, uint128 v, address to, uint128 amount) public {
        vm.assume(v != 0 && from != address(delegate));
        vm.deal(from, uint256(v) * 2);
        vm.prank(from);
        (bool a,) = address(delegate).call{value: v}("");
        vm.prank(from);
        (bool b,) =
            address(delegate).call{value: v}(abi.encodeCall(StealthDelegate.pull, (address(token), to, amount)));
        assert(!a && !b);
        assert(address(delegate).balance == 0);
    }

    function check_forwarderRejectsEth(address from, uint128 v) public {
        vm.assume(v != 0 && from != address(fwd));
        vm.deal(from, v);
        vm.prank(from);
        (bool ok,) = address(fwd).call{value: v}("");
        assert(!ok);
        assert(address(fwd).balance == 0);
    }

    function check_tankEthFullyWithdrawable(uint64 depA, uint64 depB, uint32 gasUsed, uint128 maxCharge, bytes32 d)
        public
    {
        vm.assume(tx.gasprice <= type(uint40).max);
        _depositBoth(depA, depB);
        _settleAndDrain(depA, depB, gasUsed, maxCharge, _voucher(INTEGRATOR, maxCharge, type(uint40).max, d), d);
    }

    function _depositBoth(uint256 depA, uint256 depB) internal {
        assert(address(tank).balance == 0);
        vm.deal(INTEGRATOR, depA);
        vm.deal(INTEGRATOR_B, depB);
        vm.prank(INTEGRATOR);
        tank.depositEth{value: depA}(INTEGRATOR);
        vm.prank(INTEGRATOR_B);
        tank.depositEth{value: depB}(INTEGRATOR_B);
    }

    function _settleAndDrain(
        uint256 depA,
        uint256 depB,
        uint256 gasUsed,
        uint256 maxCharge,
        Sponsor memory sp,
        bytes32 d
    ) internal {
        // The voucher cap (uint40 max) is never below the gas price here, so the model is the charge
        // min((gas + overhead) * gasprice, maxCharge): settle succeeds exactly when the deposit covers it and moves
        // exactly that much, and any other outcome (BadVoucher, OnlyForwarder, a wrong charge) fails the check.
        uint256 gp = tx.gasprice;
        (bool wantOk, uint256 want) = _modelSettle(depA, gasUsed, gp, gp, maxCharge);
        (bool settled, bytes memory ret) = address(tank).call(abi.encodeCall(GasTank.settle, (sp, d, RELAYER, gasUsed)));
        assert(settled == wantOk);
        if (settled) assert(tank.owedEth(RELAYER) == want);
        else assert(_selector(ret) == GasTank.NoCredits.selector && tank.owedEth(RELAYER) == 0);

        uint256 owed = tank.owedEth(RELAYER);
        assert(address(tank).balance == _ethCredits(INTEGRATOR) + _ethCredits(INTEGRATOR_B) + owed);
        assert(owed + _ethCredits(INTEGRATOR) == depA);
        assert(_ethCredits(INTEGRATOR_B) == depB);

        vm.prank(INTEGRATOR);
        tank.requestRefund();
        vm.prank(INTEGRATOR_B);
        tank.requestRefund();
        vm.warp(START + tank.REFUND_DELAY());
        uint256 aBefore = INTEGRATOR.balance;
        uint256 bBefore = INTEGRATOR_B.balance;
        uint256 rBefore = RELAYER.balance;
        uint256 creditsA = _ethCredits(INTEGRATOR);
        vm.prank(INTEGRATOR);
        tank.refund();
        vm.prank(INTEGRATOR_B);
        tank.refund();
        vm.prank(RELAYER);
        tank.claim();

        assert(address(tank).balance == 0);
        assert(INTEGRATOR.balance - aBefore == creditsA);
        assert(RELAYER.balance - rBefore == owed);
        assert(INTEGRATOR_B.balance - bBefore == depB);
    }
}
