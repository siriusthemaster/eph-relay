// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {EIP712} from "./lib/EIP712.sol";
import {ECDSA} from "./lib/ECDSA.sol";
import {SafeERC20} from "./lib/SafeERC20.sol";
import {RelayerParams} from "./RelayerParams.sol";
import {StealthForwarder} from "./StealthForwarder.sol";
import {IERC20Min} from "./interfaces/IExternal.sol";

/// @title RelayerRegistry
/// @notice Relayers bond $EPH to be listed. The bond backs two kinds of promise:
///         1. a signed Receipt ("I will execute withdrawal X by time T"), and
///         2. a standing on-chain Policy ("I relay any valid withdrawal of token K paying at least F bps,
///            within W seconds of it being posted on-chain").
///         Breaking either is proven the same way, by execution: someone else executes the withdrawal late
///         through the forwarder, which records when and by whom.
///         A withdrawal can only be challenged while it is executable (dry run through the forwarder plus a balance
///         check), and a relayer that finds it unexecutable during its window can prove that on-chain with
///         proveUnexecutable(). A rebutted challenge, or a Receipt excused that way, can no longer be slashed.
///         Slashed EPH is not burned: CLAIMANT_REWARD_BPS of it goes to whoever proved the fault and the rest goes
///         to params.bountyPool(), an address that only changes through the timelock.
contract RelayerRegistry is EIP712 {
    using SafeERC20 for address;

    struct Relayer {
        uint128 bond;
        uint64 exitAt; // 0 while active; set by requestExit
        bool registered;
        bool ejected;
        address signer; // key that signs Receipts; fixed for the life of the registration
        bytes32 metaHash; // hash of the endpoint and policy document published off-chain
    }

    struct Policy {
        uint16 minFeeBps; // 0 = not offered for this token
        uint32 window; // seconds to execute after an on-chain challenge
    }

    struct Receipt {
        address relayer;
        bytes32 withdrawal;
        uint64 relayBy;
        bytes32 pullHash; // keccak256(abi.encode(stealthSig, pull))
    }

    bytes32 public constant RECEIPT_TYPEHASH =
        keccak256("Receipt(address relayer,bytes32 withdrawal,uint64 relayBy,bytes32 pullHash)");

    address public immutable eph;
    RelayerParams public immutable params;
    StealthForwarder public immutable forwarder;

    mapping(address => Relayer) public relayers;
    mapping(address => mapping(address => Policy)) public policies;
    /// @notice challengedAt[withdrawal][relayer]: when a withdrawal was posted on-chain against a relayer's policy.
    mapping(bytes32 => mapping(address => uint64)) public challengedAt;
    /// @notice Each (withdrawal, relayer) fault can be slashed once.
    mapping(bytes32 => mapping(address => bool)) public slashed;
    /// @notice keccak256(abi.encode(stealthSig, pull)) posted with the challenge. A rebuttal must probe this exact data.
    mapping(bytes32 => mapping(address => bytes32)) public challengeData;
    /// @notice The relayer proved during its window that the challenged withdrawal could not execute.
    mapping(bytes32 => mapping(address => bool)) public challengeRebutted;
    /// @notice First time the relayer proved the stealth address held less than the withdrawal amount. Excuses a
    ///         Receipt whose relayBy + LATE_GRACE is at or after this time. Clients must not accept a new Receipt
    ///         for a withdrawal that already has an excuse; they read this mapping before trusting one.
    mapping(bytes32 => mapping(address => uint64)) public excusedAt;
    /// @notice First time the relayer proved the exact (stealthSig, pull) committed in Receipt.pullHash could not
    ///         execute. Keyed by pullHash so a dishonest relayer cannot excuse a real Receipt by self-signing a
    ///         second Receipt with a garbage pullHash.
    mapping(bytes32 => mapping(address => mapping(bytes32 => uint64))) public pullExcusedAt;


    event Registered(address indexed relayer, address signer, uint256 bond, bytes32 metaHash);
    event BondAdded(address indexed relayer, uint256 amount);
    event PolicySet(address indexed relayer, address indexed token, uint16 minFeeBps, uint32 window);
    event ExitRequested(address indexed relayer, uint64 exitAt);
    event BondWithdrawn(address indexed relayer, uint256 amount);
    event Challenged(
        bytes32 indexed withdrawal,
        address indexed relayer,
        StealthForwarder.Withdrawal w,
        bytes stealthSig,
        StealthForwarder.Pull pull
    );
    event Slashed(address indexed relayer, bytes32 indexed reason, uint256 amount, address claimant, uint256 reward);
    event Ejected(address indexed relayer, uint256 bps, bytes32 evidenceHash);
    event Rebutted(bytes32 indexed withdrawal, address indexed relayer, bool unfunded, bool challenge);

    error NotAdmitted();
    error BondTooLow();
    error AlreadyRegistered();
    error NotRegistered();
    error Exiting();
    error NotExiting();
    error TooEarly();
    error BadReceipt();
    error NotLate();
    error ClaimWindowClosed();
    error AlreadySlashed();
    error PolicyNotMet();
    error AlreadyChallenged();
    error OnlyParams();
    error WindowTooLong();
    error NotExecutable();
    error StillExecutable();
    error ChallengeMismatch();
    error ProbeGas();
    error Rebuttal();
    error AlreadyExecuted();

    constructor(address eph_, RelayerParams params_, StealthForwarder forwarder_)
        EIP712("ephemeral RelayerRegistry", "1")
    {
        eph = eph_;
        params = params_;
        forwarder = forwarder_;
    }

    // ------------------------------------------------------------------ lifecycle

    function register(uint256 bond, address signer, bytes32 metaHash) external {
        Relayer storage r = relayers[msg.sender];
        if (r.registered) revert AlreadyRegistered();
        if (params.get(RelayerParams.Param.ADMISSION_OPEN) == 0 && !params.admitted(msg.sender)) revert NotAdmitted();
        if (bond < params.get(RelayerParams.Param.MIN_BOND)) revert BondTooLow();
        eph.safeTransferFrom(msg.sender, address(this), bond);
        relayers[msg.sender] = Relayer(uint128(bond), 0, true, false, signer, metaHash);
        emit Registered(msg.sender, signer, bond, metaHash);
    }

    function addBond(uint256 amount) external {
        Relayer storage r = relayers[msg.sender];
        if (!r.registered) revert NotRegistered();
        eph.safeTransferFrom(msg.sender, address(this), amount);
        r.bond += uint128(amount);
        emit BondAdded(msg.sender, amount);
    }

    function setPolicy(address token, uint16 minFeeBps, uint32 window) external {
        if (!relayers[msg.sender].registered) revert NotRegistered();
        if (window > params.get(RelayerParams.Param.CHALLENGE_WINDOW_MAX)) revert WindowTooLong();
        policies[msg.sender][token] = Policy(minFeeBps, window);
        emit PolicySet(msg.sender, token, minFeeBps, window);
    }

    /// @notice Stop taking work. The bond stays slashable for UNBOND_DELAY.
    function requestExit() external {
        Relayer storage r = relayers[msg.sender];
        if (!r.registered) revert NotRegistered();
        if (r.exitAt != 0) revert Exiting();
        r.exitAt = uint64(block.timestamp + params.get(RelayerParams.Param.UNBOND_DELAY));
        emit ExitRequested(msg.sender, r.exitAt);
    }

    function withdrawBond() external {
        Relayer memory r = relayers[msg.sender];
        if (r.exitAt == 0) revert NotExiting();
        if (block.timestamp < r.exitAt) revert TooEarly();
        delete relayers[msg.sender];
        if (r.bond != 0) eph.safeTransfer(msg.sender, r.bond);
        emit BondWithdrawn(msg.sender, r.bond);
    }

    /// @notice Bond needed to stay active: MIN_BOND minus one liveness slash. register() still requires the full
    ///         MIN_BOND, so one proven fault (or one griefing attempt that slipped through) does not knock a relayer
    ///         offline; a second fault before topping up with addBond() does.
    function activeFloor() public view returns (uint256) {
        uint256 minBond = params.get(RelayerParams.Param.MIN_BOND);
        return minBond - _livenessSlash();
    }

    function isActive(address relayer) public view returns (bool) {
        Relayer memory r = relayers[relayer];
        return r.registered && !r.ejected && r.exitAt == 0 && r.bond >= activeFloor();
    }

    // ------------------------------------------------------------------ fault 1: broken receipt

    function hashReceipt(Receipt calldata rc) public view returns (bytes32) {
        return _hashTyped(keccak256(abi.encode(RECEIPT_TYPEHASH, rc.relayer, rc.withdrawal, rc.relayBy, rc.pullHash)));
    }

    /// @notice Prove a relayer broke its Receipt: the withdrawal ran later than relayBy + LATE_GRACE, or ran only
    ///         because someone else executed it after relayBy. The caller usually executed it themselves first.
    function slashLate(Receipt calldata rc, bytes calldata relayerSig) external {
        Relayer storage r = relayers[rc.relayer];
        if (!r.registered) revert NotRegistered();
        if (ECDSA.recover(hashReceipt(rc), relayerSig) != r.signer) revert BadReceipt();
        _checkLate(rc.withdrawal, rc.relayer, rc.relayBy);
        uint64 ex = excusedAt[rc.withdrawal][rc.relayer];
        uint64 pex = pullExcusedAt[rc.withdrawal][rc.relayer][rc.pullHash];
        uint256 graceDeadline = uint256(rc.relayBy) + params.get(RelayerParams.Param.LATE_GRACE);
        if ((ex != 0 && ex <= graceDeadline) || (pex != 0 && pex <= graceDeadline)) revert Rebuttal();
        _slashLiveness(rc.relayer, rc.withdrawal);
    }

    // ------------------------------------------------------------------ fault 2: censorship against a policy

    /// @notice Post a withdrawal on-chain against a relayer's standing policy. Everything the relayer needs to
    ///         execute is in the event. Post from an address that is not linked to the stealth owner.
    function challenge(
        address relayer,
        StealthForwarder.Withdrawal calldata w,
        bytes calldata stealthSig,
        StealthForwarder.Pull calldata pull
    ) external returns (bytes32 digest) {
        if (!isActive(relayer)) revert NotRegistered();
        Policy memory pol = policies[relayer][w.token];
        if (pol.minFeeBps == 0 || w.maxFee * 10_000 < w.amount * pol.minFeeBps) revert PolicyNotMet();
        // The relayer must have the full window available, inside the user's own deadline.
        if (w.deadline < block.timestamp + pol.window || w.notBefore > block.timestamp) revert PolicyNotMet();
        if (w.exclusiveRelayer != address(0) && w.exclusiveRelayer != relayer && w.exclusiveUntil > block.timestamp) {
            revert PolicyNotMet();
        }
        digest = forwarder.hashWithdrawal(w);
        if (forwarder.executedAt(digest) != 0) revert PolicyNotMet();
        // A rebutted challenge may be posted again once the withdrawal is executable; that opens a fresh window.
        if (challengedAt[digest][relayer] != 0 && !challengeRebutted[digest][relayer]) revert AlreadyChallenged();
        // RELAY-01: the withdrawal must be executable right now. Balance first (cheap, clear error), then a dry run
        // through the forwarder's own path: stealth signature, permit / Permit2 / delegation pull, exclusivity.
        if (!_funded(w)) revert NotExecutable();
        if (!_probe(relayer, w, stealthSig, pull)) revert NotExecutable();
        challengedAt[digest][relayer] = uint64(block.timestamp);
        _challengeWindow[digest][relayer] = pol.window;
        challengeData[digest][relayer] = keccak256(abi.encode(stealthSig, pull));
        challengeRebutted[digest][relayer] = false;
        emit Challenged(digest, relayer, w, stealthSig, pull);
    }

    /// @notice Rebut a challenge or a Receipt by showing the withdrawal cannot execute right now.
    ///         - Stealth balance below w.amount: excuses Receipts (relayBy + LATE_GRACE at or after now) and rebuts an
    ///           open challenge. This does not depend on which pull data the relayer was given.
    ///         - Otherwise, for an open challenge only: a dry run of the exact (stealthSig, pull) posted with the
    ///           challenge must fail. Gas guarded, so a caller cannot make the probe fail by starving it of gas.
    ///         Must land before the challenge window plus LATE_GRACE ends. Anyone may call; relayers watch Challenged.
    function proveUnexecutable(
        address relayer,
        StealthForwarder.Withdrawal calldata w,
        bytes calldata stealthSig,
        StealthForwarder.Pull calldata pull
    ) external {
        if (!relayers[relayer].registered) revert NotRegistered();
        bytes32 digest = forwarder.hashWithdrawal(w);
        if (forwarder.executedAt(digest) != 0) revert AlreadyExecuted();
        bool unfunded = !_funded(w);
        bool done;
        if (unfunded && excusedAt[digest][relayer] == 0) {
            excusedAt[digest][relayer] = uint64(block.timestamp);
            done = true;
        }
        uint64 at = challengedAt[digest][relayer];
        bool open = at != 0 && !challengeRebutted[digest][relayer]
            && block.timestamp
                <= uint256(at) + _challengeWindow[digest][relayer] + params.get(RelayerParams.Param.LATE_GRACE);
        if (open) {
            bool rebut = unfunded;
            if (!rebut) {
                if (keccak256(abi.encode(stealthSig, pull)) != challengeData[digest][relayer]) revert ChallengeMismatch();
                rebut = !_probe(relayer, w, stealthSig, pull);
            }
            if (rebut) {
                challengeRebutted[digest][relayer] = true;
                done = true;
            }
        }
        if (!done) revert StillExecutable();
        emit Rebutted(digest, relayer, unfunded, open);
    }

    /// @notice Rebut a signed Receipt by proving the exact (stealthSig, pull) committed in rc.pullHash cannot
    ///         execute right now (e.g. permit nonce bumped, Permit2 cancelled, or EIP-7702 delegation cleared while
    ///         the stealth balance stayed intact). Records pullExcusedAt[digest][rc.relayer][rc.pullHash] so
    ///         slashLate() cannot grief-slash an honest relayer.
    function proveReceiptUnexecutable(
        Receipt calldata rc,
        bytes calldata relayerSig,
        StealthForwarder.Withdrawal calldata w,
        bytes calldata stealthSig,
        StealthForwarder.Pull calldata pull
    ) external {
        Relayer storage r = relayers[rc.relayer];
        if (!r.registered) revert NotRegistered();
        if (ECDSA.recover(hashReceipt(rc), relayerSig) != r.signer) revert BadReceipt();
        bytes32 digest = forwarder.hashWithdrawal(w);
        if (digest != rc.withdrawal) revert BadReceipt();
        if (forwarder.executedAt(digest) != 0) revert AlreadyExecuted();
        if (keccak256(abi.encode(stealthSig, pull)) != rc.pullHash) revert ChallengeMismatch();
        bool unfunded = !_funded(w);
        bool unexecutable = unfunded || !_probe(rc.relayer, w, stealthSig, pull);
        if (!unexecutable) revert StillExecutable();
        if (unfunded && excusedAt[digest][rc.relayer] == 0) {
            excusedAt[digest][rc.relayer] = uint64(block.timestamp);
        }
        if (pullExcusedAt[digest][rc.relayer][rc.pullHash] == 0) {
            pullExcusedAt[digest][rc.relayer][rc.pullHash] = uint64(block.timestamp);
        }
        emit Rebutted(digest, rc.relayer, unfunded, false);
    }

    function slashCensored(bytes32 digest, address relayer) external {
        uint64 at = challengedAt[digest][relayer];
        if (at == 0) revert PolicyNotMet();
        if (challengeRebutted[digest][relayer]) revert Rebuttal();
        // The window published at challenge time is what the relayer promised; later edits do not change it.
        _checkLate(digest, relayer, at + _challengeWindow[digest][relayer]);
        _slashLiveness(relayer, digest);
    }

    /// @dev Delivery window promised by the policy at the moment of the challenge.
    mapping(bytes32 => mapping(address => uint32)) private _challengeWindow;

    // ------------------------------------------------------------------ fault 3: governance ejection

    /// @notice Only RelayerParams, after a timelocked EJECT proposal (evidence of off-chain linking or a censorship
    ///         pattern that has no on-chain proof). The relayer is ejected and loses up to EVIDENCE_SLASH_MAX_BPS.
    function governanceSlash(address relayer, uint256 bps, bytes32 evidenceHash) external {
        if (msg.sender != address(params)) revert OnlyParams();
        Relayer storage r = relayers[relayer];
        if (!r.registered) revert NotRegistered();
        r.ejected = true;
        uint256 amount = (uint256(r.bond) * bps) / 10_000;
        r.bond -= uint128(amount);
        if (r.exitAt == 0) r.exitAt = uint64(block.timestamp + params.get(RelayerParams.Param.UNBOND_DELAY));
        if (amount != 0) eph.safeTransfer(params.bountyPool(), amount);
        emit Ejected(relayer, bps, evidenceHash);
        emit Slashed(relayer, evidenceHash, amount, address(0), 0);
    }

    // ------------------------------------------------------------------ internals

    function _checkLate(bytes32 digest, address relayer, uint64 relayBy) private view {
        (uint64 at,) = forwarder.executions(digest);
        uint256 grace = params.get(RelayerParams.Param.LATE_GRACE);
        // Not executed yet: nothing is proven. Executed on time by anyone: no fault.
        if (at == 0 || at <= relayBy + grace) revert NotLate();
        // The relayer itself executing late is still late; it is not exempt.
        if (block.timestamp > uint256(relayBy) + params.get(RelayerParams.Param.CLAIM_WINDOW)) {
            revert ClaimWindowClosed();
        }
        if (slashed[digest][relayer]) revert AlreadySlashed();
    }

    function _livenessSlash() private view returns (uint256) {
        return (params.get(RelayerParams.Param.MIN_BOND) * params.get(RelayerParams.Param.LIVENESS_SLASH_BPS)) / 10_000;
    }

    /// @dev Stealth balance covers the withdrawal. A token whose balanceOf reverts counts as unfunded.
    function _funded(StealthForwarder.Withdrawal calldata w) private view returns (bool) {
        (bool ok, bytes memory ret) =
            w.token.staticcall(abi.encodeWithSelector(IERC20Min.balanceOf.selector, w.stealth));
        return ok && ret.length >= 32 && abi.decode(ret, (uint256)) >= w.amount;
    }

    /// @dev Dry run through StealthForwarder.probe, which always reverts. Executable() means it would have run.
    ///      Gas guard (no gas amount is hardcoded, see Eip8151.t.sol): an out of gas anywhere in the call tree burns
    ///      the whole allotment of that frame, at least 63/64 of what it was given, even when a parent frame turns it
    ///      into an ordinary revert or a try/catch swallows it. So a failed probe that used half or more of the gas
    ///      left before the call is treated as out of gas and proves nothing (ProbeGas); the caller retries with more
    ///      gas. An honest failure (no balance, no allowance, bad signature) costs a small fraction.
    function _probe(
        address relayer,
        StealthForwarder.Withdrawal calldata w,
        bytes calldata stealthSig,
        StealthForwarder.Pull calldata pull
    ) private returns (bool executable) {
        uint256 g = gasleft();
        try forwarder.probe(w, stealthSig, pull, relayer) {
            return true; // unreachable: probe always reverts
        } catch (bytes memory reason) {
            uint256 used = g - gasleft();
            if (reason.length == 4 && bytes4(reason) == StealthForwarder.Executable.selector) return true;
            if (used >= g / 2) revert ProbeGas();
            return false;
        }
    }

    function _slashLiveness(address relayer, bytes32 digest) private {
        slashed[digest][relayer] = true;
        Relayer storage r = relayers[relayer];
        uint256 amount = _livenessSlash();
        if (amount > r.bond) amount = r.bond;
        r.bond -= uint128(amount);
        uint256 reward = (amount * params.get(RelayerParams.Param.CLAIMANT_REWARD_BPS)) / 10_000;
        if (reward != 0) eph.safeTransfer(msg.sender, reward);
        if (amount - reward != 0) eph.safeTransfer(params.bountyPool(), amount - reward);
        emit Slashed(relayer, digest, amount, msg.sender, reward);
    }
}
