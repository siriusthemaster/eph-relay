// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {WithdrawalNegativesTest} from "./WithdrawalNegatives.t.sol";
import {PlainToken} from "./mocks/Mocks.sol";

// Where Base.setUp deploys the registry (nonce derived) in the unchanged order; checked by testDefaultRegistry.
address constant REGISTRY_DEFAULT_ORDER = 0x1d1499e622D69689cdf9004d05Ec547d650Ff211;

/// @notice Order independence of the negative corpus pins (C-029). Each contract below inherits every test of
///         WithdrawalNegativesTest, including the CORPUS_HASH and DIGESTS_HASH pins, and only changes what happens
///         before Base.setUp runs. If any fixture address, the time or the chain id still came from the deployment
///         order, a pin or an exact revert would break here.
/// @dev testOrderShifted proves each variant really moved the nonce derived
///      addresses, so a pass is not a pass by accident.
abstract contract ShiftedOrder is WithdrawalNegativesTest {
    function before() internal virtual;

    function setUp() public override {
        before();
        super.setUp();
    }

    function testOrderShifted() public view {
        assertTrue(address(registry) != REGISTRY_DEFAULT_ORDER, "deployment order did not move");
    }
}

/// @dev Three extra deployments before Base: every later nonce derived address shifts by three.
contract WithdrawalNegativesExtraDeploysTest is ShiftedOrder {
    function before() internal override {
        new PlainToken();
        new PlainToken();
        new PlainToken();
    }
}

/// @dev A far jump of the deployer nonce instead of a few extra deployments.
contract WithdrawalNegativesNonceJumpTest is ShiftedOrder {
    function before() internal override {
        vm.setNonce(address(this), 10_000);
    }
}

/// @dev Other time and chain id before Base, plus one extra deployment: setUp must still fix both.
contract WithdrawalNegativesOtherEnvTest is ShiftedOrder {
    function before() internal override {
        vm.chainId(1);
        vm.warp(2_000_000_000);
        new PlainToken();
    }
}

/// @dev Keeps REGISTRY_DEFAULT_ORDER honest: in the unchanged order Base puts the registry there. If Base.setUp
///      changes, this fails with the new address to copy into the constant.
contract WithdrawalNegativesDefaultOrderTest is WithdrawalNegativesTest {
    function testDefaultRegistry() public view {
        assertEq(address(registry), REGISTRY_DEFAULT_ORDER, "default order moved: update REGISTRY_DEFAULT_ORDER");
    }
}
