// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Base} from "./Base.t.sol";
import {RelayerParams} from "../src/RelayerParams.sol";
import {RelayerRegistry} from "../src/RelayerRegistry.sol";
import {StealthForwarder, IRegistryView, IGasTank} from "../src/StealthForwarder.sol";
import {StealthDelegate} from "../src/StealthDelegate.sol";
import {GasTank, ITwap} from "../src/GasTank.sol";
import {ECDSA} from "../src/lib/ECDSA.sol";
import {ISignatureTransfer} from "../src/interfaces/IExternal.sol";

/// @notice Spec-level model of EIP-7851 SETSELFDELEGATE (spec@2531ce09, opcode 0xA7 provisional, 9,500 gas).
///         No EVM used by forge implements 0xA7 or can store the 0xef0101 prefix, so this model applies the
///         EIP's rules to the raw-code overlay of the EIP-8151 harness. Every rule below cites the EIP text.
interface IFakeCode {
    function fakeCode(address a) external view returns (bytes memory);
    function setFakeCode(address a, bytes calldata c) external;
}

contract Eip7851Model {
    uint256 public constant SETSELFDELEGATE_GAS = 9_500;
    IFakeCode public immutable h;
    mapping(address => bytes) public pending;

    error ExceptionalHalt(string why);

    constructor(IFakeCode h_) {
        h = h_;
    }

    function rawCode(address a) public view returns (bytes memory c) {
        c = h.fakeCode(a);
        if (c.length == 0) c = a.code;
    }

    function _prefix(bytes memory c) internal pure returns (bytes3 p) {
        if (c.length == 23) p = bytes3(c[0]) | (bytes3(c[1]) >> 8) | (bytes3(c[2]) >> 16);
    }

    function isEcdsaDisabled(address a) public view returns (bool) {
        return _prefix(rawCode(a)) == hex"ef0101";
    }

    /// SETSELFDELEGATE executed by code running as `authority` (the current execution-context address).
    function setSelfDelegate(address authority, address delegate_, bool staticContext) external returns (bool) {
        bytes memory c = rawCode(authority);
        bytes3 p = _prefix(c);
        // "must cause an exceptional halt if ... executed in a static context"
        if (staticContext) revert ExceptionalHalt("static context");
        // "... code is not a 23-byte delegation indicator starting with 0xef0100 or 0xef0101"
        if (p != hex"ef0100" && p != hex"ef0101") revert ExceptionalHalt("not a delegation indicator");
        // "If delegate_address == address(0), push 0 and make no state change."
        if (delegate_ == address(0)) return false;
        // "record 0xef0101 || delegate_address as the pending delegation indicator"
        pending[authority] = abi.encodePacked(hex"ef0101", delegate_);
        return true;
    }

    /// "Pending delegation indicators are written when the top-level frame ends without reverting."
    function endOfTopLevelFrame(address authority, bool reverted) external {
        bytes memory p = pending[authority];
        delete pending[authority];
        if (!reverted && p.length != 0) h.setFakeCode(authority, p);
    }

    /// "An ECDSA-authenticated transaction whose recovered sender has code ... starting with 0xef0101 ... is invalid"
    function ecdsaTxValid(address sender) external view returns (bool) {
        return !isEcdsaDisabled(sender);
    }

    /// "any authorization signed by authority must be considered invalid and skipped"
    function authorizationValid(address authority) external view returns (bool) {
        return !isEcdsaDisabled(authority);
    }
}

