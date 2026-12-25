// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {InkRouterVaultV2} from "../src/InkRouterVaultV2.sol";
import {SmartAccount} from "./utils/SmartAccount.sol";
import {IFiatToken, VaultV2Base} from "./utils/VaultV2Base.sol";

/// @dev Runs against Circle's USDC on a fork of Ink mainnet. Skipped unless INK_RPC_URL is set:
///      INK_RPC_URL=https://rpc-gel.inkonchain.com forge test --match-path 'test/*.fork.t.sol'
contract InkRouterVaultV2ForkTest is VaultV2Base {
    address constant INK_USDC = 0x2D270e6886d130D724215A266106e6832161EAEd;
    /// @dev The balance mapping in FiatToken's storage.
    uint256 constant BALANCE_SLOT = 9;
    bytes32 constant NONCE = keccak256("nonce");
    bytes32 constant SALT = keccak256("salt");

    address owner = makeAddr("fork owner");
    address operator = makeAddr("fork operator");
    address relayer = makeAddr("fork relayer");
    address agent = makeAddr("fork agent");
    address user;
    uint256 userKey;

    event Deposited(address indexed user, address indexed from, uint256 amount);

    function setUp() public {
        string memory rpc = vm.envOr("INK_RPC_URL", string(""));
        if (bytes(rpc).length == 0) {
            vm.skip(true, "INK_RPC_URL is not set");
            return;
        }
        vm.createSelectFork(rpc);
        assertEq(block.chainid, 57073, "INK_RPC_URL is not Ink mainnet");

        (user, userKey) = makeAddrAndKey("fork user");
        (tee, teeKey) = makeAddrAndKey("fork tee");
        usdc = IFiatToken(INK_USDC);
        vault = new InkRouterVaultV2(IERC20(INK_USDC), owner, operator, operator, 1_000e6);
        vm.prank(operator);
        vault.registerSigner(tee, MODEL, keccak256("report"));
        _fund(user, 100e6);
    }

    function _fund(address account, uint256 amount) private {
        vm.store(INK_USDC, keccak256(abi.encode(account, BALANCE_SLOT)), bytes32(amount));
        assertEq(usdc.balanceOf(account), amount, "balance slot moved");
    }

    function _smartAccount(uint256 amount) private returns (address account) {
        account = address(new SmartAccount(user));
        _fund(account, amount);
    }

    function _transferAuth(uint128 amount) private view returns (Auth memory) {
        return _authorize(TRANSFER_TYPEHASH, userKey, user, amount, NONCE);
    }

    function _receiveAuth(uint128 amount) private view returns (Auth memory) {
        return _authorize(RECEIVE_TYPEHASH, userKey, user, amount, _boundNonce(agent, SALT));
    }

    function testFork_DomainAndTypesAreWhatWeSign() public view {
        assertEq(usdc.DOMAIN_SEPARATOR(), _domainSeparator());
        assertEq(usdc.TRANSFER_WITH_AUTHORIZATION_TYPEHASH(), TRANSFER_TYPEHASH);
        assertEq(usdc.RECEIVE_WITH_AUTHORIZATION_TYPEHASH(), RECEIVE_TYPEHASH);
    }

    function testFork_TransferAuthorizationThenSettleAndWithdraw() public {
        Auth memory a = _transferAuth(10e6);
        vm.expectEmit(address(vault));
        emit Deposited(user, user, 10e6);
        vm.prank(relayer);
        _submitTransfer(a);
        assertEq(vault.accountOf(user).balance, 10e6);
        assertEq(usdc.balanceOf(address(vault)), 10e6);

        vm.prank(operator);
        vault.settle(_batch(_receiptFor(user, 3e6, REQ)));
        vm.startPrank(user);
        vault.requestWithdraw(7e6);
        vm.warp(block.timestamp + 15 minutes);
        vault.withdraw();
        vm.stopPrank();
        vm.prank(owner);
        vault.collectRevenue(owner);
        assertEq(usdc.balanceOf(user), 97e6);
        assertEq(usdc.balanceOf(owner), 3e6);
        assertEq(usdc.balanceOf(address(vault)), 0);
    }

    function testFork_ReceiveAuthorization() public {
        Auth memory a = _receiveAuth(10e6);
        vm.expectEmit(address(vault));
        emit Deposited(agent, user, 10e6);
        vm.prank(relayer);
        _submitReceive(a, agent, SALT);
        assertEq(vault.accountOf(agent).balance, 10e6);
        assertEq(usdc.balanceOf(address(vault)), 10e6);
    }

    function testFork_SmartAccountPaysBothWays() public {
        address account = _smartAccount(10e6);
        _submitTransfer(_authorize(TRANSFER_TYPEHASH, userKey, account, 4e6, NONCE));
        _submitReceive(_authorize(RECEIVE_TYPEHASH, userKey, account, 6e6, _boundNonce(agent, SALT)), agent, SALT);
        assertEq(vault.accountOf(account).balance, 4e6);
        assertEq(vault.accountOf(agent).balance, 6e6);

        (, uint256 wrongKey) = makeAddrAndKey("wrong");
        Auth memory bad = _authorize(TRANSFER_TYPEHASH, wrongKey, account, 1, keccak256("other"));
        vm.expectRevert("FiatTokenV2: invalid signature");
        _submitTransfer(bad);
    }

    function testFork_RevertWhen_SignatureDoesNotMatch() public {
        Auth memory a = _transferAuth(10e6);
        a.amount = 11e6;
        vm.expectRevert("FiatTokenV2: invalid signature");
        _submitTransfer(a);
        a.signature = "";
        vm.expectRevert("ECRecover: invalid signature length");
        _submitTransfer(a);
        a = _receiveAuth(10e6);
        a.amount = 11e6;
        vm.expectRevert("FiatTokenV2: invalid signature");
        _submitReceive(a, agent, SALT);
    }

    function testFork_RevertWhen_BeneficiaryIsRedirected() public {
        Auth memory a = _receiveAuth(10e6);
        vm.expectRevert("FiatTokenV2: invalid signature");
        _submitReceive(a, relayer, SALT);
    }

    function testFork_RevertWhen_ReceiveAuthorizationSkipsTheVault() public {
        Auth memory a = _receiveAuth(10e6);
        vm.expectRevert("FiatTokenV2: caller must be the payee");
        usdc.receiveWithAuthorization(user, address(vault), a.amount, a.validAfter, a.validBefore, a.nonce, a.signature);
        vm.expectRevert("FiatTokenV2: invalid signature");
        _submitToUsdc(a);
    }

    function testFork_RevertWhen_OutsideTheWindow() public {
        uint256 start = block.timestamp;
        Auth memory a = _authorizeBetween(TRANSFER_TYPEHASH, userKey, user, 1e6, NONCE, start, start + 100);
        Auth memory b =
            _authorizeBetween(RECEIVE_TYPEHASH, userKey, user, 1e6, _boundNonce(agent, SALT), start, start + 100);
        vm.expectRevert("FiatTokenV2: authorization is not yet valid");
        _submitTransfer(a);
        vm.expectRevert("FiatTokenV2: authorization is not yet valid");
        _submitReceive(b, agent, SALT);
        vm.warp(start + 100);
        vm.expectRevert("FiatTokenV2: authorization is expired");
        _submitTransfer(a);
        vm.expectRevert("FiatTokenV2: authorization is expired");
        _submitReceive(b, agent, SALT);
    }

    function testFork_RevertWhen_Replayed() public {
        Auth memory a = _transferAuth(10e6);
        Auth memory b = _receiveAuth(10e6);
        _submitTransfer(a);
        _submitReceive(b, agent, SALT);
        vm.expectRevert("FiatTokenV2: authorization is used or canceled");
        _submitTransfer(a);
        vm.expectRevert("FiatTokenV2: authorization is used or canceled");
        _submitReceive(b, agent, SALT);
        assertEq(vault.totalBalances(), 20e6);
    }

    function testFork_CapRejectionLeavesAuthorizationsUsable() public {
        vm.prank(owner);
        vault.setDepositCap(5e6);
        Auth memory a = _transferAuth(10e6);
        Auth memory b = _receiveAuth(10e6);
        vm.expectRevert(abi.encodeWithSelector(InkRouterVaultV2.DepositCapReached.selector, 5e6));
        _submitTransfer(a);
        vm.expectRevert(abi.encodeWithSelector(InkRouterVaultV2.DepositCapReached.selector, 5e6));
        _submitReceive(b, agent, SALT);
        assertFalse(usdc.authorizationState(user, a.nonce));
        assertFalse(usdc.authorizationState(user, b.nonce));
        vm.prank(owner);
        vault.setDepositCap(20e6);
        _submitTransfer(a);
        _submitReceive(b, agent, SALT);
        assertEq(vault.totalBalances(), 20e6);
    }

    function testFork_FrontRunTransferIsRecovered() public {
        Auth memory a = _transferAuth(10e6);
        vm.prank(relayer);
        _submitToUsdc(a);
        vm.expectRevert("FiatTokenV2: authorization is used or canceled");
        _submitTransfer(a);
        assertEq(vault.surplus(), 10e6);
        vm.prank(owner);
        vault.creditSurplus(user, 10e6);
        assertEq(vault.accountOf(user).balance, 10e6);
        assertEq(vault.surplus(), 0);
    }
}
