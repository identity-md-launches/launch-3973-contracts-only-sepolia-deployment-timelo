// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {MerkleProof} from "@openzeppelin/contracts/utils/cryptography/MerkleProof.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {TimeLockMerkleDropH01} from "../src/TimeLockMerkleDropH01.sol";
import {DropFixture} from "./utils/DropFixture.sol";

contract RejectingReceiver {
    receive() external payable {
        revert("no thanks");
    }
}

/// @dev Installed at the owner's address to prove the sweep cannot be re-entered, even by the owner.
contract ReenteringOwner {
    TimeLockMerkleDropH01 public immutable drop;
    bytes public innerRevert;
    uint256 public received;

    constructor(TimeLockMerkleDropH01 drop_) {
        drop = drop_;
    }

    function sweep() external {
        drop.sweepAfterExpiry(payable(address(this)));
    }

    receive() external payable {
        received += msg.value;
        try drop.sweepAfterExpiry(payable(address(this))) {
            revert("re-entered");
        } catch (bytes memory reason) {
            innerRevert = reason;
        }
    }
}

/// @notice Tests against the production contract exactly as it is deployed.
contract TimeLockMerkleDropH01Test is DropFixture {
    TimeLockMerkleDropH01 internal drop;

    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");
    address payable internal treasury = payable(makeAddr("treasury"));

    function setUp() public {
        drop = new TimeLockMerkleDropH01();
    }

    function _claimAs(address who, uint256 index) internal {
        vm.prank(who);
        drop.claim(index, MERKLE_ROOT, _noProof());
    }

    /*//////////////////////////////////////////////////////////////
                         PARAMETERS AND METADATA
    //////////////////////////////////////////////////////////////*/

    function test_bakedInParameters() public view {
        assertEq(drop.DROP_HOUR(), 1);
        assertEq(drop.UNLOCK_AT(), 1_798_653_600);
        assertEq(drop.EXPIRES_AT(), 1_798_740_000);
        assertEq(drop.EXPIRES_AT() - drop.UNLOCK_AT(), 86_400);
        assertEq(drop.EXPIRES_AT() - drop.UNLOCK_AT(), 24 hours);
        assertEq(drop.MERKLE_ROOT(), 0xb63505643141017e44aaae2c90ac6a857adfed5f5f2f0fc8f10414237bb3cf96);
    }

    function test_metadata() public view {
        assertEq(drop.symbol(), "TLMD01");
        assertEq(drop.name(), "TimeLockMerkleDropH01");
        assertEq(drop.totalSupply(), 0);
    }

    function test_ownerIsTheLaunchOwnerAndNeverTheDeployer() public view {
        assertEq(drop.owner(), 0x293a101C65A367263141E0F354f1c6fCD190CEf3);
        assertEq(drop.OWNER(), drop.owner());
        assertTrue(drop.owner() != address(this));
        assertTrue(drop.owner() != tx.origin);
    }

    function test_totalSupplyStaysZeroAfterClaims() public {
        vm.warp(UNLOCK_AT);
        _claimAs(alice, 0);
        _claimAs(bob, 1);
        assertEq(drop.totalSupply(), 0);
    }

    /*//////////////////////////////////////////////////////////////
                              CONSTRUCTOR
    //////////////////////////////////////////////////////////////*/

    function test_constructorNeverRevertsAtBoundaryTimestamps() public {
        uint256[7] memory times =
            [uint256(0), 1, UNLOCK_AT - 1, UNLOCK_AT, EXPIRES_AT - 1, EXPIRES_AT, type(uint64).max];
        for (uint256 i; i < times.length; ++i) {
            vm.warp(times[i]);
            TimeLockMerkleDropH01 fresh = new TimeLockMerkleDropH01();
            assertEq(fresh.isWindowOpen(), times[i] >= UNLOCK_AT && times[i] < EXPIRES_AT);
            assertEq(address(fresh).balance, 0);
        }
    }

    function testFuzz_constructorNeverRevertsOnTimestamp(uint256 timestamp) public {
        vm.warp(timestamp);
        TimeLockMerkleDropH01 fresh = new TimeLockMerkleDropH01();
        assertEq(fresh.owner(), OWNER);
        assertFalse(fresh.isClaimed(0));
    }

    function test_constructorIsNotPayable() public {
        bytes memory initCode = type(TimeLockMerkleDropH01).creationCode;
        address created;
        assembly ("memory-safe") {
            created := create(1, add(initCode, 32), mload(initCode))
        }
        assertEq(created, address(0));
    }

    /*//////////////////////////////////////////////////////////////
                                WINDOW
    //////////////////////////////////////////////////////////////*/

    function test_isWindowOpenBoundaries() public {
        vm.warp(UNLOCK_AT - 1);
        assertFalse(drop.isWindowOpen());
        vm.warp(UNLOCK_AT);
        assertTrue(drop.isWindowOpen());
        vm.warp(EXPIRES_AT - 1);
        assertTrue(drop.isWindowOpen());
        vm.warp(EXPIRES_AT);
        assertFalse(drop.isWindowOpen());
    }

    function testFuzz_isWindowOpen(uint256 timestamp) public {
        vm.warp(timestamp);
        assertEq(drop.isWindowOpen(), timestamp >= UNLOCK_AT && timestamp < EXPIRES_AT);
    }

    /*//////////////////////////////////////////////////////////////
                           CLAIM: TIME LOCK
    //////////////////////////////////////////////////////////////*/

    function test_claimRevertsOneSecondBeforeUnlock() public {
        vm.warp(UNLOCK_AT - 1);
        assertTrue(drop.verifyLeaf(MERKLE_ROOT, _noProof()));
        vm.expectRevert(TimeLockMerkleDropH01.NotYetUnlocked.selector);
        vm.prank(alice);
        drop.claim(0, MERKLE_ROOT, _noProof());
        assertFalse(drop.isClaimed(0));
    }

    function testFuzz_claimRevertsBeforeUnlock(uint256 timestamp, uint256 index, bytes32 leaf) public {
        timestamp = bound(timestamp, 0, UNLOCK_AT - 1);
        vm.warp(timestamp);
        vm.expectRevert(TimeLockMerkleDropH01.NotYetUnlocked.selector);
        drop.claim(index, leaf, _noProof());
        vm.expectRevert(TimeLockMerkleDropH01.NotYetUnlocked.selector);
        drop.claim(index, MERKLE_ROOT, _noProof());
    }

    function test_claimSucceedsExactlyAtUnlock() public {
        vm.warp(UNLOCK_AT);
        vm.expectEmit(true, true, true, true, address(drop));
        emit DropClaimed(DROP_HOUR, 7, alice, MERKLE_ROOT, UNLOCK_AT);
        _claimAs(alice, 7);

        assertTrue(drop.isClaimed(7));
        (address claimant, bytes32 leaf, uint64 claimedAt) = drop.claimRecord(7);
        assertEq(claimant, alice);
        assertEq(leaf, MERKLE_ROOT);
        assertEq(claimedAt, UNLOCK_AT);
    }

    function test_claimSucceedsOneSecondBeforeExpiry() public {
        vm.warp(EXPIRES_AT - 1);
        vm.expectEmit(true, true, true, true, address(drop));
        emit DropClaimed(DROP_HOUR, 42, bob, MERKLE_ROOT, EXPIRES_AT - 1);
        _claimAs(bob, 42);

        assertTrue(drop.isClaimed(42));
        (address claimant, bytes32 leaf, uint64 claimedAt) = drop.claimRecord(42);
        assertEq(claimant, bob);
        assertEq(leaf, MERKLE_ROOT);
        assertEq(claimedAt, EXPIRES_AT - 1);
    }

    function test_claimRevertsExactlyAtExpiry() public {
        vm.warp(EXPIRES_AT);
        vm.expectRevert(TimeLockMerkleDropH01.DropExpired.selector);
        vm.prank(alice);
        drop.claim(0, MERKLE_ROOT, _noProof());
        assertFalse(drop.isClaimed(0));
    }

    function testFuzz_claimRevertsAtOrAfterExpiry(uint256 timestamp, uint256 index, bytes32 leaf) public {
        timestamp = bound(timestamp, EXPIRES_AT, type(uint256).max);
        vm.warp(timestamp);
        vm.expectRevert(TimeLockMerkleDropH01.DropExpired.selector);
        drop.claim(index, leaf, _noProof());
        vm.expectRevert(TimeLockMerkleDropH01.DropExpired.selector);
        drop.claim(index, MERKLE_ROOT, _noProof());
    }

    function testFuzz_claimSucceedsAnywhereInsideTheWindow(uint256 timestamp, uint256 index, address who) public {
        timestamp = bound(timestamp, UNLOCK_AT, EXPIRES_AT - 1);
        vm.warp(timestamp);
        vm.expectEmit(true, true, true, true, address(drop));
        emit DropClaimed(DROP_HOUR, index, who, MERKLE_ROOT, uint64(timestamp));
        _claimAs(who, index);

        assertTrue(drop.isClaimed(index));
        (address claimant, bytes32 leaf, uint64 claimedAt) = drop.claimRecord(index);
        assertEq(claimant, who);
        assertEq(leaf, MERKLE_ROOT);
        assertEq(claimedAt, timestamp);
    }

    /*//////////////////////////////////////////////////////////////
                        CLAIM: DUPLICATES AND BITMAP
    //////////////////////////////////////////////////////////////*/

    function test_duplicateClaimReverts() public {
        vm.warp(UNLOCK_AT);
        _claimAs(alice, 3);

        vm.expectRevert(TimeLockMerkleDropH01.AlreadyClaimed.selector);
        vm.prank(alice);
        drop.claim(3, MERKLE_ROOT, _noProof());

        vm.warp(EXPIRES_AT - 1);
        vm.expectRevert(TimeLockMerkleDropH01.AlreadyClaimed.selector);
        vm.prank(bob);
        drop.claim(3, MERKLE_ROOT, _noProof());

        (address claimant,, uint64 claimedAt) = drop.claimRecord(3);
        assertEq(claimant, alice);
        assertEq(claimedAt, UNLOCK_AT);
    }

    function test_checkOrder_alreadyClaimedBeforeInvalidProof() public {
        vm.warp(UNLOCK_AT);
        _claimAs(alice, 3);
        vm.expectRevert(TimeLockMerkleDropH01.AlreadyClaimed.selector);
        drop.claim(3, bytes32(uint256(1)), _noProof());
    }

    function test_checkOrder_expiredBeforeAlreadyClaimed() public {
        vm.warp(UNLOCK_AT);
        _claimAs(alice, 3);
        vm.warp(EXPIRES_AT);
        vm.expectRevert(TimeLockMerkleDropH01.DropExpired.selector);
        drop.claim(3, MERKLE_ROOT, _noProof());
    }

    function test_recordsSurviveExpiry() public {
        vm.warp(UNLOCK_AT + 5);
        _claimAs(alice, 9);
        vm.warp(uint256(EXPIRES_AT) + 365 days);
        assertTrue(drop.isClaimed(9));
        (address claimant, bytes32 leaf, uint64 claimedAt) = drop.claimRecord(9);
        assertEq(claimant, alice);
        assertEq(leaf, MERKLE_ROOT);
        assertEq(claimedAt, UNLOCK_AT + 5);
    }

    function test_unclaimedRecordIsEmpty() public view {
        (address claimant, bytes32 leaf, uint64 claimedAt) = drop.claimRecord(123);
        assertEq(claimant, address(0));
        assertEq(leaf, bytes32(0));
        assertEq(claimedAt, 0);
        assertFalse(drop.isClaimed(123));
    }

    function test_bitmapWordBoundaries() public {
        vm.warp(UNLOCK_AT);
        uint256[6] memory indexes = [uint256(0), 255, 256, 511, 512, type(uint256).max];
        for (uint256 i; i < indexes.length; ++i) {
            assertFalse(drop.isClaimed(indexes[i]));
            _claimAs(alice, indexes[i]);
            assertTrue(drop.isClaimed(indexes[i]));
            for (uint256 j = i + 1; j < indexes.length; ++j) {
                assertFalse(drop.isClaimed(indexes[j]));
            }
        }
        assertFalse(drop.isClaimed(1));
        assertFalse(drop.isClaimed(254));
        assertFalse(drop.isClaimed(257));
        assertFalse(drop.isClaimed(type(uint256).max - 1));
    }

    function testFuzz_bitmapIsolatesIndexes(uint256 a, uint256 b) public {
        vm.assume(a != b);
        vm.warp(UNLOCK_AT);
        _claimAs(alice, a);
        assertTrue(drop.isClaimed(a));
        assertFalse(drop.isClaimed(b));

        _claimAs(bob, b);
        assertTrue(drop.isClaimed(b));
        (address claimantA,,) = drop.claimRecord(a);
        (address claimantB,,) = drop.claimRecord(b);
        assertEq(claimantA, alice);
        assertEq(claimantB, bob);

        vm.expectRevert(TimeLockMerkleDropH01.AlreadyClaimed.selector);
        drop.claim(a, MERKLE_ROOT, _noProof());
        vm.expectRevert(TimeLockMerkleDropH01.AlreadyClaimed.selector);
        drop.claim(b, MERKLE_ROOT, _noProof());
    }

    function testFuzz_manyClaimsInOneWord(uint256 word, uint8 count) public {
        word = bound(word, 0, type(uint256).max >> 8);
        vm.warp(UNLOCK_AT);
        for (uint256 bit; bit < count; ++bit) {
            _claimAs(alice, (word << 8) | bit);
        }
        for (uint256 bit; bit < 256; ++bit) {
            assertEq(drop.isClaimed((word << 8) | bit), bit < count);
        }
    }

    /*//////////////////////////////////////////////////////////////
                            CLAIM: PROOFS
    //////////////////////////////////////////////////////////////*/

    function test_invalidProofReverts() public {
        vm.warp(UNLOCK_AT);
        bytes32[] memory proof = new bytes32[](1);
        proof[0] = keccak256("sibling");

        vm.expectRevert(TimeLockMerkleDropH01.InvalidProof.selector);
        drop.claim(0, keccak256("leaf"), proof);
        vm.expectRevert(TimeLockMerkleDropH01.InvalidProof.selector);
        drop.claim(0, keccak256("leaf"), _noProof());
        vm.expectRevert(TimeLockMerkleDropH01.InvalidProof.selector);
        drop.claim(0, bytes32(0), _noProof());
        // The root only proves itself with an empty proof.
        vm.expectRevert(TimeLockMerkleDropH01.InvalidProof.selector);
        drop.claim(0, MERKLE_ROOT, proof);

        assertFalse(drop.isClaimed(0));
    }

    function testFuzz_claimFollowsMerkleProofVerify(uint256 index, bytes32 leaf, bytes32[] memory proof) public {
        vm.warp(UNLOCK_AT);
        bool valid = MerkleProof.verify(proof, MERKLE_ROOT, leaf);
        assertEq(drop.verifyLeaf(leaf, proof), valid);
        if (!valid) {
            vm.expectRevert(TimeLockMerkleDropH01.InvalidProof.selector);
        }
        drop.claim(index, leaf, proof);
        assertEq(drop.isClaimed(index), valid);
    }

    function testFuzz_verifyLeafIgnoresTimeAndState(uint256 timestamp, bytes32 leaf) public {
        vm.warp(timestamp);
        assertEq(drop.verifyLeaf(leaf, _noProof()), leaf == MERKLE_ROOT);
    }

    function test_claimIsNotPayable() public {
        vm.warp(UNLOCK_AT);
        vm.deal(alice, 1 ether);
        vm.prank(alice);
        (bool ok,) =
            address(drop).call{value: 1}(abi.encodeCall(TimeLockMerkleDropH01.claim, (0, MERKLE_ROOT, _noProof())));
        assertFalse(ok);
        assertFalse(drop.isClaimed(0));
    }

    /*//////////////////////////////////////////////////////////////
                         NATIVE ETH AND SWEEP
    //////////////////////////////////////////////////////////////*/

    function _fund(uint256 amount) internal {
        vm.deal(alice, amount);
        vm.prank(alice);
        (bool ok,) = address(drop).call{value: amount}("");
        assertTrue(ok);
    }

    function test_receiveAcceptsEthAtAnyTime() public {
        vm.deal(alice, 3 ether);
        uint256[3] memory times = [uint256(1), UNLOCK_AT, EXPIRES_AT + 1];
        for (uint256 i; i < times.length; ++i) {
            vm.warp(times[i]);
            vm.expectEmit(true, true, true, true, address(drop));
            emit Funded(alice, 1 ether);
            vm.prank(alice);
            (bool ok,) = address(drop).call{value: 1 ether}("");
            assertTrue(ok);
        }
        assertEq(address(drop).balance, 3 ether);
    }

    function test_unknownSelectorReverts() public {
        (bool ok,) = address(drop).call(abi.encodeWithSignature("pause()"));
        assertFalse(ok);
        (ok,) = address(drop).call(abi.encodeWithSignature("transferOwnership(address)", alice));
        assertFalse(ok);
        (ok,) = address(drop).call{value: 1}(abi.encodeWithSignature("mint(address,uint256)", alice, 1));
        assertFalse(ok);
    }

    function test_claimNeverMovesEth() public {
        _fund(5 ether);
        vm.warp(UNLOCK_AT);
        _claimAs(alice, 0);
        _claimAs(bob, 1);
        assertEq(address(drop).balance, 5 ether);
        assertEq(alice.balance, 0);
        assertEq(bob.balance, 0);
    }

    function test_sweepRevertsForOwnerOneSecondBeforeExpiry() public {
        _fund(1 ether);
        vm.warp(EXPIRES_AT - 1);
        vm.expectRevert(TimeLockMerkleDropH01.NotExpired.selector);
        vm.prank(OWNER);
        drop.sweepAfterExpiry(treasury);
        assertEq(address(drop).balance, 1 ether);
    }

    function test_sweepSucceedsForOwnerExactlyAtExpiry() public {
        _fund(1 ether);
        vm.warp(EXPIRES_AT);
        vm.expectEmit(true, true, true, true, address(drop));
        emit Swept(treasury, 1 ether);
        vm.prank(OWNER);
        drop.sweepAfterExpiry(treasury);
        assertEq(address(drop).balance, 0);
        assertEq(treasury.balance, 1 ether);
    }

    function test_sweepRevertsForNonOwnerBeforeAndAfterExpiry() public {
        _fund(1 ether);
        uint256[4] memory times = [uint256(1), UNLOCK_AT, EXPIRES_AT, uint256(EXPIRES_AT) + 30 days];
        for (uint256 i; i < times.length; ++i) {
            vm.warp(times[i]);
            vm.expectRevert(TimeLockMerkleDropH01.NotOwner.selector);
            vm.prank(alice);
            drop.sweepAfterExpiry(payable(alice));
            // The deployer (the factory, on a launch) has no power either.
            vm.expectRevert(TimeLockMerkleDropH01.NotOwner.selector);
            drop.sweepAfterExpiry(treasury);
        }
        assertEq(address(drop).balance, 1 ether);
    }

    function testFuzz_sweepRevertsForAnyNonOwner(address caller, uint256 timestamp, address payable to) public {
        vm.assume(caller != OWNER);
        _fund(1 ether);
        vm.warp(timestamp);
        vm.expectRevert(TimeLockMerkleDropH01.NotOwner.selector);
        vm.prank(caller);
        drop.sweepAfterExpiry(to);
        assertEq(address(drop).balance, 1 ether);
    }

    function testFuzz_sweepTimeGate(uint256 timestamp, uint96 amount) public {
        _fund(amount);
        vm.warp(timestamp);
        vm.prank(OWNER);
        if (timestamp < EXPIRES_AT) {
            vm.expectRevert(TimeLockMerkleDropH01.NotExpired.selector);
            drop.sweepAfterExpiry(treasury);
            assertEq(address(drop).balance, amount);
            assertEq(treasury.balance, 0);
        } else {
            drop.sweepAfterExpiry(treasury);
            assertEq(address(drop).balance, 0);
            assertEq(treasury.balance, amount);
        }
    }

    function test_sweepRejectsZeroAddressAndSelf() public {
        _fund(1 ether);
        vm.warp(EXPIRES_AT);
        vm.startPrank(OWNER);
        vm.expectRevert(TimeLockMerkleDropH01.InvalidRecipient.selector);
        drop.sweepAfterExpiry(payable(address(0)));
        vm.expectRevert(TimeLockMerkleDropH01.InvalidRecipient.selector);
        drop.sweepAfterExpiry(payable(address(drop)));
        vm.stopPrank();
        assertEq(address(drop).balance, 1 ether);
    }

    function test_sweepRevertsWhenRecipientRefusesAndCanBeRetried() public {
        _fund(1 ether);
        vm.warp(EXPIRES_AT);
        address payable refuser = payable(address(new RejectingReceiver()));

        vm.prank(OWNER);
        vm.expectRevert(TimeLockMerkleDropH01.SweepFailed.selector);
        drop.sweepAfterExpiry(refuser);
        assertEq(address(drop).balance, 1 ether);

        vm.prank(OWNER);
        drop.sweepAfterExpiry(treasury);
        assertEq(treasury.balance, 1 ether);
    }

    function test_sweepWithEmptyBalanceIsHarmless() public {
        vm.warp(EXPIRES_AT);
        vm.expectEmit(true, true, true, true, address(drop));
        emit Swept(treasury, 0);
        vm.prank(OWNER);
        drop.sweepAfterExpiry(treasury);
        assertEq(treasury.balance, 0);
    }

    function test_sweepCanRunAgainForEthThatArrivesLater() public {
        _fund(1 ether);
        vm.warp(EXPIRES_AT);
        vm.prank(OWNER);
        drop.sweepAfterExpiry(treasury);

        _fund(2 ether);
        vm.warp(uint256(EXPIRES_AT) + 1 days);
        vm.prank(OWNER);
        drop.sweepAfterExpiry(treasury);
        assertEq(treasury.balance, 3 ether);
        assertEq(address(drop).balance, 0);
    }

    function test_sweepCannotBeReentered() public {
        _fund(1 ether);
        vm.warp(EXPIRES_AT);

        // Put code at the owner's address that calls back into the sweep while it is being paid.
        ReenteringOwner template = new ReenteringOwner(drop);
        vm.etch(OWNER, address(template).code);
        ReenteringOwner attacker = ReenteringOwner(payable(OWNER));

        attacker.sweep();

        assertEq(bytes4(attacker.innerRevert()), ReentrancyGuard.ReentrancyGuardReentrantCall.selector);
        assertEq(attacker.received(), 1 ether);
        assertEq(OWNER.balance, 1 ether);
        assertEq(address(drop).balance, 0);
    }

    function test_sweepDoesNotTouchClaimRecords() public {
        vm.warp(UNLOCK_AT);
        _claimAs(alice, 11);
        _fund(1 ether);
        vm.warp(EXPIRES_AT);
        vm.prank(OWNER);
        drop.sweepAfterExpiry(treasury);
        assertTrue(drop.isClaimed(11));
        (address claimant,,) = drop.claimRecord(11);
        assertEq(claimant, alice);
    }

    /*//////////////////////////////////////////////////////////////
                             DEPLOYED CODE
    //////////////////////////////////////////////////////////////*/

    /// @dev Mirrors the launch's deployment floor: runtime within EIP-170 and free of DELEGATECALL,
    /// CALLCODE and SELFDESTRUCT wherever execution can reach.
    function test_runtimeIsBoundedAndHasNoEscapeOpcodes() public view {
        bytes memory code = address(drop).code;
        assertGt(code.length, 0);
        assertLe(code.length, 24_576);
        bool reachable = true;
        for (uint256 j; j < code.length; ++j) {
            uint8 op = uint8(code[j]);
            if (op == 0x5b) reachable = true;
            if (op >= 0x60 && op <= 0x7f) {
                j += op - 0x5f;
                continue;
            }
            if (reachable) assertTrue(op != 0xf4 && op != 0xf2 && op != 0xff, "forbidden opcode");
            if (op == 0x00 || op == 0x56 || op == 0xf3 || op == 0xfd || op == 0xfe || op == 0xff) reachable = false;
        }
    }

    function test_initCodeFitsAndTakesNoArguments() public {
        bytes memory initCode = type(TimeLockMerkleDropH01).creationCode;
        assertLe(initCode.length, 49_152);
        address created;
        assembly ("memory-safe") {
            created := create2(0, add(initCode, 32), mload(initCode), 0x1234)
        }
        assertTrue(created != address(0));
        assertEq(TimeLockMerkleDropH01(payable(created)).owner(), OWNER);
        assertEq(created.code, address(drop).code);
    }
}
