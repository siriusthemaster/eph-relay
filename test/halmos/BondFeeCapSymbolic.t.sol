// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {RelayerParams} from "../../src/RelayerParams.sol";
import {RelayerRegistry} from "../../src/RelayerRegistry.sol";
import {StealthForwarder, Sponsor, IRegistryView, IGasTank} from "../../src/StealthForwarder.sol";
import {ISignatureTransfer} from "../../src/interfaces/IExternal.sol";

/// @dev Minimal ERC20 for symbolic runs: no trading gate, no permit, plain balances.
contract SymToken {
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    function mint(address to, uint256 amount) external {
        balanceOf[to] += amount;
    }

    function approve(address spender, uint256 amount) external returns (bool) {
        allowance[msg.sender][spender] = amount;
        return true;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        balanceOf[msg.sender] -= amount;
        balanceOf[to] += amount;
        return true;
    }

    function transferFrom(address from, address to, uint256 amount) external returns (bool) {
        allowance[from][msg.sender] -= amount;
        balanceOf[from] -= amount;
        balanceOf[to] += amount;
        return true;
    }
}

/// @title BondFeeCapSymbolic
/// @notice Halmos symbolic properties for the relayer exit and bond path and the relayer fee cap, proven against the
///         production RelayerRegistry, StealthForwarder and RelayerParams bytecode (not a mirror).
/// @author Sirius (@siriusthemaster)
///
/// Run locally:
///   FOUNDRY_DYNAMIC_TEST_LINKING=false halmos --match-contract BondFeeCapSymbolic --solver-timeout-assertion 60000
///   forge test --match-path test/halmos/BondFeeCapSymbolic.t.sol   (runs setUp and the concrete smoke test only)
///
/// Exit and bond (requestExit, UNBOND_DELAY, withdrawBond, governanceSlash) and the registry-only dry run (probe):
///   1. check_withdrawBondBeforeUnbondReverts      exit cannot pay out before exitAt, bond and balances untouched
///   2. check_withdrawBondAfterUnbondPaysExactBond exit pays exactly the bond to the relayer, record cleared
///   3. check_withdrawBondNeedsExit                no requestExit, no payout, for any caller
///   4. check_exitingRelayerIsInactive             an exiting relayer is never active (no sponsored work, no challenge)
///   5. check_governanceSlashConservesBond         slash + remaining bond == bond before, slash goes to bountyPool only
///   6. check_probeOnlyRegistry                    nobody but the registry can drive the forwarder dry run
/// Fee cap (StealthForwarder._withdraw):
///   7. check_feeCapEnforced                       FeeTooHigh exactly when fee > maxFee or fee > MAX_FEE_BPS of amount
///   8. check_acceptedFeeLeavesNet                 a fee that passes the cap is strictly below amount (net > 0)
///   9. check_maxFeeBpsBoundBelowWhole             no governance value of MAX_FEE_BPS can reach 100 percent
/// Non-vacuity:
///   0. check_paramsLoaded                         the deployed params read back their constructor values
///
/// Halmos notes: forge 1.x dynamic test linking turns `new <src contract>` into a deployCode cheatcode that Halmos
/// does not support, so build with FOUNDRY_DYNAMIC_TEST_LINKING=false (set in the CI halmos step). See setUp for
/// the one storage re-store needed under Halmos 0.3.3.
contract BondFeeCapSymbolic is Test {
    RelayerParams internal params;
    RelayerRegistry internal registry;
    StealthForwarder internal fwd;
    SymToken internal eph;

    address internal constant GOV = address(0x6001);
    address internal constant BOUNTY = address(0xB001);
    address internal constant RELAYER = address(0xBEEF);
    address internal constant STEALTH = address(0x57EA1);
    address internal constant RECIPIENT = address(0xEC1);
    address internal constant PERMIT2 = address(0x9E2);

    uint256 internal constant START = 1_765_000_000;

    function setUp() public {
        vm.warp(START);
        eph = new SymToken();
        params = new RelayerParams(GOV, BOUNTY, 2 days, 30 days, false);
        fwd = new StealthForwarder(params, ISignatureTransfer(PERMIT2));
        registry = new RelayerRegistry(address(eph), params, fwd);
        address[] memory initial = new address[](1);
        initial[0] = RELAYER;
        params.admitInitial(initial);
        fwd.wire(IRegistryView(address(registry)), IGasTank(address(0)));
        params.wire(address(registry));
        // Halmos workaround, no semantic change: re-store the constructor value of MAX_FEE_BPS at its concrete slot
        // (RelayerParams._values is mapping(uint8 => uint256) at slot 5). Under Halmos 0.3.3 the constructor write
        // to this key is not matched by the runtime read of the folded slot constant and reads back 0;
        // The constructor default (300) is pinned independently by test_smoke_exitPaysBond under plain forge, where
        // the read is not affected, so the hardcoded fallback cannot drift silently.
        uint256 maxFeeBps = params.get(RelayerParams.Param.MAX_FEE_BPS);
        if (maxFeeBps == 0) maxFeeBps = 300;
        vm.store(
            address(params),
            keccak256(abi.encode(uint256(uint8(RelayerParams.Param.MAX_FEE_BPS)), uint256(5))),
            bytes32(maxFeeBps)
        );
    }

    // ------------------------------------------------------------------ helpers

    function _register(uint256 bond) internal {
        eph.mint(RELAYER, bond);
        vm.startPrank(RELAYER);
        eph.approve(address(registry), bond);
        registry.register(bond, RELAYER, bytes32(0));
        vm.stopPrank();
    }

    function _bond(address who) internal view returns (uint256 b, uint64 exitAt, bool registered, bool ejected) {
        (uint128 b_, uint64 e_, bool r_, bool j_,,) = registry.relayers(who);
        return (b_, e_, r_, j_);
    }

    function _selector(bytes memory ret) internal pure returns (bytes4 sel) {
        if (ret.length < 4) return bytes4(0);
        assembly {
            sel := mload(add(ret, 32))
        }
    }

    // ------------------------------------------------------------------ concrete smoke (forge test)

    /// @dev Makes `forge test` exercise setUp and the happy exit path so a broken harness fails in plain CI too.
    function test_smoke_exitPaysBond() public {
        assertEq(params.get(RelayerParams.Param.MAX_FEE_BPS), 300);
        uint256 bond = params.get(RelayerParams.Param.MIN_BOND);
        _register(bond);
        vm.prank(RELAYER);
        registry.requestExit();
        vm.warp(START + params.get(RelayerParams.Param.UNBOND_DELAY));
        vm.prank(RELAYER);
        registry.withdrawBond();
        assertEq(eph.balanceOf(RELAYER), bond);
        assertEq(eph.balanceOf(address(registry)), 0);
    }

    // ------------------------------------------------------------------ non-vacuity

    /// @notice 0. Guards every property below against passing vacuously on zeroed params.
    function check_paramsLoaded() public view {
        assert(params.get(RelayerParams.Param.MIN_BOND) == 1_000_000e18);
        assert(params.get(RelayerParams.Param.UNBOND_DELAY) == 7 days);
        assert(params.get(RelayerParams.Param.MAX_FEE_BPS) == 300);
        assert(params.admitted(RELAYER));
        assert(params.registry() == address(registry));
    }

    // ------------------------------------------------------------------ exit and bond

    /// @notice 1. Before exitAt, withdrawBond reverts TooEarly and nothing moves.
    function check_withdrawBondBeforeUnbondReverts(uint96 extra, uint64 elapsed) public {
        uint256 bond = params.get(RelayerParams.Param.MIN_BOND) + extra;
        _register(bond);
        vm.prank(RELAYER);
        registry.requestExit();
        vm.assume(elapsed < params.get(RelayerParams.Param.UNBOND_DELAY));
        vm.warp(START + elapsed);

        vm.prank(RELAYER);
        (bool ok, bytes memory ret) = address(registry).call(abi.encodeCall(RelayerRegistry.withdrawBond, ()));
        assert(!ok);
        assert(_selector(ret) == RelayerRegistry.TooEarly.selector);

        (uint256 b,, bool registered,) = _bond(RELAYER);
        assert(registered);
        assert(b == bond);
        assert(eph.balanceOf(address(registry)) == bond);
        assert(eph.balanceOf(RELAYER) == 0);
    }

    /// @notice 2. At or after exitAt, withdrawBond pays exactly the bond to the relayer and clears the record.
    function check_withdrawBondAfterUnbondPaysExactBond(uint96 extra, uint32 late) public {
        uint256 bond = params.get(RelayerParams.Param.MIN_BOND) + extra;
        _register(bond);
        vm.prank(RELAYER);
        registry.requestExit();
        (, uint64 exitAt,,) = _bond(RELAYER);
        assert(exitAt == START + params.get(RelayerParams.Param.UNBOND_DELAY));
        vm.warp(uint256(exitAt) + late);

        vm.prank(RELAYER);
        registry.withdrawBond();

        (uint256 b, uint64 e, bool registered,) = _bond(RELAYER);
        assert(!registered && b == 0 && e == 0);
        assert(eph.balanceOf(RELAYER) == bond);
        assert(eph.balanceOf(address(registry)) == 0);
    }

    /// @notice 3. Without requestExit no caller (the relayer included) can withdraw a bond, at any time.
    function check_withdrawBondNeedsExit(address caller, uint96 extra, uint64 elapsed) public {
        uint256 bond = params.get(RelayerParams.Param.MIN_BOND) + extra;
        _register(bond);
        vm.warp(START + uint256(elapsed));

        vm.prank(caller);
        (bool ok, bytes memory ret) = address(registry).call(abi.encodeCall(RelayerRegistry.withdrawBond, ()));
        assert(!ok);
        assert(_selector(ret) == RelayerRegistry.NotExiting.selector);

        (uint256 b,, bool registered,) = _bond(RELAYER);
        assert(registered && b == bond);
        assert(eph.balanceOf(address(registry)) == bond);
    }

    /// @notice 4. Once requestExit runs, isActive is false for the rest of the unbond period, whatever the bond.
    function check_exitingRelayerIsInactive(uint96 extra, uint64 elapsed) public {
        _register(params.get(RelayerParams.Param.MIN_BOND) + extra);
        assert(registry.isActive(RELAYER));
        vm.prank(RELAYER);
        registry.requestExit();
        vm.warp(START + uint256(elapsed));
        assert(!registry.isActive(RELAYER));
    }

    /// @notice 5. A governance slash of any bps up to 100 percent conserves EPH: the slashed amount leaves the
    ///         registry for bountyPool only, the remaining bond is exactly the difference, and the relayer is ejected
    ///         and put on the unbond clock, so it can never be active again.
    function check_governanceSlashConservesBond(uint96 extra, uint16 bps) public {
        vm.assume(bps <= 10_000);
        uint256 bond = params.get(RelayerParams.Param.MIN_BOND) + extra;
        _register(bond);

        vm.prank(address(params));
        registry.governanceSlash(RELAYER, bps, bytes32(0));

        uint256 slashedAmt = (bond * bps) / 10_000;
        (uint256 b, uint64 exitAt, bool registered, bool ejected) = _bond(RELAYER);
        assert(registered && ejected);
        assert(exitAt == START + params.get(RelayerParams.Param.UNBOND_DELAY));
        assert(b + slashedAmt == bond);
        assert(b <= bond);
        assert(eph.balanceOf(BOUNTY) == slashedAmt);
        assert(eph.balanceOf(address(registry)) == b);
        assert(!registry.isActive(RELAYER));
    }

    /// @notice 6. The dry run cannot be driven by anyone but the registry, so no third party can use it to simulate
    ///         a withdrawal as a chosen relayer.
    function check_probeOnlyRegistry(address caller, address asRelayer, uint128 amount) public {
        vm.assume(caller != address(registry));
        StealthForwarder.Withdrawal memory w = _withdrawal(amount, amount);
        StealthForwarder.Pull memory p;
        vm.prank(caller);
        (bool ok, bytes memory ret) =
            address(fwd).call(abi.encodeCall(StealthForwarder.probe, (w, bytes(""), p, asRelayer)));
        assert(!ok);
        assert(_selector(ret) == StealthForwarder.OnlyRegistry.selector);
    }

    // ------------------------------------------------------------------ relayer fee cap

    function _withdrawal(uint256 amount, uint256 maxFee) internal pure returns (StealthForwarder.Withdrawal memory w) {
        w = StealthForwarder.Withdrawal({
            stealth: STEALTH,
            token: address(0x70C),
            amount: amount,
            recipient: RECIPIENT,
            maxFee: maxFee,
            nonce: 1,
            notBefore: uint64(START),
            deadline: uint64(START + 1 days),
            exclusiveRelayer: address(0),
            exclusiveUntil: 0
        });
    }

    /// @notice 7. For any amount, maxFee and fee (inside the time window, no exclusivity, unsponsored), withdraw
    ///         reverts with FeeTooHigh exactly when fee > maxFee or fee * 10_000 > amount * MAX_FEE_BPS. Every
    ///         other path continues to signature checks (an empty signature here, so BadSignature).
    function check_feeCapEnforced(address relayer, uint128 amount, uint128 maxFee, uint128 fee) public {
        StealthForwarder.Withdrawal memory w = _withdrawal(amount, maxFee);
        StealthForwarder.Pull memory p;
        Sponsor memory sp;
        uint256 capBps = params.get(RelayerParams.Param.MAX_FEE_BPS);

        vm.prank(relayer);
        (bool ok, bytes memory ret) =
            address(fwd).call(abi.encodeCall(StealthForwarder.withdraw, (w, bytes(""), p, uint256(fee), sp)));
        assert(!ok);

        bool overCap = uint256(fee) > uint256(maxFee) || uint256(fee) * 10_000 > uint256(amount) * capBps;
        bool feeTooHigh = _selector(ret) == StealthForwarder.FeeTooHigh.selector;
        assert(feeTooHigh == overCap);
    }

    /// @notice 8. Any fee that passes the cap is at most maxFee and strictly below a non-zero amount, so the
    ///         recipient always gets a positive net and `w.amount - fee` in _pull cannot underflow. The cap check is
    ///         monotone in MAX_FEE_BPS, so proving it at the hard governance upper bound covers every value a
    ///         timelocked vote can set. Inputs are uint96 (about 7.9e28, above any real token supply in wei) to keep
    ///         the bit-vector queries small.
    function check_acceptedFeeLeavesNet(uint96 amount, uint96 maxFee, uint96 fee) public view {
        (, uint256 hi) = params.bounds(uint8(RelayerParams.Param.MAX_FEE_BPS));
        assert(hi == 1000);
        vm.assume(amount != 0);
        vm.assume(fee <= maxFee);
        unchecked {
            // uint96 values times constants below 2^14 cannot overflow uint256.
            vm.assume(uint256(fee) * 10_000 <= uint256(amount) * 1000);
        }
        assert(fee < amount);
        assert(fee <= maxFee);
        // The live value sits inside the governance bounds, so it is covered by the bound above.
        uint256 live = params.get(RelayerParams.Param.MAX_FEE_BPS);
        assert(live >= 1 && live <= hi);
    }

    /// @notice 9. The hard bound on MAX_FEE_BPS is below 100 percent, so no timelocked vote can allow a fee equal
    ///         to the whole withdrawal.
    function check_maxFeeBpsBoundBelowWhole() public view {
        (uint256 lo, uint256 hi) = params.bounds(uint8(RelayerParams.Param.MAX_FEE_BPS));
        assert(lo >= 1);
        assert(hi < 10_000);
    }
}
