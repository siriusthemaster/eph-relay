// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {Base} from "../Base.t.sol";
import {StealthForwarder, Sponsor} from "../../src/StealthForwarder.sol";
import {RelayerParams} from "../../src/RelayerParams.sol";
import {RelayerRegistry} from "../../src/RelayerRegistry.sol";
import {GasTank} from "../../src/GasTank.sol";
import {IStealthSink} from "../../src/sinks/IStealthSink.sol";
import {PrivacyPoolsSink} from "../../src/sinks/PrivacyPoolsSink.sol";
import {MockPPEntrypoint} from "../mocks/MockPPEntrypoint.sol";
import {MockEPH, PlainToken} from "../mocks/Mocks.sol";

/// @notice Relays two withdrawToSink calls from inside one call frame, so both run in one transaction. (Under
///         `isolate = true` every call the handler makes itself is a separate transaction.)
contract SinkBatcher {
    function run(
        StealthForwarder f,
        StealthForwarder.Withdrawal calldata a,
        bytes calldata sa,
        StealthForwarder.Pull calldata pa,
        bytes calldata paramsA,
        StealthForwarder.Withdrawal calldata b,
        bytes calldata sb,
        StealthForwarder.Pull calldata pb,
        bytes calldata paramsB,
        IStealthSink sink
    ) external {
        Sponsor memory sp;
        f.withdrawToSink(a, sa, pa, 0, sp, sink, paramsA);
        f.withdrawToSink(b, sb, pb, 0, sp, sink, paramsB);
    }
}

