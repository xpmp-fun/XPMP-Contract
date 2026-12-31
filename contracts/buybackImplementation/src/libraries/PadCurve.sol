// PadCurve: the shape shared by every launch, as Uniswap ticks. 1B supply: 793.1M sold on the curve, 206.9M above it. A concentrated position between the start and the target price is exactly a constant-product curve with virtual reserves. The quote is always currency0 and the token currency1, so the pool price is tokens per quote and ticks FALL when the token's price rises. Exports library PadCurve.
// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {IHooks} from "v4-core/interfaces/IHooks.sol";
import {TickMath} from "v4-core/libraries/TickMath.sol";
import {FullMath} from "v4-core/libraries/FullMath.sol";
import {PoolKey} from "v4-core/types/PoolKey.sol";
import {Currency} from "v4-core/types/Currency.sol";
import {FixedPointMathLib} from "solmate/src/utils/FixedPointMathLib.sol";
import {LiquidityAmounts} from "./LiquidityAmounts.sol";

library PadCurve {
    uint256 internal constant SUPPLY = 1_000_000_000 ether;
    uint256 internal constant CURVE_SUPPLY = 793_100_000 ether;
    int24 internal constant TICK_SPACING = 10;
    int24 internal constant MIN_TICK = -887_270;
    int24 internal constant MAX_TICK = 887_270;
    /// @dev Start to target price: x14.7 = (793.1 / 206.9)^2, rounded to the tick spacing.
    int24 internal constant SPAN_TICKS = 26_880;

    function keyOf(address quote, address token, address hook) internal pure returns (PoolKey memory) {
        return PoolKey({
            currency0: Currency.wrap(quote),
            currency1: Currency.wrap(token),
            fee: 0,
            tickSpacing: TICK_SPACING,
            hooks: IHooks(hook)
        });
    }

    /// @notice Start and target ticks for a raise target in the quote's smallest unit (needs 2e8 <= target <= 1e26).
    /// @dev Opening market cap = target x supply x 206.9M / 793.1M^2, about target / 3.04.
    function ticksOf(uint256 target) internal pure returns (int24 startTick, int24 targetTick) {
        uint256 startMcap = FullMath.mulDiv(target, SUPPLY * (SUPPLY - CURVE_SUPPLY), CURVE_SUPPLY * CURVE_SUPPLY);
        uint256 sqrtPrice = FixedPointMathLib.sqrt(FullMath.mulDiv(SUPPLY, 1 << 192, startMcap));
        int24 tick = TickMath.getTickAtSqrtPrice(uint160(sqrtPrice));
        startTick = (tick + TICK_SPACING / 2) / TICK_SPACING * TICK_SPACING; // tick > 0 within the bounds
        targetTick = startTick - SPAN_TICKS;
    }

    /// @notice Liquidity of the curve [target, start] and of the upper position [MIN, target], both token only. Together they
    ///         hold the whole supply, sized so that the raised quote gives the same liquidity below the target price as the
    ///         tokens give above it: curve share = sqrt(start) / (sqrt(start) + sqrt(target)).
    function liquidityOf(int24 startTick, int24 targetTick) internal pure returns (uint128 curve, uint128 upper) {
        uint160 sqrtStart = TickMath.getSqrtPriceAtTick(startTick);
        uint160 sqrtTarget = TickMath.getSqrtPriceAtTick(targetTick);
        uint256 onCurve = FullMath.mulDiv(SUPPLY, sqrtStart, uint256(sqrtStart) + sqrtTarget);
        curve = LiquidityAmounts.getLiquidityForAmount1(sqrtTarget, sqrtStart, onCurve);
        upper = LiquidityAmounts.getLiquidityForAmount1(TickMath.getSqrtPriceAtTick(MIN_TICK), sqrtTarget, SUPPLY - onCurve);
    }
}
