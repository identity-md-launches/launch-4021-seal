// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {StateLibrary} from "v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {BalanceDelta} from "v4-core/src/types/BalanceDelta.sol";
import {SealFeeHook} from "../src/SealFeeHook.sol";
import {PoolHarness} from "./utils/PoolHarness.sol";
import {SealFixture} from "./utils/SealFixture.sol";

/// @notice Random sequences of buys, sells and claims. Every trade is first made on the control pool,
/// which has no hook, and the hooked pool must then charge exactly the fee the README states and
/// otherwise behave identically. A disagreement is counted rather than reverted, so it cannot be lost.
contract SealHandler is Test {
    using StateLibrary for IPoolManager;

    IPoolManager internal immutable manager;
    SealFeeHook internal immutable hook;
    PoolHarness internal immutable wallet;
    PoolHarness internal immutable controlWallet;
    bool internal immutable imdIs0;
    PoolKey internal key;
    PoolKey internal control;

    uint256 public expectedFees;
    uint256 public expectedClaimed;
    uint256 public violations;
    uint256 public trades;

    constructor(
        IPoolManager manager_,
        SealFeeHook hook_,
        PoolKey memory key_,
        PoolKey memory control_,
        PoolHarness wallet_,
        PoolHarness controlWallet_,
        bool imdIs0_
    ) {
        manager = manager_;
        hook = hook_;
        key = key_;
        control = control_;
        wallet = wallet_;
        controlWallet = controlWallet_;
        imdIs0 = imdIs0_;
    }

    function buyExactInput(uint256 amountIn, uint256 limitSeed) external {
        amountIn = bound(amountIn, 1, 1_000_000 ether);
        uint160 limit = _limit(true, limitSeed);
        uint256 fee = amountIn * 300 / 10_000;
        (int256 controlPaid, int256 controlBought) =
            _trade(controlWallet, control, true, -int256(amountIn - fee), limit);
        uint256 filled = uint256(-controlPaid);
        if (filled < amountIn - fee && filled * 300 / 9_700 < fee) fee = filled * 300 / 9_700;

        (int256 paid, int256 bought) = _trade(wallet, key, true, -int256(amountIn), limit);
        _record(fee, paid == -int256(filled + fee) && bought == controlBought);
    }

    function buyExactOutput(uint256 want, uint256 limitSeed) external {
        want = bound(want, 1, 500_000_000 ether);
        uint160 limit = _limit(true, limitSeed);
        (int256 controlPaid, int256 controlBought) = _trade(controlWallet, control, true, int256(want), limit);
        uint256 fee = uint256(-controlPaid) * 300 / 9_700;

        (int256 paid, int256 bought) = _trade(wallet, key, true, int256(want), limit);
        _record(fee, paid == controlPaid - int256(fee) && bought == controlBought);
    }

    function sellExactInput(uint256 amountIn, uint256 limitSeed) external {
        amountIn = bound(amountIn, 1, 1_000_000_000 ether);
        uint160 limit = _limit(false, limitSeed);
        (int256 controlGot, int256 controlSold) = _trade(controlWallet, control, false, -int256(amountIn), limit);
        uint256 fee = uint256(controlGot) * 300 / 10_000;

        (int256 got, int256 sold) = _trade(wallet, key, false, -int256(amountIn), limit);
        _record(fee, got == controlGot - int256(fee) && sold == controlSold);
    }

    function sellExactOutput(uint256 want, uint256 limitSeed) external {
        want = bound(want, 1, 1_000_000 ether);
        uint160 limit = _limit(false, limitSeed);
        uint256 fee = want * 300 / 9_700;
        (int256 controlGot, int256 controlSold) = _trade(controlWallet, control, false, int256(want + fee), limit);
        uint256 available = uint256(controlGot);
        if (available < want + fee && available * 300 / 10_000 < fee) fee = available * 300 / 10_000;

        (int256 got, int256 sold) = _trade(wallet, key, false, int256(want), limit);
        _record(fee, got == int256(available - fee) && sold == controlSold);
    }

    function claim(address caller) external {
        vm.prank(caller);
        try hook.claim() returns (uint256 payout) {
            if (payout != expectedFees - expectedClaimed) violations++;
            expectedClaimed = expectedFees;
        } catch {
            violations++;
        }
    }

    function _record(uint256 fee, bool asExpected) private {
        expectedFees += fee;
        trades++;
        if (!asExpected) violations++;
    }

    /// @dev No limit one time in three, otherwise a price up to 20,000 ticks ahead of the current one.
    function _limit(bool buy, uint256 seed) private view returns (uint160) {
        bool zeroForOne = buy == imdIs0;
        if (seed % 3 == 0) return zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1;
        (, int24 tick,,) = manager.getSlot0(control.toId());
        int256 target = int256(tick) + (zeroForOne ? -int256(1 + seed % 20_000) : int256(1 + seed % 20_000));
        if (target < TickMath.MIN_TICK + 1) target = TickMath.MIN_TICK + 1;
        if (target > TickMath.MAX_TICK - 1) target = TickMath.MAX_TICK - 1;
        return TickMath.getSqrtPriceAtTick(int24(target));
    }

    function _trade(PoolHarness from, PoolKey memory pool, bool buy, int256 amount, uint160 limit)
        private
        returns (int256 imdDelta, int256 sealDelta)
    {
        BalanceDelta delta;
        if (from == controlWallet) {
            // An infeasible control trade (for example a limit already reached) has no fill to compare.
            delta = from.swap(pool, buy == imdIs0, amount, limit, "");
        } else {
            // The control trade filled. Surface an unexpected hook revert even when fail_on_revert is false.
            try from.swap(pool, buy == imdIs0, amount, limit, "") returns (BalanceDelta fill) {
                delta = fill;
            } catch {
                violations++;
                return (0, 0);
            }
        }
        (imdDelta, sealDelta) = imdIs0
            ? (int256(delta.amount0()), int256(delta.amount1()))
            : (int256(delta.amount1()), int256(delta.amount0()));
    }
}

