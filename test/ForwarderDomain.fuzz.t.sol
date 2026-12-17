// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {ForwarderFuzzHarness} from "./ForwarderFuzzHarness.sol";
import {StealthForwarder} from "../src/StealthForwarder.sol";
import {ISignatureTransfer} from "../src/interfaces/IExternal.sol";

/// @notice Chain id and domain separation tests (C-078). Forwarder.fuzz.t.sol (testFuzz_chainAndContractBound) shows
///         that the digest changes with the chain id and the forwarder address. This file checks execution: a real
///         stealth signature made under another chain id, another verifying contract, another domain name or
///         version, or with no domain at all is rejected with BadSigner on this forwarder, with no state change, and
///         the same withdrawal signed for this domain still executes afterwards.
contract ForwarderDomainFuzzTest is ForwarderFuzzHarness {
    string constant NAME = "ephemeral StealthForwarder";
    string constant VERSION = "1";

    function _wn(uint256 nonce) internal view returns (StealthForwarder.Withdrawal memory w) {
        w = _w(address(plain), 100e6, 0);
        w.nonce = nonce;
    }

    function _rejectThenHonest(StealthForwarder.Withdrawal memory w, bytes32 foreignDigest) internal {
        assertTrue(foreignDigest != fwd.hashWithdrawal(w), "foreign digest differs");
        uint256 bal = plain.balanceOf(stealth);
        (bool ok, bytes memory ret) = _call(relayer, w, _sign(stealthPk, foreignDigest), 0);
        assertFalse(ok, "foreign signature rejected");
        assertEq(_selector(ret), StealthForwarder.BadSigner.selector);
        _assertNoExecution(w, bal);

        (ok,) = _call(relayer, w, _signW(w), 0);
        assertTrue(ok, "signature for this domain executes");
    }

    /// @notice The independent domain model matches the forwarder on this chain, so a mismatch below comes only from
    ///         the one domain field the test changes.
    /// forge-config: default.fuzz.runs = 1000
    function testFuzz_modelMatchesForwarder(uint256 nonce) public view {
        StealthForwarder.Withdrawal memory w = _wn(nonce);
        assertEq(_digestUnder(w, NAME, VERSION, block.chainid, address(fwd)), fwd.hashWithdrawal(w));
        assertEq(
            fwd.DOMAIN_SEPARATOR(),
            keccak256(abi.encode(DOMAIN_TYPEHASH, keccak256(bytes(NAME)), keccak256(bytes(VERSION)), block.chainid, address(fwd)))
        );
    }

    // ------------------------------------------------------------ another chain

    /// @notice Signed for any other chain id, rejected here.
    /// forge-config: default.fuzz.runs = 1000
    function testFuzz_otherChainId(uint256 nonce, uint256 otherChain) public {
        vm.assume(otherChain != block.chainid);
        StealthForwarder.Withdrawal memory w = _wn(nonce);
        _rejectThenHonest(w, _digestUnder(w, NAME, VERSION, otherChain, address(fwd)));
    }

    /// @notice After a chain id change (a fork), a signature made before the change is rejected on the new chain and
    ///         the domain separator is rebuilt for the new id.
    /// forge-config: default.fuzz.runs = 1000
    function testFuzz_forkReplay(uint256 nonce, uint64 newChain) public {
        vm.assume(newChain != block.chainid && newChain != 0);
        StealthForwarder.Withdrawal memory w = _wn(nonce);
        bytes32 oldDigest = fwd.hashWithdrawal(w);
        bytes32 oldSeparator = fwd.DOMAIN_SEPARATOR();
        vm.chainId(newChain);
        assertTrue(fwd.DOMAIN_SEPARATOR() != oldSeparator, "separator rebuilt");
        assertEq(fwd.DOMAIN_SEPARATOR(), keccak256(abi.encode(DOMAIN_TYPEHASH, keccak256(bytes(NAME)), keccak256(bytes(VERSION)), uint256(newChain), address(fwd))));
        _rejectThenHonest(w, oldDigest);
    }

    // ------------------------------------------------------------ another contract

    /// @notice Signed for any other verifying contract, rejected here.
    /// forge-config: default.fuzz.runs = 1000
    function testFuzz_otherVerifyingContract(uint256 nonce, address other) public {
        vm.assume(other != address(fwd));
        StealthForwarder.Withdrawal memory w = _wn(nonce);
        _rejectThenHonest(w, _digestUnder(w, NAME, VERSION, block.chainid, other));
    }

    /// @notice Two real forwarders on one chain (same params and Permit2): a signature for the second one is rejected
    ///         on the first, and the reverse.
    /// forge-config: default.fuzz.runs = 1000
    function testFuzz_secondForwarderSameChain(uint256 nonce) public {
        StealthForwarder other = new StealthForwarder(params, ISignatureTransfer(permit2));
        StealthForwarder.Withdrawal memory w = _wn(nonce);
        bytes32 otherDigest = other.hashWithdrawal(w);
        assertEq(otherDigest, _digestUnder(w, NAME, VERSION, block.chainid, address(other)));

        // A signature for `other` used on fwd.
        _rejectThenHonest(w, otherDigest);

        // A signature for fwd used on `other` (delegation pull: `other` is not the delegate's forwarder, so this also
        // shows the signature check runs first and rejects it).
        StealthForwarder.Withdrawal memory w2 = _wn(nonce ^ 1);
        vm.prank(relayer);
        (bool ok, bytes memory ret) = address(other).call(
            abi.encodeCall(other.withdraw, (w2, _signW(w2), _delegatePull(), 0, _noSponsor()))
        );
        assertFalse(ok);
        assertEq(_selector(ret), StealthForwarder.BadSigner.selector);
        assertEq(other.executedAt(other.hashWithdrawal(w2)), 0);
    }

    // ------------------------------------------------------------ another name, version, or no domain

    /// @notice Signed under another domain name or version, rejected here.
    /// forge-config: default.fuzz.runs = 1000
    function testFuzz_otherNameOrVersion(uint256 nonce, string memory s, bool changeName) public {
        string memory name = changeName ? s : NAME;
        string memory version = changeName ? VERSION : s;
        vm.assume(keccak256(bytes(changeName ? name : version)) != keccak256(bytes(changeName ? NAME : VERSION)));
        StealthForwarder.Withdrawal memory w = _wn(nonce);
        _rejectThenHonest(w, _digestUnder(w, name, version, block.chainid, address(fwd)));
    }

    /// @notice The bare struct hash (no EIP-712 prefix or domain) and an eth_sign style personal message over the
    ///         digest are both rejected.
    function test_noDomainOrPersonalSign() public {
        StealthForwarder.Withdrawal memory w = _wn(3);
        _rejectThenHonest(w, _structHash(w));
        StealthForwarder.Withdrawal memory w2 = _wn(4);
        bytes32 personal = keccak256(abi.encodePacked("\x19Ethereum Signed Message:\n32", fwd.hashWithdrawal(w2)));
        _rejectThenHonest(w2, personal);
    }

    /// @notice A signature under the right domain but a different type string (an extra field appended) is rejected.
    function test_otherTypehash() public {
        StealthForwarder.Withdrawal memory w = _wn(5);
        bytes32 otherType = keccak256(
            "Withdrawal(address stealth,address token,uint256 amount,address recipient,uint256 maxFee,uint256 nonce,uint64 notBefore,uint64 deadline,address exclusiveRelayer,uint64 exclusiveUntil,uint256 chainId)"
        );
        bytes32 sh = keccak256(
            abi.encode(
                otherType,
                w.stealth,
                w.token,
                w.amount,
                w.recipient,
                w.maxFee,
                w.nonce,
                w.notBefore,
                w.deadline,
                w.exclusiveRelayer,
                w.exclusiveUntil,
                block.chainid
            )
        );
        _rejectThenHonest(w, keccak256(abi.encodePacked("\x19\x01", fwd.DOMAIN_SEPARATOR(), sh)));
    }
}
