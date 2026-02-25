# TaprootPool

Taproot-native automated market maker (AMM) pool for efficient synthetic Bitcoin bridging on the Stacks blockchain. TaprootPool leverages Taproot script-path spend logic stored on-chain to enable specialized, low-overhead swaps between sBTC and any SIP-010 paired token, with integrated HTLC bridge locks for trustless Bitcoin-to-Stacks asset transfers.

---

## Features

- **Constant-product AMM** — Classic `x * y = k` invariant between sBTC and a SIP-010 paired token.
- **Taproot script registry** — On-chain storage and lifecycle management of TapLeaf script commitments (BIP-342) used for bridge verification.
- **HTLC bridge locks** — Hash Time-Locked Contracts for trustless bidirectional bridging between Bitcoin Taproot UTXOs and Stacks sBTC.
- **LP token system** — Proportional liquidity shares minted and burned on deposit and withdrawal, with delegated transfer support via an allowance model.
- **Protocol fee split** — Configurable swap fee (default 0.30%) divided between LPs (80%) and a treasury address (20%).
- **TWAP price accumulators** — Cumulative price accumulators updated on every reserve-mutating operation for time-weighted average price queries.
- **Inflation attack protection** — A minimum liquidity amount (`MIN-LIQUIDITY = 1000`) is permanently locked to the contract on first deposit.
- **Emergency controls** — Owner-controlled bridge pause and emergency drain functions.

---

## Architecture

```
                     ┌─────────────────────────────────┐
                     │           TaprootPool            │
                     │                                  │
  sBTC ──────────────►   AMM Reserves (x * y = k)       │
  SIP-010 Token ─────►   reserve-sbtc / reserve-token   │
                     │                                  │
                     │   Taproot Script Registry         │
                     │   (TapLeaf hash → metadata)      │
                     │                                  │
                     │   HTLC Bridge Locks               │
                     │   (lock-id → lock state)         │
                     │                                  │
                     │   LP Token Ledger                 │
                     │   (principal → balance)          │
                     └─────────────────────────────────┘
```

**Fee flow:**
- Swap fee (bps) is split: LP portion accrues into reserves; protocol portion accumulates in `accrued-fee-sbtc` / `accrued-fee-token` for treasury withdrawal.

**Bridge directions:**
- `"in"` — User deposits sBTC; released to recipient on preimage reveal.
- `"out"` — Pool escrows reserve sBTC; released to recipient after the Bitcoin-side Taproot spend is verified via preimage.

---

## Error Codes

| Constant | Code | Meaning |
|---|---|---|
| `ERR-NOT-AUTHORIZED` | `u1000` | Caller is not permitted |
| `ERR-POOL-ALREADY-INIT` | `u1001` | Pool has already been initialized |
| `ERR-POOL-NOT-INIT` | `u1002` | Pool has not been initialized |
| `ERR-ZERO-AMOUNT` | `u1003` | Amount must be greater than zero |
| `ERR-INSUFFICIENT-BALANCE` | `u1004` | Insufficient token or LP balance |
| `ERR-SLIPPAGE-EXCEEDED` | `u1005` | Output is below the minimum accepted |
| `ERR-INVALID-TOKEN` | `u1006` | Invalid token or direction value |
| `ERR-INVALID-SCRIPT` | `u1007` | Script body or leaf version is invalid |
| `ERR-SCRIPT-ALREADY-EXISTS` | `u1008` | Script hash is already registered |
| `ERR-SCRIPT-NOT-FOUND` | `u1009` | Script hash does not exist |
| `ERR-LOCK-ACTIVE` | `u1010` | Lock is still active |
| `ERR-LOCK-NOT-ACTIVE` | `u1011` | Lock is not in an active state |
| `ERR-LOCK-EXPIRED` | `u1012` | Lock has passed its expiry block |
| `ERR-LOCK-NOT-EXPIRED` | `u1013` | Lock has not yet expired |
| `ERR-BRIDGE-PAUSED` | `u1014` | Bridge operations are paused |
| `ERR-AMOUNT-TOO-SMALL` | `u1015` | Amount is below the minimum threshold |
| `ERR-ARITHMETIC` | `u1016` | Arithmetic overflow or underflow |

