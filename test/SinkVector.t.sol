// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {LibClone} from "../src/sinks/vendor/LibClone.sol";

/// @notice Fixed vector for the client's offline PrivacyPoolsSink clone address (client/test/pool.test.ts).
contract SinkVectorTest is Test {
    function test_cloneAddressVector() public pure {
        address impl = 0x1111111111111111111111111111111111111111;
        address sink = 0x2222222222222222222222222222222222222222;
        address ep = 0x6818809EefCe719E480a7526D76bD3e561526b46;
        uint256 pre = 0x1234;
        address recovery = 0x3333333333333333333333333333333333333333;
        bytes memory params = abi.encode(pre, recovery);
        address got = LibClone.predictDeterministicAddress(
            impl, abi.encodePacked(sink, ep, pre, recovery), keccak256(params), sink
        );
        assertEq(got, VECTOR);
    }

    address constant VECTOR = 0xb5eD2772eCBE8224d5c33529eCE438F26C7A765b;
}
