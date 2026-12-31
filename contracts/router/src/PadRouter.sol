// PadRouter: the small router the site trades with, same calls before and after the migration. buy, sell and sellWithPermit, exact input with a minimum output and a deadline, for OKB and ERC20 pairs. Holds nothing between calls, no owner. Exports contract PadRouter.
// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {IPoolManager} from "v4-core/interfaces/IPoolManager.sol";
import {IUnlockCallback} from "v4-core/interfaces/callback/IUnlockCallback.sol";
import {TickMath} from "v4-core/libraries/TickMath.sol";
import {PoolKey} from "v4-core/types/PoolKey.sol";
import {Currency} from "v4-core/types/Currency.sol";
import {BalanceDelta, BalanceDeltaLibrary} from "v4-core/types/BalanceDelta.sol";
import {SwapParams} from "v4-core/types/PoolOperation.sol";
import {ERC20} from "solmate/src/tokens/ERC20.sol";
import {SafeTransferLib} from "solmate/src/utils/SafeTransferLib.sol";

import {PadHook} from "./PadHook.sol";

contract PadRouter is IUnlockCallback {
    using BalanceDeltaLibrary for BalanceDelta;
    using SafeTransferLib for ERC20;

    IPoolManager public immutable poolManager;
    PadHook public immutable hook;

    error NotPoolManager();
    error Expired();
    error ZeroAmount();
    error ZeroAddress();
    error WrongValue();
    error Slippage(uint256 out, uint256 min);

    constructor(PadHook _hook) {
        hook = _hook;
        poolManager = _hook.poolManager();
    }

    /// @notice Buys `token` with `quoteIn` of its pair asset (sent as value for OKB, approved to this router otherwise).
    function buy(address token, uint256 quoteIn, uint256 minTokensOut, address to, uint256 deadline)
        external
        payable
        returns (uint256 tokensOut)
    {
        PoolKey memory key = hook.poolKeyOf(token); // reverts for a token the pad did not launch
        if (msg.value != (Currency.unwrap(key.currency0) == address(0) ? quoteIn : 0)) revert WrongValue();
        return _trade(true, key, quoteIn, minTokensOut, to, deadline);
    }

    /// @notice Sells `tokensIn` (approve this router first) for the pair asset.
    function sell(address token, uint256 tokensIn, uint256 minQuoteOut, address to, uint256 deadline)
        external
        returns (uint256 quoteOut)
    {
        return _trade(false, hook.poolKeyOf(token), tokensIn, minQuoteOut, to, deadline);
    }

    /// @notice Same as sell() with an EIP-2612 permit for exactly `tokensIn` and the same deadline. A permit already used by
    ///         somebody else is ignored: the allowance it gave is there.
    function sellWithPermit(
        address token,
        uint256 tokensIn,
        uint256 minQuoteOut,
        address to,
        uint256 deadline,
        uint8 v,
        bytes32 r,
        bytes32 s
    ) external returns (uint256 quoteOut) {
        PoolKey memory key = hook.poolKeyOf(token);
        try ERC20(token).permit(msg.sender, address(this), tokensIn, deadline, v, r, s) {} catch {}
        return _trade(false, key, tokensIn, minQuoteOut, to, deadline);
    }

    function _trade(bool isBuy, PoolKey memory key, uint256 amountIn, uint256 min, address to, uint256 deadline)
        private
        returns (uint256 out)
    {
        if (block.timestamp > deadline) revert Expired();
        if (amountIn == 0) revert ZeroAmount();
        if (to == address(0)) revert ZeroAddress();
        out = abi.decode(poolManager.unlock(abi.encode(isBuy, key, amountIn, msg.sender, to)), (uint256));
        if (out < min || out == 0) revert Slippage(out, min);
    }

    /// @dev Pays first, so the swap uses what the PoolManager really received, then returns what the pool did not take. The
    ///      PoolManager only calls back the contract that called unlock() and has its own lock against nesting, so `payer` is
    ///      always the caller of the functions above.
    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        if (msg.sender != address(poolManager)) revert NotPoolManager();
        (bool isBuy, PoolKey memory key, uint256 amountIn, address payer, address to) =
            abi.decode(data, (bool, PoolKey, uint256, address, address));
        (Currency input, Currency output) = isBuy ? (key.currency0, key.currency1) : (key.currency1, key.currency0);
        uint256 paid;
        poolManager.sync(input); // for OKB too: another asset left synced in this transaction would make settle revert
        if (Currency.unwrap(input) == address(0)) {
            paid = poolManager.settle{value: amountIn}();
        } else {
            ERC20(Currency.unwrap(input)).safeTransferFrom(payer, address(poolManager), amountIn);
            paid = poolManager.settle();
        }
        BalanceDelta d = poolManager.swap(
            key,
            SwapParams({
                zeroForOne: isBuy,
                amountSpecified: -int256(paid),
                sqrtPriceLimitX96: isBuy ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
            }),
            ""
        );
        uint256 used = uint256(uint128(isBuy ? -d.amount0() : -d.amount1()));
        uint256 out = uint256(uint128(isBuy ? d.amount1() : d.amount0()));
        if (paid > used) poolManager.take(input, payer, paid - used);
        if (out > 0) poolManager.take(output, to, out);
        return abi.encode(out);
    }
}
