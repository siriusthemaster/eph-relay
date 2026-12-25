// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {RelayerParams} from "../../src/RelayerParams.sol";
import {StealthForwarder, Sponsor, IRegistryView, IGasTank} from "../../src/StealthForwarder.sol";
import {StealthDelegate} from "../../src/StealthDelegate.sol";
import {GasTank, ITwap} from "../../src/GasTank.sol";
import {ISignatureTransfer} from "../../src/interfaces/IExternal.sol";
import {ECDSA} from "../../src/lib/ECDSA.sol";

/// @dev Minimal ERC20 for symbolic runs: plain balances and allowances, no permit (the PERMIT pull treats a failing
///      permit as non fatal, so a pre-set allowance is the whole pull).
contract C216Token {
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    function mint(address to, uint256 a) external {
        balanceOf[to] += a;
    }

    function approve(address s, uint256 a) external returns (bool) {
        allowance[msg.sender][s] = a;
        return true;
    }

    function transferFrom(address f, address t, uint256 a) external returns (bool) {
        allowance[f][msg.sender] -= a;
        balanceOf[f] -= a;
        balanceOf[t] += a;
        return true;
    }
}

/// @dev The real StealthForwarder with two test hooks and nothing else changed:
///      - _recoverStealth: a 20 byte signature stands for "a valid ECDSA signature by that address" (ecrecover is
///        an uninterpreted function under Halmos, so a real signature cannot be produced symbolically). Every
///        other length goes to the production ECDSA.recoverRaw. forceSigner(a) makes every recovery return a, for
///        checks with a symbolic signer.
///      - _rawCode: an optional overlay, because revm refuses to store some code (0xef0101), and an overlay lets one
///        check cover every 3 byte prefix. Without an overlay it is the production `a.code`.
///      clearOnce() models a transaction boundary by clearing the transient once flag (EIP-1153 clears it at the
///      end of every transaction; Halmos runs a whole check as one transaction).
contract C216Forwarder is StealthForwarder {
    mapping(address => bool) internal _hasOverlay;
    mapping(address => bytes) internal _overlay;

    constructor(RelayerParams p, ISignatureTransfer p2) StealthForwarder(p, p2) {}

    function setOverlay(address a, bytes calldata c) external {
        _hasOverlay[a] = true;
        _overlay[a] = c;
    }

    function isRestricted(address a) external view returns (bool) {
        return _isRestrictedCode(a);
    }

    function clearOnce() external {
        bytes32 slot = keccak256("eph.relay.forwarder.once");
        assembly {
            tstore(slot, 0)
        }
    }

    /// @dev Optional fixed recovery result, so a symbolic signer does not have to travel through calldata bytes.
    bool internal _forced;
    address internal _forcedSigner;

    function forceSigner(address a) external {
        _forced = true;
        _forcedSigner = a;
    }

    function _recoverStealth(bytes32 digest, bytes calldata sig) internal view override returns (address) {
        if (_forced) return _forcedSigner;
        if (sig.length == 20) return address(bytes20(sig));
        return ECDSA.recoverRaw(digest, sig);
    }

    function _rawCode(address a) internal view override returns (bytes memory) {
        if (_hasOverlay[a]) return _overlay[a];
        return a.code;
    }
}

