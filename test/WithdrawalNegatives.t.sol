// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Base} from "./Base.t.sol";
import {StealthForwarder, Sponsor} from "../src/StealthForwarder.sol";
import {RelayerParams} from "../src/RelayerParams.sol";
import {MockEPH} from "./mocks/Mocks.sol";

/// @notice Seeded negative corpus for the 10-word Withdrawal struct, after the header negative corpus approach in
///         pq-stark-prover (vectors/slh/header-negatives): one XOR mask into one ABI word per case, replayed on two
///         entry points. The corpus is derived from SEED only, so the same seed gives the same cases; CORPUS_HASH pins it.
/// @dev Withdrawal is a static struct, so it sits inline at calldata offset 4 for both hashWithdrawal and withdraw.
///      Case kinds per word i:
///        flip  XOR 1 << (r % bits), r = keccak256(abi.encode(SEED, i, 0)); stays inside the type width
///        dirty XOR 1 << (bits + r % (255 - bits)), r = keccak256(abi.encode(SEED, i, 1)); narrow types only
///        top   XOR 1 << 255; narrow types only
///      Path 1, hashWithdrawal: a flip must move the digest to the value an independent EIP-712 digest in this test
///      computes from the raw words; a dirty word must revert with empty data (calldata ABI validator).
///      Path 2, withdraw: exact revert data from a model of _withdraw's check order (below), or empty for dirty words.
///      client/test/negatives.test.ts replays the same seed against parseRelayRequest and withdrawalDigest (viem).
///      Pins do not depend on test/Base.t.sol: setUp puts the forwarder and the token at fixed addresses (deployCodeTo),
///      and fixes the time and chain id. Every other fixture address comes from a fixed key or makeAddr label. If a pin
///      breaks, the Withdrawal type, the domain or this file changed, not the deployment order; then run
///      `forge test --mt testPrintPins -vv` and copy the printed values here and into the client mirror.
contract WithdrawalNegativesTest is Base {
    bytes32 constant SEED = keccak256("eph-relay/withdrawal-negatives/v1");
    /// @dev keccak256 over 25 packed (uint8 word, uint256 mask) entries; the control has word 0xff and mask 0.
    bytes32 constant CORPUS_HASH = 0x0b4b3597a6ac2099ba315a1135f5a86d6c84623b5d1ea08b2659f1ef396f75f0;
    /// @dev keccak256 over the packed hashWithdrawal digests of the control and the 10 flip cases, in corpus order.
    bytes32 constant DIGESTS_HASH = 0x700040eef0a71e877dc47604f5e86a6898c09e5298743a92627a859bacfb25b7;

    uint8 constant CONTROL = 0xff;
    uint8 constant FLIP = 0;
    uint8 constant DIRTY = 1;
    uint8 constant TOP = 2;

    uint256 constant FEE = 500e18;

    /// @dev Fixed fixture addresses: the low 20 bytes of keccak256 of the labels below (checked in testFixedFixture).
    address constant FIXED_FWD = 0x3BA1984f7B16e501DaF594E916d62F294c37f287; // "eph-relay/withdrawal-negatives/forwarder"
    address constant FIXED_TOKEN = 0x5f1D68aDDeed5b20eAbd3b1542B936632e0189bd; // "eph-relay/withdrawal-negatives/token"
    uint256 constant FIXED_NOW = 1_765_000_000;
    uint256 constant FIXED_CHAIN = 31337;

    /// @dev Base deploys a wired forwarder and token at nonce-derived addresses. This suite only needs the no-sponsor
    ///      withdraw path, which reads neither registry nor tank, so it runs on its own forwarder (same params and
    ///      Permit2) and token at fixed addresses. Base's instances stay deployed and unused here.
    function setUp() public virtual override {
        super.setUp();
        vm.warp(FIXED_NOW);
        vm.chainId(FIXED_CHAIN);
        deployCodeTo("StealthForwarder.sol:StealthForwarder", abi.encode(params, permit2), FIXED_FWD);
        deployCodeTo("Mocks.sol:MockEPH", abi.encode(launcher), FIXED_TOKEN);
        fwd = StealthForwarder(FIXED_FWD);
        eph = MockEPH(FIXED_TOKEN);
        vm.startPrank(launcher);
        eph.openTrading();
        eph.transfer(stealth, 50_000e18);
        vm.stopPrank();
    }

    struct Case {
        uint8 kind;
        uint8 word;
        uint256 mask;
    }

    /// @dev Value width of each Withdrawal word in ABI order: address 160, uint256 256, uint64 64.
    function bitsOf(uint256 i) internal pure returns (uint256) {
        return [uint256(160), 160, 256, 160, 256, 256, 64, 64, 160, 64][i];
    }

    function generate(bytes32 seed) internal pure returns (Case[] memory cs) {
        cs = new Case[](25);
        cs[0] = Case(CONTROL, CONTROL, 0);
        uint256 n = 1;
        for (uint256 i; i < 10; ++i) {
            uint256 r = uint256(keccak256(abi.encode(seed, i, 0)));
            cs[n++] = Case(FLIP, uint8(i), 1 << (r % bitsOf(i)));
        }
        for (uint256 i; i < 10; ++i) {
            uint256 bits = bitsOf(i);
            if (bits == 256) continue;
            uint256 r = uint256(keccak256(abi.encode(seed, i, 1)));
            cs[n++] = Case(DIRTY, uint8(i), 1 << (bits + r % (255 - bits)));
            cs[n++] = Case(TOP, uint8(i), 1 << 255);
        }
        require(n == 25, "count");
    }

    function corpusHash(Case[] memory cs) internal pure returns (bytes32) {
        bytes memory packed;
        for (uint256 i; i < cs.length; ++i) {
            packed = bytes.concat(packed, abi.encodePacked(cs[i].word, cs[i].mask));
        }
        return keccak256(packed);
    }

    // ------------------------------------------------------------ fixture

    function base() internal view returns (StealthForwarder.Withdrawal memory w) {
        w = StealthForwarder.Withdrawal({
            stealth: stealth,
            token: address(eph),
            amount: 50_000e18,
            recipient: recipient,
            maxFee: FEE,
            nonce: 7,
            notBefore: uint64(_now() - 1 hours),
            deadline: uint64(_now() + 1 days),
            exclusiveRelayer: relayer,
            exclusiveUntil: uint64(_now() + 1 hours)
        });
    }

    function words(StealthForwarder.Withdrawal memory w) internal pure returns (uint256[10] memory v) {
        v = [
            uint256(uint160(w.stealth)),
            uint256(uint160(w.token)),
            w.amount,
            uint256(uint160(w.recipient)),
            w.maxFee,
            w.nonce,
            w.notBefore,
            w.deadline,
            uint256(uint160(w.exclusiveRelayer)),
            w.exclusiveUntil
        ];
    }

    function xorWord(bytes memory data, uint8 word, uint256 mask) internal pure {
        if (word == CONTROL) return;
        uint256 at = 32 + 4 + 32 * uint256(word);
        assembly ("memory-safe") {
            let p := add(data, at)
            mstore(p, xor(mload(p), mask))
        }
    }

    /// @dev Independent EIP-712 digest from raw words and literal type strings, not from the contract's constants.
    function digestOf(uint256[10] memory v) internal view returns (bytes32) {
        bytes32 domain = keccak256(
            abi.encode(
                keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"),
                keccak256("ephemeral StealthForwarder"),
                keccak256("1"),
                block.chainid,
                address(fwd)
            )
        );
        bytes32 typeHash = keccak256(
            "Withdrawal(address stealth,address token,uint256 amount,address recipient,uint256 maxFee,uint256 nonce,uint64 notBefore,uint64 deadline,address exclusiveRelayer,uint64 exclusiveUntil)"
        );
        return keccak256(abi.encodePacked("\x19\x01", domain, keccak256(abi.encode(typeHash, v))));
    }

    /// @dev Model of StealthForwarder._withdraw for a mutated in-width struct, relayer `relayer`, fee FEE, no sponsor,
    ///      signature by the stealth key over the unmutated base. Order: notBefore, deadline, exclusivity, fee (the
    ///      checked product amount * MAX_FEE_BPS panics on overflow), then the signer.
    function expectedWithdraw(uint256[10] memory v, bool control) internal view returns (bytes memory) {
        uint256 t = _now();
        if (t < v[6]) return abi.encodeWithSelector(StealthForwarder.NotYet.selector);
        if (t > v[7]) return abi.encodeWithSelector(StealthForwarder.Expired.selector);
        if (v[8] != 0 && t < v[9] && address(uint160(v[8])) != relayer) {
            return abi.encodeWithSelector(StealthForwarder.Exclusive.selector);
        }
        if (FEE > v[4]) return abi.encodeWithSelector(StealthForwarder.FeeTooHigh.selector);
        uint256 bps = 300; // RelayerParams default MAX_FEE_BPS, asserted in testShape
        if (v[2] > type(uint256).max / bps) return abi.encodeWithSignature("Panic(uint256)", uint256(0x11));
        if (FEE * 10_000 > v[2] * bps) return abi.encodeWithSelector(StealthForwarder.FeeTooHigh.selector);
        if (control) return "";
        return abi.encodeWithSelector(StealthForwarder.BadSigner.selector);
    }

    // ------------------------------------------------------------ tests

    function testGeneratorDeterministic() public pure {
        Case[] memory a = generate(SEED);
        Case[] memory b = generate(SEED);
        assertEq(corpusHash(a), corpusHash(b));
        assertEq(corpusHash(a), CORPUS_HASH, "corpus pin");
        assertTrue(corpusHash(generate(keccak256("other seed"))) != CORPUS_HASH, "seed matters");
        for (uint256 i = 1; i < a.length; ++i) {
            uint256 bits = bitsOf(a[i].word);
            assertTrue(a[i].mask != 0 && a[i].mask & (a[i].mask - 1) == 0, "one bit");
            if (a[i].kind == FLIP) assertLt(a[i].mask, bits == 256 ? type(uint256).max : 1 << bits);
            else assertGe(a[i].mask, 1 << bits);
        }
    }

    function testFixedFixture() public view {
        assertEq(FIXED_FWD, address(uint160(uint256(keccak256("eph-relay/withdrawal-negatives/forwarder")))));
        assertEq(FIXED_TOKEN, address(uint160(uint256(keccak256("eph-relay/withdrawal-negatives/token")))));
        assertEq(address(fwd), FIXED_FWD);
        assertEq(address(eph), FIXED_TOKEN);
        assertEq(_now(), FIXED_NOW);
        assertEq(block.chainid, FIXED_CHAIN);
        assertEq(address(fwd.params()), address(params));
        assertEq(address(fwd.permit2()), permit2);
    }

    /// @dev Re-pin helper: prints the values for CORPUS_HASH and DIGESTS_HASH here and in client/test/negatives.test.ts.
    function testPrintPins() public {
        StealthForwarder.Withdrawal memory w = base();
        Case[] memory cs = generate(SEED);
        bytes memory digests;
        for (uint256 i; i < cs.length; ++i) {
            if (cs[i].kind != CONTROL && cs[i].kind != FLIP) continue;
            uint256[10] memory v = words(w);
            if (cs[i].kind == FLIP) v[cs[i].word] ^= cs[i].mask;
            digests = bytes.concat(digests, digestOf(v));
        }
        emit log_named_bytes32("CORPUS_HASH", corpusHash(cs));
        emit log_named_bytes32("DIGESTS_HASH", keccak256(digests));
    }

    function testShape() public {
        assertEq(params.get(RelayerParams.Param.MAX_FEE_BPS), 300);
        assertEq(block.chainid, 31337);
        StealthForwarder.Withdrawal memory w = base();
        bytes memory h = abi.encodeCall(fwd.hashWithdrawal, (w));
        bytes memory d = abi.encodeCall(fwd.withdraw, (w, "", _permitPull(w.amount), FEE, _noSponsor()));
        for (uint256 i; i < 10; ++i) {
            bytes32 a;
            bytes32 b;
            assembly ("memory-safe") {
                a := mload(add(h, add(36, mul(32, i))))
                b := mload(add(d, add(36, mul(32, i))))
            }
            assertEq(uint256(a), words(w)[i], "hashWithdrawal word");
            assertEq(uint256(b), words(w)[i], "withdraw word");
        }
        // Fixture values the client mirror test hardcodes.
        emit log_named_address("forwarder", address(fwd));
        emit log_named_address("stealth", w.stealth);
        emit log_named_address("token", w.token);
        emit log_named_address("recipient", w.recipient);
        emit log_named_address("relayer", w.exclusiveRelayer);
        emit log_named_uint("now", _now());
    }

    /// @dev Reaches the checked product w.amount * MAX_FEE_BPS in _withdraw (fee * 10_000 is 5e24 and cannot overflow).
    ///      The seeded corpus never sets a high amount bit, so this replays the amount word at the boundary: at
    ///      floor(max / bps) the fee check passes and the signer check rejects (BadSigner); one above it, and at bit 255
    ///      and at max, the call reverts with Panic(0x11) and leaves no state. The boundary pair pins the panic to that
    ///      product. hashWithdrawal accepts every one of these words, so the panic is not an ABI decoding revert.
    function testAmountOverflowBranch() public {
        StealthForwarder.Withdrawal memory w = base();
        bytes memory sig = _signW(w);
        StealthForwarder.Pull memory p = _permitPull(w.amount);
        Sponsor memory none = _noSponsor();
        uint256 bps = params.get(RelayerParams.Param.MAX_FEE_BPS);
        uint256 edge = type(uint256).max / bps;
        uint256[4] memory amounts = [edge, edge + 1, uint256(1) << 255, type(uint256).max];
        bytes memory panic11 = abi.encodeWithSignature("Panic(uint256)", uint256(0x11));
        uint256 panics;
        for (uint256 i; i < amounts.length; ++i) {
            uint256 mask = w.amount ^ amounts[i];
            uint256[10] memory v = words(w);
            v[2] = amounts[i];

            bytes memory hData = abi.encodeCall(fwd.hashWithdrawal, (w));
            xorWord(hData, 2, mask);
            (bool hOk, bytes memory hRet) = address(fwd).staticcall(hData);
            assertTrue(hOk, "hashWithdrawal reverted");
            assertEq(abi.decode(hRet, (bytes32)), digestOf(v), "independent digest");

            bytes memory wData = abi.encodeCall(fwd.withdraw, (w, sig, p, FEE, none));
            xorWord(wData, 2, mask);
            vm.prank(relayer);
            (bool ok, bytes memory ret) = address(fwd).call(wData);
            assertFalse(ok, "overflow withdraw succeeded");
            assertEq(ret, expectedWithdraw(v, false), "model");
            if (i == 0) {
                assertEq(ret, abi.encodeWithSelector(StealthForwarder.BadSigner.selector), "edge passes the fee check");
            } else {
                assertEq(ret, panic11, "Panic(0x11)");
                ++panics;
            }
            assertEq(fwd.executedAt(digestOf(v)), 0);
        }
        assertEq(eph.balanceOf(stealth), 50_000e18);
        assertEq(eph.balanceOf(recipient), 0);
        assertEq(panics, 3);
        emit log_named_uint("overflow edge amount", edge);
        emit log_named_uint("overflow panics", panics);
    }

    function testCorpus() public {
        Case[] memory cs = generate(SEED);
        StealthForwarder.Withdrawal memory w = base();
        uint256[10] memory v0 = words(w);
        bytes32 d0 = fwd.hashWithdrawal(w);
        assertEq(d0, digestOf(v0), "base digest");
        bytes memory sig = _signW(w);
        StealthForwarder.Pull memory p = _permitPull(w.amount);
        Sponsor memory none = _noSponsor();

        bytes memory digests;
        uint256[4] memory seen; // flip, dirty, top, control
        uint256 panics;
        for (uint256 i; i < cs.length; ++i) {
            Case memory c = cs[i];
            bool control = c.kind == CONTROL;
            bool inWidth = control || c.kind == FLIP;

            // Path 1: hashWithdrawal.
            bytes memory hData = abi.encodeCall(fwd.hashWithdrawal, (w));
            xorWord(hData, c.word, c.mask);
            (bool hOk, bytes memory hRet) = address(fwd).staticcall(hData);
            uint256[10] memory v = words(w); // fresh copy, memory arrays are references
            if (!control) v[c.word] ^= c.mask;
            if (inWidth) {
                assertTrue(hOk, "hashWithdrawal reverted");
                bytes32 dg = abi.decode(hRet, (bytes32));
                assertEq(dg, digestOf(v), "independent digest");
                assertEq(control, dg == d0, "digest moved");
                digests = bytes.concat(digests, dg);
            } else {
                assertFalse(hOk, "dirty word accepted by hashWithdrawal");
                assertEq(hRet.length, 0, "hashWithdrawal revert data");
            }

            // Path 2: withdraw, same mutation, exact revert data.
            bytes memory wData = abi.encodeCall(fwd.withdraw, (w, sig, p, FEE, none));
            xorWord(wData, c.word, c.mask);
            vm.prank(relayer);
            (bool ok, bytes memory ret) = address(fwd).call(wData);
            if (control) {
                assertTrue(ok, "control withdraw");
                assertEq(abi.decode(ret, (bytes32)), d0);
                assertEq(eph.balanceOf(recipient), w.amount - FEE);
                ++seen[3];
                continue;
            }
            assertFalse(ok, "mutated withdraw succeeded");
            bytes memory want = inWidth ? expectedWithdraw(v, false) : bytes("");
            assertEq(ret, want, "withdraw revert data");
            if (ret.length == 36 && bytes4(ret) == bytes4(keccak256("Panic(uint256)"))) ++panics;
            ++seen[c.kind];
        }
        assertEq(seen[0], 10);
        assertEq(seen[1], 7);
        assertEq(seen[2], 7);
        assertEq(seen[3], 1);
        assertEq(keccak256(digests), DIGESTS_HASH, "digest pin");
        emit log_named_uint("cases", cs.length);
        emit log_named_uint("entry point runs", 2 * cs.length);
        emit log_named_uint("overflow panics", panics);
    }
}
