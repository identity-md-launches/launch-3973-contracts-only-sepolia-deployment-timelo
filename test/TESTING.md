# TimeLockMerkleDropH01 test coverage

The original unit, Merkle-tree, and invariant suites are retained. The additional
suites exercise the deployed production contract without replacing its root or
changing its storage. All dependencies are already vendored in `lib/`; no RPC,
network, environment reads, or FFI is needed.

| Suite | Additional properties |
| --- | --- |
| `TimeLockMerkleDropH01.WalletGas.t.sol` | The supplied `WalletGas` estimator compares return data and events at the least successful gas allowance and with gas to spare. Sweeps cover EOA recipients, recipients that write storage and emit events, zero balances, rejection followed by retry, and later deposits. Claims cover empty and populated bitmap words. Funding covers native value and its event. |
| `TimeLockMerkleDropH01.CustodyInvariant.t.sol` | Eight handler actions randomly interleave valid, invalid, and duplicate claims; normal and forced deposits; owner and stranger sweeps; and forward time jumps. The campaign runs 256 sequences of 128 actions. |
| `TimeLockMerkleDropH01.Edges.t.sol` | Fuzz every bit of a full bitmap word, neighboring words, failed-proof recovery, and atomic rollback when a batch's second claim fails. Unit cases cover bubbling reentrancy with retry, attached ETH on a nonpayable sweep, and timestamps beyond `uint64`. |

The custody model derives expected claims from successful inputs, never from the
vault's own bitmap. Every invariant check compares both claimed and untouched
indexes against that model, including 255/256, 511/512, large word indexes, and
`uint256.max`. An initial funded vault and existing claim ensure these checks have
state to protect from the start.

ETH conservation includes ordinary deposits and ETH forced in without `receive()`:

```
vault balance + treasury payouts + receiver payouts = normal deposits + forced deposits
```

Recipient balances and the receiver's accounting must also equal their modeled
payouts. Failed sweeps must preserve funds and return the exact expected error.
After every random sequence, the owner must still be able to sweep all remaining
ETH to an accepting recipient after expiry. A deterministic handler sequence pins
the rejecting, invalid-recipient, unauthorized, retry, and refill cases alongside
the random campaign.

Property selection used the five supplied discovery perspectives:

| Perspective | Application and source basis |
| --- | --- |
| Conservation | Native ETH only enters through funding or forced transfers and only leaves through authorized post-expiry sweeps (`src/TimeLockMerkleDropH01.sol:168` and `:175`). Track independent inflows and recipient outflows. |
| Round trips and rounding | No shares, conversions, or depositor withdrawals exist. Test repeated funding/sweep cycles and full-balance payouts instead. Claim timestamps cannot truncate inside the specified window (`:144` through `:155`). |
| State transitions | Claim bits and records are permanent; other bits remain untouched (`:147` through `:157`). Expiry is terminal under forward-moving time (`:117`, `:145`). |
| Access and liveness | Unauthorized, early, invalid-recipient, and rejected sweeps revert; rejected calls must not prevent a later permitted sweep (`:175` through `:186`). |
| Protocol type | This is a timed record vault, not an ERC token or share vault. Supply remains zero and claims neither pay rewards nor move custody (`:106`, `:143`). |

These are specification-backed properties. No ERC-20 or ERC-4626 accounting rules
are assumed. The production tree's leaf set and leaf encoding are not provided.
As in the existing production tests, successful claims use the supplied root with
an empty proof, a valid input under the explicitly requested OpenZeppelin verifier.
This verifies the production time gates, records, events, and bitmap; it does not
claim to validate the requester's unpublished allocation data. The retained tree
suite separately tests generated trees with a clearly labeled root substitution.

Run the complete offline checks with the verifier's seed:

```sh
forge build --out test/scratch/out --cache-path test/scratch/cache
FOUNDRY_FUZZ_SEED=0x59e813302bd1f68a171d02915ecf1cba50397f256406afc70312f91937afa3fb forge test --out test/scratch/out --cache-path test/scratch/cache
```

Build artifacts are directed into disposable scratch space. None of the submitted
tests imports or otherwise relies on anything in `test/scratch/`.
