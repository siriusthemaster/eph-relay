// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";

/// @title StealthClaimSymbolic
/// @notice Starter Halmos symbolic test suite for ephemeral EIP-7702 & ERC-5564/8441 invariants.
/// @author Sirius (@siriusthemaster)
///
/// Run locally:
///   forge test --match-path test/halmos/StealthClaimSymbolic.t.sol
///   halmos --match-contract StealthClaimSymbolic --solver-timeout-assertion 60000
///
/// Wire your concrete PrivateReceive7702 / StealthForwarder deployment in setUp() to prove
/// these invariants directly against production bytecode.

contract MinimalPolicyDelegate {
    bytes32 private constant POLICY_SLOT =
        bytes32(uint256(keccak256("ephemeral.private.receive7702.policy")) - 1);
    uint16 public constant MAX_FEE_CAP_BPS = 1_000; // 10%

    error OnlySelf();
    error BadPolicy();
    error FeeExceedsCap();
    error UnauthorizedSponsor();

    struct Policy {
        uint16 feeCapBps;
        address sponsor;
    }

    function policy() public view returns (Policy memory p) {
        bytes32 slot = POLICY_SLOT;
        uint256 raw;
        assembly {
            raw := sload(slot)
        }
        p.feeCapBps = uint16(raw);
        p.sponsor = address(uint160(raw >> 16));
    }

    function setPolicy(uint16 feeCapBps, address sponsor) external {
        if (msg.sender != address(this)) revert OnlySelf();
        if (feeCapBps > MAX_FEE_CAP_BPS) revert BadPolicy();
        uint256 raw = uint256(feeCapBps) | (uint256(uint160(sponsor)) << 16);
        bytes32 slot = POLICY_SLOT;
        assembly {
            sstore(slot, raw)
        }
    }

    function checkFee(uint256 swept, uint256 feeAmount, address caller) external view {
        Policy memory p = policy();
        if (p.sponsor != address(0) && caller != p.sponsor) revert UnauthorizedSponsor();
        if (feeAmount > (swept * uint256(p.feeCapBps)) / 10_000) revert FeeExceedsCap();
    }
}

contract StealthClaimSymbolic is Test {
    MinimalPolicyDelegate internal delegate;

    bytes32 internal constant WITHDRAWAL_TYPEHASH = keccak256(
        "Withdrawal(address stealth,address token,uint256 amount,address recipient,uint256 maxFee,uint256 nonce,uint64 notBefore,uint64 deadline,address exclusiveRelayer,uint64 exclusiveUntil)"
    );

    function setUp() public {
        delegate = new MinimalPolicyDelegate();
    }

    /// @notice Symbolic proof 1: No external caller can mutate the EIP-7702 delegate policy slot.
    function check_onlySelfCanModifyPolicy(
        address caller,
        uint16 newCapBps,
        address newSponsor
    ) public {
        vm.assume(caller != address(delegate));

        MinimalPolicyDelegate.Policy memory beforePolicy = delegate.policy();

        vm.prank(caller);
        (bool ok, bytes memory ret) = address(delegate).call(
            abi.encodeWithSelector(MinimalPolicyDelegate.setPolicy.selector, newCapBps, newSponsor)
        );

        assert(!ok);
        assert(ret.length >= 4 && bytes4(ret) == MinimalPolicyDelegate.OnlySelf.selector);

        MinimalPolicyDelegate.Policy memory afterPolicy = delegate.policy();
        assert(afterPolicy.feeCapBps == beforePolicy.feeCapBps);
        assert(afterPolicy.sponsor == beforePolicy.sponsor);
    }

    /// @notice Symbolic proof 2: Accepted sponsor fee can never exceed policy cap or swept amount.
    function check_feeNeverExceedsCapOrSwept(
        uint16 feeCapBps,
        address configuredSponsor,
        address caller,
        uint128 swept,
        uint128 feeAmount
    ) public {
        vm.assume(feeCapBps <= delegate.MAX_FEE_CAP_BPS());

        vm.prank(address(delegate));
        delegate.setPolicy(feeCapBps, configuredSponsor);

        (bool ok,) = address(delegate).staticcall(
            abi.encodeWithSelector(
                MinimalPolicyDelegate.checkFee.selector,
                uint256(swept),
                uint256(feeAmount),
                caller
            )
        );

        if (ok) {
            uint256 maxAllowed = (uint256(swept) * uint256(feeCapBps)) / 10_000;
            assert(uint256(feeAmount) <= maxAllowed);
            assert(uint256(feeAmount) <= uint256(swept));
            if (configuredSponsor != address(0)) {
                assert(caller == configuredSponsor);
            }
        }
    }

    /// @notice Symbolic proof 3: A relayer cannot redirect a signed stealth withdrawal recipient
    /// without changing the EIP-712 struct hash.
    function check_stealthClaimCannotRedirectRecipient(
        address stealth,
        address token,
        uint256 amount,
        address signedRecipient,
        address attackerRecipient,
        uint256 maxFee,
        uint256 nonce,
        uint64 notBefore,
        uint64 deadline,
        address exclusiveRelayer,
        uint64 exclusiveUntil
    ) public pure {
        vm.assume(attackerRecipient != signedRecipient);

        bytes32 signedHash = keccak256(
            abi.encode(
                WITHDRAWAL_TYPEHASH,
                stealth,
                token,
                amount,
                signedRecipient,
                maxFee,
                nonce,
                notBefore,
                deadline,
                exclusiveRelayer,
                exclusiveUntil
            )
        );

        bytes32 redirectedHash = keccak256(
            abi.encode(
                WITHDRAWAL_TYPEHASH,
                stealth,
                token,
                amount,
                attackerRecipient,
                maxFee,
                nonce,
                notBefore,
                deadline,
                exclusiveRelayer,
                exclusiveUntil
            )
        );

        // Collision-resistant digest binding: recipient substitution always changes the hash.
        assert(signedHash != redirectedHash);
    }
}
