// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IStealthSink} from "../../src/sinks/IStealthSink.sol";
import {PrivacyPoolsSink} from "../../src/sinks/PrivacyPoolsSink.sol";
import {MockPPEntrypoint} from "../mocks/MockPPEntrypoint.sol";
import {PlainToken} from "../mocks/Mocks.sol";
import {RogueSink} from "../mocks/RogueSink.sol";

/// @title SinkPaddingEchidna
/// @notice C-178 stateful property harness for sinkParams zero-byte padding and unbound sink substitution.
///         Written for Echidna (echidna_* boolean properties, no cheatcodes) and also driven by Foundry through
///         test/invariant/SinkPaddingEchidna.invariant.t.sol, so it runs in plain `forge test` too.
///
/// Run with Echidna (not installed on the machine this was written on, see the C-178 report):
///   echidna test/echidna/SinkPaddingEchidna.sol --contract SinkPaddingEchidna --config echidna.yaml
///
/// Model: four signed payments (precommitments 1..4, recovery fixed). Funds only ever enter a signed clone through
/// fund(). The fuzzer may settle any params, padded with any number of zero bytes, through the honest sink, and
/// may point a rogue sink at any address and call its settle. Padded clones are never funded here, so a padded
/// settle can only deploy an empty clone. Properties:
///   echidna_conservation       every unit sent to a signed clone is still at that clone or in the pool note of
///                              the signed precommitment, nowhere else
///   echidna_padding_distinct   no padded params ever mapped to a signed clone address
///   echidna_padded_settle_inert  a padded settle never changed any signed clone balance, signed note or depositor
///   echidna_rogue_never_paid   the rogue sink never received or moved a token
///   echidna_pool_only_signed   every deposit the pool recorded (the mock logs each successful deposit, so this
///                              walks all of them, not only the four known keys) is under one of the four signed
///                              precommitments, was made by that precommitment's signed clone, is in the harness
///                              token, and the logged values per precommitment sum to its note
///   echidna_no_unexpected_revert  every settle either succeeded or failed for the one expected reason: a funded
///                              signed clone whose precommitment the pool already used (PrecommitmentAlreadyUsed).
///                              A first-time funded settle, a settle of an empty clone and every padded settle must
///                              succeed, so the properties above cannot pass just because settles silently reverted.
///                              A successful funded signed settle must also empty the clone into the signed note.
contract SinkPaddingEchidna {
    address internal constant REC = address(0xC178);
    uint256 internal constant N = 4;

    MockPPEntrypoint public ep;
    PrivacyPoolsSink public sink;
    PlainToken public token;
    RogueSink public rogue;

    mapping(uint256 => uint256) public funded;
    bool public paddingCollision;
    bool public foreignDeposit;
    bool public unexpectedRevert;
    bool public badSettleEffect;
    bool public paddedTouchedSigned;
    uint256 public signedSettlesOk;
    uint256 public expectedReuseReverts;

    constructor() {
        ep = new MockPPEntrypoint();
        sink = new PrivacyPoolsSink(address(ep));
        token = new PlainToken();
        rogue = new RogueSink();
        rogue.set(address(0), address(token));
    }

    function _pre(uint256 seed) internal pure returns (uint256) {
        return 1 + (seed % N);
    }

    function _params(uint256 pre) internal pure returns (bytes memory) {
        return abi.encode(pre, REC);
    }

    function _pad(bytes memory p, uint256 k) internal pure returns (bytes memory) {
        return bytes.concat(p, new bytes(k));
    }

    function _tokens() internal view returns (address[] memory t) {
        t = new address[](1);
        t[0] = address(token);
    }

    // ------------------------------------------------------------------ actions

    function fund(uint256 seed, uint96 amount) external {
        uint256 pre = _pre(seed);
        uint256 a = uint256(amount) % 1e30;
        if (a == 0) return;
        token.mint(sink.sinkAddress(_params(pre)), a);
        funded[pre] += a;
    }

    function settleSigned(uint256 seed) external {
        uint256 pre = _pre(seed);
        address clone = sink.sinkAddress(_params(pre));
        uint256 had = token.balanceOf(clone);
        bool used = ep.depositor(pre) != address(0);
        uint256 noteBefore = ep.notes(pre, address(token));
        try sink.settle(_params(pre), _tokens()) {
            if (had != 0) {
                if (ep.depositor(pre) != clone) foreignDeposit = true;
                if (used) badSettleEffect = true; // reuse must not succeed
                if (token.balanceOf(clone) != 0 || ep.notes(pre, address(token)) != noteBefore + had) {
                    badSettleEffect = true;
                }
                ++signedSettlesOk;
            }
        } catch (bytes memory reason) {
            // The only acceptable failure: funds at a clone whose precommitment the pool has already used.
            if (had != 0 && used && _selector(reason) == MockPPEntrypoint.PrecommitmentAlreadyUsed.selector) {
                ++expectedReuseReverts;
            } else {
                unexpectedRevert = true;
            }
        }
    }

    function _selector(bytes memory reason) internal pure returns (bytes4 sel) {
        if (reason.length < 4) return bytes4(0);
        assembly {
            sel := mload(add(reason, 32))
        }
    }

    function settlePadded(uint256 seed, uint8 k) external {
        uint256 pre = _pre(seed);
        bytes memory padded = _pad(_params(pre), 1 + (uint256(k) % 96));
        for (uint256 i = 1; i <= N; ++i) {
            if (sink.sinkAddress(padded) == sink.sinkAddress(_params(i))) paddingCollision = true;
        }
        // Snapshot every signed clone balance, note and depositor. A padded settle must leave all of them unchanged,
        // even one that would move a signed clone into its own legitimate note (conservation alone cannot see that).
        uint256[N + 1] memory bal;
        uint256[N + 1] memory note;
        address[N + 1] memory dep;
        for (uint256 i = 1; i <= N; ++i) {
            bal[i] = token.balanceOf(sink.sinkAddress(_params(i)));
            note[i] = ep.notes(i, address(token));
            dep[i] = ep.depositor(i);
        }
        // Padded clones are never funded, so settling one deploys an empty clone and flushes nothing. It must not
        // revert; a revert here would hide a broken settle path behind the conservation property.
        try sink.settle(padded, _tokens()) {} catch {
            unexpectedRevert = true;
        }
        for (uint256 i = 1; i <= N; ++i) {
            if (
                token.balanceOf(sink.sinkAddress(_params(i))) != bal[i] || ep.notes(i, address(token)) != note[i]
                    || ep.depositor(i) != dep[i]
            ) paddedTouchedSigned = true;
        }
    }

    function rogueAim(uint256 seed, address arbitrary, bool atClone) external {
        address target = atClone ? sink.sinkAddress(_params(_pre(seed))) : arbitrary;
        rogue.set(target, address(token));
    }

    function rogueSettle(uint256 seed) external {
        rogue.settle(_params(_pre(seed)), _tokens());
    }

    // ------------------------------------------------------------------ properties

    function echidna_conservation() public view returns (bool) {
        for (uint256 pre = 1; pre <= N; ++pre) {
            address clone = sink.sinkAddress(_params(pre));
            if (token.balanceOf(clone) + ep.notes(pre, address(token)) != funded[pre]) return false;
        }
        return true;
    }

    function echidna_padding_distinct() public view returns (bool) {
        return !paddingCollision;
    }

    function echidna_padded_settle_inert() public view returns (bool) {
        return !paddedTouchedSigned;
    }

    function echidna_rogue_never_paid() public view returns (bool) {
        return token.balanceOf(address(rogue)) == 0 && !rogue.stealOk();
    }

    function echidna_no_unexpected_revert() public view returns (bool) {
        return !unexpectedRevert && !badSettleEffect;
    }

    function echidna_pool_only_signed() public view returns (bool) {
        if (foreignDeposit) return false;
        uint256[N + 1] memory sum;
        uint256 n = ep.depositCount();
        for (uint256 i; i < n; ++i) {
            (uint256 pre, address d, address asset, uint256 value) = ep.deposits(i);
            if (pre == 0 || pre > N) return false;
            if (d != sink.sinkAddress(_params(pre))) return false;
            if (asset != address(token)) return false;
            sum[pre] += value;
        }
        for (uint256 pre = 1; pre <= N; ++pre) {
            if (sum[pre] != ep.notes(pre, address(token))) return false;
            address d = ep.depositor(pre);
            if (d != address(0) && d != sink.sinkAddress(_params(pre))) return false;
        }
        return true;
    }
}
