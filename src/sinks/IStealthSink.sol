// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

/// @title IStealthSink
/// @notice Pluggable destination for stealth sweeps that should not land on the user's public account.
/// A sink exposes a deterministic address per `params` (adapter-defined, usually a pool commitment plus
/// a recovery address). The one-time key signs a Sweep with `to = sinkAddress(params)`, so the sponsor
/// cannot change where funds go. `settle` then moves whatever landed there onward (for example into a
/// shielded pool under a commitment fixed by `params`).
interface IStealthSink {
    /// @notice Address a Sweep must name as `to` for these params. Depends only on (sink, params).
    function sinkAddress(bytes calldata params) external view returns (address);

    /// @notice Permissionless. Forwards the full balance of each token (address(0) = ETH) at sinkAddress(params).
    function settle(bytes calldata params, address[] calldata tokens) external;
}
