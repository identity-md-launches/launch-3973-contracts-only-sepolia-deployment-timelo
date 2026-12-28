// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {TimeLockMerkleDropH01} from "src/TimeLockMerkleDropH01.sol";
import {DropFixture} from "./utils/DropFixture.sol";
import {MerkleTreeLib} from "./utils/MerkleTreeLib.sol";

/// @dev Both claims are one transaction, including when the second one reverts.
contract DropClaimBatch {
    struct Entry {
        uint256 index;
        bytes32 leaf;
        bytes32[] proof;
    }

    function claimPair(TimeLockMerkleDropH01 drop, Entry calldata first, Entry calldata second) external {
        drop.claim(first.index, first.leaf, first.proof);
        drop.claim(second.index, second.leaf, second.proof);
    }
}

contract BubblingSweepOwner {
    TimeLockMerkleDropH01 internal immutable drop;

    constructor(TimeLockMerkleDropH01 drop_) {
        drop = drop_;
    }

    function sweep(address payable recipient) external {
        drop.sweepAfterExpiry(recipient);
    }

    receive() external payable {
        // Intentionally propagate the guard's rejection to the outer sweep.
        drop.sweepAfterExpiry(payable(address(this)));
    }
}

/// @dev `drop` is the production contract. Tests that need a claim to succeed plant a tree of their own and
/// use `twin`, the same runtime code with only the root replaced (`DropFixture._deployTwin`).
contract TimeLockMerkleDropH01EdgesTest is DropFixture {
    TimeLockMerkleDropH01 internal drop;
    TimeLockMerkleDropH01 internal twin;
    bytes32[] internal leaves;
    address internal alice = makeAddr("edges-alice");
    address payable internal treasury = payable(makeAddr("edges-treasury"));

    function setUp() public {
        drop = new TimeLockMerkleDropH01();
        vm.warp(UNLOCK_AT);
    }

    function _plant() internal {
        twin = _deployTwin(MerkleTreeLib.root(leaves), makeAddr("edges-twin"));
    }

    /// @dev Plants the two-entry tree `(first, who)`, `(second, who)`.
    function _plantPair(uint256 first, uint256 second, address who) internal {
        leaves.push(_leaf(first, who));
        leaves.push(_leaf(second, who));
        _plant();
    }

    /// @dev External so that each proof is built in its own memory: 258 of them do not fit in one frame.
    function proofOf(uint256 position) external view returns (bytes32[] memory) {
        return MerkleTreeLib.proof(leaves, position);
    }

    function _claim(address who, uint256 index, uint256 position) internal {
        bytes32[] memory proof = this.proofOf(position);
        vm.prank(who);
        twin.claim(index, leaves[position], proof);
    }

    function _entry(uint256 index, uint256 position) internal view returns (DropClaimBatch.Entry memory) {
        return DropClaimBatch.Entry(index, leaves[position], this.proofOf(position));
    }

    function _assertEmpty(uint256 index) internal view {
        assertFalse(twin.isClaimed(index));
        (address claimant, bytes32 leaf, uint64 claimedAt) = twin.claimRecord(index);
        assertEq(claimant, address(0));
        assertEq(leaf, bytes32(0));
        assertEq(claimedAt, 0);
    }

    function _assertRecord(uint256 index, address who, uint64 at) internal view {
        assertTrue(twin.isClaimed(index));
        (address claimant, bytes32 leaf, uint64 claimedAt) = twin.claimRecord(index);
        assertEq(claimant, who);
        assertEq(leaf, _leaf(index, who));
        assertEq(claimedAt, at);
    }

    /// @dev A different account for every index, so a record written to the wrong slot is visible.
    function _holder(uint256 position) internal pure returns (address) {
        return address(uint160(0xED6E0000 + position));
    }

    /// @dev The tree lists a whole bitmap word at positions 0 to 255, then the last bit of the word before
    /// and the first bit of the word after.
    /// forge-config: default.fuzz.runs = 128
    function testFuzz_fillEveryBitWithoutLosingEarlierClaims(uint248 wordSeed, uint8 firstBit) public {
        uint256 word = bound(uint256(wordSeed), 1, (type(uint256).max >> 8) - 1);
        uint256 base = word << 8;
        for (uint256 bit; bit < 256; ++bit) {
            leaves.push(_leaf(base + bit, _holder(bit)));
        }
        leaves.push(_leaf(base - 1, _holder(256)));
        leaves.push(_leaf(base + 256, _holder(257)));
        _plant();

        for (uint256 i; i < 256; ++i) {
            uint256 bit = (uint256(firstBit) + i) % 256;
            assertFalse(twin.isClaimed(base + bit));
            _claim(_holder(bit), base + bit, bit);
        }
        for (uint256 bit; bit < 256; ++bit) {
            _assertRecord(base + bit, _holder(bit), UNLOCK_AT);
        }

        _assertEmpty(base - 1);
        _assertEmpty(base + 256);
        _claim(_holder(256), base - 1, 256);
        _claim(_holder(257), base + 256, 257);
        _assertRecord(base - 1, _holder(256), UNLOCK_AT);
        _assertRecord(base + 256, _holder(257), UNLOCK_AT);
        _assertRecord(base, _holder(0), UNLOCK_AT);
        _assertRecord(base + 255, _holder(255), UNLOCK_AT);
    }

    function testFuzz_invalidProofDoesNotPoisonClaimOrAdjacentBit(uint256 index, uint64 timeSeed) public {
        uint64 at = uint64(bound(timeSeed, UNLOCK_AT, EXPIRES_AT - 1));
        vm.warp(at);
        uint256 neighbor = index ^ 1;
        _plantPair(index, neighbor, alice);
        _claim(alice, neighbor, 1);
        bytes32[] memory proof = this.proofOf(0);
        bytes32[] memory neighborProof = this.proofOf(1);

        // Alice's own leaf without its proof, then her neighbouring entry at this index.
        vm.startPrank(alice);
        vm.expectRevert(TimeLockMerkleDropH01.InvalidProof.selector);
        twin.claim(index, leaves[0], _noProof());
        vm.expectRevert(TimeLockMerkleDropH01.InvalidProof.selector);
        twin.claim(index, leaves[1], neighborProof);
        vm.stopPrank();
        // Alice's leaf and proof, copied out of her pending transaction.
        vm.prank(makeAddr("edges-copycat"));
        vm.expectRevert(TimeLockMerkleDropH01.InvalidProof.selector);
        twin.claim(index, leaves[0], proof);
        _assertEmpty(index);
        _assertRecord(neighbor, alice, at);

        _claim(alice, index, 0);
        _assertRecord(index, alice, at);
        _assertRecord(neighbor, alice, at);
    }

    function testFuzz_secondInvalidClaimRollsBackWholeTransaction(uint256 index) public {
        DropClaimBatch batch = new DropClaimBatch();
        uint256 second = index ^ 1;
        _plantPair(index, second, address(batch));
        DropClaimBatch.Entry memory good = _entry(second, 1);
        DropClaimBatch.Entry memory bad = DropClaimBatch.Entry(second, good.leaf, _noProof());

        DropClaimBatch.Entry memory first = _entry(index, 0);
        vm.expectRevert(TimeLockMerkleDropH01.InvalidProof.selector);
        batch.claimPair(twin, first, bad);
        _assertEmpty(index);
        _assertEmpty(second);

        // The listed account may be a contract, and it is the claimant whoever sent the transaction.
        batch.claimPair(twin, first, good);
        _assertRecord(index, address(batch), UNLOCK_AT);
        _assertRecord(second, address(batch), UNLOCK_AT);
    }

    function testFuzz_secondDuplicateClaimRollsBackFirstClaim(uint256 index) public {
        DropClaimBatch batch = new DropClaimBatch();
        _plantPair(index, index ^ 1, address(batch));
        DropClaimBatch.Entry memory first = _entry(index, 0);
        DropClaimBatch.Entry memory second = _entry(index ^ 1, 1);
        vm.expectRevert(TimeLockMerkleDropH01.AlreadyClaimed.selector);
        batch.claimPair(twin, first, first);
        _assertEmpty(index);
        batch.claimPair(twin, first, second);
        _assertRecord(index, address(batch), UNLOCK_AT);
    }

    function test_rejectedReentrancyRollsBackPayoutAndGuardAllowsRetry() public {
        vm.deal(alice, 1 ether);
        vm.prank(alice);
        (bool funded,) = address(drop).call{value: 1 ether}("");
        assertTrue(funded);
        vm.warp(EXPIRES_AT);
        BubblingSweepOwner implementation = new BubblingSweepOwner(drop);
        vm.etch(OWNER, address(implementation).code);
        BubblingSweepOwner owner = BubblingSweepOwner(payable(OWNER));

        vm.expectRevert(TimeLockMerkleDropH01.SweepFailed.selector);
        owner.sweep(payable(OWNER));
        assertEq(address(drop).balance, 1 ether);
        assertEq(OWNER.balance, 0);

        owner.sweep(treasury);
        assertEq(address(drop).balance, 0);
        assertEq(treasury.balance, 1 ether);
    }

    function test_ownerCannotAttachValueToSweep() public {
        vm.warp(EXPIRES_AT);
        vm.deal(OWNER, 1 ether);
        vm.prank(OWNER);
        (bool ok,) = address(drop).call{value: 1 wei}(abi.encodeCall(drop.sweepAfterExpiry, (treasury)));
        assertFalse(ok);
        assertEq(OWNER.balance, 1 ether);
        assertEq(address(drop).balance, 0);
        assertEq(treasury.balance, 0);
    }

    function test_timestampBeyondUint64CannotReopenClaims() public {
        _plantPair(0, 1, alice);
        _claim(alice, 0, 0);
        bytes32[] memory proof = this.proofOf(1);
        vm.warp((uint256(1) << 64) + UNLOCK_AT);
        assertFalse(twin.isWindowOpen());
        // A claim that was good inside the window, so only the time can refuse it.
        vm.prank(alice);
        vm.expectRevert(TimeLockMerkleDropH01.DropExpired.selector);
        twin.claim(1, leaves[1], proof);
        _assertEmpty(1);
        _assertRecord(0, alice, UNLOCK_AT);
        TimeLockMerkleDropH01 lateDeployment = new TimeLockMerkleDropH01();
        assertFalse(lateDeployment.isWindowOpen());
    }
}
