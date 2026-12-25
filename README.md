# InkRouter contracts

Prepaid USDC balances for private AI inference on Ink, used by [inkrouter.app](https://inkrouter.app).

A balance can only be charged for an answer signed inside a registered enclave, and each answer only once.

> **Not audited.** The contracts are in early beta. Deposit only what you plan to spend.

| Version | Source | Status |
|---|---|---|
| v1 | `src/InkRouterVault.sol` | Replaced by v2 on 2026-12-25. Takes no new deposits, withdrawals stay open. Not audited. |
| v2 | `src/InkRouterVaultV2.sol` | Live on Ink. **Not audited.** |

The site uses **v2**:

| Network | Version | Address |
|---|---|---|
| Ink (57073) | v2 | [`0x9EF375f05350f6153a3911E4459c2454C7f8D906`](https://explorer.inkonchain.com/address/0x9EF375f05350f6153a3911E4459c2454C7f8D906) |
| Ink (57073) | v1 | [`0xcD48eDE31bD45d8FDa65D5d24f8A6a317fD131F5`](https://explorer.inkonchain.com/address/0xcD48eDE31bD45d8FDa65D5d24f8A6a317fD131F5) |

The v2 source matches the deployed contract exactly: [see it on Sourcify](https://repo.sourcify.dev/57073/0x9EF375f05350f6153a3911E4459c2454C7f8D906).

## How it works

This applies to both versions.

1. A user deposits USDC with `deposit` or `depositWithPermit`.
2. The enclave that answers signs the SHA-256 hashes of the encrypted request and response.
3. The operator sends these signatures to `settle`. The contract recovers each signer, checks that it is
   registered and that the answer was not charged before, then charges the balance.
4. A user can leave at any time with `requestWithdraw`, then `withdraw` 15 minutes later. The delay lets
   answers already served settle. Nobody has to approve it.

A withdrawal request does not expire. Once its 15 minutes have passed, it can be used at any later moment, also for
later deposits. Whoever serves answers must therefore not count the requested amount as spendable. The InkRouter gateway does this.

Always deposit through the contract's functions. USDC sent with a plain transfer is not credited.
In v1 it cannot be recovered. In v2 only the owner can credit it.

## Version 2: deposit without ETH

v2 keeps every v1 function, event and rule, and adds ways to pay. The payer signs a USDC authorization
(EIP-3009) and anyone, such as the InkRouter operator, submits it and pays the gas.

| Function | The payer signs | Credits |
|---|---|---|
| `depositFor` | nothing, needs an allowance and gas | any beneficiary |
| `depositWithAuthorization` | `TransferWithAuthorization`, as standard x402 "exact" clients do | the payer, always |
| `depositForWithAuthorization` | `ReceiveWithAuthorization` with `nonce = authorizationNonce(beneficiary, salt)` | the beneficiary in the nonce |

- In both signed messages `to` is the vault. USDC checks the signature, the time window and the nonce.
- Contract wallets work through ERC-1271. The wallet must already be deployed.
- USDC also uses ERC-1271 for a normal wallet that has delegated to a contract (EIP-7702). If that contract rejects
  the signature, the deposit reverts and no money moves. That wallet can still use `deposit`.
- All of these obey `depositCap`. A deposit the vault rejects does not use up the authorization: it can
  still be submitted until it expires.
- `depositForWithAuthorization` cannot be redirected: another beneficiary means another nonce, and the signature no longer matches.

### Known risk: a front-run transfer authorization

Anyone who sees a signed `TransferWithAuthorization` can submit it to USDC directly instead of to the vault.
The USDC still reaches the vault, but no balance is credited, and `depositWithAuthorization` then fails because
the nonce is used. The attacker pays the gas and gains nothing, as long as the owner follows every step below.
`depositForWithAuthorization` does not have this problem, because USDC accepts that kind only from the vault
itself. Prefer it when you control what the payer signs.

To recover, the owner starts from the payer and nonce, and opens the transaction that emitted `AuthorizationUsed(payer, nonce)`.
An attacker can put other transfers, deposits and authorizations in that same transaction, so a nonce alone proves nothing. Count per transaction, payer and amount:

1. Count the USDC `Transfer` events **from this payer** to the vault for exactly the signed amount. There must be at least one.
   A transfer from anyone else proves nothing about this payer.
2. Count the vault's `Deposited` events with `from` = this payer and the same amount. Ignore all others.
3. Add every credit you already gave for this transaction, payer and amount, **whatever nonce it was claimed with**. Look in your own record,
   and check it against the vault's `SurplusCredited` events. If steps 2 and 3 together reach the count of step 1, everything was credited: stop.
4. Call `creditSurplus(payer, amount)`. Always credit the payer of the transfer, never an address someone asks for.
5. Record the transaction, payer, nonce and amount.

The payer should not sign again for the same deposit.

### What you trust, in addition to the list below

- **The owner decides who gets surplus.** The contract limits `creditSurplus` to USDC that belongs to no balance
  and is not revenue, but it cannot know who sent it. After a front-run or a plain transfer you depend on the owner to credit you.
- **Whoever relays your signature can delay or drop it.** They cannot change the amount or the beneficiary.
  Use a short expiry. You can also submit it yourself.

### Moving from v1

The contracts do not migrate anything. v1 keeps working after v2 is deployed, and withdrawing from it still needs nobody's approval.

1. The owner calls `setDepositCap(0)` on v1, so no new money goes in.
2. The operator settles every answer already served on v1 **before** switching. Enclave signatures do not name a vault,
   so v2 cannot tell that an answer was already charged on v1. Never submit the same receipt to both.
3. The owner calls `collectRevenue` on v1.
4. Deploy v2, register the enclave keys on it, and point the site to the new address.
5. Users call `requestWithdraw` and, 15 minutes later, `withdraw` on v1, then deposit in v2.

## What you trust

- **The owner can take every balance, without a delay.** They can make themselves the operator, register their own key as an
  enclave, charge the balances and collect the revenue. A multisig or timelock as the owner reduces this risk.
- **The operator reports who pays, the token counts and the amount.** The enclave signs only hashes. One
  receipt can charge at most 25 USDC, but there is no limit on the number of receipts.
- **The operator key alone can turn every balance into revenue.** Enclave signatures name no payer and no amount, so any answer signed by a
  registered enclave can be used to charge anyone. A separate registrar would not prevent this. The operator cannot take the money:
  only the owner can collect revenue, and only the owner can replace the operator.
- **The operator is also the registrar**, which lists enclave keys. The InkRouter site needs this, because it lists keys from the operator wallet.
- **`depositCap` limits all balances together.** The owner can change it. Lowering it stops deposits, never withdrawals.
  Someone with enough USDC can fill the cap and block new deposits until they withdraw.
- **USDC is issued by Circle**, which can pause it or block an address. While USDC is paused or the vault is blocked, nobody can withdraw.
  If Circle blocks one user, only that balance is stuck. It can still be charged, and it cannot be withdrawn to another address.
- The contract cannot be upgraded.

## If the operator key leaks

1. As the owner, call `setDepositCap(0)`, `setOperator` **and** `setRegistrar`. Replacing only the operator leaves the old key able to list and revoke enclave keys.
2. Read every `SignerRegistered` and `SignerRevoked` event. Revoke each key you cannot match to a verified attestation report, because keys
   listed by the attacker stay active. List honest keys again if they were revoked: only the owner can.
3. Do not collect revenue yet. Compare `ReceiptSettled` events with your own records. Wrong charges sit in `revenue`, so the owner can
   collect them and pay the users back.
4. Give the site the new key, then open deposits again.

## Build and test

Needs [Foundry](https://getfoundry.sh).

```bash
git clone --recurse-submodules https://github.com/inkrouters/contracts
cd contracts
forge test
```

The tests against the real USDC are skipped unless you give them an Ink RPC to fork:

```bash
INK_RPC_URL=https://rpc-gel.inkonchain.com forge test --match-path 'test/*.fork.t.sol'
```

## Deploy

The script deploys v2.

```bash
OWNER=0x... OPERATOR=0x... forge script script/Deploy.s.sol \
  --rpc-url https://rpc-gel.inkonchain.com --account <keystore account> --sender <its address> --broadcast
```

Optional: `REGISTRAR` (default: the operator), `DEPOSIT_CAP` in micro-USDC (default: 1,000 USDC) and `OPERATOR_GAS` in wei.

## License

MIT
