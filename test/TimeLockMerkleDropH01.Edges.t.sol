// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {TimeLockMerkleDropH01} from "src/TimeLockMerkleDropH01.sol";
import {DropFixture} from "./utils/DropFixture.sol";

/// @dev Both claims are one transaction, including when the second one reverts.
contract DropClaimBatch {
    function claimPair(TimeLockMerkleDropH01 drop, uint256 first, uint256 second, bytes32 secondLeaf) external {
        drop.claim(first, drop.MERKLE_ROOT(), new bytes32[](0));
        drop.claim(second, secondLeaf, new bytes32[](0));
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

contract TimeLockMerkleDropH01EdgesTest is DropFixture {
    TimeLockMerkleDropH01 internal drop;
    address internal alice = makeAddr("edges-alice");
    address payable internal treasury = payable(makeAddr("edges-treasury"));

    function setUp() public {
        drop = new TimeLockMerkleDropH01();
        vm.warp(UNLOCK_AT);
    }

    function _assertEmpty(uint256 index) internal view {
        assertFalse(drop.isClaimed(index));
        (address claimant, bytes32 leaf, uint64 claimedAt) = drop.claimRecord(index);
        assertEq(claimant, address(0));
        assertEq(leaf, bytes32(0));
        assertEq(claimedAt, 0);
    }

    function _assertRecord(uint256 index, address who, uint64 at) internal view {
        assertTrue(drop.isClaimed(index));
        (address claimant, bytes32 leaf, uint64 claimedAt) = drop.claimRecord(index);
        assertEq(claimant, who);
        assertEq(leaf, MERKLE_ROOT);
        assertEq(claimedAt, at);
    }

    /// forge-config: default.fuzz.runs = 128
    function testFuzz_fillEveryBitWithoutLosingEarlierClaims(uint248 wordSeed, uint8 firstBit) public {
        uint256 word = bound(uint256(wordSeed), 1, (type(uint256).max >> 8) - 1);
        uint256 base = word << 8;
        vm.startPrank(alice);
        for (uint256 i; i < 256; ++i) {
            uint256 index = base + ((uint256(firstBit) + i) % 256);
            assertFalse(drop.isClaimed(index));
            drop.claim(index, MERKLE_ROOT, _noProof());
        }
        for (uint256 bit; bit < 256; ++bit) {
            _assertRecord(base + bit, alice, UNLOCK_AT);
        }

        _assertEmpty(base - 1);
        _assertEmpty(base + 256);
        drop.claim(base - 1, MERKLE_ROOT, _noProof());
        drop.claim(base + 256, MERKLE_ROOT, _noProof());
        vm.stopPrank();
        _assertRecord(base - 1, alice, UNLOCK_AT);
        _assertRecord(base + 256, alice, UNLOCK_AT);
        _assertRecord(base, alice, UNLOCK_AT);
        _assertRecord(base + 255, alice, UNLOCK_AT);
    }

    function testFuzz_invalidProofDoesNotPoisonClaimOrAdjacentBit(uint256 index, uint64 timeSeed) public {
        uint64 at = uint64(bound(timeSeed, UNLOCK_AT, EXPIRES_AT - 1));
        vm.warp(at);
        uint256 neighbor = index ^ 1;
        vm.prank(alice);
        drop.claim(neighbor, MERKLE_ROOT, _noProof());

        vm.expectRevert(TimeLockMerkleDropH01.InvalidProof.selector);
        drop.claim(index, bytes32(0), _noProof());
        _assertEmpty(index);
        _assertRecord(neighbor, alice, at);

        vm.prank(alice);
        drop.claim(index, MERKLE_ROOT, _noProof());
        _assertRecord(index, alice, at);
        _assertRecord(neighbor, alice, at);
    }

    function testFuzz_secondInvalidClaimRollsBackWholeTransaction(uint256 index) public {
        DropClaimBatch batch = new DropClaimBatch();
        uint256 second = index ^ 1;
        vm.expectRevert(TimeLockMerkleDropH01.InvalidProof.selector);
        batch.claimPair(drop, index, second, bytes32(0));
        _assertEmpty(index);
        _assertEmpty(second);

        batch.claimPair(drop, index, second, MERKLE_ROOT);
        // A forwarding contract is the claimant, regardless of the transaction's origin.
        _assertRecord(index, address(batch), UNLOCK_AT);
        _assertRecord(second, address(batch), UNLOCK_AT);
    }

    function testFuzz_secondDuplicateClaimRollsBackFirstClaim(uint256 index) public {
        DropClaimBatch batch = new DropClaimBatch();
        vm.expectRevert(TimeLockMerkleDropH01.AlreadyClaimed.selector);
        batch.claimPair(drop, index, index, MERKLE_ROOT);
        _assertEmpty(index);
        vm.prank(alice);
        drop.claim(index, MERKLE_ROOT, _noProof());
        _assertRecord(index, alice, UNLOCK_AT);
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
        vm.prank(alice);
        drop.claim(0, MERKLE_ROOT, _noProof());
        vm.warp((uint256(1) << 64) + UNLOCK_AT);
        assertFalse(drop.isWindowOpen());
        vm.expectRevert(TimeLockMerkleDropH01.DropExpired.selector);
        drop.claim(1, MERKLE_ROOT, _noProof());
        _assertEmpty(1);
        _assertRecord(0, alice, UNLOCK_AT);
        TimeLockMerkleDropH01 lateDeployment = new TimeLockMerkleDropH01();
        assertFalse(lateDeployment.isWindowOpen());
    }
}
