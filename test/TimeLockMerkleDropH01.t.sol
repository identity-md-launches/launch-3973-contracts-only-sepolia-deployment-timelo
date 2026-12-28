// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {MerkleProof} from "@openzeppelin/contracts/utils/cryptography/MerkleProof.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {TimeLockMerkleDropH01} from "../src/TimeLockMerkleDropH01.sol";
import {DropFixture} from "./utils/DropFixture.sol";
import {MerkleTreeLib} from "./utils/MerkleTreeLib.sol";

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

/// @notice Unit, fuzz and vm.warp tests.
/// @dev `drop` is the production contract exactly as it is deployed. The entries behind its root are the
/// requester's and are not in this repository, so nothing can be claimed on it here: it is used for
/// everything that needs no claim, and for proving that it refuses what it must refuse. `twin` is the same
/// runtime code with only the 32-byte root replaced by the root of a tree built in the test
/// (`DropFixture._deployTwin`); every successful claim runs there, with a real leaf and a real proof.
contract TimeLockMerkleDropH01Test is DropFixture {
    TimeLockMerkleDropH01 internal drop;
    TimeLockMerkleDropH01 internal twin;

    /// @dev The entries of the tree currently behind `twin`.
    uint256[] internal treeIndexes;
    bytes32[] internal treeLeaves;

    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");
    address payable internal treasury = payable(makeAddr("treasury"));

    function setUp() public {
        drop = new TimeLockMerkleDropH01();

        uint256[] memory indexes = new uint256[](7);
        address[] memory accounts = new address[](7);
        (indexes[0], accounts[0]) = (0, alice);
        (indexes[1], accounts[1]) = (1, bob);
        (indexes[2], accounts[2]) = (3, alice);
        (indexes[3], accounts[3]) = (7, alice);
        (indexes[4], accounts[4]) = (9, alice);
        (indexes[5], accounts[5]) = (11, alice);
        (indexes[6], accounts[6]) = (42, bob);
        twin = _plant(indexes, accounts, "twin");
    }

    /// @dev Builds the tree of `(indexes[i], accounts[i])` entries and installs the production code with
    /// that tree's root.
    function _plant(uint256[] memory indexes, address[] memory accounts, string memory label)
        internal
        returns (TimeLockMerkleDropH01 planted)
    {
        treeIndexes = indexes;
        treeLeaves = _leavesOf(indexes, accounts);
        planted = _deployTwin(MerkleTreeLib.root(treeLeaves), makeAddr(label));
    }

    /// @dev The leaf and proof of the entry listed for `index` in the tree behind `twin`.
    function _entry(uint256 index) internal view returns (bytes32 leaf, bytes32[] memory proof) {
        for (uint256 position; position < treeIndexes.length; ++position) {
            if (treeIndexes[position] == index) {
                return (treeLeaves[position], MerkleTreeLib.proof(treeLeaves, position));
            }
        }
        revert("index not in the test tree");
    }

    /// @dev Calls `twin.claim` as `who` with the listed leaf and proof of `index`.
    function _claimAs(address who, uint256 index) internal {
        (bytes32 leaf, bytes32[] memory proof) = _entry(index);
        vm.prank(who);
        twin.claim(index, leaf, proof);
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
        assertEq(twin.totalSupply(), 0);
    }

    /// @dev The leaf encoding is the OpenZeppelin StandardMerkleTree one for `["uint256", "address"]`.
    function testFuzz_leafOfIsTheStandardDoubleHash(uint256 index, address account) public view {
        bytes32 expected = keccak256(bytes.concat(keccak256(abi.encode(index, account))));
        assertEq(drop.leafOf(index, account), expected);
        assertEq(twin.leafOf(index, account), expected);
        assertEq(_leaf(index, account), expected);
    }

    function test_leafOfSeparatesIndexesAndAccounts() public view {
        assertTrue(drop.leafOf(0, alice) != drop.leafOf(1, alice));
        assertTrue(drop.leafOf(0, alice) != drop.leafOf(0, bob));
        assertTrue(drop.leafOf(0, alice) != MERKLE_ROOT);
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
        (bytes32 leaf, bytes32[] memory proof) = _entry(0);
        assertTrue(twin.verifyLeaf(leaf, proof));
        vm.expectRevert(TimeLockMerkleDropH01.NotYetUnlocked.selector);
        vm.prank(alice);
        twin.claim(0, leaf, proof);
        assertFalse(twin.isClaimed(0));

        // The production contract answers with the time lock before it looks at the leaf.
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
        // A claim that would be valid inside the window.
        vm.expectRevert(TimeLockMerkleDropH01.NotYetUnlocked.selector);
        _claimAs(bob, 42);
    }

    function test_claimSucceedsExactlyAtUnlock() public {
        vm.warp(UNLOCK_AT);
        vm.expectEmit(true, true, true, true, address(twin));
        emit DropClaimed(DROP_HOUR, 7, alice, _leaf(7, alice), UNLOCK_AT);
        _claimAs(alice, 7);

        assertTrue(twin.isClaimed(7));
        (address claimant, bytes32 leaf, uint64 claimedAt) = twin.claimRecord(7);
        assertEq(claimant, alice);
        assertEq(leaf, _leaf(7, alice));
        assertEq(claimedAt, UNLOCK_AT);
    }

    function test_claimSucceedsOneSecondBeforeExpiry() public {
        vm.warp(EXPIRES_AT - 1);
        vm.expectEmit(true, true, true, true, address(twin));
        emit DropClaimed(DROP_HOUR, 42, bob, _leaf(42, bob), EXPIRES_AT - 1);
        _claimAs(bob, 42);

        assertTrue(twin.isClaimed(42));
        (address claimant, bytes32 leaf, uint64 claimedAt) = twin.claimRecord(42);
        assertEq(claimant, bob);
        assertEq(leaf, _leaf(42, bob));
        assertEq(claimedAt, EXPIRES_AT - 1);
    }

    function test_claimRevertsExactlyAtExpiry() public {
        vm.warp(EXPIRES_AT);
        vm.expectRevert(TimeLockMerkleDropH01.DropExpired.selector);
        _claimAs(alice, 0);
        assertFalse(twin.isClaimed(0));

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
        // A claim that was valid one second before the boundary.
        vm.expectRevert(TimeLockMerkleDropH01.DropExpired.selector);
        _claimAs(bob, 42);
    }

    function testFuzz_claimSucceedsAnywhereInsideTheWindow(uint256 timestamp, uint256 index, address who) public {
        timestamp = bound(timestamp, UNLOCK_AT, EXPIRES_AT - 1);
        uint256[] memory indexes = new uint256[](2);
        address[] memory accounts = new address[](2);
        (indexes[0], accounts[0]) = (index, who);
        unchecked {
            (indexes[1], accounts[1]) = (index + 1, bob);
        }
        twin = _plant(indexes, accounts, "fuzz-twin");

        vm.warp(timestamp);
        vm.expectEmit(true, true, true, true, address(twin));
        emit DropClaimed(DROP_HOUR, index, who, _leaf(index, who), uint64(timestamp));
        _claimAs(who, index);

        assertTrue(twin.isClaimed(index));
        (address claimant, bytes32 leaf, uint64 claimedAt) = twin.claimRecord(index);
        assertEq(claimant, who);
        assertEq(leaf, _leaf(index, who));
        assertEq(claimedAt, timestamp);
    }

    /*//////////////////////////////////////////////////////////////
                        CLAIM: DUPLICATES AND BITMAP
    //////////////////////////////////////////////////////////////*/

    function test_duplicateClaimReverts() public {
        vm.warp(UNLOCK_AT);
        _claimAs(alice, 3);

        vm.expectRevert(TimeLockMerkleDropH01.AlreadyClaimed.selector);
        _claimAs(alice, 3);

        vm.warp(EXPIRES_AT - 1);
        vm.expectRevert(TimeLockMerkleDropH01.AlreadyClaimed.selector);
        _claimAs(alice, 3);
        vm.expectRevert(TimeLockMerkleDropH01.AlreadyClaimed.selector);
        _claimAs(bob, 3);

        (address claimant, bytes32 leaf, uint64 claimedAt) = twin.claimRecord(3);
        assertEq(claimant, alice);
        assertEq(leaf, _leaf(3, alice));
        assertEq(claimedAt, UNLOCK_AT);
    }

    /// @dev A claimed entry cannot be recorded a second time anywhere: not at its own index
    /// (`AlreadyClaimed`) and not at any other (`InvalidProof`, the leaf belongs to its index).
    function test_claimedLeafCannotBeReusedAtAnotherIndex() public {
        vm.warp(UNLOCK_AT);
        _claimAs(alice, 3);
        (bytes32 leaf, bytes32[] memory proof) = _entry(3);

        uint256[4] memory others = [uint256(4), 7, 1 << 200, type(uint256).max];
        for (uint256 i; i < others.length; ++i) {
            vm.expectRevert(TimeLockMerkleDropH01.InvalidProof.selector);
            vm.prank(alice);
            twin.claim(others[i], leaf, proof);
            assertFalse(twin.isClaimed(others[i]));
        }
    }

    function test_checkOrder_alreadyClaimedBeforeInvalidProof() public {
        vm.warp(UNLOCK_AT);
        _claimAs(alice, 3);
        vm.expectRevert(TimeLockMerkleDropH01.AlreadyClaimed.selector);
        twin.claim(3, bytes32(uint256(1)), _noProof());
    }

    function test_checkOrder_expiredBeforeAlreadyClaimed() public {
        vm.warp(UNLOCK_AT);
        _claimAs(alice, 3);
        vm.warp(EXPIRES_AT);
        vm.expectRevert(TimeLockMerkleDropH01.DropExpired.selector);
        _claimAs(alice, 3);
    }

    function test_recordsSurviveExpiry() public {
        vm.warp(UNLOCK_AT + 5);
        _claimAs(alice, 9);
        vm.warp(uint256(EXPIRES_AT) + 365 days);
        assertTrue(twin.isClaimed(9));
        (address claimant, bytes32 leaf, uint64 claimedAt) = twin.claimRecord(9);
        assertEq(claimant, alice);
        assertEq(leaf, _leaf(9, alice));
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
        uint256[6] memory indexes = [uint256(0), 255, 256, 511, 512, type(uint256).max];
        uint256[] memory treeIndexes_ = new uint256[](indexes.length);
        address[] memory accounts = new address[](indexes.length);
        for (uint256 i; i < indexes.length; ++i) {
            (treeIndexes_[i], accounts[i]) = (indexes[i], alice);
        }
        twin = _plant(treeIndexes_, accounts, "boundary-twin");

        vm.warp(UNLOCK_AT);
        for (uint256 i; i < indexes.length; ++i) {
            assertFalse(twin.isClaimed(indexes[i]));
            _claimAs(alice, indexes[i]);
            assertTrue(twin.isClaimed(indexes[i]));
            for (uint256 j = i + 1; j < indexes.length; ++j) {
                assertFalse(twin.isClaimed(indexes[j]));
            }
        }
        assertFalse(twin.isClaimed(1));
        assertFalse(twin.isClaimed(254));
        assertFalse(twin.isClaimed(257));
        assertFalse(twin.isClaimed(type(uint256).max - 1));
    }

    function testFuzz_bitmapIsolatesIndexes(uint256 a, uint256 b) public {
        vm.assume(a != b);
        uint256[] memory indexes = new uint256[](2);
        address[] memory accounts = new address[](2);
        (indexes[0], accounts[0]) = (a, alice);
        (indexes[1], accounts[1]) = (b, bob);
        twin = _plant(indexes, accounts, "fuzz-twin");

        vm.warp(UNLOCK_AT);
        _claimAs(alice, a);
        assertTrue(twin.isClaimed(a));
        assertFalse(twin.isClaimed(b));

        _claimAs(bob, b);
        assertTrue(twin.isClaimed(b));
        (address claimantA,,) = twin.claimRecord(a);
        (address claimantB,,) = twin.claimRecord(b);
        assertEq(claimantA, alice);
        assertEq(claimantB, bob);

        vm.expectRevert(TimeLockMerkleDropH01.AlreadyClaimed.selector);
        _claimAs(alice, a);
        vm.expectRevert(TimeLockMerkleDropH01.AlreadyClaimed.selector);
        _claimAs(bob, b);
    }

    function testFuzz_manyClaimsInOneWord(uint256 word, uint256 count) public {
        word = bound(word, 0, type(uint256).max >> 8);
        count = bound(count, 0, 40);
        // `count` entries in one bitmap word, in scattered bit positions, plus one entry that stays unclaimed.
        uint256[] memory indexes = new uint256[](count + 1);
        address[] memory accounts = new address[](count + 1);
        for (uint256 i; i < count; ++i) {
            (indexes[i], accounts[i]) = ((word << 8) | ((i * 6) % 255), alice);
        }
        (indexes[count], accounts[count]) = ((word << 8) | 255, bob);
        twin = _plant(indexes, accounts, "fuzz-twin");

        vm.warp(UNLOCK_AT);
        for (uint256 i; i < count; ++i) {
            _claimAs(alice, indexes[i]);
        }
        uint256 claimed;
        for (uint256 bit; bit < 256; ++bit) {
            if (twin.isClaimed((word << 8) | bit)) ++claimed;
        }
        assertEq(claimed, count);
        for (uint256 i; i < count; ++i) {
            assertTrue(twin.isClaimed(indexes[i]));
        }
        assertFalse(twin.isClaimed(indexes[count]));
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
        vm.expectRevert(TimeLockMerkleDropH01.InvalidProof.selector);
        drop.claim(0, MERKLE_ROOT, proof);
        // The caller's own leaf, but nothing that proves it is in the tree.
        vm.expectRevert(TimeLockMerkleDropH01.InvalidProof.selector);
        drop.claim(0, _leaf(0, address(this)), _noProof());
        vm.expectRevert(TimeLockMerkleDropH01.InvalidProof.selector);
        drop.claim(0, _leaf(0, address(this)), proof);

        assertFalse(drop.isClaimed(0));
    }

    /// @dev The public root proves itself with an empty proof, so `verifyLeaf` is true for it. `claim` on the
    /// production contract refuses it from everyone, at every index: it is nobody's leaf.
    function test_productionRejectsTheRootAsALeaf() public {
        assertTrue(drop.verifyLeaf(MERKLE_ROOT, _noProof()));

        address[4] memory callers = [alice, bob, OWNER, address(this)];
        uint256[4] memory indexes = [uint256(0), 1, 255, type(uint256).max];
        uint256[3] memory times = [uint256(UNLOCK_AT), UNLOCK_AT + 12 hours, EXPIRES_AT - 1];
        for (uint256 t; t < times.length; ++t) {
            vm.warp(times[t]);
            for (uint256 c; c < callers.length; ++c) {
                for (uint256 i; i < indexes.length; ++i) {
                    vm.expectRevert(TimeLockMerkleDropH01.InvalidProof.selector);
                    vm.prank(callers[c]);
                    drop.claim(indexes[i], MERKLE_ROOT, _noProof());
                    assertFalse(drop.isClaimed(indexes[i]));
                }
            }
        }
    }

    function testFuzz_productionRejectsTheRootAsALeaf(uint256 index, address caller, uint256 timestamp) public {
        timestamp = bound(timestamp, UNLOCK_AT, EXPIRES_AT - 1);
        vm.warp(timestamp);
        vm.expectRevert(TimeLockMerkleDropH01.InvalidProof.selector);
        vm.prank(caller);
        drop.claim(index, MERKLE_ROOT, _noProof());
        assertFalse(drop.isClaimed(index));
        (address claimant,,) = drop.claimRecord(index);
        assertEq(claimant, address(0));
    }

    /// @dev A claim is accepted exactly when the leaf is the caller's own for that index and it proves.
    function testFuzz_claimNeedsTheCallersLeafAndAProof(
        uint256 index,
        address caller,
        bytes32 leaf,
        bytes32[] memory proof
    ) public {
        vm.warp(UNLOCK_AT);
        bool member = MerkleProof.verify(proof, MERKLE_ROOT, leaf);
        assertEq(drop.verifyLeaf(leaf, proof), member);
        bool valid = member && leaf == drop.leafOf(index, caller);
        if (!valid) {
            vm.expectRevert(TimeLockMerkleDropH01.InvalidProof.selector);
        }
        vm.prank(caller);
        drop.claim(index, leaf, proof);
        assertEq(drop.isClaimed(index), valid);
    }

    /// @dev The same with the caller's real leaf and a random proof.
    function testFuzz_ownLeafWithoutAValidProofReverts(uint256 index, address caller, bytes32[] memory proof) public {
        vm.warp(UNLOCK_AT);
        bytes32 leaf = _leaf(index, caller);
        vm.assume(!MerkleProof.verify(proof, MERKLE_ROOT, leaf));
        vm.expectRevert(TimeLockMerkleDropH01.InvalidProof.selector);
        vm.prank(caller);
        drop.claim(index, leaf, proof);
        assertFalse(drop.isClaimed(index));
    }

    function testFuzz_verifyLeafIgnoresTimeAndState(uint256 timestamp, bytes32 leaf) public {
        vm.warp(timestamp);
        assertEq(drop.verifyLeaf(leaf, _noProof()), leaf == MERKLE_ROOT);
    }

    function test_claimIsNotPayable() public {
        vm.warp(UNLOCK_AT);
        (bytes32 leaf, bytes32[] memory proof) = _entry(0);
        bytes memory callData = abi.encodeCall(TimeLockMerkleDropH01.claim, (0, leaf, proof));
        vm.deal(alice, 1 ether);
        vm.prank(alice);
        (bool ok,) = address(twin).call{value: 1}(callData);
        assertFalse(ok);
        assertFalse(twin.isClaimed(0));

        vm.prank(alice);
        (ok,) = address(twin).call(callData);
        assertTrue(ok);
        assertTrue(twin.isClaimed(0));
    }

    /*//////////////////////////////////////////////////////////////
                         NATIVE ETH AND SWEEP
    //////////////////////////////////////////////////////////////*/

    function _fundTo(address target, uint256 amount) internal {
        vm.deal(alice, amount);
        vm.prank(alice);
        (bool ok,) = target.call{value: amount}("");
        assertTrue(ok);
    }

    function _fund(uint256 amount) internal {
        _fundTo(address(drop), amount);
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
        _fundTo(address(twin), 5 ether);
        vm.warp(UNLOCK_AT);
        _claimAs(alice, 0);
        _claimAs(bob, 1);
        assertEq(address(twin).balance, 5 ether);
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
        _fundTo(address(twin), 1 ether);
        vm.warp(EXPIRES_AT);
        vm.prank(OWNER);
        twin.sweepAfterExpiry(treasury);
        assertEq(treasury.balance, 1 ether);
        assertTrue(twin.isClaimed(11));
        (address claimant, bytes32 leaf, uint64 claimedAt) = twin.claimRecord(11);
        assertEq(claimant, alice);
        assertEq(leaf, _leaf(11, alice));
        assertEq(claimedAt, UNLOCK_AT);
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
