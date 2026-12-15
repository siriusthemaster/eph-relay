// SPDX-License-Identifier: MIT
// Vendored from 7702-receive contracts/src/sinks/CloneSink.sol (commit 7bc8092), import path changed only.
pragma solidity ^0.8.28;

import {LibClone} from "./vendor/LibClone.sol";
import {IStealthSink} from "./IStealthSink.sol";

/// @notice Forwarder implementation interface used by clone sinks.
interface IForwarder {
    /// @dev Called by the sink right after the clone is created and for each token. Only the sink may call.
    function flush(address token) external;
}

/// @title CloneSink
/// @notice Base for sinks whose per-payment deposit address is an EIP-1167 clone with immutable args
/// (solady LibClone, CREATE2 from the sink). The clone is about 100 bytes of code instead of a full
/// contract, so deploying one per payment is cheap. Children set IMPL and define the immutable args.
abstract contract CloneSink is IStealthSink {
    address public immutable IMPL;

    event Settled(bytes32 indexed id, address forwarder);

    constructor(address impl) {
        IMPL = impl;
    }

    /// @dev Immutable args baked into the clone for these params. Must start with abi.encodePacked(address(this)).
    function _args(bytes calldata params) internal view virtual returns (bytes memory);

    function sinkAddress(bytes calldata params) public view returns (address) {
        return LibClone.predictDeterministicAddress(IMPL, _args(params), keccak256(params), address(this));
    }

    /// @notice Permissionless. Create the clone at sinkAddress(params) if it is not there yet. Needed when a
    /// settle failed (the clone creation reverts with it): funds sit at the counterfactual address until
    /// someone deploys the clone, after which the adapter's recovery path can move them.
    function deploy(bytes calldata params) public returns (address f) {
        f = sinkAddress(params);
        if (f.code.length == 0) {
            address made = LibClone.cloneDeterministic(IMPL, _args(params), keccak256(params));
            assert(made == f);
        }
    }

    function settle(bytes calldata params, address[] calldata tokens) external {
        address f = deploy(params);
        for (uint256 i; i < tokens.length; ++i) {
            IForwarder(f).flush(tokens[i]);
        }
        emit Settled(keccak256(params), f);
    }
}
