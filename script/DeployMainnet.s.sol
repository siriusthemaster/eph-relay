// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Script, console2} from "forge-std/Script.sol";
import {RelayerParams} from "../src/RelayerParams.sol";
import {RelayerRegistry} from "../src/RelayerRegistry.sol";
import {StealthForwarder, IRegistryView, IGasTank} from "../src/StealthForwarder.sol";
import {StealthDelegate} from "../src/StealthDelegate.sol";
import {GasTank, ITwap} from "../src/GasTank.sol";
import {SampledTwapOracle, ISpotSource} from "../src/oracle/SampledTwapOracle.sol";
import {V4SpotSource, IStateView} from "../src/oracle/V4SpotSource.sol";
import {ISignatureTransfer} from "../src/interfaces/IExternal.sol";

interface IERC20Meta {
    function symbol() external view returns (string memory);
    function totalSupply() external view returns (uint256);
}

/// @notice ETHEREUM MAINNET deploy of the eph-relay contracts. Ethereum mainnet (chain id 1) only; refuses everything else.
///
/// Signing: run with a Foundry keystore you created yourself, `--account relay-deployer`. The script calls
/// vm.startBroadcast() without a key, so it never reads a private key from the environment or a file.
/// Without --broadcast this is a dry run that sends nothing.
///
/// Required env (no defaults, on purpose: both are Sirius's decisions):
///   GOVERNOR     address that queues every governed change (SPEC section 7). Should be a different address than the deployer.
///   BOUNTY_POOL  address that receives slashed $EPH. Not the registry. May equal GOVERNOR (one Safe for both, Sirius's call).
///   ETH_ONLY     true: deploy with ETH credits only. EPH credits are hard-closed for the life of this deployment
///                (immutable flag in RelayerParams), no price source or oracle is deployed, the tank gets oracle = address(0).
///                false: deploy V4SpotSource + SampledTwapOracle; EPH credits stay closed until a timelocked vote after the 30 day gate.
///                No default, on purpose: this is Sirius's decision.
/// Optional env:
///   INITIAL_RELAYERS  comma separated addresses (at most 5) admitted at deploy time, before params.wire(), so they can register
///                the bond right after the deploy instead of after a 2 day timelocked ADMIT. Default: none (admission closed).
///   OUT_FILE     where the addresses are written (default deployments/mainnet.json)
///
/// Not deployed here: test tokens, the settable test price source, the Privacy Pools sinks (SPEC section 4a, still open).
/// Price source: the real Uniswap v4 EPH pool through V4SpotSource, wrapped by SampledTwapOracle (SPEC section 6).
/// The oracle only matters for EPH credits, which stay closed for at least 30 days after ETH credits go live.
contract DeployMainnet is Script {
    // Facts checked read-only against mainnet on 8.12.2026.
    address constant EPH = 0xc1A5D2A623C44408553Fe720570530e1710b9F46;
    address constant PERMIT2 = 0x000000000022D473030F116dDEE9F6B43aC78BA3;
    address constant STATE_VIEW = 0x7fFE42C4a5DEeA5b0feC41C94C136Cf115597227; // Uniswap v4 StateView
    bytes32 constant EPH_POOL_ID = 0x5a481d3f91304b0e5b1813983178e65806cbf54832eeba60f13c1d28f019d243;

    // Timelock and EPH credit delay: the RelayerParams constructor refuses anything weaker than 2 days and 30 days on chain id 1.
    uint256 constant TIMELOCK = 2 days;
    uint256 constant EPH_DELAY = 30 days;
    // Oracle profile from SPEC section 6: poke at most once a minute, 30 minute window, stale after 2 hours, +-10% step clamp.
    uint256 constant ORACLE_MIN_INTERVAL = 60;
    uint256 constant ORACLE_WINDOW = 30 minutes;
    uint256 constant ORACLE_MAX_STALE = 2 hours;
    uint256 constant ORACLE_MAX_STEP_BPS = 1000;

    function run() external {
        require(block.chainid == 1, "DeployMainnet: Ethereum mainnet only (chain id 1)");
        address governor = vm.envAddress("GOVERNOR");
        address pool = vm.envAddress("BOUNTY_POOL");
        require(governor != address(0) && pool != address(0), "GOVERNOR and BOUNTY_POOL must be set");
        bool ethOnly = vm.envBool("ETH_ONLY");
        require(governor.code.length > 0, "GOVERNOR must be a contract (the Safe), not an EOA");

        // Pre-flight: every external dependency must be the real thing before a single transaction is sent.
        require(EPH.code.length > 0 && keccak256(bytes(IERC20Meta(EPH).symbol())) == keccak256("EPH"), "EPH token check failed");
        require(IERC20Meta(EPH).totalSupply() == 1_000_000_000e18, "EPH supply check failed");
        require(PERMIT2.code.length > 0, "Permit2 not found");
        require(STATE_VIEW.code.length > 0, "v4 StateView not found");
        if (!ethOnly) {
            (uint160 sqrtP,,,) = IStateView(STATE_VIEW).getSlot0(EPH_POOL_ID);
            require(sqrtP > 0, "EPH v4 pool not initialised under this pool id");
        }

        address[] memory initial = vm.envOr("INITIAL_RELAYERS", ",", new address[](0));

        vm.startBroadcast();
        address deployer = msg.sender;
        require(deployer != governor, "deployer must not be the governor");

        RelayerParams params = new RelayerParams(governor, pool, TIMELOCK, EPH_DELAY, ethOnly);
        StealthForwarder fwd = new StealthForwarder(params, ISignatureTransfer(PERMIT2));
        RelayerRegistry registry = new RelayerRegistry(EPH, params, fwd);
        V4SpotSource source;
        SampledTwapOracle oracle;
        if (!ethOnly) {
            source = new V4SpotSource(IStateView(STATE_VIEW), EPH_POOL_ID);
            oracle = new SampledTwapOracle(
                ISpotSource(address(source)), ORACLE_MIN_INTERVAL, ORACLE_WINDOW, ORACLE_MAX_STALE, ORACLE_MAX_STEP_BPS
            );
        }
        GasTank tank = new GasTank(EPH, params, address(fwd), ITwap(address(oracle)));
        fwd.wire(IRegistryView(address(registry)), IGasTank(address(tank)));
        if (initial.length > 0) params.admitInitial(initial);
        params.wire(address(registry));
        params.wireTank(address(tank));
        StealthDelegate delegate = new StealthDelegate(address(fwd));
        vm.stopBroadcast();

        // Post-deploy checks (also run in the dry run, against the simulated state).
        require(params.governor() == governor && params.bountyPool() == pool, "params wiring");
        require(params.registry() == address(registry), "params.registry");
        require(address(fwd.registry()) == address(registry) && address(fwd.tank()) == address(tank), "forwarder wiring");
        require(registry.eph() == EPH && tank.eph() == EPH, "EPH wiring");
        require(!params.ephCreditsOpen() && params.ethCreditsLiveAt() == 0, "gates must start closed");
        require(params.get(RelayerParams.Param.ADMISSION_OPEN) == 0, "admission must start closed");
        for (uint256 i = 0; i < initial.length; i++) {
            require(params.admitted(initial[i]), "initial relayer not admitted");
            console2.log("admitted ", initial[i]);
        }
        require(params.minTimelock() == TIMELOCK && params.ephCreditDelay() == EPH_DELAY, "timelock config");
        require(params.tank() == address(tank), "params.tank");
        require(params.ethCreditsOnly() == ethOnly, "ethCreditsOnly flag");
        if (ethOnly) {
            require(address(tank.oracle()) == address(0) && address(source) == address(0), "ETH-only must have no oracle");
        } else {
            require(address(tank.oracle()) == address(oracle), "tank.oracle");
            require(source.spotWeiPerEph() > 0, "spot source returns zero");
        }

        string memory k = "deployment";
        vm.serializeUint(k, "chainId", block.chainid);
        vm.serializeBool(k, "ethCreditsOnly", ethOnly);
        vm.serializeAddress(k, "deployer", deployer);
        vm.serializeAddress(k, "governor", governor);
        vm.serializeAddress(k, "bountyPool", pool);
        vm.serializeAddress(k, "permit2", PERMIT2);
        vm.serializeAddress(k, "eph", EPH);
        vm.serializeAddress(k, "stateView", STATE_VIEW);
        vm.serializeBytes32(k, "poolId", EPH_POOL_ID);
        vm.serializeAddress(k, "params", address(params));
        vm.serializeAddress(k, "forwarder", address(fwd));
        vm.serializeAddress(k, "registry", address(registry));
        vm.serializeAddress(k, "spotSource", address(source));
        vm.serializeAddress(k, "oracle", address(oracle));
        vm.serializeAddress(k, "tank", address(tank));
        string memory json = vm.serializeAddress(k, "delegate", address(delegate));
        vm.writeJson(json, vm.envOr("OUT_FILE", string("deployments/mainnet.json")));

        console2.log("deployer ", deployer);
        console2.log("governor ", governor);
        console2.log("bounty   ", pool);
        console2.log("params   ", address(params));
        console2.log("forwarder", address(fwd));
        console2.log("registry ", address(registry));
        console2.log("spotSrc  ", address(source));
        console2.log("oracle   ", address(oracle));
        console2.log("tank     ", address(tank));
        console2.log("delegate ", address(delegate));
        console2.log("ETH credits only:", ethOnly);
        if (!ethOnly) console2.log("spot wei per 1e18 EPH", source.spotWeiPerEph());
    }
}