---

## Contract Functions

### Admin / Governance

#### `initialize`
```
(initialize (internal-key (buff 32))) → (response bool uint)
```
Initializes the pool and commits the 32-byte Taproot x-only internal public key. Must be called by `CONTRACT-OWNER` before any other operation. Can only be called once.

| Parameter | Type | Description |
|---|---|---|
| `internal-key` | `(buff 32)` | The x-only public key for the Taproot internal key commitment |

---

#### `set-treasury`
```
(set-treasury (new-treasury principal)) → (response bool uint)
```
Updates the treasury address that receives the protocol fee share. Restricted to `CONTRACT-OWNER`.

| Parameter | Type | Description |
|---|---|---|
| `new-treasury` | `principal` | New treasury principal |

---

#### `set-swap-fee`
```
(set-swap-fee (new-fee-bps uint)) → (response bool uint)
```
Updates the swap fee in basis points. Maximum allowed value is `300` (3.00%). Restricted to `CONTRACT-OWNER`.

| Parameter | Type | Description |
|---|---|---|
| `new-fee-bps` | `uint` | Fee in basis points (1 = 0.01%, max 300) |

---

#### `set-bridge-paused`
```
(set-bridge-paused (paused bool)) → (response bool uint)
```
Pauses or resumes swap and bridge lock operations. Restricted to `CONTRACT-OWNER`.

| Parameter | Type | Description |
|---|---|---|
| `paused` | `bool` | `true` to pause, `false` to resume |

---

#### `claim-protocol-fees`
```
(claim-protocol-fees (sbtc-token <sip-010-trait>) (paired-token <sip-010-trait>)) → (response { sbtc: uint, token: uint } uint)
```
Transfers all accumulated protocol fees in both tokens to the treasury address. Resets accumulators to zero. Restricted to `CONTRACT-OWNER`.

| Parameter | Type | Description |
|---|---|---|
| `sbtc-token` | `<sip-010-trait>` | sBTC token contract |
| `paired-token` | `<sip-010-trait>` | Paired SIP-010 token contract |

---

#### `emergency-drain`
```
(emergency-drain (sbtc-token <sip-010-trait>) (paired-token <sip-010-trait>) (destination principal)) → (response { drained-sbtc: uint, drained-token: uint } uint)
```
Transfers all pool reserves to a specified destination. Only callable by `CONTRACT-OWNER` when the bridge is paused.

| Parameter | Type | Description |
|---|---|---|
| `sbtc-token` | `<sip-010-trait>` | sBTC token contract |
| `paired-token` | `<sip-010-trait>` | Paired SIP-010 token contract |
| `destination` | `principal` | Address to receive drained funds |

---

### Taproot Script Registry

#### `register-script`
```
(register-script (script-hash (buff 32)) (script-body (buff 520)) (leaf-version uint)) → (response (buff 32) uint)
```
Registers a new Taproot script leaf identified by its TapLeaf hash. The caller computes the tagged hash off-chain using `tagged_hash("TapLeaf", version || compact_size(len(script)) || script)` and passes it as `script-hash`. Pool must be initialized. Each hash must be unique.

| Parameter | Type | Description |
|---|---|---|
| `script-hash` | `(buff 32)` | 32-byte TapLeaf tagged hash (computed off-chain) |
| `script-body` | `(buff 520)` | Raw script bytes (max 520 bytes per Bitcoin limit) |
| `leaf-version` | `uint` | Leaf version: `192` (standard) or `194` (alternative) |

---

#### `deactivate-script`
```
(deactivate-script (script-hash (buff 32))) → (response bool uint)
```
Marks a registered script as inactive, preventing it from being referenced in new bridge locks. Only callable by the script owner.

| Parameter | Type | Description |
|---|---|---|
| `script-hash` | `(buff 32)` | Hash of the script to deactivate |

---

#### `reactivate-script`
```
(reactivate-script (script-hash (buff 32))) → (response bool uint)
```
Restores a previously deactivated script to active status. Only callable by the script owner.

