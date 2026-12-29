// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {Currency} from "v4-core/src/types/Currency.sol";
import {V4Router} from "v4-periphery/src/V4Router.sol";
import {ReentrancyLock} from "v4-periphery/src/base/ReentrancyLock.sol";

/// @notice Uniswap's own `V4Router` (v4-periphery, unmodified) behind the thinnest possible entry point.
/// @dev `V4Router` is the swap engine inside Uniswap's Universal Router: the same actions, the same
/// encoding, the same calls into the PoolManager, and it always swaps with no price limit. The
/// Universal Router pulls the user's tokens through Permit2; this entry point pulls the input from its
/// caller up front, settles from its own balance and refunds what the swap did not use, which is the
/// Universal Router's `payerIsUser = false` path.
contract TestV4Router is V4Router, ReentrancyLock {
    constructor(IPoolManager manager) V4Router(manager) {}

    /// @param input The currency the caller pays with. @param maxInput How much of it to pull.
    /// @param unlockData `abi.encode(bytes actions, bytes[] params)`, as the Universal Router's V4_SWAP takes.
    function execute(Currency input, uint256 maxInput, bytes calldata unlockData) external isNotLocked {
        IERC20 erc20 = IERC20(Currency.unwrap(input));
        require(erc20.transferFrom(msg.sender, address(this), maxInput), "pull");
        _executeActions(unlockData);
        uint256 unused = erc20.balanceOf(address(this));
        if (unused != 0) require(erc20.transfer(msg.sender, unused), "refund");
    }

    function msgSender() public view override returns (address) {
        return _getLocker();
    }

    function _pay(Currency currency, address payer, uint256 amount) internal override {
        require(payer == address(this), "the router pays from its own balance");
        require(IERC20(Currency.unwrap(currency)).transfer(address(poolManager), amount), "pay");
    }
}
