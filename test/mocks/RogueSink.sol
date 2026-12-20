// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IStealthSink} from "../../src/sinks/IStealthSink.sol";
import {StealthForwarder} from "../../src/StealthForwarder.sol";

/// @dev A sink that is not bound to anything: it reports whatever address it was told to and, on settle, tries to
///      take what sits at that address and to re-enter the forwarder. Used to show that the forwarder's only binding
///      is sinkAddress(sinkParams) == w.recipient, and that this binding is enough.
contract RogueSink is IStealthSink {
    address public target;
    address public token;
    bool public reenter;
    StealthForwarder public fwd;
    bytes public reenterCall;
    uint256 public settleCalls;
    bool public stealOk;

    function set(address target_, address token_) external {
        target = target_;
        token = token_;
    }

    function arm(StealthForwarder fwd_, bytes calldata call_) external {
        fwd = fwd_;
        reenterCall = call_;
        reenter = true;
    }

    function sinkAddress(bytes calldata) external view returns (address) {
        return target;
    }

    function settle(bytes calldata, address[] calldata) external {
        settleCalls++;
        // No allowance from the clone or the stealth address exists for this contract, so both must fail.
        (bool a,) = token.call(abi.encodeWithSelector(0x23b872dd, target, address(this), 1));
        (bool b,) = token.call(abi.encodeWithSelector(0xa9059cbb, address(this), 1));
        stealOk = a || b;
        if (reenter) {
            (bool ok, bytes memory ret) = address(fwd).call(reenterCall);
            if (!ok) {
                assembly {
                    revert(add(ret, 32), mload(ret))
                }
            }
        }
    }
}
