// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Base} from "./Base.t.sol";
import {VmSafe} from "forge-std/Vm.sol";
import {RelayerParams} from "../src/RelayerParams.sol";
import {RelayerRegistry} from "../src/RelayerRegistry.sol";
import {StealthForwarder, Sponsor, IRegistryView, IGasTank} from "../src/StealthForwarder.sol";
import {StealthDelegate} from "../src/StealthDelegate.sol";
import {GasTank, ITwap} from "../src/GasTank.sol";
import {ECDSA} from "../src/lib/ECDSA.sol";
import {ISignatureTransfer} from "../src/interfaces/IExternal.sol";

/// @notice Forge cannot override the ecrecover precompile (vm.etch refuses precompile addresses), so this harness
///         emulates EIP-8151 at the single point where the forwarder verifies the stealth signature:
///         real recovery, then the code-check fee (3,100 gas cold, 200 gas warm on top of today's 3,000), then the
///         rejection of any recovered account whose raw code is not empty or exactly 0xef0100 plus 20 bytes.
///         Production code goes through the very same _recoverStealth hook with the real precompile.
contract Eip8151Forwarder is StealthForwarder {
    uint256 public immutable codeCheckGas; // EIP-8151 cold: 3,000 account access plus the 100 code-query fee

    constructor(RelayerParams p, ISignatureTransfer p2, uint256 codeCheckGas_) StealthForwarder(p, p2) {
        codeCheckGas = codeCheckGas_;
    }

    /// @dev The test EVM (revm) refuses to store the 0xef0101 prefix, so tests can overlay raw code for an address.
    mapping(address => bytes) public fakeCode;

    function setFakeCode(address a, bytes calldata c) external {
        fakeCode[a] = c;
    }

    function _rawCode(address a) internal view override returns (bytes memory) {
        bytes memory f = fakeCode[a];
        return f.length != 0 ? f : a.code;
    }

    function isRestricted(address a) external view returns (bool) {
        return _isRestrictedCode(a);
    }

    function _recoverStealth(bytes32 digest, bytes calldata sig) internal view override returns (address r) {
        r = ECDSA.recoverRaw(digest, sig);
        if (r == address(0)) return r;
        uint256 start = gasleft();
        while (start - gasleft() < codeCheckGas) {} // burn the code-check fee
        if (_isRestrictedCode(r)) return address(0); // restricted: the precompile returns empty output
    }
}

