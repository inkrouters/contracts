// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {InkRouterVaultV2} from "../src/InkRouterVaultV2.sol";
import {MockFiatToken} from "./utils/MockFiatToken.sol";
import {ReentrantAccount, SmartAccount} from "./utils/SmartAccount.sol";
import {IFiatToken, VaultV2Base} from "./utils/VaultV2Base.sol";

abstract contract VaultV2Setup is VaultV2Base {
    address owner = makeAddr("owner");
    address operator = makeAddr("operator");
    address registrar = makeAddr("registrar");
    address relayer = makeAddr("relayer");
    address user;
    uint256 userKey;

    event Deposited(address indexed user, address indexed from, uint256 amount);
    event SurplusCredited(address indexed user, uint256 amount);

    function setUp() public virtual {
        vm.warp(1_800_000_000);
        (user, userKey) = makeAddrAndKey("user");
        (tee, teeKey) = makeAddrAndKey("tee");
        MockFiatToken token = new MockFiatToken();
        usdc = IFiatToken(address(token));
        vault = new InkRouterVaultV2(IERC20(address(token)), owner, operator, registrar, 1_000e6);
        token.mint(user, 100e6);
        vm.prank(user);
        usdc.approve(address(vault), type(uint256).max);
        vm.prank(registrar);
        vault.registerSigner(tee, MODEL, keccak256("report"));
    }

    function _receipt(uint128 amount, bytes32 req) internal view returns (InkRouterVaultV2.Receipt memory) {
        return _receiptFor(user, amount, req);
    }

    function _settle(InkRouterVaultV2.Receipt memory r) internal {
        vm.prank(operator);
        vault.settle(_batch(r));
    }

    function _deposit(uint128 amount) internal {
        vm.prank(user);
        vault.deposit(amount);
    }
}

