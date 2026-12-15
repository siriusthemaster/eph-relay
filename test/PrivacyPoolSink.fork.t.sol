// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Base} from "./Base.t.sol";
import {StealthForwarder} from "../src/StealthForwarder.sol";
import {PrivacyPoolsSink} from "../src/sinks/PrivacyPoolsSink.sol";

interface IERC20Like {
    function balanceOf(address) external view returns (uint256);
    function nonces(address) external view returns (uint256);
    function DOMAIN_SEPARATOR() external view returns (bytes32);
}

interface IEntrypointView {
    function assetConfig(address) external view returns (address pool, uint256 minDeposit, uint256 vettingFeeBps, uint256 maxRelayFeeBps);
    function usedPrecommitments(uint256) external view returns (bool);
}

/// @notice Fork test against the real 0xbow Privacy Pools Entrypoint on Ethereum (USDC pool).
/// Runs only when MAINNET_FORK_RPC_URL is set; otherwise every test is skipped. Nothing is broadcast.
///   MAINNET_FORK_RPC_URL=https://ethereum-rpc.publicnode.com forge test --match-contract PrivacyPoolForkTest
contract PrivacyPoolForkTest is Base {
    address constant ENTRYPOINT = 0x6818809EefCe719E480a7526D76bD3e561526b46;
    address constant USDC = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;
    bool live;
    PrivacyPoolsSink sink;
    address pool;
    uint256 minDeposit;
    uint256 vettingBps;

    function setUp() public override {
        string memory rpc = vm.envOr("MAINNET_FORK_RPC_URL", string(""));
        if (bytes(rpc).length == 0) return;
        live = true;
        uint256 forkBlock = vm.envOr("MAINNET_FORK_BLOCK", uint256(0));
        if (forkBlock == 0) vm.createSelectFork(rpc);
        else vm.createSelectFork(rpc, forkBlock);
        uint256 forkTs = vm.getBlockTimestamp();
        // 0xA11CE is a well-known test key with an EIP-7702 delegation on mainnet, so USDC would check
        // ERC-1271 instead of ecrecover. Use a fresh key with no code at the fork block.
        stealthPk = uint256(keccak256("eph-relay fork stealth key"));
        super.setUp();
        require(stealth.code.length == 0, "fork stealth address has code");
        vm.warp(forkTs);
        sink = new PrivacyPoolsSink(ENTRYPOINT);
        (pool, minDeposit, vettingBps,) = IEntrypointView(ENTRYPOINT).assetConfig(USDC);
        deal(USDC, stealth, 1_000e6);
    }

    function _usdcPermit(uint256 value) internal view returns (StealthForwarder.Pull memory p) {
        uint256 deadline = _now() + 1 days;
        bytes32 structHash = keccak256(
            abi.encode(
                keccak256("Permit(address owner,address spender,uint256 value,uint256 nonce,uint256 deadline)"),
                stealth,
                address(fwd),
                value,
                IERC20Like(USDC).nonces(stealth),
                deadline
            )
        );
        bytes32 digest = keccak256(abi.encodePacked("\x19\x01", IERC20Like(USDC).DOMAIN_SEPARATOR(), structHash));
        (p.v, p.r, p.s) = vm.sign(stealthPk, digest);
        p.mode = StealthForwarder.Mode.PERMIT;
        p.permitDeadline = deadline;
    }

    function _pre(string memory tag) internal pure returns (uint256) {
        // Any field element works for the deposit itself; a real client uses Poseidon(nullifier, secret).
        return uint256(keccak256(bytes(tag))) % 21888242871839275222871839275222871839275222871839275222871839275222887;
    }

    function test_fork_withdrawStraightIntoUsdcPool() public {
        if (!live) vm.skip(true);
        assertEq(pool, 0xb419c2867aB3CBc78921660cB95150d95A94ce86, "USDC pool from assetConfig");
        uint256 pre = _pre("eph-relay fork note 1");
        bytes memory params = abi.encode(pre, stealth);
        StealthForwarder.Withdrawal memory w = _w(USDC, 100e6, 1e6);
        w.recipient = sink.sinkAddress(params);
        bytes memory sig = _signW(w);
        StealthForwarder.Pull memory p = _usdcPermit(w.amount);

        uint256 poolBefore = IERC20Like(USDC).balanceOf(pool);
        uint256 epBefore = IERC20Like(USDC).balanceOf(ENTRYPOINT);
        vm.prank(relayer);
        fwd.withdrawToSink(w, sig, p, 1e6, _noSponsor(), sink, params);
        emit log_named_uint("withdrawToSink USDC permit, first deposit for this clone (call gas)", vm.lastCallGas().gasTotalUsed);

        uint256 net = 99e6;
        uint256 vetting = net * vettingBps / 10_000;
        assertTrue(IEntrypointView(ENTRYPOINT).usedPrecommitments(pre), "precommitment recorded");
        assertEq(IERC20Like(USDC).balanceOf(pool) - poolBefore, net - vetting, "pool got net minus vetting fee");
        assertEq(IERC20Like(USDC).balanceOf(ENTRYPOINT) - epBefore, vetting, "Entrypoint kept the vetting fee");
        assertEq(IERC20Like(USDC).balanceOf(relayer), 1e6, "relayer fee in USDC");
        assertEq(IERC20Like(USDC).balanceOf(w.recipient), 0, "clone empty");
        assertEq(IERC20Like(USDC).balanceOf(stealth), 900e6);
        assertEq(IERC20Like(USDC).balanceOf(address(fwd)), 0);
    }

    function test_fork_belowMinimumRevertsAtomically() public {
        if (!live) vm.skip(true);
        uint256 pre = _pre("eph-relay fork note 2");
        bytes memory params = abi.encode(pre, stealth);
        StealthForwarder.Withdrawal memory w = _w(USDC, minDeposit - 1, 0);
        w.recipient = sink.sinkAddress(params);
        bytes memory sig = _signW(w);
        StealthForwarder.Pull memory p = _usdcPermit(w.amount);
        vm.prank(relayer);
        vm.expectRevert();
        fwd.withdrawToSink(w, sig, p, 0, _noSponsor(), sink, params);
        assertEq(IERC20Like(USDC).balanceOf(stealth), 1_000e6, "nothing left the stealth address");
        assertFalse(IEntrypointView(ENTRYPOINT).usedPrecommitments(pre));
    }

    function test_fork_reusedPrecommitmentRevertsAtomically() public {
        if (!live) vm.skip(true);
        uint256 pre = _pre("eph-relay fork note 3");
        bytes memory params = abi.encode(pre, stealth);
        StealthForwarder.Withdrawal memory w = _w(USDC, 50e6, 0);
        w.recipient = sink.sinkAddress(params);
        vm.prank(relayer);
        fwd.withdrawToSink(w, _signW(w), _usdcPermit(w.amount), 0, _noSponsor(), sink, params);
        StealthForwarder.Withdrawal memory w2 = _w(USDC, 50e6, 0);
        w2.nonce = 2;
        w2.recipient = w.recipient;
        bytes memory sig2 = _signW(w2);
        StealthForwarder.Pull memory p2 = _usdcPermit(w2.amount);
        vm.prank(relayer);
        vm.expectRevert();
        fwd.withdrawToSink(w2, sig2, p2, 0, _noSponsor(), sink, params);
        assertEq(IERC20Like(USDC).balanceOf(stealth), 950e6);
    }
}
