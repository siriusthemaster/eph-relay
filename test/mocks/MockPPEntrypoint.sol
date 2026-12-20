// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

/// @notice Minimal stand-in for the 0xbow Privacy Pools Entrypoint deposit path (ERC-20 only).
/// Pulls `value` from msg.sender like the real Entrypoint, records the note under the precommitment and
/// rejects a reused precommitment. `fail` makes every deposit revert, to test atomic rollback.
contract MockPPEntrypoint {
    error PrecommitmentAlreadyUsed();
    error Forced();

    mapping(uint256 => mapping(address => uint256)) public notes;
    mapping(uint256 => address) public depositor;
    bool public fail;

    /// @dev Every successful ERC-20 deposit, in order, so a harness can check all of them rather than a few known keys.
    struct Deposit {
        uint256 precommitment;
        address depositor;
        address asset;
        uint256 value;
    }

    Deposit[] public deposits;

    function depositCount() external view returns (uint256) {
        return deposits.length;
    }

    function setFail(bool f) external {
        fail = f;
    }

    function deposit(address asset, uint256 value, uint256 precommitment) external returns (uint256) {
        if (fail) revert Forced();
        if (depositor[precommitment] != address(0)) revert PrecommitmentAlreadyUsed();
        depositor[precommitment] = msg.sender;
        (bool ok, bytes memory r) =
            asset.call(abi.encodeWithSelector(0x23b872dd, msg.sender, address(this), value));
        require(ok && (r.length == 0 || abi.decode(r, (bool))), "pull");
        notes[precommitment][asset] += value;
        deposits.push(Deposit(precommitment, msg.sender, asset, value));
        return uint256(keccak256(abi.encode(precommitment, value)));
    }

    function deposit(uint256) external payable returns (uint256) {
        revert("eth not used");
    }

    function scopeToPool(uint256) external pure returns (address) {
        return address(0);
    }
}
