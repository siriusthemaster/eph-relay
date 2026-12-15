// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Base} from "./Base.t.sol";
import {MockSpot} from "./mocks/Mocks.sol";
import {RelayerParams} from "../src/RelayerParams.sol";
import {RelayerRegistry} from "../src/RelayerRegistry.sol";
import {StealthForwarder, Sponsor, IRegistryView, IGasTank} from "../src/StealthForwarder.sol";
import {StealthDelegate} from "../src/StealthDelegate.sol";
import {GasTank, ITwap} from "../src/GasTank.sol";
import {SampledTwapOracle, ISpotSource} from "../src/oracle/SampledTwapOracle.sol";
import {ISignatureTransfer} from "../src/interfaces/IExternal.sol";

contract ReplaceableOracleTest is Base {
    function setUp() public override {
        super.setUp();
        _register(relayer);
        _goLiveEth();
    }

    function _newOracle(uint256 price) internal returns (SampledTwapOracle o) {
        MockSpot s = new MockSpot();
        s.set(price);
        o = new SampledTwapOracle(ISpotSource(address(s)), 60, 30 minutes, 2 hours, 1000);
    }

    function _seed(SampledTwapOracle o) internal {
        o.poke();
        for (uint256 i = 0; i < 31; i++) {
            _skip(60);
            o.poke();
        }
    }

    function _queueOracle(address target) internal returns (bytes32 id) {
        vm.prank(gov);
        id = params.queue(RelayerParams.Kind.SET_ORACLE, 0, target, 0, bytes32(0));
    }

    function test_oracle_isReplaceableOnlyAfterTimelock() public {
        SampledTwapOracle o2 = _newOracle(PRICE * 2);
        address before = address(tank.oracle());
        bytes32 id = _queueOracle(address(o2));
        assertEq(address(tank.oracle()), before, "queueing changes nothing");
        _skip(2 days - 1);
        vm.expectRevert(RelayerParams.TooEarly.selector);
        params.execute(id);
        _skip(1);
        vm.expectEmit(true, false, false, false, address(tank));
        emit GasTank.OracleSet(address(o2));
        params.execute(id); // anyone may execute
        assertEq(address(tank.oracle()), address(o2));
    }

    function test_oracle_onlyGovernorQueues_onlyParamsSets() public {
        SampledTwapOracle o2 = _newOracle(PRICE);
        vm.expectRevert(RelayerParams.NotGovernor.selector);
        params.queue(RelayerParams.Kind.SET_ORACLE, 0, address(o2), 0, bytes32(0));
        vm.expectRevert(GasTank.OnlyParams.selector);
        tank.setOracle(ITwap(address(o2)));
        vm.prank(gov);
        vm.expectRevert(GasTank.OnlyParams.selector);
        tank.setOracle(ITwap(address(o2))); // not even the governor can skip the timelock
    }

    function test_oracle_badTargetsRejected() public {
        vm.startPrank(gov);
        vm.expectRevert(RelayerParams.BadTarget.selector);
        params.queue(RelayerParams.Kind.SET_ORACLE, 0, address(0), 0, bytes32(0));
        vm.expectRevert(RelayerParams.BadTarget.selector);
        params.queue(RelayerParams.Kind.SET_ORACLE, 0, makeAddr("an EOA"), 0, bytes32(0));
        vm.stopPrank();
    }

    function test_oracle_needsWiredTank() public {
        RelayerParams fresh = new RelayerParams(gov, bountyPool, 2 days, 30 days, false);
        SampledTwapOracle o2 = _newOracle(PRICE);
        vm.prank(gov);
        vm.expectRevert(RelayerParams.TankNotWired.selector);
        fresh.queue(RelayerParams.Kind.SET_ORACLE, 0, address(o2), 0, bytes32(0));
    }

    function test_wireTank_onceAndOnlyDeployer() public {
        vm.expectRevert(RelayerParams.AlreadyWired.selector);
        params.wireTank(address(0xBEEF)); // this test contract deployed params but the tank is already wired
        RelayerParams fresh = new RelayerParams(gov, bountyPool, 2 days, 30 days, false);
        vm.prank(gov);
        vm.expectRevert(RelayerParams.AlreadyWired.selector);
        fresh.wireTank(address(tank));
        fresh.wireTank(address(tank));
        vm.expectRevert(RelayerParams.AlreadyWired.selector);
        fresh.wireTank(address(tank));
    }

    function test_oracle_cancelBeforeExecution() public {
        SampledTwapOracle o2 = _newOracle(PRICE);
        bytes32 id = _queueOracle(address(o2));
        vm.prank(gov);
        params.cancel(id);
        _skip(2 days);
        vm.expectRevert(RelayerParams.UnknownProposal.selector);
        params.execute(id);
    }

    function test_oracle_replacementSwitchesEphCreditsOff_andNewPriceApplies() public {
        // Open EPH credits with the original oracle and buy once.
        _enableEphCredits();
        _seedOracle();
        vm.startPrank(integrator);
        eph.approve(address(tank), type(uint256).max);
        uint256 c1 = tank.buyWithEph(integrator, 1_000_000e18, 0);
        vm.stopPrank();
        assertTrue(params.ephCreditsOpen());

        // Replace the oracle with one that sees a price twice as high.
        SampledTwapOracle o2 = _newOracle(PRICE * 2);
        bytes32 id = _queueOracle(address(o2));
        _skip(2 days);
        params.execute(id);
        assertEq(address(tank.oracle()), address(o2));
        assertFalse(params.ephCreditsOpen(), "a new oracle never inherits an open switch");
        vm.prank(integrator);
        vm.expectRevert(GasTank.EphCreditsClosed.selector);
        tank.buyWithEph(integrator, 1e18, 0);

        // Credits already bought stay (nothing was touched), and a separate timelocked vote reopens purchases.
        (, uint256 ephCredits,,,) = tank.accounts(integrator);
        assertEq(ephCredits, c1);
        vm.prank(gov);
        bytes32 id2 = params.queue(RelayerParams.Kind.SET_EPH_CREDITS, 0, address(0), 1, bytes32(0));
        _skip(2 days);
        params.execute(id2);
        assertTrue(params.ephCreditsOpen());
        _seed(o2);
        vm.prank(integrator);
        uint256 c2 = tank.buyWithEph(integrator, 1_000_000e18, 0);
        assertApproxEqRel(c2, c1 * 2, 0.01e18, "the new oracle's price is used");
    }

    function test_oracle_replacementDoesNotBreakEthCredits() public {
        SampledTwapOracle o2 = _newOracle(PRICE);
        bytes32 id = _queueOracle(address(o2));
        _skip(2 days);
        params.execute(id);
        vm.prank(integrator);
        tank.depositEth{value: 1 ether}(integrator);
        (uint256 ethCredits,,,,) = tank.accounts(integrator);
        assertEq(ethCredits, 1 ether);
    }
}

