// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

/// @title Seal (SEAL)
/// @notice The launch token: a plain fixed-supply ERC-20 with 18 decimals.
/// @dev The whole supply, 1,000,000,000 SEAL, is minted once to the deployer (the launch factory).
/// There is no mint, burn, owner, pause, blocklist, transfer fee or upgrade path; the 3% swap fee
/// lives in the pool's hook, never in this contract.
contract Seal is ERC20 {
    /// @notice The fixed total supply: 1,000,000,000 tokens at 18 decimals.
    uint256 public constant SUPPLY = 1_000_000_000 ether;

    constructor() ERC20("Seal", "SEAL") {
        _mint(msg.sender, SUPPLY);
    }
}
