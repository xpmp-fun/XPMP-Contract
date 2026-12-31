// PadHook: the heart of the pad. One Uniswap v4 pool per launch, from the first block, with this hook as the only liquidity owner. It places the whole supply as a bonding curve plus an upper position, charges the launch's fee on every swap in the pair asset, and in the very swap that sells out the curve moves the raised quote into a permanent position, which makes the pool one uniform full range. There is no function that takes liquidity out, no owner, no upgrade. Creator and pad fees wait here as PoolManager claims until claimed. Exports contract PadHook.
// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {IPoolManager} from "v4-core/interfaces/IPoolManager.sol";
import {IHooks} from "v4-core/interfaces/IHooks.sol";
import {IUnlockCallback} from "v4-core/interfaces/callback/IUnlockCallback.sol";
import {Hooks} from "v4-core/libraries/Hooks.sol";
import {TickMath} from "v4-core/libraries/TickMath.sol";
import {SqrtPriceMath} from "v4-core/libraries/SqrtPriceMath.sol";
import {SafeCast} from "v4-core/libraries/SafeCast.sol";
import {StateLibrary} from "v4-core/libraries/StateLibrary.sol";
import {PoolKey} from "v4-core/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "v4-core/types/PoolId.sol";
import {Currency, CurrencyLibrary} from "v4-core/types/Currency.sol";
import {BalanceDelta, BalanceDeltaLibrary} from "v4-core/types/BalanceDelta.sol";
import {BeforeSwapDelta, BeforeSwapDeltaLibrary, toBeforeSwapDelta} from "v4-core/types/BeforeSwapDelta.sol";
import {ModifyLiquidityParams, SwapParams} from "v4-core/types/PoolOperation.sol";
import {ERC20} from "solmate/src/tokens/ERC20.sol";

import {PadCurve} from "./libraries/PadCurve.sol";
import {LiquidityAmounts} from "./libraries/LiquidityAmounts.sol";
import {TransientLock} from "./libraries/TransientLock.sol";

interface IPadTreasury {
    function treasury() external view returns (address);
}

