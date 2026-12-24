// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {ERC20Permit} from "@openzeppelin/contracts/token/ERC20/extensions/ERC20Permit.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {InkRouterVault} from "../src/InkRouterVault.sol";

contract MockUSDC is ERC20, ERC20Permit {
    constructor() ERC20("USDC", "USDC") ERC20Permit("USDC") {}

    function decimals() public pure override returns (uint8) {
        return 6;
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

contract InkRouterVaultTest is Test {
    string constant MODEL = "Qwen/Qwen3.8-27B-abliterated";
    bytes32 constant REQ = 0x9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08;
    bytes32 constant RES = 0x0fce4a0bb1c2d3e4f5061728394a5b6c7d8e9f00112233445566778899aabbcc;

    MockUSDC usdc;
    InkRouterVault vault;
    address owner = makeAddr("owner");
    address operator = makeAddr("operator");
    address registrar = makeAddr("registrar");
    address user;
    uint256 userKey;
    address tee;
    uint256 teeKey;

    function setUp() public {
        (user, userKey) = makeAddrAndKey("user");
        (tee, teeKey) = makeAddrAndKey("tee");
        usdc = new MockUSDC();
        vault = new InkRouterVault(IERC20(address(usdc)), owner, operator, registrar, 1_000e6);
        usdc.mint(user, 100e6);
        vm.prank(user);
        usdc.approve(address(vault), type(uint256).max);
        vm.prank(registrar);
        vault.registerSigner(tee, MODEL, keccak256("report"));
    }

    function _sign(uint256 key, string memory prefix, bytes32 req, bytes32 res) internal pure returns (bytes memory) {
        string memory text = string.concat(prefix, _bare(req), ":", _bare(res));
        bytes32 digest = keccak256(
            abi.encodePacked("\x19Ethereum Signed Message:\n", vm.toString(bytes(text).length), text)
        );
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(key, digest);
        return abi.encodePacked(r, s, v);
    }

    function _bare(bytes32 value) internal pure returns (string memory) {
        bytes memory full = bytes(vm.toString(value));
        bytes memory out = new bytes(64);
        for (uint256 i; i < 64; ++i) out[i] = full[i + 2];
        return string(out);
    }

    function _receipt(uint128 amount, bytes32 req) internal view returns (InkRouterVault.Receipt memory) {
        return InkRouterVault.Receipt({
            user: user,
            signer: tee,
            requestHash: req,
            responseHash: RES,
            inputTokens: 120,
            outputTokens: 800,
            amount: amount,
            signature: _sign(teeKey, string.concat(MODEL, ":"), req, RES)
        });
    }

    function _settle(InkRouterVault.Receipt memory r) internal {
        InkRouterVault.Receipt[] memory batch = new InkRouterVault.Receipt[](1);
        batch[0] = r;
        vm.prank(operator);
        vault.settle(batch);
    }

    function _deposit(uint128 amount) internal {
        vm.prank(user);
        vault.deposit(amount);
    }

    function test_DepositCreditsBalance() public {
        _deposit(10e6);
        assertEq(vault.accountOf(user).balance, 10e6);
        assertEq(usdc.balanceOf(address(vault)), 10e6);
    }

    function test_DepositWithPermit() public {
        vm.prank(user);
        usdc.approve(address(vault), 0);
        bytes32 structHash = keccak256(
            abi.encode(
                keccak256("Permit(address owner,address spender,uint256 value,uint256 nonce,uint256 deadline)"),
                user, address(vault), uint256(5e6), usdc.nonces(user), block.timestamp + 1 hours
            )
        );
        bytes32 digest = keccak256(abi.encodePacked("\x19\x01", usdc.DOMAIN_SEPARATOR(), structHash));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(userKey, digest);
        vm.prank(user);
        vault.depositWithPermit(5e6, block.timestamp + 1 hours, v, r, s);
        assertEq(vault.accountOf(user).balance, 5e6);
    }

    function test_RevertWhen_DepositZero() public {
        vm.prank(user);
        vm.expectRevert(InkRouterVault.ZeroAmount.selector);
        vault.deposit(0);
    }

    function test_SettleChargesAgainstModelSignature() public {
        _deposit(10e6);
        _settle(_receipt(1_085, REQ));
        assertEq(vault.accountOf(user).balance, 10e6 - 1_085);
        assertEq(vault.revenue(), 1_085);
        assertEq(vault.receiptCount(), 1);
        assertTrue(vault.settled(vault.receiptId(REQ, RES)));
    }

    function test_SettleAcceptsGatewaySignatureWithoutModel() public {
        (address gateway, uint256 gatewayKey) = makeAddrAndKey("gateway");
        vm.prank(registrar);
        vault.registerSigner(gateway, "", keccak256("gateway report"));
        _deposit(1e6);
        InkRouterVault.Receipt memory r = _receipt(500, REQ);
        r.signer = gateway;
        r.signature = _sign(gatewayKey, "", REQ, RES);
        _settle(r);
        assertEq(vault.revenue(), 500);
    }

    function test_DuplicateReceiptIsChargedOnce() public {
        _deposit(10e6);
        InkRouterVault.Receipt[] memory batch = new InkRouterVault.Receipt[](2);
        batch[0] = _receipt(1e6, REQ);
        batch[1] = _receipt(1e6, REQ);
        vm.prank(operator);
        vault.settle(batch);
        assertEq(vault.revenue(), 1e6);
        assertEq(vault.receiptCount(), 1);
    }

    function test_RevertWhen_SignatureIsForAnotherResponse() public {
        _deposit(10e6);
        InkRouterVault.Receipt memory r = _receipt(1e6, REQ);
        r.responseHash = keccak256("other");
        InkRouterVault.Receipt[] memory batch = new InkRouterVault.Receipt[](1);
        batch[0] = r;
        vm.prank(operator);
        vm.expectRevert(InkRouterVault.BadSignature.selector);
        vault.settle(batch);
    }

    function test_RevertWhen_SignerRevoked() public {
        _deposit(10e6);
        vm.prank(registrar);
        vault.revokeSigner(tee);
        InkRouterVault.Receipt[] memory batch = new InkRouterVault.Receipt[](1);
        batch[0] = _receipt(1e6, REQ);
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(InkRouterVault.SignerNotActive.selector, tee));
        vault.settle(batch);
    }

    function test_OnlyOwnerCanRelistRevokedSigner() public {
        vm.startPrank(registrar);
        vault.revokeSigner(tee);
        vm.expectRevert(abi.encodeWithSelector(InkRouterVault.SignerIsRevoked.selector, tee));
        vault.registerSigner(tee, MODEL, keccak256("report"));
        vm.stopPrank();

        vm.prank(owner);
        vault.registerSigner(tee, MODEL, keccak256("report"));
        assertTrue(vault.signerOf(tee).active);
    }

    function test_ResponseSignedByTwoEnclavesIsChargedOnce() public {
        _deposit(10e6);
        (address gateway, uint256 gatewayKey) = makeAddrAndKey("gateway");
        vm.prank(registrar);
        vault.registerSigner(gateway, "", keccak256("report"));
        InkRouterVault.Receipt memory r = _receipt(1e6, REQ);
        _settle(r);
        r.signer = gateway;
        r.signature = _sign(gatewayKey, "", REQ, RES);
        _settle(r);
        assertEq(vault.accountOf(user).balance, 9e6);
        assertEq(vault.receiptCount(), 1);
    }

    function test_ChargeAboveBalanceTakesOnlyTheBalance() public {
        _deposit(1e6);
        _settle(_receipt(3e6, REQ));
        assertEq(vault.accountOf(user).balance, 0);
        assertEq(vault.revenue(), 1e6);
    }

    function test_DepositSurvivesFrontRunPermit() public {
        vm.prank(user);
        usdc.approve(address(vault), 0);
        uint256 deadline = block.timestamp + 1 hours;
        bytes32 typehash =
            keccak256("Permit(address owner,address spender,uint256 value,uint256 nonce,uint256 deadline)");
        bytes32 data = keccak256(abi.encode(typehash, user, address(vault), 5e6, usdc.nonces(user), deadline));
        (uint8 v, bytes32 r, bytes32 s) =
            vm.sign(userKey, keccak256(abi.encodePacked("\x19\x01", usdc.DOMAIN_SEPARATOR(), data)));
        usdc.permit(user, address(vault), 5e6, deadline, v, r, s);
        vm.prank(user);
        vault.depositWithPermit(5e6, deadline, v, r, s);
        assertEq(vault.accountOf(user).balance, 5e6);
    }

    function test_RevertWhen_ChargeAboveCap() public {
        InkRouterVault.Receipt[] memory batch = new InkRouterVault.Receipt[](1);
        batch[0] = _receipt(vault.MAX_CHARGE() + 1, REQ);
        vm.prank(operator);
        vm.expectRevert(InkRouterVault.ChargeTooLarge.selector);
        vault.settle(batch);
    }

    function test_RevertWhen_CallerLacksRole() public {
        InkRouterVault.Receipt[] memory batch = new InkRouterVault.Receipt[](0);
        vm.startPrank(user);
        vm.expectRevert(InkRouterVault.NotOperator.selector);
        vault.settle(batch);
        vm.expectRevert(InkRouterVault.NotRegistrar.selector);
        vault.registerSigner(user, MODEL, bytes32(0));
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, user));
        vault.collectRevenue(user);
        vm.stopPrank();
    }

    function test_WithdrawAfterDelay() public {
        _deposit(10e6);
        vm.startPrank(user);
        vault.requestWithdraw(10e6);
        uint64 readyAt = vault.accountOf(user).withdrawReadyAt;
        vm.expectRevert(abi.encodeWithSelector(InkRouterVault.WithdrawNotReady.selector, readyAt));
        vault.withdraw();
        vm.warp(readyAt);
        vault.withdraw();
        vm.stopPrank();
        assertEq(usdc.balanceOf(user), 100e6);
        assertEq(vault.accountOf(user).balance, 0);
    }

    function test_PendingWithdrawStillPaysServedResponses() public {
        _deposit(10e6);
        vm.prank(user);
        vault.requestWithdraw(10e6);
        _settle(_receipt(2e6, REQ));
        vm.warp(block.timestamp + 15 minutes);
        vm.prank(user);
        vault.withdraw();
        assertEq(usdc.balanceOf(user), 98e6);
    }

    function test_CancelWithdraw() public {
        _deposit(1e6);
        vm.startPrank(user);
        vault.requestWithdraw(1e6);
        vault.cancelWithdraw();
        vm.expectRevert(InkRouterVault.NothingToWithdraw.selector);
        vault.withdraw();
        vm.stopPrank();
    }

    function test_OwnerCollectsOnlyRevenue() public {
        _deposit(10e6);
        _settle(_receipt(3e6, REQ));
        vm.prank(owner);
        vault.collectRevenue(owner);
        assertEq(usdc.balanceOf(owner), 3e6);
        assertEq(usdc.balanceOf(address(vault)), 7e6);
    }

    function testFuzz_VaultStaysSolvent(uint96 depositAmount, uint128 charge, bytes32 req) public {
        uint128 amount = uint128(bound(depositAmount, 1, 100e6));
        charge = uint128(bound(charge, 0, vault.MAX_CHARGE()));
        _deposit(amount);
        _settle(_receipt(charge, req));
        assertEq(usdc.balanceOf(address(vault)), vault.accountOf(user).balance + vault.revenue());
    }

    function test_depositCapLimitsAllBalancesTogether() public {
        address other = makeAddr("other");
        usdc.mint(other, 100e6);
        vm.prank(other);
        usdc.approve(address(vault), type(uint256).max);
        vm.prank(owner);
        vault.setDepositCap(100e6);
        vm.prank(user);
        vault.deposit(60e6);
        vm.prank(other);
        vm.expectRevert(abi.encodeWithSelector(InkRouterVault.DepositCapReached.selector, 40e6));
        vault.deposit(41e6);
        vm.prank(other);
        vault.deposit(40e6);
        assertEq(vault.totalBalances(), 100e6);
    }

    function test_chargesAndWithdrawalsMakeRoomUnderTheCap() public {
        vm.prank(owner);
        vault.setDepositCap(60e6);
        vm.prank(user);
        vault.deposit(60e6);
        InkRouterVault.Receipt[] memory batch = new InkRouterVault.Receipt[](1);
        batch[0] = _receipt(10e6, REQ);
        vm.prank(operator);
        vault.settle(batch);
        assertEq(vault.totalBalances(), 50e6);
        vm.prank(user);
        vault.deposit(10e6);
        assertEq(vault.totalBalances(), 60e6);
    }

    function test_loweredCapStopsDepositsButNotWithdrawals() public {
        vm.prank(user);
        vault.deposit(50e6);
        vm.prank(owner);
        vault.setDepositCap(0);
        vm.startPrank(user);
        vm.expectRevert(abi.encodeWithSelector(InkRouterVault.DepositCapReached.selector, 0));
        vault.deposit(1);
        vault.requestWithdraw(50e6);
        vm.warp(block.timestamp + 15 minutes);
        vault.withdraw();
        vm.stopPrank();
        assertEq(usdc.balanceOf(user), 100e6);
        assertEq(vault.totalBalances(), 0);
    }

    function test_onlyOwnerSetsTheCap() public {
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, operator));
        vault.setDepositCap(1);
    }

    function testFuzz_vaultAlwaysHoldsBalancesPlusRevenue(uint128 deposited, uint128 charge, uint128 out) public {
        deposited = uint128(bound(deposited, 1, 100e6));
        vm.prank(user);
        vault.deposit(deposited);
        InkRouterVault.Receipt[] memory batch = new InkRouterVault.Receipt[](1);
        batch[0] = _receipt(uint128(bound(charge, 0, 25e6)), REQ);
        vm.prank(user);
        vault.requestWithdraw(uint128(bound(out, 1, deposited)));
        vm.prank(operator);
        vault.settle(batch);
        vm.warp(block.timestamp + 15 minutes);
        vm.prank(user);
        vault.withdraw();
        assertEq(vault.totalBalances(), vault.accountOf(user).balance);
        assertEq(usdc.balanceOf(address(vault)), vault.totalBalances() + vault.revenue());
    }

    function test_ownershipCannotBeRenounced() public {
        vm.prank(owner);
        vm.expectRevert(InkRouterVault.CannotRenounce.selector);
        vault.renounceOwnership();
        assertEq(vault.owner(), owner);
    }
}