| Parameter | Type | Description |
|---|---|---|
| `script-hash` | `(buff 32)` | Hash of the script to reactivate |

---

### Liquidity Provision

#### `add-liquidity`
```
(add-liquidity (sbtc-token <sip-010-trait>) (paired-token <sip-010-trait>) (amount-sbtc uint) (amount-token uint) (min-lp-out uint)) → (response uint uint)
```
Deposits both tokens into the pool and mints LP tokens to the caller. On the first deposit, LP tokens equal the geometric mean of the two amounts minus `MIN-LIQUIDITY` (permanently locked). Subsequent deposits mint LP tokens proportional to the smaller of the two ratio contributions. Callers must approve token transfers to the contract before calling.

| Parameter | Type | Description |
|---|---|---|
| `sbtc-token` | `<sip-010-trait>` | sBTC token contract |
| `paired-token` | `<sip-010-trait>` | Paired SIP-010 token contract |
| `amount-sbtc` | `uint` | Amount of sBTC to deposit |
| `amount-token` | `uint` | Amount of paired token to deposit |
| `min-lp-out` | `uint` | Minimum LP tokens to receive (slippage guard) |

---

#### `remove-liquidity`
```
(remove-liquidity (sbtc-token <sip-010-trait>) (paired-token <sip-010-trait>) (lp-amount uint) (min-sbtc-out uint) (min-token-out uint)) → (response { sbtc: uint, token: uint } uint)
```
Burns LP tokens and returns the caller's proportional share of both pool reserves.

| Parameter | Type | Description |
|---|---|---|
| `sbtc-token` | `<sip-010-trait>` | sBTC token contract |
| `paired-token` | `<sip-010-trait>` | Paired SIP-010 token contract |
| `lp-amount` | `uint` | Number of LP tokens to burn |
| `min-sbtc-out` | `uint` | Minimum sBTC to receive (slippage guard) |
| `min-token-out` | `uint` | Minimum paired tokens to receive (slippage guard) |

---

### AMM Swaps

#### `swap-sbtc-to-token`
```
(swap-sbtc-to-token (sbtc-token <sip-010-trait>) (paired-token <sip-010-trait>) (amount-in uint) (min-out uint)) → (response uint uint)
```
Swaps sBTC for the paired token using the constant-product formula. Applies the current swap fee; the LP portion accrues in the sBTC reserve and the protocol portion is held separately. Reverts if the bridge is paused.

| Parameter | Type | Description |
|---|---|---|
| `sbtc-token` | `<sip-010-trait>` | sBTC token contract |
| `paired-token` | `<sip-010-trait>` | Paired SIP-010 token contract |
| `amount-in` | `uint` | Amount of sBTC to swap |
| `min-out` | `uint` | Minimum paired tokens to receive (slippage guard) |

---

#### `swap-token-to-sbtc`
```
(swap-token-to-sbtc (sbtc-token <sip-010-trait>) (paired-token <sip-010-trait>) (amount-in uint) (min-out uint)) → (response uint uint)
```
Swaps the paired token for sBTC using the constant-product formula. Applies the current swap fee; the LP portion accrues in the paired token reserve and the protocol portion is held separately. Reverts if the bridge is paused.

| Parameter | Type | Description |
|---|---|---|
| `sbtc-token` | `<sip-010-trait>` | sBTC token contract |
| `paired-token` | `<sip-010-trait>` | Paired SIP-010 token contract |
| `amount-in` | `uint` | Amount of paired token to swap |
| `min-out` | `uint` | Minimum sBTC to receive (slippage guard) |

---

### HTLC Bridge Locks

#### `open-bridge-lock`
```
(open-bridge-lock (sbtc-token <sip-010-trait>) (amount-sbtc uint) (recipient principal) (script-hash (buff 32)) (preimage-hash (buff 32)) (direction (string-ascii 4))) → (response uint uint)
```
Opens a new HTLC bridge lock tied to a registered Taproot script. For direction `"in"`, the caller deposits sBTC into escrow. For direction `"out"`, the pool escrows sBTC from its reserves. The lock expires after `LOCK-EXPIRY-BLOCKS` (144 blocks, approximately 24 hours).