/// @notice Stateful model of StealthForwarder.withdrawToSink() into a Privacy Pools sink. Two stealth addresses
///         (stealth 0 EIP-7702 delegated to StealthDelegate, stealth 1 a plain EOA), two tokens (EPH with permit, a plain ERC-20 without), all three pull modes, random
///         amounts, fees, fee caps, time windows, exclusivity, precommitments (reused ones make the pool deposit
///         fail), sponsored and unsponsored calls, an active and an inactive relayer. Before every call the
///         handler predicts whether it must succeed and, for the forwarder's own checks, the exact error.
///         Separate actions replay executed withdrawals, swap the sink or its params, tamper with the signed
///         recipient and try a second withdrawal in the same transaction.
/// @author Sirius (@siriusthemaster)
contract SinkHandler is Test {
    struct Ctx {
        uint256 s; // stealth index
        uint256 t; // token index
        uint256 r; // relayer index
        uint256 fee;
        uint256 pre;
        bool sponsored;
        StealthForwarder.Mode mode;
    }

    struct Done {
        StealthForwarder.Withdrawal w;
        bytes sig;
        uint256 s;
        uint256 pre;
    }

    StealthForwarder public fwd;
    RelayerRegistry public registry;
    GasTank public tank;
    PrivacyPoolsSink public sink;
    PrivacyPoolsSink public otherSink;
    MockPPEntrypoint public ep;
    address public permit2;
    address public integrator;
    uint256 internal integratorPk;

    uint256[2] internal stealthPks;
    address[2] public stealths;
    address[2] public tokens;
    address[2] public relayers; // [0] registered and active, [1] never registered
    SinkBatcher public batcher;

    uint256 internal nonce;
    uint256 internal p2nonce;
    Done[] internal done;
    address[] internal clones;
    mapping(address => bool) internal cloneSeen;
    uint256[] internal pres;
    mapping(uint256 => bool) internal preSeen;

    // ghost ledger
    mapping(uint256 => mapping(address => uint256)) public ghostNotes; // pre => token => deposited
    mapping(address => mapping(address => uint256)) public ghostFees; // relayer => token => fees
    mapping(address => uint256) public ghostOut; // token => total left all stealth addresses
    mapping(address => uint256) public ghostIn; // token => total refilled into stealth addresses
    uint256 public ghostCharged; // sum of sponsored charges in wei of credits
    uint256 public successes;
    uint256 public sponsoredSuccesses;
    uint256 public refusals;
    uint256 public attacks;

    // ghost flags
    bool public unexpectedOutcome; // success or revert error differs from the model
    bool public feeOverCap; // a successful fee broke maxFee or MAX_FEE_BPS
    bool public sponsoredPaidFee; // a sponsored withdrawal paid a token fee
    bool public chargeBroken; // tank credits drop != relayer claim rise, zero, or above maxChargeWei
    bool public moneyLeftBehind; // forwarder, sink or clone kept a balance after a successful call
    bool public executionRecordWrong; // executions[d] not (now, relayer) after success
    bool public attackAccepted; // a replay, swapped sink or params, tampered recipient or second-in-tx went through
    bool public attackMovedState; // a refused attack changed any balance, note or execution record

    constructor(
        StealthForwarder fwd_,
        RelayerRegistry registry_,
        GasTank tank_,
        address permit2_,
        address[2] memory tokens_,
        uint256[2] memory stealthPks_,
        address[2] memory relayers_,
        uint256 integratorPk_
    ) {
        fwd = fwd_;
        registry = registry_;
        tank = tank_;
        permit2 = permit2_;
        tokens = tokens_;
        stealthPks = stealthPks_;
        for (uint256 i = 0; i < 2; i++) {
            stealths[i] = vm.addr(stealthPks_[i]);
        }
        relayers = relayers_;
        integratorPk = integratorPk_;
        integrator = vm.addr(integratorPk_);
        ep = new MockPPEntrypoint();
        sink = new PrivacyPoolsSink(address(ep));
        otherSink = new PrivacyPoolsSink(address(new MockPPEntrypoint()));
        batcher = new SinkBatcher();
    }

    // ------------------------------------------------------------------ main action

    function withdrawToSink(
        uint256 seed,
        uint256 amount,
        uint256 maxFee,
        uint256 fee,
        uint256 preSeed,
        uint256 timing,
        uint256 excl
    ) external {
        Ctx memory c;
        c.s = seed % 2;
        c.t = (seed >> 8) % 2;
        c.r = (seed >> 16) % 4 == 3 ? 1 : 0;
        c.sponsored = (seed >> 24) % 3 == 1;
        // PERMIT only for EPH: the plain token has no permit
        uint256 m = (seed >> 32) % 3;
        c.mode = c.t == 1 && m == 0 ? StealthForwarder.Mode.DELEGATE : StealthForwarder.Mode(m);
        // a small precommitment space, so reuse (pool refuses the deposit) happens now and then
        c.pre = bound(preSeed, 1, 40);

        uint256 bal = _bal(c.t, stealths[c.s]);
        StealthForwarder.Withdrawal memory w = _withdrawal(c, bound(amount, 0, bal + bal / 8 + 1), maxFee, timing, excl);
        c.fee = bound(fee, 0, w.maxFee + w.maxFee / 8 + 1);
        if (c.sponsored && fee % 2 == 0) c.fee = 0;

        (bool ok, bytes4 want) = _predict(c, w, bal);
        bytes memory sig = _sign(stealthPks[c.s], fwd.hashWithdrawal(w));
        _run(c, w, sig, ok, want);
    }

    function _withdrawal(Ctx memory c, uint256 amount, uint256 maxFee, uint256 timing, uint256 excl)
        internal
        returns (StealthForwarder.Withdrawal memory w)
    {
        w.stealth = stealths[c.s];
        w.token = tokens[c.t];
        w.amount = amount;
        w.recipient = sink.sinkAddress(abi.encode(c.pre, w.stealth));
        w.maxFee = bound(maxFee, 0, amount / 20); // up to 5 percent, so both sides of the 3 percent cap are hit
        w.nonce = ++nonce;
        uint256 tm = timing % 8;
        w.notBefore = uint64(tm == 1 ? block.timestamp + 1 + timing % 1 hours : block.timestamp - timing % 1 hours);
        w.deadline = uint64(tm == 2 ? block.timestamp - 1 : block.timestamp + 1 + timing % 1 days);
        uint256 e = excl % 6;
        if (e == 1) w.exclusiveRelayer = relayers[0];
        if (e == 2) w.exclusiveRelayer = relayers[1];
        if (e != 0) w.exclusiveUntil = uint64(excl % 2 == 0 ? block.timestamp + 10 minutes : block.timestamp);
    }

    /// @dev Mirrors the order of checks in StealthForwarder._withdraw and withdrawToSink. want == 0: any revert.
    function _predict(Ctx memory c, StealthForwarder.Withdrawal memory w, uint256 bal)
        internal
        view
        returns (bool ok, bytes4 want)
    {
        address by = relayers[c.r];
        if (block.timestamp < w.notBefore) return (false, StealthForwarder.NotYet.selector);
        if (block.timestamp > w.deadline) return (false, StealthForwarder.Expired.selector);
        if (w.exclusiveRelayer != address(0) && block.timestamp < w.exclusiveUntil && by != w.exclusiveRelayer) {
            return (false, StealthForwarder.Exclusive.selector);
        }
        uint256 capBps = fwd.params().get(RelayerParams.Param.MAX_FEE_BPS);
        if (c.fee > w.maxFee || c.fee * 10_000 > w.amount * capBps) {
            return (false, StealthForwarder.FeeTooHigh.selector);
        }
        if (c.sponsored) {
            if (c.fee != 0) return (false, StealthForwarder.SponsoredMustBeFree.selector);
            if (!registry.isActive(by)) return (false, StealthForwarder.RelayerNotActive.selector);
        }
        if (w.amount > bal) return (false, bytes4(0)); // the pull fails, error depends on the token and mode
        // Pull mode against the account type. Stealth 0 has code (EIP-7702 delegation), so Permit2 checks its
        // signature with ERC-1271, which StealthDelegate does not implement. Stealth 1 has no code, so there is
        // no delegate to call.
        if (c.mode == StealthForwarder.Mode.PERMIT2 && c.s == 0) return (false, bytes4(0));
        if (c.mode == StealthForwarder.Mode.DELEGATE && c.s == 1) return (false, bytes4(0));
        if (w.amount - c.fee != 0 && ep.depositor(c.pre) != address(0)) {
            return (false, MockPPEntrypoint.PrecommitmentAlreadyUsed.selector);
        }
        return (true, bytes4(0));
    }

    function _run(Ctx memory c, StealthForwarder.Withdrawal memory w, bytes memory sig, bool ok, bytes4 want) internal {
        address by = relayers[c.r];
        StealthForwarder.Pull memory p = _pull(c, w);
        Sponsor memory sp;
        if (c.sponsored) sp = _sponsor(fwd.hashWithdrawal(w));
        bytes memory params = abi.encode(c.pre, w.stealth);

        uint256 relBefore = _bal(c.t, by);
        (uint256 creditsBefore,,,,) = tank.accounts(integrator);
        uint256 owedBefore = tank.owedEth(by);

        vm.txGasPrice(1 gwei);
        vm.prank(by);
        try fwd.withdrawToSink(w, sig, p, c.fee, sp, IStealthSink(address(sink)), params) returns (bytes32 d) {
            if (!ok) unexpectedOutcome = true;
            successes++;
            uint256 net = w.amount - c.fee;
            ghostNotes[c.pre][w.token] += net;
            ghostFees[by][w.token] += c.fee;
            ghostOut[w.token] += w.amount;
            if (_bal(c.t, by) - relBefore != c.fee) unexpectedOutcome = true;
            if (c.fee > w.maxFee || c.fee * 10_000 > w.amount * fwd.params().get(RelayerParams.Param.MAX_FEE_BPS)) {
                feeOverCap = true;
            }
            (uint64 at, address who) = fwd.executions(d);
            if (at != block.timestamp || who != by) executionRecordWrong = true;
            if (c.sponsored) {
                sponsoredSuccesses++;
                if (c.fee != 0) sponsoredPaidFee = true;
                (uint256 creditsAfter,,,,) = tank.accounts(integrator);
                uint256 charged = creditsBefore - creditsAfter;
                if (charged == 0 || charged > sp.maxChargeWei || tank.owedEth(by) - owedBefore != charged) {
                    chargeBroken = true;
                }
                ghostCharged += charged;
            }
            if (!cloneSeen[w.recipient]) {
                cloneSeen[w.recipient] = true;
                clones.push(w.recipient);
            }
            if (!preSeen[c.pre]) {
                preSeen[c.pre] = true;
                pres.push(c.pre);
            }
            if (_bal(c.t, w.recipient) != 0 || _bal(c.t, address(fwd)) != 0 || _bal(c.t, address(sink)) != 0) {
                moneyLeftBehind = true;
            }
            if (done.length < 32) done.push(Done(w, sig, c.s, c.pre));
            else done[nonce % 32] = Done(w, sig, c.s, c.pre);
        } catch (bytes memory reason) {
            refusals++;
            if (ok || (want != bytes4(0) && (reason.length < 4 || bytes4(reason) != want))) unexpectedOutcome = true;
        }
    }

    // ------------------------------------------------------------------ attacks

    /// @notice Replay an executed withdrawal with fresh pull data. Must revert (AlreadyExecuted, or Expired once its
    ///         deadline passed) and move nothing.
    function replay(uint256 k, uint256 r) external {
        if (done.length == 0) return;
        Done memory x = done[k % done.length];
        Ctx memory c;
        c.s = x.s;
        c.t = x.w.token == tokens[0] ? 0 : 1;
        c.mode = _goodMode(c.s);
        c.pre = x.pre;
        StealthForwarder.Pull memory p = _pull(c, x.w);
        address by = relayers[r % 2];
        bytes4 want = StealthForwarder.AlreadyExecuted.selector;
        if (block.timestamp > x.w.deadline) {
            want = StealthForwarder.Expired.selector;
        } else if (
            x.w.exclusiveRelayer != address(0) && block.timestamp < x.w.exclusiveUntil && by != x.w.exclusiveRelayer
        ) {
            want = StealthForwarder.Exclusive.selector;
        }
        _attack(x.w, x.sig, p, IStealthSink(address(sink)), abi.encode(x.pre, x.w.stealth), by, want);
    }

    /// @notice A fresh, valid withdrawal signed into sink(pre), submitted with the wrong sink route:
    ///         another precommitment, another recovery, another sink contract, or for a plain public recipient.
    function swapRoute(uint256 seed, uint256 amount, uint256 kind) external {
        Ctx memory c;
        c.s = seed % 2;
        c.t = (seed >> 8) % 2;
        c.mode = _goodMode(c.s);
        c.pre = bound(seed >> 16, 1, 40);
        StealthForwarder.Withdrawal memory w = _withdrawal(c, bound(amount, 0, _bal(c.t, stealths[c.s])), 0, 0, 0);
        IStealthSink s = IStealthSink(address(sink));
        bytes memory params = abi.encode(c.pre, w.stealth);
        kind = kind % 4;
        if (kind == 0) params = abi.encode(c.pre + 1000, w.stealth);
        if (kind == 1) params = abi.encode(c.pre, relayers[0]);
        if (kind == 2) s = IStealthSink(address(otherSink));
        if (kind == 3) w.recipient = address(0xFEED); // signed for a plain recipient, routed through the sink
        bytes memory sig = _sign(stealthPks[c.s], fwd.hashWithdrawal(w));
        _attack(w, sig, _pull(c, w), s, params, relayers[0], StealthForwarder.SinkMismatch.selector);
    }

    /// @notice The relayer rewrites the signed recipient to another precommitment's clone and passes matching
    ///         params. The sink check passes, the stealth signature does not.
    function tamperRecipient(uint256 seed, uint256 amount) external {
        Ctx memory c;
        c.s = seed % 2;
        c.t = (seed >> 8) % 2;
        c.mode = _goodMode(c.s);
        c.pre = bound(seed >> 16, 1, 40);
        StealthForwarder.Withdrawal memory w = _withdrawal(c, bound(amount, 1, _bal(c.t, stealths[c.s]) + 1), 0, 0, 0);
        bytes memory sig = _sign(stealthPks[c.s], fwd.hashWithdrawal(w));
        bytes memory params = abi.encode(c.pre + 1000, w.stealth);
        w.recipient = sink.sinkAddress(params);
        _attack(
            w, sig, _pull(c, w), IStealthSink(address(sink)), params, relayers[0], StealthForwarder.BadSigner.selector
        );
    }

    /// @notice Two valid withdrawals, one from each stealth address, relayed from one contract in one transaction.
    ///         The second reverts OneWithdrawalPerTx, which rolls back the first too: nothing moves.
    function twoInOneTx(uint256 seed, uint256 amount) external {
        Ctx memory c;
        c.t = seed % 2;
        c.s = 0;
        c.mode = _goodMode(0);
        c.pre = 100 + (++nonce); // fresh precommitments, outside the reuse space
        StealthForwarder.Withdrawal memory a = _withdrawal(c, bound(amount, 0, _bal(c.t, stealths[0]) / 4), 0, 0, 0);
        StealthForwarder.Pull memory pa = _pull(c, a);
        bytes memory paramsA = abi.encode(c.pre, a.stealth);
        c.s = 1;
        c.mode = _goodMode(1);
        c.pre = 100 + (++nonce);
        StealthForwarder.Withdrawal memory b = _withdrawal(c, bound(amount, 0, _bal(c.t, stealths[1]) / 4), 0, 0, 0);
        StealthForwarder.Pull memory pb = _pull(c, b);
        bytes memory paramsB = abi.encode(c.pre, b.stealth);
        bytes memory sa = _sign(stealthPks[0], fwd.hashWithdrawal(a));
        bytes memory sb = _sign(stealthPks[1], fwd.hashWithdrawal(b));

        attacks++;
        bytes32 beforeA = _state(a);
        bytes32 beforeB = _state(b);
        try batcher.run(fwd, a, sa, pa, paramsA, b, sb, pb, paramsB, IStealthSink(address(sink))) {
            attackAccepted = true;
        } catch (bytes memory reason) {
            if (reason.length < 4 || bytes4(reason) != StealthForwarder.OneWithdrawalPerTx.selector) {
                unexpectedOutcome = true;
            }
        }
        if (_state(a) != beforeA || _state(b) != beforeB) attackMovedState = true;
    }

    function _goodMode(uint256 s) internal pure returns (StealthForwarder.Mode) {
        return s == 0 ? StealthForwarder.Mode.DELEGATE : StealthForwarder.Mode.PERMIT2;
    }

    function _attack(
        StealthForwarder.Withdrawal memory w,
        bytes memory sig,
        StealthForwarder.Pull memory p,
        IStealthSink s,
        bytes memory params,
        address by,
        bytes4 want
    ) internal {
        attacks++;
        bytes32 before = _state(w);
        Sponsor memory sp;
        vm.prank(by);
        try fwd.withdrawToSink(w, sig, p, 0, sp, s, params) {
            attackAccepted = true;
        } catch (bytes memory reason) {
            if (reason.length < 4 || bytes4(reason) != want) unexpectedOutcome = true;
        }
        if (_state(w) != before) attackMovedState = true;
    }

    // ------------------------------------------------------------------ environment

    function refill(uint256 seed, uint256 amount) external {
        uint256 s = seed % 2;
        uint256 t = (seed >> 8) % 2;
        if (t == 0) {
            amount = bound(amount, 0, 5_000e18);
            vm.prank(address(0x1A0C)); // handler-funded EPH holder
            MockEPH(tokens[0]).transfer(stealths[s], amount);
        } else {
            amount = bound(amount, 0, 500e6);
            PlainToken(tokens[1]).mint(stealths[s], amount);
        }
        ghostIn[tokens[t]] += amount;
    }

    function warp(uint256 secs) external {
        vm.warp(block.timestamp + bound(secs, 1, 6 hours));
    }

    // ------------------------------------------------------------------ helpers

    function _bal(uint256 t, address who) internal view returns (uint256) {
        return MockEPH(tokens[t]).balanceOf(who);
    }

    function _state(StealthForwarder.Withdrawal memory w) internal view returns (bytes32) {
        (uint64 at,) = fwd.executions(fwd.hashWithdrawal(w));
        return keccak256(
            abi.encode(
                at,
                _bal(0, stealths[0]),
                _bal(0, stealths[1]),
                _bal(1, stealths[0]),
                _bal(1, stealths[1]),
                _bal(0, address(ep)),
                _bal(1, address(ep)),
                _bal(0, relayers[0]),
                _bal(1, relayers[0])
            )
        );
    }

    function _sign(uint256 pk, bytes32 digest) internal pure returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, digest);
        return abi.encodePacked(r, s, v);
    }

    function _sponsor(bytes32 digest) internal view returns (Sponsor memory sp) {
        sp = Sponsor(integrator, 0.01 ether, 100 gwei, 0, uint64(block.timestamp + 1 hours), "");
        sp.signature = _sign(integratorPk, tank.hashVoucher(sp, digest));
    }

    function _pull(Ctx memory c, StealthForwarder.Withdrawal memory w)
        internal
        returns (StealthForwarder.Pull memory p)
    {
        p.mode = c.mode;
        if (c.mode == StealthForwarder.Mode.PERMIT) {
            MockEPH t = MockEPH(w.token);
            uint256 deadline = block.timestamp + 1 days;
            bytes32 structHash = keccak256(
                abi.encode(
                    keccak256("Permit(address owner,address spender,uint256 value,uint256 nonce,uint256 deadline)"),
                    w.stealth,
                    address(fwd),
                    w.amount,
                    t.nonces(w.stealth),
                    deadline
                )
            );
            (p.v, p.r, p.s) =
                vm.sign(stealthPks[c.s], keccak256(abi.encodePacked("\x19\x01", t.DOMAIN_SEPARATOR(), structHash)));
            p.permitDeadline = deadline;
        } else if (c.mode == StealthForwarder.Mode.PERMIT2) {
            bytes32 tpType = keccak256("TokenPermissions(address token,uint256 amount)");
            bytes32[] memory h = new bytes32[](2);
            h[0] = keccak256(abi.encode(tpType, w.token, w.amount));
            h[1] = keccak256(abi.encode(tpType, w.token, w.maxFee));
            uint256 deadline = block.timestamp + 1 days;
            p.permit2Nonce = ++p2nonce;
            bytes32 structHash = keccak256(
                abi.encode(
                    keccak256(
                        "PermitBatchTransferFrom(TokenPermissions[] permitted,address spender,uint256 nonce,uint256 deadline)TokenPermissions(address token,uint256 amount)"
                    ),
                    keccak256(abi.encodePacked(h)),
                    address(fwd),
                    p.permit2Nonce,
                    deadline
                )
            );
            (, bytes memory ds) = permit2.staticcall(abi.encodeWithSignature("DOMAIN_SEPARATOR()"));
            bytes32 digest = keccak256(abi.encodePacked("\x19\x01", abi.decode(ds, (bytes32)), structHash));
            p.permit2Deadline = deadline;
            p.permit2Signature = _sign(stealthPks[c.s], digest);
        }
    }

    // ------------------------------------------------------------------ views for the invariants

    function cloneCount() external view returns (uint256) {
        return clones.length;
    }

    function cloneAt(uint256 i) external view returns (address) {
        return clones[i];
    }

    function preCount() external view returns (uint256) {
        return pres.length;
    }

    function preAt(uint256 i) external view returns (uint256) {
        return pres[i];
    }

    function doneCount() external view returns (uint256) {
        return done.length;
    }

    function doneAt(uint256 i) external view returns (StealthForwarder.Withdrawal memory) {
        return done[i].w;
    }
}