abstract contract SealFeeHookInvariants is SealFixture {
    SealHandler internal handler;

    function setUp() public override {
        super.setUp();
        handler = new SealHandler(_pm(), hook, key, control, _wallet(1e36, 1e36), controlTrader, imdIs0);
        targetContract(address(handler));
    }

    /// @dev Every trade paid exactly the stated fee and nothing else differed from a pool with no hook.
    function invariant_everyTradePaidExactlyTheStatedFee() public view {
        assertEq(handler.violations(), 0);
        assertEq(_sqrtPrice(key), _sqrtPrice(control));
    }

    /// @dev Every fee ever charged is either still pending or already with the creator: none is lost,
    /// none is created, none goes anywhere else.
    function invariant_feesAreEitherPendingOrWithTheCreator() public view {
        assertEq(imd.balanceOf(CREATOR), handler.expectedClaimed());
        assertEq(hook.pendingFees(), handler.expectedFees() - handler.expectedClaimed());
    }

    /// @dev The hook never holds a token and never holds a SEAL claim; its IMD claims are backed.
    function invariant_theHookHoldsOnlyBackedImdClaims() public view {
        assertEq(imd.balanceOf(address(hook)), 0);
        assertEq(seal.balanceOf(address(hook)), 0);
        assertEq(manager.balanceOf(address(hook), uint256(uint160(address(seal)))), 0);
        assertGe(imd.balanceOf(address(manager)), hook.pendingFees());
    }
}

contract SealFeeHookInvariantsImdIsCurrency0Test is SealFeeHookInvariants {
    function _imdIsCurrency0() internal pure override returns (bool) {
        return true;
    }
}

contract SealFeeHookInvariantsImdIsCurrency1Test is SealFeeHookInvariants {
    function _imdIsCurrency0() internal pure override returns (bool) {
        return false;
    }
}
