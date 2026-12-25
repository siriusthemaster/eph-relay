// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {GasTank, ITwap} from "../../src/GasTank.sol";
import {RelayerParams} from "../../src/RelayerParams.sol";
import {Sponsor} from "../../src/StealthForwarder.sol";
import {ECDSA} from "../../src/lib/ECDSA.sol";
import {MockEPH} from "../mocks/Mocks.sol";

contract SettleTwap {
    uint256 public p = 2e10;

    function set(uint256 v) external {
        p = v;
    }

    function twapWeiPerEph() external view returns (uint256) {
        return p;
    }
}

/// @notice Stateful model of GasTank.settle(). The handler is the tank's forwarder, so it drives settle() directly
///         with signed vouchers, random gas, gas price, charge caps and both backings, next to deposits, EPH
///         purchases, signer rotation, refunds and relayer claims. It keeps an exact mirror of every account and
///         every relayer claim and predicts, before each call, whether settle must succeed and what it must charge
///         and pay. Any deviation, any forged or stale voucher that settles, and any EPH charge that pays the
///         relayer a better rate than the account's locked rate is recorded as a ghost flag.
/// @author Sirius (@siriusthemaster)
contract SettleHandler is Test {
    struct Mirror {
        uint256 ethCredits;
        uint256 ephCredits;
        uint256 ephReserve;
    }

    GasTank public tank;
    RelayerParams public params;
    MockEPH public eph;
    SettleTwap public twap;

    uint256[3] internal pks = [uint256(0x5E771), 0x5E772, 0x5E773];
    uint256[3] internal altPks = [uint256(0xA1771), 0xA1772, 0xA1773];
    bool[3] internal useAlt;
    address[3] public integrators;
    address[2] public relayers = [address(0xBEEF01), address(0xBEEF02)];

    mapping(address => Mirror) public mirror;
    mapping(address => uint256) public mirrorOwedEth;
    mapping(address => uint256) public mirrorOwedEph;

    uint256 public ethIn;
    uint256 public ethOut;
    uint256 public ephIn;
    uint256 public ephOut;
    uint256 internal nonce;

    // call counters (coverage evidence)
    uint256 public settledEth;
    uint256 public settledEph;
    uint256 public refusedCharges;
    uint256 public forgedTried;

    // ghost flags
    bool public chargeMismatch; // settle charged or paid something other than the model
    bool public unexpectedOutcome; // settle reverted where the model says it succeeds, or the reverse
    bool public rateImproved; // an EPH charge paid more EPH per credit than the locked account rate
    bool public overReserve; // an EPH charge paid more than the account reserve
    bool public overCap; // a charge exceeded the voucher maxChargeWei
    bool public forgedAccepted; // a voucher that is not valid for this call settled
    bool public forgedMovedState; // a refused voucher still changed an account or a claim
    bool public payoutMismatch; // claim or refund paid out something other than the mirror

    constructor(RelayerParams params_, MockEPH eph_, SettleTwap twap_) {
        params = params_;
        eph = eph_;
        twap = twap_;
        tank = new GasTank(address(eph_), params_, address(this), ITwap(address(twap_)));
        for (uint256 i = 0; i < 3; i++) {
            integrators[i] = vm.addr(pks[i]);
            vm.deal(integrators[i], 10_000 ether);
        }
    }

    // ------------------------------------------------------------------ integrators

    function depositEth(uint256 i, uint256 amt) external {
        address a = integrators[bound(i, 0, 2)];
        amt = bound(amt, 0, 5 ether);
        vm.prank(a);
        tank.depositEth{value: amt}(a);
        mirror[a].ethCredits += amt;
        ethIn += amt;
    }

    function buyWithEph(uint256 i, uint256 amt, uint256 price) external {
        address a = integrators[bound(i, 0, 2)];
        // Pick the credit size first (up to a third of the daily cap) so most purchases land, then the EPH amount.
        uint256 p = bound(price, 1e12, 1e14);
        amt = bound(amt, 1e12, 0.33 ether) * 1e18 / p;
        twap.set(p);
        uint256 expected = (amt * p / 1e18) * (10_000 - params.get(RelayerParams.Param.EPH_HAIRCUT_BPS)) / 10_000;
        uint256 day = block.timestamp / 1 days;
        bool ok = expected != 0
            && tank.ephCreditsSoldOnDay(day) + expected <= params.get(RelayerParams.Param.EPH_CREDIT_CAP_PER_DAY);
        eph.transfer(a, amt);
        vm.startPrank(a);
        eph.approve(address(tank), amt);
        try tank.buyWithEph(a, amt, 0) returns (uint256 credits) {
            if (!ok || credits != expected) unexpectedOutcome = true;
            mirror[a].ephCredits += credits;
            mirror[a].ephReserve += amt;
            ephIn += amt;
        } catch {
            if (ok) unexpectedOutcome = true;
            eph.transfer(address(this), amt);
        }
        vm.stopPrank();
    }

    /// @dev Rotate the voucher key: the alternate key, or back to the default (the integrator itself).
    function setSigner(uint256 i, bool alt) external {
        uint256 k = bound(i, 0, 2);
        vm.prank(integrators[k]);
        tank.setSigner(alt ? vm.addr(altPks[k]) : address(0));
        useAlt[k] = alt;
    }

    function refund(uint256 i, uint256 wait) external {
        address a = integrators[bound(i, 0, 2)];
        (,,,, uint64 at) = tank.accounts(a);
        vm.startPrank(a);
        if (at == 0) tank.requestRefund();
        vm.warp(block.timestamp + bound(wait, 0, 2 days));
        (,,,, at) = tank.accounts(a);
        uint256 eb = a.balance;
        uint256 pb = eph.balanceOf(a);
        if (block.timestamp >= at) {
            tank.refund();
            Mirror memory m = mirror[a];
            if (a.balance - eb != m.ethCredits || eph.balanceOf(a) - pb != m.ephReserve) payoutMismatch = true;
            ethOut += m.ethCredits;
            ephOut += m.ephReserve;
            delete mirror[a];
        } else {
            try tank.refund() {
                unexpectedOutcome = true;
            } catch {}
        }
        vm.stopPrank();
    }

    // ------------------------------------------------------------------ relayers

    function claim(uint256 r) external {
        address who = relayers[bound(r, 0, 1)];
        uint256 eb = who.balance;
        uint256 pb = eph.balanceOf(who);
        vm.prank(who);
        tank.claim();
        if (who.balance - eb != mirrorOwedEth[who] || eph.balanceOf(who) - pb != mirrorOwedEph[who]) {
            payoutMismatch = true;
        }
        ethOut += mirrorOwedEth[who];
        ephOut += mirrorOwedEph[who];
        mirrorOwedEth[who] = 0;
        mirrorOwedEph[who] = 0;
    }

    // ------------------------------------------------------------------ settle

    /// @notice A valid voucher, settled by the forwarder (this handler) with random gas, gas price and cap.
    function charge(uint256 i, uint256 r, uint256 gasUsed, uint256 gp, uint256 maxCharge, bool payEph) external {
        uint256 k = bound(i, 0, 2);
        address a = integrators[k];
        address relayer = relayers[bound(r, 0, 1)];
        gasUsed = bound(gasUsed, 0, 3_000_000);
        gp = bound(gp, 1, 200 gwei);
        maxCharge = bound(maxCharge, 0, 2 ether);
        vm.txGasPrice(gp);
        Sponsor memory sp = Sponsor(a, maxCharge, 200 gwei, payEph ? 1 : 0, uint64(block.timestamp + 1 hours), "");
        bytes32 d = keccak256(abi.encode("w", ++nonce));
        sp.signature = _sign(_key(k), tank.hashVoucher(sp, d));

        uint256 credits = (gasUsed + params.get(RelayerParams.Param.SPONSOR_OVERHEAD_GAS)) * gp;
        if (credits > maxCharge) credits = maxCharge;
        Mirror memory m = mirror[a];
        bool ok = payEph ? (m.ephCredits >= credits && credits != 0) : m.ethCredits >= credits;

        try this.doSettle(sp, d, relayer, gasUsed) {
            if (!ok) unexpectedOutcome = true;
            _afterCharge(a, relayer, m, credits, maxCharge, payEph);
        } catch (bytes memory reason) {
            if (ok || bytes4(reason) != GasTank.NoCredits.selector) unexpectedOutcome = true;
            refusedCharges++;
        }
    }

    function _afterCharge(address a, address relayer, Mirror memory m, uint256 credits, uint256 cap, bool payEph)
        internal
    {
        if (credits > cap) overCap = true;
        (uint256 ec, uint256 pc, uint256 pr,,) = tank.accounts(a);
        if (!payEph) {
            settledEth++;
            mirror[a].ethCredits = m.ethCredits - credits;
            mirrorOwedEth[relayer] += credits;
            if (ec != mirror[a].ethCredits || pc != m.ephCredits || pr != m.ephReserve) chargeMismatch = true;
        } else {
            settledEph++;
            uint256 paid = credits * m.ephReserve / m.ephCredits;
            if (paid > m.ephReserve) overReserve = true;
            // Locked rate: what is left per credit never drops, so later charges are never paid at a worse rate
            // for the tank than the purchase rate. (R - paid) / (C - credits) >= R / C.
            if ((m.ephReserve - paid) * m.ephCredits < m.ephReserve * (m.ephCredits - credits)) rateImproved = true;
            mirror[a].ephCredits = m.ephCredits - credits;
            mirror[a].ephReserve = m.ephReserve - paid;
            mirrorOwedEph[relayer] += paid;
            if (pc != mirror[a].ephCredits || pr != mirror[a].ephReserve || ec != m.ethCredits) chargeMismatch = true;
        }
        if (tank.owedEth(relayer) != mirrorOwedEth[relayer] || tank.owedEph(relayer) != mirrorOwedEph[relayer]) {
            chargeMismatch = true;
        }
    }

    /// @notice A voucher that must not settle: wrong caller, expired, gas price over the cap, tampered field,
    ///         wrong or stale key, or a voucher for another withdrawal. Must revert with the matching error and
    ///         leave every account and claim untouched.
    function forged(uint256 i, uint256 kind, uint256 gp, uint256 junkPk, address caller) external {
        uint256 k = bound(i, 0, 2);
        address a = integrators[k];
        kind = bound(kind, 0, 6);
        gp = bound(gp, 2, 200 gwei);
        vm.txGasPrice(gp);
        Sponsor memory sp = Sponsor(a, 1 ether, gp, 0, uint64(block.timestamp + 1 hours), "");
        bytes32 d = keccak256(abi.encode("f", ++nonce));
        bytes4 want = GasTank.BadVoucher.selector;
        uint256 key = _key(k);

        if (kind == 1) {
            sp.deadline = uint64(block.timestamp - 1);
            want = GasTank.VoucherExpired.selector;
        } else if (kind == 2) {
            sp.maxGasPrice = gp - 1;
            want = GasTank.GasPriceAboveCap.selector;
        } else if (kind == 5) {
            // the key that is not the current signer: the integrator's own key once an alternate is set, and the
            // alternate key while the default is in force
            key = useAlt[k] ? pks[k] : altPks[k];
        } else if (kind == 6) {
            key = bound(junkPk, 1, 1e70);
            if (key == _key(k)) key += 1;
        }
        sp.signature = _sign(key, tank.hashVoucher(sp, d));
        if (kind == 3) sp.maxChargeWei += 1; // tamper after signing
        if (kind == 4) d = keccak256(abi.encode(d)); // voucher for another withdrawal

        bytes32 before = _snapshot(a);
        forgedTried++;
        bool ok;
        bytes memory reason;
        if (kind == 0) {
            if (caller == address(this)) caller = address(0xBAD);
            vm.prank(caller);
            (ok, reason) = address(tank).call(abi.encodeCall(GasTank.settle, (sp, d, relayers[0], 50_000)));
            want = GasTank.OnlyForwarder.selector;
        } else {
            (ok, reason) = address(tank).call(abi.encodeCall(GasTank.settle, (sp, d, relayers[0], 50_000)));
        }
        if (ok) {
            forgedAccepted = true;
        } else if (reason.length < 4 || bytes4(reason) != want) {
            // a random junk key can, in principle, not be the cause of anything but BadVoucher or BadSignature
            if (!(kind == 6 && bytes4(reason) == ECDSA.BadSignature.selector)) unexpectedOutcome = true;
        }
        if (_snapshot(a) != before) forgedMovedState = true;
    }

    function warp(uint256 secs) external {
        vm.warp(block.timestamp + bound(secs, 1, 3 days));
    }

    function doSettle(Sponsor calldata sp, bytes32 d, address relayer, uint256 gasUsed) external {
        require(msg.sender == address(this));
        tank.settle(sp, d, relayer, gasUsed);
    }

    // ------------------------------------------------------------------ helpers and views

    function _key(uint256 k) internal view returns (uint256) {
        return useAlt[k] ? altPks[k] : pks[k];
    }

    function _sign(uint256 pk, bytes32 digest) internal pure returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, digest);
        return abi.encodePacked(r, s, v);
    }

    function _snapshot(address a) internal view returns (bytes32) {
        (uint256 ec, uint256 pc, uint256 pr, address s, uint64 at) = tank.accounts(a);
        return keccak256(
            abi.encode(
                ec,
                pc,
                pr,
                s,
                at,
                tank.owedEth(relayers[0]),
                tank.owedEph(relayers[0]),
                tank.owedEth(relayers[1]),
                tank.owedEph(relayers[1])
            )
        );
    }

    function sumEth() external view returns (uint256 s) {
        for (uint256 i = 0; i < 3; i++) {
            (uint256 c,,,,) = tank.accounts(integrators[i]);
            s += c;
        }
        s += tank.owedEth(relayers[0]) + tank.owedEth(relayers[1]);
    }

    function sumEph() external view returns (uint256 s) {
        for (uint256 i = 0; i < 3; i++) {
            (,, uint256 r,,) = tank.accounts(integrators[i]);
            s += r;
        }
        s += tank.owedEph(relayers[0]) + tank.owedEph(relayers[1]);
    }
}