/// @dev The v1 suite, run against v2.
contract InkRouterVaultV2KeepsV1Test is VaultV2Setup {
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
                user,
                address(vault),
                uint256(5e6),
                usdc.nonces(user),
                block.timestamp + 1 hours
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
        vm.expectRevert(InkRouterVaultV2.ZeroAmount.selector);
        vault.deposit(0);
    }

    /// Nobody could ever withdraw it, and creditSurplus could not reach it.
    function test_RevertWhen_CreditingTheVaultItself() public {
        vm.prank(user);
        vm.expectRevert(InkRouterVaultV2.CannotCreditVault.selector);
        vault.depositFor(address(vault), 1e6);
        vm.prank(user);
        usdc.transfer(address(vault), 1e6);
        vm.prank(owner);
        vm.expectRevert(InkRouterVaultV2.CannotCreditVault.selector);
        vault.creditSurplus(address(vault), 1e6);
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
        InkRouterVaultV2.Receipt memory r = _receipt(500, REQ);
        r.signer = gateway;
        r.signature = _signAnswer(gatewayKey, "", REQ, RES);
        _settle(r);
        assertEq(vault.revenue(), 500);
    }

    function test_DuplicateReceiptIsChargedOnce() public {
        _deposit(10e6);
        InkRouterVaultV2.Receipt[] memory batch = new InkRouterVaultV2.Receipt[](2);
        batch[0] = _receipt(1e6, REQ);
        batch[1] = _receipt(1e6, REQ);
        vm.prank(operator);
        vault.settle(batch);
        assertEq(vault.revenue(), 1e6);
        assertEq(vault.receiptCount(), 1);
    }

    function test_RevertWhen_SignatureIsForAnotherResponse() public {
        _deposit(10e6);
        InkRouterVaultV2.Receipt memory r = _receipt(1e6, REQ);
        r.responseHash = keccak256("other");
        InkRouterVaultV2.Receipt[] memory batch = new InkRouterVaultV2.Receipt[](1);
        batch[0] = r;
        vm.prank(operator);
        vm.expectRevert(InkRouterVaultV2.BadSignature.selector);
        vault.settle(batch);
    }

    function test_RevertWhen_SignerRevoked() public {
        _deposit(10e6);
        vm.prank(registrar);
        vault.revokeSigner(tee);
        InkRouterVaultV2.Receipt[] memory batch = new InkRouterVaultV2.Receipt[](1);
        batch[0] = _receipt(1e6, REQ);
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(InkRouterVaultV2.SignerNotActive.selector, tee));
        vault.settle(batch);
    }

    function test_OnlyOwnerCanRelistRevokedSigner() public {
        vm.startPrank(registrar);
        vault.revokeSigner(tee);
        vm.expectRevert(abi.encodeWithSelector(InkRouterVaultV2.SignerIsRevoked.selector, tee));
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
        InkRouterVaultV2.Receipt memory r = _receipt(1e6, REQ);
        _settle(r);
        r.signer = gateway;
        r.signature = _signAnswer(gatewayKey, "", REQ, RES);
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
        InkRouterVaultV2.Receipt[] memory batch = new InkRouterVaultV2.Receipt[](1);
        batch[0] = _receipt(vault.MAX_CHARGE() + 1, REQ);
        vm.prank(operator);
        vm.expectRevert(InkRouterVaultV2.ChargeTooLarge.selector);
        vault.settle(batch);
    }

    function test_RevertWhen_CallerLacksRole() public {
        InkRouterVaultV2.Receipt[] memory batch = new InkRouterVaultV2.Receipt[](0);
        vm.startPrank(user);
        vm.expectRevert(InkRouterVaultV2.NotOperator.selector);
        vault.settle(batch);
        vm.expectRevert(InkRouterVaultV2.NotRegistrar.selector);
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
        vm.expectRevert(abi.encodeWithSelector(InkRouterVaultV2.WithdrawNotReady.selector, readyAt));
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
        vm.expectRevert(InkRouterVaultV2.NothingToWithdraw.selector);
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
        MockFiatToken(address(usdc)).mint(other, 100e6);
        vm.prank(other);
        usdc.approve(address(vault), type(uint256).max);
        vm.prank(owner);
        vault.setDepositCap(100e6);
        vm.prank(user);
        vault.deposit(60e6);
        vm.prank(other);
        vm.expectRevert(abi.encodeWithSelector(InkRouterVaultV2.DepositCapReached.selector, 40e6));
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
        InkRouterVaultV2.Receipt[] memory batch = new InkRouterVaultV2.Receipt[](1);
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
        vm.expectRevert(abi.encodeWithSelector(InkRouterVaultV2.DepositCapReached.selector, 0));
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
        InkRouterVaultV2.Receipt[] memory batch = new InkRouterVaultV2.Receipt[](1);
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
        vm.expectRevert(InkRouterVaultV2.CannotRenounce.selector);
        vault.renounceOwnership();
        assertEq(vault.owner(), owner);
    }

    function test_RevertWhen_ConstructorGetsZeroAddress() public {
        IERC20 token = IERC20(address(usdc));
        vm.expectRevert(InkRouterVaultV2.ZeroAddress.selector);
        new InkRouterVaultV2(IERC20(address(0)), owner, operator, registrar, 1);
        vm.expectRevert(InkRouterVaultV2.ZeroAddress.selector);
        new InkRouterVaultV2(token, owner, address(0), registrar, 1);
        vm.expectRevert(InkRouterVaultV2.ZeroAddress.selector);
        new InkRouterVaultV2(token, owner, operator, address(0), 1);
    }

    function test_OwnerReplacesOperatorAndRegistrar() public {
        vm.startPrank(owner);
        vault.setOperator(relayer);
        vault.setRegistrar(relayer);
        vm.stopPrank();
        assertEq(vault.operator(), relayer);
        assertEq(vault.registrar(), relayer);
        vm.startPrank(operator);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, operator));
        vault.setOperator(operator);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, operator));
        vault.setRegistrar(operator);
    }

    function test_RevertWhen_SignerCallsAreInvalid() public {
        vm.prank(registrar);
        vm.expectRevert(InkRouterVaultV2.ZeroAddress.selector);
        vault.registerSigner(address(0), MODEL, bytes32(0));
        vm.prank(user);
        vm.expectRevert(InkRouterVaultV2.NotRegistrar.selector);
        vault.revokeSigner(tee);
        assertFalse(vault.verifyReceipt(user, REQ, RES, ""));
    }

    function test_RevertWhen_WithdrawRequestIsInvalid() public {
        _deposit(1e6);
        vm.startPrank(user);
        vm.expectRevert(InkRouterVaultV2.ZeroAmount.selector);
        vault.requestWithdraw(0);
        vm.expectRevert(InkRouterVaultV2.InsufficientBalance.selector);
        vault.requestWithdraw(1e6 + 1);
        vm.expectRevert(InkRouterVaultV2.NothingToWithdraw.selector);
        vault.cancelWithdraw();
    }

    function test_RevertWhen_CollectingNothingOrToZero() public {
        vm.startPrank(owner);
        vm.expectRevert(InkRouterVaultV2.ZeroAddress.selector);
        vault.collectRevenue(address(0));
        vm.expectRevert(InkRouterVaultV2.ZeroAmount.selector);
        vault.collectRevenue(owner);
    }
}

