// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {Base} from "../Base.t.sol";
import {RelayerParams} from "../../src/RelayerParams.sol";
import {RelayerRegistry} from "../../src/RelayerRegistry.sol";
import {StealthForwarder, Sponsor} from "../../src/StealthForwarder.sol";
import {MockEPH} from "../mocks/Mocks.sol";

/// @notice Bond accounting handler: six admitted relayers go through register, addBond, requestExit, withdrawBond,
///         liveness slashes (slashLate on a withdrawal that ran late) and timelocked ejections, with time warps.
///         Every registry call is made with a low-level call and its outcome (success or the exact error
///         selector) is compared with a plain model of the registry. The model also books every EPH amount that
///         enters or leaves the registry, so the invariants can compare the bonded total three ways: the
///         registry's EPH balance, the sum of on-chain bonds, and deposits minus payouts minus slashes.
contract BondHandler is Test {
    struct Model {
        uint256 bond;
        uint64 exitAt;
        bool registered;
        bool ejected;
        bool unadmitted; // an EJECT also withdraws the admission
    }

    uint256 public constant N = 6;
    bytes4 internal constant OK = bytes4(0);
    bytes4 internal constant NO_DATA = bytes4(0xffffffff);

    RelayerRegistry public registry;
    StealthForwarder public fwd;
    RelayerParams public params;
    MockEPH public eph;
    address public gov;
    address public bountyPool;
    uint256 internal stealthPk;
    address public stealth;
    address public recipient = makeAddr("bond.recipient");
    address public executor = makeAddr("bond.executor");
    address public claimant = makeAddr("bond.claimant");

    uint256[N] internal pks;
    address[N] public actors;
    Model[N] internal model;
    uint256 internal wNonce;

    // ghost ledger of EPH in and out of the registry
    uint256 public deposited; // register + addBond
    uint256 public paidOut; // withdrawBond
    uint256 public slashedTotal; // liveness slashes + ejections
    uint256 public toPool; // what the bounty pool received
    uint256 public toClaimant; // what the claimant received

    // call counters (successful calls only), logged after each run
    uint256 public nRegister;
    uint256 public nAddBond;
    uint256 public nExit;
    uint256 public nWithdraw;
    uint256 public nSlash;
    uint256 public nEject;
    uint256 public nRefused; // calls the model expected to revert and that did revert with the expected error

    // first mismatch between the registry and the model, if any
    bool public mismatch;
    string public mismatchWhat;
    bytes4 public mismatchGot;
    bytes4 public mismatchWant;

    constructor(
        RelayerRegistry registry_,
        StealthForwarder fwd_,
        RelayerParams params_,
        MockEPH eph_,
        address gov_,
        address bountyPool_,
        uint256 stealthPk_,
        uint256[N] memory pks_
    ) {
        registry = registry_;
        fwd = fwd_;
        params = params_;
        eph = eph_;
        gov = gov_;
        bountyPool = bountyPool_;
        stealthPk = stealthPk_;
        stealth = vm.addr(stealthPk_);
        pks = pks_;
        for (uint256 i = 0; i < N; i++) {
            actors[i] = vm.addr(pks_[i]);
        }
    }

    // ------------------------------------------------------------------ lifecycle

    function register(uint256 i, uint256 bond) external {
        i = bound(i, 0, N - 1);
        uint256 minBond = _p(RelayerParams.Param.MIN_BOND);
        // one call in eight is below the minimum
        bond = bond % 8 == 0 ? bound(bond, 0, minBond - 1) : bound(bond, minBond, 3 * minBond);
        Model storage m = model[i];
        bytes4 want = m.registered
            ? RelayerRegistry.AlreadyRegistered.selector
            : m.unadmitted
                ? RelayerRegistry.NotAdmitted.selector
                : bond < minBond ? RelayerRegistry.BondTooLow.selector : OK;

        uint256 walletBefore = eph.balanceOf(actors[i]);
        bytes4 got = _call(actors[i], abi.encodeCall(RelayerRegistry.register, (bond, actors[i], bytes32(i))));
        if (!_expect(got, want, "register")) return;
        if (want != OK) return;
        _expectEq(walletBefore - eph.balanceOf(actors[i]), bond, "register: wallet debit");
        model[i] = Model(bond, 0, true, false, false);
        deposited += bond;
        nRegister++;
    }

    function addBond(uint256 i, uint256 amount) external {
        i = bound(i, 0, N - 1);
        amount = bound(amount, 0, _p(RelayerParams.Param.MIN_BOND));
        Model storage m = model[i];
        bytes4 want = m.registered ? OK : RelayerRegistry.NotRegistered.selector;

        uint256 walletBefore = eph.balanceOf(actors[i]);
        bytes4 got = _call(actors[i], abi.encodeCall(RelayerRegistry.addBond, (amount)));
        if (!_expect(got, want, "addBond")) return;
        if (want != OK) return;
        _expectEq(walletBefore - eph.balanceOf(actors[i]), amount, "addBond: wallet debit");
        m.bond += amount;
        deposited += amount;
        nAddBond++;
    }

    function requestExit(uint256 i) external {
        i = bound(i, 0, N - 1);
        Model storage m = model[i];
        bytes4 want = !m.registered
            ? RelayerRegistry.NotRegistered.selector
            : m.exitAt != 0 ? RelayerRegistry.Exiting.selector : OK;

        bytes4 got = _call(actors[i], abi.encodeCall(RelayerRegistry.requestExit, ()));
        if (!_expect(got, want, "requestExit")) return;
        if (want != OK) return;
        m.exitAt = uint64(vm.getBlockTimestamp() + _p(RelayerParams.Param.UNBOND_DELAY));
        nExit++;
    }

    function withdrawBond(uint256 i, uint256 secs) external {
        i = bound(i, 0, N - 1);
        // one call in three jumps far enough to pass UNBOND_DELAY, the others stay short
        _warp(secs % 3 == 0 ? bound(secs, 0, 8 days) : bound(secs, 0, 2 hours));
        Model storage m = model[i];
        bytes4 want = m.exitAt == 0
            ? RelayerRegistry.NotExiting.selector
            : vm.getBlockTimestamp() < m.exitAt ? RelayerRegistry.TooEarly.selector : OK;

        uint256 walletBefore = eph.balanceOf(actors[i]);
        bytes4 got = _call(actors[i], abi.encodeCall(RelayerRegistry.withdrawBond, ()));
        if (!_expect(got, want, "withdrawBond")) return;
        if (want != OK) return;
        _expectEq(eph.balanceOf(actors[i]) - walletBefore, m.bond, "withdrawBond: payout");
        paidOut += m.bond;
        bool unadmitted = m.unadmitted;
        delete model[i];
        model[i].unadmitted = unadmitted; // the registry record is gone, the admission stays withdrawn
        nWithdraw++;
    }

    // ------------------------------------------------------------------ slashes

    /// @dev A fresh withdrawal from the delegated stealth address runs late, then the claimant proves the broken
    ///      Receipt of relayer i with slashLate. One call in eight waits past the claim window first. A slash that
    ///      went through is tried a second time and must be refused with AlreadySlashed.
    function slashLate(uint256 i, uint256 lateBy, uint256 gate) external {
        i = bound(i, 0, N - 1);
        uint64 relayBy = uint64(vm.getBlockTimestamp());
        StealthForwarder.Withdrawal memory w = StealthForwarder.Withdrawal({
            stealth: stealth,
            token: address(eph),
            amount: 1e18,
            recipient: recipient,
            maxFee: 0,
            nonce: ++wNonce,
            notBefore: relayBy,
            deadline: relayBy + 1 days,
            exclusiveRelayer: address(0),
            exclusiveUntil: 0
        });
        bytes32 digest = fwd.hashWithdrawal(w);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(stealthPk, digest);
        _warp(_p(RelayerParams.Param.LATE_GRACE) + 1 + bound(lateBy, 0, 1 hours));
        StealthForwarder.Pull memory p;
        p.mode = StealthForwarder.Mode.DELEGATE;
        Sponsor memory sp;
        vm.prank(executor);
        fwd.withdraw(w, abi.encodePacked(r, s, v), p, 0, sp);

        bool windowClosed = gate % 8 == 0;
        if (windowClosed) _warp(_p(RelayerParams.Param.CLAIM_WINDOW));

        RelayerRegistry.Receipt memory rc = RelayerRegistry.Receipt(actors[i], digest, relayBy);
        (v, r, s) = vm.sign(pks[i], registry.hashReceipt(rc));
        bytes memory call = abi.encodeCall(RelayerRegistry.slashLate, (rc, abi.encodePacked(r, s, v)));

        Model storage m = model[i];
        bytes4 want = !m.registered
            ? RelayerRegistry.NotRegistered.selector
            : windowClosed ? RelayerRegistry.ClaimWindowClosed.selector : OK;

        uint256 poolBefore = eph.balanceOf(bountyPool);
        uint256 claimantBefore = eph.balanceOf(claimant);
        bytes4 got = _call(claimant, call);
        if (!_expect(got, want, "slashLate")) return;
        if (want != OK) return;

        uint256 liveness = _p(RelayerParams.Param.MIN_BOND) * _p(RelayerParams.Param.LIVENESS_SLASH_BPS) / 10_000;
        uint256 amount = liveness < m.bond ? liveness : m.bond;
        uint256 reward = amount * _p(RelayerParams.Param.CLAIMANT_REWARD_BPS) / 10_000;
        _expectEq(eph.balanceOf(claimant) - claimantBefore, reward, "slashLate: claimant reward");
        _expectEq(eph.balanceOf(bountyPool) - poolBefore, amount - reward, "slashLate: pool share");
        m.bond -= amount;
        slashedTotal += amount;
        toClaimant += reward;
        toPool += amount - reward;
        nSlash++;

        _expect(_call(claimant, call), RelayerRegistry.AlreadySlashed.selector, "slashLate: second slash");
    }

    /// @dev Timelocked EJECT through RelayerParams, the only path to governanceSlash. Rare, because the 2 day
    ///      timelock moves time a long way.
    function eject(uint256 i, uint256 bps, uint256 gate) external {
        if (gate % 6 != 0) return;
        i = bound(i, 0, N - 1);
        Model storage m = model[i];
        if (!m.registered) return; // params.execute would revert for the whole queued proposal
        bps = bound(bps, 0, _p(RelayerParams.Param.EVIDENCE_SLASH_MAX_BPS));
        vm.prank(gov);
        bytes32 id = params.queue(RelayerParams.Kind.EJECT, 0, actors[i], bps, keccak256(abi.encode("evidence", i)));
        _warp(2 days);
        uint256 poolBefore = eph.balanceOf(bountyPool);
        params.execute(id);

        uint256 amount = m.bond * bps / 10_000;
        _expectEq(eph.balanceOf(bountyPool) - poolBefore, amount, "eject: pool share");
        m.bond -= amount;
        m.ejected = true;
        m.unadmitted = true;
        if (m.exitAt == 0) m.exitAt = uint64(vm.getBlockTimestamp() + _p(RelayerParams.Param.UNBOND_DELAY));
        slashedTotal += amount;
        toPool += amount;
        nEject++;
    }

    function warp(uint256 secs) external {
        _warp(bound(secs, 0, 1 days));
    }

    // ------------------------------------------------------------------ views for the invariants

    function modelOf(uint256 i) external view returns (Model memory) {
        return model[i];
    }

    // ------------------------------------------------------------------ internals

    function _p(RelayerParams.Param k) internal view returns (uint256) {
        return params.get(k);
    }

    function _warp(uint256 secs) internal {
        vm.warp(vm.getBlockTimestamp() + secs);
    }

    /// @dev OK on success, the 4 byte selector on a revert with data, NO_DATA on an empty or short revert.
    function _call(address from, bytes memory data) internal returns (bytes4) {
        vm.prank(from);
        (bool ok, bytes memory ret) = address(registry).call(data);
        if (ok) return OK;
        if (ret.length < 4) return NO_DATA;
        return bytes4(ret);
    }

    function _expect(bytes4 got, bytes4 want, string memory what) internal returns (bool) {
        if (got == want) {
            if (want != OK) nRefused++;
            return true;
        }
        if (!mismatch) {
            mismatch = true;
            mismatchWhat = what;
            mismatchGot = got;
            mismatchWant = want;
        }
        return false;
    }

    function _expectEq(uint256 got, uint256 want, string memory what) internal {
        if (got != want && !mismatch) {
            mismatch = true;
            mismatchWhat = what;
        }
    }
}

