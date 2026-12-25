// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {InkRouterVaultV2} from "../../src/InkRouterVaultV2.sol";

interface IFiatToken {
    function DOMAIN_SEPARATOR() external view returns (bytes32);
    function TRANSFER_WITH_AUTHORIZATION_TYPEHASH() external view returns (bytes32);
    function RECEIVE_WITH_AUTHORIZATION_TYPEHASH() external view returns (bytes32);
    function authorizationState(address authorizer, bytes32 nonce) external view returns (bool);
    function balanceOf(address account) external view returns (uint256);
    function nonces(address owner) external view returns (uint256);
    function approve(address spender, uint256 amount) external returns (bool);
    function transfer(address to, uint256 amount) external returns (bool);
    function permit(address owner, address spender, uint256 value, uint256 deadline, uint8 v, bytes32 r, bytes32 s)
        external;
    function transferWithAuthorization(
        address from,
        address to,
        uint256 value,
        uint256 validAfter,
        uint256 validBefore,
        bytes32 nonce,
        bytes calldata signature
    ) external;
    function receiveWithAuthorization(
        address from,
        address to,
        uint256 value,
        uint256 validAfter,
        uint256 validBefore,
        bytes32 nonce,
        bytes calldata signature
    ) external;
}

/// @dev Signing helpers shared by the unit, invariant and fork tests. Digests are built here from the
///      EIP-712 definition, not taken from the token, so both sides must agree on it.
abstract contract VaultV2Base is Test {
    string constant MODEL = "Qwen/Qwen3.8-27B-abliterated";
    bytes32 constant REQ = 0x9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08;
    bytes32 constant RES = 0x0fce4a0bb1c2d3e4f5061728394a5b6c7d8e9f00112233445566778899aabbcc;
    bytes32 constant TRANSFER_TYPEHASH = keccak256(
        "TransferWithAuthorization(address from,address to,uint256 value,uint256 validAfter,uint256 validBefore,bytes32 nonce)"
    );
    bytes32 constant RECEIVE_TYPEHASH = keccak256(
        "ReceiveWithAuthorization(address from,address to,uint256 value,uint256 validAfter,uint256 validBefore,bytes32 nonce)"
    );
    bytes32 constant PERMIT_TYPEHASH =
        keccak256("Permit(address owner,address spender,uint256 value,uint256 nonce,uint256 deadline)");

    IFiatToken usdc;
    InkRouterVaultV2 vault;
    address tee;
    uint256 teeKey;

    /// @dev One signed EIP-3009 message. For the receive kind, `nonce` is the bound nonce.
    struct Auth {
        address from;
        uint128 amount;
        uint256 validAfter;
        uint256 validBefore;
        bytes32 nonce;
        bytes signature;
    }

    function _domainSeparator() internal view returns (bytes32) {
        bytes32 typehash =
            keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)");
        return keccak256(abi.encode(typehash, keccak256("USDC"), keccak256("2"), block.chainid, address(usdc)));
    }

    function _signTyped(uint256 key, bytes32 structHash) internal view returns (uint8 v, bytes32 r, bytes32 s) {
        return vm.sign(key, keccak256(abi.encodePacked("\x19\x01", _domainSeparator(), structHash)));
    }

    function _authorize(bytes32 typehash, uint256 key, address from, uint128 amount, bytes32 nonce)
        internal
        view
        returns (Auth memory)
    {
        return _authorizeBetween(typehash, key, from, amount, nonce, block.timestamp - 1, block.timestamp + 5 minutes);
    }

    function _authorizeBetween(
        bytes32 typehash,
        uint256 key,
        address from,
        uint128 amount,
        bytes32 nonce,
        uint256 validAfter,
        uint256 validBefore
    ) internal view returns (Auth memory) {
        bytes32 data = keccak256(
            abi.encode(typehash, from, address(vault), uint256(amount), validAfter, validBefore, nonce)
        );
        (uint8 v, bytes32 r, bytes32 s) = _signTyped(key, data);
        return Auth(from, amount, validAfter, validBefore, nonce, abi.encodePacked(r, s, v));
    }

    function _boundNonce(address beneficiary, bytes32 salt) internal pure returns (bytes32) {
        return keccak256(abi.encode(beneficiary, salt));
    }

    function _submitTransfer(Auth memory a) internal {
        vault.depositWithAuthorization(a.from, a.amount, a.validAfter, a.validBefore, a.nonce, a.signature);
    }

    function _submitReceive(Auth memory a, address beneficiary, bytes32 salt) internal {
        vault.depositForWithAuthorization(a.from, beneficiary, a.amount, a.validAfter, a.validBefore, salt, a.signature);
    }

    /// @dev What a front-runner does: spends the same signature at USDC, skipping the vault.
    function _submitToUsdc(Auth memory a) internal {
        usdc.transferWithAuthorization(
            a.from, address(vault), a.amount, a.validAfter, a.validBefore, a.nonce, a.signature
        );
    }

    function _signAnswer(uint256 key, string memory prefix, bytes32 req, bytes32 res)
        internal
        pure
        returns (bytes memory)
    {
        string memory text = string.concat(prefix, _bare(req), ":", _bare(res));
        bytes32 digest =
            keccak256(abi.encodePacked("\x19Ethereum Signed Message:\n", vm.toString(bytes(text).length), text));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(key, digest);
        return abi.encodePacked(r, s, v);
    }

    function _bare(bytes32 value) internal pure returns (string memory) {
        bytes memory full = bytes(vm.toString(value));
        bytes memory out = new bytes(64);
        for (uint256 i; i < 64; ++i) {
            out[i] = full[i + 2];
        }
        return string(out);
    }

    function _receiptFor(address payer, uint128 amount, bytes32 req)
        internal
        view
        returns (InkRouterVaultV2.Receipt memory)
    {
        return InkRouterVaultV2.Receipt({
            user: payer,
            signer: tee,
            requestHash: req,
            responseHash: RES,
            inputTokens: 120,
            outputTokens: 800,
            amount: amount,
            signature: _signAnswer(teeKey, string.concat(MODEL, ":"), req, RES)
        });
    }

    function _batch(InkRouterVaultV2.Receipt memory r) internal pure returns (InkRouterVaultV2.Receipt[] memory batch) {
        batch = new InkRouterVaultV2.Receipt[](1);
        batch[0] = r;
    }
}
