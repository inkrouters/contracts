// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Script, console} from "forge-std/Script.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {InkRouterVaultV2} from "../src/InkRouterVaultV2.sol";

/// Deploys InkRouterVaultV2. Reads OWNER, OPERATOR, and optionally REGISTRAR (default: the operator)
/// DEPOSIT_CAP in micro-USDC (default 1,000 USDC), and OPERATOR_GAS, wei sent to the operator so it can settle. USDC is Circle's native deployment on each Ink network.
contract Deploy is Script {
    address constant INK_USDC = 0x2D270e6886d130D724215A266106e6832161EAEd;
    address constant INK_SEPOLIA_USDC = 0xFabab97dCE620294D2B0b0e46C68964e326300Ac;

    function run() external returns (InkRouterVaultV2 vault) {
        address usdc =
            block.chainid == 57073 ? INK_USDC : block.chainid == 763373 ? INK_SEPOLIA_USDC : vm.envAddress("USDC");
        address operator = vm.envAddress("OPERATOR");
        address owner = vm.envAddress("OWNER");
        // msg.sender is Foundry's placeholder when the key comes from --account. Nobody controls it.
        require(owner != DEFAULT_SENDER && operator != DEFAULT_SENDER, "placeholder address");
        // The operator key is online. If it were also the owner, a leak would hand over the revenue too.
        require(owner != operator, "owner must not be the operator");
        uint256 operatorGas = vm.envOr("OPERATOR_GAS", uint256(0));
        uint256 depositCap = vm.envOr("DEPOSIT_CAP", uint256(1_000e6));
        vm.startBroadcast();
        vault = new InkRouterVaultV2(IERC20(usdc), owner, operator, vm.envOr("REGISTRAR", operator), depositCap);
        if (operatorGas > 0) {
            (bool sent,) = operator.call{value: operatorGas}("");
            require(sent, "operator funding failed");
        }
        vm.stopBroadcast();
        // deploy.sh and the web's setup-fork.sh read the address from this line, so the label has no version.
        console.log("InkRouterVault", address(vault));
        console.log("Owner", owner);
        console.log("Deposit cap, micro-USDC", depositCap);
        console.log("Deployed at block", block.number);
    }
}
