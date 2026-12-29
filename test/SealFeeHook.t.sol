// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {CustomRevert} from "v4-core/src/libraries/CustomRevert.sol";
import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {Hooks} from "v4-core/src/libraries/Hooks.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {PoolId} from "v4-core/src/types/PoolId.sol";
import {Currency, CurrencyLibrary} from "v4-core/src/types/Currency.sol";
import {BalanceDelta, toBalanceDelta} from "v4-core/src/types/BalanceDelta.sol";
import {ModifyLiquidityParams, SwapParams} from "v4-core/src/types/PoolOperation.sol";
import {SealFeeHook} from "../src/SealFeeHook.sol";
import {MockIMD} from "./mocks/MockIMD.sol";
import {PoolHarness} from "./utils/PoolHarness.sol";
import {SealFixture} from "./utils/SealFixture.sol";
import {WalletGas} from "./utils/WalletGas.sol";

/// @notice Everything the brief asks of the hook, run once with IMD as currency0 and once as currency1.
abstract contract SealFeeHookBehaviour is SealFixture, WalletGas {
    // =============================================================================================
    // Deployment, permissions and initialization
    // =============================================================================================

    function test_addressCarriesExactlyTheImplementedCallbacks() public view {
        assertEq(uint160(address(hook)) & Hooks.ALL_HOOK_MASK, HOOK_FLAGS);
        assertEq(HOOK_FLAGS, 0x20CC);
        Hooks.Permissions memory p = hook.getHookPermissions();
        assertTrue(
            p.beforeInitialize && p.beforeSwap && p.afterSwap && p.beforeSwapReturnDelta && p.afterSwapReturnDelta
        );
        assertFalse(p.afterInitialize || p.beforeAddLiquidity || p.afterAddLiquidity);
        assertFalse(p.beforeRemoveLiquidity || p.afterRemoveLiquidity || p.beforeDonate || p.afterDonate);
        assertFalse(p.afterAddLiquidityReturnDelta || p.afterRemoveLiquidityReturnDelta);
    }

    function test_rateRecipientAndAddressesAreFixed() public view {
        assertEq(hook.FEE_BPS(), 300);
        assertEq(hook.BPS(), 10_000);
        assertEq(hook.CREATOR(), 0xfA04F15c8C5b9C8d6B80c968Dc0523365C623dB3);
        assertEq(hook.imd(), address(imd));
        assertEq(address(hook.poolManager()), address(manager));
    }

    function test_constructorRefusesZeroAddresses() public {
        vm.expectRevert(SealFeeHook.ZeroAddress.selector);
        new SealFeeHook(IPoolManager(address(0)), address(imd));
        vm.expectRevert(SealFeeHook.ZeroAddress.selector);
        new SealFeeHook(IPoolManager(address(manager)), address(0));
    }

    function test_initializationBindsTheLaunchPool() public view {
        assertEq(PoolId.unwrap(hook.poolId()), PoolId.unwrap(key.toId()));
        assertEq(hook.token(), address(seal));
    }

    function test_noSecondPoolCanAttachToTheHook() public {
        PoolKey memory other = PoolKey(key.currency0, key.currency1, 3_000, 60, IHooks(address(hook)));
        try manager.initialize(other, TickMath.getSqrtPriceAtTick(0)) {
            fail("a second pool was initialized on the hook");
        } catch (bytes memory reason) {
            assertTrue(_contains(reason, SealFeeHook.PoolAlreadyBound.selector), "wrong revert reason");
        }
        // The launch pool itself cannot be opened twice either.
        vm.expectRevert();
        manager.initialize(key, TickMath.getSqrtPriceAtTick(0));
    }

    function test_poolWithoutImdIsRefused() public {
        MockIMD notThePair = new MockIMD();
        SealFeeHook other = _deployHook(address(notThePair));
        PoolKey memory wrong = PoolKey(key.currency0, key.currency1, POOL_FEE, TICK_SPACING, IHooks(address(other)));
        try manager.initialize(wrong, TickMath.getSqrtPriceAtTick(0)) {
            fail("a pool without the pair token was initialized");
        } catch (bytes memory reason) {
            assertTrue(_contains(reason, SealFeeHook.PoolWithoutIMD.selector), "wrong revert reason");
        }
        assertEq(PoolId.unwrap(other.poolId()), bytes32(0));
    }

    function test_callbacksRefuseEveryCallerButThePoolManager() public {
        SwapParams memory params = SwapParams(true, -1 ether, TickMath.MIN_SQRT_PRICE + 1);
        vm.expectRevert(SealFeeHook.NotPoolManager.selector);
        hook.beforeInitialize(address(this), key, TickMath.getSqrtPriceAtTick(0));
        vm.expectRevert(SealFeeHook.NotPoolManager.selector);
        hook.beforeSwap(address(this), key, params, "");
        vm.expectRevert(SealFeeHook.NotPoolManager.selector);
        hook.afterSwap(address(this), key, params, toBalanceDelta(-1 ether, 1 ether), "");
        vm.expectRevert(SealFeeHook.NotPoolManager.selector);
        hook.unlockCallback("");
        vm.expectRevert(SealFeeHook.NotSelf.selector);
        hook.simulateSwap(key, params);
        vm.prank(address(manager));
        vm.expectRevert(SealFeeHook.NotSelf.selector);
        hook.simulateSwap(key, params);
        assertEq(hook.pendingFees(), 0);
    }

    function test_unusedCallbacksAreNotImplemented() public {
        ModifyLiquidityParams memory liq = ModifyLiquidityParams(-60, 60, 1 ether, bytes32(0));
        BalanceDelta zero = toBalanceDelta(0, 0);
        vm.startPrank(address(manager));
        vm.expectRevert(SealFeeHook.HookNotImplemented.selector);
        hook.afterInitialize(address(this), key, 1, 0);
        vm.expectRevert(SealFeeHook.HookNotImplemented.selector);
        hook.beforeAddLiquidity(address(this), key, liq, "");
        vm.expectRevert(SealFeeHook.HookNotImplemented.selector);
        hook.afterAddLiquidity(address(this), key, liq, zero, zero, "");
        vm.expectRevert(SealFeeHook.HookNotImplemented.selector);
        hook.beforeRemoveLiquidity(address(this), key, liq, "");
        vm.expectRevert(SealFeeHook.HookNotImplemented.selector);
        hook.afterRemoveLiquidity(address(this), key, liq, zero, zero, "");
        vm.expectRevert(SealFeeHook.HookNotImplemented.selector);
        hook.beforeDonate(address(this), key, 1, 1, "");
        vm.expectRevert(SealFeeHook.HookNotImplemented.selector);
        hook.afterDonate(address(this), key, 1, 1, "");
        vm.stopPrank();
    }

    /// @dev No owner, admin, pause, list, limit or setter exists to be called.
    function test_noAdminSurfaceExists() public {
        string[14] memory signatures = [
            "owner()",
            "transferOwnership(address)",
            "renounceOwnership()",
            "pause()",
            "unpause()",
            "setFee(uint256)",
            "setFeeBps(uint256)",
            "setRecipient(address)",
            "setCreator(address)",
            "blacklist(address)",
            "setMaxTx(uint256)",
            "upgradeTo(address)",
            "withdraw(address)",
            "claim(address)"
        ];
        for (uint256 i = 0; i < signatures.length; i++) {
            (bool ok,) = address(hook).call(abi.encodeWithSignature(signatures[i], address(this)));
            assertFalse(ok, signatures[i]);
        }
    }

    // =============================================================================================
    // The fee is exactly 3%, in IMD, on buys and sells, exact input and exact output
    // =============================================================================================

    /// @dev Also the launch state itself: the PoolManager holds no IMD before the first buy.
    function test_buyExactInput_feeIsThreePercentOfTheInput() public {
        assertEq(imd.balanceOf(address(manager)), 0, "the pool was seeded with tokens only");
        PoolHarness wallet = _wallet(100 ether, 0);
        (int256 paid, int256 bought) = _trade(wallet, key, true, -100 ether, 0);
        (int256 controlPaid, int256 controlBought) = _trade(controlTrader, control, true, -97 ether, 0);

        assertEq(paid, -100 ether, "the buyer pays exactly the input");
        assertEq(hook.pendingFees(), 3 ether, "3% of 100 IMD");
        assertEq(controlPaid, -97 ether);
        assertEq(bought, controlBought, "the pool swapped the other 97%");
        assertEq(imd.balanceOf(address(wallet)), 0);
        assertEq(seal.balanceOf(address(wallet)), uint256(bought));
        _assertPoolsAgree();
    }

    function test_buyExactOutput_feeIsThreePercentOfTheTotalPaid() public {
        uint256 want = 1_000_000 ether;
        (int256 controlPaid, int256 controlBought) = _trade(controlTrader, control, true, int256(want), 0);
        uint256 poolInput = uint256(-controlPaid);
        uint256 fee = _onTop(poolInput);

        PoolHarness wallet = _wallet(1_000 ether, 0);
        (int256 paid, int256 bought) = _trade(wallet, key, true, int256(want), 0);

        assertEq(bought, int256(want), "exact output is exact");
        assertEq(bought, controlBought);
        assertEq(paid, -int256(poolInput + fee), "the buyer pays the pool's price plus the fee");
        assertEq(hook.pendingFees(), fee);
        // 3% of the total, to the wei the rounding allows
        assertApproxEqAbs(fee, _pct(poolInput + fee), 1);
        assertGt(fee, 0);
        _assertPoolsAgree();
    }

    function test_sellExactInput_feeIsThreePercentOfTheProceeds() public {
        PoolHarness wallet = _prime(1_000 ether);
        uint256 pendingBefore = hook.pendingFees();
        uint256 selling = seal.balanceOf(address(wallet)) / 3;

        (int256 controlGot,) = _trade(controlTrader, control, false, -int256(selling), 0);
        (int256 got, int256 sold) = _trade(wallet, key, false, -int256(selling), 0);
        uint256 gross = uint256(controlGot);
        uint256 fee = _pct(gross);

        assertEq(sold, -int256(selling), "the seller pays exactly the input");
        assertEq(got, int256(gross - fee), "the seller receives 97% of the proceeds");
        assertEq(hook.pendingFees() - pendingBefore, fee, "3% of the proceeds, in IMD");
        assertEq(imd.balanceOf(address(wallet)), gross - fee);
        assertGt(fee, 0);
        _assertPoolsAgree();
    }

    function test_sellExactOutput_feeIsThreePercentOfTheProceeds() public {
        PoolHarness wallet = _prime(1_000 ether);
        uint256 pendingBefore = hook.pendingFees();
        uint256 want = 97 ether;
        uint256 fee = _onTop(want);
        assertEq(fee, 3 ether);

        (int256 controlGot, int256 controlSold) = _trade(controlTrader, control, false, int256(want + fee), 0);
        (int256 got, int256 sold) = _trade(wallet, key, false, int256(want), 0);

        assertEq(controlGot, 100 ether);
        assertEq(got, int256(want), "exact output is exact");
        assertEq(sold, controlSold, "the seller pays for the 100 IMD the pool paid out");
        assertEq(hook.pendingFees() - pendingBefore, 3 ether, "3% of 100 IMD");
        _assertPoolsAgree();
    }

    /// @dev The fee is IMD in both directions and never touches the hook's own token balances.
    function test_feesAreHeldAsImdClaimsNeverAsTokens() public {
        PoolHarness wallet = _prime(1_000 ether);
        _trade(wallet, key, false, -int256(seal.balanceOf(address(wallet))), 0);
        assertGt(hook.pendingFees(), 30 ether);
        assertEq(manager.balanceOf(address(hook), uint256(uint160(address(imd)))), hook.pendingFees());
        assertEq(manager.balanceOf(address(hook), uint256(uint160(address(seal)))), 0, "never a SEAL fee");
        assertEq(imd.balanceOf(address(hook)), 0);
        assertEq(seal.balanceOf(address(hook)), 0);
        assertGe(imd.balanceOf(address(manager)), hook.pendingFees(), "every claim is backed");
    }

    // =============================================================================================
    // Through Uniswap's V4Router, with empty hookData
    // =============================================================================================

    function test_router_freshWalletBuysThenSellsEverything() public {
        address alice = makeAddr("alice");
        imd.mint(alice, 100 ether);

        vm.startPrank(alice);
        imd.approve(address(router), type(uint256).max);
        router.execute(Currency.wrap(address(imd)), 100 ether, _exactInPlan(true, 100 ether, 1, ""));
        uint256 bought = seal.balanceOf(alice);
        assertGt(bought, 0);
        assertEq(imd.balanceOf(alice), 0);
        assertEq(hook.pendingFees(), 3 ether);

        seal.approve(address(router), type(uint256).max);
        router.execute(Currency.wrap(address(seal)), bought, _exactInPlan(false, uint128(bought), 1, ""));
        vm.stopPrank();

        uint256 back = imd.balanceOf(alice);
        uint256 sellFee = hook.pendingFees() - 3 ether;
        assertEq(seal.balanceOf(alice), 0, "the full amount was sold");
        assertGt(back, 90 ether);
        assertLt(back, 97 ether);
        assertEq(sellFee, _pct(back + sellFee), "3% of the sale's proceeds");
        assertEq(imd.balanceOf(address(router)), 0);
        assertEq(seal.balanceOf(address(router)), 0);
    }

    function test_router_exactOutputBuyAndSell() public {
        address bob = makeAddr("bob");
        imd.mint(bob, 100 ether);
        (int256 controlPaid,) = _trade(controlTrader, control, true, 1_000_000 ether, 0);
        uint256 poolInput = uint256(-controlPaid);

        vm.startPrank(bob);
        imd.approve(address(router), type(uint256).max);
        seal.approve(address(router), type(uint256).max);
        router.execute(Currency.wrap(address(imd)), 100 ether, _exactOutPlan(true, 1_000_000 ether, 100 ether));
        assertEq(seal.balanceOf(bob), 1_000_000 ether);
        assertEq(imd.balanceOf(bob), 100 ether - poolInput - _onTop(poolInput), "the unused input came back");

        uint256 imdBefore = imd.balanceOf(bob);
        uint256 pendingBefore = hook.pendingFees();
        router.execute(Currency.wrap(address(seal)), 1_000_000 ether, _exactOutPlan(false, 1 ether, 1_000_000 ether));
        vm.stopPrank();
        assertEq(imd.balanceOf(bob) - imdBefore, 1 ether, "exactly the IMD asked for");
        assertEq(hook.pendingFees() - pendingBefore, _onTop(1 ether));
        assertGt(seal.balanceOf(bob), 0, "the unused SEAL came back");
    }

    /// @dev hookData is never read: a swap carrying some behaves exactly like one carrying none.
    function test_router_hookDataIsIgnored() public {
        address carol = makeAddr("carol");
        imd.mint(carol, 20 ether);
        vm.startPrank(carol);
        imd.approve(address(router), type(uint256).max);
        router.execute(Currency.wrap(address(imd)), 10 ether, _exactInPlan(true, 10 ether, 1, ""));
        uint256 first = seal.balanceOf(carol);
        router.execute(Currency.wrap(address(imd)), 10 ether, _exactInPlan(true, 10 ether, 1, hex"deadbeef"));
        vm.stopPrank();
        assertGt(seal.balanceOf(carol) - first, 0);
        assertEq(hook.pendingFees(), 0.6 ether);
    }

    /// @dev The router's own slippage check still protects the user; the hook does not interfere.
    function test_router_slippageCheckStillApplies() public {
        address dave = makeAddr("dave");
        imd.mint(dave, 10 ether);
        vm.startPrank(dave);
        imd.approve(address(router), type(uint256).max);
        bytes memory plan = _exactInPlan(true, 10 ether, type(uint128).max, "");
        vm.expectRevert();
        router.execute(Currency.wrap(address(imd)), 10 ether, plan);
        vm.stopPrank();
        assertEq(imd.balanceOf(dave), 10 ether);
    }

    // =============================================================================================
    // The first sell, and a pool that has no IMD yet
    // =============================================================================================

    function test_firstSellAfterLaunch_needsNoConfiguration() public {
        _prime(50 ether); // somebody bought first
        uint256 pendingBefore = hook.pendingFees();
        PoolHarness holder = _wallet(0, 2_000_000 ether); // e.g. a holder of the launch allocation

        (int256 controlGot,) = _trade(controlTrader, control, false, -2_000_000 ether, 0);
        (int256 got, int256 sold) = _trade(holder, key, false, -2_000_000 ether, 0);

        assertEq(sold, -2_000_000 ether);
        assertGt(got, 0);
        assertEq(got, controlGot - int256(_pct(uint256(controlGot))));
        assertEq(hook.pendingFees() - pendingBefore, _pct(uint256(controlGot)));
    }

    /// @dev The very first swap in the pool is a sell, against liquidity a third party added.
    function test_firstSwapEverIsASell() public {
        PoolHarness lp = _wallet(1_000_000 ether, 1e30);
        lp.modifyLiquidity(key, openTick - 6_000, openTick + 6_000, 1e24);
        controlTrader.modifyLiquidity(control, openTick - 6_000, openTick + 6_000, 1e24);
        assertEq(hook.pendingFees(), 0, "adding liquidity pays no fee");
        PoolHarness holder = _wallet(0, 1_000_000 ether);

        (int256 controlGot,) = _trade(controlTrader, control, false, -1_000_000 ether, 0);
        (int256 got, int256 sold) = _trade(holder, key, false, -1_000_000 ether, 0);

        assertEq(sold, -1_000_000 ether);
        assertGt(got, 0);
        assertEq(got, controlGot - int256(_pct(uint256(controlGot))));
        assertEq(hook.pendingFees(), _pct(uint256(controlGot)));
    }

    /// @dev A price interval with no IMD available has zero volume. Neither order may debit the seller.
    function test_unfilledOrdersLeavePendingFeesAndWalletBalancesUnchanged() public {
        PoolHarness holder = _wallet(100 ether, 1_000_000 ether);
        // exact output first: the hook must not leave the seller owing a fee for IMD that never came
        (int256 got, int256 sold) = _trade(holder, key, false, 5 ether, _priceAfterBuying(-600));
        assertEq(got, 0);
        assertEq(sold, 0);
        (got, sold) = _trade(holder, key, false, -1_000 ether, _priceAfterBuying(-1_200));
        assertEq(got, 0);
        assertEq(sold, 0);
        assertEq(hook.pendingFees(), 0);
        assertEq(imd.balanceOf(address(holder)), 100 ether);
        assertEq(seal.balanceOf(address(holder)), 1_000_000 ether);

        (int256 paid, int256 bought) = _trade(holder, key, true, -100 ether, 0);
        assertEq(paid, -100 ether);
        assertGt(bought, 0);
        assertEq(hook.pendingFees(), 3 ether);
    }

    // =============================================================================================
    // Tiny and large amounts
    // =============================================================================================

    function test_tinyAmounts_everySwapShapeGoesThrough() public {
        uint256[7] memory dust = [uint256(1), 2, 33, 34, 35, 100, 1_000];
        PoolHarness wallet = _prime(10 ether);
        deal(address(imd), address(wallet), 1 ether);
        uint256 expected = hook.pendingFees();

        for (uint256 i = 0; i < dust.length; i++) {
            // buy, exact input: below 34 wei the 3% rounds down to nothing
            (int256 paid,) = _trade(wallet, key, true, -int256(dust[i]), 0);
            expected += _pct(dust[i]);
            assertEq(paid, -int256(dust[i]));
            assertEq(hook.pendingFees(), expected);
        }
        assertEq(_pct(33), 0);
        assertEq(_pct(34), 1);

        for (uint256 i = 0; i < dust.length; i++) {
            // buy, exact output
            (int256 paid, int256 bought) = _trade(wallet, key, true, int256(dust[i]), 0);
            assertEq(bought, int256(dust[i]));
            assertLe(paid, 0);
            // sell, exact input
            (int256 got, int256 sold) = _trade(wallet, key, false, -int256(dust[i]), 0);
            assertEq(sold, -int256(dust[i]));
            assertGe(got, 0);
            // sell, exact output
            uint256 before = hook.pendingFees();
            (got, sold) = _trade(wallet, key, false, int256(dust[i]), 0);
            assertEq(got, int256(dust[i]));
            assertLt(sold, 0);
            assertEq(hook.pendingFees() - before, _onTop(dust[i]));
        }
    }

    function test_largeAmounts_buyAndSell() public {
        // 2,000 times the opening market cap in one buy
        uint256 amountIn = 5_000_000 ether;
        PoolHarness wallet = _prime(amountIn);
        assertEq(hook.pendingFees(), 150_000 ether);
        uint256 bought = seal.balanceOf(address(wallet));
        assertGt(bought, 700_000_000 ether, "most of the pool's SEAL was bought");

        // and all of it sold back in one sell
        (int256 controlGot,) = _trade(controlTrader, control, false, -int256(bought), 0);
        (int256 got, int256 sold) = _trade(wallet, key, false, -int256(bought), 0);
        assertEq(sold, -int256(bought));
        assertEq(got, controlGot - int256(_pct(uint256(controlGot))));
        assertEq(hook.pendingFees(), 150_000 ether + _pct(uint256(controlGot)));
        _assertPoolsAgree();

        // an exact-output buy of three quarters of the pool
        (int256 controlPaid,) = _trade(controlTrader, control, true, 600_000_000 ether, 0);
        deal(address(imd), address(wallet), 1e30);
        uint256 before = hook.pendingFees();
        (int256 paid, int256 out) = _trade(wallet, key, true, 600_000_000 ether, 0);
        assertEq(out, 600_000_000 ether);
        assertEq(paid, controlPaid - int256(_onTop(uint256(-controlPaid))));
        assertEq(hook.pendingFees() - before, _onTop(uint256(-controlPaid)));
    }

    // =============================================================================================
    // Partial fills: the fee follows what actually filled
    // =============================================================================================

    function test_partialFill_buyExactInput() public {
        uint256 amountIn = 10_000 ether;
        uint160 limit = _priceAfterBuying(600);
        (int256 controlPaid, int256 controlBought) =
            _trade(controlTrader, control, true, -int256(amountIn - 300 ether), limit);
        uint256 filled = uint256(-controlPaid);
        assertLt(filled, 1_000 ether, "the price limit stopped the swap early");

        PoolHarness wallet = _wallet(amountIn, 0);
        (int256 paid, int256 bought) = _trade(wallet, key, true, -int256(amountIn), limit);

        assertEq(bought, controlBought);
        assertEq(paid, -int256(filled + _onTop(filled)), "the fee is charged on what filled, not on the request");
        assertEq(hook.pendingFees(), _onTop(filled));
        assertLt(hook.pendingFees(), 300 ether);
        assertEq(imd.balanceOf(address(wallet)), amountIn - filled - _onTop(filled), "the rest never left the wallet");
        assertEq(_sqrtPrice(key), limit);
        _assertPoolsAgree();
    }

    function test_partialFill_buyExactOutput() public {
        uint160 limit = _priceAfterBuying(600);
        (int256 controlPaid, int256 controlBought) = _trade(controlTrader, control, true, 700_000_000 ether, limit);
        assertLt(controlBought, 700_000_000 ether);

        PoolHarness wallet = _wallet(10_000 ether, 0);
        (int256 paid, int256 bought) = _trade(wallet, key, true, 700_000_000 ether, limit);
        assertEq(bought, controlBought);
        assertEq(paid, controlPaid - int256(_onTop(uint256(-controlPaid))));
        assertEq(hook.pendingFees(), _onTop(uint256(-controlPaid)));
        _assertPoolsAgree();
    }

    function test_partialFill_sellExactInput() public {
        PoolHarness wallet = _prime(1_000 ether);
        uint256 pendingBefore = hook.pendingFees();
        uint256 selling = seal.balanceOf(address(wallet));
        uint160 limit = TickMath.getSqrtPriceAtTick((_tick(key) + openTick) / 2);

        (int256 controlGot, int256 controlSold) = _trade(controlTrader, control, false, -int256(selling), limit);
        (int256 got, int256 sold) = _trade(wallet, key, false, -int256(selling), limit);

        assertGt(sold, -int256(selling), "the price limit stopped the swap early");
        assertEq(sold, controlSold);
        assertEq(got, controlGot - int256(_pct(uint256(controlGot))));
        assertEq(hook.pendingFees() - pendingBefore, _pct(uint256(controlGot)));
        _assertPoolsAgree();
    }

    function test_partialFill_sellExactOutput() public {
        PoolHarness wallet = _prime(1_000 ether);
        uint256 pendingBefore = hook.pendingFees();
        uint160 limit = TickMath.getSqrtPriceAtTick((_tick(key) + openTick) / 2);
        uint256 want = 900 ether; // more than the pool pays before the limit

        (int256 controlGot, int256 controlSold) =
            _trade(controlTrader, control, false, int256(want + _onTop(want)), limit);
        uint256 gross = uint256(controlGot);
        assertLt(gross, want);

        (int256 got, int256 sold) = _trade(wallet, key, false, int256(want), limit);
        assertEq(sold, controlSold);
        assertEq(got, int256(gross - _pct(gross)), "the seller keeps 97% of what the pool could pay");
        assertEq(hook.pendingFees() - pendingBefore, _pct(gross), "not 3% of the 900 IMD that was asked for");
        _assertPoolsAgree();
    }

    function test_priceLimitedSwapsChargeTheFilledAmountAtWalletGas() public {
        PoolHarness wallet = _wallet(10_000 ether, 0);
        uint160 buyLimit = _priceAfterBuying(600);
        bytes memory buy = abi.encodeCall(wallet.swap, (key, imdIs0, -10_000 ether, buyLimit, ""));
        assertSameAtWalletGas(address(this), address(wallet), buy);
        (int256 paid, int256 bought) = _trade(wallet, key, true, -10_000 ether, buyLimit);
        assertGt(bought, 0);
        assertGt(paid, -10_000 ether);
        uint256 buyFee = hook.pendingFees();
        assertGt(buyFee, 0);
        assertEq(buyFee, uint256(-paid) * 3 / 100);

        uint160 sellLimit = _priceAfterBuying(300);
        bytes memory sell = abi.encodeCall(wallet.swap, (key, !imdIs0, 1_000 ether, sellLimit, ""));
        assertSameAtWalletGas(address(this), address(wallet), sell);
        (int256 got, int256 sold) = _trade(wallet, key, false, 1_000 ether, sellLimit);
        assertLt(sold, 0);
        assertGt(got, 0);
        assertLt(got, 1_000 ether);
        uint256 sellFee = hook.pendingFees() - buyFee;
        assertEq(sellFee, (uint256(got) + sellFee) * 3 / 100);
    }

    /// @dev "Swap to this price" orders, sent with the largest amounts the types allow.
    function test_unboundedAmounts_swapToThePriceLimit() public {
        uint160 limit = _priceAfterBuying(600);
        PoolHarness wallet = _wallet(1_000_000 ether, 0);

        // buy, exact input, type(int256).min
        (int256 controlPaid, int256 controlBought) = _trade(controlTrader, control, true, type(int256).min, limit);
        (int256 paid, int256 bought) = _trade(wallet, key, true, type(int256).min, limit);
        assertEq(bought, controlBought);
        assertEq(paid, controlPaid - int256(_onTop(uint256(-controlPaid))));
        _assertPoolsAgree();

        // sell, exact input, type(int256).min
        uint160 back = _priceAfterBuying(300);
        (int256 controlGot, int256 controlSold) = _trade(controlTrader, control, false, type(int256).min, back);
        (int256 got, int256 sold) = _trade(wallet, key, false, type(int256).min, back);
        assertEq(sold, controlSold);
        assertEq(got, controlGot - int256(_pct(uint256(controlGot))));
        _assertPoolsAgree();

        // buy, exact output, type(int256).max
        (controlPaid, controlBought) = _trade(controlTrader, control, true, type(int256).max, limit);
        (paid, bought) = _trade(wallet, key, true, type(int256).max, limit);
        assertEq(bought, controlBought);
        assertEq(paid, controlPaid - int256(_onTop(uint256(-controlPaid))));
        _assertPoolsAgree();

        // sell, exact output, the largest amount a v4 delta can carry
        int256 most = int256(type(int128).max);
        (controlGot, controlSold) = _trade(controlTrader, control, false, most, back);
        (got, sold) = _trade(wallet, key, false, most, back);
        assertEq(sold, controlSold);
        assertEq(got, controlGot - int256(_pct(uint256(controlGot))));
        _assertPoolsAgree();
    }

    function test_exactOutputSellWithHeadroomFillsToThePriceLimit() public {
        PoolHarness wallet = _prime(1_000 ether);
        uint160 limit = TickMath.getSqrtPriceAtTick((_tick(key) + openTick) / 2);
        (int256 got,) = _trade(wallet, key, false, type(int256).max - int256(uint256(type(uint128).max)), limit);
        assertGt(got, 0);
    }

    /// @dev The ordinary case beside the freshly seeded one: the PoolManager already holds IMD.
    function test_buyOnAManagerAlreadyHoldingImd() public {
        controlTrader.modifyLiquidity(control, openTick - 6_000, openTick + 6_000, 1e24);
        assertGt(imd.balanceOf(address(manager)), 100 ether);
        PoolHarness wallet = _wallet(100 ether, 0);
        (int256 paid, int256 bought) = _trade(wallet, key, true, -100 ether, 0);
        assertEq(paid, -100 ether);
        assertGt(bought, 0);
        assertEq(hook.pendingFees(), 3 ether);
    }

    // =============================================================================================
    // Liquidity is never charged
    // =============================================================================================

    function test_addingAndRemovingLiquidityPaysNoHookFee() public {
        _prime(500 ether);
        uint256 pending = hook.pendingFees();
        PoolHarness lp = _wallet(1_000_000 ether, 1e30);
        int24 mid = (_tick(key) / TICK_SPACING) * TICK_SPACING;

        (BalanceDelta added,) = lp.modifyLiquidity(key, mid - 6_000, mid + 6_000, 1e22);
        (BalanceDelta controlAdded,) = controlTrader.modifyLiquidity(control, mid - 6_000, mid + 6_000, 1e22);
        assertEq(BalanceDelta.unwrap(added), BalanceDelta.unwrap(controlAdded));
        assertLt(_imdOf(added), 0);
        assertLt(_sealOf(added), 0);

        (BalanceDelta removed,) = lp.modifyLiquidity(key, mid - 6_000, mid + 6_000, -1e22);
        (BalanceDelta controlRemoved,) = controlTrader.modifyLiquidity(control, mid - 6_000, mid + 6_000, -1e22);
        assertEq(BalanceDelta.unwrap(removed), BalanceDelta.unwrap(controlRemoved));
        assertEq(hook.pendingFees(), pending, "no fee on adding or removing liquidity");
    }

    /// @dev The launch factory collects the pool's LP fees with a zero liquidity change.
    function test_factoryCollectsItsLpFeesInFull() public {
        PoolHarness wallet = _prime(1_000 ether);
        uint256 selling = seal.balanceOf(address(wallet)) / 2;
        _trade(controlTrader, control, false, -int256(selling), 0);
        _trade(wallet, key, false, -int256(selling), 0);
        uint256 pending = hook.pendingFees();

        (BalanceDelta collected, BalanceDelta fees) = factoryLp.modifyLiquidity(key, seedLower, seedUpper, 0);
        (BalanceDelta controlCollected,) = controlLp.modifyLiquidity(control, seedLower, seedUpper, 0);

        assertEq(BalanceDelta.unwrap(collected), BalanceDelta.unwrap(fees));
        assertEq(
            BalanceDelta.unwrap(collected), BalanceDelta.unwrap(controlCollected), "the hook takes none of the LP fees"
        );
        assertGt(_imdOf(collected), 0);
        assertGt(_sealOf(collected), 0);
        assertEq(imd.balanceOf(address(factoryLp)), uint256(_imdOf(collected)));
        assertEq(hook.pendingFees(), pending);
    }

    // =============================================================================================
    // claim
    // =============================================================================================

    function test_claim_anyoneCanCall_onlyTheCreatorIsPaid() public {
        _prime(1_000 ether);
        address anyone = makeAddr("anyone");
        assertEq(hook.pendingFees(), 30 ether);

        vm.prank(anyone);
        uint256 paid = hook.claim();

        assertEq(paid, 30 ether);
        assertEq(imd.balanceOf(CREATOR), 30 ether);
        assertEq(imd.balanceOf(anyone), 0);
        assertEq(imd.balanceOf(address(hook)), 0);
        assertEq(hook.pendingFees(), 0);
    }

    function test_unavailablePayoutLeavesTradesOpenAndAllFeesClaimableOnRetry() public {
        // Simulate IMD refusing transfers to the payout address. Pool settlement remains available.
        bytes memory reason = abi.encodeWithSignature("Error(string)", "IMD transfer unavailable");
        vm.mockCallRevert(address(imd), abi.encodePacked(IERC20.transfer.selector, abi.encode(CREATOR)), reason);
        PoolHarness holder = _prime(100 ether);
        vm.expectRevert(
            abi.encodeWithSelector(
                CustomRevert.WrappedError.selector,
                address(imd),
                IERC20.transfer.selector,
                reason,
                abi.encodePacked(CurrencyLibrary.ERC20TransferFailed.selector)
            )
        );
        hook.claim();
        assertEq(hook.pendingFees(), 3 ether, "failed transfer must roll back the burn");
        assertEq(imd.balanceOf(address(manager)), 197 ether, "includes the control trade");
        assertEq(imd.balanceOf(CREATOR), 0);

        (int256 proceeds,) = _trade(holder, key, false, -int256(seal.balanceOf(address(holder))), 0);
        assertGt(proceeds, 0);
        uint256 accrued = hook.pendingFees();
        uint256 sellFee = accrued - 3 ether;
        assertGt(sellFee, 0);
        assertEq(sellFee, (uint256(proceeds) + sellFee) * 3 / 100);
        vm.clearMockedCalls();
        assertSameAtWalletGas(address(holder), address(hook), abi.encodeCall(hook.claim, ()));
        vm.prank(address(holder));
        assertEq(hook.claim(), accrued);
        assertEq(imd.balanceOf(CREATOR), accrued);
        assertEq(hook.pendingFees(), 0);
        assertEq(hook.claim(), 0);
    }

    function test_claimPaysOnlyAccruedFeesAfterPlainTokenTransfers() public {
        _prime(100 ether);
        seal.transfer(address(hook), 7 ether);
        imd.mint(address(this), 5 ether);
        imd.transfer(address(hook), 5 ether);
        assertEq(hook.claim(), 3 ether);
        assertEq(imd.balanceOf(CREATOR), 3 ether);
        assertEq(seal.balanceOf(CREATOR), 0);
        assertEq(hook.claim(), 0);
        assertEq(imd.balanceOf(address(hook)), 5 ether);
        assertEq(seal.balanceOf(address(hook)), 7 ether);
    }

    function test_claim_withNothingPendingPaysNothing() public {
        assertEq(hook.claim(), 0);
        _prime(1_000 ether);
        assertEq(hook.claim(), 30 ether);
        assertEq(hook.claim(), 0, "nothing can be claimed twice");
        assertEq(imd.balanceOf(CREATOR), 30 ether);
    }

    function test_claim_accumulatesAcrossBuysAndSells() public {
        PoolHarness wallet = _prime(1_000 ether);
        hook.claim();
        _trade(wallet, key, false, -int256(seal.balanceOf(address(wallet))), 0);
        uint256 sellFees = hook.pendingFees();
        assertGt(sellFees, 0);
        vm.prank(address(wallet));
        hook.claim();
        assertEq(imd.balanceOf(CREATOR), 30 ether + sellFees);
    }

    /// @dev After every position is withdrawn and the fees claimed, the PoolManager owes nobody: it is
    /// left with rounding dust only, so the claim never drew on liquidity providers' funds.
    function test_conservation_feesNeverComeOutOfLiquidity() public {
        PoolHarness wallet = _wallet(1_000 ether, 0);
        _trade(wallet, key, true, -1_000 ether, 0);
        _trade(wallet, key, false, -int256(seal.balanceOf(address(wallet))), 0);
        hook.claim();
        factoryLp.modifyLiquidity(key, seedLower, seedUpper, -int256(uint256(seedLiquidity)));

        assertLt(imd.balanceOf(address(manager)), 1_000, "IMD dust only");
        // the control pool's untouched seed is all the SEAL the manager still holds
        assertLt(seal.balanceOf(address(manager)) - _controlSeed(), 1_000, "SEAL dust only");
        assertEq(
            imd.balanceOf(address(wallet)) + imd.balanceOf(CREATOR) + imd.balanceOf(address(factoryLp))
                + imd.balanceOf(address(manager)),
            1_000 ether
        );
    }

    function _controlSeed() private view returns (uint256) {
        return POOL_SEED - seal.balanceOf(address(controlLp));
    }

    // =============================================================================================
    // Fuzz
    // =============================================================================================

    function testFuzz_buyExactInput(uint256 amountIn, uint256 ticks) public {
        amountIn = bound(amountIn, 1, 100_000_000 ether);
        uint160 limit = _priceAfterBuying(int24(int256(bound(ticks, 1, 400_000))));
        uint256 requestFee = _pct(amountIn);

        (int256 controlPaid, int256 controlBought) =
            _trade(controlTrader, control, true, -int256(amountIn - requestFee), limit);
        uint256 filled = uint256(-controlPaid);
        uint256 fee = requestFee;
        if (filled < amountIn - requestFee && _onTop(filled) < fee) fee = _onTop(filled);

        PoolHarness wallet = _wallet(amountIn, 0);
        (int256 paid, int256 bought) = _trade(wallet, key, true, -int256(amountIn), limit);

        assertEq(paid, -int256(filled + fee));
        assertEq(bought, controlBought);
        assertEq(hook.pendingFees(), fee);
        assertLe(fee * 10_000, (filled + fee) * 300, "never more than 3% of what the buyer paid");
        _assertPoolsAgree();
    }

    function testFuzz_buyExactOutput(uint256 want, uint256 ticks) public {
        want = bound(want, 1, 790_000_000 ether);
        uint160 limit = _priceAfterBuying(int24(int256(bound(ticks, 1, 400_000))));

        (int256 controlPaid, int256 controlBought) = _trade(controlTrader, control, true, int256(want), limit);
        uint256 fee = _onTop(uint256(-controlPaid));

        PoolHarness wallet = _wallet(1e30, 0);
        (int256 paid, int256 bought) = _trade(wallet, key, true, int256(want), limit);

        assertEq(bought, controlBought);
        assertEq(paid, controlPaid - int256(fee));
        assertEq(hook.pendingFees(), fee);
        _assertPoolsAgree();
    }

    function testFuzz_sellExactInput(uint256 primeIn, uint256 share) public {
        PoolHarness wallet = _prime(bound(primeIn, 1e15, 1_000_000 ether));
        uint256 pendingBefore = hook.pendingFees();
        uint256 selling = seal.balanceOf(address(wallet)) * bound(share, 1, 10_000) / 10_000;
        vm.assume(selling != 0);

        (int256 controlGot,) = _trade(controlTrader, control, false, -int256(selling), 0);
        (int256 got, int256 sold) = _trade(wallet, key, false, -int256(selling), 0);
        uint256 fee = _pct(uint256(controlGot));

        assertEq(sold, -int256(selling));
        assertEq(got, controlGot - int256(fee));
        assertEq(hook.pendingFees() - pendingBefore, fee);
        _assertPoolsAgree();
    }

    /// @dev Asks for up to twice the IMD the pool holds, so both full and partial fills are covered.
    function testFuzz_sellExactOutput(uint256 want) public {
        PoolHarness wallet = _prime(1_000 ether);
        deal(address(seal), address(wallet), 1e30);
        uint256 pendingBefore = hook.pendingFees();
        want = bound(want, 1, 2_000 ether);
        uint256 fee = _onTop(want);

        (int256 controlGot, int256 controlSold) = _trade(controlTrader, control, false, int256(want + fee), 0);
        uint256 available = uint256(controlGot);
        if (available < want + fee && _pct(available) < fee) fee = _pct(available);
        uint256 poolPays = available < want + fee ? available : want + fee;

        (int256 got, int256 sold) = _trade(wallet, key, false, int256(want), 0);

        assertEq(got, int256(poolPays - fee));
        assertEq(hook.pendingFees() - pendingBefore, fee);
        assertLe(fee * 10_000, poolPays * 300, "never more than 3% of what the pool paid");
        if (poolPays == available) assertEq(sold, controlSold);
        assertGe(got, 0, "a seller never ends up owing IMD");
    }

    function testFuzz_claimPaysOnlyTheCreator(address caller, uint256 amountIn) public {
        vm.assume(caller != CREATOR && caller != address(manager) && caller != address(0));
        amountIn = bound(amountIn, 34, 1_000_000 ether);
        _prime(amountIn);
        uint256 callerBefore = imd.balanceOf(caller);

        vm.prank(caller);
        uint256 paid = hook.claim();

        assertEq(paid, _pct(amountIn));
        assertEq(imd.balanceOf(CREATOR), _pct(amountIn));
        assertEq(imd.balanceOf(caller), callerBefore);
        assertEq(hook.pendingFees(), 0);
    }

    // ---- helpers ----------------------------------------------------------------------------------

    /// @dev Whether `data` contains `selector`: the PoolManager wraps a hook's revert in its own error.
    function _contains(bytes memory data, bytes4 selector) internal pure returns (bool) {
        if (data.length < 4) return false;
        for (uint256 i = 0; i <= data.length - 4; i++) {
            if (
                data[i] == selector[0] && data[i + 1] == selector[1] && data[i + 2] == selector[2]
                    && data[i + 3] == selector[3]
            ) {
                return true;
            }
        }
        return false;
    }
}

contract SealFeeHookImdIsCurrency0Test is SealFeeHookBehaviour {
    function _imdIsCurrency0() internal pure override returns (bool) {
        return true;
    }
}

contract SealFeeHookImdIsCurrency1Test is SealFeeHookBehaviour {
    function _imdIsCurrency0() internal pure override returns (bool) {
        return false;
    }
}
