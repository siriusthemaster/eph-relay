// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

/// @notice secp256k1 signature recovery with malleability checks (65 byte r,s,v signatures).
library ECDSA {
    error BadSignature();

    uint256 private constant HALF_N = 0x7fffffffffffffffffffffffffffffff5d576e7357a4501ddfe92f46681b20a0;

    function recover(bytes32 digest, bytes calldata sig) internal pure returns (address signer) {
        signer = recoverRaw(digest, sig);
        if (signer == address(0)) revert BadSignature();
    }

    /// @notice Like recover, but returns address(0) instead of reverting when the precompile returns nothing.
    ///         Malformed signatures (length, high s, bad v) still revert. Since EIP-8151 the precompile also returns
    ///         nothing for a recovered account that has contract code or an ECDSA-disabled delegation (0xef0101).
    /// @dev No gas amount is passed: Solidity's ecrecover forwards all remaining gas, so a repricing of the
    ///      precompile (EIP-8151 after PR 12854: 5,900 cold or 3,000 warm) needs no change here.
    function recoverRaw(bytes32 digest, bytes calldata sig) internal pure returns (address signer) {
        if (sig.length != 65) revert BadSignature();
        bytes32 r = bytes32(sig[0:32]);
        bytes32 s = bytes32(sig[32:64]);
        uint8 v = uint8(sig[64]);
        if (uint256(s) > HALF_N || (v != 27 && v != 28)) revert BadSignature();
        signer = ecrecover(digest, v, r, s);
    }
}
