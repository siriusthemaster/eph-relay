// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Base} from "./Base.t.sol";
import {StealthForwarder, Sponsor} from "../src/StealthForwarder.sol";

/// @notice Calls the forwarder once, standing in for one frame of a frame transaction.
contract FrameCaller {
    function run(
        StealthForwarder f,
        StealthForwarder.Withdrawal calldata w,
        bytes calldata sig,
        StealthForwarder.Pull calldata p
    ) external returns (bytes32) {
        Sponsor memory none;
        return f.withdraw(w, sig, p, 0, none);
    }
}

/// @notice Entry point that stands for the frame transaction itself: it calls one FrameCaller per withdrawal,
///         so both withdrawals are in one transaction even with `isolate = true` in foundry.toml.
contract FrameTx {
    function twoFrames(
        FrameCaller first,
        FrameCaller second,
        StealthForwarder f,
        StealthForwarder.Withdrawal calldata a,
        bytes calldata sa,
        StealthForwarder.Withdrawal calldata b,
        bytes calldata sb,
        StealthForwarder.Pull calldata p
    ) external {
        first.run(f, a, sa, p);
        second.run(f, b, sb, p);
    }
}

/// @notice Characterizes the one-withdrawal-per-transaction guard in StealthForwarder._once(), which keeps its
///         flag in transient storage (TSTORE/TLOAD).
///
///         Transient storage lasts for one transaction. Inside one transaction the guard holds: a second
///         withdrawal reverts with OneWithdrawalPerTx, also when it arrives through another contract.
///         Transient storage is empty again at the start of the next transaction, so the same two withdrawals
///         both succeed when they run in two transactions.
///
///         EIP-8141 frame transactions are specified to clear transient storage between frames. If a relayer
///         put one stealth withdrawal in each of two frames of one frame transaction, the second frame would
///         start with an empty flag, as a new transaction does here, and the guard would not link the two
///         frames. The last test shows that behaviour with the only boundary Foundry can model, the boundary
///         between two transactions. It documents the deployed v2 behaviour. It is not a fix.
contract FrameBoundaryTest is Base {
    FrameCaller fc;

    function setUp() public override {
        super.setUp();
        vm.signAndAttachDelegation(address(delegate), stealthPk);
        fc = new FrameCaller();
    }

    function _pair()
        internal
        view
        returns (StealthForwarder.Withdrawal memory a, StealthForwarder.Withdrawal memory b)
    {
        a = _w(address(plain), 100e6, 0);
        b = _w(address(plain), 100e6, 0);
        b.nonce = 2;
    }

    /// @dev Two withdrawals through two separate caller contracts in one transaction: the guard holds.
    function test_guard_holdsAcrossSeparateCallersInOneTransaction() public {
        (StealthForwarder.Withdrawal memory a, StealthForwarder.Withdrawal memory b) = _pair();
        FrameCaller other = new FrameCaller();
        FrameTx tx_ = new FrameTx();
        // Sign before expectRevert: _signW calls hashWithdrawal, which would consume the expectation.
        bytes memory sa = _signW(a);
        bytes memory sb = _signW(b);
        StealthForwarder.Pull memory p = _delegatePull();
        vm.prank(relayer);
        vm.expectRevert(StealthForwarder.OneWithdrawalPerTx.selector);
        tx_.twoFrames(fc, other, fwd, a, sa, b, sb, p);
        assertEq(plain.balanceOf(recipient), 0);
    }

    /// @dev The flag does not survive the end of a transaction: a new transaction starts with an empty flag.
    function test_flag_isClearedAtTheTransactionBoundary() public {
        (StealthForwarder.Withdrawal memory a, StealthForwarder.Withdrawal memory b) = _pair();
        vm.prank(relayer);
        fc.run(fwd, a, _signW(a), _delegatePull());
        vm.prank(relayer);
        fc.run(fwd, b, _signW(b), _delegatePull());
        assertEq(plain.balanceOf(recipient), 200e6, "both ran, so the flag was empty at the start of the second transaction");
    }

    /// @dev Models two frames of one EIP-8141 frame transaction by the transaction boundary above: each frame
    ///      starts with transient storage cleared, so one withdrawal per frame passes the guard. Under plain
    ///      transactions this is simply two transactions, which is allowed. The privacy cost appears only if
    ///      frames of one frame transaction are cleared this way: both stealth addresses would then be handled
    ///      by one transaction.
    function test_model_clearedTransientStorageLetsASecondWithdrawalThrough() public {
        (StealthForwarder.Withdrawal memory a, StealthForwarder.Withdrawal memory b) = _pair();
        vm.prank(relayer);
        bytes32 da = fc.run(fwd, a, _signW(a), _delegatePull());
        // frame boundary: transient storage cleared
        vm.prank(relayer);
        bytes32 db = fc.run(fwd, b, _signW(b), _delegatePull());
        assertTrue(da != db);
        (uint64 atA,) = fwd.executions(da);
        (uint64 atB,) = fwd.executions(db);
        assertEq(atA, _now());
        assertEq(atB, _now());
        assertEq(plain.balanceOf(recipient), 200e6);
    }
}
