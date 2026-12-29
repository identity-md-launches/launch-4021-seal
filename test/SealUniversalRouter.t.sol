// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.26;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IAllowanceTransfer} from "permit2/src/interfaces/IAllowanceTransfer.sol";
import {Currency} from "v4-core/src/types/Currency.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {Actions} from "v4-periphery/src/libraries/Actions.sol";
import {IV4Router} from "v4-periphery/src/interfaces/IV4Router.sol";
import {SealFixture} from "./utils/SealFixture.sol";
import {PoolHarness} from "./utils/PoolHarness.sol";
import {WalletGas} from "./utils/WalletGas.sol";
import {DeployPermit2} from "./vendor/uniswap/DeployPermit2.sol";
import {UNIVERSAL_ROUTER_V2_INITCODE} from "./vendor/uniswap/UniversalRouterV2Bytecode.sol";

interface IUniversalRouterV2 {
    function execute(bytes calldata commands, bytes[] calldata inputs, uint256 deadline) external payable;
}

/// @dev Universal Router 2.0.0 predates the per-hop price field in the vendored periphery.
/// These two single-hop actions have the same ABI layout. The last amount is minOut or maxIn.
struct SingleSwap {
    PoolKey poolKey;
    bool zeroForOne;
    uint128 amount;
    uint128 limit;
    bytes hookData;
}

struct RouterParameters {
    address permit2;
    address weth9;
    address v2Factory;
    address v3Factory;
    bytes32 pairInitCodeHash;
    bytes32 poolInitCodeHash;
    address v4PoolManager;
    address v3NFTPositionManager;
    address v4PositionManager;
}

