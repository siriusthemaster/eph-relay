// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Base} from "./Base.t.sol";
import {RelayerParams} from "../src/RelayerParams.sol";
import {RelayerRegistry} from "../src/RelayerRegistry.sol";
import {StealthForwarder, Sponsor, IRegistryView, IGasTank} from "../src/StealthForwarder.sol";
import {StealthDelegate} from "../src/StealthDelegate.sol";
import {GasTank} from "../src/GasTank.sol";
import {ISignatureTransfer} from "../src/interfaces/IExternal.sol";
import {DeploySepolia} from "../script/DeploySepolia.s.sol";

/// @notice Public hardening items from the C-031 checklist (open point 2). Contract code is not changed here: the
///         contract side items are tests that pin today's behaviour, so a later fix flips them on purpose.
///         - proposal expiry: a queued proposal never expires
///         - signer 0: register accepts address(0) as the Receipt signer
///         - wire zero check: StealthForwarder.wire and RelayerParams.wire accept 0 and stay callable
///         - Sepolia deploy read-back: DeploySepolia run in process, every link read back
///         - shared digest fixture: test/fixtures/eip712-digests.json, also checked by client/test/digest-fixture.test.ts
contract PublicHardeningTest is Base {
    // ------------------------------------------------------------------ proposal expiry (C-031 row 3)

    /// @dev Current behaviour: no expiry. A SET_PARAM queued today still executes a year after its eta, by anyone.
    ///      A fix (GRACE after eta, then revert) turns this test into the expected revert.
    function test_proposalHasNoExpiry() public {
        vm.prank(gov);
        bytes32 id =
            params.queue(RelayerParams.Kind.SET_PARAM, uint8(RelayerParams.Param.LATE_GRACE), address(0), 300, 0);
        (,,,,, uint64 eta) = params.proposals(id);
        vm.warp(uint256(eta) + 365 days);
        vm.prank(makeAddr("anyone"));
        params.execute(id);
        assertEq(params.get(RelayerParams.Param.LATE_GRACE), 300);
        (,,,,, uint64 gone) = params.proposals(id);
        assertEq(gone, 0, "executed proposal deleted");
    }

    // ------------------------------------------------------------------ signer 0 (C-031 row 9)

    /// @dev Current behaviour: register stores signer = address(0). A fix (revert on 0) turns this into a revert.
    function test_registerAcceptsZeroSigner() public {
        _admit(relayer);
        vm.startPrank(relayer);
        eph.approve(address(registry), BOND);
        registry.register(BOND, address(0), keccak256("meta"));
        vm.stopPrank();
        (uint128 bond,, bool reg,, address signer,) = registry.relayers(relayer);
        assertTrue(reg);
        assertEq(bond, BOND);
        assertEq(signer, address(0));
    }

    // ------------------------------------------------------------------ wire zero check (C-031 row 7)

    /// @dev Current behaviour: wire(0, 0) is accepted and leaves wire callable again, because the one-shot guard
    ///      reads registry != 0. A fix (revert on a zero registry or tank) turns the first call into a revert.
    function test_forwarderWireAcceptsZeroAndStaysOpen() public {
        StealthForwarder f = new StealthForwarder(params, ISignatureTransfer(permit2));
        f.wire(IRegistryView(address(0)), IGasTank(address(0)));
        assertEq(address(f.registry()), address(0));
        f.wire(IRegistryView(address(registry)), IGasTank(address(tank)));
        assertEq(address(f.registry()), address(registry));
        assertEq(address(f.tank()), address(tank));
        vm.expectRevert(StealthForwarder.AlreadyWired.selector);
        f.wire(IRegistryView(address(registry)), IGasTank(address(tank)));
    }

    /// @dev Same for RelayerParams.wire (wireTank already rejects 0).
    function test_paramsWireAcceptsZeroAndStaysOpen() public {
        RelayerParams p = new RelayerParams(gov, bountyPool, 2 days, 30 days, false);
        p.wire(address(0));
        p.wire(address(registry));
        assertEq(p.registry(), address(registry));
        vm.expectRevert(RelayerParams.AlreadyWired.selector);
        p.wire(address(registry));
        vm.expectRevert(RelayerParams.AlreadyWired.selector);
        p.wireTank(address(0));
    }

    // ------------------------------------------------------------------ Sepolia deploy read-back (C-031 row 7)

    address constant PERMIT2 = 0x000000000022D473030F116dDEE9F6B43aC78BA3;
    string constant OUT = "deployments/local-c056-sepolia-readback.json"; // gitignored pattern, removed below

    /// @dev Runs the unchanged DeploySepolia script on a local chain with the Sepolia chain id and a throwaway key,
    ///      then reads every address back from the written JSON and checks each link the mainnet script checks
    ///      after its broadcast. DeploySepolia itself has no such read-back (see the C-056 report for the proposal).
    function test_sepoliaDeployReadBack() public {
        vm.chainId(11155111);
        deployCodeTo("Permit2.sol:Permit2", PERMIT2);
        uint256 pk = uint256(keccak256("eph-relay/c056/throwaway-sepolia-deployer"));
        address deployer = vm.addr(pk);
        vm.setEnv("PRIVATE_KEY", vm.toString(bytes32(pk)));
        vm.setEnv("OUT_FILE", OUT);
        vm.setEnv("BOUNTY_POOL", vm.toString(bountyPool));

        new DeploySepolia().run();

        string memory j = vm.readFile(OUT);
        vm.removeFile(OUT);
        RelayerParams p = RelayerParams(vm.parseJsonAddress(j, ".params"));
        StealthForwarder f = StealthForwarder(vm.parseJsonAddress(j, ".forwarder"));
        RelayerRegistry r = RelayerRegistry(vm.parseJsonAddress(j, ".registry"));
        GasTank t = GasTank(payable(vm.parseJsonAddress(j, ".tank")));
        address eph_ = vm.parseJsonAddress(j, ".tEPH");

        assertEq(vm.parseJsonUint(j, ".chainId"), 11155111);
        assertEq(vm.parseJsonAddress(j, ".deployer"), deployer);
        assertEq(p.governor(), deployer, "params.governor");
        assertEq(p.bountyPool(), bountyPool, "params.bountyPool");
        assertEq(p.registry(), address(r), "params.registry");
        assertEq(p.tank(), address(t), "params.tank");
        assertEq(address(f.registry()), address(r), "forwarder.registry");
        assertEq(address(f.tank()), address(t), "forwarder.tank");
        assertEq(address(f.params()), address(p), "forwarder.params");
        assertEq(address(f.permit2()), PERMIT2, "forwarder.permit2");
        assertEq(address(r.forwarder()), address(f), "registry.forwarder");
        assertEq(address(r.params()), address(p), "registry.params");
        assertEq(r.eph(), eph_, "registry.eph");
        assertEq(t.forwarder(), address(f), "tank.forwarder");
        assertEq(t.eph(), eph_, "tank.eph");
        assertEq(address(t.oracle()), vm.parseJsonAddress(j, ".oracle"), "tank.oracle");
        assertEq(
            StealthDelegate(payable(vm.parseJsonAddress(j, ".delegate"))).forwarder(), address(f), "delegate.forwarder"
        );
        assertEq(p.minTimelock(), 60, "testnet timelock");
        assertEq(p.ephCreditDelay(), 120, "testnet EPH delay");
        // every one-shot link is closed after the script
        vm.startPrank(deployer);
        vm.expectRevert(StealthForwarder.AlreadyWired.selector);
        f.wire(IRegistryView(address(r)), IGasTank(address(t)));
        vm.expectRevert(RelayerParams.AlreadyWired.selector);
        p.wire(address(r));
        vm.expectRevert(RelayerParams.AlreadyWired.selector);
        p.wireTank(address(t));
        vm.stopPrank();
    }

    // ------------------------------------------------------------------ shared digest fixture (C-031 row 16)

    string constant FIXTURE = "test/fixtures/eip712-digests.json";

    /// @dev Places the three signing contracts at the fixture addresses and checks the contract digests against the
    ///      fixture. client/test/digest-fixture.test.ts checks the TypeScript digests against the same file.
    function test_digestFixture() public {
        string memory j = vm.readFile(FIXTURE);
        vm.chainId(vm.parseJsonUint(j, ".chainId"));
        address fa = vm.parseJsonAddress(j, ".forwarder");
        address ra = vm.parseJsonAddress(j, ".registry");
        address ta = vm.parseJsonAddress(j, ".tank");
        assertEq(fa, _label("forwarder"));
        assertEq(ra, _label("registry"));
        assertEq(ta, _label("tank"));
        deployCodeTo("StealthForwarder.sol:StealthForwarder", abi.encode(params, permit2), fa);
        deployCodeTo("RelayerRegistry.sol:RelayerRegistry", abi.encode(address(eph), params, fa), ra);
        deployCodeTo("GasTank.sol:GasTank", abi.encode(address(eph), params, fa, address(oracle)), ta);

        StealthForwarder.Withdrawal memory w = StealthForwarder.Withdrawal({
            stealth: vm.parseJsonAddress(j, ".withdrawal.stealth"),
            token: vm.parseJsonAddress(j, ".withdrawal.token"),
            amount: vm.parseJsonUint(j, ".withdrawal.amount"),
            recipient: vm.parseJsonAddress(j, ".withdrawal.recipient"),
            maxFee: vm.parseJsonUint(j, ".withdrawal.maxFee"),
            nonce: vm.parseJsonUint(j, ".withdrawal.nonce"),
            notBefore: uint64(vm.parseJsonUint(j, ".withdrawal.notBefore")),
            deadline: uint64(vm.parseJsonUint(j, ".withdrawal.deadline")),
            exclusiveRelayer: vm.parseJsonAddress(j, ".withdrawal.exclusiveRelayer"),
            exclusiveUntil: uint64(vm.parseJsonUint(j, ".withdrawal.exclusiveUntil"))
        });
        bytes32 wd = StealthForwarder(fa).hashWithdrawal(w);
        bytes32 rd = RelayerRegistry(ra)
            .hashReceipt(
                RelayerRegistry.Receipt({
                    relayer: vm.parseJsonAddress(j, ".receipt.relayer"),
                    withdrawal: wd,
                    relayBy: uint64(vm.parseJsonUint(j, ".receipt.relayBy"))
                })
            );
        Sponsor memory sp = Sponsor({
            integrator: vm.parseJsonAddress(j, ".voucher.integrator"),
            maxChargeWei: vm.parseJsonUint(j, ".voucher.maxChargeWei"),
            maxGasPrice: vm.parseJsonUint(j, ".voucher.maxGasPrice"),
            payIn: uint8(vm.parseJsonUint(j, ".voucher.payIn")),
            deadline: uint64(vm.parseJsonUint(j, ".voucher.deadline")),
            signature: ""
        });
        bytes32 vd = GasTank(payable(ta)).hashVoucher(sp, wd);

        emit log_named_bytes32("withdrawalDigest", wd);
        emit log_named_bytes32("receiptDigest", rd);
        emit log_named_bytes32("voucherDigest", vd);
        assertEq(wd, vm.parseJsonBytes32(j, ".withdrawalDigest"), "withdrawal digest");
        assertEq(rd, vm.parseJsonBytes32(j, ".receiptDigest"), "receipt digest");
        assertEq(vd, vm.parseJsonBytes32(j, ".voucherDigest"), "voucher digest");
    }

    function _label(string memory what) internal pure returns (address) {
        return address(uint160(uint256(keccak256(bytes(string.concat("eph-relay/digest-fixture/", what))))));
    }
}