/// @notice EIP-8151 harness plus the transient-storage vouch of EIPs PR 12862 (merged 9 Dec 2026).
///         The vouch lives in the account's own transient storage; forge cannot read another account's
///         transient storage, so the account's TSTORE is modelled as a write into `vouches[account][slot]`
///         that only the account itself may make, cleared at the end of the transaction.
contract Eip8151VouchForwarder is StealthForwarder {
    bytes32 public constant VOUCH_PREFIX = keccak256("EIP-8151 vouch");
    uint256 public immutable codeCheckGas;
    mapping(address => mapping(bytes32 => bool)) public vouches;
    /// revm refuses to store the 0xef0101 prefix, so raw code can be overlaid per address (same as test/Eip8151.t.sol).
    mapping(address => bytes) public fakeCode;

    constructor(RelayerParams p, ISignatureTransfer p2, uint256 g) StealthForwarder(p, p2) {
        codeCheckGas = g;
    }

    function setFakeCode(address a, bytes calldata c) external {
        fakeCode[a] = c;
    }

    function _rawCode(address a) internal view override returns (bytes memory) {
        bytes memory f = fakeCode[a];
        return f.length != 0 ? f : a.code;
    }

    function vouchSlot(bytes32 hash, uint8 v, bytes32 r, bytes32 s) public pure returns (bytes32) {
        return keccak256(abi.encodePacked(VOUCH_PREFIX, hash, uint256(v), r, s));
    }

    /// Models TSTORE(slot, 1) executed by code running as `msg.sender`.
    function tstoreVouch(bytes32 slot) external {
        vouches[msg.sender][slot] = true;
    }

    function endOfTransaction(address a, bytes32 slot) external {
        delete vouches[a][slot];
    }

    function _recoverStealth(bytes32 digest, bytes calldata sig) internal view override returns (address r) {
        r = ECDSA.recoverRaw(digest, sig);
        if (r == address(0)) return r;
        uint256 start = gasleft();
        while (start - gasleft() < codeCheckGas) {}
        if (!_isRestrictedCode(r)) return r; // step 6
        bytes32 slot = vouchSlot(digest, uint8(sig[64]), bytes32(sig[0:32]), bytes32(sig[32:64]));
        if (vouches[r][slot]) return r; // step 7: reading the slot adds no gas
        return address(0); // step 8
    }
}

