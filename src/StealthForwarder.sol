// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {EIP712} from "./lib/EIP712.sol";
import {ECDSA} from "./lib/ECDSA.sol";
import {SafeERC20} from "./lib/SafeERC20.sol";
import {IERC20Permit, ISignatureTransfer} from "./interfaces/IExternal.sol";
import {RelayerParams} from "./RelayerParams.sol";
import {IStealthSink} from "./sinks/IStealthSink.sol";

interface IStealthDelegate {
    function pull(address token, address to, uint256 amount) external returns (bool);
}

interface IRegistryView {
    function isActive(address relayer) external view returns (bool);
}

interface IGasTank {
    function settle(Sponsor calldata sp, bytes32 withdrawal, address relayer, uint256 gasUsed) external;
}

/// @notice Integrator sponsorship attached to a withdrawal. integrator == address(0) means not sponsored.
struct Sponsor {
    address integrator;
    uint256 maxChargeWei;
    uint256 maxGasPrice;
    uint8 payIn; // 0: ETH backed credits, 1: EPH backed credits
    uint64 deadline;
    bytes signature;
}

/// @title StealthForwarder
/// @notice Moves an ERC-20 out of a token-only stealth address without that address ever holding ETH.
///         The stealth key signs a Withdrawal off-chain. Any relayer submits it and pays the gas.
///         Tokens go straight from the stealth address to the recipient and to the relayer: this contract
///         never holds user funds, not even inside the transaction.
///         Pull modes: EIP-2612 permit, Permit2 signature transfer, or an EIP-7702 delegation to StealthDelegate.
contract StealthForwarder is EIP712 {
    using SafeERC20 for address;

    enum Mode {
        PERMIT,
        PERMIT2,
        DELEGATE
    }

    struct Withdrawal {
        address stealth; // the one-time address that holds the token
        address token;
        uint256 amount; // total debited from the stealth address
        address recipient; // receives amount - fee
        uint256 maxFee; // most the relayer may take, in the withdrawn token
        uint256 nonce; // free salt chosen by the wallet; each signed withdrawal can run once
        uint64 notBefore; // earliest execution time (lets the user add a random delay)
        uint64 deadline;
        address exclusiveRelayer; // optional: only this relayer may execute before exclusiveUntil
        uint64 exclusiveUntil;
    }

    struct Pull {
        Mode mode;
        // PERMIT: EIP-2612 signature by the stealth key, spender = this contract, value >= amount
        uint256 permitDeadline;
        uint8 v;
        bytes32 r;
        bytes32 s;
        // PERMIT2: batch signature transfer, permitted = [(token, amount), (token, maxFee)]
        uint256 permit2Nonce;
        uint256 permit2Deadline;
        bytes permit2Signature;
    }

    bytes32 public constant WITHDRAWAL_TYPEHASH = keccak256(
        "Withdrawal(address stealth,address token,uint256 amount,address recipient,uint256 maxFee,uint256 nonce,uint64 notBefore,uint64 deadline,address exclusiveRelayer,uint64 exclusiveUntil)"
    );

    /// @dev Transient slot: set once a withdrawal ran in the current transaction.
    bytes32 private constant ONCE_SLOT = keccak256("eph.relay.forwarder.once");

    /// @dev EIP-8141 frame transaction type (FRAME_TX_TYPE).
    uint256 private constant FRAME_TX_TYPE = 0x06;
    /// @dev TXPARAM parameters used by the frame guard.
    uint256 private constant TXPARAM_TYPE = 0x00;
    uint256 private constant TXPARAM_SIG_HASH = 0x08;
    /// @dev Upper bound on the gas handed to the TXPARAM helper.
    uint256 private constant PROBE_STIPEND = 5000;

    /// @notice PROPOSAL, NOT DEPLOYED. Helper that reads TXPARAM, deployed by this constructor.
    address public immutable txParamProbe;

    RelayerParams public immutable params;
    ISignatureTransfer public immutable permit2;
    address private immutable _deployer;
    IRegistryView public registry;
    IGasTank public tank;

    struct Execution {
        uint64 at;
        address by;
    }

    /// @notice When and by whom each signed withdrawal ran. Doubles as replay protection.
    mapping(bytes32 => Execution) public executions;

    /// @notice PROPOSAL, NOT DEPLOYED. When each signed withdrawal was revoked by its stealth key, 0 if not revoked.
    mapping(bytes32 => uint64) public revokedAt;

    /// @notice PROPOSAL, NOT DEPLOYED. Signature hash (TXPARAM 0x08) of the last frame transaction in which a
    ///         withdrawal ran through this forwarder. Persistent on purpose: EIP-8141 clears transient storage
    ///         between frames, persistent storage stays for the whole transaction.
    bytes32 public lastFrameSigHash;

    bytes32 public constant REVOCATION_TYPEHASH =
        keccak256("Revocation(address stealth,bytes32 withdrawal,uint64 deadline)");

    /// @notice PROPOSAL, NOT DEPLOYED. A signed withdrawal was revoked and can never run.
    event Revoked(bytes32 indexed withdrawal, address indexed stealth, address indexed by);

    event Withdrawn(
        bytes32 indexed withdrawal,
        address indexed stealth,
        address indexed relayer,
        address token,
        uint256 amount,
        uint256 fee,
        Mode mode,
        address integrator
    );

    error AlreadyWired();
    error OneWithdrawalPerTx();
    error NotYet();
    error Expired();
    error Exclusive();
    error AlreadyExecuted();
    error BadSigner();
    /// @dev The stealth address holds contract code or an ECDSA-disabled delegation (0xef0101). On a chain with EIP-8151
    ///      ecrecover returns nothing for such an account, so its ECDSA signature cannot be checked by this contract.
    error SignerCodeRestricted(address stealth);
    error FeeTooHigh();
    error SponsoredMustBeFree();
    error RelayerNotActive();
    error DelegateFailed();
    error SinkMismatch();
    /// @dev Raised by probe() when the withdrawal would have executed. probe() always reverts.
    error Executable();
    error OnlyRegistry();
    error RevokedWithdrawal();
    error AlreadyRevoked();
    error RevocationExpired();
    error BadRevocation();
    error ProbeDeployFailed();

    constructor(RelayerParams params_, ISignatureTransfer permit2_) EIP712("ephemeral StealthForwarder", "1") {
        params = params_;
        permit2 = permit2_;
        _deployer = msg.sender;
        txParamProbe = _deployTxParamProbe();
    }

    function wire(IRegistryView registry_, IGasTank tank_) external {
        if (msg.sender != _deployer || address(registry) != address(0)) revert AlreadyWired();
        registry = registry_;
        tank = tank_;
    }

    function hashWithdrawal(Withdrawal calldata w) public view returns (bytes32) {
        return _hashTyped(
            keccak256(
                abi.encode(
                    WITHDRAWAL_TYPEHASH,
                    w.stealth,
                    w.token,
                    w.amount,
                    w.recipient,
                    w.maxFee,
                    w.nonce,
                    w.notBefore,
                    w.deadline,
                    w.exclusiveRelayer,
                    w.exclusiveUntil
                )
            )
        );
    }

    /// @notice Execute a signed withdrawal. msg.sender is the relayer and receives `fee` in the token.
    /// @param fee Chosen by the relayer, at most w.maxFee and at most MAX_FEE_BPS of w.amount. Zero when sponsored.
    function withdraw(Withdrawal calldata w, bytes calldata stealthSig, Pull calldata p, uint256 fee, Sponsor calldata sp)
        external
        returns (bytes32 digest)
    {
        uint256 gasStart = gasleft();
        digest = _withdraw(w, stealthSig, p, fee, sp.integrator, msg.sender);
        _meter(sp, digest, gasStart);
    }

    /// @notice PROPOSAL, NOT DEPLOYED. Revoke a signed withdrawal before it runs. The stealth key signs
    ///         Revocation(stealth, withdrawal, deadline) under this contract's EIP-712 domain. Anyone may submit
    ///         it, so the stealth address needs no ETH. The digest is marked revoked, not executed, so
    ///         executedAt stays 0 and the registry logic that reads executedAt does not mistake a revocation for
    ///         an execution. A later withdraw, withdrawToSink or probe of the same digest reverts with
    ///         RevokedWithdrawal. Revoking an executed withdrawal reverts with AlreadyExecuted.
    function revoke(address stealth, bytes32 withdrawal, uint64 deadline, bytes calldata stealthSig) external {
        if (block.timestamp > deadline) revert RevocationExpired();
        if (executions[withdrawal].at != 0) revert AlreadyExecuted();
        if (revokedAt[withdrawal] != 0) revert AlreadyRevoked();
        bytes32 digest = hashRevocation(stealth, withdrawal, deadline);
        address signer = _recoverStealth(digest, stealthSig);
        if (signer != stealth) {
            if (signer == address(0)) {
                if (_isRestrictedCode(stealth)) revert SignerCodeRestricted(stealth);
                revert ECDSA.BadSignature();
            }
            revert BadSigner();
        }
        revokedAt[withdrawal] = uint64(block.timestamp);
        emit Revoked(withdrawal, stealth, msg.sender);
    }

    /// @notice PROPOSAL, NOT DEPLOYED. EIP-712 digest the stealth key signs to revoke `withdrawal`.
    function hashRevocation(address stealth, bytes32 withdrawal, uint64 deadline) public view returns (bytes32) {
        if (stealth == address(0) || withdrawal == bytes32(0)) revert BadRevocation();
        return _hashTyped(keccak256(abi.encode(REVOCATION_TYPEHASH, stealth, withdrawal, deadline)));
    }

    /// @notice Dry run for the registry: runs the exact withdraw path (signature, time and exclusivity checks, pull)
    ///         as if `asRelayer` executed it with fee 0 and no sponsor, then always reverts. Revert data Executable()
    ///         means the withdrawal would have gone through right now. Every state change, including token moves,
    ///         permit nonces and the once-per-tx flag, is rolled back by the revert.
    function probe(Withdrawal calldata w, bytes calldata stealthSig, Pull calldata p, address asRelayer) external {
        if (msg.sender != address(registry)) revert OnlyRegistry();
        _withdraw(w, stealthSig, p, 0, address(0), asRelayer);
        revert Executable();
    }

    /// @notice Same as withdraw, then forwards what landed at w.recipient through a sink in the same transaction,
    ///         for example a 0xbow Privacy Pools deposit under the precommitment fixed by `sinkParams`.
    /// @dev The stealth key signed w.recipient, which must equal sink.sinkAddress(sinkParams). A clone sink derives
    ///      that address by CREATE2 from its own address and the params, so a relayer that passes another sink or
    ///      other params gets SinkMismatch, and a sink that lies about the address cannot move funds that already
    ///      sit at the real clone. If settle reverts, the whole withdrawal reverts and the relayer is not paid.
    function withdrawToSink(
        Withdrawal calldata w,
        bytes calldata stealthSig,
        Pull calldata p,
        uint256 fee,
        Sponsor calldata sp,
        IStealthSink sink,
        bytes calldata sinkParams
    ) external returns (bytes32 digest) {
        uint256 gasStart = gasleft();
        if (sink.sinkAddress(sinkParams) != w.recipient) revert SinkMismatch();
        digest = _withdraw(w, stealthSig, p, fee, sp.integrator, msg.sender);
        address[] memory tokens = new address[](1);
        tokens[0] = w.token;
        sink.settle(sinkParams, tokens);
        _meter(sp, digest, gasStart);
    }

    /// @dev The one place that verifies the stealth key's signature. No gas amount is hardcoded anywhere on this path.
    function _recoverStealth(bytes32 digest, bytes calldata sig) internal view virtual returns (address) {
        return ECDSA.recoverRaw(digest, sig);
    }

    /// @dev EIP-8151 class check on raw code (EXTCODECOPY does not follow a delegation): empty code and exactly
    ///      0xef0100 plus 20 bytes pass, everything else, including 0xef0101 plus 20 bytes, is restricted.
    function _isRestrictedCode(address a) internal view returns (bool) {
        bytes memory c = _rawCode(a);
        if (c.length == 0) return false;
        if (c.length != 23) return true;
        return !(c[0] == 0xef && c[1] == 0x01 && c[2] == 0x00);
    }

    /// @dev Raw account code as stored in state, a delegation indicator is returned as is, not followed.
    function _rawCode(address a) internal view virtual returns (bytes memory) {
        return a.code;
    }

    /// @param by The relayer: checked against exclusivity, paid the fee and recorded as executor. msg.sender on the
    ///        real paths, the relayer under test on probe().
    function _withdraw(
        Withdrawal calldata w,
        bytes calldata stealthSig,
        Pull calldata p,
        uint256 fee,
        address integrator,
        address by
    ) private returns (bytes32 digest) {
        _once();
        if (block.timestamp < w.notBefore) revert NotYet();
        if (block.timestamp > w.deadline) revert Expired();
        if (w.exclusiveRelayer != address(0) && block.timestamp < w.exclusiveUntil && by != w.exclusiveRelayer) {
            revert Exclusive();
        }
        if (fee > w.maxFee || fee * 10_000 > w.amount * params.get(RelayerParams.Param.MAX_FEE_BPS)) revert FeeTooHigh();
        if (integrator != address(0)) {
            if (fee != 0) revert SponsoredMustBeFree();
            if (!registry.isActive(by)) revert RelayerNotActive();
        }

        digest = hashWithdrawal(w);
        if (executions[digest].at != 0) revert AlreadyExecuted();
        if (revokedAt[digest] != 0) revert RevokedWithdrawal();
        address signer = _recoverStealth(digest, stealthSig);
        if (signer != w.stealth) {
            if (signer == address(0)) {
                // Nothing came back. Say why when the claimed stealth account is of a class EIP-8151 rejects.
                if (_isRestrictedCode(w.stealth)) revert SignerCodeRestricted(w.stealth);
                revert ECDSA.BadSignature();
            }
            revert BadSigner();
        }
        executions[digest] = Execution(uint64(block.timestamp), by);

        _pull(w, p, fee, by);

        emit Withdrawn(digest, w.stealth, by, w.token, w.amount, fee, p.mode, integrator);
    }

    /// @dev Metered gas: execution so far plus calldata at 16 gas per byte (an upper bound). Base cost, the
    ///      tank's own work and any EIP-7702 authorization are covered by SPONSOR_OVERHEAD_GAS.
    function _meter(Sponsor calldata sp, bytes32 digest, uint256 gasStart) private {
        if (sp.integrator != address(0)) tank.settle(sp, digest, msg.sender, gasStart - gasleft() + msg.data.length * 16);
    }

    function executedAt(bytes32 digest) external view returns (uint64) {
        return executions[digest].at;
    }

    function _pull(Withdrawal calldata w, Pull calldata p, uint256 fee, address by) private {
        uint256 net = w.amount - fee;
        if (p.mode == Mode.PERMIT) {
            // A front-run permit only sets the same allowance, so a failing permit is not fatal.
            try IERC20Permit(w.token).permit(w.stealth, address(this), w.amount, p.permitDeadline, p.v, p.r, p.s) {} catch {}
            w.token.safeTransferFrom(w.stealth, w.recipient, net);
            if (fee != 0) w.token.safeTransferFrom(w.stealth, by, fee);
        } else if (p.mode == Mode.PERMIT2) {
            ISignatureTransfer.TokenPermissions[] memory permitted = new ISignatureTransfer.TokenPermissions[](2);
            permitted[0] = ISignatureTransfer.TokenPermissions(w.token, w.amount);
            permitted[1] = ISignatureTransfer.TokenPermissions(w.token, w.maxFee);
            ISignatureTransfer.SignatureTransferDetails[] memory details =
                new ISignatureTransfer.SignatureTransferDetails[](2);
            details[0] = ISignatureTransfer.SignatureTransferDetails(w.recipient, net);
            details[1] = ISignatureTransfer.SignatureTransferDetails(by, fee);
            permit2.permitTransferFrom(
                ISignatureTransfer.PermitBatchTransferFrom(permitted, p.permit2Nonce, p.permit2Deadline),
                details,
                w.stealth,
                p.permit2Signature
            );
        } else {
            if (!IStealthDelegate(w.stealth).pull(w.token, w.recipient, net)) revert DelegateFailed();
            if (fee != 0 && !IStealthDelegate(w.stealth).pull(w.token, by, fee)) revert DelegateFailed();
        }
    }

    /// @dev One stealth withdrawal per transaction. Batching two stealth addresses in one transaction would
    ///      publish that one party handled both, which is exactly the link the user is trying to avoid.
    function _once() private {
        bytes32 slot = ONCE_SLOT;
        uint256 used;
        assembly {
            used := tload(slot)
        }
        if (used != 0) revert OneWithdrawalPerTx();
        assembly {
            tstore(slot, 1)
        }
        _oncePerFrameTransaction();
    }

    /// @dev PROPOSAL, NOT DEPLOYED. Deploys the TxParamProbe runtime (see the contract comment below).
    function _deployTxParamProbe() private returns (address helper) {
        // init: PUSH1 0e, DUP1, PUSH1 0c, PUSH1 00, CODECOPY, PUSH1 0e, PUSH1 00, RETURN, then the 14 byte runtime
        bytes memory init = hex"600e600c600039600e6000f36008b06020526000b060005260406000f3";
        assembly {
            helper := create(0, add(init, 0x20), mload(init))
        }
        if (helper == address(0)) revert ProbeDeployFailed();
    }

    /// @dev PROPOSAL, NOT DEPLOYED. Frame guard. Asks the TxParamProbe helper, by STATICCALL, for the transaction
    ///      type and signature hash. The helper runs TXPARAM, which does not exist before EIP-8141: there the
    ///      helper halts and the STATICCALL fails, which this function treats as "not a frame transaction" and
    ///      leaves the transient guard alone. In a frame transaction (type 0x06) the signature hash is the same in
    ///      every frame and different for every other transaction, so a second withdrawal in the same frame
    ///      transaction finds lastFrameSigHash equal to it and reverts, even though transient storage was cleared.
    function _oncePerFrameTransaction() private {
        // The helper gets a stipend of gasleft() / 4096, capped at PROBE_STIPEND. Before EIP-8141 the helper hits an
        // invalid opcode, which burns its whole stipend, so the stipend bounds that loss: at most PROBE_STIPEND,
        // and at most 1/4096 of the gas left when little gas remains (the registry's gas guarded probe).
        // PROBE_STIPEND is far above the cost of two TXPARAM reads. It is a named constant, not a literal gas
        // option on a call, which the EIP-8151 source check of this repository forbids.
        address helper = txParamProbe;
        bool ok;
        uint256 txType;
        bytes32 sigHash;
        assembly {
            let p := mload(0x40)
            let stipend := div(gas(), 4096)
            if gt(stipend, PROBE_STIPEND) { stipend := PROBE_STIPEND }
            ok := staticcall(stipend, helper, 0, 0, p, 64)
            txType := mload(p)
            sigHash := mload(add(p, 32))
        }
        if (!ok) return;
        if (txType != FRAME_TX_TYPE) return;
        if (lastFrameSigHash == sigHash) revert OneWithdrawalPerTx();
        lastFrameSigHash = sigHash;
    }
}

/// @notice PROPOSAL, NOT DEPLOYED. Helper for the frame guard, deployed by the forwarder constructor from raw
///         bytes, because Solidity cannot emit TXPARAM. Runtime, 14 bytes:
///         PUSH1 0x08, TXPARAM, PUSH1 0x20, MSTORE, PUSH1 0x00, TXPARAM, PUSH1 0x00, MSTORE, PUSH1 0x40,
///         PUSH1 0x00, RETURN. It returns the transaction type in the first word and the signature hash in the
///         second. Before EIP-8141 the TXPARAM opcode (0xb0) is invalid, the helper halts, and the caller sees a
///         failed STATICCALL. It has no storage and ignores its calldata.
