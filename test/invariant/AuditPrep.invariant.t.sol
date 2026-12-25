// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {Base} from "../Base.t.sol";
import {StealthForwarder, Sponsor} from "../../src/StealthForwarder.sol";
import {StealthDelegate} from "../../src/StealthDelegate.sol";
import {GasTank} from "../../src/GasTank.sol";
import {RelayerParams} from "../../src/RelayerParams.sol";

interface IBal {
    function balanceOf(address) external view returns (uint256);
}

function selectorOf(bytes memory ret) pure returns (bytes4 sel) {
    if (ret.length < 4) return bytes4(0);
    assembly {
        sel := mload(add(ret, 32))
    }
}

/// @notice ERC-20 that, once armed, calls back into the relay while the delegated stealth is paying out: it tries a
///         second, fully signed withdrawal through the forwarder (must hit the transient once-per-tx guard) and a
///         direct StealthDelegate.pull on another delegated stealth (must hit OnlyForwarder). It records outcomes
///         instead of bubbling them, so the outer sweep still completes and the invariants can check what happened.
contract ReentrantToken {
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    address public immutable fwd;
    bytes public innerCall;
    address public innerStealth;
    address public innerToken;
    bool public armed;

    uint256 public reentries;
    uint256 public fwdReentrySucceeded;
    uint256 public fwdReentryWrongError;
    uint256 public delegateReentrySucceeded;
    uint256 public delegateReentryWrongError;

    constructor(address fwd_) {
        fwd = fwd_;
    }

    function mint(address to, uint256 a) external {
        balanceOf[to] += a;
    }

    function arm(bytes calldata call_, address stealth_, address token_) external {
        innerCall = call_;
        innerStealth = stealth_;
        innerToken = token_;
        armed = true;
    }

    function disarm() external {
        armed = false;
    }

    function approve(address s, uint256 a) external returns (bool) {
        allowance[msg.sender][s] = a;
        return true;
    }

    function transfer(address to, uint256 a) external returns (bool) {
        balanceOf[msg.sender] -= a;
        balanceOf[to] += a;
        _hook();
        return true;
    }

    function transferFrom(address f, address to, uint256 a) external returns (bool) {
        uint256 al = allowance[f][msg.sender];
        if (al != type(uint256).max) allowance[f][msg.sender] = al - a;
        balanceOf[f] -= a;
        balanceOf[to] += a;
        _hook();
        return true;
    }

    function _hook() private {
        if (!armed) return;
        armed = false;
        reentries++;
        (bool ok, bytes memory ret) = fwd.call(innerCall);
        if (ok) fwdReentrySucceeded++;
        else if (selectorOf(ret) != StealthForwarder.OneWithdrawalPerTx.selector) fwdReentryWrongError++;
        (ok, ret) = innerStealth.call(abi.encodeCall(StealthDelegate.pull, (innerToken, address(this), 1)));
        if (ok) delegateReentrySucceeded++;
        else if (selectorOf(ret) != StealthDelegate.OnlyForwarder.selector) delegateReentryWrongError++;
    }
}

/// @notice Registered relayer contract. When the tank pays its claim it re-enters claim() once from receive().
contract ReentrantRelayer {
    GasTank public immutable tank;
    uint256 public received;
    uint256 public reentries;
    uint256 public reentryFailed;
    bool private _inside;

    constructor(GasTank tank_) {
        tank = tank_;
    }

    function claim() external {
        tank.claim();
    }

    receive() external payable {
        received += msg.value;
        if (msg.sender != address(tank) || _inside) return;
        _inside = true;
        reentries++;
        (bool ok,) = address(tank).call(abi.encodeCall(GasTank.claim, ()));
        if (!ok) reentryFailed++;
        _inside = false;
    }
}

/// @notice Integrator contract. When the tank pays its refund it re-enters refund() (must revert RefundNotReady)
///         and claim() (must pay nothing) from receive().
contract ReentrantIntegrator {
    GasTank public immutable tank;
    uint256 public received;
    uint256 public reentries;
    uint256 public refundReentryNotRefused;
    uint256 public claimReentryFailed;
    bool private _inside;

    constructor(GasTank tank_) {
        tank = tank_;
    }

    function deposit() external payable {
        tank.depositEth{value: msg.value}(address(this));
    }

    function requestRefund() external {
        tank.requestRefund();
    }

    function refund() external {
        tank.refund();
    }

    receive() external payable {
        received += msg.value;
        if (msg.sender != address(tank) || _inside) return;
        _inside = true;
        reentries++;
        (bool ok, bytes memory ret) = address(tank).call(abi.encodeCall(GasTank.refund, ()));
        if (ok || selectorOf(ret) != GasTank.RefundNotReady.selector) refundReentryNotRefused++;
        (ok,) = address(tank).call(abi.encodeCall(GasTank.claim, ()));
        if (!ok) claimReentryFailed++;
        _inside = false;
    }
}

