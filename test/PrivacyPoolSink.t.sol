// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Base} from "./Base.t.sol";
import {StealthForwarder, Sponsor} from "../src/StealthForwarder.sol";
import {RelayerParams} from "../src/RelayerParams.sol";
import {IStealthSink} from "../src/sinks/IStealthSink.sol";
import {PrivacyPoolsSink, PPForwarder} from "../src/sinks/PrivacyPoolsSink.sol";
import {MockPPEntrypoint} from "./mocks/MockPPEntrypoint.sol";

/// @notice Withdraw from a stealth address straight into a Privacy Pools deposit, through the relay.
contract PrivacyPoolSinkTest is Base {
    MockPPEntrypoint ep;
    PrivacyPoolsSink sink;
    uint256 constant PRE = 0x1234;

    function setUp() public override {
        super.setUp();
        ep = new MockPPEntrypoint();
        sink = new PrivacyPoolsSink(address(ep));
    }

    function _params(uint256 pre) internal view returns (bytes memory) {
        return abi.encode(pre, stealth);
    }

    function _wToSink(address token, uint256 amount, uint256 maxFee, uint256 pre)
        internal
        view
        returns (StealthForwarder.Withdrawal memory w)
    {
        w = _w(token, amount, maxFee);
        w.recipient = sink.sinkAddress(_params(pre));
    }

    function test_permit_withdrawIntoPool() public {
        StealthForwarder.Withdrawal memory w = _wToSink(address(eph), 10_000e18, 100e18, PRE);
        bytes memory sig = _signW(w);
        StealthForwarder.Pull memory p = _permitPull(w.amount);
        uint256 relayerBefore = eph.balanceOf(relayer);
        vm.prank(relayer);
        fwd.withdrawToSink(w, sig, p, 80e18, _noSponsor(), sink, _params(PRE));
        emit log_named_uint("withdrawToSink EPH permit into mock entrypoint (call gas)", vm.lastCallGas().gasTotalUsed);
        assertEq(ep.notes(PRE, address(eph)), 10_000e18 - 80e18, "net amount deposited under the signed precommitment");
        assertEq(ep.depositor(PRE), w.recipient, "depositor is the per-payment clone, not the stealth address");
        assertEq(eph.balanceOf(w.recipient), 0, "clone left empty");
        assertEq(eph.balanceOf(address(fwd)), 0);
        assertEq(eph.balanceOf(address(sink)), 0);
        assertEq(eph.balanceOf(relayer) - relayerBefore, 80e18);
        assertEq(eph.balanceOf(stealth), 40_000e18);
    }

    function test_delegate_withdrawIntoPool() public {
        vm.signAndAttachDelegation(address(delegate), stealthPk);
        StealthForwarder.Withdrawal memory w = _wToSink(address(plain), 500e6, 0, PRE);
        bytes memory sig = _signW(w);
        vm.prank(relayer);
        fwd.withdrawToSink(w, sig, _delegatePull(), 0, _noSponsor(), sink, _params(PRE));
        assertEq(ep.notes(PRE, address(plain)), 500e6);
    }

    function test_permit2_withdrawIntoPool() public {
        vm.prank(stealth);
        plain.approve(permit2, type(uint256).max);
        StealthForwarder.Withdrawal memory w = _wToSink(address(plain), 500e6, 5e6, PRE);
        bytes memory sig = _signW(w);
        StealthForwarder.Pull memory p = _permit2Pull(address(plain), w.amount, w.maxFee, 7);
        vm.prank(relayer);
        fwd.withdrawToSink(w, sig, p, 5e6, _noSponsor(), sink, _params(PRE));
        assertEq(ep.notes(PRE, address(plain)), 495e6);
        assertEq(plain.balanceOf(relayer), 5e6);
    }

    function test_revert_relayerSwapsPrecommitment() public {
        StealthForwarder.Withdrawal memory w = _wToSink(address(eph), 1_000e18, 0, PRE);
        bytes memory sig = _signW(w);
        StealthForwarder.Pull memory p = _permitPull(w.amount);
        vm.prank(relayer);
        vm.expectRevert(StealthForwarder.SinkMismatch.selector);
        fwd.withdrawToSink(w, sig, p, 0, _noSponsor(), sink, _params(0xBAD));
    }

    function test_revert_relayerSwapsRecovery() public {
        StealthForwarder.Withdrawal memory w = _wToSink(address(eph), 1_000e18, 0, PRE);
        bytes memory sig = _signW(w);
        StealthForwarder.Pull memory p = _permitPull(w.amount);
        vm.prank(relayer);
        vm.expectRevert(StealthForwarder.SinkMismatch.selector);
        fwd.withdrawToSink(w, sig, p, 0, _noSponsor(), sink, abi.encode(PRE, relayer));
    }

    function test_revert_otherSink() public {
        PrivacyPoolsSink other = new PrivacyPoolsSink(address(new MockPPEntrypoint()));
        StealthForwarder.Withdrawal memory w = _wToSink(address(eph), 1_000e18, 0, PRE);
        bytes memory sig = _signW(w);
        StealthForwarder.Pull memory p = _permitPull(w.amount);
        vm.prank(relayer);
        vm.expectRevert(StealthForwarder.SinkMismatch.selector);
        fwd.withdrawToSink(w, sig, p, 0, _noSponsor(), IStealthSink(address(other)), _params(PRE));
    }

    function test_revert_plainRecipientIsNotASink() public {
        StealthForwarder.Withdrawal memory w = _w(address(eph), 1_000e18, 0); // signed for a public recipient
        bytes memory sig = _signW(w);
        StealthForwarder.Pull memory p = _permitPull(w.amount);
        vm.prank(relayer);
        vm.expectRevert(StealthForwarder.SinkMismatch.selector);
        fwd.withdrawToSink(w, sig, p, 0, _noSponsor(), sink, _params(PRE));
    }

    function test_revert_tamperedRecipientBreaksSignature() public {
        StealthForwarder.Withdrawal memory w = _wToSink(address(eph), 1_000e18, 0, PRE);
        bytes memory sig = _signW(w);
        StealthForwarder.Pull memory p = _permitPull(w.amount);
        w.recipient = sink.sinkAddress(_params(0xBAD));
        vm.prank(relayer);
        vm.expectRevert(StealthForwarder.BadSigner.selector);
        fwd.withdrawToSink(w, sig, p, 0, _noSponsor(), sink, _params(0xBAD));
    }

    function test_depositFailureRevertsWholeWithdrawal() public {
        ep.setFail(true);
        StealthForwarder.Withdrawal memory w = _wToSink(address(eph), 1_000e18, 10e18, PRE);
        bytes memory sig = _signW(w);
        StealthForwarder.Pull memory p = _permitPull(w.amount);
        uint256 relayerBefore = eph.balanceOf(relayer);
        vm.prank(relayer);
        vm.expectRevert(MockPPEntrypoint.Forced.selector);
        fwd.withdrawToSink(w, sig, p, 10e18, _noSponsor(), sink, _params(PRE));
        assertEq(eph.balanceOf(stealth), 50_000e18, "nothing moved");
        assertEq(eph.balanceOf(relayer), relayerBefore, "relayer not paid");
        assertEq(fwd.executedAt(fwd.hashWithdrawal(w)), 0, "not marked executed, can be retried");
        ep.setFail(false);
        vm.prank(relayer);
        fwd.withdrawToSink(w, sig, p, 10e18, _noSponsor(), sink, _params(PRE));
        assertEq(ep.notes(PRE, address(eph)), 990e18);
    }

    function test_revert_replayIntoPool() public {
        StealthForwarder.Withdrawal memory w = _wToSink(address(eph), 1_000e18, 0, PRE);
        bytes memory sig = _signW(w);
        StealthForwarder.Pull memory p = _permitPull(w.amount);
        vm.prank(relayer);
        fwd.withdrawToSink(w, sig, p, 0, _noSponsor(), sink, _params(PRE));
        vm.prank(relayer);
        vm.expectRevert(StealthForwarder.AlreadyExecuted.selector);
        fwd.withdrawToSink(w, sig, p, 0, _noSponsor(), sink, _params(PRE));
    }

    function test_strayFundsAtCloneGoToPoolNotRelayer() public {
        // Someone (or a mistaken plain withdraw) already sent tokens to the clone address.
        StealthForwarder.Withdrawal memory w = _wToSink(address(plain), 100e6, 0, PRE);
        plain.mint(w.recipient, 1e6);
        vm.signAndAttachDelegation(address(delegate), stealthPk);
        bytes memory sig = _signW(w);
        vm.prank(relayer);
        fwd.withdrawToSink(w, sig, _delegatePull(), 0, _noSponsor(), sink, _params(PRE));
        assertEq(ep.notes(PRE, address(plain)), 101e6);
    }

    function test_onlyRecoveryCanRefundFromClone() public {
        StealthForwarder.Withdrawal memory w = _wToSink(address(plain), 100e6, 0, PRE);
        sink.deploy(_params(PRE));
        plain.mint(w.recipient, 3e6);
        vm.prank(relayer);
        vm.expectRevert(PPForwarder.OnlyRecovery.selector);
        PPForwarder(payable(w.recipient)).refund(address(plain));
        vm.prank(stealth);
        PPForwarder(payable(w.recipient)).refund(address(plain));
        assertEq(plain.balanceOf(stealth), 1_003e6);
    }

    function test_revert_twoSinkWithdrawalsInOneTx() public {
        vm.signAndAttachDelegation(address(delegate), stealthPk);
        SinkDouble d = new SinkDouble();
        StealthForwarder.Withdrawal memory a = _wToSink(address(plain), 100e6, 0, PRE);
        StealthForwarder.Withdrawal memory b = _wToSink(address(plain), 100e6, 0, PRE + 1);
        b.nonce = 2;
        bytes memory sa = _signW(a);
        bytes memory sb = _signW(b);
        vm.expectRevert(StealthForwarder.OneWithdrawalPerTx.selector);
        d.run(fwd, a, sa, b, sb, _delegatePull(), sink, _params(PRE), _params(PRE + 1));
    }

    // ------------------------------------------------------------ sponsored (gas tank pays, user pays nothing)

    function test_sponsored_withdrawIntoPool_meteredIncludesDeposit() public {
        _register(relayer);
        _goLiveEth();
        vm.txGasPrice(10 gwei);
        vm.prank(integrator);
        tank.depositEth{value: 1 ether}(integrator);
        vm.signAndAttachDelegation(address(delegate), stealthPk);

        StealthForwarder.Withdrawal memory w = _wToSink(address(plain), 1_000e6, 0, PRE);
        bytes memory sig = _signW(w);
        bytes32 d = fwd.hashWithdrawal(w);
        Sponsor memory sp = _sponsor(d, 0, 0.01 ether);
        vm.prank(relayer);
        fwd.withdrawToSink(w, sig, _delegatePull(), 0, sp, sink, _params(PRE));
        uint256 sinkOwed = tank.owedEth(relayer);
        assertEq(ep.notes(PRE, address(plain)), 1_000e6, "full amount into the pool");
        assertGt(sinkOwed, 0);
        assertLe(sinkOwed, 0.01 ether);
        emit log_named_uint("sponsored withdrawToSink charge (wei at 10 gwei)", sinkOwed);
    }

    function test_sponsored_feeMustBeZero() public {
        _register(relayer);
        StealthForwarder.Withdrawal memory w = _wToSink(address(eph), 1_000e18, 10e18, PRE);
        bytes memory sig = _signW(w);
        StealthForwarder.Pull memory p = _permitPull(w.amount);
        Sponsor memory sp = _sponsor(fwd.hashWithdrawal(w), 0, 0.01 ether);
        vm.prank(relayer);
        vm.expectRevert(StealthForwarder.SponsoredMustBeFree.selector);
        fwd.withdrawToSink(w, sig, p, 1e18, sp, sink, _params(PRE));
    }

    function testFuzz_conservationIntoPool(uint256 amount, uint256 fee) public {
        amount = bound(amount, 1, 50_000e18);
        uint256 cap = amount * params.get(RelayerParams.Param.MAX_FEE_BPS) / 10_000;
        fee = bound(fee, 0, cap);
        StealthForwarder.Withdrawal memory w = _wToSink(address(eph), amount, fee, PRE);
        bytes memory sig = _signW(w);
        StealthForwarder.Pull memory p = _permitPull(w.amount);
        uint256 relayerBefore = eph.balanceOf(relayer);
        vm.prank(relayer);
        fwd.withdrawToSink(w, sig, p, fee, _noSponsor(), sink, _params(PRE));
        assertEq(ep.notes(PRE, address(eph)) + (eph.balanceOf(relayer) - relayerBefore), amount);
        assertEq(eph.balanceOf(stealth), 50_000e18 - amount);
    }
}

contract SinkDouble {
    function run(
        StealthForwarder f,
        StealthForwarder.Withdrawal calldata a,
        bytes calldata sa,
        StealthForwarder.Withdrawal calldata b,
        bytes calldata sb,
        StealthForwarder.Pull calldata p,
        IStealthSink s,
        bytes calldata pa,
        bytes calldata pb
    ) external {
        Sponsor memory none;
        f.withdrawToSink(a, sa, p, 0, none, s, pa);
        f.withdrawToSink(b, sb, p, 0, none, s, pb);
    }
}
