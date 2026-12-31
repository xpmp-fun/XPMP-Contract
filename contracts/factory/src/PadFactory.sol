// PadFactory: where launches happen. launch() checks the terms, deploys the token, has the PadHook open its pool with the whole supply, and does the creator's optional opening buy (at most 5 % of supply) in the same transaction. The owner manages the pair allowlist, targets and fee tiers of FUTURE launches, the treasury and a pause of new launches; it has no power over existing launches, liquidity or creator fees. Not upgradeable. Exports contract PadFactory.
// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {IPoolManager} from "v4-core/interfaces/IPoolManager.sol";
import {IUnlockCallback} from "v4-core/interfaces/callback/IUnlockCallback.sol";
import {TickMath} from "v4-core/libraries/TickMath.sol";
import {PoolKey} from "v4-core/types/PoolKey.sol";
import {PoolId} from "v4-core/types/PoolId.sol";
import {Currency} from "v4-core/types/Currency.sol";
import {BalanceDelta, BalanceDeltaLibrary} from "v4-core/types/BalanceDelta.sol";
import {SwapParams} from "v4-core/types/PoolOperation.sol";
import {ERC20} from "solmate/src/tokens/ERC20.sol";
import {SafeTransferLib} from "solmate/src/utils/SafeTransferLib.sol";

import {PadToken} from "./PadToken.sol";
import {RewardsTokenDeployer} from "./RewardsTokenDeployer.sol";
import {PadHook} from "./PadHook.sol";
import {PadCurve} from "./libraries/PadCurve.sol";
import {TokenText} from "./libraries/TokenText.sol";
import {TransientLock} from "./libraries/TransientLock.sol";

/// @dev The only contract a launch can call to make its payout address: src/splitter.
interface ISplitterFactory {
    function hook() external view returns (address);
    function poolManager() external view returns (address);
    function createFor(address token, address creator, bytes calldata data) external returns (address payout);
}

interface ISplitter {
    function shareOf(address account) external view returns (uint256);
}