/// @notice C-190 handler. Four stealth keys, each EIP-7702 delegated to StealthDelegate, hold EPH, a plain ERC-20 and
///         a re-entrant ERC-20. Three relayers (two EOAs and a registered re-entrant contract) sweep them in DELEGATE
///         mode to three recipients with random amounts (zero included), fees and fee caps, including the exact
///         MAX_FEE_BPS boundary and one wei above it, while governance moves MAX_FEE_BPS through the timelock. The
///         handler keeps an exact expected balance for every tracked address and token and predicts every outcome
///         before the call; any deviation is a ghost flag. Other actions: sponsored sweeps that pay the re-entrant
///         relayer through the GasTank, relayer claims and integrator refunds that re-enter the tank, replays of
///         executed withdrawals, zero-value calls into every entry point, and time warps.
/// @author Sirius (@siriusthemaster)
contract AuditPrepHandler is Test {
    uint256 constant NS = 4;
    uint256 constant NT = 3;
    uint256 constant NR = 3;
    uint256 constant MAX_CHARGE = 2e13; // below (60k overhead) * 1 gwei, so every sponsored charge is exactly maxCharge
    /// @dev Integrator credits start at INITIAL_CREDITS and top-ups add at most MAX_TOP_UP, both a few MAX_CHARGE, so
    ///      a short run of sponsored sweeps drains the tank, hits NoCredits, and a later top-up recovers it.
    uint256 public constant INITIAL_CREDITS = 5e13;
    uint256 constant MAX_TOP_UP = 4e13;

    StealthForwarder public immutable fwd;
    StealthDelegate public immutable delegate;
    GasTank public immutable tank;
    RelayerParams public immutable params;
    ReentrantToken public immutable reTok;
    ReentrantRelayer public immutable reRelayer;
    ReentrantIntegrator public immutable reIntegrator;
    address public immutable gov;
    address public immutable integrator;
    uint256 private immutable _integratorPk;

    uint256[NS] public stealthPks;
    address[NS] public stealths;
    address[NT] public tokens;
    address[NR] public recipients;
    address[NR] public relayers;

    /// @notice Tracked addresses: stealths, recipients, relayers, forwarder, delegate, handler.
    address[] public tracked;
    mapping(address => mapping(address => uint256)) public expected; // token => holder => balance

    // tank mirror
    uint256 public ghostIntegratorCredits;
    uint256 public ghostReIntegratorCredits;
    uint256 public ghostOwedReRelayer;
    uint256 public ghostClaimedReRelayer;
    uint256 public ghostRefundedReIntegrator;
    uint64 public reIntegratorRefundAt;

    // executed withdrawals for replay
    StealthForwarder.Withdrawal[] internal _done;
    bytes[] internal _doneSig;
    address[] internal _doneBy;
    uint256[] internal _doneFee;
    uint256[] internal _doneBps;
    bytes32[] public innerDigests;
    uint256 private _nonce;

    // ghost flags: every one must stay zero
    uint256 public modelMismatch;
    uint256 public feeCapBreach;
    uint256 public feeErrorWrong;
    uint256 public executionRecordWrong;
    uint256 public replayNotRefused;
    uint256 public zeroValueNotInert;
    uint256 public tankMismatch;
    uint256 public creditErrorWrong;
    uint256 public noCreditsNotInert;
    uint256 public digestMismatch;
    bytes public lastUnexpected;

    // coverage counters
    uint256 public sweepsOk;
    uint256 public zeroAmountSweepsOk;
    uint256 public feeTooHighSeen;
    uint256 public boundaryFeeOk;
    uint256 public reentrantSweeps;
    uint256 public sponsoredOk;
    uint256 public zeroChargeOk;
    uint256 public noCreditsSeen;
    uint256 public creditRecoveries;
    /// @dev Set by a NoCredits refusal, cleared by a recovery. A recovery needs a positive top-up after the refusal
    ///      (toppedUpSinceExhausted), so a smaller charge that the leftover credits already covered does not count.
    bool public creditsExhausted;
    bool public toppedUpSinceExhausted;
    uint256 public replays;
    uint256 public zeroCallsRun;
    uint256 public maxFeeChanges;

    constructor(
        StealthForwarder fwd_,
        StealthDelegate delegate_,
        GasTank tank_,
        RelayerParams params_,
        ReentrantToken reTok_,
        ReentrantRelayer reRelayer_,
        ReentrantIntegrator reIntegrator_,
        address[2] memory tokens_,
        address[2] memory eoaRelayers,
        address gov_,
        uint256 integratorPk_
    ) {
        fwd = fwd_;
        delegate = delegate_;
        tank = tank_;
        params = params_;
        reTok = reTok_;
        reRelayer = reRelayer_;
        reIntegrator = reIntegrator_;
        gov = gov_;
        _integratorPk = integratorPk_;
        integrator = vm.addr(integratorPk_);
        tokens = [tokens_[0], tokens_[1], address(reTok_)];
        relayers = [eoaRelayers[0], eoaRelayers[1], address(reRelayer_)];
        for (uint256 i = 0; i < NS; i++) {
            stealthPks[i] = 0x5EA1_0000 + i;
            stealths[i] = vm.addr(stealthPks[i]);
            vm.etch(stealths[i], abi.encodePacked(hex"ef0100", address(delegate_)));
            tracked.push(stealths[i]);
        }
        for (uint256 i = 0; i < NR; i++) {
            recipients[i] = makeAddr(string.concat("c190-recipient-", vm.toString(i)));
            tracked.push(recipients[i]);
            tracked.push(relayers[i]);
        }
        tracked.push(address(fwd_));
        tracked.push(address(delegate_));
        tracked.push(address(this));
    }

    /// @notice Called once by the suite after it funded the stealths, so the mirror starts from real balances.
    function snapshot() external {
        for (uint256 t = 0; t < NT; t++) {
            for (uint256 i = 0; i < tracked.length; i++) {
                expected[tokens[t]][tracked[i]] = IBal(tokens[t]).balanceOf(tracked[i]);
            }
        }
        (ghostIntegratorCredits,,,,) = tank.accounts(integrator);
    }

    function trackedCount() external view returns (uint256) {
        return tracked.length;
    }

    function innerDigestCount() external view returns (uint256) {
        return innerDigests.length;
    }

    // ------------------------------------------------------------------ helpers

    function _bal(address token, address who) internal view returns (uint256) {
        return IBal(token).balanceOf(who);
    }

    function _sign(uint256 pk, bytes32 digest) internal pure returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, digest);
        return abi.encodePacked(r, s, v);
    }

    function _now() internal view returns (uint64) {
        return uint64(vm.getBlockTimestamp());
    }

    function _newW(uint256 si, address token, uint256 amount, address rcpt, uint256 maxFee)
        internal
        returns (StealthForwarder.Withdrawal memory w)
    {
        w = StealthForwarder.Withdrawal({
            stealth: stealths[si],
            token: token,
            amount: amount,
            recipient: rcpt,
            maxFee: maxFee,
            nonce: ++_nonce,
            notBefore: _now(),
            deadline: _now() + 1 days,
            exclusiveRelayer: address(0),
            exclusiveUntil: 0
        });
    }

    function _delegatePull() internal pure returns (StealthForwarder.Pull memory p) {
        p.mode = StealthForwarder.Mode.DELEGATE;
    }

    function _noSponsor() internal pure returns (Sponsor memory sp) {}

    function _unexpected(bytes memory ret) internal {
        lastUnexpected = ret;
    }

    function _book(StealthForwarder.Withdrawal memory w, bytes memory sig, uint256 fee, address by, bytes32 digest)
        internal
    {
        expected[w.token][w.stealth] -= w.amount;
        expected[w.token][w.recipient] += w.amount - fee;
        expected[w.token][by] += fee;
        (uint64 at, address rec) = fwd.executions(digest);
        if (at != _now() || rec != by) executionRecordWrong++;
        _done.push(w);
        _doneSig.push(sig);
        _doneBy.push(by);
        _doneFee.push(fee);
        _doneBps.push(params.get(RelayerParams.Param.MAX_FEE_BPS));
    }

    // ------------------------------------------------------------------ actions

    /// @notice Unsponsored DELEGATE sweep with a fee picked to probe both caps (maxFee and MAX_FEE_BPS).
    function sweep(uint256 seed, uint256 amountSeed, uint256 feeSeed, uint256 maxFeeSeed) external {
        uint256 si = seed % NS;
        address token = tokens[(seed >> 8) % NT];
        address rcpt = recipients[(seed >> 16) % NR];
        address by = relayers[(seed >> 24) % NR];
        uint256 bal = _bal(token, stealths[si]);

        uint256 amount = (seed >> 32) % 8 == 0 ? 0 : bound(amountSeed, 0, bal + bal / 8 + 1);
        uint256 bps = params.get(RelayerParams.Param.MAX_FEE_BPS);
        uint256 cap = amount * bps / 10_000;
        uint256 fee;
        uint256 maxFee;
        uint256 mode = (seed >> 40) % 5;
        if (mode == 0) {
            fee = bound(feeSeed, 0, cap);
            maxFee = bound(maxFeeSeed, fee, type(uint128).max);
        } else if (mode == 1) {
            fee = cap; // exactly at the protocol cap
            maxFee = cap;
        } else if (mode == 2) {
            fee = cap + 1; // one wei above the protocol cap
            maxFee = type(uint128).max;
        } else if (mode == 3) {
            fee = bound(feeSeed, 1, cap == 0 ? 1 : cap);
            maxFee = fee - 1; // one wei above the signed cap
        } else {
            fee = bound(feeSeed, 0, amount);
            maxFee = bound(maxFeeSeed, 0, amount);
        }

        StealthForwarder.Withdrawal memory w = _newW(si, token, amount, rcpt, maxFee);
        bytes32 digest = fwd.hashWithdrawal(w);
        bytes memory sig = _sign(stealthPks[si], digest);

        bool arm = token == address(reTok) && (seed >> 48) % 2 == 0;
        if (arm) _armReentry(si);

        bool feeOk = fee <= maxFee && fee * 10_000 <= amount * bps;
        bool ok = feeOk && amount <= bal;

        vm.prank(by);
        (bool success, bytes memory ret) =
            address(fwd).call(abi.encodeCall(fwd.withdraw, (w, sig, _delegatePull(), fee, _noSponsor())));
        if (arm) reTok.disarm();

        if (success != ok) {
            modelMismatch++;
            _unexpected(ret);
        }
        if (!feeOk) {
            feeTooHighSeen++;
            if (selectorOf(ret) != StealthForwarder.FeeTooHigh.selector) feeErrorWrong++;
        }
        if (!success) return;
        if (!feeOk) feeCapBreach++;
        // The execution record is checked under the digest the stealth signed, not the one the forwarder returned.
        if (abi.decode(ret, (bytes32)) != digest) digestMismatch++;
        _book(w, sig, fee, by, digest);
        sweepsOk++;
        if (amount == 0) zeroAmountSweepsOk++;
        if (fee == cap && cap != 0) boundaryFeeOk++;
        if (arm) reentrantSweeps++;
    }

    /// @dev The re-entrant token tries a fully signed EPH withdrawal from the next stealth. If the once-per-tx guard
    ///      were missing it would execute and move EPH outside the mirror.
    function _armReentry(uint256 si) internal {
        uint256 other = (si + 1) % NS;
        StealthForwarder.Withdrawal memory inner = _newW(other, tokens[0], 1, recipients[0], 0);
        bytes32 d = fwd.hashWithdrawal(inner);
        innerDigests.push(d);
        bytes memory call_ = abi.encodeCall(
            fwd.withdraw, (inner, _sign(stealthPks[other], d), _delegatePull(), uint256(0), _noSponsor())
        );
        reTok.arm(call_, stealths[other], tokens[0]);
    }

    /// @notice Sponsored DELEGATE sweep by the registered re-entrant relayer. Fee must be zero; the GasTank charges
    ///         the integrator exactly maxCharge (zero included) and owes it to the relayer.
    function sponsoredSweep(uint256 seed, uint256 amountSeed, uint256 chargeSeed) external {
        uint256 si = seed % NS;
        address token = tokens[(seed >> 8) % 2];
        address rcpt = recipients[(seed >> 16) % NR];
        uint256 bal = _bal(token, stealths[si]);
        uint256 amount = (seed >> 32) % 6 == 0 ? 0 : bound(amountSeed, 0, bal);
        uint256 maxCharge = (seed >> 40) % 6 == 0 ? 0 : bound(chargeSeed, 0, MAX_CHARGE);

        StealthForwarder.Withdrawal memory w = _newW(si, token, amount, rcpt, bound(seed, 0, amount));
        bytes32 digest = fwd.hashWithdrawal(w);
        bytes memory sig = _sign(stealthPks[si], digest);
        Sponsor memory sp = Sponsor({
            integrator: integrator,
            maxChargeWei: maxCharge,
            maxGasPrice: 100 gwei,
            payIn: 0,
            deadline: _now() + 1 hours,
            signature: ""
        });
        sp.signature = _sign(_integratorPk, tank.hashVoucher(sp, digest));

        bool ok = ghostIntegratorCredits >= maxCharge;
        (uint256 credBefore,,,,) = tank.accounts(integrator);
        uint256 owedBefore = tank.owedEth(address(reRelayer));
        uint256 tankBefore = address(tank).balance;
        uint256 stealthBefore = _bal(token, stealths[si]);
        vm.txGasPrice(1 gwei);
        vm.prank(address(reRelayer));
        (bool success, bytes memory ret) =
            address(fwd).call(abi.encodeCall(fwd.withdraw, (w, sig, _delegatePull(), 0, sp)));
        if (success != ok) {
            modelMismatch++;
            _unexpected(ret);
        }
        if (!success) {
            if (!ok) {
                // Credit exhaustion: refused with NoCredits and nothing moved, digest not consumed.
                noCreditsSeen++;
                creditsExhausted = true;
                toppedUpSinceExhausted = false;
                if (selectorOf(ret) != GasTank.NoCredits.selector) creditErrorWrong++;
                (uint256 credAfter,,,,) = tank.accounts(integrator);
                if (
                    credAfter != credBefore || tank.owedEth(address(reRelayer)) != owedBefore
                        || address(tank).balance != tankBefore || _bal(token, stealths[si]) != stealthBefore
                        || fwd.executedAt(digest) != 0
                ) noCreditsNotInert++;
            }
            return;
        }
        if (abi.decode(ret, (bytes32)) != digest) digestMismatch++;
        _book(w, sig, 0, address(reRelayer), digest);
        ghostIntegratorCredits -= maxCharge;
        ghostOwedReRelayer += maxCharge;
        sponsoredOk++;
        if (maxCharge == 0) zeroChargeOk++;
        if (creditsExhausted && toppedUpSinceExhausted && maxCharge != 0) {
            // A charged sponsored sweep settled after an earlier NoCredits and a later positive top-up.
            creditRecoveries++;
            creditsExhausted = false;
            toppedUpSinceExhausted = false;
        }
    }

    function topUp(uint256 amount) external {
        amount = bound(amount, 0, MAX_TOP_UP);
        vm.deal(address(this), amount);
        tank.depositEth{value: amount}(integrator);
        ghostIntegratorCredits += amount;
        if (creditsExhausted && amount != 0) toppedUpSinceExhausted = true;
    }

    /// @notice The re-entrant relayer claims; its receive() re-enters claim(). It must get exactly what it was owed.
    function relayerClaim() external {
        uint256 before = reRelayer.received();
        reRelayer.claim();
        if (reRelayer.received() - before != ghostOwedReRelayer) tankMismatch++;
        ghostClaimedReRelayer += ghostOwedReRelayer;
        ghostOwedReRelayer = 0;
    }

    /// @notice Re-entrant integrator cycle: deposit and request a refund, or take the refund once it is due.
    function integratorCycle(uint256 amount) external {
        if (reIntegratorRefundAt == 0) {
            amount = bound(amount, 0, 1e18);
            vm.deal(address(this), amount);
            reIntegrator.deposit{value: amount}();
            reIntegrator.requestRefund();
            ghostReIntegratorCredits += amount;
            reIntegratorRefundAt = _now() + uint64(tank.REFUND_DELAY());
            return;
        }
        if (_now() < reIntegratorRefundAt) vm.warp(reIntegratorRefundAt);
        uint256 before = reIntegrator.received();
        reIntegrator.refund();
        if (reIntegrator.received() - before != ghostReIntegratorCredits) tankMismatch++;
        ghostRefundedReIntegrator += ghostReIntegratorCredits;
        ghostReIntegratorCredits = 0;
        reIntegratorRefundAt = 0;
    }

    /// @notice Replay an executed withdrawal with fee 0 (always under both fee caps): AlreadyExecuted, or Expired once
    ///         its deadline passed. Nothing may move.
    function replay(uint256 i, uint256 relayerSeed) external {
        if (_done.length == 0) return;
        i = i % _done.length;
        StealthForwarder.Withdrawal memory w = _done[i];
        address by = relayers[relayerSeed % NR];
        bytes4 want =
            _now() > w.deadline ? StealthForwarder.Expired.selector : StealthForwarder.AlreadyExecuted.selector;
        vm.prank(by);
        (bool success, bytes memory ret) =
            address(fwd).call(abi.encodeCall(fwd.withdraw, (w, _doneSig[i], _delegatePull(), 0, _noSponsor())));
        replays++;
        if (success || selectorOf(ret) != want) {
            replayNotRefused++;
            _unexpected(ret);
        }
    }

    /// @notice Zero-value calls into every entry point. Each must either be refused or change nothing.
    function zeroCalls(uint256 which, uint256 seed) external {
        address s = stealths[seed % NS];
        address token = tokens[(seed >> 8) % NT];
        address stranger = address(uint160(0xC190_0000 + (seed >> 16) % 16));
        uint256 tankBefore = address(tank).balance;
        (uint256 credBefore,,,,) = tank.accounts(integrator);
        which = which % 8;
        bool ok;
        bytes memory ret;
        if (which == 0) {
            (ok,) = address(tank).call{value: 0}(abi.encodeCall(GasTank.depositEth, (integrator)));
            if (!ok) zeroValueNotInert++;
        } else if (which == 1) {
            vm.prank(stranger);
            (ok,) = address(tank).call(abi.encodeCall(GasTank.claim, ()));
            if (!ok) zeroValueNotInert++;
        } else if (which == 2) {
            vm.prank(stranger);
            (ok, ret) = s.call(abi.encodeCall(StealthDelegate.pull, (token, stranger, 0)));
            if (ok || selectorOf(ret) != StealthDelegate.OnlyForwarder.selector) zeroValueNotInert++;
        } else if (which == 3) {
            vm.prank(stranger);
            (ok, ret) = address(delegate).call(abi.encodeCall(StealthDelegate.pull, (token, stranger, 0)));
            if (ok || selectorOf(ret) != StealthDelegate.OnlyForwarder.selector) zeroValueNotInert++;
        } else if (which == 4) {
            // empty calldata, zero value: none of these accounts has a receive or fallback
            vm.prank(stranger);
            (bool a,) = address(fwd).call{value: 0}("");
            vm.prank(stranger);
            (bool b,) = address(delegate).call{value: 0}("");
            vm.prank(stranger);
            (bool c,) = s.call{value: 0}("");
            if (a || b || c) zeroValueNotInert++;
        } else if (which == 5) {
            Sponsor memory sp;
            sp.integrator = integrator;
            vm.prank(stranger);
            (ok, ret) = address(tank).call(abi.encodeCall(GasTank.settle, (sp, bytes32(0), stranger, 0)));
            if (ok || selectorOf(ret) != GasTank.OnlyForwarder.selector) zeroValueNotInert++;
        } else if (which == 6) {
            vm.prank(stranger);
            (ok, ret) = address(tank).call(abi.encodeCall(GasTank.refund, ()));
            if (ok || selectorOf(ret) != GasTank.RefundNotReady.selector) zeroValueNotInert++;
        } else {
            // A zero-amount, zero-fee withdrawal signed by nobody: must be refused by the signature check.
            StealthForwarder.Withdrawal memory w = _newW(seed % NS, token, 0, recipients[0], 0);
            bytes memory sig = _sign(0xBAD, fwd.hashWithdrawal(w));
            vm.prank(stranger);
            (ok, ret) = address(fwd).call(abi.encodeCall(fwd.withdraw, (w, sig, _delegatePull(), 0, _noSponsor())));
            if (ok || selectorOf(ret) != StealthForwarder.BadSigner.selector) zeroValueNotInert++;
        }
        (uint256 credAfter,,,,) = tank.accounts(integrator);
        if (address(tank).balance != tankBefore || credAfter != credBefore) zeroValueNotInert++;
        zeroCallsRun++;
    }

    /// @notice Governance moves MAX_FEE_BPS anywhere inside its hard bounds through the timelock.
    function setMaxFeeBps(uint256 v) external {
        (uint256 lo, uint256 hi) = params.bounds(uint8(RelayerParams.Param.MAX_FEE_BPS));
        v = bound(v, lo, hi);
        vm.prank(gov);
        bytes32 id =
            params.queue(RelayerParams.Kind.SET_PARAM, uint8(RelayerParams.Param.MAX_FEE_BPS), address(0), v, 0);
        vm.warp(_now() + params.get(RelayerParams.Param.TIMELOCK_DELAY));
        params.execute(id);
        maxFeeChanges++;
    }

    function warp(uint256 secs) external {
        vm.warp(_now() + bound(secs, 0, 3 days));
    }

    // ------------------------------------------------------------------ views for the suite

    function doneCount() external view returns (uint256) {
        return _done.length;
    }

    /// @return w the executed withdrawal, fee the fee paid, bps MAX_FEE_BPS in force when it ran
    function doneAt(uint256 i) external view returns (StealthForwarder.Withdrawal memory w, uint256 fee, uint256 bps) {
        return (_done[i], _doneFee[i], _doneBps[i]);
    }
}