contract EthCreditsOnlyTest is Base {
    function _deployEthOnly(bool withOracle) internal {
        params = new RelayerParams(gov, bountyPool, 2 days, 30 days, true);
        fwd = new StealthForwarder(params, ISignatureTransfer(permit2));
        registry = new RelayerRegistry(address(eph), params, fwd);
        tank = new GasTank(address(eph), params, address(fwd), ITwap(withOracle ? address(oracle) : address(0)));
        fwd.wire(IRegistryView(address(registry)), IGasTank(address(tank)));
        params.wire(address(registry));
        params.wireTank(address(tank));
        delegate = new StealthDelegate(address(fwd));
        _register(relayer);
        _goLiveEth();
    }

    function test_flagIsVisible() public {
        _deployEthOnly(false);
        assertTrue(params.ethCreditsOnly());
        assertFalse(params.ephCreditsOpen());
    }

    function test_ephCredits_cannotBeQueuedEvenAfterTheGate() public {
        _deployEthOnly(false);
        _skip(31 days);
        vm.prank(gov);
        vm.expectRevert(RelayerParams.EphCreditsHardClosed.selector);
        params.queue(RelayerParams.Kind.SET_EPH_CREDITS, 0, address(0), 1, bytes32(0));
        assertFalse(params.ephCreditsOpen());
    }

    function test_ephCredits_purchaseRevertsWithoutTouchingTheOracle() public {
        _deployEthOnly(false); // oracle is address(0)
        _skip(31 days);
        vm.startPrank(integrator);
        eph.approve(address(tank), type(uint256).max);
        vm.expectRevert(GasTank.EphCreditsClosed.selector);
        tank.buyWithEph(integrator, 1_000e18, 0);
        vm.stopPrank();
    }

    function test_swappingOracleCannotOpenEphCredits() public {
        _deployEthOnly(true);
        MockSpot s = new MockSpot();
        s.set(PRICE);
        SampledTwapOracle o2 = new SampledTwapOracle(ISpotSource(address(s)), 60, 30 minutes, 2 hours, 1000);
        vm.prank(gov);
        bytes32 id = params.queue(RelayerParams.Kind.SET_ORACLE, 0, address(o2), 0, bytes32(0));
        _skip(31 days);
        params.execute(id);
        assertFalse(params.ephCreditsOpen());
        vm.prank(integrator);
        vm.expectRevert(GasTank.EphCreditsClosed.selector);
        tank.buyWithEph(integrator, 1e18, 0);
    }

    function test_switchingEphCreditsOffIsStillAllowed() public {
        _deployEthOnly(false);
        vm.prank(gov);
        bytes32 id = params.queue(RelayerParams.Kind.SET_EPH_CREDITS, 0, address(0), 0, bytes32(0));
        _skip(2 days);
        params.execute(id);
        assertFalse(params.ephCreditsOpen());
    }

    function test_ethCredits_andSponsoredWithdrawalsStillWork() public {
        _deployEthOnly(false);
        vm.txGasPrice(10 gwei);
        vm.prank(integrator);
        tank.depositEth{value: 1 ether}(integrator);
        vm.signAndAttachDelegation(address(delegate), stealthPk);
        StealthForwarder.Withdrawal memory w = _w(address(plain), 1_000e6, 0);
        bytes memory sig = _signW(w);
        Sponsor memory sp = _sponsor(fwd.hashWithdrawal(w), 0, 0.01 ether);
        vm.prank(relayer);
        fwd.withdraw(w, sig, _delegatePull(), 0, sp);
        assertEq(plain.balanceOf(recipient), 1_000e6);
        assertGt(tank.owedEth(relayer), 0);
    }

    function test_bondsInEphStillWork() public {
        _deployEthOnly(false);
        assertTrue(registry.isActive(relayer), "relayer bonds are EPH and are not affected by the flag");
    }

    function test_mainnetFloorsStillApply() public {
        vm.chainId(1);
        vm.expectRevert(RelayerParams.WeakMainnetConfig.selector);
        new RelayerParams(gov, bountyPool, 1 days, 30 days, true);
    }
}
