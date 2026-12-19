// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {GasTank, ITwap} from "../../src/GasTank.sol";
import {RelayerParams} from "../../src/RelayerParams.sol";
import {MockEPH} from "../mocks/Mocks.sol";

interface IHevm {
    function warp(uint256 newTimestamp) external;
}

contract MedusaTwap is ITwap {
    uint256 public price = 2e10;

    function setPrice(uint256 p) external {
        price = p;
    }

    function twapWeiPerEph() external view returns (uint256) {
        return price;
    }
}

/// @title GasTankMedusa
/// @notice Medusa parallel invariant fuzzing harness for GasTank and RelayerParams.
contract GasTankMedusa {
    IHevm internal constant HEVM = IHevm(0x7109709ECfa91a80626fF3989D68f67F5b1DD12D);

    RelayerParams public params;
    MockEPH public eph;
    MedusaTwap public twap;
    GasTank public tank;

    uint256 public ghostEthIn;
    uint256 public ghostEthOut;

    constructor() payable {
        params = new RelayerParams(address(this), address(0xB007), 2 days, 30 days, false);
        eph = new MockEPH(address(this));
        eph.openTrading();
        twap = new MedusaTwap();
        tank = new GasTank(address(eph), params, address(this), ITwap(address(twap)));

        // Enable ETH credits and EPH credits through the real RelayerParams timelock.
        bytes32 goLiveId = params.queue(RelayerParams.Kind.GO_LIVE_ETH, 0, address(0), 0, bytes32(0));
        HEVM.warp(block.timestamp + 2 days + 1);
        params.execute(goLiveId);

        bytes32 ephOpenId = params.queue(RelayerParams.Kind.SET_EPH_CREDITS, 0, address(0), 1, bytes32(0));
        HEVM.warp(block.timestamp + 30 days + 1);
        params.execute(ephOpenId);

        eph.approve(address(tank), type(uint256).max);
    }

    receive() external payable {}

    function depositEth(uint256 amount) external {
        uint256 avail = address(this).balance;
        if (avail == 0) return;
        uint256 amt = amount % (avail + 1);
        if (amt > 10 ether) amt = amt % (10 ether + 1);
        tank.depositEth{value: amt}(address(this));
        ghostEthIn += amt;
    }

    function setTwap(uint256 rawPrice) external {
        uint256 p = 1e6 + (rawPrice % (1e14 - 1e6 + 1));
        twap.setPrice(p);
    }

    function buyWithEph(uint256 rawAmount) external {
        uint256 bal = eph.balanceOf(address(this));
        if (bal < 1e18) return;
        uint256 maxIn = bal < 10_000_000e18 ? bal : 10_000_000e18;
        uint256 amt = 1e18 + (rawAmount % (maxIn - 1e18 + 1));
        try tank.buyWithEph(address(this), amt, 0) {} catch {}
    }

    function requestRefund() external {
        try tank.requestRefund() {} catch {}
    }

    function refund() external {
        uint256 beforeBal = address(this).balance;
        try tank.refund() {
            ghostEthOut += address(this).balance - beforeBal;
        } catch {}
    }

    function property_ethSolvency() external view returns (bool) {
        (uint256 ethCredits,,,,) = tank.accounts(address(this));
        return address(tank).balance >= ethCredits + tank.owedEth(address(this));
    }

    function property_ephSolvency() external view returns (bool) {
        (,, uint256 ephReserve,,) = tank.accounts(address(this));
        return eph.balanceOf(address(tank)) >= ephReserve + tank.owedEph(address(this));
    }

    function property_ethConservation() external view returns (bool) {
        return address(tank).balance == ghostEthIn - ghostEthOut;
    }

    function property_paramsWithinBounds() external view returns (bool) {
        for (uint8 p = 0; p <= uint8(RelayerParams.Param.CHALLENGE_WINDOW_MAX); p++) {
            (uint256 lo, uint256 hi) = params.bounds(p);
            uint256 val = params.get(RelayerParams.Param(p));
            if (val < lo || val > hi) return false;
        }
        return true;
    }
}
