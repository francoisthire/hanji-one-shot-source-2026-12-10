// SPDX-License-Identifier: BUSL-1.1
// (c) Long Gamma Labs, 2024-2025.
pragma solidity ^0.8.30;


import { ERC20 } from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import { ERC20Permit } from "@openzeppelin/contracts/token/ERC20/extensions/ERC20Permit.sol";


import { ILPManager } from "./interfaces/ILPManager.sol";
import { ErrorReporter } from "./ErrorReporter.sol";


contract LPToken is ERC20, ERC20Permit {
    address immutable public owner;

    event TokensMinted(address indexed to, uint256 amount);
    event TokensBurned(address indexed from, uint256 amount);

    modifier onlyOwner() {
        if (owner != msg.sender) {
            revert ErrorReporter.Forbidden();
        }
        _;
    }

    constructor(address owner_, string memory name_, string memory symbol_)
        ERC20(name_, symbol_)
        ERC20Permit(name_)
    {
        owner = owner_;
    }

    function transfer(address recipient, uint256 amount) public override returns (bool result) {
        ILPManager lpManager = ILPManager(owner);
        lpManager.checkCooldown(msg.sender);

        result = super.transfer(recipient, amount);

        if (msg.sender == lpManager.primaryMarketMaker()) {
            lpManager.validateMarketMakerLPShare();
            lpManager.ensureNotPartiallyPaused();
        }
    }

    function transferFrom(address sender, address recipient, uint256 amount) public override returns (bool result) {
        ILPManager lpManager = ILPManager(owner);
        lpManager.checkCooldown(sender);

        result = super.transferFrom(sender, recipient, amount);

        if (sender == lpManager.primaryMarketMaker()) {
            lpManager.validateMarketMakerLPShare();
            lpManager.ensureNotPartiallyPaused();
        }
    }

    function mint(address account, uint256 value) onlyOwner external {
        _mint(account, value);
        emit TokensMinted(account, value);
    }

    function burn(address account, uint256 value) onlyOwner external {
        _burn(account, value);
        emit TokensBurned(account, value);
    }
}
