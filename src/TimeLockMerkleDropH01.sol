// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {MerkleProof} from "@openzeppelin/contracts/utils/cryptography/MerkleProof.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

/// @title TimeLockMerkleDropH01 (TLMD01)
/// @notice Hour 01 of 24 of the Secret Santa (#simsanta) hourly Time-Lock Merkle Drop for cee.wtf:
/// "Hour 01 - The Opening Bell: B > A in Latin, and the First Door Opens".
/// @dev A non-token, time-locked Merkle claim vault. A claim records, for one index, who presented a leaf
/// that proves against `MERKLE_ROOT` and when. It mints nothing, pays nothing and charges nothing.
///
/// There is no pause, no proxy, no upgrade path, no token and no fee. Every parameter is a compile-time
/// constant, the constructor takes no arguments and never looks at `block.timestamp`, so deployment cannot
/// revert because of the time it happens at. The only privileged function is `sweepAfterExpiry`, which lets
/// `OWNER` move whatever native ETH the contract holds once the drop has expired.
///
/// IMPORTANT: the caller supplies `leaf`, and `claim` accepts it only when it is the leaf of the caller's own
/// entry, `leafOf(index, msg.sender)`, and proves against `MERKLE_ROOT`. The tree behind `MERKLE_ROOT` must
/// therefore be an OpenZeppelin StandardMerkleTree over `(uint256 index, address account)` entries. See the
/// README sections "Leaf encoding" and "Security notes".
contract TimeLockMerkleDropH01 is ReentrancyGuard {
    /*//////////////////////////////////////////////////////////////
                               CONSTANTS
    //////////////////////////////////////////////////////////////*/

    /// @notice Which of the 24 hourly drops this contract is.
    uint8 public constant DROP_HOUR = 1;

    /// @notice First second at which `claim` succeeds: 2026-12-30T18:00:00Z.
    uint64 public constant UNLOCK_AT = 1_798_653_600;

    /// @notice First second at which `claim` no longer succeeds and `sweepAfterExpiry` does:
    /// 2026-12-31T18:00:00Z, exactly 86,400 seconds after `UNLOCK_AT`.
    uint64 public constant EXPIRES_AT = 1_798_740_000;

    /// @notice Root every claimed leaf must prove against.
    bytes32 public constant MERKLE_ROOT = 0xb63505643141017e44aaae2c90ac6a857adfed5f5f2f0fc8f10414237bb3cf96;

    /// @notice The launch's owner. Fixed for the life of the contract: it cannot be transferred or renounced.
    /// @dev A constant rather than `msg.sender`, because the contract is deployed by a factory.
    address public constant OWNER = 0x293a101C65A367263141E0F354f1c6fCD190CEf3;

    /*//////////////////////////////////////////////////////////////
                                STORAGE
    //////////////////////////////////////////////////////////////*/

    /// @dev One slot for `claimant` and `claimedAt`, one for `leaf`.
    struct ClaimRecord {
        address claimant;
        uint64 claimedAt;
        bytes32 leaf;
    }

    /// @dev Packed claim bitmap: word `index >> 8`, bit `index & 0xff`.
    mapping(uint256 wordIndex => uint256 word) private _claimedBitMap;

    mapping(uint256 index => ClaimRecord record) private _records;

    /*//////////////////////////////////////////////////////////////
                           EVENTS AND ERRORS
    //////////////////////////////////////////////////////////////*/

    /// @notice A leaf was accepted for `index`.
    event DropClaimed(
        uint8 indexed dropHour, uint256 indexed index, address indexed claimant, bytes32 leaf, uint64 claimedAt
    );

    /// @notice Native ETH was sent to the contract. It stays until the owner sweeps it after expiry.
    event Funded(address indexed from, uint256 amount);

    /// @notice The owner swept the contract's whole native ETH balance to `to`.
    event Swept(address indexed to, uint256 amount);

    /// @notice `claim` was called before `UNLOCK_AT`.
    error NotYetUnlocked();
    /// @notice `claim` was called at or after `EXPIRES_AT`.
    error DropExpired();
    /// @notice `index` already has a claim.
    error AlreadyClaimed();
    /// @notice `leaf` is not `leafOf(index, msg.sender)`, or `leaf` and `proof` do not prove against `MERKLE_ROOT`.
    error InvalidProof();
    /// @notice The caller is not `OWNER`.
    error NotOwner();
    /// @notice `sweepAfterExpiry` was called before `EXPIRES_AT`.
    error NotExpired();
    /// @notice The sweep recipient is the zero address or this contract.
    error InvalidRecipient();
    /// @notice The recipient refused the swept ETH.
    error SweepFailed();

    /*//////////////////////////////////////////////////////////////
                                 VIEWS
    //////////////////////////////////////////////////////////////*/

    /// @notice Human-readable name. This is not a token.
    function name() external pure returns (string memory) {
        return "TimeLockMerkleDropH01";
    }

    /// @notice Short identifier of this drop. This is not a token.
    function symbol() external pure returns (string memory) {
        return "TLMD01";
    }

    /// @notice Always zero: the contract neither is nor mints a token.
    function totalSupply() external pure returns (uint256) {
        return 0;
    }

    /// @notice The address allowed to call `sweepAfterExpiry`.
    function owner() external pure returns (address) {
        return OWNER;
    }

    /// @notice True from `UNLOCK_AT` inclusive to `EXPIRES_AT` exclusive.
    function isWindowOpen() public view returns (bool) {
        return block.timestamp >= UNLOCK_AT && block.timestamp < EXPIRES_AT;
    }

    /// @notice Whether `index` has been claimed.
    function isClaimed(uint256 index) public view returns (bool) {
        return _claimedBitMap[index >> 8] & (uint256(1) << (index & 0xff)) != 0;
    }

    /// @notice The claim stored for `index`; all zero when it has not been claimed.
    function claimRecord(uint256 index) external view returns (address claimant, bytes32 leaf, uint64 claimedAt) {
        ClaimRecord storage record = _records[index];
        return (record.claimant, record.leaf, record.claimedAt);
    }

    /// @notice The leaf of the entry `(index, account)`: the only leaf `claim` accepts from `account` at `index`.
    /// @dev The OpenZeppelin StandardMerkleTree leaf of `["uint256", "address"]` values: the keccak256 of the
    /// keccak256 of `abi.encode(index, account)`. The double hash of a 64-byte preimage cannot collide with an
    /// inner node of the tree, which is the single hash of 64 bytes.
    function leafOf(uint256 index, address account) public pure returns (bytes32) {
        return keccak256(bytes.concat(keccak256(abi.encode(index, account))));
    }

    /// @notice Whether `leaf` with `proof` proves against `MERKLE_ROOT` (sorted-pair keccak256, as OpenZeppelin).
    /// @dev Plain Merkle membership and nothing more. It is also true for values `claim` rejects: the root
    /// with an empty proof, an inner node with the rest of its path, and another account's leaf. Whether a
    /// claim is accepted is decided by `claim`, which also requires `leaf == leafOf(index, msg.sender)`.
    function verifyLeaf(bytes32 leaf, bytes32[] calldata proof) public pure returns (bool) {
        return MerkleProof.verify(proof, MERKLE_ROOT, leaf);
    }

    /*//////////////////////////////////////////////////////////////
                                 CLAIM
    //////////////////////////////////////////////////////////////*/

    /// @notice Records the caller as the claimant of `index` with the caller's own leaf, proven against
    /// `MERKLE_ROOT`.
    /// @dev Checks run in this order: `NotYetUnlocked`, `DropExpired`, `AlreadyClaimed`, `InvalidProof`.
    /// `InvalidProof` covers both a `leaf` that is not `leafOf(index, msg.sender)` and a proof that
    /// `MerkleProof.verify` refuses. Binding the leaf to the index and the caller means the root, an inner
    /// node, a leaf copied from someone else's transaction and a leaf replayed at another index are all
    /// refused, and each entry of the tree can be claimed once, at its own index, by its own account.
    /// No ETH or token moves and no external call is made.
    function claim(uint256 index, bytes32 leaf, bytes32[] calldata proof) external {
        if (block.timestamp < UNLOCK_AT) revert NotYetUnlocked();
        if (block.timestamp >= EXPIRES_AT) revert DropExpired();

        uint256 wordIndex = index >> 8;
        uint256 mask = uint256(1) << (index & 0xff);
        uint256 word = _claimedBitMap[wordIndex];
        if (word & mask != 0) revert AlreadyClaimed();
        if (leaf != leafOf(index, msg.sender)) revert InvalidProof();
        if (!MerkleProof.verify(proof, MERKLE_ROOT, leaf)) revert InvalidProof();

        // Cannot truncate: the window closes at EXPIRES_AT, which fits in 64 bits.
        // forge-lint: disable-next-line(unsafe-typecast)
        uint64 claimedAt = uint64(block.timestamp);
        _claimedBitMap[wordIndex] = word | mask;
        _records[index] = ClaimRecord({claimant: msg.sender, claimedAt: claimedAt, leaf: leaf});

        // No external call precedes this: `MerkleProof.verify` is an internal library function.
        // forge-lint: disable-next-line(reentrancy-events)
        emit DropClaimed(DROP_HOUR, index, msg.sender, leaf, claimedAt);
    }

    /*//////////////////////////////////////////////////////////////
                              NATIVE ETH
    //////////////////////////////////////////////////////////////*/

    /// @notice Accepts optional native ETH. Nothing pays it out to claimants; the owner can sweep it after expiry.
    receive() external payable {
        emit Funded(msg.sender, msg.value);
    }

    /// @notice Sends the contract's whole native ETH balance to `to`. Owner only, and only once
    /// `block.timestamp >= EXPIRES_AT`.
    function sweepAfterExpiry(address payable to) external nonReentrant {
        if (msg.sender != OWNER) revert NotOwner();
        if (block.timestamp < EXPIRES_AT) revert NotExpired();
        if (to == address(0) || to == address(this)) revert InvalidRecipient();

        uint256 amount = address(this).balance;
        emit Swept(to, amount);

        // The whole balance goes to the owner's chosen recipient and `nonReentrant` is held for the call.
        // forge-lint: disable-next-line(reentrancy-eth)
        (bool ok,) = to.call{value: amount}("");
        if (!ok) revert SweepFailed();
    }
}
