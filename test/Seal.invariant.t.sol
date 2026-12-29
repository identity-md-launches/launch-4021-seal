// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {Seal} from "../src/Seal.sol";

contract SealLedgerHandler is Test {
    Seal internal immutable token;
    address[3] internal holders;
    mapping(address => uint256) public expectedBalance;
    mapping(address owner => mapping(address spender => uint256)) public expectedAllowance;
    bool public rejectedValidCall;

    constructor(Seal token_, address[3] memory holders_) {
        token = token_;
        holders = holders_;
        for (uint256 i; i < holders.length; ++i) {
            expectedBalance[holders[i]] = token.balanceOf(holders[i]);
        }
    }

    function transfer(uint8 senderIndex, uint8 toIndex, uint256 amount) external {
        address sender = holders[senderIndex % 3];
        address to = holders[toIndex % 3];
        amount = bound(amount, 0, expectedBalance[sender]);
        _callAs(sender, abi.encodeCall(token.transfer, (to, amount)));
        expectedBalance[sender] -= amount;
        expectedBalance[to] += amount;
    }

    function approve(uint8 ownerIndex, uint8 spenderIndex, uint256 amount, bool unlimited) external {
        address owner = holders[ownerIndex % 3];
        address spender = holders[spenderIndex % 3];
        amount = unlimited ? type(uint256).max : bound(amount, 0, token.SUPPLY());
        _callAs(owner, abi.encodeCall(token.approve, (spender, amount)));
        expectedAllowance[owner][spender] = amount;
    }

    function transferFrom(uint8 ownerIndex, uint8 spenderIndex, uint8 toIndex, uint256 amount) external {
        address owner = holders[ownerIndex % 3];
        address spender = holders[spenderIndex % 3];
        address to = holders[toIndex % 3];
        uint256 allowance = expectedAllowance[owner][spender];
        uint256 balance = expectedBalance[owner];
        amount = bound(amount, 0, allowance < balance ? allowance : balance);
        _callAs(spender, abi.encodeCall(token.transferFrom, (owner, to, amount)));
        expectedBalance[owner] -= amount;
        expectedBalance[to] += amount;
        if (allowance != type(uint256).max) expectedAllowance[owner][spender] -= amount;
    }

    // The project permits invariant handler reverts. Keep a failed valid operation visible to the invariant.
    function _callAs(address sender, bytes memory data) private {
        vm.prank(sender);
        (bool success, bytes memory result) = address(token).call(data);
        if (!success || keccak256(result) != keccak256(abi.encode(true))) rejectedValidCall = true;
    }
}

contract SealLedgerInvariantTest is Test {
    Seal internal token;
    SealLedgerHandler internal handler;
    address[3] internal holders;

    function setUp() public {
        token = new Seal();
        holders = [makeAddr("holder A"), makeAddr("holder B"), makeAddr("holder C")];
        token.transfer(holders[0], 500_000_000 ether);
        token.transfer(holders[1], 300_000_000 ether);
        token.transfer(holders[2], 200_000_000 ether);
        handler = new SealLedgerHandler(token, holders);
        // Include usable allowances from the start. Random approvals can replace or revoke them.
        handler.approve(0, 1, 200_000_000 ether, false);
        handler.approve(1, 2, 0, true);
        targetContract(address(handler));
    }

    /// forge-config: default.invariant.runs = 128
    /// forge-config: default.invariant.depth = 64
    function invariant_transfersConserveSupplyAndRespectEveryAllowance() public view {
        assertFalse(handler.rejectedValidCall(), "a funded, authorized ERC20 operation failed");
        uint256 total;
        for (uint256 i; i < holders.length; ++i) {
            address owner = holders[i];
            uint256 balance = token.balanceOf(owner);
            assertEq(balance, handler.expectedBalance(owner), "holder balance");
            total += balance;
            for (uint256 j; j < holders.length; ++j) {
                address spender = holders[j];
                assertEq(token.allowance(owner, spender), handler.expectedAllowance(owner, spender), "allowance");
            }
        }
        assertEq(total, 1_000_000_000 ether);
        assertEq(token.totalSupply(), total);
    }
}