/// @notice GasTank.settle() stateful invariants. 400 runs at depth 256: 102,400 handler calls per run of the suite.
/// @author Sirius (@siriusthemaster)
/// forge-config: default.invariant.runs = 400
/// forge-config: default.invariant.depth = 256
/// forge-config: default.invariant.fail-on-revert = true
contract GasTankSettleInvariant is Test {
    SettleHandler h;
    MockEPH eph;
    RelayerParams params;

    function setUp() public {
        vm.warp(1_765_000_000);
        params = new RelayerParams(address(this), address(0xB0B), 2 days, 30 days, false);
        bytes32 live = params.queue(RelayerParams.Kind.GO_LIVE_ETH, 0, address(0), 0, 0);
        vm.warp(block.timestamp + 2 days);
        params.execute(live);
        bytes32 en = params.queue(RelayerParams.Kind.SET_EPH_CREDITS, 0, address(0), 1, 0);
        vm.warp(block.timestamp + 30 days);
        params.execute(en);
        SettleTwap twap = new SettleTwap();
        eph = new MockEPH(address(this));
        eph.openTrading();
        h = new SettleHandler(params, eph, twap);
        eph.transfer(address(h), 900_000_000e18);

        targetContract(address(h));
        bytes4[] memory sel = new bytes4[](8);
        sel[0] = SettleHandler.depositEth.selector;
        sel[1] = SettleHandler.buyWithEph.selector;
        sel[2] = SettleHandler.setSigner.selector;
        sel[3] = SettleHandler.refund.selector;
        sel[4] = SettleHandler.claim.selector;
        sel[5] = SettleHandler.charge.selector;
        sel[6] = SettleHandler.forged.selector;
        sel[7] = SettleHandler.warp.selector;
        targetSelector(FuzzSelector(address(h), sel));
    }

    /// @notice 1. Exact solvency: the tank's ETH equals all ETH credits plus all relayer ETH claims, and its EPH
    ///         equals all EPH reserves plus all relayer EPH claims. Nothing is created, lost or left unaccounted.
    function invariant_exactSolvency() public view {
        assertEq(address(h.tank()).balance, h.sumEth(), "ETH");
        assertEq(eph.balanceOf(address(h.tank())), h.sumEph(), "EPH");
    }

    /// @notice 2. Conservation against the outside world: what went in minus what came out is what the tank holds.
    function invariant_conservation() public view {
        assertEq(h.ethIn() - h.ethOut(), address(h.tank()).balance, "ETH in - out");
        assertEq(h.ephIn() - h.ephOut(), eph.balanceOf(address(h.tank())), "EPH in - out");
    }

    /// @notice 3. Every account and every relayer claim equals the exact model.
    function invariant_mirror() public view {
        for (uint256 i = 0; i < 3; i++) {
            address a = h.integrators(i);
            (uint256 ec, uint256 pc, uint256 pr,,) = h.tank().accounts(a);
            (uint256 mec, uint256 mpc, uint256 mpr) = h.mirror(a);
            assertEq(ec, mec, "ethCredits");
            assertEq(pc, mpc, "ephCredits");
            assertEq(pr, mpr, "ephReserve");
            if (pc != 0) assertGt(pr, 0, "EPH credits without reserve");
        }
        for (uint256 r = 0; r < 2; r++) {
            address who = h.relayers(r);
            assertEq(h.tank().owedEth(who), h.mirrorOwedEth(who), "owedEth");
            assertEq(h.tank().owedEph(who), h.mirrorOwedEph(who), "owedEph");
        }
    }

    /// @notice 4. settle charges exactly min((gasUsed + overhead) * gasprice, maxChargeWei), never more than the
    ///         voucher cap, pays EPH at no better than the locked rate and never more than the reserve, and the
    ///         success or failure of every call matches the model.
    function invariant_settleCharges() public view {
        assertFalse(h.chargeMismatch(), "charge or payout differs from the model");
        assertFalse(h.unexpectedOutcome(), "settle outcome differs from the model");
        assertFalse(h.overCap(), "charge above maxChargeWei");
        assertFalse(h.rateImproved(), "EPH paid above the locked rate");
        assertFalse(h.overReserve(), "EPH paid above the reserve");
    }

    /// @notice 5. A voucher that is not valid for the call never settles and never moves state.
    function invariant_forgedVouchersRefused() public view {
        assertFalse(h.forgedAccepted(), "invalid voucher settled");
        assertFalse(h.forgedMovedState(), "refused voucher changed state");
    }

    /// @notice 6. Claims and refunds pay out exactly what the model owes, and the EPH credit sale cap holds.
    function invariant_payoutsAndDailyCap() public view {
        assertFalse(h.payoutMismatch(), "claim or refund paid a wrong amount");
        assertLe(
            h.tank().ephCreditsSoldOnDay(block.timestamp / 1 days),
            params.get(RelayerParams.Param.EPH_CREDIT_CAP_PER_DAY),
            "daily EPH credit cap"
        );
    }

    // ------------------------------------------------------------------ EPH backing, single settle, full width

    /// @dev A fresh tank whose forwarder is this test, with an EPH-backed account of c0 credits and r0 reserve
    ///      seeded in storage (GasTank.accounts at slot 1), settled once with a real voucher.
    function _settleEphOnce(uint256 c0, uint256 r0, uint256 gasUsed, uint256 gp, uint256 maxCharge)
        internal
        returns (bool ok, bytes4 sel, uint256 credits, uint256 pc, uint256 pr, uint256 paid)
    {
        GasTank t = new GasTank(address(eph), params, address(this), ITwap(address(0)));
        uint256 pk = 0xE9A11;
        address integ = vm.addr(pk);
        uint256 slot = uint256(keccak256(abi.encode(integ, uint256(1))));
        vm.store(address(t), bytes32(slot + 1), bytes32(c0));
        vm.store(address(t), bytes32(slot + 2), bytes32(r0));
        vm.txGasPrice(gp);
        Sponsor memory sp = Sponsor(integ, maxCharge, type(uint64).max, 1, uint64(block.timestamp + 1 hours), "");
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, t.hashVoucher(sp, bytes32("d")));
        sp.signature = abi.encodePacked(r, s, v);
        credits = (gasUsed + params.get(RelayerParams.Param.SPONSOR_OVERHEAD_GAS)) * gp;
        if (credits > maxCharge) credits = maxCharge;
        bytes memory ret;
        (ok, ret) = address(t).call(abi.encodeCall(GasTank.settle, (sp, bytes32("d"), address(0xBEEF), gasUsed)));
        if (ret.length >= 4) sel = bytes4(ret);
        (, pc, pr,,) = t.accounts(integ);
        paid = t.owedEph(address(0xBEEF));
        assertEq(t.owedEth(address(0xBEEF)), 0, "EPH charge paid ETH");
    }

    /// @notice EPH backing, accounting, any credits and reserve up to 2**128: settles exactly when c0 >= credits > 0,
    ///         moves credits and EPH one for one and never pays above the reserve; NoCredits otherwise.
    /// forge-config: default.fuzz.runs = 10000
    function testFuzz_settleEphAccounting(uint128 c0, uint128 r0, uint32 gasUsed, uint40 gp, uint128 maxCharge) public {
        vm.assume(c0 != 0 && gp != 0);
        (bool ok, bytes4 sel, uint256 credits, uint256 pc, uint256 pr, uint256 paid) =
            _settleEphOnce(c0, r0, gasUsed, gp, maxCharge);
        if (uint256(c0) >= credits && credits != 0) {
            assertTrue(ok, "should settle");
            assertEq(pc, uint256(c0) - credits);
            assertLe(paid, r0);
            assertEq(pr, uint256(r0) - paid);
        } else {
            assertFalse(ok, "should refuse");
            assertEq(sel, GasTank.NoCredits.selector);
            assertEq(pc, c0);
            assertEq(pr, r0);
            assertEq(paid, 0);
        }
    }

    /// @notice EPH backing, locked rate: never above r0 / c0 per credit, and what is left per credit never drops.
    /// forge-config: default.fuzz.runs = 10000
    function testFuzz_settleEphLockedRate(uint112 c0, uint112 r0, uint32 gasUsed, uint40 gp, uint112 maxCharge) public {
        vm.assume(c0 != 0 && gp != 0);
        (bool ok,, uint256 credits, uint256 pc, uint256 pr, uint256 paid) =
            _settleEphOnce(c0, r0, gasUsed, gp, maxCharge);
        vm.assume(ok);
        assertLe(paid * uint256(c0), credits * uint256(r0), "paid above the locked rate");
        assertGe(pr * uint256(c0), uint256(r0) * pc, "rate left for the account dropped");
    }

    /// @dev Plain forge smoke: one pass through every handler path, so a broken model fails outside the fuzzer too.
    function test_handlerPathsSmoke() public {
        h.depositEth(0, 1 ether);
        h.buyWithEph(1, 1e24, 2e10);
        h.charge(0, 0, 100_000, 10 gwei, 1 ether, false);
        h.charge(1, 1, 100_000, 10 gwei, 1 ether, true);
        h.charge(2, 0, 100_000, 10 gwei, 1 ether, false); // no credits: refused
        h.setSigner(0, true);
        h.charge(0, 1, 50_000, 5 gwei, 1 ether, false);
        for (uint256 k = 0; k < 7; k++) {
            h.forged(k % 3, k, 7 gwei, 0x1234 + k, address(0xCAFE));
        }
        h.claim(0);
        h.claim(1);
        h.refund(1, 2 days);
        h.refund(0, 2 days);
        assertEq(h.settledEth(), 2);
        assertEq(h.settledEph(), 1);
        assertEq(h.refusedCharges(), 1);
        assertEq(h.forgedTried(), 7);
        invariant_exactSolvency();
        invariant_conservation();
        invariant_mirror();
        invariant_settleCharges();
        invariant_forgedVouchersRefused();
        invariant_payoutsAndDailyCap();
    }
}
