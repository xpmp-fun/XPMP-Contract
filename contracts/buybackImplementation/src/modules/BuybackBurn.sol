// BuybackBurn: a module that spends creator fees on buying its token in the token's own pool, a little at a time, and sends what it buys to the dead address. It is the payout of a launch, or one recipient of its fee splitter. Anyone can call it, nobody gains by it, nobody can take the money out: no owner, no setting, no upgrade. One per token, made by BuybackBurnFactory. Exports contract BuybackBurn.
// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {IPoolManager} from "v4-core/interfaces/IPoolManager.sol";
import {IUnlockCallback} from "v4-core/interfaces/callback/IUnlockCallback.sol";
import {StateLibrary} from "v4-core/libraries/StateLibrary.sol";
import {TickMath} from "v4-core/libraries/TickMath.sol";
import {PoolKey} from "v4-core/types/PoolKey.sol";
import {PoolIdLibrary} from "v4-core/types/PoolId.sol";
import {Currency} from "v4-core/types/Currency.sol";
import {BalanceDelta, BalanceDeltaLibrary} from "v4-core/types/BalanceDelta.sol";
import {SwapParams} from "v4-core/types/PoolOperation.sol";
import {ERC20} from "solmate/src/tokens/ERC20.sol";
import {SafeTransferLib} from "solmate/src/utils/SafeTransferLib.sol";

import {PadHook} from "../PadHook.sol";
import {FeeSplitter} from "../splitter/FeeSplitter.sol";
import {FeeSplitterFactory} from "../splitter/FeeSplitterFactory.sol";
import {TransientLock} from "../libraries/TransientLock.sol";

/// @dev The parts of release-2 that the first release does not have.
interface IGuards {
    function guardOf(address token) external view returns (uint40 startsAt, uint40 endsAt, uint160 fromSqrtPriceX96);
}

interface IPadLinks {
    function creatorOf(address token) external view returns (address);
    function splitterFactory() external view returns (address);
}

