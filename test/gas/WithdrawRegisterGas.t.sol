// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Base} from "../Base.t.sol";
import {StealthForwarder} from "../../src/StealthForwarder.sol";

/// @notice C-137: fixed-input gas cases for StealthForwarder.withdraw and RelayerRegistry.register, so their entries
///         in .gas-snapshot move only when the cost of those calls moves. setUp prepares every signature, approval
///         and admission; each test body is one call plus a check, and `forge snapshot` records the gas of the test
///         body only (setUp is not counted). No fuzzing here, so the numbers do not depend on the fuzz seed.
///         All numbers are local forge measurements, not on-chain receipts (see docs/GAS.md for those).
contract WithdrawRegisterGasTest is Base {
    uint256 constant AMOUNT = 100e18;
    uint256 constant FEE = 0.5e18; // 50 bps, under MAX_FEE_BPS

    StealthForwarder.Withdrawal w;
    bytes sig;
    StealthForwarder.Pull pPermit;
    StealthForwarder.Pull pPermit2;
    address fresh;

    function setUp() public override {
        super.setUp();
        fresh = makeAddr("gas.relayer");
        vm.prank(launcher);
        eph.transfer(fresh, 2 * BOND);
        _admit(fresh); // moves time by the 2 day timelock, so the withdrawal is built after it
        vm.prank(fresh);
        eph.approve(address(registry), type(uint256).max);

        w = _w(address(eph), AMOUNT, FEE);
        sig = _signW(w);
        pPermit = _permitPull(AMOUNT);
        pPermit2 = _permit2Pull(address(eph), AMOUNT, FEE, 7);
        vm.prank(stealth);
        eph.approve(permit2, type(uint256).max);
    }

    function test_gas_withdraw_permit() public {
        vm.prank(relayer);
        fwd.withdraw(w, sig, pPermit, FEE, _noSponsor());
        assertEq(eph.balanceOf(recipient), AMOUNT - FEE);
    }

    function test_gas_withdraw_permit2() public {
        vm.prank(relayer);
        fwd.withdraw(w, sig, pPermit2, FEE, _noSponsor());
        assertEq(eph.balanceOf(recipient), AMOUNT - FEE);
    }

    function test_gas_register() public {
        vm.prank(fresh);
        registry.register(BOND, fresh, keccak256("https://relay.example/policy.json"));
        (uint128 bond,, bool reg,,,) = registry.relayers(fresh);
        assertTrue(reg);
        assertEq(bond, BOND);
    }
}

/// @notice The delegate pull needs the stealth address delegated to StealthDelegate (EIP-7702). Kept in its own
///         contract because Permit2 checks signatures of an address with code through EIP-1271.
contract WithdrawDelegateGasTest is Base {
    uint256 constant AMOUNT = 100e18;
    uint256 constant FEE = 0.5e18;

    StealthForwarder.Withdrawal w;
    bytes sig;

    function setUp() public override {
        super.setUp();
        w = _w(address(eph), AMOUNT, FEE);
        sig = _signW(w);
        vm.signAndAttachDelegation(address(delegate), stealthPk);
        eph.balanceOf(stealth); // the next call carries the authorization
        require(stealth.code.length != 0, "delegation not attached");
    }

    function test_gas_withdraw_delegate() public {
        vm.prank(relayer);
        fwd.withdraw(w, sig, _delegatePull(), FEE, _noSponsor());
        assertEq(eph.balanceOf(recipient), AMOUNT - FEE);
    }
}
