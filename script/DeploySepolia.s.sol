// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Script, console2} from "forge-std/Script.sol";
import {RelayerParams} from "../src/RelayerParams.sol";
import {RelayerRegistry} from "../src/RelayerRegistry.sol";
import {StealthForwarder, IRegistryView, IGasTank} from "../src/StealthForwarder.sol";
import {StealthDelegate} from "../src/StealthDelegate.sol";
import {GasTank, ITwap} from "../src/GasTank.sol";
import {SampledTwapOracle, ISpotSource} from "../src/oracle/SampledTwapOracle.sol";
import {ISignatureTransfer} from "../src/interfaces/IExternal.sol";
import {TestEPH, TestPlain, TestSpot} from "../src/testnet/TestTokens.sol";

/// @notice Sepolia only. Refuses to run on any other chain id, mainnet included.
///
///   set -a; . ./.env.sepolia; set +a
///   forge script script/DeploySepolia.s.sol --rpc-url $SEPOLIA_RPC_URL --broadcast
///
/// Env: PRIVATE_KEY (testnet-only key, read from the env file, never printed),
///      BOUNTY_POOL (optional, defaults to the deployer), OUT_FILE (optional, defaults to deployments/sepolia.json).
///
/// Testnet profile: timelock floor 60 s and EPH credit delay 120 s, so a full run takes minutes. The mainnet
/// values (2 days and 30 days) are enforced by the RelayerParams constructor when block.chainid is 1.
contract DeploySepolia is Script {
    address constant PERMIT2 = 0x000000000022D473030F116dDEE9F6B43aC78BA3;
    uint256 constant TIMELOCK = 60;
    uint256 constant EPH_DELAY = 120;

    function run() external {
        require(block.chainid == 11155111, "DeploySepolia: Sepolia only (chain id 11155111)");
        require(PERMIT2.code.length > 0, "Permit2 not found at the canonical address");
        uint256 pk = vm.envUint("PRIVATE_KEY");
        address deployer = vm.addr(pk);
        address pool = vm.envOr("BOUNTY_POOL", deployer);

        vm.startBroadcast(pk);
        TestEPH tEph = new TestEPH();
        TestPlain tPlain = new TestPlain();
        TestSpot spot = new TestSpot();
        RelayerParams params = new RelayerParams(deployer, pool, TIMELOCK, EPH_DELAY, false);
        StealthForwarder fwd = new StealthForwarder(params, ISignatureTransfer(PERMIT2));
        RelayerRegistry registry = new RelayerRegistry(address(tEph), params, fwd);
        SampledTwapOracle oracle = new SampledTwapOracle(ISpotSource(address(spot)), 10, 60, 1 hours, 1000);
        GasTank tank = new GasTank(address(tEph), params, address(fwd), ITwap(address(oracle)));
        fwd.wire(IRegistryView(address(registry)), IGasTank(address(tank)));
        params.wire(address(registry));
        params.wireTank(address(tank));
        StealthDelegate delegate = new StealthDelegate(address(fwd));
        vm.stopBroadcast();

        string memory k = "deployment";
        vm.serializeUint(k, "chainId", block.chainid);
        vm.serializeAddress(k, "deployer", deployer);
        vm.serializeAddress(k, "governor", deployer);
        vm.serializeAddress(k, "bountyPool", pool);
        vm.serializeAddress(k, "permit2", PERMIT2);
        vm.serializeAddress(k, "tEPH", address(tEph));
        vm.serializeAddress(k, "tPLAIN", address(tPlain));
        vm.serializeAddress(k, "spot", address(spot));
        vm.serializeAddress(k, "params", address(params));
        vm.serializeAddress(k, "forwarder", address(fwd));
        vm.serializeAddress(k, "registry", address(registry));
        vm.serializeAddress(k, "oracle", address(oracle));
        vm.serializeAddress(k, "tank", address(tank));
        string memory json = vm.serializeAddress(k, "delegate", address(delegate));
        vm.writeJson(json, vm.envOr("OUT_FILE", string("deployments/sepolia.json")));

        console2.log("deployer", deployer);
        console2.log("forwarder", address(fwd));
        console2.log("registry", address(registry));
        console2.log("tank", address(tank));
        console2.log("params", address(params));
    }
}
