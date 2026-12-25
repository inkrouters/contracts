// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC1271} from "@openzeppelin/contracts/interfaces/IERC1271.sol";
import {ECDSA} from "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";
import {InkRouterVaultV2} from "../../src/InkRouterVaultV2.sol";

/// @dev A contract wallet controlled by one key.
contract SmartAccount is IERC1271 {
    address public immutable controller;

    constructor(address controller_) {
        controller = controller_;
    }

    function isValidSignature(bytes32 hash, bytes memory signature) public view virtual returns (bytes4) {
        return ECDSA.recover(hash, signature) == controller ? IERC1271.isValidSignature.selector : bytes4(0);
    }

    function execute(address target, bytes calldata data) external {
        require(msg.sender == controller, "not controller");
        (bool ok, bytes memory result) = target.call(data);
        require(ok, string(result));
    }
}

/// @dev Reads and tries to change the vault while USDC checks its signature, before the money moves.
///      It attacks with ordinary calls. They fail because USDC asks for the signature with a staticcall.
contract ReentrantAccount {
    InkRouterVaultV2 immutable vault;

    constructor(InkRouterVaultV2 vault_) {
        vault = vault_;
    }

    function isValidSignature(bytes32, bytes memory) external returns (bytes4) {
        require(vault.surplus() == 0, "surplus before the money arrived");
        _mustFail(abi.encodeCall(InkRouterVaultV2.requestWithdraw, (1)));
        _mustFail(abi.encodeCall(InkRouterVaultV2.withdraw, ()));
        _mustFail(abi.encodeCall(InkRouterVaultV2.deposit, (1)));
        return IERC1271.isValidSignature.selector;
    }

    function _mustFail(bytes memory data) private {
        (bool ok,) = address(vault).call(data);
        require(!ok, "changed state during the signature check");
    }
}
