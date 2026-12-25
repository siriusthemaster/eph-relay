// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IStealthSink} from "../../src/sinks/IStealthSink.sol";
import {StealthForwarder} from "../../src/StealthForwarder.sol";

/// @dev A sink that is not bound to anything: it reports whatever address it was told to and, on settle, tries to
///      take tokens and to re-enter the forwarder. The three theft attempts are:
///        1. transferFrom(target, this, 1): pull from the reported address (the signed clone when it lies).
///        2. transferFrom(victim, this, 1): pull from an extra address, set to the stealth payer in the tests.
///        3. transfer(attacker, 1): move tokens the sink itself holds, in case anything was sent to it.
///      Any success sets stealOk. Used to show that the forwarder's only binding
///      is sinkAddress(sinkParams) == w.recipient, and that this binding is enough.
contract RogueSink is IStealthSink {
    address public target;
    address public token;
    address public victim;
    bool public reenter;
    StealthForwarder public fwd;
    bytes public reenterCall;
    uint256 public settleCalls;
    bool public stealOk;

    function set(address target_, address token_) external {
        target = target_;
        token = token_;
    }

    function setVictim(address victim_) external {
        victim = victim_;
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
        // Neither the clone nor the victim gave this contract an allowance, and nothing is ever paid to it, so all
        // three must fail. A low-level call that returns false or reverts counts as a failure.
        bool a = _try(abi.encodeWithSelector(0x23b872dd, target, address(this), 1));
        bool b = _try(abi.encodeWithSelector(0x23b872dd, victim, address(this), 1));
        bool c = _try(abi.encodeWithSelector(0xa9059cbb, address(0xBEEF), 1));
        stealOk = stealOk || a || b || c;
        if (reenter) {
            (bool ok, bytes memory ret) = address(fwd).call(reenterCall);
            if (!ok) {
                assembly {
                    revert(add(ret, 32), mload(ret))
                }
            }
        }
    }

    function _try(bytes memory data) private returns (bool) {
        (bool ok, bytes memory r) = token.call(data);
        return ok && (r.length == 0 || (r.length >= 32 && abi.decode(r, (bool))));
    }
}
