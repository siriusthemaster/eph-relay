// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Base} from "./Base.t.sol";
import {StealthForwarder, Sponsor} from "../src/StealthForwarder.sol";
import {GasTank} from "../src/GasTank.sol";
import {RelayerParams} from "../src/RelayerParams.sol";

contract GasTankTest is Base {
    function setUp() public override {
        super.setUp();
        _register(relayer);
        _goLiveEth();
        vm.txGasPrice(10 gwei);
    }

    function _signedPlain(uint256 amount) internal returns (StealthForwarder.Withdrawal memory w, bytes memory sig, bytes32 d) {
        vm.signAndAttachDelegation(address(delegate), stealthPk);
        w = _w(address(plain), amount, 0);
        sig = _signW(w);
        d = fwd.hashWithdrawal(w);
    }

    function _buyEph(uint256 ephIn) internal returns (uint256 credits) {
        _enableEphCredits();
        _seedOracle();
        vm.startPrank(integrator);
        eph.approve(address(tank), type(uint256).max);
        credits = tank.buyWithEph(integrator, ephIn, 0);
        vm.stopPrank();
    }

    // ------------------------------------------------------------ ETH credits

    function test_sponsored_ethCredits_userPaysNothing() public {
        vm.prank(integrator);
        tank.depositEth{value: 1 ether}(integrator);
        (StealthForwarder.Withdrawal memory w, bytes memory sig, bytes32 d) = _signedPlain(1_000e6);
        Sponsor memory sp = _sponsor(d, 0, 0.01 ether);
        vm.prank(relayer);
        fwd.withdraw(w, sig, _delegatePull(), 0, sp);
        assertEq(plain.balanceOf(recipient), 1_000e6, "full amount, no fee in the token");
        uint256 owed = tank.owedEth(relayer);
        assertGt(owed, 0);
        assertLe(owed, 0.01 ether);
        (uint256 ethCredits,,,,) = tank.accounts(integrator);
        assertEq(ethCredits, 1 ether - owed);
        uint256 before = relayer.balance;
        vm.prank(relayer);
        tank.claim();
        assertEq(relayer.balance - before, owed);
        emit log_named_uint("sponsored credits charged (wei at 10 gwei)", owed);
    }

    function test_sponsored_chargeCappedByVoucher() public {
        vm.prank(integrator);
        tank.depositEth{value: 1 ether}(integrator);
        (StealthForwarder.Withdrawal memory w, bytes memory sig, bytes32 d) = _signedPlain(1_000e6);
        Sponsor memory sp = _sponsor(d, 0, 1 gwei);
        vm.prank(relayer);
        fwd.withdraw(w, sig, _delegatePull(), 0, sp);
        assertEq(tank.owedEth(relayer), 1 gwei);
    }

    function test_sponsored_noCredits() public {
        (StealthForwarder.Withdrawal memory w, bytes memory sig, bytes32 d) = _signedPlain(1_000e6);
        Sponsor memory sp = _sponsor(d, 0, 0.01 ether);
        vm.prank(relayer);
        vm.expectRevert(GasTank.NoCredits.selector);
        fwd.withdraw(w, sig, _delegatePull(), 0, sp);
    }

    function test_sponsored_badVoucher() public {
        vm.prank(integrator);
        tank.depositEth{value: 1 ether}(integrator);
        (StealthForwarder.Withdrawal memory w, bytes memory sig, bytes32 d) = _signedPlain(1_000e6);
        Sponsor memory sp = _sponsor(d, 0, 0.01 ether);
        sp.maxChargeWei = 1 ether; // relayer edits the voucher
        vm.prank(relayer);
        vm.expectRevert(GasTank.BadVoucher.selector);
        fwd.withdraw(w, sig, _delegatePull(), 0, sp);
    }

    function test_sponsored_voucherBoundToWithdrawal() public {
        vm.prank(integrator);
        tank.depositEth{value: 1 ether}(integrator);
        (StealthForwarder.Withdrawal memory w, bytes memory sig,) = _signedPlain(1_000e6);
        Sponsor memory sp = _sponsor(keccak256("another withdrawal"), 0, 0.01 ether);
        vm.prank(relayer);
        vm.expectRevert(GasTank.BadVoucher.selector);
        fwd.withdraw(w, sig, _delegatePull(), 0, sp);
    }

    function test_sponsored_gasPriceCap() public {
        vm.prank(integrator);
        tank.depositEth{value: 1 ether}(integrator);
        (StealthForwarder.Withdrawal memory w, bytes memory sig, bytes32 d) = _signedPlain(1_000e6);
        Sponsor memory sp = _sponsor(d, 0, 0.01 ether);
        vm.txGasPrice(101 gwei);
        vm.prank(relayer);
        vm.expectRevert(GasTank.GasPriceAboveCap.selector);
        fwd.withdraw(w, sig, _delegatePull(), 0, sp);
    }

    function test_sponsored_voucherExpired() public {
        vm.prank(integrator);
        tank.depositEth{value: 1 ether}(integrator);
        (StealthForwarder.Withdrawal memory w, bytes memory sig, bytes32 d) = _signedPlain(1_000e6);
        Sponsor memory sp = _sponsor(d, 0, 0.01 ether);
        _skip(1 hours + 1);
        vm.prank(relayer);
        vm.expectRevert(GasTank.VoucherExpired.selector);
        fwd.withdraw(w, sig, _delegatePull(), 0, sp);
    }

    function test_sponsored_mustBeFree() public {
        vm.prank(integrator);
        tank.depositEth{value: 1 ether}(integrator);
        vm.signAndAttachDelegation(address(delegate), stealthPk);
        StealthForwarder.Withdrawal memory w = _w(address(plain), 1_000e6, 10e6);
        bytes memory sig = _signW(w);
        Sponsor memory sp = _sponsor(fwd.hashWithdrawal(w), 0, 0.01 ether);
        vm.prank(relayer);
        vm.expectRevert(StealthForwarder.SponsoredMustBeFree.selector);
        fwd.withdraw(w, sig, _delegatePull(), 1e6, sp);
    }

    function test_sponsored_needsBondedRelayer() public {
        vm.prank(integrator);
        tank.depositEth{value: 1 ether}(integrator);
        (StealthForwarder.Withdrawal memory w, bytes memory sig, bytes32 d) = _signedPlain(1_000e6);
        Sponsor memory sp = _sponsor(d, 0, 0.01 ether);
        vm.prank(relayer2); // not registered
        vm.expectRevert(StealthForwarder.RelayerNotActive.selector);
        fwd.withdraw(w, sig, _delegatePull(), 0, sp);
    }

    function test_sponsored_delegatedSignerKey() public {
        uint256 hotPk = 0x1234;
        vm.prank(integrator);
        tank.setSigner(vm.addr(hotPk));
        vm.prank(integrator);
        tank.depositEth{value: 1 ether}(integrator);
        (StealthForwarder.Withdrawal memory w, bytes memory sig, bytes32 d) = _signedPlain(1_000e6);
        Sponsor memory sp = _sponsor(d, 0, 0.01 ether);
        sp.signature = _sign(hotPk, tank.hashVoucher(sp, d));
        vm.prank(relayer);
        fwd.withdraw(w, sig, _delegatePull(), 0, sp);
        assertGt(tank.owedEth(relayer), 0);
    }

    function test_settle_onlyForwarder() public {
        Sponsor memory sp;
        vm.expectRevert(GasTank.OnlyForwarder.selector);
        tank.settle(sp, bytes32(0), relayer, 1);
    }

    // ------------------------------------------------------------ EPH credits

    function test_buyWithEph_twapMinusHaircut() public {
        uint256 credits = _buyEph(1_000_000e18);
        // 1,000,000 EPH * 2e10 wei = 0.02 ETH of value, minus the 30% haircut = 0.014 ETH of credits
        assertEq(credits, 0.014 ether);
        (, uint256 ephCredits, uint256 reserve,,) = tank.accounts(integrator);
        assertEq(ephCredits, 0.014 ether);
        assertEq(reserve, 1_000_000e18);
    }

    function test_ephCredits_rateLockedAfterPurchase() public {
        _buyEph(1_000_000e18);
        // The market moves 5x after purchase. Credits do not change and the payout rate does not change.
        spot.set(PRICE * 5);
        for (uint256 i = 0; i < 40; i++) {
            _skip(60);
            oracle.poke();
        }
        (StealthForwarder.Withdrawal memory w, bytes memory sig, bytes32 d) = _signedPlain(1_000e6);
        Sponsor memory sp = _sponsor(d, 1, 0.001 ether);
        vm.prank(relayer);
        fwd.withdraw(w, sig, _delegatePull(), 0, sp);
        (, uint256 ephCredits, uint256 reserve,,) = tank.accounts(integrator);
        uint256 used = 0.014 ether - ephCredits;
        uint256 paid = tank.owedEph(relayer);
        assertEq(reserve, 1_000_000e18 - paid);
        // paid / used == reserve0 / credits0
        assertApproxEqRel(paid * 0.014 ether, used * 1_000_000e18, 1e9);
    }

    function test_ephCredits_tankNeverOwesMoreThanReserve() public {
        _buyEph(1_000_000e18);
        // Spend everything in many small withdrawals.
        vm.signAndAttachDelegation(address(delegate), stealthPk);
        for (uint256 i = 0; i < 6; i++) {
            StealthForwarder.Withdrawal memory w = _w(address(plain), 1e6, 0);
            w.nonce = 100 + i;
            bytes memory sig = _signW(w);
            Sponsor memory sp = _sponsor(fwd.hashWithdrawal(w), 1, 0.0025 ether);
            (, uint256 left,,,) = tank.accounts(integrator);
            vm.prank(relayer);
            if (left < 0.0025 ether && left < 3e15) {
                // Final withdrawals may not fit; that must revert, never overdraw.
                try fwd.withdraw(w, sig, _delegatePull(), 0, sp) {} catch {}
            } else {
                fwd.withdraw(w, sig, _delegatePull(), 0, sp);
            }
        }
        (, uint256 credits, uint256 reserve,,) = tank.accounts(integrator);
        assertEq(eph.balanceOf(address(tank)), reserve + tank.owedEph(relayer));
        if (credits == 0) assertEq(reserve, 0);
    }

    function test_buyWithEph_slippage() public {
        _enableEphCredits();
        _seedOracle();
        vm.startPrank(integrator);
        eph.approve(address(tank), type(uint256).max);
        vm.expectRevert(GasTank.Slippage.selector);
        tank.buyWithEph(integrator, 1_000_000e18, 0.015 ether);
        vm.stopPrank();
    }

    function test_buyWithEph_dailyCap() public {
        _enableEphCredits();
        _seedOracle();
        vm.startPrank(integrator);
        eph.approve(address(tank), type(uint256).max);
        // cap is 1 ETH of credits per day; 0.014 ETH per 1M EPH
        tank.buyWithEph(integrator, 71_000_000e18, 0);
        vm.expectRevert(GasTank.DailyCapReached.selector);
        tank.buyWithEph(integrator, 1_000_000e18, 0);
        vm.stopPrank();
    }

    function test_buyWithEph_needsOracleHistory() public {
        _enableEphCredits();
        vm.startPrank(integrator);
        eph.approve(address(tank), type(uint256).max);
        vm.expectRevert();
        tank.buyWithEph(integrator, 1e18, 0);
        vm.stopPrank();
    }

    // ------------------------------------------------------------ launch gates (decision 5)

    function test_ephCredits_disabledAtLaunch() public {
        _seedOracle();
        vm.startPrank(integrator);
        eph.approve(address(tank), type(uint256).max);
        vm.expectRevert(GasTank.EphCreditsClosed.selector);
        tank.buyWithEph(integrator, 1e18, 0);
        vm.stopPrank();
    }

    function test_ephCredits_voteCannotBeatTheOneMonthGate() public {
        // ETH credits went live in setUp. Queue the enable vote now and try to execute it as soon as the timelock allows.
        vm.prank(gov);
        bytes32 id = params.queue(RelayerParams.Kind.SET_EPH_CREDITS, 0, address(0), 1, 0);
        _skip(2 days);
        vm.expectRevert(RelayerParams.EphCreditsTooEarly.selector);
        params.execute(id);
        _skip(27 days); // 29 days after go-live plus a bit: still early
        vm.expectRevert(RelayerParams.EphCreditsTooEarly.selector);
        params.execute(id);
        _skip(1 days + 1);
        params.execute(id);
        assertTrue(params.ephCreditsOpen());
    }

    function test_ephCredits_cannotQueueEnableBeforeEthLive() public {
        RelayerParams fresh = new RelayerParams(gov, bountyPool, 2 days, 30 days, false);
        vm.prank(gov);
        vm.expectRevert(RelayerParams.EthNotLive.selector);
        fresh.queue(RelayerParams.Kind.SET_EPH_CREDITS, 0, address(0), 1, 0);
    }

    function test_ephCredits_voteCanDisableAgain() public {
        _buyEph(1_000_000e18);
        vm.prank(gov);
        bytes32 id = params.queue(RelayerParams.Kind.SET_EPH_CREDITS, 0, address(0), 0, 0);
        _skip(2 days);
        params.execute(id);
        assertFalse(params.ephCreditsOpen());
        vm.startPrank(integrator);
        vm.expectRevert(GasTank.EphCreditsClosed.selector);
        tank.buyWithEph(integrator, 1e18, 0);
        vm.stopPrank();
        // credits already bought stay usable
        (StealthForwarder.Withdrawal memory w, bytes memory sig, bytes32 d) = _signedPlain(1_000e6);
        Sponsor memory sp = _sponsor(d, 1, 0.001 ether);
        vm.prank(relayer);
        fwd.withdraw(w, sig, _delegatePull(), 0, sp);
        assertGt(tank.owedEph(relayer), 0);
    }

    function test_ethCredits_depositBeforeGoLiveReverts() public {
        RelayerParams p2 = new RelayerParams(gov, bountyPool, 2 days, 30 days, false);
        GasTank t2 = new GasTank(address(eph), p2, address(fwd), tank.oracle());
        vm.prank(integrator);
        vm.expectRevert(GasTank.EthCreditsNotLive.selector);
        t2.depositEth{value: 1 ether}(integrator);
    }

    function test_goLive_onlyOnce_andOnlyViaTimelock() public {
        vm.prank(gov);
        vm.expectRevert(RelayerParams.AlreadyLive.selector);
        params.queue(RelayerParams.Kind.GO_LIVE_ETH, 0, address(0), 0, 0);
        assertEq(params.ethCreditsLiveAt(), _now());
    }

    // ------------------------------------------------------------ refunds and claims

    function test_refund_isDelayed() public {
        _buyEph(1_000_000e18);
        vm.prank(integrator);
        tank.depositEth{value: 1 ether}(integrator);
        vm.prank(integrator);
        tank.requestRefund();
        vm.prank(integrator);
        vm.expectRevert(GasTank.RefundNotReady.selector);
        tank.refund();
        _skip(1 days);
        uint256 e0 = integrator.balance;
        uint256 p0 = eph.balanceOf(integrator);
        vm.prank(integrator);
        tank.refund();
        assertEq(integrator.balance - e0, 1 ether);
        assertEq(eph.balanceOf(integrator) - p0, 1_000_000e18);
    }

    function test_refund_requestTwiceReverts() public {
        vm.prank(integrator);
        tank.requestRefund();
        vm.prank(integrator);
        vm.expectRevert(GasTank.RefundPending.selector);
        tank.requestRefund();
    }

    function test_claim_emptyIsNoop() public {
        vm.prank(relayer2);
        tank.claim();
        assertEq(tank.owedEth(relayer2), 0);
    }
}
