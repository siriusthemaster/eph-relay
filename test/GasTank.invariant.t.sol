// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {GasTank, ITwap} from "../src/GasTank.sol";
import {RelayerParams} from "../src/RelayerParams.sol";
import {Sponsor} from "../src/StealthForwarder.sol";
import {MockEPH} from "./mocks/Mocks.sol";

contract FixedTwap {
    uint256 public p = 2e10;

    function set(uint256 v) external {
        p = v;
    }

    function twapWeiPerEph() external view returns (uint256) {
        return p;
    }
}

/// @notice Acts as the forwarder so it can drive settle() with random charges.
contract TankHandler is Test {
    GasTank public tank;
    MockEPH public eph;
    FixedTwap public twap;
    uint256[3] internal pks = [uint256(0x111), 0x222, 0x333];
    address[3] public integrators;
    address public relayer = address(0xBEEF);
    uint256 public ethIn;
    uint256 public ethOut;

    constructor(RelayerParams params, MockEPH eph_, FixedTwap twap_) {
        eph = eph_;
        twap = twap_;
        tank = new GasTank(address(eph_), params, address(this), ITwap(address(twap_)));
        for (uint256 i = 0; i < 3; i++) {
            integrators[i] = vm.addr(pks[i]);
            vm.deal(integrators[i], 1_000 ether);
        }
    }

    function depositEth(uint256 i, uint256 amt) external {
        i = bound(i, 0, 2);
        amt = bound(amt, 0, 1 ether);
        vm.prank(integrators[i]);
        tank.depositEth{value: amt}(integrators[i]);
        ethIn += amt;
    }

    function buyEph(uint256 i, uint256 amt, uint256 price) external {
        i = bound(i, 0, 2);
        amt = bound(amt, 1e18, 10_000_000e18);
        twap.set(bound(price, 1e6, 1e14));
        eph.transfer(integrators[i], amt);
        vm.startPrank(integrators[i]);
        eph.approve(address(tank), amt);
        try tank.buyWithEph(integrators[i], amt, 0) {} catch {}
        vm.stopPrank();
    }

    function charge(uint256 i, uint256 gasUsed, uint8 payIn, uint256 price) external {
        i = bound(i, 0, 2);
        payIn = uint8(bound(payIn, 0, 1));
        gasUsed = bound(gasUsed, 0, 2_000_000);
        vm.txGasPrice(bound(price, 1, 50 gwei));
        Sponsor memory sp = Sponsor(integrators[i], 1 ether, 50 gwei, payIn, uint64(block.timestamp + 1), "");
        bytes32 d = keccak256(abi.encode(i, gasUsed, block.number));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pks[i], tank.hashVoucher(sp, d));
        sp.signature = abi.encodePacked(r, s, v);
        try this.doSettle(sp, d, gasUsed) {} catch {}
    }

    function doSettle(Sponsor calldata sp, bytes32 d, uint256 gasUsed) external {
        tank.settle(sp, d, relayer, gasUsed);
    }

    function refund(uint256 i) external {
        i = bound(i, 0, 2);
        vm.startPrank(integrators[i]);
        try tank.requestRefund() {} catch {}
        vm.warp(block.timestamp + 1 days);
        uint256 b = integrators[i].balance;
        try tank.refund() {
            ethOut += integrators[i].balance - b;
        } catch {}
        vm.stopPrank();
    }

    function claim() external {
        uint256 b = relayer.balance;
        vm.prank(relayer);
        tank.claim();
        ethOut += relayer.balance - b;
    }

    function ephOwedAndReserved() external view returns (uint256 sum) {
        for (uint256 i = 0; i < 3; i++) {
            (,, uint256 reserve,,) = tank.accounts(integrators[i]);
            sum += reserve;
        }
        sum += tank.owedEph(relayer);
    }

    function ethOwedAndCredited() external view returns (uint256 sum) {
        for (uint256 i = 0; i < 3; i++) {
            (uint256 c,,,,) = tank.accounts(integrators[i]);
            sum += c;
        }
        sum += tank.owedEth(relayer);
    }

    function ephCreditsWithoutReserve() external view returns (bool bad) {
        for (uint256 i = 0; i < 3; i++) {
            (, uint256 credits, uint256 reserve,,) = tank.accounts(integrators[i]);
            if (credits != 0 && reserve == 0) bad = true;
        }
    }
}

contract GasTankInvariant is Test {
    TankHandler h;
    MockEPH eph;

    function setUp() public {
        vm.warp(1_765_000_000);
        RelayerParams params = new RelayerParams(address(this), address(0xB0B), 2 days, 30 days, false);
        bytes32 live = params.queue(RelayerParams.Kind.GO_LIVE_ETH, 0, address(0), 0, 0);
        vm.warp(block.timestamp + 2 days);
        params.execute(live);
        bytes32 en = params.queue(RelayerParams.Kind.SET_EPH_CREDITS, 0, address(0), 1, 0);
        vm.warp(block.timestamp + 30 days);
        params.execute(en);
        FixedTwap twap = new FixedTwap();
        eph = new MockEPH(address(this));
        eph.openTrading();
        h = new TankHandler(params, eph, twap);
        eph.transfer(address(h), 900_000_000e18);
        targetContract(address(h));
        bytes4[] memory sel = new bytes4[](5);
        sel[0] = TankHandler.depositEth.selector;
        sel[1] = TankHandler.buyEph.selector;
        sel[2] = TankHandler.charge.selector;
        sel[3] = TankHandler.refund.selector;
        sel[4] = TankHandler.claim.selector;
        targetSelector(FuzzSelector(address(h), sel));
    }

    /// @notice The tank always holds every EPH it owes or reserves. It can never be insolvent in EPH.
    function invariant_ephSolvent() public view {
        assertGe(eph.balanceOf(address(h.tank())), h.ephOwedAndReserved());
    }

    /// @notice Same for ETH: balance covers all credits plus all relayer claims.
    function invariant_ethSolvent() public view {
        assertGe(address(h.tank()).balance, h.ethOwedAndCredited());
    }

    /// @notice ETH out never exceeds ETH in.
    function invariant_ethConserved() public view {
        assertLe(h.ethOut(), h.ethIn());
    }
}
