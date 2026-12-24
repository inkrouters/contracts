# InkRouter contracts

Prepaid USDC balances for private AI inference on Ink, used by [inkrouter.app](https://inkrouter.app).

A balance can only be charged for an answer signed inside a registered enclave, and each answer only once.

> **Not audited.** The contract is in early beta. Deposit only what you plan to spend.

| Network | Address |
|---|---|
| Ink (57073) | [`0xcD48eDE31bD45d8FDa65D5d24f8A6a317fD131F5`](https://explorer.inkonchain.com/address/0xcD48eDE31bD45d8FDa65D5d24f8A6a317fD131F5) |

## How it works

1. A user deposits USDC with `deposit` or `depositWithPermit`.
2. The enclave that answers signs the SHA-256 hashes of the encrypted request and response.
3. The operator sends these signatures to `settle`. The contract recovers each signer, checks that it is
   registered and that the answer was not charged before, then charges the balance.
4. A user can leave at any time with `requestWithdraw`, then `withdraw` 15 minutes later. The delay lets
   answers already served settle. Nobody has to approve it.

Always deposit through the contract's functions. USDC sent with a plain transfer is not credited and cannot be recovered.

## What you trust

- **The operator reports who pays, the token counts and the amount.** The enclave signs only hashes. One
  receipt can charge at most 25 USDC, but there is no limit on the number of receipts.
- **The operator is also the registrar**, which lists enclave keys. A leaked operator key could therefore turn
  user balances into revenue. Only the owner can collect revenue, and only the owner can replace the operator.
- **`depositCap` limits all balances together.** The owner can change it. Lowering it stops deposits, never withdrawals.
- **USDC is issued by Circle**, which can pause it or block an address.
- The contract cannot be upgraded.

## Build and test

Needs [Foundry](https://getfoundry.sh).

```bash
git clone --recurse-submodules https://github.com/inkrouters/contracts
cd contracts
forge test
```

## Deploy

```bash
OWNER=0x... OPERATOR=0x... forge script script/Deploy.s.sol \
  --rpc-url https://rpc-gel.inkonchain.com --account <keystore account> --sender <its address> --broadcast
```

Optional: `REGISTRAR` (default: the operator), `DEPOSIT_CAP` in micro-USDC (default: 1,000 USDC) and `OPERATOR_GAS` in wei.

## License

MIT
