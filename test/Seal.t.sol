// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {IERC20Errors} from "@openzeppelin/contracts/interfaces/draft-IERC6093.sol";
import {Seal} from "../src/Seal.sol";

contract SealTest is Test {
    Seal internal seal;
    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");

    function setUp() public {
        seal = new Seal();
    }

    function test_nameSymbolDecimals() public view {
        assertEq(seal.name(), "Seal");
        assertEq(seal.symbol(), "SEAL");
        assertEq(seal.decimals(), 18);
    }

    function test_wholeSupplyIsMintedOnceToTheDeployer() public view {
        assertEq(seal.totalSupply(), 1_000_000_000 ether);
        assertEq(seal.totalSupply(), 1e27);
        assertEq(seal.balanceOf(address(this)), 1e27);
    }

    function test_transferMovesExactlyTheAmount() public {
        assertTrue(seal.transfer(alice, 123 ether));
        assertEq(seal.balanceOf(alice), 123 ether);
        assertEq(seal.balanceOf(address(this)), 1e27 - 123 ether);
        assertEq(seal.totalSupply(), 1e27);
    }

    function test_transferFromSpendsTheAllowance() public {
        seal.approve(alice, 10 ether);
        vm.prank(alice);
        assertTrue(seal.transferFrom(address(this), bob, 4 ether));
        assertEq(seal.balanceOf(bob), 4 ether);
        assertEq(seal.allowance(address(this), alice), 6 ether);
    }

    function test_transferBeyondBalanceReverts() public {
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(IERC20Errors.ERC20InsufficientBalance.selector, alice, 0, 1));
        seal.transfer(bob, 1);
    }

    function test_transferFromWithoutAllowanceReverts() public {
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(IERC20Errors.ERC20InsufficientAllowance.selector, alice, 0, 1));
        seal.transferFrom(address(this), alice, 1);
    }

    function test_failedTransferFromPreservesAllowanceUntilTheHolderIsFunded() public {
        vm.prank(alice);
        seal.approve(bob, 10 ether);
        vm.expectRevert(abi.encodeWithSelector(IERC20Errors.ERC20InsufficientBalance.selector, alice, 0, 10 ether));
        vm.prank(bob);
        seal.transferFrom(alice, bob, 10 ether);
        assertEq(seal.allowance(alice, bob), 10 ether);
        assertEq(seal.balanceOf(bob), 0);

        seal.transfer(alice, 10 ether);
        vm.prank(bob);
        assertTrue(seal.transferFrom(alice, bob, 10 ether));
        assertEq(seal.allowance(alice, bob), 0);
        assertEq(seal.balanceOf(alice), 0);
        assertEq(seal.balanceOf(bob), 10 ether);
    }

    /// @dev No mint, burn, owner, pause, blocklist or upgrade entry point exists on the token.
    function test_noPrivilegedEntryPointExists() public {
        string[12] memory signatures = [
            "mint(address,uint256)",
            "burn(uint256)",
            "burnFrom(address,uint256)",
            "owner()",
            "transferOwnership(address)",
            "pause()",
            "unpause()",
            "blacklist(address)",
            "setFee(uint256)",
            "setTax(uint256)",
            "upgradeTo(address)",
            "initialize(address)"
        ];
        for (uint256 i = 0; i < signatures.length; i++) {
            (bool ok,) = address(seal).call(abi.encodeWithSignature(signatures[i], alice, uint256(1)));
            assertFalse(ok, signatures[i]);
        }
        assertEq(seal.totalSupply(), 1e27);
    }

    function testFuzz_transferHasNoTax(address to, uint256 amount) public {
        vm.assume(to != address(0) && to != address(this));
        amount = bound(amount, 0, 1e27);
        assertTrue(seal.transfer(to, amount));
        assertEq(seal.balanceOf(to), amount);
        assertEq(seal.balanceOf(address(this)), 1e27 - amount);
        assertEq(seal.totalSupply(), 1e27);
    }
}