/// @notice StealthForwarder.withdrawToSink() stateful invariants. 400 runs at depth 256: 102,400 handler calls.
/// @author Sirius (@siriusthemaster)
/// forge-config: default.invariant.runs = 400
/// forge-config: default.invariant.depth = 256
/// forge-config: default.invariant.fail-on-revert = true
contract WithdrawToSinkInvariant is Base {
    SinkHandler h;
    uint256 constant STEALTH2_PK = 0x5EA2;
    address stealth2;
    address constant EPH_SOURCE = address(0x1A0C);
    mapping(address => uint256) startStealth; // token => sum of both stealth balances at setUp
    address[] relayerSet;

    function setUp() public override {
        super.setUp();
        stealth2 = vm.addr(STEALTH2_PK);
        _goLiveEth();
        _register(relayer);
        vm.prank(integrator);
        tank.depositEth{value: 5 ether}(integrator);

        vm.startPrank(launcher);
        eph.transfer(stealth2, 50_000e18);
        eph.transfer(EPH_SOURCE, 10_000_000e18);
        vm.stopPrank();
        plain.mint(stealth2, 1_000e6);

        // stealth 0 is EIP-7702 delegated (DELEGATE and PERMIT pulls), stealth 2 stays a plain EOA (PERMIT, PERMIT2)
        vm.signAndAttachDelegation(address(delegate), stealthPk);
        require(stealth.code.length != 0, "delegation not attached");
        require(stealth2.code.length == 0, "stealth 2 must stay an EOA");
        address[2] memory ss = [stealth, stealth2];
        for (uint256 i = 0; i < 2; i++) {
            vm.startPrank(ss[i]);
            eph.approve(permit2, type(uint256).max);
            plain.approve(permit2, type(uint256).max);
            vm.stopPrank();
        }

        h = new SinkHandler(
            fwd,
            registry,
            tank,
            permit2,
            [address(eph), address(plain)],
            [stealthPk, STEALTH2_PK],
            [relayer, relayer2],
            integratorPk
        );
        startStealth[address(eph)] = eph.balanceOf(stealth) + eph.balanceOf(stealth2);
        startStealth[address(plain)] = plain.balanceOf(stealth) + plain.balanceOf(stealth2);
        relayerSet.push(relayer);
        relayerSet.push(relayer2);

        targetContract(address(h));
        bytes4[] memory sel = new bytes4[](7);
        sel[0] = SinkHandler.withdrawToSink.selector;
        sel[1] = SinkHandler.replay.selector;
        sel[2] = SinkHandler.swapRoute.selector;
        sel[3] = SinkHandler.tamperRecipient.selector;
        sel[4] = SinkHandler.twoInOneTx.selector;
        sel[5] = SinkHandler.refill.selector;
        sel[6] = SinkHandler.warp.selector;
        targetSelector(FuzzSelector(address(h), sel));
    }

    function _tok(uint256 t) internal view returns (address) {
        return t == 0 ? address(eph) : address(plain);
    }

    /// @notice 1. The forwarder, both sinks and every clone the run used hold nothing: no token, no ETH. The
    ///         forwarder never holds user funds, and settle flushes each clone in the same transaction.
    function invariant_nothingStuck() public view {
        for (uint256 t = 0; t < 2; t++) {
            MockEPH tok = MockEPH(_tok(t));
            assertEq(tok.balanceOf(address(fwd)), 0, "forwarder holds tokens");
            assertEq(tok.balanceOf(address(h.sink())), 0, "sink holds tokens");
            assertEq(tok.balanceOf(address(h.otherSink())), 0, "other sink holds tokens");
            for (uint256 i = 0; i < h.cloneCount(); i++) {
                assertEq(tok.balanceOf(h.cloneAt(i)), 0, "clone holds tokens");
            }
        }
        assertEq(address(fwd).balance, 0, "forwarder holds ETH");
        assertFalse(h.moneyLeftBehind(), "balance left behind after a call");
    }

    /// @notice 2. Token conservation: what left the stealth addresses went exactly to pool notes plus relayer fees,
    ///         and the pool holds exactly the notes recorded under the signed precommitments.
    function invariant_conservation() public view {
        for (uint256 t = 0; t < 2; t++) {
            address tok = _tok(t);
            uint256 nowStealth = MockEPH(tok).balanceOf(stealth) + MockEPH(tok).balanceOf(stealth2);
            assertEq(startStealth[tok] + h.ghostIn(tok) - nowStealth, h.ghostOut(tok), "stealth outflow");
            uint256 notes;
            for (uint256 i = 0; i < h.preCount(); i++) {
                uint256 pre = h.preAt(i);
                assertEq(h.ep().notes(pre, tok), h.ghostNotes(pre, tok), "note under precommitment");
                notes += h.ghostNotes(pre, tok);
            }
            uint256 fees = h.ghostFees(relayer, tok) + h.ghostFees(relayer2, tok);
            assertEq(MockEPH(tok).balanceOf(address(h.ep())), notes, "pool holds exactly the notes");
            assertEq(notes + fees, h.ghostOut(tok), "outflow = notes + fees");
        }
    }

    /// @notice 3. Each signed withdrawal ran at most once, recorded with the time and the relayer that ran it.
    ///         Replays, swapped sinks or params, tampered recipients and a second withdrawal in one transaction
    ///         never go through and never move a balance, a note or an execution record.
    function invariant_onceAndRouteBound() public view {
        assertFalse(h.executionRecordWrong(), "execution record");
        assertFalse(h.attackAccepted(), "attack went through");
        assertFalse(h.attackMovedState(), "refused attack moved state");
        for (uint256 i = 0; i < h.doneCount(); i++) {
            (uint64 at, address by) = fwd.executions(fwd.hashWithdrawal(h.doneAt(i)));
            assertGt(at, 0, "executed withdrawal lost its record");
            assertTrue(by == relayer || by == relayer2, "executor");
        }
    }

    /// @notice 4. Fees: every successful fee is within maxFee and MAX_FEE_BPS, relayers hold exactly their fees,
    ///         and a sponsored withdrawal pays no token fee.
    function invariant_feesBounded() public view {
        assertFalse(h.feeOverCap(), "fee above cap");
        assertFalse(h.sponsoredPaidFee(), "sponsored paid a token fee");
        for (uint256 t = 0; t < 2; t++) {
            address tok = _tok(t);
            // relayers start with EPH from Base; the plain token starts at zero
            if (t == 1) {
                assertEq(plain.balanceOf(relayer), h.ghostFees(relayer, tok), "relayer fees");
                assertEq(plain.balanceOf(relayer2), h.ghostFees(relayer2, tok), "relayer2 fees");
            }
        }
    }

    /// @notice 5. Sponsored withdrawals: the tank charge equals the relayer's new ETH claim, is non-zero and is
    ///         within the voucher cap; total tank credits plus claims stay equal to the deposit.
    function invariant_sponsorCharge() public view {
        assertFalse(h.chargeBroken(), "sponsor charge");
        (uint256 credits,,,,) = tank.accounts(integrator);
        assertEq(credits + tank.owedEth(relayer) + tank.owedEth(relayer2), 5 ether, "credits + claims = deposit");
        assertEq(tank.owedEth(relayer), h.ghostCharged(), "relayer claim = sum of charges");
    }

    /// @notice 6. Every call matched the model: success exactly when predicted, and the forwarder's own check
    ///         (time window, exclusivity, fee cap, sponsorship, sink route, replay, once per tx) is the error.
    function invariant_modelMatches() public view {
        assertFalse(h.unexpectedOutcome(), "outcome differs from the model");
    }

    /// @dev Plain forge smoke over every handler path.
    function test_handlerPathsSmoke() public {
        // seed bits: stealth 0, EPH, relayer 0, unsponsored, PERMIT
        h.withdrawToSink(0, 1_000e18, 50e18, 10e18, 1, 0, 0);
        // stealth 1 (bit 0, plain EOA), plain token (bit 8), PERMIT2 (mode 1 at bit 32), relayer 0
        h.withdrawToSink(1 | (1 << 8) | (uint256(1) << 32), 100e6, 5e6, 1e6, 2, 0, 0);
        // sponsored (bits 24: 1 mod 3), fee 0, DELEGATE
        h.withdrawToSink((uint256(1) << 24) | (uint256(2) << 32), 500e18, 0, 0, 3, 0, 0);
        // stealth 1, EPH, PERMIT, reused precommitment 1: the pool refuses, the whole call reverts
        h.withdrawToSink(1, 10e18, 0, 0, 1, 0, 0);
        assertEq(h.successes(), 3);
        assertEq(h.sponsoredSuccesses(), 1);
        assertEq(h.refusals(), 1);
        _skip(1);
        h.replay(0, 0);
        for (uint256 k = 0; k < 4; k++) {
            h.swapRoute(k, 100e18, k);
        }
        h.tamperRecipient(0, 10e18);
        h.twoInOneTx(0, 100e18);
        h.refill(0, 1_000e18);
        assertEq(h.attacks(), 7);
        assertEq(h.successes(), 3, "the two-in-one-tx batch rolled back entirely");
        invariant_nothingStuck();
        invariant_conservation();
        invariant_onceAndRouteBound();
        invariant_feesBounded();
        invariant_sponsorCharge();
        invariant_modelMatches();
    }
}
