// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {InkRouterVaultV2} from "../src/InkRouterVaultV2.sol";
import {MockFiatToken} from "./utils/MockFiatToken.sol";
import {SmartAccount} from "./utils/SmartAccount.sol";
import {IFiatToken, VaultV2Base} from "./utils/VaultV2Base.sol";

/// @dev Every action is bounded so that it succeeds: an unexpected revert fails the run.
contract VaultV2Handler is VaultV2Base {
    uint256 constant ACTORS = 4;
    uint128 constant MAX_DEPOSIT = 200e6;

    address immutable owner;
    address immutable operator;
    address[ACTORS] public actors;
    uint256[ACTORS] keys;
    uint256 sequence;

    /// @dev Money the vault should hold and should not know about.
    uint256 public expectedSurplus;
    uint256 public deposited;
    uint256 public credited;
    uint256 public withdrawn;
    uint256 public collected;
    mapping(string => uint256) public effective;

    constructor(InkRouterVaultV2 vault_, IFiatToken usdc_, address owner_, address operator_, uint256 teeKey_) {
        (vault, usdc, owner, operator, teeKey) = (vault_, usdc_, owner_, operator_, teeKey_);
        tee = vm.addr(teeKey_);
        for (uint256 i; i < ACTORS; ++i) {
            (actors[i], keys[i]) = makeAddrAndKey(string.concat("actor", vm.toString(i)));
        }
        // The last actor pays from a contract wallet held by its key.
        actors[ACTORS - 1] = address(new SmartAccount(actors[ACTORS - 1]));
        for (uint256 i; i < ACTORS; ++i) {
            vm.prank(actors[i]);
            usdc.approve(address(vault), type(uint256).max);
        }
    }

    function deposit(uint256 who, uint128 amount) external {
        (address payer,, uint128 value) = _payer(who, amount, true);
        if (value == 0) return;
        vm.prank(payer);
        vault.deposit(value);
        _countDeposit("deposit", value);
    }

    function depositFor(uint256 who, uint256 to, uint128 amount) external {
        (address payer,, uint128 value) = _payer(who, amount, true);
        if (value == 0) return;
        vm.prank(payer);
        vault.depositFor(actors[to % ACTORS], value);
        _countDeposit("depositFor", value);
    }

    function depositWithPermit(uint256 who, uint128 amount) external {
        (address payer, uint256 key, uint128 value) = _payer(who, amount, true);
        if (value == 0) return;
        bytes32 data = keccak256(
            abi.encode(PERMIT_TYPEHASH, payer, address(vault), uint256(value), usdc.nonces(payer), block.timestamp)
        );
        (uint8 v, bytes32 r, bytes32 s) = _signTyped(key, data);
        vm.prank(payer);
        vault.depositWithPermit(value, block.timestamp, v, r, s);
        // The permit replaced the open allowance.
        vm.prank(payer);
        usdc.approve(address(vault), type(uint256).max);
        _countDeposit("depositWithPermit", value);
    }

    function depositWithAuthorization(uint256 who, uint128 amount) external {
        (address payer, uint256 key, uint128 value) = _payer(who, amount, true);
        if (value == 0) return;
        _submitTransfer(_authorize(TRANSFER_TYPEHASH, key, payer, value, bytes32(++sequence)));
        _countDeposit("depositWithAuthorization", value);
    }

    function depositForWithAuthorization(uint256 who, uint256 to, uint128 amount) external {
        (address payer, uint256 key, uint128 value) = _payer(who, amount, true);
        if (value == 0) return;
        address beneficiary = actors[to % ACTORS];
        bytes32 salt = bytes32(++sequence);
        Auth memory a = _authorize(RECEIVE_TYPEHASH, key, payer, value, _boundNonce(beneficiary, salt));
        _submitReceive(a, beneficiary, salt);
        _countDeposit("depositForWithAuthorization", value);
    }

    function frontRunAuthorization(uint256 who, uint128 amount) external {
        (address payer, uint256 key, uint128 value) = _payer(who, amount, false);
        _submitToUsdc(_authorize(TRANSFER_TYPEHASH, key, payer, value, bytes32(++sequence)));
        expectedSurplus += value;
        ++effective["frontRunAuthorization"];
    }

    function transferDirectly(uint256 who, uint128 amount) external {
        (address payer,, uint128 value) = _payer(who, amount, false);
        vm.prank(payer);
        usdc.transfer(address(vault), value);
        expectedSurplus += value;
        ++effective["transferDirectly"];
    }

    function creditSurplus(uint256 who, uint128 amount) external {
        uint256 available = vault.surplus();
        if (available == 0) return;
        uint128 value = uint128(bound(amount, 1, available));
        vm.prank(owner);
        vault.creditSurplus(actors[who % ACTORS], value);
        expectedSurplus -= value;
        credited += value;
        ++effective["creditSurplus"];
    }

    function creditTooMuch(uint256 who, uint128 amount) external {
        uint256 available = vault.surplus();
        amount = uint128(bound(amount, available + 1, type(uint128).max));
        vm.expectRevert(abi.encodeWithSelector(InkRouterVaultV2.SurplusTooSmall.selector, available));
        vm.prank(owner);
        vault.creditSurplus(actors[who % ACTORS], amount);
        ++effective["creditTooMuch"];
    }

    function settle(uint256 who, uint128 amount) external {
        amount = uint128(bound(amount, 0, vault.MAX_CHARGE()));
        InkRouterVaultV2.Receipt memory r = _receiptFor(actors[who % ACTORS], amount, bytes32(++sequence));
        vm.prank(operator);
        vault.settle(_batch(r));
        ++effective["settle"];
    }

    function requestWithdraw(uint256 who, uint128 amount) external {
        address account = actors[who % ACTORS];
        uint128 balance = vault.accountOf(account).balance;
        if (balance == 0) return;
        vm.prank(account);
        vault.requestWithdraw(uint128(bound(amount, 1, balance)));
        ++effective["requestWithdraw"];
    }

    function withdraw(uint256 who) external {
        // Start from the chosen actor and take the first with a request, so withdrawals do happen.
        for (uint256 i; i < ACTORS; ++i) {
            address account = actors[(who % ACTORS + i) % ACTORS];
            InkRouterVaultV2.Account memory state = vault.accountOf(account);
            if (state.withdrawAmount == 0) continue;
            if (block.timestamp < state.withdrawReadyAt) vm.warp(state.withdrawReadyAt);
            uint256 before = usdc.balanceOf(account);
            vm.prank(account);
            vault.withdraw();
            withdrawn += usdc.balanceOf(account) - before;
            ++effective["withdraw"];
            return;
        }
    }

    function collectRevenue() external {
        uint256 amount = vault.revenue();
        if (amount == 0) return;
        vm.prank(owner);
        vault.collectRevenue(owner);
        collected += amount;
        ++effective["collectRevenue"];
    }

    function setDepositCap(uint256 depositCap) external {
        vm.prank(owner);
        vault.setDepositCap(bound(depositCap, 0, 2_000e6));
        ++effective["setDepositCap"];
    }

    function sumOfBalances() external view returns (uint256 sum) {
        for (uint256 i; i < ACTORS; ++i) {
            sum += vault.accountOf(actors[i]).balance;
        }
    }

    /// @dev Picks a payer and gives it the money. Zero means the cap leaves no room.
    function _payer(uint256 who, uint128 amount, bool capped)
        private
        returns (address payer, uint256 key, uint128 value)
    {
        (payer, key) = (actors[who % ACTORS], keys[who % ACTORS]);
        uint256 max = MAX_DEPOSIT;
        if (capped) {
            uint256 total = vault.totalBalances();
            uint256 room = vault.depositCap() > total ? vault.depositCap() - total : 0;
            if (room == 0) return (payer, key, 0);
            if (room < max) max = room;
        }
        value = uint128(bound(amount, 1, max));
        MockFiatToken(address(usdc)).mint(payer, value);
    }

    function _countDeposit(string memory kind, uint256 value) private {
        deposited += value;
        ++effective[kind];
    }
}

