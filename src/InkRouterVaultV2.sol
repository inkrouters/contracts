// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Permit} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Permit.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Ownable, Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {ECDSA} from "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";
import {MessageHashUtils} from "@openzeppelin/contracts/utils/cryptography/MessageHashUtils.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

/// @dev The `bytes` overloads in Circle's FiatToken v2.2. They accept contract wallets through ERC-1271.
interface IUSDCAuthorization {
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

/// @title InkRouterVaultV2
/// @notice Prepaid USDC balances for private inference. A balance can only be charged against a
///         response signed inside an enclave whose key is registered here, and only once.
/// @dev The enclave signs hashes of the encrypted request and response bytes, not token counts.
///      Token counts and the amount are reported by the operator; MAX_CHARGE bounds each one.
///      Version 2 adds deposits paid with a signed USDC authorization, so the payer needs no ETH.
contract InkRouterVaultV2 is Ownable2Step, ReentrancyGuard {
    using SafeERC20 for IERC20;

    struct Account {
        uint128 balance;
        uint128 withdrawAmount;
        uint64 withdrawReadyAt;
    }

    struct Signer {
        bool active;
        /// @dev Canonical model id. Empty for the NEAR AI gateway enclave, which signs without one.
        string model;
        /// @dev Hash of the attestation report the registrar verified before listing this key.
        bytes32 reportHash;
    }

    struct Receipt {
        address user;
        address signer;
        bytes32 requestHash;
        bytes32 responseHash;
        uint64 inputTokens;
        uint64 outputTokens;
        uint128 amount;
        bytes signature;
    }

    uint256 public constant VERSION = 2;
    uint64 public constant WITHDRAW_DELAY = 15 minutes;
    /// @notice Upper bound on a single charge: 25 USDC.
    uint128 public constant MAX_CHARGE = 25e6;

    IERC20 public immutable usdc;

    address public operator;
    address public registrar;
    /// @notice Limit on all user balances together. Lowering it stops deposits, never withdrawals.
    uint256 public depositCap;
    uint256 public totalBalances;
    uint256 public revenue;
    uint256 public receiptCount;
    uint256 public totalSettled;

    mapping(address => Account) private _accounts;
    mapping(address => Signer) private _signers;
    mapping(bytes32 => bool) public settled;
    /// @notice Keys only the owner may list again.
    mapping(address => bool) public revoked;

    event Deposited(address indexed user, address indexed from, uint256 amount);
    event WithdrawRequested(address indexed user, uint256 amount, uint64 readyAt);
    event WithdrawCancelled(address indexed user);
    event Withdrawn(address indexed user, uint256 amount);
    event SignerRegistered(address indexed signer, string model, bytes32 reportHash);
    event SignerRevoked(address indexed signer);
    event ReceiptSettled(
        bytes32 indexed id,
        address indexed user,
        address indexed signer,
        bytes32 requestHash,
        bytes32 responseHash,
        uint64 inputTokens,
        uint64 outputTokens,
        uint256 charged
    );
    event ReceiptSkipped(bytes32 indexed id);
    event OperatorChanged(address operator);
    event RegistrarChanged(address registrar);
    event DepositCapChanged(uint256 depositCap);
    event RevenueCollected(address indexed to, uint256 amount);
    event SurplusCredited(address indexed user, uint256 amount);

    error ZeroAddress();
    error CannotRenounce();
    error ZeroAmount();
    error CannotCreditVault();
    error NotOperator();
    error NotRegistrar();
    error InsufficientBalance();
    error NothingToWithdraw();
    error WithdrawNotReady(uint64 readyAt);
    error SignerNotActive(address signer);
    error SignerIsRevoked(address signer);
    error BadSignature();
    error ChargeTooLarge();
    error DepositCapReached(uint256 room);
    error SurplusTooSmall(uint256 available);

    constructor(IERC20 usdc_, address owner_, address operator_, address registrar_, uint256 depositCap_)
        Ownable(owner_)
    {
        if (address(usdc_) == address(0)) revert ZeroAddress();
        usdc = usdc_;
        _setOperator(operator_);
        _setRegistrar(registrar_);
        _setDepositCap(depositCap_);
    }

    // --- Balances ---------------------------------------------------------------------------

    function deposit(uint128 amount) external nonReentrant {
        _deposit(msg.sender, amount);
    }

    /// @notice Approve and deposit in one transaction using USDC's EIP-2612 permit.
    /// @dev A front-run permit already set the allowance, so a failed permit is not fatal.
    function depositWithPermit(uint128 amount, uint256 deadline, uint8 v, bytes32 r, bytes32 s) external nonReentrant {
        try IERC20Permit(address(usdc)).permit(msg.sender, address(this), amount, deadline, v, r, s) {} catch {}
        _deposit(msg.sender, amount);
    }

    /// @notice Pays from the caller's wallet into someone else's balance. Only they can withdraw it.
    function depositFor(address beneficiary, uint128 amount) external nonReentrant {
        _deposit(beneficiary, amount);
    }

    /// @notice Deposits with a USDC TransferWithAuthorization signed by `from`, with this vault as `to`.
    /// @dev Anyone may submit. Always credits `from`, because the signed message names no other
    ///      beneficiary. Someone can submit the signature to USDC directly instead, and the money then
    ///      arrives without credit. They gain nothing, and creditSurplus recovers it.
    function depositWithAuthorization(
        address from,
        uint128 amount,
        uint256 validAfter,
        uint256 validBefore,
        bytes32 nonce,
        bytes calldata signature
    ) external nonReentrant {
        _creditWithinCap(from, amount);
        IUSDCAuthorization(address(usdc)).transferWithAuthorization(
            from, address(this), amount, validAfter, validBefore, nonce, signature
        );
        emit Deposited(from, from, amount);
    }

    /// @notice Deposits for `beneficiary` with a USDC ReceiveWithAuthorization signed by `from`, with this
    ///         vault as `to` and authorizationNonce(beneficiary, salt) as the nonce.
    /// @dev Anyone may submit. Another beneficiary changes the nonce and breaks the signature, and USDC
    ///      accepts this kind only from the vault, so it cannot arrive without credit.
    function depositForWithAuthorization(
        address from,
        address beneficiary,
        uint128 amount,
        uint256 validAfter,
        uint256 validBefore,
        bytes32 salt,
        bytes calldata signature
    ) external nonReentrant {
        _creditWithinCap(beneficiary, amount);
        IUSDCAuthorization(address(usdc)).receiveWithAuthorization(
            from, address(this), amount, validAfter, validBefore, authorizationNonce(beneficiary, salt), signature
        );
        emit Deposited(beneficiary, from, amount);
    }

    /// @notice The nonce to sign for depositForWithAuthorization.
    function authorizationNonce(address beneficiary, bytes32 salt) public pure returns (bytes32) {
        return keccak256(abi.encode(beneficiary, salt));
    }

    /// @notice Starts the delay during which responses already served can still be settled.
    function requestWithdraw(uint128 amount) external {
        if (amount == 0) revert ZeroAmount();
        Account storage account = _accounts[msg.sender];
        if (amount > account.balance) revert InsufficientBalance();
        uint64 readyAt = uint64(block.timestamp) + WITHDRAW_DELAY;
        account.withdrawAmount = amount;
        account.withdrawReadyAt = readyAt;
        emit WithdrawRequested(msg.sender, amount, readyAt);
    }

    function cancelWithdraw() external {
        Account storage account = _accounts[msg.sender];
        if (account.withdrawAmount == 0) revert NothingToWithdraw();
        account.withdrawAmount = 0;
        account.withdrawReadyAt = 0;
        emit WithdrawCancelled(msg.sender);
    }

    /// @notice Needs nobody's cooperation once the delay has passed.
    function withdraw() external nonReentrant {
        Account storage account = _accounts[msg.sender];
        uint128 requested = account.withdrawAmount;
        if (requested == 0) revert NothingToWithdraw();
        if (block.timestamp < account.withdrawReadyAt) revert WithdrawNotReady(account.withdrawReadyAt);

        uint128 amount = requested < account.balance ? requested : account.balance;
        account.balance -= amount;
        totalBalances -= amount;
        account.withdrawAmount = 0;
        account.withdrawReadyAt = 0;
        usdc.safeTransfer(msg.sender, amount);
        emit Withdrawn(msg.sender, amount);
    }

    // --- Settlement -------------------------------------------------------------------------

    /// @notice Charges users for enclave-signed responses. Duplicates are skipped so a retried
    ///         batch is safe; a bad signature or inactive signer reverts the whole batch.
    function settle(Receipt[] calldata receipts) external {
        if (msg.sender != operator) revert NotOperator();
        uint256 chargedTotal;
        uint256 count;
        for (uint256 i; i < receipts.length; ++i) {
            (bool applied, uint256 charged) = _settleOne(receipts[i]);
            if (applied) {
                chargedTotal += charged;
                ++count;
            }
        }
        revenue += chargedTotal;
        totalBalances -= chargedTotal;
        totalSettled += chargedTotal;
        receiptCount += count;
    }

    /// @notice Anyone can check an enclave signature against the registry.
    function verifyReceipt(address signer, bytes32 requestHash, bytes32 responseHash, bytes calldata signature)
        public
        view
        returns (bool)
    {
        Signer storage entry = _signers[signer];
        if (!entry.active) return false;
        bytes32 digest = MessageHashUtils.toEthSignedMessageHash(_signedText(entry.model, requestHash, responseHash));
        (address recovered, ECDSA.RecoverError err,) = ECDSA.tryRecover(digest, signature);
        return err == ECDSA.RecoverError.NoError && recovered == signer;
    }

    /// @dev Leaves the signer out: the model and gateway enclaves can both sign one response, and it
    ///      must still be charged once. The payer is chosen by the operator, not covered by the signature.
    function receiptId(bytes32 requestHash, bytes32 responseHash) public pure returns (bytes32) {
        return keccak256(abi.encode(requestHash, responseHash));
    }

    // --- Roles ------------------------------------------------------------------------------

    function registerSigner(address signer, string calldata model, bytes32 reportHash) external {
        if (msg.sender != registrar && msg.sender != owner()) revert NotRegistrar();
        if (signer == address(0)) revert ZeroAddress();
        if (revoked[signer]) {
            if (msg.sender != owner()) revert SignerIsRevoked(signer);
            revoked[signer] = false;
        }
        _signers[signer] = Signer({active: true, model: model, reportHash: reportHash});
        emit SignerRegistered(signer, model, reportHash);
    }

    function revokeSigner(address signer) external {
        if (msg.sender != registrar && msg.sender != owner()) revert NotRegistrar();
        _signers[signer].active = false;
        revoked[signer] = true;
        emit SignerRevoked(signer);
    }

    function setOperator(address operator_) external onlyOwner {
        _setOperator(operator_);
    }

    function setRegistrar(address registrar_) external onlyOwner {
        _setRegistrar(registrar_);
    }

    /// @dev Without an owner, revenue would be locked and a leaked operator key could never be replaced.
    function renounceOwnership() public view override onlyOwner {
        revert CannotRenounce();
    }

    /// @notice Zero stops new deposits.
    function setDepositCap(uint256 depositCap_) external onlyOwner {
        _setDepositCap(depositCap_);
    }

    /// @notice Only settled charges can leave this way; user balances are out of reach.
    function collectRevenue(address to) external onlyOwner nonReentrant {
        if (to == address(0)) revert ZeroAddress();
        uint256 amount = revenue;
        if (amount == 0) revert ZeroAmount();
        revenue = 0;
        usdc.safeTransfer(to, amount);
        emit RevenueCollected(to, amount);
    }

    /// @notice Credits money that arrived by plain transfer. Balances and revenue are out of reach.
    /// @dev Ignores depositCap, because the money is already here.
    function creditSurplus(address user, uint128 amount) external onlyOwner nonReentrant {
        uint256 available = surplus();
        if (amount > available) revert SurplusTooSmall(available);
        _credit(user, amount);
        emit SurplusCredited(user, amount);
    }

    // --- Views ------------------------------------------------------------------------------

    function accountOf(address user) external view returns (Account memory) {
        return _accounts[user];
    }

    function signerOf(address signer) external view returns (Signer memory) {
        return _signers[signer];
    }

    /// @notice USDC held here that belongs to no balance and is not revenue.
    /// @dev Reads too low while a payer's wallet checks a deposit signature: the credit is booked, the money still due.
    function surplus() public view returns (uint256) {
        uint256 held = usdc.balanceOf(address(this));
        uint256 owed = totalBalances + revenue;
        return held > owed ? held - owed : 0;
    }

    // --- Internal ---------------------------------------------------------------------------

    function _deposit(address user, uint128 amount) private {
        _creditWithinCap(user, amount);
        usdc.safeTransferFrom(msg.sender, address(this), amount);
        emit Deposited(user, msg.sender, amount);
    }

    function _creditWithinCap(address user, uint128 amount) private {
        uint256 room = depositCap > totalBalances ? depositCap - totalBalances : 0;
        if (amount > room) revert DepositCapReached(room);
        _credit(user, amount);
    }

    function _credit(address user, uint128 amount) private {
        if (user == address(0)) revert ZeroAddress();
        if (user == address(this)) revert CannotCreditVault(); // Nobody could ever withdraw it.
        if (amount == 0) revert ZeroAmount();
        totalBalances += amount;
        _accounts[user].balance += amount;
    }

    function _settleOne(Receipt calldata r) private returns (bool applied, uint256 charged) {
        bytes32 id = receiptId(r.requestHash, r.responseHash);
        if (settled[id]) {
            emit ReceiptSkipped(id);
            return (false, 0);
        }
        if (r.amount > MAX_CHARGE) revert ChargeTooLarge();
        if (!_signers[r.signer].active) revert SignerNotActive(r.signer);
        if (!verifyReceipt(r.signer, r.requestHash, r.responseHash, r.signature)) revert BadSignature();

        settled[id] = true;
        Account storage account = _accounts[r.user];
        uint128 amount = r.amount < account.balance ? r.amount : account.balance;
        account.balance -= amount;
        emit ReceiptSettled(
            id, r.user, r.signer, r.requestHash, r.responseHash, r.inputTokens, r.outputTokens, amount
        );
        return (true, amount);
    }

    /// @dev NEAR AI signs "<model>:<sha256 request>:<sha256 response>" in a model enclave and the
    ///      same text without the model prefix in the gateway enclave. Hashes are bare lowercase hex.
    function _signedText(string memory model, bytes32 requestHash, bytes32 responseHash)
        private
        pure
        returns (bytes memory)
    {
        bytes memory hashes = abi.encodePacked(_hex(requestHash), ":", _hex(responseHash));
        return bytes(model).length == 0 ? hashes : abi.encodePacked(model, ":", hashes);
    }

    function _hex(bytes32 value) private pure returns (bytes memory out) {
        bytes16 symbols = "0123456789abcdef";
        out = new bytes(64);
        for (uint256 i; i < 32; ++i) {
            out[2 * i] = symbols[uint8(value[i]) >> 4];
            out[2 * i + 1] = symbols[uint8(value[i]) & 0x0f];
        }
    }

    function _setOperator(address operator_) private {
        if (operator_ == address(0)) revert ZeroAddress();
        operator = operator_;
        emit OperatorChanged(operator_);
    }

    function _setDepositCap(uint256 depositCap_) private {
        depositCap = depositCap_;
        emit DepositCapChanged(depositCap_);
    }

    function _setRegistrar(address registrar_) private {
        if (registrar_ == address(0)) revert ZeroAddress();
        registrar = registrar_;
        emit RegistrarChanged(registrar_);
    }
}
