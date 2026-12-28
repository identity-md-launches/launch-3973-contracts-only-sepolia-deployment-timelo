# TimeLockMerkleDropH01 (TLMD01)

Hour 01 of 24 of the Secret Santa (#simsanta) hourly Time-Lock Merkle Drop for cee.wtf:
"Hour 01 — The Opening Bell: B > A in Latin, and the First Door Opens".

One standalone Solidity 0.8.24 contract, `src/TimeLockMerkleDropH01.sol`. It is a non-token, time-locked
Merkle claim vault: during a fixed 24-hour window, anyone who presents a leaf that proves against the
baked-in Merkle root is recorded as the claimant of one index. A claim is a record and an event. It mints
nothing, pays nothing and costs nothing beyond gas.

- No token (`totalSupply()` is always 0), no fees, no pause, no proxy, no upgrade, no `delegatecall`,
  no `selfdestruct`.
- No constructor arguments. The constructor never reads `block.timestamp`, so it cannot revert because of
  when it is deployed.
- One privileged function, `sweepAfterExpiry`, usable only by the owner and only after the drop expired.

## Deployment parameters

All of them are compile-time constants. There is nothing to configure at or after deployment.

| Constant | Value | Meaning |
| --- | --- | --- |
| `DROP_HOUR` | `1` | Hour 01 of 24 |
| `UNLOCK_AT` | `1798653600` | 2026-12-30T18:00:00Z, first second a claim succeeds |
| `EXPIRES_AT` | `1798740000` | 2026-12-31T18:00:00Z, first second a claim fails and a sweep succeeds |
| window | `86400` s | `EXPIRES_AT - UNLOCK_AT`, exactly 24 hours |
| `MERKLE_ROOT` | `0xb63505643141017e44aaae2c90ac6a857adfed5f5f2f0fc8f10414237bb3cf96` | root every leaf must prove against |
| `OWNER` | `0x293a101C65A367263141E0F354f1c6fCD190CEf3` | the launch's owner, the only caller of `sweepAfterExpiry` |

| Launch fact | Value |
| --- | --- |
| Chain | Sepolia, chain id 11155111 |
| Launch kind | contracts only: no launch token, distributor or pool |
| Contract name | `TimeLockMerkleDropH01` (21 characters) |
| Constructor arguments | none |
| ETH sent at deployment | none (the constructor is not payable) |
| Compiler | solc 0.8.24, optimizer on, 200 runs, EVM version cancun, `bytecode_hash = "none"` |

## Interface

Views

- `symbol()` returns `"TLMD01"`; `name()` returns `"TimeLockMerkleDropH01"`; `totalSupply()` returns `0`.
- `DROP_HOUR()`, `UNLOCK_AT()`, `EXPIRES_AT()`, `MERKLE_ROOT()`, `OWNER()`, `owner()`.
- `isWindowOpen()` returns `block.timestamp >= UNLOCK_AT && block.timestamp < EXPIRES_AT`.
- `isClaimed(uint256 index)` reads the packed bitmap (word `index >> 8`, bit `index & 0xff`).
- `claimRecord(uint256 index)` returns `(address claimant, bytes32 leaf, uint64 claimedAt)`, all zero for an
  index that was not claimed.
- `verifyLeaf(bytes32 leaf, bytes32[] proof)` returns OpenZeppelin's
  `MerkleProof.verify(proof, MERKLE_ROOT, leaf)` (sorted-pair keccak256).

`claim(uint256 index, bytes32 leaf, bytes32[] proof)` checks, in this order:

1. `block.timestamp < UNLOCK_AT` reverts `NotYetUnlocked()`.
2. `block.timestamp >= EXPIRES_AT` reverts `DropExpired()`.
3. `index` already claimed reverts `AlreadyClaimed()`.
4. `MerkleProof.verify(proof, MERKLE_ROOT, leaf)` false reverts `InvalidProof()`.

It then sets the bit for `index`, stores `msg.sender`, `leaf` and `uint64(block.timestamp)`, and emits
`DropClaimed(uint8 indexed dropHour, uint256 indexed index, address indexed claimant, bytes32 leaf, uint64 claimedAt)`.
It makes no external call and moves no ETH.

`sweepAfterExpiry(address payable to)` sends the contract's whole native ETH balance to `to` and emits
`Swept(to, amount)`. It reverts `NotOwner()` for any caller but `OWNER`, `NotExpired()` while
`block.timestamp < EXPIRES_AT`, `InvalidRecipient()` when `to` is the zero address or the contract itself,
and `SweepFailed()` when the recipient refuses the ETH. It is protected by OpenZeppelin's `ReentrancyGuard`
and can be called again for ETH that arrives later.

`receive()` accepts native ETH at any time and emits `Funded(from, amount)`.

## Assumptions and decisions

These are the points where the brief left a choice or where two of its requirements had to be reconciled.

- **The owner is a constant.** The brief asks for zero constructor arguments and for a sweep "callable only
  by owner". The launch deploys through a factory, so `msg.sender` in the constructor is the factory and
  must not become the owner. The launch's owner, `0x293a101C65A367263141E0F354f1c6fCD190CEf3`, is therefore
  baked in as `OWNER`. It cannot be transferred or renounced, because the brief allows no admin power
  beyond the sweep. Redeploying for another owner means changing that one constant.
- **The contract accepts ETH.** The brief describes a sweep of "any optional native ETH balance", so a
  plain `receive()` is provided. ETH sent to the contract is not paid to claimants and cannot be refunded
  on chain: it stays until the owner sweeps it after `EXPIRES_AT`.
- **The leaf is stored with the claim.** `claimRecord` returns it, so the record keeps it (one extra slot).
- **Timestamps are `uint64`.** `UNLOCK_AT`, `EXPIRES_AT` and `claimedAt` are `uint64`; the ABI encoding is
  the same 32-byte word as `uint256`.
- **Additions that the brief does not name:** `name()`, `owner()`, `OWNER()`, the `Funded` and `Swept`
  events and the errors `NotOwner`, `NotExpired`, `InvalidRecipient` and `SweepFailed`. None of them adds a
  power.
- **Errors take no arguments**, so their selectors are the plain `NotYetUnlocked()`, `DropExpired()`,
  `AlreadyClaimed()` and `InvalidProof()`.
- **`block.timestamp`.** The boundaries are exact to the second in the contract. On chain a block's
  timestamp is set by its proposer within the protocol's rules, so "the first second" means the first block
  whose timestamp is at or after the boundary.

## Security notes

Read these before building anything that consumes claim records.

1. **The leaf is supplied by the caller and is not bound on chain to `index` or to `msg.sender`.** This is
   the interface the brief specifies, and the contract cannot do better without knowing how the leaves
   behind `MERKLE_ROOT` were built, which the brief does not state. The consequences:
   - A valid `(leaf, proof)` pair can be recorded under any free index, and under several indexes.
   - A pending claim is visible in the mempool; anyone can copy its leaf and proof and send them first,
     under the same index or another one.
   - `MerkleProof.verify` accepts the root itself with an empty proof (`verifyLeaf(MERKLE_ROOT, [])` is
     true) and any inner node of the tree with the rest of its path. Inner nodes become public as soon as
     one proof is published. So from `UNLOCK_AT` anyone can occupy an index without knowing a real leaf.
   - Nothing of value moves on a claim, so the effect is limited to the claim records: an index can be
     taken by someone the tree did not intend, and a real claimant then has to use another free index.

   What this means in practice: **treat a record as genuine only after checking its `leaf` off chain.**
   `DropClaimed` and `claimRecord` both carry the leaf for that purpose. A reader should accept a record
   only if its leaf is one of the published leaves, and, where the leaf preimage commits to an index or an
   account, only if those match the record's `index` and `claimant`. Records whose leaf is the root or an
   inner node are not claims by a listed participant. If rewards are handed out off chain, key them on the
   leaf, not on the index, and count each leaf once.

   The tests named `test_documented_*` pin this behaviour down so that it is not mistaken for an accident.
   If the requester wants it closed on chain, the fix is to compute the leaf in `claim` from `index` and
   `msg.sender` with the same encoding the tree used; that needs the encoding and a new brief.
2. **Owner key.** `OWNER` is fixed. If its key is lost, ETH in the contract can never be swept. If it is
   compromised, the attacker can sweep after expiry. Nothing else depends on the owner: claims do not.
3. **Sweep recipient.** The owner chooses `to` on every call. A recipient that reverts makes that call
   revert with `SweepFailed()`; the balance stays and the owner can sweep to another address.
4. **Forced ETH.** ETH can reach any contract without calling `receive()` (for example as a block reward
   recipient). Such ETH is swept like any other.
5. **No audit.** Passing tests are not a security review. See "Open items".

## Operational responsibilities

There is no "after launch" configuration: no setter exists and nothing has to be set.

The owner (`0x293a101C65A367263141E0F354f1c6fCD190CEf3`):

- Holds the leaves and proofs behind `MERKLE_ROOT`, publishes them (or hands each participant theirs) with
  the leaf encoding, and tells participants which index to use. The contract cannot be given a new root:
  a wrong root means a new deployment.
- Makes sure the contract is live before `UNLOCK_AT` (2026-12-30T18:00:00Z). It deploys at any time
  without reverting, but a deployment after `EXPIRES_AT` can never accept a claim.
- Validates claim records off chain as described in "Security notes" before acting on them.
- After `EXPIRES_AT`, calls `sweepAfterExpiry(to)` if the contract holds ETH.
- Keeps the owner key safe; there is no transfer of ownership.

Participants:

- Claim between `UNLOCK_AT` and `EXPIRES_AT - 1` inclusive. There is no extension and no late claim.
- Should not send ETH to the contract: it is not returned.

The deployer (IMD's launch, not this repository): deploys the creation bytecode as built, with no
constructor arguments, and verifies the source on the explorer with the compiler settings above.

## Repository layout

```
foundry.toml                               solc 0.8.24, optimizer 200, cancun, bytecode_hash none
remappings.txt
src/TimeLockMerkleDropH01.sol              the contract
test/TimeLockMerkleDropH01.t.sol           unit, fuzz and vm.warp tests on the production contract
test/TimeLockMerkleDropH01.Tree.t.sol      real multi-leaf Merkle proofs
test/TimeLockMerkleDropH01.Invariant.t.sol stateful invariants
test/utils/                                shared fixture and a test-only Merkle tree builder
lib/forge-std                              forge-std v1.10.0, vendored as plain files
lib/openzeppelin-contracts                 OpenZeppelin Contracts v5.4.0 (contracts/ without mocks), vendored
```

Both libraries were taken from their GitHub release tarballs and are committed as ordinary files; there is
no git submodule and no network access is needed to build. The contract uses two OpenZeppelin files,
`utils/cryptography/MerkleProof.sol` (with `Hashes.sol`) and `utils/ReentrancyGuard.sol`, through internal
functions only, so the bytecode needs no linking.

## Build and test

```
forge build
forge test
forge fmt --check
```

The tests read no environment variables, use no `ffi` and no file access, and do not depend on order.

What the tests prove:

| Requirement | Tests |
| --- | --- |
| Claim reverts at `UNLOCK_AT - 1` | `test_claimRevertsOneSecondBeforeUnlock`, `testFuzz_claimRevertsBeforeUnlock`, `test_realProofTimeBoundaries` |
| Valid claim at `UNLOCK_AT` | `test_claimSucceedsExactlyAtUnlock`, `test_everyLeafClaimsWithItsProofAtUnlock` |
| Valid claim at `EXPIRES_AT - 1` | `test_claimSucceedsOneSecondBeforeExpiry`, `test_realProofTimeBoundaries` |
| Duplicate claim reverts | `test_duplicateClaimReverts`, `testFuzz_bitmapIsolatesIndexes`, `testFuzz_randomTree` |
| Claim reverts at `EXPIRES_AT` | `test_claimRevertsExactlyAtExpiry`, `testFuzz_claimRevertsAtOrAfterExpiry` |
| Sweep gating | `test_sweepRevertsForOwnerOneSecondBeforeExpiry`, `test_sweepSucceedsForOwnerExactlyAtExpiry`, `test_sweepRevertsForNonOwnerBeforeAndAfterExpiry`, `testFuzz_sweepRevertsForAnyNonOwner`, `testFuzz_sweepTimeGate` |
| Sweep cannot be re-entered | `test_sweepCannotBeReentered` |
| Invalid proofs revert | `test_invalidProofReverts`, `test_wrongProofsRevert`, `testFuzz_tamperedProofReverts`, `testFuzz_tamperedLeafReverts`, `testFuzz_claimFollowsMerkleProofVerify` |
| Constructor never reverts on time | `test_constructorNeverRevertsAtBoundaryTimestamps`, `testFuzz_constructorNeverRevertsOnTimestamp` |
| Packed bitmap | `test_bitmapWordBoundaries`, `testFuzz_manyClaimsInOneWord` |
| ETH conservation, claims only in the window, records never change | the three `invariant_*` tests |
| Runtime size and no `DELEGATECALL`, `CALLCODE`, `SELFDESTRUCT` | `test_runtimeIsBoundedAndHasNoEscapeOpcodes` |

How valid claims are tested without the requester's tree. The preimages of `MERKLE_ROOT` are not part of
the brief, so two techniques are used:

- On the production contract, the one proof that is known for any root: the root as its own leaf with an
  empty proof (see "Security notes", item 1). The time lock, bitmap, records, events and sweep are tested
  this way against the exact bytecode the launch deploys.
- For real multi-leaf proofs, `test/utils/DropFixture.sol` takes the production runtime bytecode, replaces
  the 32 bytes of the root with the root of a tree built in the test, and installs the result with
  `vm.etch`. `test_twinIsTheProductionCodeWithAnotherRoot` checks that nothing else differs.

## Open items

- Independent adversarial review before anyone relies on the records. Slither and Mythril were not
  available on the build machine and were not run; `forge build`, `forge test` (unit, fuzz, invariant) and
  `forge fmt --check` were.
- The leaf encoding and the leaf set behind `MERKLE_ROOT` are the requester's and are not in this
  repository. No test here uses a real leaf of the production tree.
- Explorer verification and the deployment itself belong to the launch.
