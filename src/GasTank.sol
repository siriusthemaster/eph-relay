// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {EIP712} from "./lib/EIP712.sol";
import {ECDSA} from "./lib/ECDSA.sol";
import {SafeERC20} from "./lib/SafeERC20.sol";
import {FullMath} from "./lib/FullMath.sol";
import {RelayerParams} from "./RelayerParams.sol";
import {Sponsor} from "./StealthForwarder.sol";

interface ITwap {
    function twapWeiPerEph() external view returns (uint256);
}

/// @title GasTank
/// @notice Prepaid gas credits that wallets and dApps (integrators) use to sponsor their users' stealth
///         withdrawals. Credits are counted in wei of ETH value and never change after purchase.
///         Two backings:
///         - ETH credits: 1 wei of ETH buys 1 wei of credit. Relayers are paid in ETH.
///         - EPH credits: bought with EPH at the oracle TWAP minus EPH_HAIRCUT_BPS. The EPH stays in the tank and
///           the rate is locked: spending c credits pays the relayer c * reserve / credits EPH. The tank can never
///           owe more EPH than it holds. Relayers carry the price move after purchase and can decline vouchers
///           that pay in EPH.
///         An integrator authorises each sponsored withdrawal with a Voucher, so a sybil cannot drain the tank.
///         Ephemeral never holds user funds here: the tank only holds integrator prepayments.
contract GasTank is EIP712 {
    using SafeERC20 for address;

    struct Account {
        uint256 ethCredits;
        uint256 ephCredits;
        uint256 ephReserve;
        address signer; // key that signs vouchers; defaults to the integrator itself
        uint64 refundAt; // 0 unless a refund is pending
    }

    bytes32 public constant VOUCHER_TYPEHASH = keccak256(
        "Voucher(address integrator,bytes32 withdrawal,uint256 maxChargeWei,uint256 maxGasPrice,uint8 payIn,uint64 deadline)"
    );
    uint256 public constant REFUND_DELAY = 1 days;

    address public immutable eph;
    RelayerParams public immutable params;
    address public immutable forwarder;
    /// @notice Price source for EPH credit purchases. Replaceable only through the RelayerParams timelock (SET_ORACLE).
    ITwap public oracle;

    mapping(address => Account) public accounts;
    mapping(address => uint256) public owedEth;
    mapping(address => uint256) public owedEph;
    mapping(uint256 => uint256) public ephCreditsSoldOnDay;

    event DepositedEth(address indexed integrator, uint256 amount);
    event BoughtWithEph(address indexed integrator, uint256 ephIn, uint256 credits, uint256 twapWeiPerEph);
    event SignerSet(address indexed integrator, address signer);
    event Charged(
        address indexed integrator, address indexed relayer, bytes32 indexed withdrawal, uint8 payIn, uint256 credits, uint256 paid
    );
    event RefundRequested(address indexed integrator, uint64 at);
    event Refunded(address indexed integrator, uint256 eth, uint256 eph);
    event Claimed(address indexed relayer, uint256 eth, uint256 eph);
    event OracleSet(address indexed oracle);

    error OnlyForwarder();
    error BadVoucher();
    error VoucherExpired();
    error GasPriceAboveCap();
    error NoCredits();
    error Slippage();
    error DailyCapReached();
    error RefundPending();
    error RefundNotReady();
    error EthSendFailed();
    error EthCreditsNotLive();
    error EphCreditsClosed();
    error OnlyParams();

    constructor(address eph_, RelayerParams params_, address forwarder_, ITwap oracle_)
        EIP712("ephemeral GasTank", "1")
    {
        eph = eph_;
        params = params_;
        forwarder = forwarder_;
        oracle = oracle_;
    }

    /// @notice Called by RelayerParams when a timelocked SET_ORACLE proposal executes. Nobody else can call it.
    function setOracle(ITwap oracle_) external {
        if (msg.sender != address(params)) revert OnlyParams();
        oracle = oracle_;
        emit OracleSet(address(oracle_));
    }

    // ------------------------------------------------------------------ integrators

    function depositEth(address integrator) external payable {
        if (params.ethCreditsLiveAt() == 0) revert EthCreditsNotLive();
        accounts[integrator].ethCredits += msg.value;
        emit DepositedEth(integrator, msg.value);
    }

    /// @notice Buy credits with EPH at the TWAP minus the haircut. minCredits protects the buyer.
    function buyWithEph(address integrator, uint256 ephIn, uint256 minCredits) external returns (uint256 credits) {
        // Disabled at launch. Opens only after ETH credits were live for ephCreditDelay and a timelocked vote enabled it.
        if (!params.ephCreditsOpen()) revert EphCreditsClosed();
        uint256 twap = oracle.twapWeiPerEph();
        uint256 haircut = params.get(RelayerParams.Param.EPH_HAIRCUT_BPS);
        credits = FullMath.mulDiv(FullMath.mulDiv(ephIn, twap, 1e18), 10_000 - haircut, 10_000);
        if (credits == 0 || credits < minCredits) revert Slippage();
        uint256 day = block.timestamp / 1 days;
        uint256 sold = ephCreditsSoldOnDay[day] + credits;
        if (sold > params.get(RelayerParams.Param.EPH_CREDIT_CAP_PER_DAY)) revert DailyCapReached();
        ephCreditsSoldOnDay[day] = sold;
        eph.safeTransferFrom(msg.sender, address(this), ephIn);
        Account storage a = accounts[integrator];
        a.ephCredits += credits;
        a.ephReserve += ephIn;
        emit BoughtWithEph(integrator, ephIn, credits, twap);
    }

    function setSigner(address signer) external {
        accounts[msg.sender].signer = signer;
        emit SignerSet(msg.sender, signer);
    }

    /// @notice Refunds are delayed so a relayer that already simulated a sponsored withdrawal is not rugged.
    function requestRefund() external {
        Account storage a = accounts[msg.sender];
        if (a.refundAt != 0) revert RefundPending();
        a.refundAt = uint64(block.timestamp + REFUND_DELAY);
        emit RefundRequested(msg.sender, a.refundAt);
    }

    function refund() external {
        Account storage a = accounts[msg.sender];
        if (a.refundAt == 0 || block.timestamp < a.refundAt) revert RefundNotReady();
        uint256 ethOut = a.ethCredits;
        uint256 ephOut = a.ephReserve;
        a.ethCredits = 0;
        a.ephCredits = 0;
        a.ephReserve = 0;
        a.refundAt = 0;
        if (ephOut != 0) eph.safeTransfer(msg.sender, ephOut);
        if (ethOut != 0) _sendEth(msg.sender, ethOut);
        emit Refunded(msg.sender, ethOut, ephOut);
    }

    // ------------------------------------------------------------------ forwarder hook

    function hashVoucher(Sponsor calldata sp, bytes32 withdrawal) public view returns (bytes32) {
        return _hashTyped(
            keccak256(
                abi.encode(
                    VOUCHER_TYPEHASH, sp.integrator, withdrawal, sp.maxChargeWei, sp.maxGasPrice, sp.payIn, sp.deadline
                )
            )
        );
    }

    /// @notice Called by the forwarder right after a sponsored withdrawal. Meters gas and pays the relayer.
    function settle(Sponsor calldata sp, bytes32 withdrawal, address relayer, uint256 gasUsed) external {
        if (msg.sender != forwarder) revert OnlyForwarder();
        if (block.timestamp > sp.deadline) revert VoucherExpired();
        if (tx.gasprice > sp.maxGasPrice) revert GasPriceAboveCap();
        Account storage a = accounts[sp.integrator];
        address signer = a.signer == address(0) ? sp.integrator : a.signer;
        if (ECDSA.recover(hashVoucher(sp, withdrawal), sp.signature) != signer) revert BadVoucher();

        uint256 credits = (gasUsed + params.get(RelayerParams.Param.SPONSOR_OVERHEAD_GAS)) * tx.gasprice;
        if (credits > sp.maxChargeWei) credits = sp.maxChargeWei;
        uint256 paid;
        if (sp.payIn == 0) {
            if (a.ethCredits < credits) revert NoCredits();
            a.ethCredits -= credits;
            owedEth[relayer] += credits;
            paid = credits;
        } else {
            if (a.ephCredits < credits || credits == 0) revert NoCredits();
            paid = FullMath.mulDiv(credits, a.ephReserve, a.ephCredits);
            a.ephCredits -= credits;
            a.ephReserve -= paid;
            owedEph[relayer] += paid;
        }
        emit Charged(sp.integrator, relayer, withdrawal, sp.payIn, credits, paid);
    }

    // ------------------------------------------------------------------ relayers

    function claim() external {
        uint256 e = owedEth[msg.sender];
        uint256 p = owedEph[msg.sender];
        owedEth[msg.sender] = 0;
        owedEph[msg.sender] = 0;
        if (p != 0) eph.safeTransfer(msg.sender, p);
        if (e != 0) _sendEth(msg.sender, e);
        emit Claimed(msg.sender, e, p);
    }

    function _sendEth(address to, uint256 amount) private {
        (bool ok,) = to.call{value: amount}("");
        if (!ok) revert EthSendFailed();
    }
}
