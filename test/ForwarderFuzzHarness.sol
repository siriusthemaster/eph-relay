// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Base} from "./Base.t.sol";
import {RelayerParams} from "../src/RelayerParams.sol";
import {StealthForwarder, Sponsor} from "../src/StealthForwarder.sol";

/// @notice Runs two withdrawals from one transaction (one external call into this helper).
contract TwoInOneTx {
    function run(
        StealthForwarder f,
        StealthForwarder.Withdrawal calldata a,
        bytes calldata sa,
        StealthForwarder.Withdrawal calldata b,
        bytes calldata sb,
        StealthForwarder.Pull calldata p
    ) external {
        Sponsor memory none;
        f.withdraw(a, sa, p, 0, none);
        f.withdraw(b, sb, p, 0, none);
    }
}

/// @notice Shared harness for the StealthForwarder fuzz and boundary suites. Every suite uses the EIP-7702 delegate
///         pull, so no per-test permit signature is needed and only the forwarder's own rules decide whether a call
///         goes through. `isolate = true` in foundry.toml makes every top-level call its own transaction, so the
///         transient once-per-tx flag resets between calls.
abstract contract ForwarderFuzzHarness is Base {
    uint256 constant N_FIELDS = 10;
    /// @dev secp256k1 group order and the low-s bound ECDSA.recoverRaw enforces.
    uint256 constant SECP_N = 0xfffffffffffffffffffffffffffffffebaaedce6af48a03bbfd25e8cd0364141;
    uint256 constant HALF_N = 0x7fffffffffffffffffffffffffffffff5d576e7357a4501ddfe92f46681b20a0;
    bytes32 constant DOMAIN_TYPEHASH =
        keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)");

    function setUp() public virtual override {
        super.setUp();
        vm.signAndAttachDelegation(address(delegate), stealthPk);
    }

    function _bps() internal view returns (uint256) {
        return params.get(RelayerParams.Param.MAX_FEE_BPS);
    }

    /// @dev Sets MAX_FEE_BPS through the real governance timelock. Moves time forward by the timelock delay.
    function _setMaxFeeBps(uint256 bps) internal {
        vm.prank(gov);
        bytes32 id =
            params.queue(RelayerParams.Kind.SET_PARAM, uint8(RelayerParams.Param.MAX_FEE_BPS), address(0), bps, bytes32(0));
        _skip(2 days);
        params.execute(id);
        assertEq(_bps(), bps);
    }

    /// @dev Low-level withdraw with the delegate pull and no sponsor. Never reverts the test itself.
    function _call(address by, StealthForwarder.Withdrawal memory w, bytes memory sig, uint256 fee)
        internal
        returns (bool ok, bytes memory ret)
    {
        vm.prank(by);
        (ok, ret) = address(fwd).call(abi.encodeCall(fwd.withdraw, (w, sig, _delegatePull(), fee, _noSponsor())));
    }

    function _selector(bytes memory ret) internal pure returns (bytes4 sel) {
        if (ret.length < 4) return bytes4(0);
        assembly {
            sel := mload(add(ret, 32))
        }
    }

    /// @dev True when ret is exactly Panic(code).
    function _isPanic(bytes memory ret, uint256 code) internal pure returns (bool) {
        return keccak256(ret) == keccak256(abi.encodeWithSignature("Panic(uint256)", code));
    }

    /// @dev Asserts the withdrawal left no trace: no execution record and no token moved out of the stealth address.
    function _assertNoExecution(StealthForwarder.Withdrawal memory w, uint256 stealthBalBefore) internal view {
        (uint64 at, address by) = fwd.executions(fwd.hashWithdrawal(w));
        assertEq(at, 0, "no execution record");
        assertEq(by, address(0), "no executor recorded");
        (bool ok, bytes memory ret) = w.token.staticcall(abi.encodeWithSignature("balanceOf(address)", w.stealth));
        if (ok && ret.length == 32) assertEq(abi.decode(ret, (uint256)), stealthBalBefore, "stealth balance unchanged");
    }

    function _structHash(StealthForwarder.Withdrawal memory w) internal view returns (bytes32) {
        return keccak256(
            abi.encode(
                fwd.WITHDRAWAL_TYPEHASH(),
                w.stealth,
                w.token,
                w.amount,
                w.recipient,
                w.maxFee,
                w.nonce,
                w.notBefore,
                w.deadline,
                w.exclusiveRelayer,
                w.exclusiveUntil
            )
        );
    }

    /// @dev The EIP-712 digest of w under an arbitrary domain, computed independently of the forwarder.
    function _digestUnder(
        StealthForwarder.Withdrawal memory w,
        string memory name,
        string memory version,
        uint256 chainId,
        address verifyingContract
    ) internal view returns (bytes32) {
        bytes32 domain = keccak256(
            abi.encode(DOMAIN_TYPEHASH, keccak256(bytes(name)), keccak256(bytes(version)), chainId, verifyingContract)
        );
        return keccak256(abi.encodePacked("\x19\x01", domain, _structHash(w)));
    }

    /// @dev Returns w with exactly one field changed to a different value (XOR with a non-zero delta).
    function _flip(StealthForwarder.Withdrawal memory w, uint256 field, uint256 seed)
        internal
        pure
        returns (StealthForwarder.Withdrawal memory m)
    {
        m = StealthForwarder.Withdrawal(
            w.stealth,
            w.token,
            w.amount,
            w.recipient,
            w.maxFee,
            w.nonce,
            w.notBefore,
            w.deadline,
            w.exclusiveRelayer,
            w.exclusiveUntil
        );
        uint256 d = seed == 0 ? 1 : seed;
        uint160 da = uint160(d) == 0 ? 1 : uint160(d);
        uint64 d64 = uint64(d) == 0 ? 1 : uint64(d);
        field = field % N_FIELDS;
        if (field == 0) m.stealth = address(uint160(w.stealth) ^ da);
        else if (field == 1) m.token = address(uint160(w.token) ^ da);
        else if (field == 2) m.amount = w.amount ^ d;
        else if (field == 3) m.recipient = address(uint160(w.recipient) ^ da);
        else if (field == 4) m.maxFee = w.maxFee ^ d;
        else if (field == 5) m.nonce = w.nonce ^ d;
        else if (field == 6) m.notBefore = w.notBefore ^ d64;
        else if (field == 7) m.deadline = w.deadline ^ d64;
        else if (field == 8) m.exclusiveRelayer = address(uint160(w.exclusiveRelayer) ^ da);
        else m.exclusiveUntil = w.exclusiveUntil ^ d64;
    }
}
