// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {RelayerParams} from "../../src/RelayerParams.sol";
import {RelayerRegistry} from "../../src/RelayerRegistry.sol";
import {GasTank, ITwap} from "../../src/GasTank.sol";
import {StealthForwarder, Sponsor, IRegistryView, IGasTank} from "../../src/StealthForwarder.sol";
import {ISignatureTransfer} from "../../src/interfaces/IExternal.sol";
import {IStealthSink} from "../../src/sinks/IStealthSink.sol";
import {PrivacyPoolsSink} from "../../src/sinks/PrivacyPoolsSink.sol";
import {ECDSA} from "../../src/lib/ECDSA.sol";

/// @dev Minimal ERC20 for symbolic runs: plain balances, no trading gate, no permit.
contract C175Token {
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    function mint(address to, uint256 a) external {
        balanceOf[to] += a;
    }

    function approve(address s, uint256 a) external returns (bool) {
        allowance[msg.sender][s] = a;
        return true;
    }

    function transfer(address to, uint256 a) external returns (bool) {
        balanceOf[msg.sender] -= a;
        balanceOf[to] += a;
        return true;
    }

    function transferFrom(address f, address to, uint256 a) external returns (bool) {
        allowance[f][msg.sender] -= a;
        balanceOf[f] -= a;
        balanceOf[to] += a;
        return true;
    }
}