/// @notice C-190, audit prep for eph-relay v2.1. Stateful invariants for:
///   1. delegated sweep accounting: every token balance of every stealth, recipient, relayer, the forwarder, the
///      delegate and the handler equals an exact mirror (stealth debited amount, recipient credited amount - fee,
///      relayer credited fee); the forwarder and the delegate never hold a token or ETH; every executed digest
///      records the time and the relayer that ran it, and its replay is refused
///   2. zero-value calls: zero-amount sweeps settle and consume their digest; zero-value deposits, claims with
///      nothing owed, zero-amount pulls by strangers, empty zero-value calls, stranger settle and refund calls and
///      an unsigned zero-amount withdrawal are refused or change nothing
///   3. reentrancy: a token that re-enters the forwarder mid-sweep with a valid signed withdrawal always hits
///      OneWithdrawalPerTx and never executes; a direct delegate pull from inside the sweep hits OnlyForwarder; a
///      relayer re-entering claim() and an integrator re-entering refund() and claim() are paid exactly once
///   4. relayer fee cap: no sweep ever pays a fee above w.maxFee or above MAX_FEE_BPS of the amount, under any
///      MAX_FEE_BPS governance can set; a fee one wei above either cap reverts FeeTooHigh, a fee exactly at the
///      MAX_FEE_BPS cap settles
///   5. tank ETH: the GasTank holds exactly the integrators' credits plus the relayer's claim, mirrored exactly;
///      credits are small enough that sponsored sweeps exhaust them: a sweep the credits cannot cover reverts
///      NoCredits and moves nothing, and a later top-up restores sponsored service
/// @author Sirius (@siriusthemaster)
/// forge-config: default.invariant.runs = 256
/// forge-config: default.invariant.depth = 128
/// forge-config: default.invariant.fail-on-revert = true
contract AuditPrepInvariant is Base {
    AuditPrepHandler h;
    ReentrantToken reTok;
    ReentrantRelayer reRelayer;
    ReentrantIntegrator reIntegrator;

    function setUp() public override {
        super.setUp();
        _goLiveEth();
        reTok = new ReentrantToken(address(fwd));
        reRelayer = new ReentrantRelayer(tank);
        reIntegrator = new ReentrantIntegrator(tank);
        vm.prank(launcher);
        eph.transfer(address(reRelayer), 10 * BOND);
        _register(address(reRelayer));

        h = new AuditPrepHandler(
            fwd,
            delegate,
            tank,
            params,
            reTok,
            reRelayer,
            reIntegrator,
            [address(eph), address(plain)],
            [relayer, relayer2],
            gov,
            integratorPk
        );
        for (uint256 i = 0; i < 4; i++) {
            address s = h.stealths(i);
            vm.prank(launcher);
            eph.transfer(s, 1_000_000e18);
            plain.mint(s, 1_000_000e6);
            reTok.mint(s, 1_000_000e18);
        }
        vm.prank(integrator);
        tank.depositEth{value: h.INITIAL_CREDITS()}(integrator);
        h.snapshot();

        targetContract(address(h));
        targetSender(address(0x5E4D01));
        targetSender(address(0x5E4D02));
        bytes4[] memory sel = new bytes4[](12);
        sel[0] = AuditPrepHandler.sweep.selector;
        sel[1] = AuditPrepHandler.sweep.selector; // weighted: sweeps are the point
        sel[2] = AuditPrepHandler.sweep.selector;
        sel[3] = AuditPrepHandler.sponsoredSweep.selector;
        sel[4] = AuditPrepHandler.sponsoredSweep.selector;
        sel[5] = AuditPrepHandler.topUp.selector;
        sel[6] = AuditPrepHandler.relayerClaim.selector;
        sel[7] = AuditPrepHandler.integratorCycle.selector;
        sel[8] = AuditPrepHandler.replay.selector;
        sel[9] = AuditPrepHandler.zeroCalls.selector;
        sel[10] = AuditPrepHandler.setMaxFeeBps.selector;
        sel[11] = AuditPrepHandler.warp.selector;
        targetSelector(FuzzSelector(address(h), sel));
    }

    // ------------------------------------------------------------------ 1. delegated sweep accounting

    function invariant_delegatedSweepAccounting() public view {
        for (uint256 t = 0; t < 3; t++) {
            address token = h.tokens(t);
            for (uint256 i = 0; i < h.trackedCount(); i++) {
                address who = h.tracked(i);
                assertEq(IBal(token).balanceOf(who), h.expected(token, who), "balance off the sweep mirror");
            }
        }
        assertEq(h.executionRecordWrong(), 0, "execution record does not name the time and relayer");
        assertEq(h.digestMismatch(), 0, "forwarder returned a digest other than the signed one");
    }

    function invariant_relayHoldsNothing() public view {
        for (uint256 t = 0; t < 3; t++) {
            address token = h.tokens(t);
            assertEq(IBal(token).balanceOf(address(fwd)), 0, "forwarder holds a token");
            assertEq(IBal(token).balanceOf(address(delegate)), 0, "delegate holds a token");
        }
        assertEq(address(fwd).balance, 0, "forwarder holds ETH");
        assertEq(address(delegate).balance, 0, "delegate holds ETH");
        for (uint256 i = 0; i < 4; i++) {
            assertEq(h.stealths(i).balance, 0, "stealth holds ETH");
        }
    }

    function invariant_replayRefused() public view {
        assertEq(h.replayNotRefused(), 0, "replayed withdrawal not refused with the right error");
    }

    // ------------------------------------------------------------------ 2. zero-value calls

    function invariant_zeroValueInert() public view {
        assertEq(h.zeroValueNotInert(), 0, "zero-value call changed state or was accepted");
    }

    // ------------------------------------------------------------------ 3. reentrancy

    function invariant_reentrancyBlocked() public view {
        assertEq(reTok.fwdReentrySucceeded(), 0, "second withdrawal ran inside a sweep");
        assertEq(reTok.fwdReentryWrongError(), 0, "re-entry into the forwarder not stopped by OneWithdrawalPerTx");
        assertEq(reTok.delegateReentrySucceeded(), 0, "stealth paid a non-forwarder caller");
        assertEq(reTok.delegateReentryWrongError(), 0, "re-entry into the delegate not stopped by OnlyForwarder");
        for (uint256 i = 0; i < h.innerDigestCount(); i++) {
            assertEq(fwd.executedAt(h.innerDigests(i)), 0, "re-entrant withdrawal recorded as executed");
        }
        assertEq(reRelayer.reentryFailed(), 0, "claim re-entry reverted");
        assertEq(reIntegrator.refundReentryNotRefused(), 0, "refund re-entry not refused with RefundNotReady");
        assertEq(reIntegrator.claimReentryFailed(), 0, "claim re-entry from refund reverted");
    }

    // ------------------------------------------------------------------ 4. relayer fee cap

    function invariant_feeCapBounds() public view {
        assertEq(h.feeCapBreach(), 0, "sweep paid a fee above maxFee or MAX_FEE_BPS");
        assertEq(h.feeErrorWrong(), 0, "fee above a cap refused with the wrong error");
        uint256 n = h.doneCount();
        (, uint256 hi) = params.bounds(uint8(RelayerParams.Param.MAX_FEE_BPS));
        for (uint256 i = 0; i < n; i++) {
            (StealthForwarder.Withdrawal memory w, uint256 fee, uint256 bps) = h.doneAt(i);
            assertLe(fee, w.maxFee, "fee above the signed maxFee");
            assertLe(fee * 10_000, w.amount * bps, "fee above MAX_FEE_BPS in force");
            assertLe(bps, hi, "MAX_FEE_BPS above its hard bound");
            assertLe(fee, w.amount, "fee above the amount");
        }
    }

    // ------------------------------------------------------------------ 5. model and tank

    function invariant_modelMatches() public {
        if (h.modelMismatch() != 0) emit log_bytes(h.lastUnexpected());
        assertEq(h.modelMismatch(), 0, "sweep outcome differs from the prediction");
    }

    function invariant_tankEthExact() public view {
        (uint256 c1,,,,) = tank.accounts(integrator);
        (uint256 c2,,,,) = tank.accounts(address(reIntegrator));
        assertEq(c1, h.ghostIntegratorCredits(), "integrator credits off the mirror");
        assertEq(c2, h.ghostReIntegratorCredits(), "re-entrant integrator credits off the mirror");
        assertEq(tank.owedEth(address(reRelayer)), h.ghostOwedReRelayer(), "relayer claim off the mirror");
        assertEq(address(tank).balance, c1 + c2 + h.ghostOwedReRelayer(), "tank ETH is not credits plus claims");
        assertEq(h.tankMismatch(), 0, "claim or refund paid other than exactly once");
        assertEq(h.creditErrorWrong(), 0, "sponsored sweep without credits not refused with NoCredits");
        assertEq(h.noCreditsNotInert(), 0, "NoCredits refusal moved funds, credits or consumed the digest");
        assertEq(reRelayer.received(), h.ghostClaimedReRelayer(), "relayer received other than its claims");
        assertEq(reIntegrator.received(), h.ghostRefundedReIntegrator(), "integrator received other than its refunds");
    }

    // ------------------------------------------------------------------ coverage: the properties are not vacuous

    /// @notice Drives every action once with chosen inputs, so each path the invariants guard is known to be reached.
    function test_handlerReachesEveryPath() public {
        uint256 bpsSeed = 0;
        // mode 1 (fee exactly at the cap), plain token, relayer EOA
        h.sweep((1 << 40) | (1 << 8) | (1 << 32), 1_000e6, 0, 0);
        // mode 2 (one wei above the MAX_FEE_BPS cap)
        h.sweep((2 << 40) | (1 << 32), 1e18, 0, 0);
        // mode 3 (one wei above the signed maxFee)
        h.sweep((3 << 40) | (1 << 32), 1e18, 5, 0);
        // zero-amount sweep
        h.sweep(0, 0, 0, 0);
        // re-entrant token, armed, mode 0
        h.sweep((2 << 8) | (1 << 32), 1e18, 0, 0);
        // sponsored, maxCharge > 0 and maxCharge == 0
        h.sponsoredSweep((1 << 40), 1e18, 1e13);
        h.sponsoredSweep(0, 1e18, 0);
        // drain the tank: 5e13 - 1e13 = 4e13, then two 2e13 charges leave 0, the third hits NoCredits
        h.sponsoredSweep((1 << 40) | 1, 1e18, 2e13);
        h.sponsoredSweep((1 << 40) | 2, 1e18, 2e13);
        h.sponsoredSweep((1 << 40) | 3, 1e18, 2e13);
        // top up and recover
        h.topUp(2e13);
        h.sponsoredSweep((1 << 40) | 3, 1e18, 2e13);
        h.relayerClaim();
        h.integratorCycle(1 ether);
        h.integratorCycle(0);
        h.replay(0, 1);
        for (uint256 i = 0; i < 8; i++) {
            h.zeroCalls(i, i);
        }
        h.setMaxFeeBps(bpsSeed);
        h.sweep((1 << 40) | (1 << 32), 1e18, 0, 0); // at the new cap (1 bps)

        assertGe(h.boundaryFeeOk(), 2, "fee exactly at the cap never settled");
        assertEq(h.feeTooHighSeen(), 2, "FeeTooHigh paths not reached");
        assertEq(h.zeroAmountSweepsOk(), 1, "zero-amount sweep not reached");
        assertEq(h.reentrantSweeps(), 1, "re-entrant sweep not reached");
        assertEq(reTok.reentries(), 1, "token hook did not fire");
        assertEq(h.sponsoredOk(), 5, "sponsored sweeps not reached");
        assertEq(h.noCreditsSeen(), 1, "NoCredits path not reached");
        assertEq(h.creditRecoveries(), 1, "recovery after a top-up not reached");
        assertEq(h.zeroChargeOk(), 1, "zero-charge sponsored sweep not reached");
        assertEq(reRelayer.reentries(), 1, "claim re-entry not reached");
        assertEq(reIntegrator.reentries(), 1, "refund re-entry not reached");
        assertEq(reIntegrator.received(), 1 ether, "refund paid other than once");
        assertEq(h.replays(), 1, "replay not reached");
        assertEq(h.zeroCallsRun(), 8, "zero-value calls not reached");
        assertEq(h.maxFeeChanges(), 1, "MAX_FEE_BPS change not reached");

        invariant_delegatedSweepAccounting();
        invariant_relayHoldsNothing();
        invariant_replayRefused();
        invariant_zeroValueInert();
        invariant_reentrancyBlocked();
        invariant_feeCapBounds();
        invariant_modelMatches();
        invariant_tankEthExact();
    }

    /// @notice A charge the leftover credits still cover after a NoCredits refusal is not a recovery, nor is one after
    ///         a zero top-up. Only a charged sweep after a positive top-up counts.
    function test_recoveryNeedsPositiveTopUp() public {
        // 5e13 credits: two 2e13 charges leave 1e13, a third 2e13 charge hits NoCredits
        h.sponsoredSweep((1 << 40) | 1, 1e18, 2e13);
        h.sponsoredSweep((1 << 40) | 2, 1e18, 2e13);
        h.sponsoredSweep((1 << 40) | 3, 1e18, 2e13);
        assertEq(h.noCreditsSeen(), 1, "NoCredits not reached");
        assertTrue(h.creditsExhausted(), "exhaustion not recorded");

        // smaller charge paid from the leftover 1e13, no top-up: settles but is not a recovery
        h.sponsoredSweep((1 << 40) | 1, 1e18, 5e12);
        assertEq(h.sponsoredOk(), 3, "smaller charge did not settle");
        assertEq(h.creditRecoveries(), 0, "charge from leftover credits counted as recovery");

        // a zero top-up is not a top-up
        h.topUp(0);
        h.sponsoredSweep((1 << 40) | 2, 1e18, 5e12);
        assertEq(h.sponsoredOk(), 4, "second smaller charge did not settle");
        assertEq(h.creditRecoveries(), 0, "charge after a zero top-up counted as recovery");
        assertTrue(h.creditsExhausted(), "exhaustion cleared without a recovery");

        // positive top-up, then a charged sweep: recovery
        h.topUp(2e13);
        h.sponsoredSweep((1 << 40) | 3, 1e18, 2e13);
        assertEq(h.creditRecoveries(), 1, "recovery after a positive top-up not counted");
        assertFalse(h.creditsExhausted(), "exhaustion not cleared by the recovery");

        invariant_delegatedSweepAccounting();
        invariant_modelMatches();
        invariant_tankEthExact();
    }
}
