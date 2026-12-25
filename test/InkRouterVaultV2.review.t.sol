// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {InkRouterVaultV2} from "../src/InkRouterVaultV2.sol";
import {HostileToken} from "./utils/HostileToken.sol";
import {VaultV2Base} from "./utils/VaultV2Base.sol";

/// @dev Gaps found by the independent review: faults that the other suites did not notice.
contract InkRouterVaultV2ReviewTest is VaultV2Base {
    HostileToken token;
    address owner = makeAddr("owner");
    address operator = makeAddr("operator");
    address user = makeAddr("user");

    function setUp() public {
        token = new HostileToken();
        vault = new InkRouterVaultV2(IERC20(address(token)), owner, operator, operator, 1_000e6);
        (tee, teeKey) = makeAddrAndKey("tee");
        vm.prank(operator);
        vault.registerSigner(tee, MODEL, keccak256("report"));
        token.mint(user, 100e6);
        vm.startPrank(user);
        token.approve(address(vault), type(uint256).max);
        vault.deposit(10e6);
        vm.stopPrank();
    }

    function test_GuardStopsReentryFromEveryFunctionThatMovesMoney() public {
        vm.prank(operator);
        vault.settle(_batch(_receiptFor(user, 1e6, REQ)));
        vm.startPrank(user);
        vault.requestWithdraw(5e6);
        vm.warp(block.timestamp + 15 minutes);
        token.arm(address(vault));

        _expectGuard();
        vault.deposit(1e6);
        _expectGuard();
        vault.depositWithPermit(1e6, 0, 0, 0, 0);
        _expectGuard();
        vault.depositFor(owner, 1e6);
        _expectGuard();
        vault.depositWithAuthorization(user, 1e6, 0, 0, 0, "");
        _expectGuard();
        vault.depositForWithAuthorization(user, user, 1e6, 0, 0, 0, "");
        _expectGuard();
        vault.withdraw();
        vm.stopPrank();
        vm.prank(owner);
        _expectGuard();
        vault.collectRevenue(owner);
    }

    function test_WithdrawOpensExactlyWhenTheDelayEnds() public {
        vm.startPrank(user);
        vault.requestWithdraw(4e6);
        uint64 readyAt = vault.accountOf(user).withdrawReadyAt;
        assertEq(readyAt, block.timestamp + 15 minutes);
        vm.warp(readyAt - 1);
        vm.expectRevert(abi.encodeWithSelector(InkRouterVaultV2.WithdrawNotReady.selector, readyAt));
        vault.withdraw();
        vm.warp(readyAt);
        vault.withdraw();
        assertEq(vault.accountOf(user).balance, 6e6);
    }

    function test_RequestIsUsedUpByWithdrawing() public {
        vm.startPrank(user);
        vault.requestWithdraw(4e6);
        vm.warp(block.timestamp + 15 minutes);
        vault.withdraw();
        assertEq(vault.accountOf(user).withdrawAmount, 0);
        assertEq(vault.accountOf(user).withdrawReadyAt, 0);
        vm.expectRevert(InkRouterVaultV2.NothingToWithdraw.selector);
        vault.withdraw();
        assertEq(vault.accountOf(user).balance, 6e6);
    }

    function test_RelistingClearsTheRevokedFlag() public {
        vm.prank(operator);
        vault.revokeSigner(tee);
        assertTrue(vault.revoked(tee));
        vm.prank(owner);
        vault.registerSigner(tee, MODEL, keccak256("report"));
        assertFalse(vault.revoked(tee));
        vm.prank(operator);
        vault.registerSigner(tee, MODEL, keccak256("new report"));
    }

    function _expectGuard() private {
        vm.expectRevert(ReentrancyGuard.ReentrancyGuardReentrantCall.selector);
    }
}