contract PadHook is IHooks, IUnlockCallback, TransientLock {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;
    using BalanceDeltaLibrary for BalanceDelta;
    using CurrencyLibrary for Currency;
    using SafeCast for uint256;

    /// @notice Fee rates are in millionths of the traded quote amount (10000 = 1 %).
    uint256 public constant PPM = 1_000_000;
    uint256 public constant MAX_FEE_PPM = 20_000;
    address public constant DEAD = 0x000000000000000000000000000000000000dEaD;

    struct Launch {
        address quote; // address(0) = OKB
        uint24 feePpm; // total fee
        uint24 padFeePpm; // the pad's part of it; the rest is the creator's
        int24 startTick;
        int24 targetTick;
        bool migrated;
        address payout; // zero = unknown token
        uint128 curveLiquidity; // 0 once migrated
        uint128 upperLiquidity;
        uint128 lowerLiquidity; // 0 until migrated
        uint256 creatorFees; // not claimed yet
    }

    struct Guard {
        uint40 startsAt;
        uint40 endsAt;
        uint160 fromSqrtPriceX96; // where the line starts; it ends at the target price
    }

    /// @notice The opening limit lasts at most 2 minutes.
    uint256 public constant MAX_GUARD_SECONDS = 120;
    /// @notice Smallest units that every claim leaves in the fees owed, per token and per pair asset of the pad.
    uint256 public constant CLAIM_RESERVE = 1;
    /// @notice Tokens (0.5 % of supply) that everybody together may buy from the first second, on top of the opening buy.
    uint256 public constant OPENING_ALLOWANCE = 5_000_000 ether;

    IPoolManager public immutable poolManager;
    address public immutable factory;

    mapping(address token => Launch) private _launches;
    /// @notice The pad's unclaimed fees, per pair asset.
    mapping(address quote => uint256) public padFees;
    /// @notice Optional opening limit of a launch, chosen by its creator and fixed: between the two times, what everybody
    ///         together holds of the curve may only grow in a straight line, from the opening buy plus OPENING_ALLOWANCE to
    ///         the whole curve. Zeros = none.
    mapping(address token => Guard) public guardOf;
    /// @notice Address proposed as the next payout of a token, until it accepts. Zero = none.
    mapping(address token => address) public pendingPayout;

    event PoolOpened(
        address indexed token, PoolId indexed poolId, uint128 curveLiquidity, uint128 upperLiquidity, uint256 raiseTarget
    );
    /// @dev quoteAmount is what the trader paid (buy, fee included) or received (sell, fee deducted). `trader` is tx.origin and
    ///      only informative; `sender` is the router. `raised` is the quote held by the curve after the trade, or the raised
    ///      total once migrated.
    event Trade(
        address indexed token,
        address indexed trader,
        address sender,
        bool isBuy,
        uint256 quoteAmount,
        uint256 tokenAmount,
        uint256 creatorFee,
        uint256 padFee,
        uint160 sqrtPriceX96,
        uint256 raised
    );
    event CurveCompleted(address indexed token, PoolId indexed poolId, uint256 raised);
    event Migrated(address indexed token, PoolId indexed poolId, uint256 quoteLocked, uint256 tokensLocked, uint128 liquidity);
    event CreatorFeesClaimed(address indexed token, address indexed payout, address indexed quote, address to, uint256 amount);
    event PadFeesClaimed(address indexed quote, address indexed to, uint256 amount);
    event OpeningGuardSet(address indexed token, uint256 startsAt, uint256 endsAt);
    event PayoutProposed(address indexed token, address indexed from, address indexed to);
    event PayoutChanged(address indexed token, address indexed from, address indexed to);

    error NotPoolManager();
    error NotFactory();
    error UnknownToken();
    error InvalidFee();
    error ZeroAddress();
    error NotPayout();
    error NothingToClaim();
    error PoolNotAllowed();
    error LiquidityNotAllowed();
    error DonationNotAllowed();
    error PartialFillNotSupported();
    error BelowStartPrice();
    /// @dev The buy takes more than the opening limit allows now. The same buy alone would pass at `retryAt`.
    error OpeningLimit(uint256 retryAt);
    error InvalidGuard();
    error HookNotImplemented();

    modifier onlyPoolManager() {
        if (msg.sender != address(poolManager)) revert NotPoolManager();
        _;
    }

    constructor(IPoolManager _poolManager) {
        poolManager = _poolManager;
        factory = msg.sender;
        Hooks.validateHookPermissions(
            IHooks(address(this)),
            Hooks.Permissions({
                beforeInitialize: true,
                afterInitialize: false,
                beforeAddLiquidity: true,
                afterAddLiquidity: false,
                beforeRemoveLiquidity: false,
                afterRemoveLiquidity: false,
                beforeSwap: true,
                afterSwap: true,
                beforeDonate: true,
                afterDonate: false,
                beforeSwapReturnDelta: true,
                afterSwapReturnDelta: true,
                afterAddLiquidityReturnDelta: false,
                afterRemoveLiquidityReturnDelta: false
            })
        );
    }

    // ------------------------------------------------------------------ launch

    /// @notice Factory only. Opens the pool of a token whose whole supply was just minted here.
    function open(
        address token,
        address quote,
        address payout,
        uint24 feePpm,
        uint24 padFeePpm,
        uint256 target,
        uint256 guardSeconds
    )
        external
        nonReentrant
        returns (PoolId id, uint256 raiseTarget)
    {
        if (msg.sender != factory) revert NotFactory();
        if (payout == address(0)) revert ZeroAddress();
        if (feePpm > MAX_FEE_PPM || padFeePpm > feePpm) revert InvalidFee();
        if (guardSeconds > MAX_GUARD_SECONDS) revert InvalidGuard();
        (int24 startTick, int24 targetTick) = PadCurve.ticksOf(target);
        (uint128 curve, uint128 upper) = PadCurve.liquidityOf(startTick, targetTick);

        Launch storage l = _launches[token];
        l.quote = quote;
        l.feePpm = feePpm;
        l.padFeePpm = padFeePpm;
        l.startTick = startTick;
        l.targetTick = targetTick;
        l.payout = payout;
        l.curveLiquidity = curve;
        l.upperLiquidity = upper;

        PoolKey memory key = PadCurve.keyOf(quote, token, address(this));
        id = key.toId();
        poolManager.initialize(key, TickMath.getSqrtPriceAtTick(startTick));
        poolManager.unlock(abi.encode(true, abi.encode(token)));

        // Liquidity rounding leaves a few billionths of a token.
        uint256 dust = ERC20(token).balanceOf(address(this));
        if (dust > 0) ERC20(token).transfer(DEAD, dust);
        raiseTarget = _raised(l, TickMath.getSqrtPriceAtTick(targetTick));
        emit PoolOpened(token, id, curve, upper, raiseTarget);
        if (guardSeconds > 0) {
            guardOf[token] = Guard(uint40(block.timestamp), uint40(block.timestamp + guardSeconds), 0);
            _startGuard(token, l, TickMath.getSqrtPriceAtTick(startTick));
            emit OpeningGuardSet(token, block.timestamp, block.timestamp + guardSeconds);
        }
    }

    function _placeSupply(address token) private {
        Launch storage l = _launches[token];
        PoolKey memory key = PadCurve.keyOf(l.quote, token, address(this));
        BalanceDelta a = _modify(key, l.targetTick, l.startTick, int256(uint256(l.curveLiquidity)));
        BalanceDelta b = _modify(key, PadCurve.MIN_TICK, l.targetTick, int256(uint256(l.upperLiquidity)));
        poolManager.sync(key.currency1);
        ERC20(token).transfer(address(poolManager), uint256(-(int256(a.amount1()) + b.amount1())));
        poolManager.settle();
    }

    // ------------------------------------------------------------------ swaps

    /// @dev When the quote is the specified amount, the fee has to be set before the swap:
    ///      buy with an exact quote input = fee out of the input; sell for an exact quote output = fee added to the output.
    function beforeSwap(address, PoolKey calldata key, SwapParams calldata params, bytes calldata)
        external
        view
        onlyPoolManager
        returns (bytes4, BeforeSwapDelta, uint24)
    {
        if (params.zeroForOne != (params.amountSpecified < 0)) {
            return (IHooks.beforeSwap.selector, BeforeSwapDeltaLibrary.ZERO_DELTA, 0);
        }
        uint256 fee = _specifiedFee(params.amountSpecified, _launches[Currency.unwrap(key.currency1)].feePpm);
        return (IHooks.beforeSwap.selector, toBeforeSwapDelta(fee.toInt128(), 0), 0);
    }

    /// @dev Books the fee, then migrates if this swap sold out the curve. In the two cases beforeSwap leaves alone, the quote
    ///      is the unspecified amount: sell of an exact token input = fee out of the output; buy of an exact token output =
    ///      fee added to the input.
    function afterSwap(address sender, PoolKey calldata key, SwapParams calldata params, BalanceDelta delta, bytes calldata)
        external
        onlyPoolManager
        returns (bytes4, int128)
    {
        address token = Currency.unwrap(key.currency1);
        Launch storage l = _launches[token];
        bool isBuy = params.zeroForOne;
        bool quoteSpecified = isBuy == (params.amountSpecified < 0);
        uint256 poolQuote = _abs(delta.amount0());
        uint256 fee;
        if (quoteSpecified) {
            fee = _specifiedFee(params.amountSpecified, l.feePpm);
            uint256 expected = isBuy ? uint256(-params.amountSpecified) - fee : uint256(params.amountSpecified) + fee;
            // The fee was set on the full amount: a swap stopped early by a price limit would overpay it.
            if (poolQuote != expected) revert PartialFillNotSupported();
        } else {
            fee = isBuy ? poolQuote * l.feePpm / (PPM - l.feePpm) : poolQuote * l.feePpm / PPM;
        }
        uint256 padFee = _bookFee(l, key.currency0, fee);

        (uint160 sqrtPriceX96,,,) = poolManager.getSlot0(key.toId());
        if (!l.migrated) {
            // Below the start price there is no liquidity: a free swap could push the displayed price to zero.
            if (sqrtPriceX96 > TickMath.getSqrtPriceAtTick(l.startTick)) revert BelowStartPrice();
            // Buys only, whoever the buyer or router is. The factory swaps only for the opening buy, inside launch().
            if (isBuy) {
                if (sender == factory) _startGuard(token, l, sqrtPriceX96);
                else _checkGuard(token, l, sqrtPriceX96);
            }
            if (sqrtPriceX96 <= TickMath.getSqrtPriceAtTick(l.targetTick)) _migrate(token, l, key);
        }
        emit Trade(
            token,
            tx.origin,
            sender,
            isBuy,
            isBuy ? poolQuote + fee : poolQuote - fee,
            _abs(delta.amount1()),
            fee - padFee,
            padFee,
            sqrtPriceX96,
            _raised(l, sqrtPriceX96)
        );
        return (IHooks.afterSwap.selector, quoteSpecified ? int128(0) : fee.toInt128());
    }

    function _specifiedFee(int256 amountSpecified, uint256 feePpm) private pure returns (uint256) {
        return amountSpecified < 0
            ? uint256(-amountSpecified) * feePpm / PPM
            : uint256(amountSpecified) * feePpm / (PPM - feePpm);
    }

    /// @dev Keeps the fee as ERC-6909 claims, so that a swap never moves the pair asset to a third party. The pad's part is
    ///      rounded down, in the creator's favour.
    function _bookFee(Launch storage l, Currency quote, uint256 fee) private returns (uint256 padFee) {
        if (fee == 0) return 0;
        padFee = fee * l.padFeePpm / l.feePpm;
        l.creatorFees += fee - padFee;
        padFees[l.quote] += padFee;
        poolManager.mint(address(this), quote.toId(), fee);
    }

    // ------------------------------------------------------------------ opening limit

    /// @dev Tokens sold by the curve are proportional to the fall of the square root price, so a straight line in that price
    ///      is a straight line in tokens held by everybody but the pool. Sells give room back.
    ///      Every rounding is against the buyer. The line reaches the target price at endsAt only, so no launch can migrate
    ///      before.
    function _checkGuard(address token, Launch storage l, uint160 sqrtPriceX96) private view {
        Guard memory g = guardOf[token];
        if (block.timestamp >= g.endsAt) return;
        if (sqrtPriceX96 < _guardPrice(l, g)) revert OpeningLimit(_allowedFrom(l, g, sqrtPriceX96));
    }

    /// @dev Starts the line OPENING_ALLOWANCE above the price given: the start price, then the one after the opening buy.
    function _startGuard(address token, Launch storage l, uint160 sqrtPriceX96) private {
        Guard storage g = guardOf[token];
        if (g.endsAt == 0) return;
        uint256 allowance = (OPENING_ALLOWANCE << 96) / l.curveLiquidity;
        uint256 target = TickMath.getSqrtPriceAtTick(l.targetTick);
        g.fromSqrtPriceX96 = uint160(sqrtPriceX96 > target + allowance ? sqrtPriceX96 - allowance : target);
    }

    /// @dev Lowest square root price (highest token price) a buy may reach now. Only while the guard runs.
    function _guardPrice(Launch storage l, Guard memory g) private view returns (uint160) {
        uint256 from = g.fromSqrtPriceX96;
        uint256 span = from - TickMath.getSqrtPriceAtTick(l.targetTick);
        return uint160(from - span * (block.timestamp - g.startsAt) / (g.endsAt - g.startsAt));
    }

    /// @dev First second at which a buy may end at this price.
    function _allowedFrom(Launch storage l, Guard memory g, uint160 sqrtPriceX96) private view returns (uint256) {
        uint256 from = g.fromSqrtPriceX96;
        uint256 target = TickMath.getSqrtPriceAtTick(l.targetTick);
        if (sqrtPriceX96 >= from) return g.startsAt;
        if (sqrtPriceX96 <= target) return g.endsAt;
        uint256 span = from - target;
        return g.startsAt + ((from - sqrtPriceX96) * (g.endsAt - g.startsAt) + span - 1) / span;
    }

    // ------------------------------------------------------------------ migration

    /// @dev Runs inside the swap that sold out the curve. At or past the target price the curve holds only the raised quote,
    ///      and the new range [target, MAX] is entirely on the quote's side: the deposit is the same whatever the current
    ///      price, so nothing can be gained by pushing it. No asset leaves the PoolManager.
    function _migrate(address token, Launch storage l, PoolKey calldata key) private {
        BalanceDelta out = _modify(key, l.targetTick, l.startTick, -int256(uint256(l.curveLiquidity)));
        uint256 raised = uint256(uint128(out.amount0()));
        uint160 sqrtTarget = TickMath.getSqrtPriceAtTick(l.targetTick);
        uint128 lower = LiquidityAmounts.getLiquidityForAmount0(
            sqrtTarget, TickMath.getSqrtPriceAtTick(PadCurve.MAX_TICK), raised
        );
        BalanceDelta put = _modify(key, l.targetTick, PadCurve.MAX_TICK, int256(uint256(lower)));
        uint256 locked = uint256(uint128(-put.amount0()));

        l.migrated = true;
        l.curveLiquidity = 0;
        l.lowerLiquidity = lower;
        uint256 dust = raised - locked; // a few units that liquidity rounding cannot place
        if (dust > 0) {
            if (l.padFeePpm == l.feePpm) padFees[l.quote] += dust;
            else l.creatorFees += dust;
            poolManager.mint(address(this), key.currency0.toId(), dust);
        }
        uint256 tokensLocked = SqrtPriceMath.getAmount1Delta(
            TickMath.getSqrtPriceAtTick(PadCurve.MIN_TICK), sqrtTarget, l.upperLiquidity, false
        );
        emit CurveCompleted(token, key.toId(), raised);
        emit Migrated(token, key.toId(), locked, tokensLocked, lower);
    }

    function _modify(PoolKey memory key, int24 lower, int24 upper, int256 delta) private returns (BalanceDelta total) {
        (total,) = poolManager.modifyLiquidity(
            key, ModifyLiquidityParams({tickLower: lower, tickUpper: upper, liquidityDelta: delta, salt: 0}), ""
        );
    }

    // ------------------------------------------------------------------ fees

    /// @notice Sends the creator fees of `tokens` to their payout addresses. Anyone can call. Empty ones are skipped.
    function claim(address[] calldata tokens) external nonReentrant {
        bool any;
        for (uint256 i; i < tokens.length; ++i) {
            address payout = _get(tokens[i]).payout;
            if (_claim(tokens[i], payout, payout)) any = true;
        }
        if (!any) revert NothingToClaim();
    }

    /// @notice Sends the caller's own creator fees on `tokens` to another address, if its payout address cannot receive.
    function claimTo(address[] calldata tokens, address to) external nonReentrant {
        if (to == address(0)) revert ZeroAddress();
        bool any;
        for (uint256 i; i < tokens.length; ++i) {
            if (_get(tokens[i]).payout != msg.sender) revert NotPayout();
            if (_claim(tokens[i], msg.sender, to)) any = true;
        }
        if (!any) revert NothingToClaim();
    }

    function _claim(address token, address payout, address to) private returns (bool) {
        Launch storage l = _launches[token];
        uint256 amount = _claimable(l.creatorFees);
        if (amount == 0) return false;
        l.creatorFees = CLAIM_RESERVE;
        emit CreatorFeesClaimed(token, payout, l.quote, to, amount);
        poolManager.unlock(abi.encode(false, abi.encode(l.quote, to, amount)));
        return true;
    }

    /// @notice Sends the pad's fees in `quote` to the treasury. Anyone can call.
    function claimPad(address quote) external nonReentrant returns (uint256 amount) {
        amount = _claimable(padFees[quote]);
        if (amount == 0) revert NothingToClaim();
        padFees[quote] = CLAIM_RESERVE;
        address to = IPadTreasury(factory).treasury();
        emit PadFeesClaimed(quote, to, amount);
        poolManager.unlock(abi.encode(false, abi.encode(quote, to, amount)));
    }

    /// @notice The payout address proposes another one; zero cancels. Nothing moves until acceptPayout(), so a mistyped
    ///         address loses nothing. Nobody else can propose: a payout set to a contract without this call is final.
    function setPayout(address token, address to) external {
        if (msg.sender != _get(token).payout) revert NotPayout();
        pendingPayout[token] = to;
        emit PayoutProposed(token, msg.sender, to);
    }

    /// @notice The proposed address takes over, with the fees not claimed yet.
    function acceptPayout(address token) external {
        Launch storage l = _get(token);
        if (msg.sender != pendingPayout[token]) revert NotPayout();
        address from = l.payout;
        l.payout = msg.sender;
        delete pendingPayout[token];
        emit PayoutChanged(token, from, msg.sender);
    }

    /// @dev The PoolManager only calls back the contract that called unlock(): open() and the claims above.
    function unlockCallback(bytes calldata raw) external onlyPoolManager returns (bytes memory) {
        (bool opening, bytes memory data) = abi.decode(raw, (bool, bytes));
        if (opening) {
            _placeSupply(abi.decode(data, (address)));
        } else {
            (address quote, address to, uint256 amount) = abi.decode(data, (address, address, uint256));
            poolManager.burn(address(this), Currency.wrap(quote).toId(), amount);
            poolManager.take(Currency.wrap(quote), to, amount);
        }
        return "";
    }

    // ------------------------------------------------------------------ views

    function launchOf(address token) external view returns (Launch memory) {
        return _get(token);
    }

    function poolKeyOf(address token) public view returns (PoolKey memory) {
        return PadCurve.keyOf(_get(token).quote, token, address(this));
    }

    function poolIdOf(address token) external view returns (PoolId) {
        return poolKeyOf(token).toId();
    }

    /// @dev Claims leave one unit behind, still owed and still held: emptied storage would make the next trade cost more gas
    ///      than a wallet estimated just before the claim, and its sale could fail.
    function _claimable(uint256 owed) private pure returns (uint256) {
        return owed > CLAIM_RESERVE ? owed - CLAIM_RESERVE : 0;
    }

    /// @notice What claimPad() would send to the treasury now. padFees() is the whole amount owed, reserve included.
    function claimablePadOf(address quote) external view returns (uint256) {
        return _claimable(padFees[quote]);
    }

    /// @notice What claim() would send for each token now, in its own pair asset. launchOf().creatorFees is the whole amount
    ///         owed, reserve included.
    function claimableOf(address[] calldata tokens) external view returns (uint256[] memory amounts) {
        amounts = new uint256[](tokens.length);
        for (uint256 i; i < tokens.length; ++i) {
            amounts[i] = _claimable(_launches[tokens[i]].creatorFees);
        }
    }

    /// @notice Live state for the site. `curveTokensLeft` is what remains to buy before the migration.
    function progress(address token)
        external
        view
        returns (uint160 sqrtPriceX96, uint256 raised, uint256 raiseTarget, uint256 curveTokensLeft, bool migrated)
    {
        Launch storage l = _get(token);
        (sqrtPriceX96,,,) = poolManager.getSlot0(PadCurve.keyOf(l.quote, token, address(this)).toId());
        uint160 sqrtTarget = TickMath.getSqrtPriceAtTick(l.targetTick);
        migrated = l.migrated;
        raised = _raised(l, sqrtPriceX96);
        raiseTarget = _raised(l, sqrtTarget);
        if (!migrated) curveTokensLeft = SqrtPriceMath.getAmount1Delta(sqrtTarget, sqrtPriceX96, l.curveLiquidity, false);
    }

    /// @notice What the opening limit still allows, for sites and routers. Not `active`: no limit, ignore the rest.
    ///         A single buy passes up to `maxTokens` (exact output) or `maxQuote` (exact input, fee included), if no other
    ///         trade lands first. When both are 0, others have used all that is open: buys pass again after `buysFrom`.
    function buyLimit(address token)
        external
        view
        returns (bool active, uint256 maxTokens, uint256 maxQuote, uint256 buysFrom, uint256 endsAt)
    {
        Launch storage l = _get(token);
        Guard memory g = guardOf[token];
        if (l.migrated || block.timestamp >= g.endsAt) return (false, 0, 0, 0, 0);
        (uint160 price,,,) = poolManager.getSlot0(PadCurve.keyOf(l.quote, token, address(this)).toId());
        uint160 limit = _guardPrice(l, g);
        active = true;
        buysFrom = _allowedFrom(l, g, price);
        endsAt = g.endsAt;
        if (price > limit) {
            // Uniswap rounds once per range of ticks it crosses, 12 at most on the curve: 16 units keep the figure safe.
            maxTokens = SqrtPriceMath.getAmount1Delta(limit, price, l.curveLiquidity, false);
            maxTokens = maxTokens > 16 ? maxTokens - 16 : 0;
            maxQuote = SqrtPriceMath.getAmount0Delta(limit, price, l.curveLiquidity, false) * PPM / (PPM - l.feePpm);
        }
    }

    /// @dev Quote held by the curve at a price; the locked amount once migrated.
    function _raised(Launch storage l, uint160 sqrtPriceX96) private view returns (uint256) {
        uint160 sqrtTarget = TickMath.getSqrtPriceAtTick(l.targetTick);
        if (l.migrated) {
            return SqrtPriceMath.getAmount0Delta(
                sqrtTarget, TickMath.getSqrtPriceAtTick(PadCurve.MAX_TICK), l.lowerLiquidity, false
            );
        }
        if (sqrtPriceX96 < sqrtTarget) sqrtPriceX96 = sqrtTarget;
        return SqrtPriceMath.getAmount0Delta(sqrtPriceX96, TickMath.getSqrtPriceAtTick(l.startTick), l.curveLiquidity, false);
    }

    function _get(address token) private view returns (Launch storage l) {
        l = _launches[token];
        if (l.payout == address(0)) revert UnknownToken();
    }

    function _abs(int128 x) private pure returns (uint256) {
        return uint256(uint128(x < 0 ? -x : x));
    }

    // ------------------------------------------------------------------ closed doors
    // The PoolManager skips a hook's own calls, so these only ever see other people's.

    function beforeInitialize(address, PoolKey calldata, uint160) external pure returns (bytes4) {
        revert PoolNotAllowed();
    }

    function beforeAddLiquidity(address, PoolKey calldata, ModifyLiquidityParams calldata, bytes calldata)
        external
        pure
        returns (bytes4)
    {
        revert LiquidityNotAllowed();
    }

    function beforeDonate(address, PoolKey calldata, uint256, uint256, bytes calldata) external pure returns (bytes4) {
        revert DonationNotAllowed();
    }

    // Entry points whose permission bits are off: the PoolManager never calls them.

    function afterInitialize(address, PoolKey calldata, uint160, int24) external pure returns (bytes4) {
        revert HookNotImplemented();
    }

    function afterAddLiquidity(address, PoolKey calldata, ModifyLiquidityParams calldata, BalanceDelta, BalanceDelta, bytes calldata)
        external
        pure
        returns (bytes4, BalanceDelta)
    {
        revert HookNotImplemented();
    }

    function beforeRemoveLiquidity(address, PoolKey calldata, ModifyLiquidityParams calldata, bytes calldata)
        external
        pure
        returns (bytes4)
    {
        revert HookNotImplemented();
    }

    function afterRemoveLiquidity(address, PoolKey calldata, ModifyLiquidityParams calldata, BalanceDelta, BalanceDelta, bytes calldata)
        external
        pure
        returns (bytes4, BalanceDelta)
    {
        revert HookNotImplemented();
    }

    function afterDonate(address, PoolKey calldata, uint256, uint256, bytes calldata) external pure returns (bytes4) {
        revert HookNotImplemented();
    }
}