contract InkRouterVaultV2InvariantTest is VaultV2Base {
    VaultV2Handler handler;

    function setUp() public {
        vm.warp(1_800_000_000);
        address owner = makeAddr("owner");
        address operator = makeAddr("operator");
        (tee, teeKey) = makeAddrAndKey("tee");
        usdc = IFiatToken(address(new MockFiatToken()));
        vault = new InkRouterVaultV2(IERC20(address(usdc)), owner, operator, operator, 1_000e6);
        vm.prank(operator);
        vault.registerSigner(tee, MODEL, keccak256("report"));
        handler = new VaultV2Handler(vault, usdc, owner, operator, teeKey);
        targetContract(address(handler));
    }

    /// forge-config: default.invariant.runs = 256
    /// forge-config: default.invariant.depth = 128
    /// forge-config: default.invariant.fail-on-revert = true
    function invariant_MoneyIsAccountedFor() public view {
        uint256 held = usdc.balanceOf(address(vault));
        assertGe(held, vault.totalBalances() + vault.revenue(), "insolvent");
        assertEq(handler.sumOfBalances(), vault.totalBalances(), "balances do not add up");
        assertEq(vault.surplus(), handler.expectedSurplus(), "surplus is wrong");
        assertEq(
            vault.totalBalances() + vault.totalSettled() + handler.withdrawn(),
            handler.deposited() + handler.credited(),
            "credit without money, or money without credit"
        );
        assertEq(vault.totalSettled(), vault.revenue() + handler.collected(), "revenue is wrong");
    }

    /// @dev Guards the handler itself: each action must do something, or the invariant proves nothing.
    function test_HandlerActionsTakeEffect() public {
        for (uint256 i; i < 4; ++i) {
            handler.deposit(i, 10e6);
            handler.depositFor(i, i + 1, 10e6);
            handler.depositWithPermit(i, 10e6);
            handler.depositWithAuthorization(i, 10e6);
            handler.depositForWithAuthorization(i, i + 1, 10e6);
        }
        handler.frontRunAuthorization(3, 10e6);
        handler.transferDirectly(1, 10e6);
        handler.creditSurplus(2, 15e6);
        handler.creditTooMuch(2, 1);
        handler.settle(0, 5e6);
        handler.requestWithdraw(0, 20e6);
        handler.withdraw(0);
        handler.collectRevenue();
        handler.setDepositCap(50e6);
        string[13] memory once = [
            "deposit",
            "depositFor",
            "depositWithPermit",
            "depositWithAuthorization",
            "depositForWithAuthorization",
            "frontRunAuthorization",
            "transferDirectly",
            "creditSurplus",
            "creditTooMuch",
            "settle",
            "requestWithdraw",
            "withdraw",
            "collectRevenue"
        ];
        for (uint256 i; i < once.length; ++i) {
            assertEq(handler.effective(once[i]), i < 5 ? 4 : 1, once[i]);
        }
        invariant_MoneyIsAccountedFor();
    }
}