/// @title SettleSinkBondSymbolic
/// @notice Halmos symbolic properties for GasTank.settle(), StealthForwarder.withdrawToSink() and the
///         RelayerRegistry bond and liveness slash paths, against the production contracts.
/// @author Sirius (@siriusthemaster)
///
/// Run locally:
///   FOUNDRY_DYNAMIC_TEST_LINKING=false halmos --match-contract SettleSinkBondSymbolic --solver-timeout-assertion 60000
///   forge test --match-path test/halmos/SettleSinkBondSymbolic.t.sol   (setUp, the parameter pin and the smoke tests)
///
/// GasTank.settle (this contract is the tank's forwarder):
///   1. check_settleOnlyForwarder        any other caller reverts OnlyForwarder and nothing changes
///   2. check_settleEthExact             ETH backing: charge is exactly min((gas + overhead) * gasprice, maxCharge),
///                                       moves one for one from credits to the relayer claim; NoCredits otherwise
///   3. (EPH backing) not a Halmos check: FullMath.mulDiv's 512-bit path times out under yices at 300 s per
///      query even at 40-bit inputs. Covered instead by testFuzz_settleEph* in test/invariant/GasTankSettle and
///      by the rateImproved / mirror properties of GasTankSettleInvariant.
///   4. check_settleExpiredOrGasCap      an expired voucher or a gas price above its cap reverts, nothing changes
///   5. check_settleWrongSigner          a voucher recovered to anyone but the account signer reverts BadVoucher
/// StealthForwarder.withdrawToSink:
///   6. check_sinkRouteBound             sinkAddress(params) != w.recipient reverts SinkMismatch before any state
///   7. check_sinkFeeCapEnforced         FeeTooHigh exactly when the fee breaks maxFee or MAX_FEE_BPS; the accepted
///                                       path reaches the stealth signature check (BadSignature on an empty one)
///   8. check_sinkSponsoredMustBeFree    a sponsored call with a non-zero fee inside the caps reverts
///   9. check_sinkTimeWindow             before notBefore NotYet, after deadline Expired
/// RelayerRegistry bond and slashing:
///  10. check_addBondExact               addBond credits exactly the amount paid in
///  11. check_livenessSlashExact         slashCensored takes exactly min(liveness amount, bond), splits it exactly
///                                       into claimant reward and bounty pool, and a second slash is refused
///  12. check_ejectedStaysInactive       after governanceSlash no top up makes the relayer active again
///  13. check_registerAtMinBondActive    any bond at or above MIN_BOND registers an active relayer
///
/// Halmos notes: tx.gasprice is symbolic under Halmos and vm.txGasPrice is not supported (0.3.3), so the settle
/// checks read tx.gasprice and bound it with vm.assume. Build with FOUNDRY_DYNAMIC_TEST_LINKING=false (forge 1.x turns `new <src contract>` into a
/// deployCode cheatcode Halmos does not support). Under Halmos 0.3.3 constructor writes to RelayerParams._values
/// can read back 0 at runtime (see BondFeeCapSymbolic), so setUp re-stores the constructor values it relies on;
/// test_pinnedParamsMatchConstructor pins those constants against a fresh RelayerParams under plain forge.
contract SettleSinkBondSymbolic is Test {
    RelayerParams internal params;
    RelayerRegistry internal registry;
    StealthForwarder internal fwd;
    GasTank internal tank;
    PrivacyPoolsSink internal sink;
    C175Token internal eph;

    address internal constant GOV = address(0x6001);
    address internal constant BOUNTY = address(0xB001);
    address internal constant RELAYER = address(0xBEEF);
    address internal constant INTEGRATOR = address(0x1D7E);
    address internal constant CLAIMANT = address(0xC1A1);
    address internal constant STEALTH = address(0x57EA1);
    address internal constant PERMIT2 = address(0x9E2);
    address internal constant ENTRYPOINT = address(0xE9);

    uint256 internal constant START = 1_765_000_000;

    // constructor values setUp re-stores (pinned by test_pinnedParamsMatchConstructor)
    uint256 internal constant MIN_BOND = 1_000_000e18;
    uint256 internal constant UNBOND_DELAY = 7 days;
    uint256 internal constant LATE_GRACE = 120;
    uint256 internal constant CLAIM_WINDOW = 1 days;
    uint256 internal constant LIVENESS_SLASH_BPS = 200;
    uint256 internal constant CLAIMANT_REWARD_BPS = 1000;
    uint256 internal constant MAX_FEE_BPS = 300;
    uint256 internal constant SPONSOR_OVERHEAD_GAS = 60_000;
    uint256 internal constant LIVENESS = MIN_BOND * LIVENESS_SLASH_BPS / 10_000;

    function setUp() public {
        vm.warp(START);
        eph = new C175Token();
        params = new RelayerParams(GOV, BOUNTY, 2 days, 30 days, false);
        fwd = new StealthForwarder(params, ISignatureTransfer(PERMIT2));
        registry = new RelayerRegistry(address(eph), params, fwd);
        tank = new GasTank(address(eph), params, address(this), ITwap(address(0)));
        sink = new PrivacyPoolsSink(ENTRYPOINT);
        address[] memory initial = new address[](1);
        initial[0] = RELAYER;
        params.admitInitial(initial);
        fwd.wire(IRegistryView(address(registry)), IGasTank(address(tank)));
        params.wire(address(registry));
        _pin(RelayerParams.Param.MIN_BOND, MIN_BOND);
        _pin(RelayerParams.Param.UNBOND_DELAY, UNBOND_DELAY);
        _pin(RelayerParams.Param.LATE_GRACE, LATE_GRACE);
        _pin(RelayerParams.Param.CLAIM_WINDOW, CLAIM_WINDOW);
        _pin(RelayerParams.Param.LIVENESS_SLASH_BPS, LIVENESS_SLASH_BPS);
        _pin(RelayerParams.Param.CLAIMANT_REWARD_BPS, CLAIMANT_REWARD_BPS);
        _pin(RelayerParams.Param.MAX_FEE_BPS, MAX_FEE_BPS);
        _pin(RelayerParams.Param.SPONSOR_OVERHEAD_GAS, SPONSOR_OVERHEAD_GAS);
    }

    // ------------------------------------------------------------------ helpers

    /// @dev RelayerParams._values is mapping(uint8 => uint256) at slot 5.
    function _pin(RelayerParams.Param p, uint256 v) internal {
        vm.store(address(params), keccak256(abi.encode(uint256(uint8(p)), uint256(5))), bytes32(v));
    }

    function _accountSlot(address a) internal pure returns (uint256) {
        return uint256(keccak256(abi.encode(a, uint256(1)))); // GasTank.accounts at slot 1
    }

    /// @dev A voucher whose ECDSA check passes for symbolic contents: the signature is fixed, the account signer is
    ///      set to whatever ecrecover returns for this digest (an uninterpreted term under Halmos).
    function _voucher(uint256 maxCharge, uint256 maxGp, uint8 payIn, uint64 deadline, bytes32 d)
        internal
        returns (Sponsor memory sp, address signer)
    {
        sp = Sponsor(INTEGRATOR, maxCharge, maxGp, payIn, deadline, "");
        bytes32 r = bytes32(uint256(0x1111));
        bytes32 s = bytes32(uint256(0x2222));
        sp.signature = abi.encodePacked(r, s, uint8(27));
        signer = ecrecover(tank.hashVoucher(sp, d), 27, r, s);
        vm.assume(signer != address(0));
        vm.prank(INTEGRATOR);
        tank.setSigner(signer);
    }

    function _account() internal view returns (uint256 ec, uint256 pc, uint256 pr) {
        (ec, pc, pr,,) = tank.accounts(INTEGRATOR);
    }

    function _selector(bytes memory ret) internal pure returns (bytes4 sel) {
        if (ret.length < 4) return bytes4(0);
        assembly {
            sel := mload(add(ret, 32))
        }
    }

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

    function _sinkWithdrawal(uint256 pre, uint256 amount, uint256 maxFee)
        internal
        view
        returns (StealthForwarder.Withdrawal memory w, bytes memory sinkParams)
    {
        sinkParams = abi.encode(pre, STEALTH);
        w = StealthForwarder.Withdrawal({
            stealth: STEALTH,
            token: address(eph),
            amount: amount,
            recipient: sink.sinkAddress(sinkParams),
            maxFee: maxFee,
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
        assertEq(fresh.get(RelayerParams.Param.MIN_BOND), MIN_BOND);
        assertEq(fresh.get(RelayerParams.Param.UNBOND_DELAY), UNBOND_DELAY);
        assertEq(fresh.get(RelayerParams.Param.LATE_GRACE), LATE_GRACE);
        assertEq(fresh.get(RelayerParams.Param.CLAIM_WINDOW), CLAIM_WINDOW);
        assertEq(fresh.get(RelayerParams.Param.LIVENESS_SLASH_BPS), LIVENESS_SLASH_BPS);
        assertEq(fresh.get(RelayerParams.Param.CLAIMANT_REWARD_BPS), CLAIMANT_REWARD_BPS);
        assertEq(fresh.get(RelayerParams.Param.MAX_FEE_BPS), MAX_FEE_BPS);
        assertEq(fresh.get(RelayerParams.Param.SPONSOR_OVERHEAD_GAS), SPONSOR_OVERHEAD_GAS);
    }

    /// @dev Concrete run of the settle path with a real signature, so a broken harness fails plain forge.
    function test_smoke_settleEth() public {
        uint256 pk = 0xA11CE;
        vm.prank(INTEGRATOR);
        tank.setSigner(vm.addr(pk));
        vm.store(address(tank), bytes32(_accountSlot(INTEGRATOR)), bytes32(uint256(1 ether)));
        Sponsor memory sp = Sponsor(INTEGRATOR, 1 ether, 10 gwei, 0, uint64(START + 1 hours), "");
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, tank.hashVoucher(sp, bytes32(uint256(7))));
        sp.signature = abi.encodePacked(r, s, v);
        vm.txGasPrice(1 gwei);
        tank.settle(sp, bytes32(uint256(7)), RELAYER, 40_000);
        assertEq(tank.owedEth(RELAYER), 100_000 gwei);
        (uint256 ec,,) = _account();
        assertEq(ec, 1 ether - 100_000 gwei);
    }

    /// @dev Concrete liveness slash through the same storage seeding the symbolic check uses.
    function test_smoke_livenessSlash() public {
        _register(MIN_BOND);
        bytes32 d = keccak256("w");
        _seedCensored(d, uint64(START), 600, uint64(START + 1 hours));
        vm.warp(START + 2 hours);
        vm.prank(CLAIMANT);
        registry.slashCensored(d, RELAYER);
        (uint256 b,,,) = _bond(RELAYER);
        assertEq(b, MIN_BOND - LIVENESS);
        assertEq(eph.balanceOf(CLAIMANT), LIVENESS / 10);
        assertEq(eph.balanceOf(BOUNTY), LIVENESS - LIVENESS / 10);
    }

    // ------------------------------------------------------------------ 1-5 GasTank.settle

    function check_settleOnlyForwarder(address caller, uint64 gasUsed, uint8 payIn) public {
        vm.assume(caller != address(this));
        Sponsor memory sp = Sponsor(INTEGRATOR, 1 ether, 100 gwei, payIn, uint64(START + 1 hours), "");
        (uint256 ec0, uint256 pc0, uint256 pr0) = _account();
        vm.prank(caller);
        (bool ok, bytes memory ret) =
            address(tank).call(abi.encodeCall(GasTank.settle, (sp, bytes32(0), RELAYER, gasUsed)));
        assert(!ok);
        assert(_selector(ret) == GasTank.OnlyForwarder.selector);
        (uint256 ec1, uint256 pc1, uint256 pr1) = _account();
        assert(ec1 == ec0 && pc1 == pc0 && pr1 == pr0);
        assert(tank.owedEth(RELAYER) == 0 && tank.owedEph(RELAYER) == 0);
    }

    function check_settleEthExact(uint128 credits0, uint32 gasUsed, uint128 maxCharge, bytes32 d) public {
        uint256 gp = tx.gasprice; // symbolic under Halmos (vm.txGasPrice is not supported by Halmos 0.3.3)
        vm.assume(gp != 0 && gp <= type(uint40).max);
        (Sponsor memory sp,) = _voucher(maxCharge, type(uint40).max, 0, uint64(START + 1 hours), d);
        vm.store(address(tank), bytes32(_accountSlot(INTEGRATOR)), bytes32(uint256(credits0)));

        uint256 credits = (uint256(gasUsed) + SPONSOR_OVERHEAD_GAS) * gp;
        if (credits > maxCharge) credits = maxCharge;
        (bool ok, bytes memory ret) = address(tank).call(abi.encodeCall(GasTank.settle, (sp, d, RELAYER, gasUsed)));
        (uint256 ec,,) = _account();
        if (uint256(credits0) >= credits) {
            assert(ok);
            assert(ec == uint256(credits0) - credits);
            assert(tank.owedEth(RELAYER) == credits);
            assert(credits <= maxCharge);
        } else {
            assert(!ok);
            assert(_selector(ret) == GasTank.NoCredits.selector);
            assert(ec == credits0 && tank.owedEth(RELAYER) == 0);
        }
        assert(tank.owedEph(RELAYER) == 0);
    }

    function check_settleExpiredOrGasCap(uint64 deadline, uint64 maxGp, uint128 credits0, bytes32 d) public {
        vm.assume(deadline < START || tx.gasprice > maxGp);
        (Sponsor memory sp,) = _voucher(1 ether, maxGp, 0, deadline, d);
        vm.store(address(tank), bytes32(_accountSlot(INTEGRATOR)), bytes32(uint256(credits0)));
        (bool ok, bytes memory ret) = address(tank).call(abi.encodeCall(GasTank.settle, (sp, d, RELAYER, 50_000)));
        assert(!ok);
        bytes4 sel = _selector(ret);
        if (deadline < START) assert(sel == GasTank.VoucherExpired.selector);
        else assert(sel == GasTank.GasPriceAboveCap.selector);
        (uint256 ec,,) = _account();
        assert(ec == credits0 && tank.owedEth(RELAYER) == 0);
    }

    function check_settleWrongSigner(address storedSigner, uint128 credits0, bytes32 d) public {
        (Sponsor memory sp, address recovered) = _voucher(1 ether, 100 gwei, 0, uint64(START + 1 hours), d);
        vm.assume(storedSigner != recovered && storedSigner != address(0));
        vm.prank(INTEGRATOR);
        tank.setSigner(storedSigner);
        vm.assume(tx.gasprice <= 100 gwei);
        vm.store(address(tank), bytes32(_accountSlot(INTEGRATOR)), bytes32(uint256(credits0)));
        (bool ok, bytes memory ret) = address(tank).call(abi.encodeCall(GasTank.settle, (sp, d, RELAYER, 50_000)));
        assert(!ok);
        assert(_selector(ret) == GasTank.BadVoucher.selector);
        (uint256 ec,,) = _account();
        assert(ec == credits0 && tank.owedEth(RELAYER) == 0);
    }

    // ------------------------------------------------------------------ 6-9 StealthForwarder.withdrawToSink

    function check_sinkRouteBound(uint256 pre, uint256 pre2, address recovery2, uint128 amount, address relayer)
        public
    {
        (StealthForwarder.Withdrawal memory w,) = _sinkWithdrawal(pre, amount, 0);
        bytes memory params2 = abi.encode(pre2, recovery2);
        vm.assume(sink.sinkAddress(params2) != w.recipient);
        bytes32 digest = fwd.hashWithdrawal(w);
        StealthForwarder.Pull memory p;
        Sponsor memory sp;
        vm.prank(relayer);
        (bool ok, bytes memory ret) = address(fwd)
            .call(
                abi.encodeCall(StealthForwarder.withdrawToSink, (w, "", p, 0, sp, IStealthSink(address(sink)), params2))
            );
        assert(!ok);
        assert(_selector(ret) == StealthForwarder.SinkMismatch.selector);
        assert(fwd.executedAt(digest) == 0);
    }

    function check_sinkFeeCapEnforced(uint256 pre, uint128 amount, uint128 maxFee, uint128 fee, address relayer)
        public
    {
        (StealthForwarder.Withdrawal memory w, bytes memory sp_) = _sinkWithdrawal(pre, amount, maxFee);
        StealthForwarder.Pull memory p;
        Sponsor memory sp;
        vm.prank(relayer);
        (bool ok, bytes memory ret) = address(fwd)
            .call(
                abi.encodeCall(StealthForwarder.withdrawToSink, (w, "", p, fee, sp, IStealthSink(address(sink)), sp_))
            );
        assert(!ok);
        bool overCap = uint256(fee) > uint256(maxFee) || uint256(fee) * 10_000 > uint256(amount) * MAX_FEE_BPS;
        bytes4 sel = _selector(ret);
        if (overCap) assert(sel == StealthForwarder.FeeTooHigh.selector);
        else assert(sel == ECDSA.BadSignature.selector);
    }

    function check_sinkSponsoredMustBeFree(uint256 pre, uint128 amount, uint128 fee, address integrator) public {
        vm.assume(integrator != address(0) && fee != 0);
        vm.assume(uint256(fee) * 10_000 <= uint256(amount) * MAX_FEE_BPS);
        (StealthForwarder.Withdrawal memory w, bytes memory sp_) = _sinkWithdrawal(pre, amount, fee);
        StealthForwarder.Pull memory p;
        Sponsor memory sp;
        sp.integrator = integrator;
        vm.prank(RELAYER);
        (bool ok, bytes memory ret) = address(fwd)
            .call(
                abi.encodeCall(StealthForwarder.withdrawToSink, (w, "", p, fee, sp, IStealthSink(address(sink)), sp_))
            );
        assert(!ok);
        assert(_selector(ret) == StealthForwarder.SponsoredMustBeFree.selector);
    }

    function check_sinkTimeWindow(uint256 pre, uint64 notBefore, uint64 deadline, uint64 nowTs) public {
        vm.assume(nowTs < notBefore || nowTs > deadline);
        (StealthForwarder.Withdrawal memory w, bytes memory sp_) = _sinkWithdrawal(pre, 1e18, 0);
        w.notBefore = notBefore;
        w.deadline = deadline;
        vm.warp(nowTs);
        StealthForwarder.Pull memory p;
        Sponsor memory sp;
        vm.prank(RELAYER);
        (bool ok, bytes memory ret) = address(fwd)
            .call(abi.encodeCall(StealthForwarder.withdrawToSink, (w, "", p, 0, sp, IStealthSink(address(sink)), sp_)));
        assert(!ok);
        if (nowTs < notBefore) assert(_selector(ret) == StealthForwarder.NotYet.selector);
        else assert(_selector(ret) == StealthForwarder.Expired.selector);
    }

    // ------------------------------------------------------------------ 10-13 RelayerRegistry bonds and slashing

    function check_addBondExact(uint96 extra, uint96 amount) public {
        _register(MIN_BOND + uint256(extra));
        eph.mint(RELAYER, amount);
        uint256 walletBefore = eph.balanceOf(RELAYER);
        uint256 regBefore = eph.balanceOf(address(registry));
        vm.startPrank(RELAYER);
        eph.approve(address(registry), amount);
        registry.addBond(amount);
        vm.stopPrank();
        (uint256 b,,,) = _bond(RELAYER);
        assert(b == MIN_BOND + uint256(extra) + uint256(amount));
        assert(eph.balanceOf(address(registry)) == regBefore + amount);
        assert(eph.balanceOf(RELAYER) == walletBefore - amount);
    }

    /// @dev Seeds a challenge on (d, RELAYER) at `at` with `window`, and a forwarder execution at `execAt`.
    function _seedCensored(bytes32 d, uint64 at, uint32 window, uint64 execAt) internal {
        bytes32 inner2 = keccak256(abi.encode(d, uint256(2))); // challengedAt slot 2
        vm.store(address(registry), keccak256(abi.encode(RELAYER, inner2)), bytes32(uint256(at)));
        bytes32 inner7 = keccak256(abi.encode(d, uint256(7))); // _challengeWindow slot 7
        vm.store(address(registry), keccak256(abi.encode(RELAYER, inner7)), bytes32(uint256(window)));
        // forwarder executions[d] at slot 2: uint64 at | address by << 64
        uint256 packed = uint256(execAt) | (uint256(uint160(address(0xE0))) << 64);
        vm.store(address(fwd), keccak256(abi.encode(d, uint256(2))), bytes32(packed));
    }

    function check_livenessSlashExact(uint96 bond, bytes32 d, uint32 window, uint32 lateBy, uint32 claimAfter) public {
        _register(MIN_BOND);
        // any bond the relayer may hold after earlier slashes or top ups, including below the liveness amount
        uint256 slot0 = uint256(keccak256(abi.encode(RELAYER, uint256(0))));
        uint256 packed = uint256(bond) | (uint256(1) << 192); // bond | exitAt 0 | registered | not ejected
        vm.store(address(registry), bytes32(slot0), bytes32(packed));
        eph.mint(address(registry), uint256(bond)); // registry holds the bond (on top of the MIN_BOND paid in)
        vm.assume(window <= 1 hours);
        uint64 at = uint64(START);
        uint64 execAt = uint64(uint256(at) + window + LATE_GRACE + 1 + lateBy);
        _seedCensored(d, at, window, execAt);
        uint256 nowTs = uint256(execAt) + claimAfter;
        vm.assume(nowTs <= uint256(at) + window + CLAIM_WINDOW);
        vm.warp(nowTs);

        vm.prank(CLAIMANT);
        registry.slashCensored(d, RELAYER);
        uint256 amount = LIVENESS < uint256(bond) ? LIVENESS : uint256(bond);
        (uint256 b,,,) = _bond(RELAYER);
        assert(b == uint256(bond) - amount);
        uint256 reward = amount * CLAIMANT_REWARD_BPS / 10_000;
        assert(eph.balanceOf(CLAIMANT) == reward);
        assert(eph.balanceOf(BOUNTY) == amount - reward);
        assert(registry.slashed(d, RELAYER));

        vm.prank(CLAIMANT);
        (bool ok, bytes memory ret) =
            address(registry).call(abi.encodeCall(RelayerRegistry.slashCensored, (d, RELAYER)));
        assert(!ok);
        assert(_selector(ret) == RelayerRegistry.AlreadySlashed.selector);
    }

    function check_ejectedStaysInactive(uint96 extra, uint16 bps, uint96 topUp) public {
        vm.assume(bps <= 5000);
        _register(MIN_BOND + uint256(extra));
        vm.prank(address(params));
        registry.governanceSlash(RELAYER, bps, bytes32("evidence"));
        eph.mint(RELAYER, topUp);
        vm.startPrank(RELAYER);
        eph.approve(address(registry), topUp);
        registry.addBond(topUp);
        vm.stopPrank();
        (, uint64 exitAt,, bool ejected) = _bond(RELAYER);
        assert(ejected && exitAt != 0);
        assert(!registry.isActive(RELAYER));
    }

    function check_registerAtMinBondActive(uint96 extra) public {
        _register(MIN_BOND + uint256(extra));
        assert(registry.isActive(RELAYER));
        (uint256 b,,,) = _bond(RELAYER);
        assert(b == MIN_BOND + uint256(extra));
        assert(eph.balanceOf(address(registry)) == b);
    }
}
