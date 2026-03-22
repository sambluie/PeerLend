# PeerLend

A trustless peer-to-peer lending escrow protocol built on the Stacks blockchain. PeerLend enables borrowers to request STX loans by locking collateral on-chain, while lenders earn interest in a fully non-custodial environment. Repayment scheduling, grace periods, and automatic liquidation triggers are enforced entirely by the smart contract — no intermediary required.

---

## Table of Contents

- [Overview](#overview)
- [Features](#features)
- [Protocol Design](#protocol-design)
  - [Loan Lifecycle](#loan-lifecycle)
  - [Collateral Model](#collateral-model)
  - [Interest Calculation](#interest-calculation)
  - [Protocol Fees](#protocol-fees)
- [Contract Functions](#contract-functions)
  - [Public Functions](#public-functions)
  - [Admin Functions](#admin-functions)
  - [Read-Only Functions](#read-only-functions)
- [Error Codes](#error-codes)
- [Protocol Constants](#protocol-constants)
- [Installation](#installation)
- [Running Tests](#running-tests)
- [Deployment](#deployment)
- [Security Considerations](#security-considerations)
- [License](#license)

---

## Overview

PeerLend removes the trust requirement from personal lending by acting as a neutral escrow between borrowers and lenders. A borrower creates a loan request, deposits STX collateral exceeding 120% of the requested principal, and publishes their desired terms (amount, interest rate, duration). Any willing lender can fund the request, immediately disbursing the principal to the borrower. If the borrower repays in full before the deadline, their collateral is returned. If they default, the lender may seize the collateral after a one-day grace period.

All logic — custody, disbursement, repayment routing, fee deduction, and liquidation — executes on-chain with no admin intervention required.

---

## Features

- **Trustless collateral custody** — Borrower collateral is locked in the contract at the time of loan creation and released only on repayment or default.
- **Permissionless loan funding** — Any Stacks principal can fund an open loan request; the lender does not need to be pre-approved.
- **Automatic principal disbursement** — Upon funding, the principal is forwarded directly to the borrower in the same transaction.
- **Simple interest scheduling** — Repayment amounts are computed using a transparent, pro-rated simple interest formula based on block duration.
- **Grace-period-aware liquidation** — A mandatory one-day grace period (144 blocks) separates a missed due date from an eligible liquidation, giving borrowers a final window to repay.
- **Permissionless default marking** — Any caller may invoke `mark-defaulted` once the grace period expires, preventing lender censorship of the liquidation process.
- **Protocol fee extraction** — A configurable fee (default 1%, max 5%) is deducted from interest earned on repayment and from collateral seized on liquidation.
- **Emergency pause** — The contract owner can pause all state-modifying operations in the event of an emergency.
- **Loan history indexes** — On-chain indexes track all loan IDs per borrower and per lender for easy off-chain querying.
- **Preview utility** — A read-only preview function lets users simulate repayment and collateral requirements before submitting a transaction.

---

## Protocol Design

### Loan Lifecycle

A loan passes through the following states:

```
PENDING (0) --> ACTIVE (1) --> REPAID (2)
                    |
                    +--> DEFAULTED (3) --> LIQUIDATED (4)

PENDING (0) --> CANCELLED (5)
```

| Status | Value | Description |
|---|---|---|
| PENDING | 0 | Created by borrower, awaiting lender funding |
| ACTIVE | 1 | Funded by lender; repayment clock is running |
| REPAID | 2 | Borrower repaid in full; collateral returned |
| DEFAULTED | 3 | Grace period expired; awaiting lender liquidation |
| LIQUIDATED | 4 | Lender seized collateral as compensation |
| CANCELLED | 5 | Borrower cancelled before funding; collateral returned |

### Collateral Model

Every loan requires the borrower to lock a minimum collateral equal to **120%** of the requested principal (the `MIN-COLLATERAL-RATIO` of 12000 basis points). All values are denominated in microSTX (1 STX = 1,000,000 microSTX).

```
min_collateral = principal * 12000 / 10000
               = principal * 1.20
```

Collateral is held by the contract for the full term of the loan and released only upon a successful repayment. On default and liquidation, it is transferred to the lender minus the protocol fee.

### Interest Calculation

PeerLend uses **simple interest** prorated over the loan duration in blocks. The assumed block rate is 6 blocks per hour (144 per day, 52,560 per year).

```
interest = (principal * rate_bp * duration_blocks) / (10000 * 52560)

repayment = principal + interest
```

Example: A 1,000 STX loan at 10% annual interest (1000 basis points) for 5,256 blocks (~36.5 days):

```
interest  = (1,000,000,000 * 1000 * 5256) / (10000 * 52560)
          = 10,000,000 microSTX = 10 STX

repayment = 1,010 STX
```

### Protocol Fees

The protocol charges a fee on interest earned (during repayment) and on collateral seized (during liquidation). The fee is expressed in basis points, defaults to **100 bp (1%)**, and is capped at **500 bp (5%)**.

- **On repayment:** `fee = (repayment - principal) * fee_rate / 10000`
- **On liquidation:** `fee = collateral_amount * fee_rate / 10000`

Fees accumulate in the `accumulated-fees` variable and are withdrawn by the owner or fee recipient via `withdraw-protocol-fees`.

---

## Contract Functions

### Public Functions

---

#### `create-loan-request`

Borrower initiates a loan request. The minimum required collateral is computed and transferred from the caller into the contract. The loan is recorded in PENDING state and assigned a unique loan ID.

| Parameter | Type | Description |
|---|---|---|
| `principal-amount` | `uint` | Amount of STX requested, in microSTX |
| `interest-rate-bp` | `uint` | Annual interest rate in basis points (e.g., `1000` = 10%) |
| `duration-blocks` | `uint` | Loan term length in Stacks blocks (min: 144, max: 52,560) |

**Returns:** `(ok uint)` — the assigned loan ID on success.

**Validations:**
- Contract must not be paused.
- `principal-amount` must be greater than zero.
- `interest-rate-bp` must not exceed 5000 (50% annual).
- `duration-blocks` must be between 144 and 52,560 inclusive.
- Borrower must have sufficient STX balance to cover the minimum collateral transfer.

---

#### `fund-loan`

Lender funds a PENDING loan. The lender sends the exact principal amount to the contract, which immediately forwards it to the borrower. The loan transitions to ACTIVE and the repayment due block is recorded.

| Parameter | Type | Description |
|---|---|---|
| `loan-id` | `uint` | ID of the PENDING loan to fund |

**Returns:** `(ok true)` on success.

**Validations:**
- Contract must not be paused.
- Loan must exist and be in PENDING status.
- Caller must not be the borrower (self-funding is prohibited).
- Lender must have sufficient STX balance for the principal transfer.

---

#### `repay-loan`

Borrower repays the full outstanding amount (principal + interest). The lender receives repayment proceeds minus the protocol fee. The borrower's collateral is returned in full. The loan is marked REPAID.

| Parameter | Type | Description |
|---|---|---|
| `loan-id` | `uint` | ID of the ACTIVE loan to repay |

**Returns:** `(ok true)` on success.

**Validations:**
- Contract must not be paused.
- Loan must be in ACTIVE status.
- Caller must be the borrower on record.
- Borrower must have sufficient STX balance for the full repayment amount.

**Fund flow on repayment:**
1. Borrower sends `repayment-amount` to the contract.
2. Contract sends `repayment-amount - protocol_fee` to the lender.
3. Contract accumulates the `protocol_fee`.
4. Contract returns `collateral-amount` to the borrower.

---

#### `mark-defaulted`

Transitions an overdue ACTIVE loan to DEFAULTED status. Callable by any principal once the block height has passed `due-at-block + GRACE-PERIOD-BLOCKS` (144 blocks after the due date). This function is intentionally permissionless and is not affected by the contract pause state.

| Parameter | Type | Description |
|---|---|---|
| `loan-id` | `uint` | ID of the overdue ACTIVE loan |

**Returns:** `(ok true)` on success.

**Validations:**
- Loan must be in ACTIVE status.
- Current block height must be greater than or equal to `due-at-block + 144`.

---

#### `liquidate-collateral`

Lender seizes the collateral from a DEFAULTED loan as compensation for the unpaid principal. A protocol fee is deducted from the collateral before transfer. The loan is marked LIQUIDATED.

| Parameter | Type | Description |
|---|---|---|
| `loan-id` | `uint` | ID of the DEFAULTED loan to liquidate |

**Returns:** `(ok true)` on success.

**Validations:**
- Loan must be in DEFAULTED status.
- Caller must be the lender on record for this loan.

**Fund flow on liquidation:**
1. Contract sends `collateral-amount - protocol_fee` to the lender.
2. Contract accumulates the `protocol_fee`.

---

#### `cancel-loan-request`

Borrower cancels their own PENDING loan request before any lender has funded it. The full collateral is returned with no fees. The loan is marked CANCELLED.

| Parameter | Type | Description |
|---|---|---|
| `loan-id` | `uint` | ID of the PENDING loan to cancel |

**Returns:** `(ok true)` on success.

**Validations:**
- Caller must be the borrower on record.
- Loan must be in PENDING status.

---

### Admin Functions

All admin functions require `tx-sender` to equal `CONTRACT-OWNER` unless otherwise noted.

---

#### `set-protocol-fee-rate`

Updates the protocol fee rate applied to interest income and collateral seizures.

| Parameter | Type | Description |
|---|---|---|
| `new-rate` | `uint` | New fee rate in basis points (max: 500) |

**Returns:** `(ok true)` on success.

---

#### `set-fee-recipient`

Redirects accumulated protocol fee withdrawals to a new principal address.

| Parameter | Type | Description |
|---|---|---|
| `new-recipient` | `principal` | The new fee recipient address |

**Returns:** `(ok true)` on success.

---

#### `withdraw-protocol-fees`

Transfers all accumulated protocol fees to the current `fee-recipient`. Callable by either `CONTRACT-OWNER` or the designated `fee-recipient`. The accumulated balance is zeroed before the transfer to prevent reentrancy.

**Returns:** `(ok uint)` — the amount of fees withdrawn in microSTX.

---

#### `set-paused`

Enables or disables the contract-wide pause gate. When paused, `create-loan-request`, `fund-loan`, `repay-loan`, `cancel-loan-request`, and `liquidate-collateral` will all return `ERR-PAUSED`. The `mark-defaulted` function is unaffected by the pause state by design.

| Parameter | Type | Description |
|---|---|---|
| `paused` | `bool` | `true` to pause; `false` to unpause |

**Returns:** `(ok true)` on success.

---

### Read-Only Functions

---

#### `get-loan`

Returns the full loan record for a given loan ID, or `none` if it does not exist.

| Parameter | Type | Description |
|---|---|---|
| `loan-id` | `uint` | Loan ID to look up |

**Returns:** `(optional { borrower, lender, principal-amount, collateral-amount, interest-rate-bp, duration-blocks, repayment-amount, funded-at-block, due-at-block, status, created-at-block, collateral-ratio })`

---

#### `get-loan-status`

Returns only the status code for a loan, or `none` if the loan does not exist.

| Parameter | Type | Description |
|---|---|---|
| `loan-id` | `uint` | Loan ID to look up |

**Returns:** `(optional uint)`

---

#### `get-borrower-loans`

Returns the list of all loan IDs created by a given borrower principal (up to 50 entries).

| Parameter | Type | Description |
|---|---|---|
| `borrower` | `principal` | Borrower address |

**Returns:** `{ loan-ids: (list 50 uint) }`

---

#### `get-lender-loans`

Returns the list of all loan IDs funded by a given lender principal (up to 50 entries).

| Parameter | Type | Description |
|---|---|---|
| `lender` | `principal` | Lender address |

**Returns:** `{ loan-ids: (list 50 uint) }`

---

#### `is-loan-defaultable`

Returns `true` if the loan is ACTIVE and the current block height has surpassed the grace period deadline.

| Parameter | Type | Description |
|---|---|---|
| `loan-id` | `uint` | Loan ID to check |

**Returns:** `bool`

---

#### `blocks-until-due`

Returns the number of blocks remaining until repayment is due. Returns `none` if the loan is not ACTIVE or if the due block has already passed.

| Parameter | Type | Description |
|---|---|---|
| `loan-id` | `uint` | Loan ID to check |

**Returns:** `(optional uint)`

---

#### `preview-repayment`

Computes the expected repayment amount and minimum collateral requirement for a set of hypothetical loan parameters without creating any state change. Useful for building frontend quoting flows.

| Parameter | Type | Description |
|---|---|---|
| `principal-amount` | `uint` | Hypothetical principal in microSTX |
| `interest-rate-bp` | `uint` | Hypothetical annual rate in basis points |
| `duration-blocks` | `uint` | Hypothetical term in blocks |

**Returns:**
```
{
  principal:        uint,
  interest-rate-bp: uint,
  duration-blocks:  uint,
  repayment-amount: uint,
  min-collateral:   uint,
  collateral-ratio: uint
}
```

---

#### `get-protocol-stats`

Returns aggregate protocol-level statistics.

**Returns:**
```
{
  total-loans-created: uint,
  total-volume-stx:    uint,
  accumulated-fees:    uint,
  protocol-fee-rate:   uint,
  fee-recipient:       principal,
  is-paused:           bool,
  next-loan-id:        uint
}
```

---

#### `get-min-collateral`

Returns the minimum collateral amount required for a given principal.

| Parameter | Type | Description |
|---|---|---|
| `principal-amount` | `uint` | Principal in microSTX |

**Returns:** `uint`

---

#### `get-constants`

Returns all immutable protocol configuration values.

**Returns:**
```
{
  min-collateral-ratio: uint,   ;; 12000 (120%)
  max-interest-rate:    uint,   ;; 5000  (50%)
  max-loan-duration:    uint,   ;; 52560 blocks (~1 year)
  min-loan-duration:    uint,   ;; 144 blocks   (~1 day)
  grace-period-blocks:  uint,   ;; 144 blocks   (~1 day)
  max-fee-rate:         uint,   ;; 500   (5%)
  basis-points:         uint    ;; 10000
}
```

---

## Error Codes

| Constant | Code | Trigger Condition |
|---|---|---|
| `ERR-NOT-AUTHORIZED` | u100 | Caller does not have permission for the action |
| `ERR-LOAN-NOT-FOUND` | u101 | No loan exists with the given ID |
| `ERR-INVALID-AMOUNT` | u102 | Amount is zero or otherwise invalid |
| `ERR-INVALID-DURATION` | u103 | Duration is outside the allowed block range |
| `ERR-INVALID-RATE` | u104 | Interest rate exceeds the maximum allowed |
| `ERR-LOAN-ALREADY-EXISTS` | u105 | Reserved; loan ID conflict |
| `ERR-LOAN-NOT-PENDING` | u106 | Operation requires PENDING status |
| `ERR-LOAN-NOT-ACTIVE` | u107 | Operation requires ACTIVE status |
| `ERR-INSUFFICIENT-COLLATERAL` | u108 | Collateral below minimum threshold |
| `ERR-TRANSFER-FAILED` | u109 | STX transfer returned an error |
| `ERR-LOAN-NOT-DUE` | u110 | Grace period has not yet expired |
| `ERR-LOAN-NOT-DEFAULTED` | u111 | Operation requires DEFAULTED status |
| `ERR-ALREADY-REPAID` | u112 | Loan has already been fully repaid |
| `ERR-LOAN-EXPIRED` | u113 | Loan term has expired |
| `ERR-WRONG-REPAYMENT-AMOUNT` | u114 | Repayment amount does not match expected value |
| `ERR-PAUSED` | u115 | Contract is currently paused |
| `ERR-INVALID-COLLATERAL-RATIO` | u116 | Collateral ratio is below minimum |
| `ERR-ZERO-ADDRESS` | u117 | Principal resolves to a zero address |
| `ERR-INVALID-FEE` | u118 | Proposed fee rate exceeds maximum |

---

## Protocol Constants

| Constant | Value | Meaning |
|---|---|---|
| `BASIS-POINTS` | 10000 | Denominator for percentage calculations |
| `MIN-COLLATERAL-RATIO` | 12000 | 120% minimum collateral-to-principal ratio |
| `MAX-INTEREST-RATE` | 5000 | 50% maximum annual interest rate |
| `MAX-LOAN-DURATION` | 52560 | ~1 year in blocks (6 blocks/hr) |
| `MIN-LOAN-DURATION` | 144 | ~1 day in blocks |
| `GRACE-PERIOD-BLOCKS` | 144 | ~1 day grace period before liquidation is permitted |
| `MAX-FEE-RATE` | 500 | 5% maximum protocol fee |

---

## Installation

### Prerequisites

- [Clarinet](https://github.com/hirosystems/clarinet) v2.0 or later
- [Node.js](https://nodejs.org/) v18 or later (for TypeScript tests)
- A Stacks wallet with testnet STX for deployment (available from the [Stacks testnet faucet](https://explorer.hiro.so/sandbox/faucet?chain=testnet))

### Clone and Set Up

```bash
git clone https://github.com/your-org/peerlend.git
cd peerlend
clarinet integrate
```

### Project Structure

```
peerlend/
├── contracts/
│   └── peerlend.clar          # Main contract
├── tests/
│   └── peerlend.test.ts       # Clarinet unit tests
├── Clarinet.toml              # Project manifest
└── settings/
    ├── Devnet.toml
    └── Testnet.toml
```

### Clarinet.toml

Ensure your manifest references the contract correctly:

```toml
[project]
name = "peerlend"

[contracts.peerlend]
path = "contracts/peerlend.clar"
clarity_version = 3
epoch = "3.0"
```

---

## Running Tests

Clarinet ships with a built-in test runner backed by Deno. Unit tests should cover all state transitions, error paths, fee calculations, and admin flows.

```bash
# Run all tests
clarinet test

# Run with code coverage report
clarinet test --coverage

# Run a specific test file
clarinet test tests/peerlend.test.ts
```

To interactively explore the contract in a local REPL with simulated principals:

```bash
clarinet console
```

Example REPL session:

```clarity
;; Preview repayment for a 500 STX loan at 10% for 30 days
(contract-call? .peerlend preview-repayment u500000000 u1000 u4320)

;; Create a loan request (as wallet_1)
::set_tx_sender wallet_1
(contract-call? .peerlend create-loan-request u500000000 u1000 u4320)

;; Fund the loan (as wallet_2)
::set_tx_sender wallet_2
(contract-call? .peerlend fund-loan u1)
```

---

## Deployment

### Testnet Deployment

1. Add your deployment key to the Clarinet settings:

```toml
# settings/Testnet.toml
[network]
name = "testnet"

[accounts.deployer]
mnemonic = "your 24-word mnemonic here"
```

2. Deploy using the Clarinet CLI:

```bash
clarinet deployments apply --testnet
```

3. Confirm the contract is visible on the Stacks testnet explorer:

```
https://explorer.hiro.so/txid/<deploy-tx-id>?chain=testnet
```

### Mainnet Deployment

1. Update `settings/Mainnet.toml` with your mainnet deployer mnemonic.

2. Generate the deployment plan and review it before broadcasting:

```bash
clarinet deployments generate --mainnet
clarinet deployments apply --mainnet
```

3. After deployment, verify the contract owner address is correct by calling:

```bash
clarinet call --network mainnet .peerlend get-protocol-stats
```

4. Optionally set a dedicated fee recipient address:

```bash
clarinet call --network mainnet .peerlend set-fee-recipient \
  --args "SP1ABCDEF..."
```

### Post-Deployment Checklist

- [ ] Confirm `CONTRACT-OWNER` resolves to the intended deployer address.
- [ ] Verify the default `protocol-fee-rate` is set to the expected value (100 bp = 1%).
- [ ] Confirm `is-paused` is `false`.
- [ ] Run `get-constants` to validate all protocol constants are as expected.
- [ ] Test a full loan lifecycle on testnet before mainnet launch.

---

## Security Considerations

**Collateral overcollateralization.** The 120% minimum collateral ratio provides a buffer against moderate price volatility; however, PeerLend does not use an external price oracle. All values are denominated in STX, so the collateral ratio is a fixed nominal ratio rather than a market-value ratio. Users should factor price risk into their lending decisions independently.

**Reentrancy.** The `withdraw-protocol-fees` function zeroes the `accumulated-fees` variable before executing the STX transfer, preventing reentrancy via re-entrant calls that observe a non-zero fee balance.

**Permissionless default marking.** `mark-defaulted` can be called by any principal, including the lender. This is intentional: it ensures lenders cannot be blocked from the liquidation path by an uncooperative third party. The tradeoff is that borrowers have no ability to prevent the status transition once the grace period lapses.

**Self-funding prevention.** The `fund-loan` function explicitly rejects calls where `tx-sender` equals the borrower. This prevents a single party from creating and funding their own loan to farm protocol index entries.

**Loan history limits.** The `borrower-loans` and `lender-loans` indexes are capped at 50 entries per principal. Principals exceeding this limit will encounter a runtime panic in `as-max-len?`. Production deployments interacting with high-volume addresses should account for this bound in their frontend design.

**Emergency pause.** The pause mechanism covers all user-facing write operations but explicitly exempts `mark-defaulted`. This ensures that even during a pause, the liquidation timeline continues to progress and lenders are not indefinitely locked out of their remedies.

**No upgradability.** The contract has no upgrade mechanism. Any bug fixes or parameter changes require redeployment of a new contract version. Users should verify the deployed contract hash matches the audited source before interacting.

---

## License

MIT License. See [LICENSE](LICENSE) for full terms.