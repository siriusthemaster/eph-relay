// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Base} from "./Base.t.sol";
import {RelayerParams} from "../src/RelayerParams.sol";

contract ParamsTest is Base {
    function test_defaults() public view {
        assertEq(params.get(RelayerParams.Param.MIN_BOND), 1_000_000e18);
        assertEq(params.get(RelayerParams.Param.UNBOND_DELAY), 7 days);
        assertEq(params.get(RelayerParams.Param.MAX_FEE_BPS), 300);
        assertEq(params.get(RelayerParams.Param.EPH_HAIRCUT_BPS), 3000);
        assertEq(params.get(RelayerParams.Param.ADMISSION_OPEN), 0);
        assertEq(params.get(RelayerParams.Param.TIMELOCK_DELAY), 2 days);
    }

    function test_onlyGovernorQueues() public {
        vm.expectRevert(RelayerParams.NotGovernor.selector);
        params.queue(RelayerParams.Kind.SET_PARAM, uint8(RelayerParams.Param.MAX_FEE_BPS), address(0), 100, 0);
    }

    function test_timelock() public {
        vm.prank(gov);
        bytes32 id = params.queue(RelayerParams.Kind.SET_PARAM, uint8(RelayerParams.Param.MAX_FEE_BPS), address(0), 100, 0);
        _skip(2 days - 1);
        vm.expectRevert(RelayerParams.TooEarly.selector);
        params.execute(id);
        _skip(1);
        params.execute(id); // anyone can execute
        assertEq(params.get(RelayerParams.Param.MAX_FEE_BPS), 100);
    }

    function test_executeOnce() public {
        vm.prank(gov);
        bytes32 id = params.queue(RelayerParams.Kind.SET_PARAM, uint8(RelayerParams.Param.MAX_FEE_BPS), address(0), 100, 0);
        _skip(2 days);
        params.execute(id);
        vm.expectRevert(RelayerParams.UnknownProposal.selector);
        params.execute(id);
    }

    function test_cancel() public {
        vm.prank(gov);
        bytes32 id = params.queue(RelayerParams.Kind.SET_PARAM, uint8(RelayerParams.Param.MAX_FEE_BPS), address(0), 100, 0);
        vm.prank(gov);
        params.cancel(id);
        _skip(2 days);
        vm.expectRevert(RelayerParams.UnknownProposal.selector);
        params.execute(id);
    }

    function test_hardBoundsCannotBeVotedAway() public {
        uint8[5] memory ps = [
            uint8(RelayerParams.Param.MAX_FEE_BPS),
            uint8(RelayerParams.Param.MIN_BOND),
            uint8(RelayerParams.Param.LIVENESS_SLASH_BPS),
            uint8(RelayerParams.Param.TIMELOCK_DELAY),
            uint8(RelayerParams.Param.EPH_HAIRCUT_BPS)
        ];
        uint256[5] memory bad = [uint256(1001), 50_000_001e18, 2001, 1 days, 100];
        for (uint256 i = 0; i < 5; i++) {
            vm.prank(gov);
            vm.expectRevert(abi.encodeWithSelector(RelayerParams.OutOfBounds.selector, ps[i], bad[i]));
            params.queue(RelayerParams.Kind.SET_PARAM, ps[i], address(0), bad[i], 0);
        }
    }

    function test_unknownParamReverts() public {
        vm.prank(gov);
        vm.expectRevert();
        params.queue(RelayerParams.Kind.SET_PARAM, 99, address(0), 1, 0);
    }

    function test_consistency_unbondMustOutlastTimelockAndClaims() public {
        vm.startPrank(gov);
        bytes32 a = params.queue(RelayerParams.Kind.SET_PARAM, uint8(RelayerParams.Param.UNBOND_DELAY), address(0), 3 days, 0);
        bytes32 b = params.queue(RelayerParams.Kind.SET_PARAM, uint8(RelayerParams.Param.CLAIM_WINDOW), address(0), 3 days, 0);
        bytes32 c = params.queue(RelayerParams.Kind.SET_PARAM, uint8(RelayerParams.Param.TIMELOCK_DELAY), address(0), 5 days, 0);
        vm.stopPrank();
        _skip(2 days);
        params.execute(a); // 3 days still covers timelock + 1 day and the default claim path
        // A relayer could now leave before a late delivery claim lands, so this must fail.
        vm.expectRevert(RelayerParams.Inconsistent.selector);
        params.execute(b);
        // Same for a timelock longer than the unbond delay: an ejection could not land in time.
        vm.expectRevert(RelayerParams.Inconsistent.selector);
        params.execute(c);
    }

    function test_setGovernor_isTimelocked() public {
        address next = makeAddr("onchainVote");
        vm.prank(gov);
        bytes32 id = params.queue(RelayerParams.Kind.SET_GOVERNOR, 0, next, 0, 0);
        _skip(2 days);
        params.execute(id);
        assertEq(params.governor(), next);
        vm.prank(gov);
        vm.expectRevert(RelayerParams.NotGovernor.selector);
        params.queue(RelayerParams.Kind.SET_PARAM, 0, address(0), 1, 0);
    }

    function test_admitAndRevoke() public {
        _admit(relayer);
        assertTrue(params.admitted(relayer));
        vm.prank(gov);
        bytes32 id = params.queue(RelayerParams.Kind.ADMIT, 0, relayer, 0, 0);
        _skip(2 days);
        params.execute(id);
        assertFalse(params.admitted(relayer));
    }

    // ---- admitInitial: launch-day admission by the deployer, before wire() only

    function _fresh() internal returns (RelayerParams p) {
        p = new RelayerParams(gov, bountyPool, 2 days, 30 days, false); // this test contract is the deployer
    }

    function test_admitInitial_admitsBeforeWire_andRegisterWorksAtOnce() public {
        RelayerParams p = _fresh();
        address[] memory a = new address[](2);
        a[0] = relayer;
        a[1] = relayer2;
        p.admitInitial(a);
        assertTrue(p.admitted(relayer));
        assertTrue(p.admitted(relayer2));
        assertEq(p.get(RelayerParams.Param.ADMISSION_OPEN), 0); // admission stays closed for everyone else
        assertFalse(p.admitted(address(0xBAD)));
    }

    function test_admitInitial_closedAfterWire() public {
        RelayerParams p = _fresh();
        p.wire(address(0x1234));
        address[] memory a = new address[](1);
        a[0] = relayer;
        vm.expectRevert(RelayerParams.AlreadyClosed.selector);
        p.admitInitial(a);
    }

    function test_admitInitial_onlyDeployer_notGovernor() public {
        RelayerParams p = _fresh();
        address[] memory a = new address[](1);
        a[0] = relayer;
        vm.prank(gov);
        vm.expectRevert(RelayerParams.AlreadyWired.selector);
        p.admitInitial(a);
        vm.prank(address(0xBAD));
        vm.expectRevert(RelayerParams.AlreadyWired.selector);
        p.admitInitial(a);
    }

    function test_admitInitial_limitsAndZero() public {
        RelayerParams p = _fresh();
        address[] memory six = new address[](6);
        for (uint256 i = 0; i < 6; i++) six[i] = address(uint160(0x1000 + i));
        vm.expectRevert(RelayerParams.TooMany.selector);
        p.admitInitial(six);
        address[] memory z = new address[](1);
        vm.expectRevert(RelayerParams.BadTarget.selector);
        p.admitInitial(z);
    }

    function test_admitInitial_governorCanStillRevokeThroughTimelock() public {
        RelayerParams p = _fresh();
        address[] memory a = new address[](1);
        a[0] = relayer;
        p.admitInitial(a);
        p.wire(address(registry));
        vm.prank(gov);
        bytes32 id = p.queue(RelayerParams.Kind.ADMIT, 0, relayer, 0, 0);
        _skip(2 days);
        p.execute(id);
        assertFalse(p.admitted(relayer));
    }

    function test_constructor_rejectsZeroPoolAndGovernor() public {
        vm.expectRevert(RelayerParams.BadTarget.selector);
        new RelayerParams(gov, address(0), 2 days, 30 days, false);
        vm.expectRevert(RelayerParams.BadTarget.selector);
        new RelayerParams(address(0), bountyPool, 2 days, 30 days, false);
    }

    function test_mainnet_cannotDeployWithWeakGates() public {
        vm.chainId(1);
        vm.expectRevert(RelayerParams.WeakMainnetConfig.selector);
        new RelayerParams(gov, bountyPool, 1 hours, 30 days, false);
        vm.expectRevert(RelayerParams.WeakMainnetConfig.selector);
        new RelayerParams(gov, bountyPool, 2 days, 7 days, false);
        RelayerParams ok = new RelayerParams(gov, bountyPool, 2 days, 30 days, false);
        assertEq(ok.ephCreditDelay(), 30 days);
        assertEq(ok.minTimelock(), 2 days);
    }

    function test_testnetProfile_shortGates() public {
        vm.chainId(11155111);
        RelayerParams t = new RelayerParams(gov, bountyPool, 60, 180, false);
        assertEq(t.get(RelayerParams.Param.TIMELOCK_DELAY), 60);
        (uint256 lo,) = t.bounds(uint8(RelayerParams.Param.TIMELOCK_DELAY));
        assertEq(lo, 60);
    }

    function test_timelockCannotGoBelowDeploymentFloor() public {
        vm.prank(gov);
        vm.expectRevert();
        params.queue(RelayerParams.Kind.SET_PARAM, uint8(RelayerParams.Param.TIMELOCK_DELAY), address(0), 1 days, 0);
    }

    function test_ephCredits_defaultsClosed() public view {
        assertEq(params.ethCreditsLiveAt(), 0);
        assertFalse(params.ephCreditsEnabled());
        assertFalse(params.ephCreditsOpen());
        assertEq(params.bountyPool(), bountyPool);
    }

    function test_ephCredits_enableNeedsDelayEvenIfFlagQueuedLate() public {
        _goLiveEth();
        uint64 liveAt = params.ethCreditsLiveAt();
        _skip(29 days);
        vm.prank(gov);
        bytes32 id = params.queue(RelayerParams.Kind.SET_EPH_CREDITS, 0, address(0), 1, 0);
        _skip(2 days); // 31 days after go-live
        params.execute(id);
        assertTrue(params.ephCreditsOpen());
        assertGe(_now(), uint256(liveAt) + 30 days);
    }

    function test_setEphCredits_valueAboveOneRejected() public {
        vm.prank(gov);
        vm.expectRevert();
        params.queue(RelayerParams.Kind.SET_EPH_CREDITS, 0, address(0), 2, 0);
    }

    function test_wireOnce() public {
        vm.expectRevert(RelayerParams.AlreadyWired.selector);
        params.wire(address(1));
    }

    function testFuzz_setParamWithinBounds(uint8 p, uint256 v) public {
        p = uint8(bound(p, 0, 13));
        (uint256 lo, uint256 hi) = params.bounds(p);
        v = bound(v, lo, hi);
        vm.prank(gov);
        bytes32 id = params.queue(RelayerParams.Kind.SET_PARAM, p, address(0), v, 0);
        _skip(30 days);
        // Either applied, or rejected because it breaks a cross-parameter rule. Never out of bounds.
        try params.execute(id) {
            assertEq(params.get(RelayerParams.Param(p)), v);
        } catch (bytes memory err) {
            assertEq(bytes4(err), RelayerParams.Inconsistent.selector);
        }
    }
}
