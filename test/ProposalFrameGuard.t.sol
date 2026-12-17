// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Base} from "./Base.t.sol";
import {StealthForwarder} from "../src/StealthForwarder.sol";

/// @notice PROPOSAL, NOT DEPLOYED. Tests for the draft EIP-8141 frame guard.
contract ProposalFrameGuardTest is Base {
    function setUp() public override {
        super.setUp();
        vm.signAndAttachDelegation(address(delegate), stealthPk);
    }

    // ------------------------------------------------------------ frame guard

    /// @dev Replaces the TXPARAM helper with code that returns (txType, sigHash).
    function _mockHelper(uint256 txType, bytes32 sigHash) internal {
        bytes memory runtime = abi.encodePacked(hex"7f", sigHash, hex"60", uint8(0x20), hex"52", hex"7f", bytes32(txType), hex"60", uint8(0x00), hex"52", hex"60", uint8(0x40), hex"60", uint8(0x00), hex"f3");
        vm.etch(fwd.txParamProbe(), runtime);
    }

    function _withdrawNew(uint256 nonce) internal {
        StealthForwarder.Withdrawal memory w = _w(address(plain), 100e6, 0);
        w.nonce = nonce;
        bytes memory s = _signW(w);
        vm.prank(relayer);
        fwd.withdraw(w, s, _delegatePull(), 0, _noSponsor());
    }

    /// @dev Two frames of one frame transaction: same signature hash, transient storage cleared between them.
    ///      isolate = true makes each top-level call its own transaction, which clears transient storage.
    function test_frameGuard_secondWithdrawalInSameFrameTransactionReverts() public {
        _mockHelper(0x06, keccak256("frame tx A"));
        _withdrawNew(1);
        assertEq(fwd.lastFrameSigHash(), keccak256("frame tx A"));
        StealthForwarder.Withdrawal memory w = _w(address(plain), 100e6, 0);
        w.nonce = 2;
        bytes memory s = _signW(w);
        vm.prank(relayer);
        vm.expectRevert(StealthForwarder.OneWithdrawalPerTx.selector);
        fwd.withdraw(w, s, _delegatePull(), 0, _noSponsor());
        assertEq(plain.balanceOf(recipient), 100e6);
    }

    function test_frameGuard_anotherFrameTransactionIsNotBlocked() public {
        _mockHelper(0x06, keccak256("frame tx A"));
        _withdrawNew(1);
        _mockHelper(0x06, keccak256("frame tx B"));
        _withdrawNew(2);
        assertEq(plain.balanceOf(recipient), 200e6);
    }

    function test_frameGuard_nonFrameTypeKeepsTodaysBehaviour() public {
        _mockHelper(0x02, keccak256("same"));
        _withdrawNew(1);
        _withdrawNew(2);
        assertEq(fwd.lastFrameSigHash(), bytes32(0), "persistent slot untouched outside frame transactions");
        assertEq(plain.balanceOf(recipient), 200e6);
    }

    /// @dev Before EIP-8141 the helper hits an invalid opcode. The guard must fall back to the transient flag.
    function test_frameGuard_beforeEip8141FallsBackToTransientFlag() public {
        assertEq(fwd.txParamProbe().code.length, 14);
        _withdrawNew(1);
        _withdrawNew(2);
        assertEq(fwd.lastFrameSigHash(), bytes32(0));
        assertEq(plain.balanceOf(recipient), 200e6);
    }
}