/// @notice Assets are addresses, address(0) = OKB. The pair asset and the pool are read from the hook at each use, because this
///         contract can exist before its launch and its address says nothing about the pair. Before the launch
///         every function reverts, because the hook does not know the token.
contract BuybackBurn is IUnlockCallback, TransientLock {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;
    using BalanceDeltaLibrary for BalanceDelta;

    /// @notice Shortest time between two buybacks.
    uint256 public constant INTERVAL = 10 minutes;
    address public constant DEAD = 0x000000000000000000000000000000000000dEaD;
    uint256 private constant PPM = 1_000_000;
    /// @dev How much the reserve behind the limit may grow from one buyback to the next: 1 %.
    uint256 private constant GROWTH = 101;
    /// @dev Length of the proxy code that comes before the token's address.
    uint256 private constant PROXY_LENGTH = 45;

    PadHook public immutable hook;
    IPoolManager public immutable poolManager;
    FeeSplitterFactory public immutable splitters;
    address private immutable _implementation;

    /// @notice Time of the last buyback, 0 before the first.
    uint64 public lastStep;
    /// @notice Largest reserve that the limit may count. Without it, somebody who pushes the price up would make the next
    ///         buybacks larger and sell into them. Starts at the reserve of the target price, never goes under it.
    uint192 public countedReserve;
    /// @notice Pair asset spent and tokens sent to the dead address by all buybacks so far.
    uint256 public totalSpent;
    uint256 public totalBurned;

    event Buyback(address indexed token, address indexed quote, uint256 spent, uint256 burned);
    event Forwarded(address indexed asset, address indexed creator, uint256 amount);

    error NotAModule();
    error NotPoolManager();
    error OnlySelf();
    error TooEarly(uint256 allowedAt);
    error NothingToSpend();
    error NothingBought();
    error InvalidAsset();
    error PaymentRefused();

    /// @dev Deployed after the launch factory, whose own splitter factory is the only one trusted here.
    constructor(PadHook _hook) {
        hook = _hook;
        poolManager = _hook.poolManager();
        splitters = FeeSplitterFactory(IPadLinks(_hook.factory()).splitterFactory());
        _implementation = address(this);
    }

    /// @dev Accepts OKB from anyone: the PoolManager and the splitter pay here. The implementation itself refuses it.
    receive() external payable {
        if (address(this) == _implementation) revert NotAModule();
    }

    // ------------------------------------------------------------------ buyback

    /// @notice Buys once with the waiting fees, at most `limit()`, and sends the tokens to the dead address. Anyone can call;
    ///         the caller chooses nothing and receives nothing.
    /// @dev A sandwich around a buyback of s in a pool holding x gains at most 2s/x of its size, and costs at least twice the
    ///      pad's part of the fee, which a creator never gets back. The limit keeps the gain under half the cost. The owner of the
    ///      pad does get that part: this limit does not protect against them.
    function step() external nonReentrant returns (uint256 spent, uint256 burned) {
        address token_ = token();
        PadHook.Launch memory l = hook.launchOf(token_);
        uint256 at = _allowedAt(token_);
        if (block.timestamp < at) revert TooEarly(at);

        // What cannot be brought in now must not stop what is already here.
        try this.collectSelf() {} catch {}
        spent = _held(l.quote);
        (uint256 max, uint256 nextReserve) = _limit(token_, l);
        if (spent > max) spent = max;
        if (spent == 0) revert NothingToSpend();

        lastStep = uint64(block.timestamp);
        countedReserve = uint192(nextReserve); // liquidity (128 bits) x 2^96 / a price of at least 2^32
        (spent, burned) = abi.decode(poolManager.unlock(abi.encode(hook.poolKeyOf(token_), spent)), (uint256, uint256));
        if (burned == 0) revert NothingBought();
        totalSpent += spent;
        totalBurned += burned;
        emit Buyback(token_, l.quote, spent, burned);
    }

    /// @dev The PoolManager only calls back the contract that called unlock(). Pays first, so that the swap uses what really
    ///      arrived. No price limit: the hook refuses a swap that one would stop early.
    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        if (msg.sender != address(poolManager)) revert NotPoolManager();
        (PoolKey memory key, uint256 amount) = abi.decode(data, (PoolKey, uint256));
        address quote = Currency.unwrap(key.currency0);
        uint256 paid;
        poolManager.sync(key.currency0); // for OKB too: another asset left synced in this transaction would make settle revert
        if (quote == address(0)) {
            paid = poolManager.settle{value: amount}();
        } else {
            SafeTransferLib.safeTransfer(ERC20(quote), address(poolManager), amount);
            paid = poolManager.settle();
        }
        BalanceDelta d = poolManager.swap(
            key,
            SwapParams({zeroForOne: true, amountSpecified: -int256(paid), sqrtPriceLimitX96: TickMath.MIN_SQRT_PRICE + 1}),
            ""
        );
        uint256 used = uint256(uint128(-d.amount0()));
        uint256 out = uint256(uint128(d.amount1()));
        if (paid > used) poolManager.take(key.currency0, address(this), paid - used);
        // Straight to the dead address: tokens held here would earn holder rewards that nobody could claim.
        if (out > 0) poolManager.take(key.currency1, DEAD, out);
        return abi.encode(amount - (paid - used), out);
    }

    // ------------------------------------------------------------------ bringing fees in

    /// @notice Brings this module's waiting fees here, without buying. Anyone can call.
    function collect() external nonReentrant {
        _collect();
    }

    /// @dev Only for step(), which must go on if this fails.
    function collectSelf() external {
        if (msg.sender != address(this)) revert OnlySelf();
        _collect();
    }

    function _collect() private {
        address token_ = token();
        PadHook.Launch memory l = hook.launchOf(token_);
        bool direct = l.payout == address(this);
        if (!direct && !splitters.isSplitter(l.payout)) return; // the launch pays somebody else
        address[] memory t = new address[](1);
        t[0] = token_;
        if (hook.claimableOf(t)[0] > 0) {
            // A claim refused now must not hold back what the splitter already has.
            try hook.claim(t) {} catch {}
        }
        if (!direct) {
            FeeSplitter s = FeeSplitter(payable(l.payout));
            if (s.due(l.quote, address(this)) > 0) s.release(l.quote, address(this));
        }
    }

    // ------------------------------------------------------------------ what came here by mistake

    /// @notice Sends this launch's own tokens held here, if any, to the dead address. Anyone can call.
    function burn() external nonReentrant returns (uint256 amount) {
        address token_ = token();
        hook.launchOf(token_); // reverts before the launch
        amount = ERC20(token_).balanceOf(address(this));
        if (amount > 0) SafeTransferLib.safeTransfer(ERC20(token_), DEAD, amount);
    }

    /// @notice Sends any asset that is neither the pair asset nor the token to the launch's creator. Anyone can call.
    function forward(address asset) external nonReentrant returns (uint256 amount) {
        address token_ = token();
        address quote = hook.launchOf(token_).quote;
        if (asset == quote || asset == token_) revert InvalidAsset();
        address creator = IPadLinks(hook.factory()).creatorOf(token_);
        amount = _held(asset);
        if (amount == 0) return 0;
        uint256 before = _held(quote);
        emit Forwarded(asset, creator, amount);
        if (asset == address(0)) {
            bool ok;
            // Copies no return data: the receiver cannot make the caller pay for a huge answer.
            assembly ("memory-safe") {
                ok := call(gas(), creator, amount, 0, 0, 0, 0)
            }
            if (!ok) revert PaymentRefused();
        } else {
            SafeTransferLib.safeTransfer(ERC20(asset), creator, amount);
        }
        // A coin can have two addresses over the same balances.
        if (_held(quote) < before) revert InvalidAsset();
    }

    // ------------------------------------------------------------------ views

    /// @notice The token this module buys, fixed in its code.
    function token() public view returns (address token_) {
        if (address(this) == _implementation) revert NotAModule();
        assembly ("memory-safe") {
            extcodecopy(address(), 0, PROXY_LENGTH, 32)
            token_ := mload(0)
        }
    }

    /// @notice Most that one buyback can spend at the present price.
    function limit() external view returns (uint256 max) {
        address token_ = token();
        (max,) = _limit(token_, hook.launchOf(token_));
    }

    /// @notice First time at which the next buyback is possible.
    function allowedAt() external view returns (uint256) {
        return _allowedAt(token());
    }

    // ------------------------------------------------------------------ inside

    /// @dev Half the pad's part of the fee, of the pair asset standing in the pool at this price. The liquidity above the target
    ///      price is used at every price: it is the thinner one, so the limit also holds for a buyback that ends the curve.
    ///      Also returns the reserve that the next buyback may count.
    function _limit(address token_, PadHook.Launch memory l) private view returns (uint256 max, uint256 nextReserve) {
        (uint160 sqrtPriceX96,,,) = poolManager.getSlot0(hook.poolKeyOf(token_).toId());
        uint256 reserve = (uint256(l.upperLiquidity) << 96) / sqrtPriceX96;
        uint256 atTarget = (uint256(l.upperLiquidity) << 96) / TickMath.getSqrtPriceAtTick(l.targetTick);
        uint256 counted = countedReserve > atTarget ? countedReserve : atTarget;
        nextReserve = counted * GROWTH / 100;
        if (nextReserve > reserve) nextReserve = reserve > atTarget ? reserve : atTarget;
        if (reserve > counted) reserve = counted;
        max = reserve * l.padFeePpm / (2 * PPM);
    }

    function _allowedAt(address token_) private view returns (uint256 at) {
        (, uint40 guardEnds,) = IGuards(address(hook)).guardOf(token_);
        if (lastStep > 0) at = lastStep + INTERVAL;
        if (guardEnds > at) at = guardEnds;
    }

    function _held(address asset) private view returns (uint256) {
        return asset == address(0) ? address(this).balance : ERC20(asset).balanceOf(address(this));
    }
}