contract Eip8151Test is Base {
    Eip8151Forwarder h;

    function _deployStack(bool harness, uint256 checkGas) internal {
        params = new RelayerParams(gov, bountyPool, 2 days, 30 days, false);
        if (harness) {
            h = new Eip8151Forwarder(params, ISignatureTransfer(permit2), checkGas);
            fwd = h;
        } else {
            fwd = new StealthForwarder(params, ISignatureTransfer(permit2));
        }
        registry = new RelayerRegistry(address(eph), params, fwd);
        tank = new GasTank(address(eph), params, address(fwd), ITwap(address(oracle)));
        fwd.wire(IRegistryView(address(registry)), IGasTank(address(tank)));
        params.wire(address(registry));
        params.wireTank(address(tank));
        delegate = new StealthDelegate(address(fwd));
        _register(relayer);
        _goLiveEth();
        vm.txGasPrice(10 gwei);
    }

    function setUp() public override {
        super.setUp();
        _deployStack(true, 3100);
    }

    function _plain(uint256 amount) internal view returns (StealthForwarder.Withdrawal memory w, bytes memory sig, bytes32 d) {
        w = _w(address(plain), amount, 0);
        sig = _signW(w);
        d = fwd.hashWithdrawal(w);
    }

    // ------------------------------------------------------------ the class check itself

    function test_codeClass_table() public {
        address a = makeAddr("subject");
        assertFalse(h.isRestricted(a), "empty code is allowed");
        vm.etch(a, abi.encodePacked(hex"ef0100", address(delegate)));
        assertFalse(h.isRestricted(a), "0xef0100 + 20 bytes (ECDSA enabled delegation) is allowed");
        h.setFakeCode(a, abi.encodePacked(hex"ef0101", address(delegate)));
        assertTrue(h.isRestricted(a), "0xef0101 + 20 bytes (ECDSA disabled, EIP-7851) is restricted");
        h.setFakeCode(a, abi.encodePacked(hex"ef0200", address(delegate)));
        assertTrue(h.isRestricted(a), "other 23 byte prefix is restricted");
        h.setFakeCode(a, abi.encodePacked(hex"ef0100", bytes19(0)));
        assertTrue(h.isRestricted(a), "22 bytes is restricted");
        h.setFakeCode(a, abi.encodePacked(hex"ef0100", address(delegate), hex"00"));
        assertTrue(h.isRestricted(a), "24 bytes is restricted");
        h.setFakeCode(a, hex"6000");
        assertTrue(h.isRestricted(a), "ordinary contract code is restricted");
    }

    // ------------------------------------------------------------ what the relay does for each class of stealth account

    function test_emptyCode_permitModeStillWorks() public {
        StealthForwarder.Withdrawal memory w = _w(address(eph), 1_000e18, 0);
        vm.prank(relayer);
        fwd.withdraw(w, _signW(w), _permitPull(w.amount), 0, _noSponsor());
        assertEq(eph.balanceOf(recipient), 1_000e18);
    }

    function test_ecdsaEnabledDelegation_delegateModeStillWorks() public {
        vm.etch(stealth, abi.encodePacked(hex"ef0100", address(delegate)));
        (StealthForwarder.Withdrawal memory w, bytes memory sig,) = _plain(100e6);
        vm.prank(relayer);
        fwd.withdraw(w, sig, _delegatePull(), 0, _noSponsor());
        assertEq(plain.balanceOf(recipient), 100e6);
    }

    function test_ecdsaDisabledDelegation_revertsWithClearError() public {
        h.setFakeCode(stealth, abi.encodePacked(hex"ef0101", address(delegate)));
        (StealthForwarder.Withdrawal memory w, bytes memory sig,) = _plain(100e6);
        StealthForwarder.Pull memory p = _delegatePull();
        vm.prank(relayer);
        vm.expectRevert(abi.encodeWithSelector(StealthForwarder.SignerCodeRestricted.selector, stealth));
        fwd.withdraw(w, sig, p, 0, _noSponsor());
        assertEq(plain.balanceOf(recipient), 0);
    }

    function test_contractCode_revertsWithClearError_inEveryMode() public {
        vm.etch(stealth, hex"6000");
        StealthForwarder.Withdrawal memory w = _w(address(eph), 1e18, 0);
        bytes memory sig = _signW(w);
        StealthForwarder.Pull memory pPermit = _permitPull(w.amount);
        StealthForwarder.Pull memory pDelegate = _delegatePull();
        StealthForwarder.Pull memory pPermit2 = _permit2Pull(address(eph), w.amount, 0, 1);
        Sponsor memory none = _noSponsor();
        bytes memory err = abi.encodeWithSelector(StealthForwarder.SignerCodeRestricted.selector, stealth);
        vm.startPrank(relayer);
        vm.expectRevert(err);
        fwd.withdraw(w, sig, pPermit, 0, none);
        vm.expectRevert(err);
        fwd.withdraw(w, sig, pDelegate, 0, none);
        vm.expectRevert(err);
        fwd.withdraw(w, sig, pPermit2, 0, none);
        vm.stopPrank();
    }

    function test_wrongKey_stillBadSigner_notClassError() public {
        StealthForwarder.Withdrawal memory w = _w(address(eph), 1e18, 0);
        bytes memory sig = _sign(0xBAD, fwd.hashWithdrawal(w)); // a different key, empty-code recovered account
        StealthForwarder.Pull memory p = _permitPull(w.amount);
        Sponsor memory none = _noSponsor();
        vm.prank(relayer);
        vm.expectRevert(StealthForwarder.BadSigner.selector);
        fwd.withdraw(w, sig, p, 0, none);
    }

    function test_malformedSignature_stillBadSignature() public {
        StealthForwarder.Withdrawal memory w = _w(address(eph), 1e18, 0);
        StealthForwarder.Pull memory p = _permitPull(w.amount);
        Sponsor memory none = _noSponsor();
        vm.prank(relayer);
        vm.expectRevert(ECDSA.BadSignature.selector);
        fwd.withdraw(w, hex"1234", p, 0, none);
    }

    // ------------------------------------------------------------ gas: nothing is hardcoded, metering follows real cost

    function test_sponsoredCharge_followsEcrecoverRepricing() public {
        uint256 snap = vm.snapshotState();
        // Baseline: same harness, code-check fee set to zero (today's precompile price), so the harness's own
        // bookkeeping reads cancel out of the comparison.
        _deployStack(true, 0);
        vm.prank(integrator);
        tank.depositEth{value: 1 ether}(integrator);
        vm.etch(stealth, abi.encodePacked(hex"ef0100", address(delegate)));
        (StealthForwarder.Withdrawal memory w, bytes memory sig, bytes32 d) = _plain(1_000e6);
        Sponsor memory sp = _sponsor(d, 0, 0.05 ether);
        vm.prank(relayer);
        fwd.withdraw(w, sig, _delegatePull(), 0, sp);
        uint256 baseline = tank.owedEth(relayer);
        vm.revertToState(snap);

        // Same withdrawal with the EIP-8151 code-check fee (3,100 gas cold) on the signature check.
        _deployStack(true, 3100);
        vm.prank(integrator);
        tank.depositEth{value: 1 ether}(integrator);
        vm.etch(stealth, abi.encodePacked(hex"ef0100", address(delegate)));
        (w, sig, d) = _plain(1_000e6);
        sp = _sponsor(d, 0, 0.05 ether);
        vm.prank(relayer);
        fwd.withdraw(w, sig, _delegatePull(), 0, sp);
        uint256 repriced = tank.owedEth(relayer);

        uint256 extraGas = (repriced - baseline) / 10 gwei;
        emit log_named_uint("extra gas charged to the sponsor after repricing", extraGas);
        assertGe(extraGas, 3_100, "metering must absorb the higher ecrecover cost");
        assertLe(extraGas, 3_300, "and not much more");
    }

    function test_withdraw_doesNotDependOnAFixedGasAllowance() public {
        // Even with a precompile twice as expensive as EIP-8151's cold price the withdrawal goes through
        // when the caller gives enough gas: no stipend is baked into the contract.
        _deployStack(true, 12_000);
        StealthForwarder.Withdrawal memory w = _w(address(eph), 1e18, 0);
        bytes memory sig = _signW(w);
        StealthForwarder.Pull memory p = _permitPull(w.amount);
        vm.prank(relayer);
        fwd.withdraw{gas: 600_000}(w, sig, p, 0, _noSponsor());
        assertEq(eph.balanceOf(recipient), 1e18);
    }

    /// @dev Static guard: no gas amount may be written into any call in src/ (call options, literal gas in assembly).
    function test_source_hasNoHardcodedGas() public {
        // vm.readDir returns absolute paths, so the gas of this scan depends on where the repo is checked out.
        // Not metered, so its .gas-snapshot entry is the same on every machine.
        vm.pauseGasMetering();
        _scan("src");
    }

    function _scan(string memory dir) internal view {
        VmSafe.DirEntry[] memory es = vm.readDir(dir);
        for (uint256 i = 0; i < es.length; i++) {
            if (es[i].isDir) {
                _scan(es[i].path);
                continue;
            }
            string memory src = vm.readFile(es[i].path);
            assertFalse(_has(src, "{gas:"), string.concat("call option gas in ", es[i].path));
            assertFalse(_has(src, "{ gas:"), string.concat("call option gas in ", es[i].path));
            assertFalse(_has(src, "staticcall(2"), string.concat("literal gas in staticcall ", es[i].path));
            assertFalse(_has(src, "staticcall(3"), string.concat("literal gas in staticcall ", es[i].path));
            assertFalse(_has(src, "call(2"), string.concat("literal gas in call ", es[i].path));
            assertFalse(_has(src, "call(3"), string.concat("literal gas in call ", es[i].path));
        }
    }

    function _has(string memory hay, string memory needle) internal pure returns (bool) {
        bytes memory h_ = bytes(hay);
        bytes memory n = bytes(needle);
        if (n.length > h_.length) return false;
        for (uint256 i = 0; i + n.length <= h_.length; i++) {
            bool ok = true;
            for (uint256 j = 0; j < n.length; j++) {
                if (h_[i + j] != n[j]) {
                    ok = false;
                    break;
                }
            }
            if (ok) return true;
        }
        return false;
    }
}
