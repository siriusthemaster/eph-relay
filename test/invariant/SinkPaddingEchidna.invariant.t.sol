// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {SinkPaddingEchidna} from "../echidna/SinkPaddingEchidna.sol";

/// @notice Drives the C-178 Echidna harness with the Foundry invariant fuzzer, so its echidna_* properties are
///         checked by plain `forge test` as well. Run:
///   forge test --match-path test/invariant/SinkPaddingEchidna.invariant.t.sol
contract SinkPaddingEchidnaInvariant is Test {
    SinkPaddingEchidna h;

    function setUp() public {
        h = new SinkPaddingEchidna();
        targetContract(address(h));
    }

    function invariant_conservation() public view {
        assertTrue(h.echidna_conservation());
    }

    function invariant_paddingDistinct() public view {
        assertTrue(h.echidna_padding_distinct());
    }

    function invariant_paddedSettleInert() public view {
        assertTrue(h.echidna_padded_settle_inert(), "a padded settle changed a signed clone, note or depositor");
    }

    function invariant_rogueNeverPaid() public view {
        assertTrue(h.echidna_rogue_never_paid());
    }

    function invariant_noUnexpectedSettleRevert() public view {
        assertFalse(h.unexpectedRevert(), "a settle reverted for a reason other than precommitment reuse");
        assertFalse(h.badSettleEffect(), "a funded signed settle did not move the whole clone balance into its note");
    }

    function invariant_poolOnlySigned() public view {
        assertTrue(h.echidna_pool_only_signed());
    }
}