| Parameter | Type | Description |
|---|---|---|
| `sbtc-token` | `<sip-010-trait>` | sBTC token contract |
| `amount-sbtc` | `uint` | Amount of sBTC to lock |
| `recipient` | `principal` | Address to receive sBTC on successful claim |
| `script-hash` | `(buff 32)` | Hash of an active registered Taproot script |
| `preimage-hash` | `(buff 32)` | SHA-256 hash of the secret preimage |
| `direction` | `(string-ascii 4)` | `"in"` (BTC to sBTC) or `"out"` (sBTC to BTC) |

Returns the `lock-id` assigned to the new lock.

---

#### `claim-bridge-lock`
```
(claim-bridge-lock (sbtc-token <sip-010-trait>) (lock-id uint) (preimage (buff 32))) → (response uint uint)
```
Claims an active, unexpired bridge lock by revealing the secret preimage. Verifies `sha256(preimage) == preimage-hash` stored in the lock. On success, transfers the escrowed sBTC to the `recipient`.

| Parameter | Type | Description |
|---|---|---|
| `sbtc-token` | `<sip-010-trait>` | sBTC token contract |
| `lock-id` | `uint` | ID of the lock to claim |
| `preimage` | `(buff 32)` | Secret preimage whose SHA-256 matches `preimage-hash` |

---

#### `refund-bridge-lock`
```
(refund-bridge-lock (sbtc-token <sip-010-trait>) (lock-id uint)) → (response uint uint)
```
Refunds an expired, unclaimed bridge lock. Only callable by the original `initiator` after the `expiry-block` has passed. Returns escrowed sBTC to the initiator.

| Parameter | Type | Description |
|---|---|---|
| `sbtc-token` | `<sip-010-trait>` | sBTC token contract |
| `lock-id` | `uint` | ID of the expired lock to refund |

---

### LP Token Allowances

#### `approve-lp`
```
(approve-lp (spender principal) (amount uint)) → (response bool uint)
```
Authorizes a spender to transfer up to `amount` of the caller's LP tokens via `transfer-lp`.

| Parameter | Type | Description |
|---|---|---|
| `spender` | `principal` | Address being authorized |
| `amount` | `uint` | Maximum LP tokens the spender may transfer |

---

#### `transfer-lp`
```
(transfer-lp (amount uint) (sender principal) (recipient principal)) → (response bool uint)
```
Transfers LP tokens from `sender` to `recipient`. If `tx-sender` differs from `sender`, the call consumes the corresponding allowance set via `approve-lp`.

| Parameter | Type | Description |
|---|---|---|
| `amount` | `uint` | Number of LP tokens to transfer |
| `sender` | `principal` | Address to transfer from |
| `recipient` | `principal` | Address to transfer to |

---

### Read-Only Functions

| Function | Returns | Description |
|---|---|---|
| `get-pool-state` | `{ initialized, paused, reserve-sbtc, reserve-token, lp-supply, swap-fee-bps, treasury }` | Full pool state snapshot |
| `get-reserves` | `{ reserve-sbtc, reserve-token }` | Current reserve amounts |
| `get-lp-balance (account)` | `uint` | LP token balance of an account |
| `get-lp-share (account)` | `uint` | LP share in basis points (0–10000) |
| `get-spot-price` | `uint` | Spot price of sBTC per paired token, scaled by 1e8 |
| `quote-swap (amount-in, sbtc-to-token)` | `(response uint uint)` | Expected output for a swap after fees |
| `quote-remove-liquidity (lp-amount)` | `{ sbtc, token }` | Expected token amounts for burning LP tokens |
| `get-price-cumulatives` | `{ cumulative-sbtc, cumulative-token, last-block }` | TWAP accumulator snapshot |
| `get-taproot-internal-key` | `(buff 32)` | Committed Taproot x-only internal key |
| `get-script (script-hash)` | `(optional { owner, script-body, leaf-version, registered-at, active })` | Script registry entry |
| `get-lock (lock-id)` | `(optional { ... })` | Bridge lock state |