contract PadFactory is IUnlockCallback, TransientLock {
    using BalanceDeltaLibrary for BalanceDelta;
    using SafeTransferLib for ERC20;

    /// @notice The opening buy gets at most 5 % of the supply.
    uint256 public constant MAX_OPENING_TOKENS = 50_000_000 ether;
    /// @notice Bounds of a raise target, in the pair asset's smallest unit.
    /// @dev Also keeps one unit worth so little that trades small enough to pay no fee cost more gas than they save. That is
    ///      why coins such as BTC with 8 decimals do not pass.
    uint256 public constant MIN_TARGET = 2e8;
    uint256 public constant MAX_TARGET = 1e26;
    uint24 public constant MAX_FEE_PPM = 20_000;
    uint24 private constant NO_TAX_FEE_PPM = 2_500;

    struct Quote {
        bool enabled;
        bool listed;
        uint8 decimals;
        uint256 target; // raised at migration, in the asset's smallest unit
    }

    struct LaunchParams {
        string name; // 1 to 64 bytes
        string symbol; // 1 to 32 bytes
        string metadataURI; // up to 512 bytes
        address quote; // address(0) = OKB; a listed pair, or with unlistedPair any other ERC20 that passes _checkUnlisted
        uint24 feePpm; // total fee in millionths: 2500, 5000, 10000, 15000 or 20000
        uint24 padFeePpm; // the pad's part shown to the creator; launch reverts if it changed
        uint256 target; // listed pair: the target shown to the creator, launch reverts if it changed; unlisted: chosen freely
        address payout; // zero = caller (treasury for no-tax); with payoutData, the splitter expected
        uint256 openingBuy; // pair asset to spend, 0 = none
        uint256 minOpeningTokens;
        bytes32 salt; // any value the caller has not used with the same name and symbol
        uint16 guardSeconds; // optional opening limit (see PadHook.guardOf), 0 = none, at most 120
        uint16 holderBps; // optional holder rewards: hundredths of a percent of the creator fees, 0 = plain token
        bool unlistedPair; // the creator knows the pair is not on our list; launch reverts if that is not so
        bytes payoutData; // optional fee splitter made by this launch (FeeSplitterFactory.createFor), at most 1024 bytes
    }

    IPoolManager public immutable poolManager;
    PadHook public immutable hook;
    /// @notice The only contract a launch can call to make its payout address. Fixed at deployment.
    ISplitterFactory public immutable splitterFactory;
    /// @notice Hash of the only code accepted for rewardsTokenDeployer, the rewards token's own code included.
    bytes32 public constant REWARDS_DEPLOYER_CODEHASH =
        0x64e5a3b28e72fe7315bf97fc8fe7809a9d0c422880291ffcf92dedab511a8a7a;
    /// @notice Creates the rewards version of the token. Fixed at deployment.
    RewardsTokenDeployer public immutable rewardsTokenDeployer;

    address public owner;
    address public pendingOwner;
    address public treasury;
    bool public launchesPaused;
    /// @notice Whether new launches may use unlisted pairs. Closed at deployment.
    bool public unlistedPairsOpen;
    /// @notice Whether new launches may choose holder rewards. Closed at deployment.
    bool public holderRewardsOpen;
    uint256 public launchCount;
    address[] private _quoteList;
    mapping(address quote => Quote) public quotes;
    /// @notice The pad's part of each offered total fee, both in millionths. Zero = total not offered.
    mapping(uint24 feePpm => uint24 padFeePpm) public padFeeOf;
    mapping(address token => address) public creatorOf;
    /// @notice True when the pair asset was not on our list at launch: nobody has reviewed it, and it can stop working.
    mapping(address token => bool) public isUnlistedPair;
    /// @notice Assets refused for new launches, listed or not. It also stops a listed pair that no longer answers setQuote().
    mapping(address asset => bool) public isRefusedPair;
    /// @notice keccak256(abi.encode(LaunchParams)) of each launch.
    mapping(address token => bytes32) public termsHashOf;
    /// @notice The metadata URI given at launch. Written once; the token shows it as contractURI().
    mapping(address token => string) public metadataURIOf;

    /// @dev raiseTarget is the exact amount this pool raises: the configured target up to 0.1 %, because prices snap to ticks.
    event Launched(
        address indexed token,
        address indexed creator,
        address indexed quote,
        PoolId poolId,
        address payout,
        uint24 feePpm,
        uint24 creatorFeePpm,
        uint24 padFeePpm,
        uint256 raiseTarget,
        string name,
        string symbol,
        string metadataURI
    );
    event OpeningBuy(address indexed token, address indexed creator, uint256 quoteIn, uint256 tokensOut);
    event QuoteUpdated(address indexed quote, bool enabled, uint8 decimals, uint256 target);
    event FeeTierUpdated(uint24 feePpm, uint24 padFeePpm);
    event TreasuryUpdated(address treasury);
    event LaunchesPaused(bool paused);
    /// @dev Emitted just before Launched when the pair asset is not on our list.
    event UnlistedPair(address indexed token, address indexed quote, uint256 target);
    event UnlistedPairsOpen(bool open);
    event HolderRewardsOpen(bool open);
    event PairRefused(address indexed asset, bool refused);
    event OwnershipTransferStarted(address indexed from, address indexed to);
    event OwnershipTransferred(address indexed from, address indexed to);

    error NotOwner();
    error NotPoolManager();
    error ZeroAddress();
    error LaunchesArePaused();
    error QuoteNotAllowed();
    /// @dev The unlisted asset keeps part of a transfer, or the target is out of bounds.
    error UnfitPair();
    error TermsChanged();
    error InvalidName();
    error InvalidSymbol();
    error InvalidMetadata();
    error InvalidFeeTier();
    error InvalidQuoteConfig();
    error WrongValue();
    error OpeningBuySlippage(uint256 out, uint256 min);
    error OpeningBuyTooLarge(uint256 out, uint256 max);
    error NoValidAddress();
    error WrongLink();
    error HolderRewardsClosed();
    error InvalidPayoutData();
    error InvalidHolderShare();
    error PayoutMismatch(address expected, address made);

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    /// @param hookSalt CREATE2 salt that gives the hook an address carrying its permission bits (mined off-chain).
    /// @param _splitterFactory Deployed before, for the hook address known in advance: a wrong one reverts here.
    constructor(
        IPoolManager _poolManager,
        address _owner,
        address _treasury,
        bytes32 hookSalt,
        ISplitterFactory _splitterFactory,
        RewardsTokenDeployer _rewardsTokenDeployer
    ) {
        if (_owner == address(0) || _treasury == address(0)) revert ZeroAddress();
        poolManager = _poolManager;
        hook = new PadHook{salt: hookSalt}(_poolManager);
        if (
            _splitterFactory.hook() != address(hook) || _splitterFactory.poolManager() != address(_poolManager)
                || address(_rewardsTokenDeployer).codehash != REWARDS_DEPLOYER_CODEHASH
        ) revert WrongLink();
        splitterFactory = _splitterFactory;
        rewardsTokenDeployer = _rewardsTokenDeployer;
        owner = _owner;
        treasury = _treasury;
        launchesPaused = true;
        emit LaunchesPaused(true);
        emit OwnershipTransferred(address(0), _owner);
        emit TreasuryUpdated(_treasury);
        _setFeeTier(NO_TAX_FEE_PPM, 2_500);
        _setFeeTier(5_000, 2_500);
        _setFeeTier(10_000, 2_500);
        _setFeeTier(15_000, 3_000);
        _setFeeTier(20_000, 4_000);
    }

    // ------------------------------------------------------------------ launch

    /// @notice Launches a token. With an opening buy, send exactly `openingBuy` as value for OKB, or approve this contract for
    ///         an ERC20 pair. The opening tokens go to the caller.
    function launch(LaunchParams calldata p) external payable nonReentrant returns (address token) {
        if (launchesPaused) revert LaunchesArePaused();
        if (!TokenText.isName(bytes(p.name))) revert InvalidName();
        if (!TokenText.isTicker(bytes(p.symbol))) revert InvalidSymbol();
        if (bytes(p.metadataURI).length > 512) revert InvalidMetadata();
        uint24 padFee = padFeeOf[p.feePpm];
        if (padFee == 0) revert InvalidFeeTier();
        if (p.holderBps > 0 && !holderRewardsOpen) revert HolderRewardsClosed();
        if (isRefusedPair[p.quote]) revert QuoteNotAllowed();
        Quote storage q = quotes[p.quote];
        if (p.unlistedPair == q.listed) revert TermsChanged();
        if (q.listed && !q.enabled) revert QuoteNotAllowed(); // a closed pair stays listed: it cannot pass as an unlisted one
        if (padFee != p.padFeePpm || (q.listed && q.target != p.target)) revert TermsChanged();
        if (msg.value != (p.quote == address(0) ? p.openingBuy : 0)) revert WrongValue();
        if (p.unlistedPair) _checkUnlisted(p.quote, p.target);

        bytes32 salt;
        (token, salt) = _findToken(msg.sender, p.salt, p.name, p.symbol, p.quote, p.holderBps);
        address payout = _payout(p, token);
        if (p.holderBps == 0) new PadToken{salt: salt}(p.name, p.symbol, address(hook));
        else rewardsTokenDeployer.deploy(salt, p.name, p.symbol, address(hook), address(poolManager), p.holderBps);
        creatorOf[token] = msg.sender;
        termsHashOf[token] = keccak256(abi.encode(p));
        metadataURIOf[token] = p.metadataURI;
        unchecked {
            ++launchCount;
        }
        (PoolId id, uint256 raiseTarget) = hook.open(token, p.quote, payout, p.feePpm, padFee, p.target, p.guardSeconds);
        if (p.unlistedPair) {
            isUnlistedPair[token] = true;
            emit UnlistedPair(token, p.quote, p.target);
        }
        emit Launched(
            token,
            msg.sender,
            p.quote,
            id,
            payout,
            p.feePpm,
            p.feePpm - padFee,
            padFee,
            raiseTarget,
            p.name,
            p.symbol,
            p.metadataURI
        );

        if (p.openingBuy > 0) {
            uint256 out =
                abi.decode(poolManager.unlock(abi.encode(p.quote, token, msg.sender, p.openingBuy)), (uint256));
            if (out < p.minOpeningTokens) revert OpeningBuySlippage(out, p.minOpeningTokens);
            if (out > MAX_OPENING_TOKENS) revert OpeningBuyTooLarge(out, MAX_OPENING_TOKENS);
            emit OpeningBuy(token, msg.sender, p.openingBuy, out);
        }
    }

    /// @dev What can be checked of an asset nobody reviewed: it is a contract, not one of ours, the target is within our
    ///      bounds and its supply, and one part in 10,000 of the target makes the trip caller, PoolManager, caller
    ///      without losing a unit. The caller needs that amount and an approval. It proves nothing about tomorrow: the asset can
    ///      still be frozen, taxed or emptied by its author, which hurts the launches made against it and no other.
    function _checkUnlisted(address quote, uint256 target) private {
        if (
            !unlistedPairsOpen || quote.code.length == 0 || quote == address(poolManager) || quote == address(hook)
                || quote == address(this) || quote == address(splitterFactory)
        ) revert QuoteNotAllowed();
        if (target < MIN_TARGET || target > MAX_TARGET || target > ERC20(quote).totalSupply()) revert UnfitPair();
        poolManager.unlock(abi.encode(quote, address(0), msg.sender, target / 10_000));
    }

    function _roundTrip(ERC20 asset, address who, uint256 amount) private {
        uint256 before = asset.balanceOf(who);
        poolManager.sync(Currency.wrap(address(asset)));
        asset.safeTransferFrom(who, address(poolManager), amount);
        if (poolManager.settle() != amount) revert UnfitPair();
        poolManager.take(Currency.wrap(address(asset)), who, amount);
        if (asset.balanceOf(who) != before) revert UnfitPair();
    }

    /// @dev With payoutData, the fixed splitter factory makes the payout address. It must be the one the creator signed, and
    ///      the token must have exactly the holders' share in it, none for a plain token. That factory calls neither the token,
    ///      nor the hook, nor an address in the data.
    function _payout(LaunchParams calldata p, address token) private returns (address made) {
        if (p.feePpm == NO_TAX_FEE_PPM) {
            if (p.holderBps != 0) revert InvalidHolderShare();
            if (p.payoutData.length != 0) revert InvalidPayoutData();
            if (p.payout != address(0) && p.payout != treasury) revert PayoutMismatch(treasury, p.payout);
            return treasury;
        }
        if (p.payoutData.length == 0) {
            // The token as payout could never take the fees out.
            if (p.holderBps > 0 || p.payout == token) revert InvalidHolderShare();
            return p.payout == address(0) ? msg.sender : p.payout;
        }
        if (p.payoutData.length > 1024) revert InvalidPayoutData();
        made = splitterFactory.createFor(token, msg.sender, p.payoutData);
        if (made != p.payout || made.code.length == 0) revert PayoutMismatch(p.payout, made);
        if (ISplitter(made).shareOf(token) != p.holderBps) revert InvalidHolderShare();
    }

    /// @dev The opening buy: an ordinary swap through the hook, with the ordinary fee. Pays first, so that the swap uses what
    ///      the PoolManager really received.
    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        if (msg.sender != address(poolManager)) revert NotPoolManager();
        (address quote, address token, address buyer, uint256 amount) =
            abi.decode(data, (address, address, address, uint256));
        if (token == address(0)) {
            _roundTrip(ERC20(quote), buyer, amount);
            return "";
        }
        PoolKey memory key = PadCurve.keyOf(quote, token, address(hook));
        uint256 paid;
        poolManager.sync(key.currency0); // for OKB too: another asset left synced in this transaction would make settle revert
        if (quote == address(0)) {
            paid = poolManager.settle{value: amount}();
        } else {
            ERC20(quote).safeTransferFrom(buyer, address(poolManager), amount);
            paid = poolManager.settle();
        }
        BalanceDelta d = poolManager.swap(
            key,
            SwapParams({zeroForOne: true, amountSpecified: -int256(paid), sqrtPriceLimitX96: TickMath.MIN_SQRT_PRICE + 1}),
            ""
        );
        uint256 out = uint256(uint128(d.amount1()));
        if (out > 0) poolManager.take(key.currency1, buyer, out);
        return abi.encode(out);
    }

    /// @notice The address launch() will give the token, for the same caller, salt, name, symbol, pair and holder
    ///         share. Reverts with NoValidAddress for some salts when the pair's address is very high: take another salt.
    function predictToken(
        address creator,
        bytes32 salt,
        string calldata name,
        string calldata symbol,
        address quote,
        uint16 holderBps
    ) external view returns (address token) {
        (token,) = _findToken(creator, salt, name, symbol, quote, holderBps);
    }

    /// @dev Tries salts until the token sorts above the quote, so that the quote is currency0 in every pool. The salt includes
    ///      the creator, so nobody can take an address by sending the same launch first.
    function _findToken(
        address creator,
        bytes32 userSalt,
        string calldata name,
        string calldata symbol,
        address quote,
        uint16 holderBps
    ) private view returns (address token, bytes32 salt) {
        bool plain = holderBps == 0;
        address maker = plain ? address(this) : address(rewardsTokenDeployer);
        bytes32 initHash = plain
            ? keccak256(abi.encodePacked(type(PadToken).creationCode, abi.encode(name, symbol, address(hook))))
            : rewardsTokenDeployer.initCodeHash(
                address(this), name, symbol, address(hook), address(poolManager), holderBps
            );
        for (uint256 i; i < 256; ++i) {
            salt = keccak256(abi.encode(creator, userSalt, i));
            // The deployer contract adds its caller, this contract, to the salt.
            bytes32 used = plain ? salt : keccak256(abi.encode(address(this), salt));
            token = address(uint160(uint256(keccak256(abi.encodePacked(bytes1(0xff), maker, used, initHash)))));
            if (token > quote) return (token, salt);
        }
        revert NoValidAddress();
    }

    /// @notice Every pair asset ever listed, enabled or not.
    function quoteList() external view returns (address[] memory) {
        return _quoteList;
    }

    // ------------------------------------------------------------------ owner (future launches only)

    /// @notice Lists a pair asset or changes its target. Only plain ERC20s: exact transfers, no rebasing (use the wrapped
    ///         xStocks, not the rebasing ones).
    function setQuote(address quote, bool enabled, uint256 target) external onlyOwner {
        _setQuote(quote, enabled, target);
    }

    /// @notice setQuote for several pairs, all or nothing. `list` in rising order, which excludes doubles. `decimals` are the
    ///         ones the targets were computed with; a pair with others reverts.
    function setQuotes(
        address[] calldata list,
        bool[] calldata enabled,
        uint256[] calldata targets,
        uint8[] calldata decimals
    ) external onlyOwner {
        uint256 n = list.length;
        if (n != enabled.length || n != targets.length || n != decimals.length) revert InvalidQuoteConfig();
        for (uint256 i; i < n; ++i) {
            if (i > 0 && list[i] <= list[i - 1]) revert InvalidQuoteConfig();
            _setQuote(list[i], enabled[i], targets[i]);
            if (quotes[list[i]].decimals != decimals[i]) revert InvalidQuoteConfig();
        }
    }

    function _setQuote(address quote, bool enabled, uint256 target) private {
        Quote storage q = quotes[quote];
        if (q.listed && !enabled) {
            // Closing never calls the asset, which may no longer answer, and keeps what was stored.
            q.enabled = false;
            emit QuoteUpdated(quote, false, q.decimals, q.target);
            return;
        }
        if (target < MIN_TARGET || target > MAX_TARGET) revert InvalidQuoteConfig();
        // Leaves at least 1 address in 4096 above the quote. For the highest pairs 256 tries may not find one: the caller
        // sees it with predictToken() and takes another salt.
        if (uint160(quote) >= uint160(0xFFF0) << 144) revert InvalidQuoteConfig();
        uint8 decimals = 18;
        if (quote != address(0)) {
            if (quote.code.length == 0) revert InvalidQuoteConfig();
            decimals = ERC20(quote).decimals();
        }
        if (!q.listed) {
            q.listed = true;
            _quoteList.push(quote);
        }
        q.enabled = enabled;
        q.decimals = decimals;
        q.target = target;
        emit QuoteUpdated(quote, enabled, decimals, target);
    }

    /// @notice Enables an approved fee tier at its fixed split, or disables that tier with 0.
    function setFeeTier(uint24 feePpm, uint24 padFeePpm) external onlyOwner {
        _setFeeTier(feePpm, padFeePpm);
    }

    function _setFeeTier(uint24 feePpm, uint24 padFeePpm) private {
        uint24 approved;
        if (feePpm == NO_TAX_FEE_PPM || feePpm == 5_000 || feePpm == 10_000) approved = 2_500;
        else if (feePpm == 15_000) approved = 3_000;
        else if (feePpm == MAX_FEE_PPM) approved = 4_000;
        else revert InvalidFeeTier();
        if (padFeePpm != 0 && padFeePpm != approved) revert InvalidFeeTier();
        padFeeOf[feePpm] = padFeePpm;
        emit FeeTierUpdated(feePpm, padFeePpm);
    }

    function setTreasury(address to) external onlyOwner {
        if (to == address(0)) revert ZeroAddress();
        treasury = to;
        emit TreasuryUpdated(to);
    }

    function setLaunchesPaused(bool paused) external onlyOwner {
        launchesPaused = paused;
        emit LaunchesPaused(paused);
    }

    /// @notice Opens or stops new launches against unlisted assets. Never touches listed pairs or existing launches.
    function setUnlistedPairsOpen(bool open) external onlyOwner {
        unlistedPairsOpen = open;
        emit UnlistedPairsOpen(open);
    }

    /// @notice Opens or stops new launches with holder rewards. Never touches the tokens, rewards and claims that exist.
    function setHolderRewardsOpen(bool open) external onlyOwner {
        holderRewardsOpen = open;
        emit HolderRewardsOpen(open);
    }

    /// @notice Refuses assets for future launches, listed or not, or stops refusing them. Calls none of them.
    function setRefusedPairs(address[] calldata assets, bool refused) external onlyOwner {
        for (uint256 i; i < assets.length; ++i) {
            isRefusedPair[assets[i]] = refused;
            emit PairRefused(assets[i], refused);
        }
    }

    function transferOwnership(address to) external onlyOwner {
        pendingOwner = to;
        emit OwnershipTransferStarted(msg.sender, to);
    }

    function acceptOwnership() external {
        if (msg.sender != pendingOwner) revert NotOwner();
        emit OwnershipTransferred(owner, msg.sender);
        owner = msg.sender;
        pendingOwner = address(0);
    }
}
