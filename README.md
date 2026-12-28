# TimeLockMerkleDropH01 (TLMD01)

Hour 01 of 24 of the Secret Santa (#simsanta) hourly Time-Lock Merkle Drop for cee.wtf:
"Hour 01 — The Opening Bell: B > A in Latin, and the First Door Opens".

One standalone Solidity 0.8.24 contract, `src/TimeLockMerkleDropH01.sol`. It is a non-token, time-locked
Merkle claim vault: during a fixed 24-hour window, each account listed in the tree behind the baked-in
Merkle root can record its claim once, at its own index, by presenting its leaf and proof. A claim is a
record and an event. It mints nothing, pays nothing and costs nothing beyond gas.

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
| leaf encoding | `keccak256(bytes.concat(keccak256(abi.encode(uint256 index, address account))))` | the leaf `claim` requires for `(index, msg.sender)`; see "Leaf encoding" |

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
  `MerkleProof.verify(proof, MERKLE_ROOT, leaf)` (sorted-pair keccak256). It is plain Merkle membership and
  nothing more: it is also true for values `claim` refuses (the root with an empty proof, an inner node
  with the rest of its path, another account's leaf). Do not use it to decide whether a claim will succeed.
- `leafOf(uint256 index, address account)` returns the leaf of the entry `(index, account)`,
  `keccak256(bytes.concat(keccak256(abi.encode(index, account))))`.

`claim(uint256 index, bytes32 leaf, bytes32[] proof)` checks, in this order:

1. `block.timestamp < UNLOCK_AT` reverts `NotYetUnlocked()`.
2. `block.timestamp >= EXPIRES_AT` reverts `DropExpired()`.
3. `index` already claimed reverts `AlreadyClaimed()`.
4. `leaf != leafOf(index, msg.sender)` reverts `InvalidProof()`.
5. `MerkleProof.verify(proof, MERKLE_ROOT, leaf)` false reverts `InvalidProof()`.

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

- **The leaf encoding (decided in the revision, see "Leaf encoding").** What was open: the brief gives the
  root and `claim(index, leaf, proof)` but not how a leaf is built, and the requester could not be asked.
  What was chosen: `claim` requires `leaf == leafOf(index, msg.sender)`, the OpenZeppelin
  StandardMerkleTree leaf of `(uint256 index, address account)`. Why: the brief names OpenZeppelin's
  `MerkleProof`, this is the leaf format of OpenZeppelin's own tree library, the vault has no amount to put
  in a leaf, and it is the encoding the independent review named as the fix. The price of the choice is
  stated under "Operational responsibilities": a root built any other way accepts no claim.
- **The owner is a constant.** The brief asks for zero constructor arguments and for a sweep "callable only
  by owner". The launch deploys through a factory, so `msg.sender` in the constructor is the factory and
  must not become the owner. The launch's owner, `0x293a101C65A367263141E0F354f1c6fCD190CEf3`, is therefore
  baked in as `OWNER`. It cannot be transferred or renounced, because the brief allows no admin power
  beyond the sweep. Redeploying for another owner means changing that one constant.
- **The contract accepts ETH.** The brief describes a sweep of "any optional native ETH balance", so a
  plain `receive()` is provided. ETH sent to the contract is not paid to claimants and cannot be refunded
  on chain: it stays until the owner sweeps it after `EXPIRES_AT`.
- **The leaf is stored with the claim.** `claimRecord` returns it, so the record keeps it (one extra slot).
- **`claim` keeps its three arguments.** With the leaf bound to `(index, msg.sender)` the `leaf` argument
  is redundant, but the brief fixes the signature, so it stays and must match.
- **Timestamps are `uint64`.** `UNLOCK_AT`, `EXPIRES_AT` and `claimedAt` are `uint64`; the ABI encoding is
  the same 32-byte word as `uint256`.
- **Additions that the brief does not name:** `name()`, `owner()`, `OWNER()`, `leafOf()`, the `Funded` and `Swept`
  events and the errors `NotOwner`, `NotExpired`, `InvalidRecipient` and `SweepFailed`. None of them adds a
  power.
- **Errors take no arguments**, so their selectors are the plain `NotYetUnlocked()`, `DropExpired()`,
  `AlreadyClaimed()` and `InvalidProof()`.
- **`block.timestamp`.** The boundaries are exact to the second in the contract. On chain a block's
  timestamp is set by its proposer within the protocol's rules, so "the first second" means the first block
  whose timestamp is at or after the boundary.

## Leaf encoding

The tree behind `MERKLE_ROOT` must be an OpenZeppelin StandardMerkleTree whose entries are
`(uint256 index, address account)`: one entry per participant, each with its own index.

```
leaf = keccak256(bytes.concat(keccak256(abi.encode(uint256 index, address account))))
node = keccak256(sorted pair of children)        // OpenZeppelin MerkleProof / Hashes.commutativeKeccak256
```

With the npm package `@openzeppelin/merkle-tree`:

```js
import { StandardMerkleTree } from "@openzeppelin/merkle-tree";
const tree = StandardMerkleTree.of(
  [["0", "0x1111111111111111111111111111111111111111"], ["1", "0x2222222222222222222222222222222222222222"]],
  ["uint256", "address"],
);
tree.root;                      // must equal MERKLE_ROOT
for (const [i, v] of tree.entries()) {
  // participant v[1] calls claim(v[0], tree.leafHash(v), tree.getProof(i))
}
```

`test_openZeppelinStandardMerkleTreeVector` claims every entry of a tree produced by that package (version
1.0.8), so the contract and the library agree byte for byte. `leafOf(index, account)` gives the same leaf
on chain.

## Security notes

Read these before building anything that consumes claim records.

1. **A claim is bound on chain to its index and its caller.** `claim` accepts `leaf` only when it equals
   `leafOf(index, msg.sender)` and proves against `MERKLE_ROOT`. Consequences:
   - The public root with an empty proof and any inner node with the rest of its path are refused: neither
     is the double hash of an `(index, account)` entry. An address the tree does not list cannot take an
     index.
   - A pending claim copied from the mempool is refused for any other sender, and a leaf read from someone
     else's published proof is useless to anyone but its own account.
   - A leaf cannot be replayed at another index. Each entry is recorded at most once, at its own index, by
     its own account; `AlreadyClaimed` then closes it.
   - So `claimRecord(index).claimant` and `DropClaimed.claimant` are always an account the tree lists for
     that index.
   - `verifyLeaf` is deliberately left as the plain `MerkleProof.verify` the brief names. It returns true
     for the root, inner nodes and other accounts' leaves; only `claim` decides what is recorded.
   - The leaf carries no chain id, contract address or hour. If the owner reuses one tree for several
     hourly contracts, an entry is claimable once in each of them, which is what reusing a tree means.

   The tests `test_rootAndInnerNodesAreRejected` and `test_copiedReplayedAndSiblingLeavesAreRejected` replay
   the review's two findings step by step and assert every forged call reverts `InvalidProof()`.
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

- **Before deployment, confirms that `MERKLE_ROOT` is the root of a StandardMerkleTree over
  `(uint256 index, address account)` entries** (see "Leaf encoding"), for example by rebuilding the tree
  with the snippet above and comparing roots. The brief gave the root without its entries, so this
  repository could not check it. If the root was built with any other leaf format, no claim can ever
  succeed on this contract and nothing can be changed after deployment: rebuild the tree in this format
  and put its root in the `MERKLE_ROOT` constant before the launch deploys.
- Holds the entries and proofs behind `MERKLE_ROOT` and publishes them (or hands each participant their
  index, leaf and proof). The contract cannot be given a new root: a wrong root means a new deployment.
- Makes sure the contract is live before `UNLOCK_AT` (2026-12-30T18:00:00Z). It deploys at any time
  without reverting, but a deployment after `EXPIRES_AT` can never accept a claim.
- After `EXPIRES_AT`, calls `sweepAfterExpiry(to)` if the contract holds ETH.
- Keeps the owner key safe; there is no transfer of ownership.

Participants:

- Claim between `UNLOCK_AT` and `EXPIRES_AT - 1` inclusive. There is no extension and no late claim.
- Claim from the account the tree lists, with that entry's index, leaf and proof. Another account cannot
  claim on their behalf.
- Should not send ETH to the contract: it is not returned.

The deployer (IMD's launch, not this repository): deploys the creation bytecode as built, with no
constructor arguments, and verifies the source on the explorer with the compiler settings above.

## Repository layout

```
foundry.toml                               solc 0.8.24, optimizer 200, cancun, bytecode_hash none
remappings.txt
src/TimeLockMerkleDropH01.sol              the contract
test/TimeLockMerkleDropH01.t.sol           unit, fuzz and vm.warp tests
test/TimeLockMerkleDropH01.Tree.t.sol      multi-leaf trees, an OpenZeppelin-built tree, the review's findings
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
| Duplicate claim reverts | `test_duplicateClaimReverts`, `test_claimedLeafCannotBeReusedAtAnotherIndex`, `testFuzz_bitmapIsolatesIndexes`, `testFuzz_randomTree` |
| Claim reverts at `EXPIRES_AT` | `test_claimRevertsExactlyAtExpiry`, `testFuzz_claimRevertsAtOrAfterExpiry` |
| Sweep gating | `test_sweepRevertsForOwnerOneSecondBeforeExpiry`, `test_sweepSucceedsForOwnerExactlyAtExpiry`, `test_sweepRevertsForNonOwnerBeforeAndAfterExpiry`, `testFuzz_sweepRevertsForAnyNonOwner`, `testFuzz_sweepTimeGate` |
| Sweep cannot be re-entered | `test_sweepCannotBeReentered` |
| Invalid proofs revert | `test_invalidProofReverts`, `test_wrongProofsRevert`, `testFuzz_tamperedProofReverts`, `testFuzz_tamperedLeafReverts`, `testFuzz_claimNeedsTheCallersLeafAndAProof`, `testFuzz_ownLeafWithoutAValidProofReverts` |
| The root and inner nodes are refused | `test_productionRejectsTheRootAsALeaf`, `testFuzz_productionRejectsTheRootAsALeaf`, `test_rootAndInnerNodesAreRejected`, `test_singleEntryTree`, `invariant_nothingForgedIsEverRecorded` |
| A leaf is bound to its index and account | `test_copiedReplayedAndSiblingLeavesAreRejected`, `testFuzz_onlyTheListedAccountClaimsItsIndex`, `invariant_claimsAreWindowedBoundAndImmutable` |
| Leaf encoding is OpenZeppelin's | `test_openZeppelinStandardMerkleTreeVector`, `testFuzz_leafOfIsTheStandardDoubleHash` |
| Constructor never reverts on time | `test_constructorNeverRevertsAtBoundaryTimestamps`, `testFuzz_constructorNeverRevertsOnTimestamp` |
| Packed bitmap | `test_bitmapWordBoundaries`, `testFuzz_manyClaimsInOneWord` |
| ETH conservation, claims only in the window, records never change, nothing forged is recorded | the four `invariant_*` tests |
| Runtime size and no `DELEGATECALL`, `CALLCODE`, `SELFDESTRUCT` | `test_runtimeIsBoundedAndHasNoEscapeOpcodes` |

How valid claims are tested without the requester's tree. The entries behind `MERKLE_ROOT` are not part
of the brief, so no claim can succeed on the production contract in a test. Two things are done:

- The production contract (`new TimeLockMerkleDropH01()`) is used for everything that needs no successful
  claim: parameters, the constructor, the window, the time-lock reverts, the sweep, the bytecode checks,
  and the proof that it refuses the root as a leaf and every random leaf and proof.
- Every successful claim runs on a twin: `test/utils/DropFixture.sol` takes the production runtime
  bytecode, replaces the 32 bytes of the root with the root of a tree built in the test, and installs the
  result with `vm.etch`. `test_twinIsTheProductionCodeWithAnotherRoot` checks that nothing else differs.
  The invariant suite drives a 24-entry twin with honest claims and with forged ones (root, inner node,
  copied leaf, replayed leaf).

## Revision history

The first version checked only `MerkleProof.verify(proof, MERKLE_ROOT, leaf)` on a caller-supplied leaf.
An independent review reported two defects, both reproduced:

- `claim` accepted the public root with an empty proof and any inner node, so an address with no leaf could
  be recorded as a claimant.
- A real leaf was bound to neither index nor caller: it could be copied from the mempool and recorded
  under any number of indexes.

Both are closed by one change in `claim`: `leaf` must equal `leafOf(index, msg.sender)`. The signature,
the four errors and their order are unchanged, and `verifyLeaf` is still the plain `MerkleProof.verify`.
The encoding was the requester's to name and could not be asked for, so it was decided here; see
"Assumptions and decisions" and the owner's first responsibility.

## Open items

- Independent adversarial review before anyone relies on the records. Slither and Mythril were not
  available on the build machine and were not run; `forge build`, `forge test` (unit, fuzz, invariant) and
  `forge fmt --check` were.
- The entries behind `MERKLE_ROOT` are the requester's and are not in this repository, so it is unverified
  that the root was built with the leaf encoding this contract requires. The owner must confirm it before
  the launch deploys (see "Operational responsibilities"). No test here uses a real leaf of the production
  tree.
- Explorer verification and the deployment itself belong to the launch.
