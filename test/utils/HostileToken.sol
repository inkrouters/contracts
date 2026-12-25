// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

/// @dev Calls the vault back whenever money moves, once armed. The real USDC never does this, so only a
///      token like this one can show that the vault's own reentrancy guard works.
contract HostileToken is ERC20("Hostile", "HOSTILE") {
    address private target;

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function arm(address vault) external {
        target = vault;
    }

    function transferWithAuthorization(address from, address to, uint256 value, uint256, uint256, bytes32, bytes calldata)
        external
    {
        _transfer(from, to, value);
    }

    function receiveWithAuthorization(address from, address to, uint256 value, uint256, uint256, bytes32, bytes calldata)
        external
    {
        _transfer(from, to, value);
    }

    function _update(address from, address to, uint256 value) internal override {
        super._update(from, to, value);
        if (target == address(0)) return;
        (bool ok, bytes memory reason) = target.call(abi.encodeWithSignature("withdraw()"));
        if (ok) return;
        assembly {
            revert(add(reason, 32), mload(reason))
        }
    }
}
