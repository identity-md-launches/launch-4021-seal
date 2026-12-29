// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {IUnlockCallback} from "v4-core/src/interfaces/callback/IUnlockCallback.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {Currency} from "v4-core/src/types/Currency.sol";
import {BalanceDelta} from "v4-core/src/types/BalanceDelta.sol";
import {ModifyLiquidityParams, SwapParams} from "v4-core/src/types/PoolOperation.sol";

/// @notice A wallet that talks to the PoolManager directly, the way an aggregator, a bot or the launch
/// factory does: it swaps with a price limit of its choosing and changes liquidity, paying from and
/// receiving into its own balance.
contract PoolHarness is IUnlockCallback {
    IPoolManager public immutable manager;

    constructor(IPoolManager manager_) {
        manager = manager_;
    }

    /// @return delta What this wallet paid (negative) and received (positive), hook fee included.
    function swap(
        PoolKey memory key,
        bool zeroForOne,
        int256 amountSpecified,
        uint160 priceLimit,
        bytes memory hookData
    ) external returns (BalanceDelta delta) {
        bytes memory result = manager.unlock(
            abi.encode(true, key, abi.encode(zeroForOne, amountSpecified, priceLimit, hookData))
        );
        delta = abi.decode(result, (BalanceDelta));
    }

    /// @return delta The wallet's total delta. @return fees The LP fees included in it.
    function modifyLiquidity(PoolKey memory key, int24 tickLower, int24 tickUpper, int256 liquidityDelta)
        external
        returns (BalanceDelta delta, BalanceDelta fees)
    {
        bytes memory result = manager.unlock(abi.encode(false, key, abi.encode(tickLower, tickUpper, liquidityDelta)));
        (delta, fees) = abi.decode(result, (BalanceDelta, BalanceDelta));
    }

    function unlockCallback(bytes calldata data) external returns (bytes memory result) {
        require(msg.sender == address(manager), "not the pool manager");
        (bool isSwap, PoolKey memory key, bytes memory args) = abi.decode(data, (bool, PoolKey, bytes));
        BalanceDelta delta;
        if (isSwap) {
            (bool zeroForOne, int256 amountSpecified, uint160 priceLimit, bytes memory hookData) =
                abi.decode(args, (bool, int256, uint160, bytes));
            delta = manager.swap(key, SwapParams(zeroForOne, amountSpecified, priceLimit), hookData);
            result = abi.encode(delta);
        } else {
            (int24 tickLower, int24 tickUpper, int256 liquidityDelta) = abi.decode(args, (int24, int24, int256));
            BalanceDelta fees;
            (delta, fees) = manager.modifyLiquidity(
                key, ModifyLiquidityParams(tickLower, tickUpper, liquidityDelta, bytes32(0)), ""
            );
            result = abi.encode(delta, fees);
        }
        _resolve(key.currency0, delta.amount0());
        _resolve(key.currency1, delta.amount1());
    }

    function _resolve(Currency currency, int128 amount) private {
        if (amount < 0) {
            manager.sync(currency);
            require(IERC20(Currency.unwrap(currency)).transfer(address(manager), uint256(-int256(amount))), "pay");
            manager.settle();
        } else if (amount > 0) {
            manager.take(currency, address(this), uint256(uint128(amount)));
        }
    }
}
