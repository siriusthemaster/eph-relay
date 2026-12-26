// SPDX-License-Identifier: MIT
// Vendored from 7702-receive contracts/src/sinks/PrivacyPoolsSink.sol (commit 7bc8092). Changes: LibClone path,
// ProofLib.RagequitProof inlined. On Ethereum the 0xbow Entrypoint is 0x6818809EefCe719E480a7526D76bD3e561526b46.
pragma solidity ^0.8.28;

import {LibClone} from "./vendor/LibClone.sol";
import {CloneSink, IForwarder} from "./CloneSink.sol";

/// @dev Same layout as privacy-pools-core ProofLib.RagequitProof.
library ProofLib {
    struct RagequitProof {
        uint256[2] pA;
        uint256[2][2] pB;
        uint256[2] pC;
        uint256[4] pubSignals;
    }
}

/// @dev The slice of 0xbow Privacy Pools (privacy-pools-core) this adapter touches.
interface IPPEntrypoint {
    function deposit(uint256 precommitment) external payable returns (uint256 commitment);
    function deposit(address asset, uint256 value, uint256 precommitment) external returns (uint256 commitment);
    function scopeToPool(uint256 scope) external view returns (address pool);
}

interface IPPPool {
    function ASSET() external view returns (address);
    function SCOPE() external view returns (uint256);
    function ragequit(ProofLib.RagequitProof memory proof) external;
}

/// @dev Clone implementation. Immutable args: sink (20) | entrypoint (20) | precommitment (32) | recovery (20).
/// - flush: deposit the clone's whole balance into Privacy Pools under `precommitment` (sink only).
/// - refund: send a balance to `recovery` (recovery only). Use it if the deposit is blocked.
/// - ragequit: the Privacy Pools depositor is this clone, so a public ragequit would pay this clone.
///   Only `recovery` can trigger it, and the proceeds go to `recovery`.
contract PPForwarder is IForwarder {
    address private constant NATIVE = 0xEeeeeEeeeEeEeeEeEeEeeEEEeeeeEeeeeeeeEEeE;

    error OnlySink();
    error OnlyRecovery();
    error UnknownPool();
    error TransferFailed();

    receive() external payable {}

    function _sink() private view returns (address) {
        return address(bytes20(LibClone.argsOnClone(address(this), 0, 20)));
    }

    function _entrypoint() private view returns (address) {
        return address(bytes20(LibClone.argsOnClone(address(this), 20, 40)));
    }

    function _recovery() private view returns (address) {
        return address(bytes20(LibClone.argsOnClone(address(this), 72, 92)));
    }

    function flush(address token) external {
        if (msg.sender != _sink()) revert OnlySink();
        uint256 pre = uint256(bytes32(LibClone.argsOnClone(address(this), 40, 72)));
        address ep = _entrypoint();
        if (token == address(0)) {
            uint256 bal = address(this).balance;
            if (bal != 0) IPPEntrypoint(ep).deposit{value: bal}(pre);
            return;
        }
        uint256 amt = _balanceOf(token);
        if (amt == 0) return;
        _call(token, abi.encodeWithSelector(0x095ea7b3, ep, amt)); // approve
        IPPEntrypoint(ep).deposit(token, amt, pre);
    }

    function refund(address token) external {
        address rec = _recovery();
        if (msg.sender != rec) revert OnlyRecovery();
        _payout(token, rec);
    }

    function ragequit(address poolAddr, ProofLib.RagequitProof calldata proof) external {
        IPPPool pool = IPPPool(poolAddr);
        address rec = _recovery();
        if (msg.sender != rec) revert OnlyRecovery();
        // the pool must be the one the Entrypoint has registered for its scope
        if (IPPEntrypoint(_entrypoint()).scopeToPool(pool.SCOPE()) != address(pool)) revert UnknownPool();
        pool.ragequit(proof);
        address asset = pool.ASSET();
        _payout(asset == NATIVE ? address(0) : asset, rec);
    }

    function _payout(address token, address to) private {
        if (token == address(0)) {
            uint256 bal = address(this).balance;
            if (bal != 0) {
                (bool ok,) = to.call{value: bal}("");
                if (!ok) revert TransferFailed();
            }
            return;
        }
        uint256 amt = _balanceOf(token);
        if (amt != 0) _call(token, abi.encodeWithSelector(0xa9059cbb, to, amt));
    }

    function _balanceOf(address token) private view returns (uint256) {
        (bool ok, bytes memory b) = token.staticcall(abi.encodeWithSelector(0x70a08231, address(this)));
        if (!ok || b.length < 32) revert TransferFailed();
        return abi.decode(b, (uint256));
    }

    function _call(address token, bytes memory data) private {
        (bool ok, bytes memory r) = token.call(data);
        if (!ok || (r.length != 0 && !abi.decode(r, (bool)))) revert TransferFailed();
    }
}

/// @title PrivacyPoolsSink
/// @notice IStealthSink adapter for 0xbow Privacy Pools. params = abi.encode(uint256 precommitment, address recovery).
/// - precommitment = Poseidon(nullifier, secret) of the note the user will later withdraw. One per payment.
/// - recovery = who can pull funds back if the deposit cannot happen. Pass the one-time stealth address that
///   is being swept (the user owns its key and it is already linked to this sweep), not a fresh public address.
/// The deposit is made by a per-payment clone, so Privacy Pools records the clone, not the user, as depositor.
contract PrivacyPoolsSink is CloneSink {
    address public immutable ENTRYPOINT;

    error BadParams();

    constructor(address entrypoint) CloneSink(address(new PPForwarder())) {
        ENTRYPOINT = entrypoint;
    }

    function _args(bytes calldata params) internal view override returns (bytes memory) {
        if (params.length != 64) revert BadParams();
        (uint256 pre, address recovery) = abi.decode(params, (uint256, address));
        if (recovery == address(0)) revert BadParams();
        return abi.encodePacked(address(this), ENTRYPOINT, pre, recovery);
    }
}
