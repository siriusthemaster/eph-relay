// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {RelayerParams} from "../src/RelayerParams.sol";
import {RelayerRegistry} from "../src/RelayerRegistry.sol";
import {StealthForwarder, Sponsor, IRegistryView, IGasTank} from "../src/StealthForwarder.sol";
import {StealthDelegate} from "../src/StealthDelegate.sol";
import {GasTank, ITwap} from "../src/GasTank.sol";
import {SampledTwapOracle, ISpotSource} from "../src/oracle/SampledTwapOracle.sol";
import {ISignatureTransfer} from "../src/interfaces/IExternal.sol";
import {MockEPH, PlainToken, NoReturnToken, MockSpot} from "./mocks/Mocks.sol";

abstract contract Base is Test {
    RelayerParams params;
    RelayerRegistry registry;
    StealthForwarder fwd;
    StealthDelegate delegate;
    GasTank tank;
    SampledTwapOracle oracle;
    MockSpot spot;
    MockEPH eph;
    PlainToken plain;
    NoReturnToken noret;
    address permit2;

    address gov = makeAddr("gov");
    address launcher = makeAddr("launcher");
    address recipient = makeAddr("recipient");
    address watcher = makeAddr("watcher");
    address bountyPool = makeAddr("bountyPool");

    uint256 stealthPk = 0xA11CE;
    address stealth;
    uint256 relayerPk = 0xBEEF;
    address relayer;
    uint256 relayer2Pk = 0xCAFE;
    address relayer2;
    uint256 integratorPk = 0xD00D;
    address integrator;

    uint256 constant BOND = 1_000_000e18;
    uint256 constant PRICE = 2e10; // wei per 1e18 EPH (illustrative test value only)

    function setUp() public virtual {
        vm.warp(1_765_000_000);
        stealth = vm.addr(stealthPk);
        relayer = vm.addr(relayerPk);
        relayer2 = vm.addr(relayer2Pk);
        integrator = vm.addr(integratorPk);

        eph = new MockEPH(launcher);
        vm.prank(launcher);
        eph.openTrading();
        plain = new PlainToken();
        noret = new NoReturnToken();
        permit2 = deployCode("Permit2.sol:Permit2");

        params = new RelayerParams(gov, bountyPool, 2 days, 30 days, false);
        fwd = new StealthForwarder(params, ISignatureTransfer(permit2));
        registry = new RelayerRegistry(address(eph), params, fwd);
        spot = new MockSpot();
        spot.set(PRICE);
        oracle = new SampledTwapOracle(ISpotSource(address(spot)), 60, 30 minutes, 2 hours, 1000);
        tank = new GasTank(address(eph), params, address(fwd), ITwap(address(oracle)));
        fwd.wire(IRegistryView(address(registry)), IGasTank(address(tank)));
        params.wire(address(registry));
        params.wireTank(address(tank));
        delegate = new StealthDelegate(address(fwd));

        vm.startPrank(launcher);
        eph.transfer(relayer, 10 * BOND);
        eph.transfer(relayer2, 10 * BOND);
        eph.transfer(integrator, 100 * BOND);
        eph.transfer(stealth, 50_000e18);
        vm.stopPrank();
        plain.mint(stealth, 1_000e6);
        noret.mint(stealth, 1_000e6);
        vm.deal(relayer, 10 ether);
        vm.deal(relayer2, 10 ether);
        vm.deal(integrator, 10 ether);
        vm.deal(watcher, 1 ether);
    }

    // ------------------------------------------------------------ helpers

    function _now() internal view returns (uint256) {
        return vm.getBlockTimestamp();
    }

    function _skip(uint256 secs) internal {
        vm.warp(vm.getBlockTimestamp() + secs);
    }

    function _admit(address who) internal {
        vm.prank(gov);
        bytes32 id = params.queue(RelayerParams.Kind.ADMIT, 0, who, 1, bytes32(0));
        _skip(2 days);
        params.execute(id);
    }

    /// @dev Timelocked GO_LIVE_ETH. ETH credits (deposits) work only after this.
    function _goLiveEth() internal {
        vm.prank(gov);
        bytes32 id = params.queue(RelayerParams.Kind.GO_LIVE_ETH, 0, address(0), 0, bytes32(0));
        _skip(2 days);
        params.execute(id);
    }

    /// @dev Timelocked SET_EPH_CREDITS=1, executed after the one month gate.
    function _enableEphCredits() internal {
        vm.prank(gov);
        bytes32 id = params.queue(RelayerParams.Kind.SET_EPH_CREDITS, 0, address(0), 1, bytes32(0));
        _skip(30 days);
        params.execute(id);
    }

    function _register(address who) internal {
        _admit(who);
        vm.startPrank(who);
        eph.approve(address(registry), type(uint256).max);
        registry.register(BOND, who, keccak256("https://relay.example/policy.json"));
        vm.stopPrank();
    }

    function _w(address token, uint256 amount, uint256 maxFee) internal view returns (StealthForwarder.Withdrawal memory w) {
        w = StealthForwarder.Withdrawal({
            stealth: stealth,
            token: token,
            amount: amount,
            recipient: recipient,
            maxFee: maxFee,
            nonce: 1,
            notBefore: uint64(_now()),
            deadline: uint64(_now() + 1 days),
            exclusiveRelayer: address(0),
            exclusiveUntil: 0
        });
    }

    function _sign(uint256 pk, bytes32 digest) internal pure returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, digest);
        return abi.encodePacked(r, s, v);
    }

    function _signW(StealthForwarder.Withdrawal memory w) internal view returns (bytes memory) {
        return _sign(stealthPk, fwd.hashWithdrawal(w));
    }

    function _permitPull(uint256 value) internal view returns (StealthForwarder.Pull memory p) {
        uint256 deadline = _now() + 1 days;
        bytes32 structHash = keccak256(
            abi.encode(
                keccak256("Permit(address owner,address spender,uint256 value,uint256 nonce,uint256 deadline)"),
                stealth,
                address(fwd),
                value,
                eph.nonces(stealth),
                deadline
            )
        );
        bytes32 digest = keccak256(abi.encodePacked("\x19\x01", eph.DOMAIN_SEPARATOR(), structHash));
        (p.v, p.r, p.s) = vm.sign(stealthPk, digest);
        p.mode = StealthForwarder.Mode.PERMIT;
        p.permitDeadline = deadline;
    }

    function _permit2Pull(address token, uint256 amount, uint256 maxFee, uint256 nonce)
        internal
        view
        returns (StealthForwarder.Pull memory p)
    {
        bytes32 tpType = keccak256("TokenPermissions(address token,uint256 amount)");
        bytes32[] memory h = new bytes32[](2);
        h[0] = keccak256(abi.encode(tpType, token, amount));
        h[1] = keccak256(abi.encode(tpType, token, maxFee));
        uint256 deadline = _now() + 1 days;
        bytes32 structHash = keccak256(
            abi.encode(
                keccak256(
                    "PermitBatchTransferFrom(TokenPermissions[] permitted,address spender,uint256 nonce,uint256 deadline)TokenPermissions(address token,uint256 amount)"
                ),
                keccak256(abi.encodePacked(h)),
                address(fwd),
                nonce,
                deadline
            )
        );
        (bool ok, bytes memory ds) = permit2.staticcall(abi.encodeWithSignature("DOMAIN_SEPARATOR()"));
        require(ok);
        bytes32 digest = keccak256(abi.encodePacked("\x19\x01", abi.decode(ds, (bytes32)), structHash));
        p.mode = StealthForwarder.Mode.PERMIT2;
        p.permit2Nonce = nonce;
        p.permit2Deadline = deadline;
        p.permit2Signature = _sign(stealthPk, digest);
    }

    function _delegatePull() internal pure returns (StealthForwarder.Pull memory p) {
        p.mode = StealthForwarder.Mode.DELEGATE;
    }

    function _noSponsor() internal pure returns (Sponsor memory sp) {}

    function _sponsor(bytes32 digest, uint8 payIn, uint256 maxCharge) internal view returns (Sponsor memory sp) {
        sp = Sponsor({
            integrator: integrator,
            maxChargeWei: maxCharge,
            maxGasPrice: 100 gwei,
            payIn: payIn,
            deadline: uint64(_now() + 1 hours),
            signature: ""
        });
        sp.signature = _sign(integratorPk, tank.hashVoucher(sp, digest));
    }

    function _receipt(address r, uint256 pk, bytes32 digest, uint64 relayBy)
        internal
        view
        returns (RelayerRegistry.Receipt memory rc, bytes memory sig)
    {
        rc = RelayerRegistry.Receipt(r, digest, relayBy, bytes32(0));
        sig = _sign(pk, registry.hashReceipt(rc));
    }

    function _receiptWithPull(
        address r,
        uint256 pk,
        bytes32 digest,
        uint64 relayBy,
        bytes memory stealthSig,
        StealthForwarder.Pull memory pull
    ) internal view returns (RelayerRegistry.Receipt memory rc, bytes memory sig) {
        rc = RelayerRegistry.Receipt(r, digest, relayBy, keccak256(abi.encode(stealthSig, pull)));
        sig = _sign(pk, registry.hashReceipt(rc));
    }

    function _seedOracle() internal {
        oracle.poke();
        for (uint256 i = 0; i < 31; i++) {
            _skip(60);
            oracle.poke();
        }
    }
}