contract InkRouterVaultV2DepositTest is VaultV2Setup {
    bytes32 constant NONCE = keccak256("nonce");
    bytes32 constant SALT = keccak256("salt");

    address agent = makeAddr("agent");
    address thief = makeAddr("thief");

    function setUp() public override {
        super.setUp();
        // Nothing here may depend on an allowance.
        vm.prank(user);
        usdc.approve(address(vault), 0);
    }

    function _transferAuth(uint128 amount) private view returns (Auth memory) {
        return _authorize(TRANSFER_TYPEHASH, userKey, user, amount, NONCE);
    }

    function _receiveAuth(uint128 amount, address beneficiary) private view returns (Auth memory) {
        return _authorize(RECEIVE_TYPEHASH, userKey, user, amount, _boundNonce(beneficiary, SALT));
    }

    function _smartAccount(uint256 funds) private returns (address account) {
        account = address(new SmartAccount(user));
        MockFiatToken(address(usdc)).mint(account, funds);
    }

    function _assertNothingHappened(bytes32 nonce) private view {
        assertEq(vault.totalBalances(), 0);
        assertEq(usdc.balanceOf(address(vault)), 0);
        assertFalse(usdc.authorizationState(user, nonce));
    }

    function test_Version() public view {
        assertEq(vault.VERSION(), 2);
    }

    // --- depositFor -------------------------------------------------------------------------

    function test_DepositForCreditsBeneficiaryAndChargesCaller() public {
        vm.startPrank(user);
        usdc.approve(address(vault), 10e6);
        vm.expectEmit(address(vault));
        emit Deposited(agent, user, 10e6);
        vault.depositFor(agent, 10e6);
        assertEq(vault.accountOf(agent).balance, 10e6);
        assertEq(vault.accountOf(user).balance, 0);
        assertEq(vault.totalBalances(), 10e6);
        assertEq(usdc.balanceOf(user), 90e6);
    }

    function test_RevertWhen_DepositForIsInvalid() public {
        vm.startPrank(user);
        usdc.approve(address(vault), type(uint256).max);
        vm.expectRevert(InkRouterVaultV2.ZeroAddress.selector);
        vault.depositFor(address(0), 1);
        vm.expectRevert(InkRouterVaultV2.ZeroAmount.selector);
        vault.depositFor(agent, 0);
        vm.stopPrank();
        vm.prank(owner);
        vault.setDepositCap(5e6);
        vm.prank(user);
        vm.expectRevert(abi.encodeWithSelector(InkRouterVaultV2.DepositCapReached.selector, 5e6));
        vault.depositFor(agent, 5e6 + 1);
    }

    // --- depositWithAuthorization -------------------------------------------------------------

    function test_TransferAuthorizationCreditsPayer() public {
        Auth memory a = _transferAuth(10e6);
        vm.expectEmit(address(vault));
        emit Deposited(user, user, 10e6);
        vm.prank(relayer);
        _submitTransfer(a);
        assertEq(vault.accountOf(user).balance, 10e6);
        assertEq(vault.accountOf(relayer).balance, 0);
        assertEq(vault.totalBalances(), 10e6);
        assertEq(usdc.balanceOf(address(vault)), 10e6);
        assertTrue(usdc.authorizationState(user, NONCE));
    }

    function test_RevertWhen_TransferSignatureDoesNotMatch() public {
        Auth memory a = _transferAuth(10e6);
        a.amount = 11e6;
        vm.expectRevert("FiatTokenV2: invalid signature");
        _submitTransfer(a);
        a.amount = 10e6;
        a.from = agent;
        vm.expectRevert("FiatTokenV2: invalid signature");
        _submitTransfer(a);
        a.from = user;
        a.signature = "";
        vm.expectRevert("ECRecover: invalid signature length");
        _submitTransfer(a);
        _assertNothingHappened(NONCE);
    }

    function test_RevertWhen_TransferIsOutsideItsWindow() public {
        uint256 start = block.timestamp;
        Auth memory a = _authorizeBetween(TRANSFER_TYPEHASH, userKey, user, 1e6, NONCE, start, start + 100);
        vm.expectRevert("FiatTokenV2: authorization is not yet valid");
        _submitTransfer(a);
        vm.warp(start + 100);
        vm.expectRevert("FiatTokenV2: authorization is expired");
        _submitTransfer(a);
        _assertNothingHappened(NONCE);
        vm.warp(start + 99);
        _submitTransfer(a);
        assertEq(vault.accountOf(user).balance, 1e6);
    }

    function test_RevertWhen_TransferNonceIsReplayed() public {
        Auth memory a = _transferAuth(10e6);
        _submitTransfer(a);
        vm.expectRevert("FiatTokenV2: authorization is used or canceled");
        _submitTransfer(a);
        assertEq(vault.totalBalances(), 10e6);
    }

    function test_RevertWhen_TransferValuesAreZero() public {
        Auth memory a = _transferAuth(0);
        vm.expectRevert(InkRouterVaultV2.ZeroAmount.selector);
        _submitTransfer(a);
        a.amount = 1;
        a.from = address(0);
        vm.expectRevert(InkRouterVaultV2.ZeroAddress.selector);
        _submitTransfer(a);
    }

    function test_TransferAuthorizationFromSmartAccount() public {
        address account = _smartAccount(10e6);
        Auth memory a = _authorize(TRANSFER_TYPEHASH, userKey, account, 10e6, NONCE);
        vm.prank(relayer);
        _submitTransfer(a);
        assertEq(vault.accountOf(account).balance, 10e6);
        assertEq(vault.accountOf(user).balance, 0);

        vm.startPrank(user);
        SmartAccount(account).execute(address(vault), abi.encodeCall(vault.requestWithdraw, (10e6)));
        vm.warp(block.timestamp + 15 minutes);
        SmartAccount(account).execute(address(vault), abi.encodeCall(vault.withdraw, ()));
        assertEq(usdc.balanceOf(account), 10e6);
    }

    function test_RevertWhen_SmartAccountRefusesSignature() public {
        address account = _smartAccount(10e6);
        (, uint256 wrongKey) = makeAddrAndKey("wrong");
        Auth memory a = _authorize(TRANSFER_TYPEHASH, wrongKey, account, 10e6, NONCE);
        vm.expectRevert("FiatTokenV2: invalid signature");
        _submitTransfer(a);
        a = _authorize(RECEIVE_TYPEHASH, wrongKey, account, 10e6, _boundNonce(agent, SALT));
        vm.expectRevert("FiatTokenV2: invalid signature");
        _submitReceive(a, agent, SALT);
        assertEq(vault.totalBalances(), 0);
    }

    function test_PayerContractCannotUseTheVaultDuringItsSignatureCheck() public {
        address account = address(new ReentrantAccount(vault));
        MockFiatToken(address(usdc)).mint(account, 3e6);
        vault.depositWithAuthorization(account, 1e6, 0, type(uint256).max, NONCE, "");
        vault.depositForWithAuthorization(account, account, 2e6, 0, type(uint256).max, SALT, "");
        assertEq(vault.accountOf(account).balance, 3e6);
        assertEq(vault.surplus(), 0);
    }

    // --- depositForWithAuthorization ----------------------------------------------------------

    function test_AuthorizationNonceBindsBeneficiaryAndSalt() public view {
        assertEq(vault.authorizationNonce(agent, SALT), keccak256(abi.encode(agent, SALT)));
        assertNotEq(vault.authorizationNonce(agent, SALT), vault.authorizationNonce(thief, SALT));
        assertNotEq(vault.authorizationNonce(agent, SALT), vault.authorizationNonce(agent, NONCE));
    }

    function test_ReceiveAuthorizationCreditsBeneficiary() public {
        Auth memory a = _receiveAuth(10e6, agent);
        vm.expectEmit(address(vault));
        emit Deposited(agent, user, 10e6);
        vm.prank(relayer);
        _submitReceive(a, agent, SALT);
        assertEq(vault.accountOf(agent).balance, 10e6);
        assertEq(vault.accountOf(user).balance, 0);
        assertEq(vault.totalBalances(), 10e6);
        assertTrue(usdc.authorizationState(user, a.nonce));
    }

    function test_RevertWhen_BeneficiaryIsRedirected() public {
        Auth memory a = _receiveAuth(10e6, agent);
        vm.startPrank(thief);
        vm.expectRevert("FiatTokenV2: invalid signature");
        _submitReceive(a, thief, SALT);
        vm.expectRevert("FiatTokenV2: invalid signature");
        _submitReceive(a, agent, NONCE);
        vm.stopPrank();
        _assertNothingHappened(a.nonce);
        _submitReceive(a, agent, SALT);
        assertEq(vault.accountOf(agent).balance, 10e6);
    }

    function testFuzz_BeneficiaryCannotBeRedirected(address to, bytes32 salt) public {
        vm.assume(to != address(0) && !(to == agent && salt == SALT));
        Auth memory a = _receiveAuth(10e6, agent);
        vm.expectRevert("FiatTokenV2: invalid signature");
        _submitReceive(a, to, salt);
    }

    function test_RevertWhen_ReceiveAuthorizationSkipsTheVault() public {
        Auth memory a = _receiveAuth(10e6, agent);
        vm.prank(thief);
        vm.expectRevert("FiatTokenV2: caller must be the payee");
        usdc.receiveWithAuthorization(user, address(vault), a.amount, a.validAfter, a.validBefore, a.nonce, a.signature);
        vm.expectRevert("FiatTokenV2: invalid signature");
        _submitToUsdc(a);
        _assertNothingHappened(a.nonce);
    }

    function test_RevertWhen_KindsAreMixed() public {
        Auth memory receiving = _receiveAuth(10e6, agent);
        vm.expectRevert("FiatTokenV2: invalid signature");
        _submitTransfer(receiving);
        Auth memory transferring = _authorize(TRANSFER_TYPEHASH, userKey, user, 10e6, _boundNonce(agent, SALT));
        vm.expectRevert("FiatTokenV2: invalid signature");
        _submitReceive(transferring, agent, SALT);
        _assertNothingHappened(receiving.nonce);
    }

    function test_RevertWhen_ReceiveSignatureDoesNotMatch() public {
        Auth memory a = _receiveAuth(10e6, agent);
        a.amount = 9e6;
        vm.expectRevert("FiatTokenV2: invalid signature");
        _submitReceive(a, agent, SALT);
        _assertNothingHappened(a.nonce);
    }

    function test_RevertWhen_ReceiveIsOutsideItsWindow() public {
        uint256 start = block.timestamp;
        Auth memory a =
            _authorizeBetween(RECEIVE_TYPEHASH, userKey, user, 1e6, _boundNonce(agent, SALT), start, start + 100);
        vm.expectRevert("FiatTokenV2: authorization is not yet valid");
        _submitReceive(a, agent, SALT);
        vm.warp(start + 100);
        vm.expectRevert("FiatTokenV2: authorization is expired");
        _submitReceive(a, agent, SALT);
        _assertNothingHappened(a.nonce);
    }

    function test_RevertWhen_ReceiveNonceIsReplayed() public {
        Auth memory a = _receiveAuth(10e6, agent);
        _submitReceive(a, agent, SALT);
        vm.expectRevert("FiatTokenV2: authorization is used or canceled");
        _submitReceive(a, agent, SALT);
        assertEq(vault.totalBalances(), 10e6);
    }

    function test_RevertWhen_ReceiveValuesAreZero() public {
        Auth memory a = _receiveAuth(0, agent);
        vm.expectRevert(InkRouterVaultV2.ZeroAmount.selector);
        _submitReceive(a, agent, SALT);
        a = _receiveAuth(1, address(0));
        vm.expectRevert(InkRouterVaultV2.ZeroAddress.selector);
        _submitReceive(a, address(0), SALT);
    }

    function test_ReceiveAuthorizationFromSmartAccount() public {
        address account = _smartAccount(10e6);
        Auth memory a = _authorize(RECEIVE_TYPEHASH, userKey, account, 10e6, _boundNonce(agent, SALT));
        vm.expectEmit(address(vault));
        emit Deposited(agent, account, 10e6);
        _submitReceive(a, agent, SALT);
        assertEq(vault.accountOf(agent).balance, 10e6);
    }

    // --- Deposit cap --------------------------------------------------------------------------

    function test_CapRejectionLeavesAuthorizationsUsable() public {
        vm.prank(owner);
        vault.setDepositCap(5e6);
        Auth memory a = _transferAuth(10e6);
        Auth memory b = _receiveAuth(10e6, agent);
        vm.expectRevert(abi.encodeWithSelector(InkRouterVaultV2.DepositCapReached.selector, 5e6));
        _submitTransfer(a);
        vm.expectRevert(abi.encodeWithSelector(InkRouterVaultV2.DepositCapReached.selector, 5e6));
        _submitReceive(b, agent, SALT);
        _assertNothingHappened(a.nonce);
        _assertNothingHappened(b.nonce);

        vm.prank(owner);
        vault.setDepositCap(20e6);
        _submitTransfer(a);
        _submitReceive(b, agent, SALT);
        assertEq(vault.totalBalances(), 20e6);
    }

    // --- Surplus ------------------------------------------------------------------------------

    function test_FrontRunTransferIsRecoveredWithCreditSurplus() public {
        Auth memory a = _transferAuth(10e6);
        vm.prank(thief);
        _submitToUsdc(a);
        vm.expectRevert("FiatTokenV2: authorization is used or canceled");
        _submitTransfer(a);
        assertEq(vault.accountOf(user).balance, 0);
        assertEq(vault.surplus(), 10e6);

        vm.expectEmit(address(vault));
        emit SurplusCredited(user, 10e6);
        vm.prank(owner);
        vault.creditSurplus(user, 10e6);
        assertEq(vault.accountOf(user).balance, 10e6);
        assertEq(vault.totalBalances(), 10e6);
        assertEq(vault.surplus(), 0);
    }

    function test_CreditSurplusIgnoresTheCapButStillCountsTowardsIt() public {
        vm.prank(user);
        usdc.transfer(address(vault), 10e6);
        vm.startPrank(owner);
        vault.setDepositCap(4e6);
        vault.creditSurplus(user, 10e6);
        vm.stopPrank();
        assertEq(vault.totalBalances(), 10e6);
        Auth memory a = _transferAuth(1);
        vm.expectRevert(abi.encodeWithSelector(InkRouterVaultV2.DepositCapReached.selector, 0));
        _submitTransfer(a);
    }

    function test_CreditSurplusCannotTouchBalancesOrRevenue() public {
        _submitTransfer(_transferAuth(10e6));
        _settle(_receipt(3e6, REQ));
        assertEq(vault.revenue(), 3e6);
        assertEq(vault.surplus(), 0);
        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(InkRouterVaultV2.SurplusTooSmall.selector, 0));
        vault.creditSurplus(thief, 1);

        vm.prank(user);
        usdc.transfer(address(vault), 2e6);
        vm.startPrank(owner);
        vm.expectRevert(abi.encodeWithSelector(InkRouterVaultV2.SurplusTooSmall.selector, 2e6));
        vault.creditSurplus(agent, 2e6 + 1);
        vault.creditSurplus(agent, 2e6);
        vm.expectRevert(abi.encodeWithSelector(InkRouterVaultV2.SurplusTooSmall.selector, 0));
        vault.creditSurplus(agent, 1);
        vault.collectRevenue(owner);
        vm.stopPrank();
        assertEq(vault.accountOf(user).balance, 7e6);
        assertEq(vault.accountOf(agent).balance, 2e6);
        assertEq(usdc.balanceOf(owner), 3e6);
        assertEq(usdc.balanceOf(address(vault)), vault.totalBalances());
    }

    function test_CollectRevenueLeavesSurplus() public {
        _submitTransfer(_transferAuth(10e6));
        _settle(_receipt(3e6, REQ));
        vm.prank(user);
        usdc.transfer(address(vault), 2e6);
        vm.prank(owner);
        vault.collectRevenue(owner);
        assertEq(usdc.balanceOf(owner), 3e6);
        assertEq(vault.surplus(), 2e6);
    }

    function testFuzz_CreditSurplusStopsAtTheSurplus(uint64 stray, uint128 credit) public {
        uint256 sent = bound(stray, 0, 90e6);
        _submitTransfer(_transferAuth(10e6));
        vm.prank(user);
        usdc.transfer(address(vault), sent);
        credit = uint128(bound(credit, 1, type(uint128).max));
        if (credit > sent) {
            vm.expectRevert(abi.encodeWithSelector(InkRouterVaultV2.SurplusTooSmall.selector, sent));
        }
        vm.prank(owner);
        vault.creditSurplus(agent, credit);
        assertEq(vault.accountOf(user).balance, 10e6);
        assertGe(usdc.balanceOf(address(vault)), vault.totalBalances() + vault.revenue());
    }

    function test_RevertWhen_CreditSurplusCallerIsNotOwner() public {
        vm.prank(user);
        usdc.transfer(address(vault), 1e6);
        address[4] memory callers = [user, operator, registrar, thief];
        for (uint256 i; i < callers.length; ++i) {
            vm.prank(callers[i]);
            vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, callers[i]));
            vault.creditSurplus(callers[i], 1e6);
        }
    }

    function test_RevertWhen_CreditSurplusValuesAreZero() public {
        vm.prank(user);
        usdc.transfer(address(vault), 1e6);
        vm.startPrank(owner);
        vm.expectRevert(InkRouterVaultV2.ZeroAddress.selector);
        vault.creditSurplus(address(0), 1e6);
        vm.expectRevert(InkRouterVaultV2.ZeroAmount.selector);
        vault.creditSurplus(user, 0);
    }
}