---

## Installation

### Prerequisites

- [Clarinet](https://github.com/hirosystems/clarinet) v2.x or later
- [Node.js](https://nodejs.org/) v18 or later (for off-chain tooling)
- [Stacks CLI](https://github.com/hirosystems/stacks.js) (optional, for deployment)

### Setup

```bash
# Clone the repository
git clone https://github.com/your-org/taproot-pool
cd taproot-pool

# Install Clarinet (macOS / Linux via Homebrew)
brew install clarinet

# Verify installation
clarinet --version
```

### Project Structure

```
taproot-pool/
├── Clarinet.toml
├── contracts/
│   └── taproot-pool.clar
├── tests/
│   └── taproot-pool.test.ts
└── settings/
    ├── Devnet.toml
    ├── Testnet.toml
    └── Mainnet.toml
```

### Clarinet.toml Configuration

```toml
[project]
name = "taproot-pool"
authors = []

[contracts.taproot-pool]
path = "contracts/taproot-pool.clar"
clarity_version = 3
epoch = "3.0"
```

### Check and Test

```bash
# Syntax check
clarinet check

# Run tests
clarinet test

# Interactive console
clarinet console
```

---

## Deployment

### Devnet (local)

```bash
# Start a local Stacks devnet
clarinet devnet start

# In a separate terminal, deploy contracts
clarinet deployments apply --devnet
```

### Testnet

1. Fund your deployer address with testnet STX from the [Stacks faucet](https://explorer.hiro.so/sandbox/faucet?chain=testnet).
2. Configure `settings/Testnet.toml` with your deployer key.
3. Generate and apply the deployment plan:

```bash
clarinet deployments generate --testnet --manual
clarinet deployments apply --testnet
```

### Mainnet

1. Ensure your deployer wallet holds sufficient STX for transaction fees.
2. Review all constants, especially `CONTRACT-OWNER`, `DEFAULT-SWAP-FEE`, and `PROTOCOL-FEE-SHARE`, before deployment.
3. Generate and apply the deployment plan:

```bash
clarinet deployments generate --mainnet --manual
# Review the generated plan in deployments/
clarinet deployments apply --mainnet
```

### Post-Deployment Initialization

After deployment, the contract owner must call `initialize` with the 32-byte Taproot x-only internal key before the pool can accept liquidity or swaps.

Using the Stacks CLI:

```bash
stx call_contract \
  --contract_address <DEPLOYER_ADDRESS>.taproot-pool \
  --function_name initialize \
  --args '0x<32-BYTE-HEX-INTERNAL-KEY>' \
  --network mainnet \
  --private_key <OWNER_PRIVATE_KEY>
```

Using `clarinet console` on devnet:

```clarity
(contract-call? .taproot-pool initialize 0x<32-BYTE-HEX-INTERNAL-KEY>)
```

### Bridge Operational Checklist

1. Deploy the contract and call `initialize` with the Taproot internal key.
2. Call `set-treasury` to configure the protocol fee recipient.
3. Register Taproot script leaves via `register-script` for each supported bridge script template.
4. Seed initial liquidity via `add-liquidity` to establish the price curve.
5. Verify `get-pool-state` reflects the expected state before enabling public access.

---

## Security Considerations

- **Slippage parameters** — Always set non-zero `min-out` and `min-lp-out` values in production to prevent sandwich attacks.
- **Script hash integrity** — TapLeaf hashes must be computed correctly off-chain. An incorrect hash will permanently orphan the stored script body.
- **Lock expiry** — The 144-block (~24 hour) HTLC window is fixed at the contract level. Ensure bridge relayer infrastructure can confirm and claim locks within this window.
- **Emergency drain** — The `emergency-drain` function transfers all reserves to an arbitrary address. This requires the bridge to be paused, but represents a centralization risk if the owner key is compromised. Consider using a multisig principal as `CONTRACT-OWNER`.
- **MIN-LIQUIDITY burn** — The 1000-unit minimum liquidity burned on first deposit is permanently locked. This is intentional and protects against LP share price manipulation.

---

## License

MIT