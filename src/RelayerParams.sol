// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

interface IRegistryGov {
    function governanceSlash(address relayer, uint256 bps, bytes32 evidenceHash) external;
}

interface ITankGov {
    function setOracle(address oracle) external;
}

/// @title RelayerParams
/// @notice Every value $EPH holders govern, behind a timelock and inside hard bounds written in code.
///         Phase 1: the governor is a multisig that only queues what passed a signal vote on eph.money/govern.
///         Phase 3: the governor role moves to an on-chain vote contract. Bounds and the timelock never move.
contract RelayerParams {
    enum Param {
        MIN_BOND, // EPH wei a relayer must keep bonded
        UNBOND_DELAY, // seconds between requestExit and withdrawBond
        LATE_GRACE, // seconds after relayBy before a late delivery counts as a fault
        CLAIM_WINDOW, // seconds after relayBy during which a late delivery can be proven
        LIVENESS_SLASH_BPS, // share of MIN_BOND taken per proven late or missed delivery
        CLAIMANT_REWARD_BPS, // share of a slash paid to whoever proves it (rest goes to the bounty pool)
        EVIDENCE_SLASH_MAX_BPS, // largest share of a bond a governance ejection may take
        MAX_FEE_BPS, // protocol cap: relayer fee / withdrawn amount
        EPH_HAIRCUT_BPS, // discount applied when credits are bought with EPH
        EPH_CREDIT_CAP_PER_DAY, // wei of credits that can be bought with EPH per UTC day, all integrators
        ADMISSION_OPEN, // 0: only admitted relayers may register, 1: anyone with the bond
        SPONSOR_OVERHEAD_GAS, // gas added to a sponsored withdrawal's metered gas (base tx + calldata)
        TIMELOCK_DELAY, // seconds between queue and execute
        CHALLENGE_WINDOW_MAX // longest delivery window a relayer may publish in its standing policy
    }

    enum Kind {
        SET_PARAM,
        ADMIT,
        EJECT,
        SET_GOVERNOR,
        SET_BOUNTY_POOL, // where slashed EPH goes
        GO_LIVE_ETH, // starts ETH credits and the clock for EPH credits; once only
        SET_EPH_CREDITS, // 1 enables EPH credit purchases (only after the delay), 0 disables
        SET_ORACLE // replaces the gas tank's EPH price oracle. Also switches EPH credits off until a new vote enables them
    }

    struct Proposal {
        Kind kind;
        uint8 param;
        address target;
        uint256 value;
        bytes32 evidenceHash;
        uint64 eta;
    }

    uint256 public constant BPS = 10_000;
    /// @dev On Ethereum mainnet the constructor refuses anything weaker than these.
    uint256 public constant MAINNET_MIN_TIMELOCK = 2 days;
    uint256 public constant MAINNET_EPH_CREDIT_DELAY = 30 days;

    /// @notice Shortest timelock this deployment can ever have (2 days on mainnet, shorter only on testnets).
    uint256 public immutable minTimelock;
    /// @notice Time that must pass after ETH credits go live before EPH credits can be enabled
    ///         (30 days on mainnet). Immutable, so no vote can shorten it.
    uint256 public immutable ephCreditDelay;

    /// @notice True when this deployment can never sell EPH credits: SET_EPH_CREDITS=1 reverts forever. ETH credits only.
    bool public immutable ethCreditsOnly;

    address public governor;
    address public registry;
    /// @notice The gas tank, set once by the deployer. SET_ORACLE acts on it.
    address public tank;
    /// @notice Slashed EPH (minus the claimant reward) is sent here. Changeable only through the timelock.
    address public bountyPool;
    /// @notice 0 until the GO_LIVE_ETH proposal executes; then the timestamp it executed at.
    uint64 public ethCreditsLiveAt;
    bool public ephCreditsEnabled;
    address private immutable _deployer;
    uint256 public proposalCount;

    mapping(uint8 => uint256) private _values;
    mapping(address => bool) public admitted;
    mapping(bytes32 => Proposal) public proposals;

    event Queued(bytes32 indexed id, Kind kind, uint8 param, address target, uint256 value, bytes32 evidenceHash, uint64 eta);
    event Executed(bytes32 indexed id);
    event Cancelled(bytes32 indexed id);
    event ParamSet(uint8 indexed param, uint256 value);
    event BountyPoolSet(address pool);
    event EthCreditsLive(uint64 at);
    event EphCreditsSet(bool enabled);
    event OracleReplaced(address oracle);
    event InitialAdmitted(address indexed relayer);

    error NotGovernor();
    error OutOfBounds(uint8 param, uint256 value);
    error UnknownProposal();
    error TooEarly();
    error AlreadyWired();
    error Inconsistent();
    error BadTarget();
    error AlreadyLive();
    error EthNotLive();
    error EphCreditsTooEarly();
    error WeakMainnetConfig();
    error EphCreditsHardClosed();
    error TankNotWired();
    error AlreadyClosed();
    error TooMany();

    modifier onlyGovernor() {
        if (msg.sender != governor) revert NotGovernor();
        _;
    }

    constructor(address governor_, address bountyPool_, uint256 minTimelock_, uint256 ephCreditDelay_, bool ethCreditsOnly_) {
        if (bountyPool_ == address(0) || governor_ == address(0)) revert BadTarget();
        if (minTimelock_ < 1 minutes || ephCreditDelay_ < 1 minutes) revert WeakMainnetConfig();
        if (block.chainid == 1 && (minTimelock_ < MAINNET_MIN_TIMELOCK || ephCreditDelay_ < MAINNET_EPH_CREDIT_DELAY)) {
            revert WeakMainnetConfig();
        }
        ethCreditsOnly = ethCreditsOnly_;
        governor = governor_;
        bountyPool = bountyPool_;
        minTimelock = minTimelock_;
        ephCreditDelay = ephCreditDelay_;
        _deployer = msg.sender;
        _values[uint8(Param.MIN_BOND)] = 1_000_000e18;
        _values[uint8(Param.UNBOND_DELAY)] = 7 days;
        _values[uint8(Param.LATE_GRACE)] = 120;
        _values[uint8(Param.CLAIM_WINDOW)] = 1 days;
        _values[uint8(Param.LIVENESS_SLASH_BPS)] = 200;
        _values[uint8(Param.CLAIMANT_REWARD_BPS)] = 1000;
        _values[uint8(Param.EVIDENCE_SLASH_MAX_BPS)] = 5000;
        _values[uint8(Param.MAX_FEE_BPS)] = 300;
        _values[uint8(Param.EPH_HAIRCUT_BPS)] = 3000;
        _values[uint8(Param.EPH_CREDIT_CAP_PER_DAY)] = 1 ether;
        _values[uint8(Param.ADMISSION_OPEN)] = 0;
        _values[uint8(Param.SPONSOR_OVERHEAD_GAS)] = 60_000;
        _values[uint8(Param.TIMELOCK_DELAY)] = minTimelock_;
        _values[uint8(Param.CHALLENGE_WINDOW_MAX)] = 1 hours;
    }

    /// @notice Launch-day admission, deployer only, and only before wire(): admits the first relayers without waiting for
    ///         a timelocked ADMIT. The same transaction batch that deploys the contracts is the only place this can run:
    ///         wire() closes it for good, and the deploy script calls it before wire(). At most 5 addresses, so it is a
    ///         bootstrap and not a second admission path. Later admissions and removals still need a timelocked ADMIT/EJECT.
    function admitInitial(address[] calldata relayers) external {
        if (msg.sender != _deployer) revert AlreadyWired();
        if (registry != address(0)) revert AlreadyClosed();
        if (relayers.length > 5) revert TooMany();
        for (uint256 i = 0; i < relayers.length; i++) {
            if (relayers[i] == address(0)) revert BadTarget();
            admitted[relayers[i]] = true;
            emit InitialAdmitted(relayers[i]);
        }
    }

    /// @notice One-time link to the registry, so EJECT proposals can slash. Callable once by the deployer.
    function wire(address registry_) external {
        if (msg.sender != _deployer || registry != address(0)) revert AlreadyWired();
        registry = registry_;
    }

    /// @notice One-time link to the gas tank, so SET_ORACLE can act on it. Callable once by the deployer.
    function wireTank(address tank_) external {
        if (msg.sender != _deployer || tank != address(0) || tank_ == address(0)) revert AlreadyWired();
        tank = tank_;
    }

    /// @notice True only when ETH credits are live, the delay has passed and a timelocked vote enabled EPH credits.
    function ephCreditsOpen() public view returns (bool) {
        return !ethCreditsOnly && ephCreditsEnabled && ethCreditsLiveAt != 0 && block.timestamp >= uint256(ethCreditsLiveAt) + ephCreditDelay;
    }

    function get(Param p) public view returns (uint256) {
        return _values[uint8(p)];
    }

    /// @notice Hard bounds. No vote can move a value outside these.
    function bounds(uint8 p) public view returns (uint256 lo, uint256 hi) {
        if (p == uint8(Param.MIN_BOND)) return (10_000e18, 50_000_000e18);
        if (p == uint8(Param.UNBOND_DELAY)) return (3 days, 60 days);
        if (p == uint8(Param.LATE_GRACE)) return (30, 1 hours);
        if (p == uint8(Param.CLAIM_WINDOW)) return (1 hours, 3 days);
        if (p == uint8(Param.LIVENESS_SLASH_BPS)) return (10, 2000);
        if (p == uint8(Param.CLAIMANT_REWARD_BPS)) return (0, 5000);
        if (p == uint8(Param.EVIDENCE_SLASH_MAX_BPS)) return (0, BPS);
        if (p == uint8(Param.MAX_FEE_BPS)) return (1, 1000);
        if (p == uint8(Param.EPH_HAIRCUT_BPS)) return (500, 5000);
        if (p == uint8(Param.EPH_CREDIT_CAP_PER_DAY)) return (0, 100 ether);
        if (p == uint8(Param.ADMISSION_OPEN)) return (0, 1);
        if (p == uint8(Param.SPONSOR_OVERHEAD_GAS)) return (21_000, 200_000);
        if (p == uint8(Param.TIMELOCK_DELAY)) return (minTimelock, 30 days);
        if (p == uint8(Param.CHALLENGE_WINDOW_MAX)) return (1 minutes, 1 days);
        revert OutOfBounds(p, 0);
    }

    function queue(Kind kind, uint8 param, address target, uint256 value, bytes32 evidenceHash)
        external
        onlyGovernor
        returns (bytes32 id)
    {
        if (kind == Kind.SET_PARAM) _checkBounds(param, value);
        if (kind == Kind.ADMIT && value > 1) revert OutOfBounds(param, value);
        if (kind == Kind.EJECT && value > get(Param.EVIDENCE_SLASH_MAX_BPS)) revert OutOfBounds(param, value);
        if (kind == Kind.SET_BOUNTY_POOL && (target == address(0) || target == registry)) revert BadTarget();
        if (kind == Kind.SET_GOVERNOR && target == address(0)) revert BadTarget();
        if (kind == Kind.GO_LIVE_ETH && ethCreditsLiveAt != 0) revert AlreadyLive();
        if (kind == Kind.SET_EPH_CREDITS) {
            if (value > 1) revert OutOfBounds(param, value);
            if (value == 1 && ethCreditsOnly) revert EphCreditsHardClosed();
            if (value == 1 && ethCreditsLiveAt == 0) revert EthNotLive();
        }
        if (kind == Kind.SET_ORACLE) {
            if (tank == address(0)) revert TankNotWired();
            if (target.code.length == 0) revert BadTarget();
        }
        uint64 eta = uint64(block.timestamp + get(Param.TIMELOCK_DELAY));
        id = keccak256(abi.encode(kind, param, target, value, evidenceHash, ++proposalCount));
        proposals[id] = Proposal(kind, param, target, value, evidenceHash, eta);
        emit Queued(id, kind, param, target, value, evidenceHash, eta);
    }

    function cancel(bytes32 id) external onlyGovernor {
        if (proposals[id].eta == 0) revert UnknownProposal();
        delete proposals[id];
        emit Cancelled(id);
    }

    /// @notice Anyone may execute a queued proposal once its timelock passed.
    function execute(bytes32 id) external {
        Proposal memory p = proposals[id];
        if (p.eta == 0) revert UnknownProposal();
        if (block.timestamp < p.eta) revert TooEarly();
        delete proposals[id];
        if (p.kind == Kind.SET_PARAM) {
            _checkBounds(p.param, p.value);
            _values[p.param] = p.value;
            _checkConsistency();
            emit ParamSet(p.param, p.value);
        } else if (p.kind == Kind.ADMIT) {
            admitted[p.target] = p.value == 1;
        } else if (p.kind == Kind.EJECT) {
            admitted[p.target] = false;
            // Re-check the cap at execution time: the cap may have been lowered while queued.
            uint256 bps = p.value > get(Param.EVIDENCE_SLASH_MAX_BPS) ? get(Param.EVIDENCE_SLASH_MAX_BPS) : p.value;
            IRegistryGov(registry).governanceSlash(p.target, bps, p.evidenceHash);
        } else if (p.kind == Kind.SET_GOVERNOR) {
            governor = p.target;
        } else if (p.kind == Kind.SET_BOUNTY_POOL) {
            bountyPool = p.target;
            emit BountyPoolSet(p.target);
        } else if (p.kind == Kind.GO_LIVE_ETH) {
            if (ethCreditsLiveAt != 0) revert AlreadyLive();
            ethCreditsLiveAt = uint64(block.timestamp);
            emit EthCreditsLive(ethCreditsLiveAt);
        } else if (p.kind == Kind.SET_ORACLE) {
            // Fail closed: a new price source never inherits an open EPH credit switch. Enabling again needs its own
            // timelocked SET_EPH_CREDITS proposal (and in an ethCreditsOnly deployment that can never happen).
            ITankGov(tank).setOracle(p.target);
            ephCreditsEnabled = false;
            emit OracleReplaced(p.target);
            emit EphCreditsSet(false);
        } else {
            if (p.value == 1) {
                if (ethCreditsOnly) revert EphCreditsHardClosed();
                // The one month gate. Checked here, at execution, so a proposal queued early still cannot beat it.
                if (ethCreditsLiveAt == 0) revert EthNotLive();
                if (block.timestamp < uint256(ethCreditsLiveAt) + ephCreditDelay) revert EphCreditsTooEarly();
            }
            ephCreditsEnabled = p.value == 1;
            emit EphCreditsSet(ephCreditsEnabled);
        }
        emit Executed(id);
    }

    function _checkBounds(uint8 param, uint256 value) private view {
        (uint256 lo, uint256 hi) = bounds(param);
        if (value < lo || value > hi) revert OutOfBounds(param, value);
    }

    /// @dev A relayer must not be able to leave before an ejection or a late-delivery claim can land.
    function _checkConsistency() private view {
        uint256 unbond = get(Param.UNBOND_DELAY);
        if (unbond < get(Param.TIMELOCK_DELAY) + 1 days) revert Inconsistent();
        if (unbond < get(Param.CLAIM_WINDOW) + get(Param.LATE_GRACE) + get(Param.CHALLENGE_WINDOW_MAX) + 1 days) {
            revert Inconsistent();
        }
    }
}