contract Eip7851StealthTest is Base {
    Eip8151VouchForwarder h;
    Eip7851Model m;

    function setUp() public override {
        super.setUp();
        params = new RelayerParams(gov, bountyPool, 2 days, 30 days, false);
        h = new Eip8151VouchForwarder(params, ISignatureTransfer(permit2), 3100);
        fwd = h;
        registry = new RelayerRegistry(address(eph), params, fwd);
        tank = new GasTank(address(eph), params, address(fwd), ITwap(address(oracle)));
        fwd.wire(IRegistryView(address(registry)), IGasTank(address(tank)));
        params.wire(address(registry));
        params.wireTank(address(tank));
        delegate = new StealthDelegate(address(fwd));
        _register(relayer);
        _goLiveEth();
        m = new Eip7851Model(IFakeCode(address(h)));
    }

    function _withdrawal(uint256 amount) internal view returns (StealthForwarder.Withdrawal memory w, bytes memory sig, bytes32 d) {
        w = _w(address(plain), amount, 0);
        d = fwd.hashWithdrawal(w);
        sig = _sign(stealthPk, d);
    }

    // ------------------------------------------------------------ EIP-7702 today: delegate and revoke with the stealth key

    function test_7702_stealthDelegatesAndRevokes_realEvm() public {
        vm.signAndAttachDelegation(address(delegate), stealthPk);
        (bool ok,) = stealth.call(""); // any tx carries the authorization
        ok;
        assertEq(stealth.code, abi.encodePacked(hex"ef0100", address(delegate)), "0xef0100 after the 7702 authorization");

        (StealthForwarder.Withdrawal memory w, bytes memory sig,) = _withdrawal(100e6);
        vm.prank(relayer);
        fwd.withdraw(w, sig, _delegatePull(), 0, _noSponsor());
        assertEq(plain.balanceOf(recipient), 100e6, "relay works with ECDSA enabled delegation");

        // Revocation while ECDSA is enabled: an authorization to address(0) clears the code (EIP-7702).
        vm.signAndAttachDelegation(address(0), stealthPk);
        (ok,) = stealth.call("");
        assertEq(stealth.code.length, 0, "7702 delegation revoked, account is a plain EOA again");
    }

    // ------------------------------------------------------------ EIP-7851 on a stealth output

    function test_7851_setSelfDelegate_haltsOnPlainStealthAddress() public {
        vm.expectRevert(abi.encodeWithSelector(Eip7851Model.ExceptionalHalt.selector, "not a delegation indicator"));
        m.setSelfDelegate(stealth, address(delegate), false);
    }

    function test_7851_setSelfDelegate_haltsInStaticContext() public {
        vm.etch(stealth, abi.encodePacked(hex"ef0100", address(delegate)));
        vm.expectRevert(abi.encodeWithSelector(Eip7851Model.ExceptionalHalt.selector, "static context"));
        m.setSelfDelegate(stealth, address(delegate), true);
    }

    function test_7851_pendingUntilEndOfFrame_thenEcdsaDeadForever() public {
        vm.etch(stealth, abi.encodePacked(hex"ef0100", address(delegate)));
        assertTrue(m.setSelfDelegate(stealth, address(delegate), false));
        assertFalse(m.isEcdsaDisabled(stealth), "deferred: code unchanged until the top-level frame ends");

        // Same transaction: the relay still sees 0xef0100 and works.
        (StealthForwarder.Withdrawal memory w, bytes memory sig,) = _withdrawal(10e6);
        vm.prank(relayer);
        fwd.withdraw(w, sig, _delegatePull(), 0, _noSponsor());

        m.endOfTopLevelFrame(stealth, false);
        assertTrue(m.isEcdsaDisabled(stealth));
        assertFalse(m.ecdsaTxValid(stealth), "ECDSA transactions from the stealth address are invalid");
        assertFalse(m.authorizationValid(stealth), "7702 authorizations signed by the stealth key are skipped");

        // No way back: delegate(0) is a no-op, and a 7702 revocation is skipped.
        assertFalse(m.setSelfDelegate(stealth, address(0), false));
        m.endOfTopLevelFrame(stealth, false);
        assertTrue(m.isEcdsaDisabled(stealth), "ECDSA authority can never be restored");
    }

    function test_7851_revertedFrame_dropsPendingIndicator() public {
        vm.etch(stealth, abi.encodePacked(hex"ef0100", address(delegate)));
        assertTrue(m.setSelfDelegate(stealth, address(delegate), false));
        m.endOfTopLevelFrame(stealth, true);
        assertFalse(m.isEcdsaDisabled(stealth), "a reverted frame leaves 0xef0100 in place");
    }

    /// The finding for wallets: SETSELFDELEGATE on a stealth output whose delegate only trusts an ECDSA
    /// relay signature freezes the funds. EIP-8151 then rejects the stealth key in ecrecover.
    function test_7851_plus_8151_freezesStealthFunds_withoutVouch() public {
        vm.etch(stealth, abi.encodePacked(hex"ef0100", address(delegate)));
        m.setSelfDelegate(stealth, address(delegate), false);
        m.endOfTopLevelFrame(stealth, false);

        (StealthForwarder.Withdrawal memory w, bytes memory sig,) = _withdrawal(100e6);
        StealthForwarder.Pull memory p = _delegatePull();
        vm.prank(relayer);
        vm.expectRevert(abi.encodeWithSelector(StealthForwarder.SignerCodeRestricted.selector, stealth));
        fwd.withdraw(w, sig, p, 0, _noSponsor());
        assertEq(plain.balanceOf(stealth), 1_000e6, "funds stay in the stealth address");
    }

    // ------------------------------------------------------------ EIP-8151 vouch (PR 12862) with a stealth address

    function test_8151_vouchPrefix_matchesSpec() public view {
        assertEq(h.VOUCH_PREFIX(), 0x0a49df071b52ad385cf3b868cfb9a22dcb15cf05316eb181a1c94a3b7ef68e19);
    }

    function test_8151_vouch_unfreezesExactlyOneSignature() public {
        vm.etch(stealth, abi.encodePacked(hex"ef0100", address(delegate)));
        m.setSelfDelegate(stealth, address(delegate), false);
        m.endOfTopLevelFrame(stealth, false);

        (StealthForwarder.Withdrawal memory w, bytes memory sig, bytes32 d) = _withdrawal(100e6);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(stealthPk, d);
        bytes32 slot = h.vouchSlot(d, v, r, s);

        // A vouch for a different signature over a different digest does not help.
        (, , bytes32 d2) = _withdrawal(1e6);
        (uint8 v2, bytes32 r2, bytes32 s2) = vm.sign(stealthPk, d2);
        vm.prank(stealth); // code running as the stealth account (its delegate, after its own PQ check)
        h.tstoreVouch(h.vouchSlot(d2, v2, r2, s2));
        StealthForwarder.Pull memory p = _delegatePull();
        vm.prank(relayer);
        vm.expectRevert(abi.encodeWithSelector(StealthForwarder.SignerCodeRestricted.selector, stealth));
        fwd.withdraw(w, sig, p, 0, _noSponsor());

        // A stranger cannot vouch for the stealth account: the slot is in the account's own transient storage.
        vm.prank(makeAddr("stranger"));
        h.tstoreVouch(slot);
        vm.prank(relayer);
        vm.expectRevert(abi.encodeWithSelector(StealthForwarder.SignerCodeRestricted.selector, stealth));
        fwd.withdraw(w, sig, p, 0, _noSponsor());

        // The account vouches for this exact (hash, v, r, s): the relay goes through.
        vm.prank(stealth);
        h.tstoreVouch(slot);
        vm.prank(relayer);
        fwd.withdraw(w, sig, p, 0, _noSponsor());
        assertEq(plain.balanceOf(recipient), 100e6);

        // The vouch ends with the transaction.
        h.endOfTransaction(stealth, slot);
        assertFalse(h.vouches(stealth, slot));
    }
}