/// @title SweepReplayPinSymbolic
/// @notice C-216. Halmos proofs on the real v2.1 contracts (named imports from src/) for the sweep settlement,
///         the sponsor fee cap, nonce replay protection and EIP-7702 0xef0100 code pinning.
/// @author Sirius (@siriusthemaster)
///
/// Run locally:
///   halmos --match-contract SweepReplayPinSymbolic          (halmos.toml: check_ only, 60s assertion timeout)
///   forge test --match-path test/halmos/SweepReplayPinSymbolic.t.sol   (setUp, pins and concrete twins)
///
/// Sweep settlement:
///   1. check_sweepSettlementExact     for any amount, maxFee, fee, balance and relayer, withdraw succeeds exactly
///                                     when the fee is in cap and the balance covers amount; then the recipient
///                                     gets amount - fee, the relayer fee, the stealth loses amount, the forwarder
///                                     keeps nothing and the record is (now, relayer). Otherwise nothing moves.
/// Nonce replay protection:
///   2. check_replayRefused            after one execution, the same signed withdrawal in a later transaction, by
///                                     any relayer and at any fee in cap, reverts AlreadyExecuted and changes
///                                     no balance and not the record
///   3. check_nonceIsFreshSalt         two withdrawals that differ only in nonce have different digests, and the
///                                     second runs after the first (the nonce is a salt, not a counter)
///   4. check_domainSeparated          the same withdrawal hashes differently on two forwarder deployments
///   5. check_wrongSignerRefused       a signature by anyone other than w.stealth reverts BadSigner, nothing moves
/// Sponsor fee cap:
///   6. check_sponsoredMustBeFree      a sponsored withdrawal with any fee != 0 reverts SponsoredMustBeFree
///   7. check_sponsorChargeCapped      for any gasUsed, gas price and SPONSOR_OVERHEAD_GAS inside its governance
///                                     bounds, settle charges exactly min((gasUsed + overhead) * gasprice, cap)
///                                     and never more than maxChargeWei
/// EIP-7702 0xef0100 code pinning:
///   8. check_designatorPinned         a stealth delegated with 0xef0100 || d has code hash
///                                     keccak256(0xef0100 || pinned delegate) exactly when d is the pinned delegate,
///                                     is 23 bytes long, and is not restricted
///   9. check_codeClassExact           for any 23 byte code, restricted exactly when the first 3 bytes are not
///                                     0xef0100 (so 0xef0101 and any other prefix are restricted)
///  10. check_otherLengthsRestricted   any non-empty code of length 1, 22, 24 or 32 is restricted, empty is not
///  11. check_restrictedSignerReason   when recovery returns nothing, a stealth with restricted code reverts
///                                     SignerCodeRestricted and one with empty or 0xef0100 code reverts
///                                     BadSignature
///
/// Scope: Halmos 0.3.3 reads a 0xef0100 designator as code but does not execute through it ("Unsupported opcode
/// 0xef"), so the delegated pull itself is checked in test/invariant/SweepV21.invariant.t.sol on the real
/// StealthDelegate. Keccak is treated by Halmos as an injective function, which properties 3, 4 and 8 rely on.
contract SweepReplayPinSymbolic is Test {
    RelayerParams internal params;
    C216Forwarder internal fwd;
    C216Forwarder internal fwd2;
    GasTank internal tank;
    StealthDelegate internal delegate;
    C216Token internal token;

    address internal constant GOV = address(0x6001);
    address internal constant BOUNTY = address(0xB001);
    address internal constant STEALTH = address(0x57EA1);
    address internal constant RECIPIENT = address(0xEC1);
    address internal constant PERMIT2 = address(0x9E2);
    address internal constant REGISTRY = address(0x4E61);
    address internal constant INTEGRATOR = address(0x1D7E);

    uint256 internal constant START = 1_765_000_000;
    uint256 internal constant MAX_FEE_BPS = 300;
    uint256 internal constant SPONSOR_OVERHEAD_GAS = 60_000;

    function setUp() public {
        vm.warp(START);
        token = new C216Token();
        params = new RelayerParams(GOV, BOUNTY, 2 days, 30 days, false);
        fwd = new C216Forwarder(params, ISignatureTransfer(PERMIT2));
        fwd2 = new C216Forwarder(params, ISignatureTransfer(PERMIT2));
        // The tank's forwarder is this contract, so check 7 drives settle() directly.
        tank = new GasTank(address(token), params, address(this), ITwap(address(0)));
        fwd.wire(IRegistryView(REGISTRY), IGasTank(address(tank)));
        fwd2.wire(IRegistryView(REGISTRY), IGasTank(address(tank)));
        delegate = new StealthDelegate(address(fwd));
        // Halmos 0.3.3 can read RelayerParams constructor writes back as 0 (see BondFeeCapSymbolic), so re-store
        // the values used here; test_pinnedParamsMatchConstructor checks them against a fresh deployment.
        _pin(RelayerParams.Param.MAX_FEE_BPS, MAX_FEE_BPS);
        _pin(RelayerParams.Param.SPONSOR_OVERHEAD_GAS, SPONSOR_OVERHEAD_GAS);
    }

    // ------------------------------------------------------------------ helpers

    /// @dev RelayerParams._values is mapping(uint8 => uint256) at slot 5.
    function _pin(RelayerParams.Param p, uint256 v) internal {
        vm.store(address(params), keccak256(abi.encode(uint256(uint8(p)), uint256(5))), bytes32(v));
    }

    function _selector(bytes memory ret) internal pure returns (bytes4 sel) {
        if (ret.length < 4) return bytes4(0);
        assembly {
            sel := mload(add(ret, 32))
        }
    }

    function _w(uint256 amount, uint256 maxFee, uint256 nonce) internal pure returns (StealthForwarder.Withdrawal memory) {
        return StealthForwarder.Withdrawal({
            stealth: STEALTH,
            token: address(0), // set by the caller
            amount: amount,
            recipient: RECIPIENT,
            maxFee: maxFee,
            nonce: nonce,
            notBefore: uint64(START),
            deadline: uint64(START + 1 days),
            exclusiveRelayer: address(0),
            exclusiveUntil: 0
        });
    }

    function _fund(uint256 bal) internal {
        token.mint(STEALTH, bal);
        vm.prank(STEALTH);
        token.approve(address(fwd), type(uint256).max);
    }

    function _call(C216Forwarder f, address by, StealthForwarder.Withdrawal memory w, bytes memory sig, uint256 fee)
        internal
        returns (bool ok, bytes memory ret)
    {
        StealthForwarder.Pull memory p; // PERMIT mode, permit fails silently on C216Token, allowance is pre-set
        Sponsor memory none;
        vm.prank(by);
        (ok, ret) = address(f).call(abi.encodeCall(StealthForwarder.withdraw, (w, sig, p, fee, none)));
    }

    function _inCap(uint256 amount, uint256 maxFee, uint256 fee) internal pure returns (bool) {
        return fee <= maxFee && fee * 10_000 <= amount * MAX_FEE_BPS;
    }

    function _sigBy(address a) internal pure returns (bytes memory) {
        return abi.encodePacked(a);
    }

    // ------------------------------------------------------------------ concrete (forge test)

    function test_pinnedParamsMatchConstructor() public {
        RelayerParams fresh = new RelayerParams(GOV, BOUNTY, 2 days, 30 days, false);
        assertEq(fresh.get(RelayerParams.Param.MAX_FEE_BPS), MAX_FEE_BPS);
        assertEq(fresh.get(RelayerParams.Param.SPONSOR_OVERHEAD_GAS), SPONSOR_OVERHEAD_GAS);
        (uint256 lo, uint256 hi) = fresh.bounds(uint8(RelayerParams.Param.SPONSOR_OVERHEAD_GAS));
        assertEq(lo, 21_000);
        assertEq(hi, 200_000);
    }

    /// @dev The 20 byte hook is test only: a production length signature still goes through ECDSA.recoverRaw.
    function test_hookKeepsRealEcdsa() public {
        uint256 pk = 0xA11CE;
        StealthForwarder.Withdrawal memory w = _w(100, 3, 1);
        w.stealth = vm.addr(pk);
        w.token = address(token);
        token.mint(w.stealth, 100);
        vm.prank(w.stealth);
        token.approve(address(fwd), type(uint256).max);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, fwd.hashWithdrawal(w));
        (bool ok,) = _call(fwd, address(0xBEEF), w, abi.encodePacked(r, s, v), 3);
        assertTrue(ok);
        assertEq(token.balanceOf(RECIPIENT), 97);
    }

    function test_concreteReplayAndPin() public {
        _fund(1000);
        StealthForwarder.Withdrawal memory w = _w(1000, 30, 7);
        w.token = address(token);
        (bool ok,) = _call(fwd, address(0xBEEF), w, _sigBy(STEALTH), 30);
        assertTrue(ok);
        fwd.clearOnce();
        bytes memory ret;
        (ok, ret) = _call(fwd, address(0xCAFE), w, _sigBy(STEALTH), 0);
        assertFalse(ok);
        assertEq(_selector(ret), StealthForwarder.AlreadyExecuted.selector);
        vm.etch(STEALTH, abi.encodePacked(hex"ef0100", address(delegate)));
        assertEq(STEALTH.codehash, keccak256(abi.encodePacked(hex"ef0100", address(delegate))));
        assertFalse(fwd.isRestricted(STEALTH));
    }

    // ------------------------------------------------------------------ 1. sweep settlement

    function check_sweepSettlementExact(uint96 amount, uint96 maxFee, uint96 fee, uint96 bal, address by) public {
        vm.assume(by != STEALTH && by != RECIPIENT && by != address(fwd));
        _fund(bal);
        StealthForwarder.Withdrawal memory w = _w(amount, maxFee, 1);
        w.token = address(token);
        bytes32 d = fwd.hashWithdrawal(w);
        uint256 byBefore = token.balanceOf(by);

        (bool ok, bytes memory ret) = _call(fwd, by, w, _sigBy(STEALTH), fee);

        bool want = _inCap(amount, maxFee, fee) && amount <= bal;
        assert(ok == want);
        (uint64 at, address recBy) = fwd.executions(d);
        if (ok) {
            assert(abi.decode(ret, (bytes32)) == d);
            assert(token.balanceOf(RECIPIENT) == uint256(amount) - fee);
            assert(token.balanceOf(by) == byBefore + fee);
            assert(token.balanceOf(STEALTH) == uint256(bal) - amount);
            assert(token.balanceOf(address(fwd)) == 0);
            assert(at == START && recBy == by);
        } else {
            if (!_inCap(amount, maxFee, fee)) assert(_selector(ret) == StealthForwarder.FeeTooHigh.selector);
            assert(token.balanceOf(RECIPIENT) == 0);
            assert(token.balanceOf(STEALTH) == bal);
            assert(at == 0);
        }
    }

    // ------------------------------------------------------------------ 2-5. replay protection

    function check_replayRefused(uint96 amount, uint96 fee1, uint96 fee2, address by1, address by2, uint32 later)
        public
    {
        vm.assume(by1 != STEALTH && by1 != RECIPIENT && by2 != STEALTH && by2 != RECIPIENT);
        vm.assume(_inCap(amount, amount, fee1) && _inCap(amount, amount, fee2));
        vm.assume(later <= 1 days);
        _fund(uint256(amount) * 2); // enough left for a second run, so only replay protection can stop it
        StealthForwarder.Withdrawal memory w = _w(amount, amount, 1);
        w.token = address(token);
        bytes32 d = fwd.hashWithdrawal(w);
        (bool ok1,) = _call(fwd, by1, w, _sigBy(STEALTH), fee1);
        assert(ok1);

        fwd.clearOnce(); // next transaction
        vm.warp(START + later);
        uint256 rec = token.balanceOf(RECIPIENT);
        uint256 st = token.balanceOf(STEALTH);
        (bool ok2, bytes memory ret) = _call(fwd, by2, w, _sigBy(STEALTH), fee2);
        assert(!ok2);
        assert(_selector(ret) == StealthForwarder.AlreadyExecuted.selector);
        assert(token.balanceOf(RECIPIENT) == rec && token.balanceOf(STEALTH) == st);
        (uint64 at, address recBy) = fwd.executions(d);
        assert(at == START && recBy == by1);
    }

    function check_nonceIsFreshSalt(uint256 n1, uint256 n2, address by) public {
        vm.assume(n1 != n2);
        vm.assume(by != STEALTH && by != RECIPIENT);
        _fund(2000);
        StealthForwarder.Withdrawal memory a = _w(1000, 0, n1);
        StealthForwarder.Withdrawal memory b = _w(1000, 0, n2);
        a.token = address(token);
        b.token = address(token);
        bytes32 da = fwd.hashWithdrawal(a);
        bytes32 db = fwd.hashWithdrawal(b);
        assert(da != db);
        (bool okA,) = _call(fwd, by, a, _sigBy(STEALTH), 0);
        fwd.clearOnce();
        (bool okB,) = _call(fwd, by, b, _sigBy(STEALTH), 0);
        assert(okA && okB);
        assert(token.balanceOf(RECIPIENT) == 2000);
    }

    function check_domainSeparated(uint96 amount, uint96 maxFee, uint256 nonce, address stealth_, address recipient_)
        public
        view
    {
        StealthForwarder.Withdrawal memory w = _w(amount, maxFee, nonce);
        w.stealth = stealth_;
        w.recipient = recipient_;
        w.token = address(token);
        assert(fwd.hashWithdrawal(w) != fwd2.hashWithdrawal(w));
    }

    function check_wrongSignerRefused(address signer) public {
        address by = address(0xBEEF);
        uint256 amount = 1000;
        vm.assume(signer != STEALTH && signer != address(0));
        _fund(amount);
        StealthForwarder.Withdrawal memory w = _w(amount, 0, 1);
        w.token = address(token);
        bytes32 d = fwd.hashWithdrawal(w);
        fwd.forceSigner(signer);
        (bool ok, bytes memory ret) = _call(fwd, by, w, _sigBy(STEALTH), 0);
        assert(!ok);
        assert(_selector(ret) == StealthForwarder.BadSigner.selector);
        assert(token.balanceOf(STEALTH) == amount);
        assert(fwd.executedAt(d) == 0);
    }

    // ------------------------------------------------------------------ 6-7. sponsor fee cap

    function check_sponsoredMustBeFree(uint96 amount, uint96 fee, address integrator, address by) public {
        vm.assume(integrator != address(0) && fee != 0);
        vm.assume(_inCap(amount, amount, fee)); // otherwise FeeTooHigh comes first
        _fund(amount);
        StealthForwarder.Withdrawal memory w = _w(amount, amount, 1);
        w.token = address(token);
        StealthForwarder.Pull memory p;
        Sponsor memory sp;
        sp.integrator = integrator;
        vm.prank(by);
        (bool ok, bytes memory ret) =
            address(fwd).call(abi.encodeCall(StealthForwarder.withdraw, (w, _sigBy(STEALTH), p, uint256(fee), sp)));
        assert(!ok);
        assert(_selector(ret) == StealthForwarder.SponsoredMustBeFree.selector);
        assert(token.balanceOf(STEALTH) == amount);
    }

    function check_sponsorChargeCapped(uint32 gasUsed, uint32 overhead, uint128 maxCharge, bytes32 d) public {
        vm.assume(overhead >= 21_000 && overhead <= 200_000); // RelayerParams.bounds(SPONSOR_OVERHEAD_GAS)
        _pin(RelayerParams.Param.SPONSOR_OVERHEAD_GAS, overhead);
        // ETH credits live: RelayerParams slot 3 packs bountyPool (bytes 0..19) and ethCreditsLiveAt (bytes 20..27).
        bytes32 s3 = vm.load(address(params), bytes32(uint256(3)));
        vm.store(address(params), bytes32(uint256(3)), bytes32(uint256(s3) | (uint256(START) << 160)));
        uint256 gp = tx.gasprice; // symbolic under Halmos
        vm.assume(gp <= 1_000 gwei);
        uint256 credits0 = 100 ether;
        vm.deal(address(this), credits0);
        tank.depositEth{value: credits0}(INTEGRATOR);

        Sponsor memory sp = Sponsor(INTEGRATOR, maxCharge, type(uint256).max, 0, uint64(START + 1 hours), "");
        bytes32 r = bytes32(uint256(0x1111));
        bytes32 s = bytes32(uint256(0x2222));
        sp.signature = abi.encodePacked(r, s, uint8(27));
        address signer = ecrecover(tank.hashVoucher(sp, d), 27, r, s);
        vm.assume(signer != address(0));
        vm.prank(INTEGRATOR);
        tank.setSigner(signer);

        uint256 want = (uint256(gasUsed) + overhead) * gp;
        if (want > maxCharge) want = maxCharge;
        (bool ok,) = address(tank).call(abi.encodeCall(GasTank.settle, (sp, d, address(0xBEEF), gasUsed)));
        (uint256 credits1,,,,) = tank.accounts(INTEGRATOR);
        if (ok) {
            assert(credits0 - credits1 == want);
            assert(tank.owedEth(address(0xBEEF)) == want);
            assert(want <= maxCharge);
        } else {
            assert(want > credits0); // the only refusal left on this path is NoCredits
        }
    }

    // ------------------------------------------------------------------ 8-11. EIP-7702 0xef0100 pinning

    function check_designatorPinned(address d) public {
        vm.etch(STEALTH, abi.encodePacked(hex"ef0100", d));
        bytes32 pin = keccak256(abi.encodePacked(hex"ef0100", address(delegate)));
        assert(STEALTH.code.length == 23);
        assert((STEALTH.codehash == pin) == (d == address(delegate)));
        assert(!fwd.isRestricted(STEALTH));
    }

    function check_codeClassExact(bytes3 prefix, bytes20 target) public {
        fwd.setOverlay(STEALTH, abi.encodePacked(prefix, target));
        assert(fwd.isRestricted(STEALTH) == (prefix != bytes3(hex"ef0100")));
    }

    function check_otherLengthsRestricted(bytes32 body, uint8 pick) public {
        uint256 k = pick % 4;
        // no loops, so Halmos explores every length without a loop bound
        bytes memory c = k == 0
            ? abi.encodePacked(bytes1(body))
            : k == 1 ? abi.encodePacked(bytes22(body)) : k == 2 ? abi.encodePacked(bytes24(body)) : abi.encodePacked(body);
        fwd.setOverlay(STEALTH, c);
        assert(fwd.isRestricted(STEALTH));
        fwd.setOverlay(address(0xE0A), "");
        assert(!fwd.isRestricted(address(0xE0A)));
    }

    function check_restrictedSignerReason(bytes3 prefix, bytes20 target, bool empty) public {
        bytes memory c = empty ? bytes("") : abi.encodePacked(prefix, target);
        fwd.setOverlay(STEALTH, c);
        StealthForwarder.Withdrawal memory w = _w(1, 0, 1);
        w.token = address(token);
        // 20 zero bytes: recovery "returns nothing", like ecrecover on a bad signature or under EIP-8151
        (bool ok, bytes memory ret) = _call(fwd, address(0xBEEF), w, _sigBy(address(0)), 0);
        assert(!ok);
        bool restricted = !empty && prefix != bytes3(hex"ef0100");
        if (restricted) {
            assert(_selector(ret) == StealthForwarder.SignerCodeRestricted.selector);
        } else {
            assert(_selector(ret) == ECDSA.BadSignature.selector);
        }
    }
}
