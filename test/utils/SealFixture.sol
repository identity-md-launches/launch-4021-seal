// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {PoolManager} from "v4-core/src/PoolManager.sol";
import {Hooks} from "v4-core/src/libraries/Hooks.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {StateLibrary} from "v4-core/src/libraries/StateLibrary.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {Currency} from "v4-core/src/types/Currency.sol";
import {BalanceDelta} from "v4-core/src/types/BalanceDelta.sol";
import {LiquidityAmounts} from "v4-periphery/src/libraries/LiquidityAmounts.sol";
import {IV4Router} from "v4-periphery/src/interfaces/IV4Router.sol";
import {Actions} from "v4-periphery/src/libraries/Actions.sol";
import {Seal} from "../../src/Seal.sol";
import {SealFeeHook} from "../../src/SealFeeHook.sol";
import {MockIMD} from "../mocks/MockIMD.sol";
import {PoolHarness} from "./PoolHarness.sol";
import {TestV4Router} from "./TestV4Router.sol";

/// @notice The launch as the factory performs it, on a PoolManager deployed for the test: the token is
/// minted to the deployer, the hook is deployed at an address mined for its flags, the pool is opened
/// at the launch policy's price (2,500 IMD for the whole supply) with its fee and spacing, and 80% of
/// the supply is seeded as SEAL only. The PoolManager therefore holds no IMD at all when trading starts.
/// @dev A second pool with the same tokens, fee, price and liquidity but no hook stands beside it as a
/// control: it shows what the pool's own arithmetic does, so the hook's fee can be asserted exactly.
/// The whole suite runs twice, with IMD sorting below and above the launch token.
abstract contract SealFixture is Test {
    using StateLibrary for IPoolManager;

    uint160 internal constant HOOK_FLAGS = Hooks.BEFORE_INITIALIZE_FLAG | Hooks.BEFORE_SWAP_FLAG | Hooks.AFTER_SWAP_FLAG
        | Hooks.BEFORE_SWAP_RETURNS_DELTA_FLAG | Hooks.AFTER_SWAP_RETURNS_DELTA_FLAG;
    address internal constant CREATOR = 0xfA04F15c8C5b9C8d6B80c968Dc0523365C623dB3;
    uint24 internal constant POOL_FEE = 12_500;
    int24 internal constant TICK_SPACING = 60;
    /// @dev |tick| at which the whole supply is worth about 2,500 IMD (1.0001^-129000 = 2.5e-6 IMD per SEAL).
    int24 internal constant OPEN_TICK = 129_000;
    uint256 internal constant POOL_SEED = 800_000_000 ether;

    PoolManager internal manager;
    MockIMD internal imd;
    Seal internal seal;
    SealFeeHook internal hook;
    TestV4Router internal router;
    PoolKey internal key;
    PoolKey internal control;
    PoolHarness internal factoryLp;
    PoolHarness internal controlLp;
    PoolHarness internal controlTrader;
    bool internal imdIs0;
    int24 internal openTick;
    int24 internal seedLower;
    int24 internal seedUpper;
    uint128 internal seedLiquidity;

    /// @dev Which side of the pool IMD sorts on; nobody knows before the launch, so both are tested.
    function _imdIsCurrency0() internal pure virtual returns (bool);

    function setUp() public virtual {
        imdIs0 = _imdIsCurrency0();
        manager = new PoolManager(address(this));
        imd = new MockIMD();
        for (uint256 i = 0; i < 64 && address(seal) == address(0); i++) {
            Seal candidate = new Seal();
            if ((address(imd) < address(candidate)) == imdIs0) seal = candidate;
        }
        require(address(seal) != address(0), "no token address with the wanted ordering");
        hook = _deployHook(address(imd));
        router = new TestV4Router(manager);

        Currency c0 = Currency.wrap(imdIs0 ? address(imd) : address(seal));
        Currency c1 = Currency.wrap(imdIs0 ? address(seal) : address(imd));
        key = PoolKey(c0, c1, POOL_FEE, TICK_SPACING, IHooks(address(hook)));
        control = PoolKey(c0, c1, POOL_FEE, TICK_SPACING, IHooks(address(0)));

        // IMD per SEAL is 2.5e-6: the pool price (currency1 per currency0) is that, or its inverse.
        openTick = imdIs0 ? OPEN_TICK : -OPEN_TICK;
        uint160 openPrice = TickMath.getSqrtPriceAtTick(openTick);
        manager.initialize(key, openPrice);
        manager.initialize(control, openPrice);

        // SEAL only, from the opening price to the end of the range in the direction buys move it.
        if (imdIs0) {
            seedLower = TickMath.minUsableTick(TICK_SPACING);
            seedUpper = openTick;
            seedLiquidity =
                LiquidityAmounts.getLiquidityForAmount1(TickMath.getSqrtPriceAtTick(seedLower), openPrice, POOL_SEED);
        } else {
            seedLower = openTick;
            seedUpper = TickMath.maxUsableTick(TICK_SPACING);
            seedLiquidity =
                LiquidityAmounts.getLiquidityForAmount0(openPrice, TickMath.getSqrtPriceAtTick(seedUpper), POOL_SEED);
        }
        factoryLp = new PoolHarness(manager);
        controlLp = new PoolHarness(manager);
        controlTrader = new PoolHarness(manager);
        require(seal.transfer(address(factoryLp), POOL_SEED), "seed");
        deal(address(seal), address(controlLp), POOL_SEED);
        deal(address(seal), address(controlTrader), 1e36);
        imd.mint(address(controlTrader), 1e36);
        factoryLp.modifyLiquidity(key, seedLower, seedUpper, int256(uint256(seedLiquidity)));
        controlLp.modifyLiquidity(control, seedLower, seedUpper, int256(uint256(seedLiquidity)));
    }

    /// @dev Mines a CREATE2 salt whose address carries exactly the hook's flags, as the launch does.
    function _deployHook(address imd_) internal returns (SealFeeHook deployed) {
        bytes32 initCodeHash =
            keccak256(bytes.concat(type(SealFeeHook).creationCode, abi.encode(IPoolManager(address(manager)), imd_)));
        for (uint256 salt = 0; salt < 500_000; salt++) {
            address predicted = address(
                uint160(uint256(keccak256(abi.encodePacked(bytes1(0xff), address(this), bytes32(salt), initCodeHash))))
            );
            if (uint160(predicted) & Hooks.ALL_HOOK_MASK != HOOK_FLAGS) continue;
            deployed = new SealFeeHook{salt: bytes32(salt)}(IPoolManager(address(manager)), imd_);
            require(address(deployed) == predicted, "mined address mismatch");
            return deployed;
        }
        revert("no salt carries the hook's flags");
    }

    function _pm() internal view returns (IPoolManager) {
        return IPoolManager(address(manager));
    }

    // ---- wallets ----------------------------------------------------------------------------------

    /// @dev A new wallet that trades straight against the PoolManager, holding the given balances.
    function _wallet(uint256 imdAmount, uint256 sealAmount) internal returns (PoolHarness wallet) {
        wallet = new PoolHarness(manager);
        if (imdAmount != 0) imd.mint(address(wallet), imdAmount);
        if (sealAmount != 0) deal(address(seal), address(wallet), sealAmount);
    }

    // ---- swaps ------------------------------------------------------------------------------------

    function _noLimit(bool zeroForOne) internal pure returns (uint160) {
        return zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1;
    }

    /// @dev A buy pays IMD for SEAL; a sell pays SEAL for IMD. `amount` is negative for exact input.
    /// A `limit` of zero means no price limit. Returns the wallet's IMD and SEAL deltas.
    function _trade(PoolHarness wallet, PoolKey memory pool, bool buy, int256 amount, uint160 limit)
        internal
        returns (int256 imdDelta, int256 sealDelta)
    {
        bool zeroForOne = buy == imdIs0;
        if (limit == 0) limit = _noLimit(zeroForOne);
        BalanceDelta delta = wallet.swap(pool, zeroForOne, amount, limit, "");
        (imdDelta, sealDelta) = imdIs0
            ? (int256(delta.amount0()), int256(delta.amount1()))
            : (int256(delta.amount1()), int256(delta.amount0()));
    }

    function _imdOf(BalanceDelta delta) internal view returns (int256) {
        return imdIs0 ? int256(delta.amount0()) : int256(delta.amount1());
    }

    function _sealOf(BalanceDelta delta) internal view returns (int256) {
        return imdIs0 ? int256(delta.amount1()) : int256(delta.amount0());
    }

    /// @dev Makes an exact-input buy of `imdIn` on the hooked pool and the matching fee-less buy on the
    /// control pool, leaving both in the same state. Returns the wallet, which now holds SEAL.
    function _prime(uint256 imdIn) internal returns (PoolHarness wallet) {
        wallet = _wallet(imdIn, 0);
        _trade(wallet, key, true, -int256(imdIn), 0);
        _trade(controlTrader, control, true, -int256(imdIn - _pct(imdIn)), 0);
        _assertPoolsAgree();
    }

    function _assertPoolsAgree() internal view {
        assertEq(_sqrtPrice(key), _sqrtPrice(control), "the hooked pool and the control diverged");
        assertEq(_pm().getLiquidity(key.toId()), _pm().getLiquidity(control.toId()), "liquidity diverged");
    }

    function _sqrtPrice(PoolKey memory pool) internal view returns (uint160 sqrtPriceX96) {
        (sqrtPriceX96,,,) = _pm().getSlot0(pool.toId());
    }

    function _tick(PoolKey memory pool) internal view returns (int24 tick) {
        (, tick,,) = _pm().getSlot0(pool.toId());
    }

    /// @dev A price `ticks` away from the opening price in the direction a buy moves it.
    function _priceAfterBuying(int24 ticks) internal view returns (uint160) {
        return TickMath.getSqrtPriceAtTick(imdIs0 ? openTick - ticks : openTick + ticks);
    }

    // ---- fee arithmetic, restated independently of the hook -----------------------------------------

    /// @dev 3% of an amount that already includes the fee.
    function _pct(uint256 gross) internal pure returns (uint256) {
        return gross * 300 / 10_000;
    }

    /// @dev The fee to add to a net amount so that it is 3% of the total.
    function _onTop(uint256 net) internal pure returns (uint256) {
        return net * 300 / 9_700;
    }

    // ---- V4Router plans ---------------------------------------------------------------------------

    function _currencies(bool buy) internal view returns (Currency input, Currency output) {
        (input, output) = buy
            ? (Currency.wrap(address(imd)), Currency.wrap(address(seal)))
            : (Currency.wrap(address(seal)), Currency.wrap(address(imd)));
    }

    /// @dev SWAP_EXACT_IN_SINGLE, SETTLE the router's debt, TAKE_ALL to the caller.
    function _exactInPlan(bool buy, uint128 amountIn, uint128 minOut, bytes memory hookData)
        internal
        view
        returns (bytes memory)
    {
        (Currency input, Currency output) = _currencies(buy);
        bytes[] memory params = new bytes[](3);
        params[0] = abi.encode(
            IV4Router.ExactInputSingleParams({
                poolKey: key,
                zeroForOne: buy == imdIs0,
                amountIn: amountIn,
                amountOutMinimum: minOut,
                minHopPriceX36: 0,
                hookData: hookData
            })
        );
        params[1] = abi.encode(input, uint256(0), false);
        params[2] = abi.encode(output, uint256(minOut));
        return abi.encode(_actions(Actions.SWAP_EXACT_IN_SINGLE), params);
    }

    /// @dev SWAP_EXACT_OUT_SINGLE, SETTLE the router's debt, TAKE_ALL to the caller.
    function _exactOutPlan(bool buy, uint128 amountOut, uint128 maxIn) internal view returns (bytes memory) {
        (Currency input, Currency output) = _currencies(buy);
        bytes[] memory params = new bytes[](3);
        params[0] = abi.encode(
            IV4Router.ExactOutputSingleParams({
                poolKey: key,
                zeroForOne: buy == imdIs0,
                amountOut: amountOut,
                amountInMaximum: maxIn,
                minHopPriceX36: 0,
                hookData: ""
            })
        );
        params[1] = abi.encode(input, uint256(0), false);
        params[2] = abi.encode(output, uint256(amountOut));
        return abi.encode(_actions(Actions.SWAP_EXACT_OUT_SINGLE), params);
    }

    function _actions(uint256 swapAction) private pure returns (bytes memory) {
        return abi.encodePacked(uint8(swapAction), uint8(Actions.SETTLE), uint8(Actions.TAKE_ALL));
    }
}