contract SealUniversalRouterTest is SealFixture, WalletGas {
    IUniversalRouterV2 internal universal;
    IAllowanceTransfer internal permit2;
    address internal buyer;

    function _imdIsCurrency0() internal pure override returns (bool) {
        return true;
    }

    function setUp() public override {
        super.setUp();
        permit2 = IAllowanceTransfer(new DeployPermit2().deployPermit2());
        RouterParameters memory config;
        config.permit2 = address(permit2);
        config.v4PoolManager = address(manager);
        bytes memory creation = bytes.concat(UNIVERSAL_ROUTER_V2_INITCODE, abi.encode(config));
        address deployed;
        assembly ("memory-safe") {
            deployed := create(0, add(creation, 32), mload(creation))
        }
        assertGt(deployed.code.length, 0, "router deployment");
        universal = IUniversalRouterV2(deployed);
        buyer = makeAddr("Seal buyer");
        imd.mint(buyer, 100 ether);
    }

    /// @dev The wallet gives ordinary token and Permit2 allowances once, as in the user-paid route.
    function _approve(IERC20 input, uint160 amount) private {
        vm.startPrank(buyer);
        input.approve(address(permit2), amount);
        permit2.approve(address(input), address(universal), amount, type(uint48).max);
        vm.stopPrank();
    }

    function _plan(bool buy, bool exactIn, uint128 amount, uint128 limit) private view returns (bytes[] memory inputs) {
        (Currency input, Currency output) = _currencies(buy);
        bytes[] memory params = new bytes[](3);
        params[0] = abi.encode(SingleSwap(key, buy == imdIs0, amount, limit, ""));
        params[1] = abi.encode(input, uint256(exactIn ? amount : limit));
        params[2] = abi.encode(output, uint256(exactIn ? limit : amount));
        uint256 swap = exactIn ? Actions.SWAP_EXACT_IN_SINGLE : Actions.SWAP_EXACT_OUT_SINGLE;
        bytes memory actions = abi.encodePacked(uint8(swap), uint8(Actions.SETTLE_ALL), uint8(Actions.TAKE_ALL));
        inputs = new bytes[](1);
        inputs[0] = abi.encode(actions, params);
    }

    function _execute(bytes[] memory plan) private {
        vm.prank(buyer);
        universal.execute(hex"10", plan, block.timestamp);
    }

    function test_freshWalletSellsItsEntirePurchaseWithPermit2() public {
        assertEq(seal.balanceOf(buyer), 0);
        assertEq(imd.balanceOf(address(manager)), 0);
        _approve(imd, 100 ether);
        _execute(_plan(true, true, 100 ether, 1));
        uint128 bought = uint128(seal.balanceOf(buyer));
        assertGt(bought, 0);
        assertEq(imd.balanceOf(buyer), 0);
        assertEq(hook.pendingFees(), 3 ether);

        _approve(seal, bought);
        _execute(_plan(false, true, bought, 1));
        assertEq(seal.balanceOf(buyer), 0);
        uint256 proceeds = imd.balanceOf(buyer);
        assertGt(proceeds, 0);
        uint256 sellFee = hook.pendingFees() - 3 ether;
        assertEq(sellFee, (proceeds + sellFee) * 3 / 100);
        assertEq(imd.balanceOf(address(universal)), 0);
        assertEq(seal.balanceOf(address(universal)), 0);
        assertEq(imd.balanceOf(CREATOR), 0);
        uint256 accrued = hook.pendingFees();
        vm.prank(buyer);
        assertEq(hook.claim(), accrued);
        assertEq(imd.balanceOf(CREATOR), accrued);
        assertEq(imd.balanceOf(buyer), proceeds);
        assertEq(hook.pendingFees(), 0);
    }

    function test_exactOutputUsesOnlyTheRequiredAllowanceInBothDirections() public {
        uint128 want = 1_000_000 ether;
        _approve(imd, 100 ether);
        (int256 poolPaid,) = _trade(controlTrader, control, true, int256(uint256(want)), 0);
        uint256 fee = _onTop(uint256(-poolPaid));
        _execute(_plan(true, false, want, 100 ether));
        assertEq(seal.balanceOf(buyer), want);
        uint256 left = imd.balanceOf(buyer);
        assertEq(left, 100 ether - uint256(-poolPaid) - fee);
        (uint160 allowance,,) = permit2.allowance(buyer, address(imd), address(universal));
        assertEq(allowance, left);
        assertEq(hook.pendingFees(), fee);

        _approve(seal, want);
        uint256 saleFee = _onTop(1 ether);
        (, int256 poolSold) = _trade(controlTrader, control, false, int256(1 ether + saleFee), 0);
        _execute(_plan(false, false, 1 ether, want));
        assertEq(imd.balanceOf(buyer), left + 1 ether);
        assertEq(seal.balanceOf(buyer), want - uint256(-poolSold));
        (allowance,,) = permit2.allowance(buyer, address(seal), address(universal));
        assertEq(allowance, seal.balanceOf(buyer));
        assertEq(hook.pendingFees(), fee + saleFee);
        _assertPoolsAgree();
    }

    function test_firstRouterSwapCanBeASaleAgainstOpeningImdLiquidity() public {
        PoolHarness lp = new PoolHarness(manager);
        seal.transfer(address(lp), 10_000_000 ether);
        imd.mint(address(lp), 100 ether);
        lp.modifyLiquidity(key, openTick - 6_000, openTick + 6_000, 1e22);
        seal.transfer(buyer, 1_000_000 ether);
        _approve(seal, 1_000_000 ether);
        assertEq(hook.pendingFees(), 0);

        _execute(_plan(false, false, 1 ether, 1_000_000 ether));
        assertEq(imd.balanceOf(buyer), 101 ether);
        assertGt(seal.balanceOf(buyer), 0);
        assertLt(seal.balanceOf(buyer), 1_000_000 ether);
        assertEq(hook.pendingFees(), _onTop(1 ether));
    }

    function test_failedSettlementRollsBackSwapAndFeeBeforeRetry() public {
        _approve(imd, 99 ether);
        uint160 price = _sqrtPrice(key);
        bytes[] memory plan = _plan(true, true, 100 ether, 1);
        vm.expectRevert(abi.encodeWithSelector(IAllowanceTransfer.InsufficientAllowance.selector, 99 ether));
        _execute(plan);
        assertEq(_sqrtPrice(key), price);
        assertEq(hook.pendingFees(), 0);
        assertEq(imd.balanceOf(address(manager)), 0);
        assertEq(imd.balanceOf(buyer), 100 ether);
        assertEq(seal.balanceOf(buyer), 0);

        _approve(imd, 100 ether);
        _execute(plan);
        assertGt(seal.balanceOf(buyer), 0);
        assertEq(hook.pendingFees(), 3 ether);
    }

    function test_exactOutputBuyAboveMaxInputRollsBackPoolAndPermit2() public {
        _approve(imd, 100 ether);
        uint128 want = 1_000_000 ether;
        (int256 paid,) = _trade(controlTrader, control, true, int256(uint256(want)), 0);
        uint128 required = uint128(uint256(-paid) + _onTop(uint256(-paid)));
        bytes[] memory capped = _plan(true, false, want, required - 1);
        uint160 price = _sqrtPrice(key);

        vm.expectRevert(abi.encodeWithSelector(IV4Router.V4TooMuchRequested.selector, required - 1, required));
        _execute(capped);
        assertEq(_sqrtPrice(key), price);
        assertEq(imd.balanceOf(buyer), 100 ether);
        assertEq(seal.balanceOf(buyer), 0);
        assertEq(hook.pendingFees(), 0);
        (uint160 allowance,,) = permit2.allowance(buyer, address(imd), address(universal));
        assertEq(allowance, 100 ether);

        _execute(_plan(true, false, want, required));
        assertEq(seal.balanceOf(buyer), want);
        assertEq(imd.balanceOf(buyer), 100 ether - required);
        _assertPoolsAgree();
    }

    function _atWalletGas(bytes[] memory plan) private {
        assertSameAtWalletGas(
            buyer, address(universal), abi.encodeCall(universal.execute, (hex"10", plan, block.timestamp))
        );
    }

    function test_userPaidSwapsAtWalletGas() public {
        _approve(imd, 100 ether);
        bytes[] memory buy = _plan(true, true, 100 ether, 1);
        _atWalletGas(buy);
        _atWalletGas(_plan(true, false, 1_000_000 ether, 100 ether));

        _execute(buy);
        uint128 bought = uint128(seal.balanceOf(buyer));
        _approve(seal, bought);
        _atWalletGas(_plan(false, true, bought, 1));
        _atWalletGas(_plan(false, false, 1 ether, bought));
    }
}
