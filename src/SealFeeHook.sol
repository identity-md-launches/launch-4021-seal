// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {IUnlockCallback} from "v4-core/src/interfaces/callback/IUnlockCallback.sol";
import {Hooks} from "v4-core/src/libraries/Hooks.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {PoolId} from "v4-core/src/types/PoolId.sol";
import {Currency} from "v4-core/src/types/Currency.sol";
import {BalanceDelta} from "v4-core/src/types/BalanceDelta.sol";
import {BeforeSwapDelta, BeforeSwapDeltaLibrary, toBeforeSwapDelta} from "v4-core/src/types/BeforeSwapDelta.sol";
import {ModifyLiquidityParams, SwapParams} from "v4-core/src/types/PoolOperation.sol";

/// @title SealFeeHook
/// @notice Uniswap v4 hook for the SEAL/IMD launch pool. Its only job is a fixed 3% fee on every swap,
/// always taken in IMD, held as an ERC-6909 claim on the PoolManager and paid to one fixed wallet by
/// `claim()`.
/// @dev There is no owner, no admin, no pause, no list of any kind and no setter: the rate, the
/// recipient, the pool manager and the IMD address are constants or immutables. Nothing in a swap path
/// can be configured, and nothing in it reads hookData, the swapper's address, the time or any outside
/// contract other than the PoolManager.
///
/// How the fee is measured (always rounded down, in the trader's favour):
/// - buy (IMD in, SEAL out): 3% of all the IMD the buyer pays; the pool swaps the other 97%.
/// - sell (SEAL in, IMD out): 3% of the IMD the pool pays out; the seller receives the other 97%.
///
/// Where it is taken:
/// - IMD is the swap's unspecified currency (exact-input sell, exact-output buy): in `afterSwap`, from
///   the amount the pool actually moved, so a partial fill is charged on what filled.
/// - IMD is the swap's specified currency (exact-input buy, exact-output sell): in `beforeSwap`, which
///   is the only place v4 lets a hook touch the specified side. So that a partial fill is still charged
///   on what fills, the hook first dry-runs the pool swap (`simulateSwap`, which always reverts) and
///   charges on the amount the pool will really move.
contract SealFeeHook is IHooks, IUnlockCallback {
    /// @notice The fee, in basis points of the IMD side of every swap. Fixed forever.
    uint256 public constant FEE_BPS = 300;
    /// @notice Basis-point denominator.
    uint256 public constant BPS = 10_000;
    /// @notice The only address `claim()` can ever pay. Fixed forever.
    address public constant CREATOR = 0xfA04F15c8C5b9C8d6B80c968Dc0523365C623dB3;

    /// @dev The largest amount a v4 balance delta can carry. Swap amounts are capped to it before any
    /// fee arithmetic so that no input, however large, can overflow in this contract.
    uint256 private constant MAX_AMOUNT = uint256(uint128(type(int128).max));

    /// @notice The Uniswap v4 PoolManager this hook serves.
    IPoolManager public immutable poolManager;
    /// @notice The IMD token: the pool's pair currency and the currency of every fee.
    address public immutable imd;

    /// @notice The one pool this hook serves, set when the pool is initialized (zero before).
    PoolId public poolId;
    /// @notice The launch token of that pool (the currency that is not IMD), set at initialization.
    address public token;

    /// @notice The hook was bound to its pool.
    event PoolBound(PoolId indexed poolId, address indexed token);
    /// @notice A swap paid `amount` IMD in fees. `buy` is true when IMD was the swap's input.
    event FeeCollected(bool indexed buy, uint256 amount);
    /// @notice `amount` IMD of collected fees was paid to `CREATOR`.
    event FeesClaimed(uint256 amount);

    error ZeroAddress();
    error NotPoolManager();
    error NotSelf();
    error PoolAlreadyBound();
    error PoolWithoutIMD();
    error HookNotImplemented();
    /// @dev Carries the result of a dry-run swap out of `simulateSwap`, which always reverts.
    error SimulatedSwap(int128 amount0, int128 amount1);

    modifier onlyPoolManager() {
        if (msg.sender != address(poolManager)) revert NotPoolManager();
        _;
    }

    /// @param poolManager_ The chain's Uniswap v4 PoolManager (`$poolManager` in the launch manifest).
    /// @param imd_ The IMD token, the pool's paired currency.
    constructor(IPoolManager poolManager_, address imd_) {
        if (address(poolManager_) == address(0) || imd_ == address(0)) revert ZeroAddress();
        poolManager = poolManager_;
        imd = imd_;
    }

    /// @notice The callbacks this hook implements; the deployed address must carry exactly these flags.
    function getHookPermissions() public pure returns (Hooks.Permissions memory) {
        return Hooks.Permissions({
            beforeInitialize: true,
            afterInitialize: false,
            beforeAddLiquidity: false,
            afterAddLiquidity: false,
            beforeRemoveLiquidity: false,
            afterRemoveLiquidity: false,
            beforeSwap: true,
            afterSwap: true,
            beforeDonate: false,
            afterDonate: false,
            beforeSwapReturnDelta: true,
            afterSwapReturnDelta: true,
            afterAddLiquidityReturnDelta: false,
            afterRemoveLiquidityReturnDelta: false
        });
    }

    /// @notice IMD fees collected and not yet paid out.
    function pendingFees() public view returns (uint256) {
        return poolManager.balanceOf(address(this), uint256(uint160(imd)));
    }

    /// @notice Pays every collected IMD fee to `CREATOR`. Anyone may call it; nobody can redirect it.
    /// @return amount The IMD paid out (zero when nothing is pending).
    function claim() external returns (uint256 amount) {
        amount = abi.decode(poolManager.unlock(""), (uint256));
    }

    /// @notice The PoolManager's callback for `claim()`: burns the hook's IMD claim and sends the IMD
    /// from the PoolManager straight to `CREATOR`.
    /// @dev The PoolManager only ever calls this on the contract that called `unlock`, so it runs only
    /// inside `claim()`. It takes no instructions from its data.
    function unlockCallback(bytes calldata) external onlyPoolManager returns (bytes memory) {
        uint256 id = uint256(uint160(imd));
        uint256 amount = poolManager.balanceOf(address(this), id);
        if (amount != 0) {
            poolManager.burn(address(this), id, amount);
            poolManager.take(Currency.wrap(imd), CREATOR, amount);
            emit FeesClaimed(amount);
        }
        return abi.encode(amount);
    }

    // ------------------------------------------------------------------------------------------
    // Pool initialization
    // ------------------------------------------------------------------------------------------

    /// @notice Binds the hook to the first pool initialized on it, which must pair IMD with a token.
    /// @dev The launch factory deploys the hook and initializes the pool in one transaction, so the
    /// first pool is the launch pool. No later pool can attach itself to this hook. The pool's LP fee
    /// and tick spacing are not checked: the fee is the launch policy's, not the hook's.
    function beforeInitialize(address, PoolKey calldata key, uint160) external onlyPoolManager returns (bytes4) {
        if (PoolId.unwrap(poolId) != bytes32(0)) revert PoolAlreadyBound();
        bool imdIs0 = Currency.unwrap(key.currency0) == imd;
        bool imdIs1 = Currency.unwrap(key.currency1) == imd;
        if (imdIs0 == imdIs1) revert PoolWithoutIMD();
        // Refuses an address that advertises a callback this contract does not implement, which would
        // otherwise revert inside liquidity changes or donations for the life of the pool.
        Hooks.validateHookPermissions(IHooks(address(this)), getHookPermissions());

        PoolKey memory k = key;
        PoolId id = k.toId();
        address launchToken = Currency.unwrap(imdIs0 ? key.currency1 : key.currency0);
        poolId = id;
        token = launchToken;
        emit PoolBound(id, launchToken);
        return IHooks.beforeInitialize.selector;
    }

    // ------------------------------------------------------------------------------------------
    // Swaps
    // ------------------------------------------------------------------------------------------

    /// @notice Charges the fee when IMD is the swap's specified currency: an exact-input buy or an
    /// exact-output sell. Other swaps pass through untouched and are charged in `afterSwap`.
    function beforeSwap(address, PoolKey calldata key, SwapParams calldata params, bytes calldata)
        external
        onlyPoolManager
        returns (bytes4, BeforeSwapDelta, uint24)
    {
        bool exactInput = params.amountSpecified < 0;
        // The specified currency is the input of an exact-input swap and the output of an exact-output one.
        Currency specified = params.zeroForOne == exactInput ? key.currency0 : key.currency1;
        if (Currency.unwrap(specified) != imd) {
            return (IHooks.beforeSwap.selector, BeforeSwapDeltaLibrary.ZERO_DELTA, 0);
        }

        uint256 amount = _abs(params.amountSpecified);
        if (amount > MAX_AMOUNT) amount = MAX_AMOUNT;

        uint256 fee;
        if (exactInput) {
            // Buy with an exact IMD input: 3% of the input, the pool swaps the rest.
            fee = amount * FEE_BPS / BPS;
            if (fee != 0) {
                (bool ok, uint256 poolInput) = _simulate(key, params, params.amountSpecified + int256(fee));
                if (ok && poolInput < amount - fee) {
                    // Partial fill: the pool takes only `poolInput`, so the buyer pays `poolInput + fee`
                    // and the fee is 3% of that total.
                    uint256 fair = poolInput * FEE_BPS / (BPS - FEE_BPS);
                    if (fair < fee) fee = fair;
                }
            }
        } else {
            // Sell for an exact IMD output: the pool pays out the output plus the fee, which is 3% of
            // that gross amount.
            fee = amount * FEE_BPS / (BPS - FEE_BPS);
            if (fee != 0) {
                (bool ok, uint256 poolOutput) = _simulate(key, params, int256(amount + fee));
                if (ok && poolOutput < amount + fee) {
                    // Partial fill: the pool can pay only `poolOutput`; the fee is 3% of that.
                    uint256 fair = poolOutput * FEE_BPS / BPS;
                    if (fair < fee) fee = fair;
                }
            }
        }

        if (fee == 0) return (IHooks.beforeSwap.selector, BeforeSwapDeltaLibrary.ZERO_DELTA, 0);
        _collect(fee, exactInput);
        // A positive specified delta: the pool swaps `fee` less of an exact input, or pays out `fee`
        // more for an exact output, and the difference is credited to the hook.
        return (IHooks.beforeSwap.selector, toBeforeSwapDelta(int128(uint128(fee)), 0), 0);
    }

    /// @notice Charges the fee when IMD is the swap's unspecified currency: an exact-input sell or an
    /// exact-output buy. The fee is computed from the IMD the pool actually moved.
    function afterSwap(address, PoolKey calldata key, SwapParams calldata params, BalanceDelta delta, bytes calldata)
        external
        onlyPoolManager
        returns (bytes4, int128)
    {
        bool exactInput = params.amountSpecified < 0;
        Currency specified = params.zeroForOne == exactInput ? key.currency0 : key.currency1;
        // IMD was the specified currency: `beforeSwap` has already charged this swap.
        if (Currency.unwrap(specified) == imd) return (IHooks.afterSwap.selector, 0);

        int256 imdDelta = Currency.unwrap(key.currency0) == imd ? int256(delta.amount0()) : int256(delta.amount1());
        uint256 fee;
        bool buy = imdDelta < 0;
        if (buy) {
            // Exact-output buy: the pool takes `-imdDelta`; the buyer pays the fee on top, 3% of the total.
            fee = uint256(-imdDelta) * FEE_BPS / (BPS - FEE_BPS);
        } else {
            // Exact-input sell: the pool pays `imdDelta`; 3% of it is kept and the seller gets the rest.
            fee = uint256(imdDelta) * FEE_BPS / BPS;
        }

        if (fee == 0) return (IHooks.afterSwap.selector, 0);
        _collect(fee, buy);
        // A positive unspecified delta: the swapper receives `fee` less IMD, or pays `fee` more.
        return (IHooks.afterSwap.selector, int128(uint128(fee)));
    }

    /// @notice Dry-runs a swap on the pool and always reverts, carrying the result in `SimulatedSwap`.
    /// @dev Only the hook can call it, from `beforeSwap`. The PoolManager skips a hook's callbacks for
    /// swaps the hook itself makes, so this is the pool's own arithmetic, and the revert undoes it.
    function simulateSwap(PoolKey calldata key, SwapParams calldata params) external {
        if (msg.sender != address(this)) revert NotSelf();
        BalanceDelta delta = poolManager.swap(key, params, "");
        revert SimulatedSwap(delta.amount0(), delta.amount1());
    }

    /// @dev The IMD the pool would move for `amountSpecified` under the swap's own direction and price
    /// limit. `ok` is false when the dry run could not finish, in which case the real swap is about
    /// to fail the same way and the caller keeps the fee it computed from the request.
    function _simulate(PoolKey calldata key, SwapParams calldata params, int256 amountSpecified)
        private
        returns (bool ok, uint256 imdMoved)
    {
        SwapParams memory dryRun = SwapParams({
            zeroForOne: params.zeroForOne, amountSpecified: amountSpecified, sqrtPriceLimitX96: params.sqrtPriceLimitX96
        });
        try this.simulateSwap(key, dryRun) {}
        catch (bytes memory reason) {
            if (reason.length == 68 && bytes4(reason) == SimulatedSwap.selector) {
                int256 amount0;
                int256 amount1;
                assembly ("memory-safe") {
                    amount0 := mload(add(reason, 36))
                    amount1 := mload(add(reason, 68))
                }
                ok = true;
                imdMoved = _abs(Currency.unwrap(key.currency0) == imd ? amount0 : amount1);
            }
        }
    }

    /// @dev Books `fee` IMD to the hook as an ERC-6909 claim on the PoolManager. Minting needs no
    /// token transfer and no PoolManager balance, so it cannot fail on a pool seeded with tokens only.
    /// The matching credit is the delta the callback returns.
    function _collect(uint256 fee, bool buy) private {
        poolManager.mint(address(this), uint256(uint160(imd)), fee);
        emit FeeCollected(buy, fee);
    }

    function _abs(int256 x) private pure returns (uint256) {
        unchecked {
            // Wraps correctly for type(int256).min, whose magnitude is 2**255.
            return x < 0 ? uint256(-x) : uint256(x);
        }
    }

    // ------------------------------------------------------------------------------------------
    // Callbacks this hook does not use. Its address carries none of their flags, so the PoolManager
    // never calls them: adding and removing liquidity, fee collection and donations never reach it.
    // ------------------------------------------------------------------------------------------

    function afterInitialize(address, PoolKey calldata, uint160, int24) external pure returns (bytes4) {
        revert HookNotImplemented();
    }

    function beforeAddLiquidity(address, PoolKey calldata, ModifyLiquidityParams calldata, bytes calldata)
        external
        pure
        returns (bytes4)
    {
        revert HookNotImplemented();
    }

    function afterAddLiquidity(
        address,
        PoolKey calldata,
        ModifyLiquidityParams calldata,
        BalanceDelta,
        BalanceDelta,
        bytes calldata
    ) external pure returns (bytes4, BalanceDelta) {
        revert HookNotImplemented();
    }

    function beforeRemoveLiquidity(address, PoolKey calldata, ModifyLiquidityParams calldata, bytes calldata)
        external
        pure
        returns (bytes4)
    {
        revert HookNotImplemented();
    }

    function afterRemoveLiquidity(
        address,
        PoolKey calldata,
        ModifyLiquidityParams calldata,
        BalanceDelta,
        BalanceDelta,
        bytes calldata
    ) external pure returns (bytes4, BalanceDelta) {
        revert HookNotImplemented();
    }

    function beforeDonate(address, PoolKey calldata, uint256, uint256, bytes calldata) external pure returns (bytes4) {
        revert HookNotImplemented();
    }

    function afterDonate(address, PoolKey calldata, uint256, uint256, bytes calldata) external pure returns (bytes4) {
        revert HookNotImplemented();
    }
}