/// @notice C-135: the bonded total (the registry's EPH balance) equals the sum of relayer bonds after every step of
///         register, addBond, exit, withdraw, slash and ejection sequences, and both equal the booked ledger.
///         256 runs per invariant, depth 64, fixed seed so a failing sequence replays for everyone.
/// forge-config: default.fuzz.seed = "0x135"
contract BondAccountingInvariant is Base {
    BondHandler h;

    function setUp() public override {
        super.setUp();
        uint256[6] memory pks = [uint256(0xB0D1), 0xB0D2, 0xB0D3, 0xB0D4, 0xB0D5, 0xB0D6];

        // the stealth address delegates to StealthDelegate so the forwarder can pull with Mode.DELEGATE
        vm.signAndAttachDelegation(address(delegate), stealthPk);
        require(stealth.code.length != 0, "delegation not attached");

        h = new BondHandler(registry, fwd, params, eph, gov, bountyPool, stealthPk, pks);
        for (uint256 i = 0; i < 6; i++) {
            address a = h.actors(i);
            vm.prank(launcher);
            eph.transfer(a, 100 * BOND);
            _admit(a);
            vm.prank(a);
            eph.approve(address(registry), type(uint256).max);
        }
        // start with half of the relayers bonded
        for (uint256 i = 0; i < 3; i++) {
            h.register(i, 1);
        }
        require(h.nRegister() == 3 && !h.mismatch(), "setUp registrations");

        targetContract(address(h));
        bytes4[] memory sel = new bytes4[](7);
        sel[0] = BondHandler.register.selector;
        sel[1] = BondHandler.addBond.selector;
        sel[2] = BondHandler.requestExit.selector;
        sel[3] = BondHandler.withdrawBond.selector;
        sel[4] = BondHandler.slashLate.selector;
        sel[5] = BondHandler.eject.selector;
        sel[6] = BondHandler.warp.selector;
        targetSelector(FuzzSelector(address(h), sel));
    }

    /// @notice 1. Bonded total == sum of relayer bonds == deposits - payouts - slashes.
    /// forge-config: default.invariant.runs = 256
    /// forge-config: default.invariant.depth = 64
    /// forge-config: default.invariant.fail-on-revert = true
    function invariant_bondedTotalEqualsSumOfBonds() public view {
        uint256 sum;
        for (uint256 i = 0; i < 6; i++) {
            (uint128 bond,,,,,) = registry.relayers(h.actors(i));
            sum += bond;
        }
        uint256 held = eph.balanceOf(address(registry));
        assertEq(held, sum, "registry balance != sum of bonds");
        assertEq(held, h.deposited() - h.paidOut() - h.slashedTotal(), "registry balance != booked ledger");
    }

    /// @notice 2. Each relayer's record equals the model: bond, exitAt, registered, ejected. A relayer that is not
    ///         registered has no bond and no exit time left behind.
    /// forge-config: default.invariant.runs = 256
    /// forge-config: default.invariant.depth = 64
    /// forge-config: default.invariant.fail-on-revert = true
    function invariant_perRelayerRecordMatchesModel() public view {
        for (uint256 i = 0; i < 6; i++) {
            (uint128 bond, uint64 exitAt, bool reg, bool ejected,,) = registry.relayers(h.actors(i));
            BondHandler.Model memory m = h.modelOf(i);
            assertEq(bond, m.bond, "bond");
            assertEq(exitAt, m.exitAt, "exitAt");
            assertEq(reg, m.registered, "registered");
            assertEq(ejected, m.ejected, "ejected");
            if (!reg) {
                assertEq(bond, 0, "bond left on an unregistered relayer");
                assertEq(exitAt, 0, "exitAt left on an unregistered relayer");
            }
        }
    }

    /// @notice 3. Every slashed unit went to the bounty pool or the claimant, nothing else.
    /// forge-config: default.invariant.runs = 256
    /// forge-config: default.invariant.depth = 64
    /// forge-config: default.invariant.fail-on-revert = true
    function invariant_slashesReachPoolAndClaimant() public view {
        assertEq(h.toPool() + h.toClaimant(), h.slashedTotal(), "slash split");
        assertEq(eph.balanceOf(bountyPool), h.toPool(), "bounty pool");
        assertEq(eph.balanceOf(h.claimant()), h.toClaimant(), "claimant");
    }

    /// @notice 4. Every registry call succeeded or reverted exactly as the model predicted.
    /// forge-config: default.invariant.runs = 256
    /// forge-config: default.invariant.depth = 64
    /// forge-config: default.invariant.fail-on-revert = true
    function invariant_callsMatchModel() public view {
        if (h.mismatch()) {
            revert(
                string.concat(
                    "registry diverged from the model at ",
                    h.mismatchWhat(),
                    ": got ",
                    vm.toString(abi.encodePacked(h.mismatchGot())),
                    " want ",
                    vm.toString(abi.encodePacked(h.mismatchWant()))
                )
            );
        }
    }

    function afterInvariant() external {
        emit log_named_uint("register", h.nRegister());
        emit log_named_uint("addBond", h.nAddBond());
        emit log_named_uint("requestExit", h.nExit());
        emit log_named_uint("withdrawBond", h.nWithdraw());
        emit log_named_uint("slashLate", h.nSlash());
        emit log_named_uint("eject", h.nEject());
        emit log_named_uint("refused as predicted", h.nRefused());
    }
}
