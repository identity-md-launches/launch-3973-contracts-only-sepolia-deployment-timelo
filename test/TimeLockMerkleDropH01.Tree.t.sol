// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {MerkleProof} from "@openzeppelin/contracts/utils/cryptography/MerkleProof.sol";
import {TimeLockMerkleDropH01} from "../src/TimeLockMerkleDropH01.sol";
import {DropFixture} from "./utils/DropFixture.sol";
import {MerkleTreeLib} from "./utils/MerkleTreeLib.sol";

/// @notice Real multi-leaf Merkle proofs against the production bytecode.
/// @dev The preimages of the production root are the requester's and are not in this repository, so these
/// tests run the production runtime code with only its 32-byte root swapped for a tree built here
/// (`DropFixture._deployTwin`). The leaf encoding used below, the OpenZeppelin "standard" double hash of
/// `(index, account)`, is an example: the contract accepts any 32-byte leaf that proves against its root.
contract TimeLockMerkleDropH01TreeTest is DropFixture {
    uint256 internal constant LEAVES = 7;

    TimeLockMerkleDropH01 internal twin;
    bytes32[] internal leaves;
    address[] internal accounts;
    bytes32 internal root;

    function setUp() public {
        for (uint256 i; i < LEAVES; ++i) {
            address account = makeAddr(string.concat("claimant-", vm.toString(i)));
            accounts.push(account);
            leaves.push(_leaf(i, account));
        }
        root = MerkleTreeLib.root(leaves);
        twin = _deployTwin(root, makeAddr("twin"));
    }

    function _leaf(uint256 index, address account) internal pure returns (bytes32) {
        return keccak256(bytes.concat(keccak256(abi.encode(index, account))));
    }

    function test_twinIsTheProductionCodeWithAnotherRoot() public {
        TimeLockMerkleDropH01 production = new TimeLockMerkleDropH01();
        bytes memory a = address(production).code;
        bytes memory b = address(twin).code;
        assertEq(a.length, b.length);
        assertTrue(keccak256(a) != keccak256(b));

        assertEq(twin.MERKLE_ROOT(), root);
        assertEq(twin.UNLOCK_AT(), UNLOCK_AT);
        assertEq(twin.EXPIRES_AT(), EXPIRES_AT);
        assertEq(twin.DROP_HOUR(), DROP_HOUR);
        assertEq(twin.owner(), OWNER);
        assertEq(twin.symbol(), "TLMD01");

        // Swapping the root back gives the production code again: nothing else differs.
        TimeLockMerkleDropH01 back = _deployTwin(MERKLE_ROOT, makeAddr("back"));
        assertEq(address(back).code, a);
    }

    function test_treeHelperAgreesWithOpenZeppelin() public view {
        for (uint256 i; i < LEAVES; ++i) {
            bytes32[] memory proof = MerkleTreeLib.proof(leaves, i);
            assertTrue(MerkleProof.verify(proof, root, leaves[i]));
            assertTrue(twin.verifyLeaf(leaves[i], proof));
        }
    }

    function test_everyLeafClaimsWithItsProofAtUnlock() public {
        vm.warp(UNLOCK_AT);
        for (uint256 i; i < LEAVES; ++i) {
            bytes32[] memory proof = MerkleTreeLib.proof(leaves, i);
            vm.expectEmit(true, true, true, true, address(twin));
            emit DropClaimed(DROP_HOUR, i, accounts[i], leaves[i], UNLOCK_AT);
            vm.prank(accounts[i]);
            twin.claim(i, leaves[i], proof);

            assertTrue(twin.isClaimed(i));
            (address claimant, bytes32 leaf, uint64 claimedAt) = twin.claimRecord(i);
            assertEq(claimant, accounts[i]);
            assertEq(leaf, leaves[i]);
            assertEq(claimedAt, UNLOCK_AT);
        }
    }

    function test_realProofTimeBoundaries() public {
        bytes32[] memory proof0 = MerkleTreeLib.proof(leaves, 0);
        bytes32[] memory proof1 = MerkleTreeLib.proof(leaves, 1);

        vm.warp(UNLOCK_AT - 1);
        vm.expectRevert(TimeLockMerkleDropH01.NotYetUnlocked.selector);
        vm.prank(accounts[0]);
        twin.claim(0, leaves[0], proof0);

        vm.warp(UNLOCK_AT);
        vm.prank(accounts[0]);
        twin.claim(0, leaves[0], proof0);

        vm.expectRevert(TimeLockMerkleDropH01.AlreadyClaimed.selector);
        vm.prank(accounts[0]);
        twin.claim(0, leaves[0], proof0);

        vm.warp(EXPIRES_AT - 1);
        vm.prank(accounts[1]);
        twin.claim(1, leaves[1], proof1);

        vm.warp(EXPIRES_AT);
        bytes32[] memory proof2 = MerkleTreeLib.proof(leaves, 2);
        vm.expectRevert(TimeLockMerkleDropH01.DropExpired.selector);
        vm.prank(accounts[2]);
        twin.claim(2, leaves[2], proof2);

        assertTrue(twin.isClaimed(0));
        assertTrue(twin.isClaimed(1));
        assertFalse(twin.isClaimed(2));
    }

    function test_wrongProofsRevert() public {
        vm.warp(UNLOCK_AT);
        bytes32[] memory proof0 = MerkleTreeLib.proof(leaves, 0);
        bytes32[] memory proof1 = MerkleTreeLib.proof(leaves, 1);

        // Another leaf's proof.
        vm.expectRevert(TimeLockMerkleDropH01.InvalidProof.selector);
        twin.claim(0, leaves[0], MerkleTreeLib.proof(leaves, 4));

        // A leaf that is not in the tree.
        vm.expectRevert(TimeLockMerkleDropH01.InvalidProof.selector);
        twin.claim(0, _leaf(0, address(this)), proof0);

        // An empty proof for a real leaf.
        vm.expectRevert(TimeLockMerkleDropH01.InvalidProof.selector);
        twin.claim(0, leaves[0], _noProof());

        // A truncated proof.
        bytes32[] memory truncated = new bytes32[](proof1.length - 1);
        for (uint256 i; i < truncated.length; ++i) {
            truncated[i] = proof1[i];
        }
        vm.expectRevert(TimeLockMerkleDropH01.InvalidProof.selector);
        twin.claim(1, leaves[1], truncated);

        // A proof with one extra element.
        bytes32[] memory extended = new bytes32[](proof1.length + 1);
        for (uint256 i; i < proof1.length; ++i) {
            extended[i] = proof1[i];
        }
        extended[proof1.length] = keccak256("extra");
        vm.expectRevert(TimeLockMerkleDropH01.InvalidProof.selector);
        twin.claim(1, leaves[1], extended);

        // The production root means nothing to another tree.
        vm.expectRevert(TimeLockMerkleDropH01.InvalidProof.selector);
        twin.claim(0, MERKLE_ROOT, _noProof());

        for (uint256 i; i < LEAVES; ++i) {
            assertFalse(twin.isClaimed(i));
        }
    }

    function testFuzz_tamperedProofReverts(uint256 position, uint256 element, uint8 bit) public {
        position = bound(position, 0, LEAVES - 1);
        bytes32[] memory proof = MerkleTreeLib.proof(leaves, position);
        element = bound(element, 0, proof.length - 1);
        proof[element] ^= bytes32(uint256(1) << bit);

        vm.warp(UNLOCK_AT);
        assertFalse(twin.verifyLeaf(leaves[position], proof));
        vm.expectRevert(TimeLockMerkleDropH01.InvalidProof.selector);
        twin.claim(position, leaves[position], proof);
    }

    function testFuzz_tamperedLeafReverts(uint256 position, uint8 bit) public {
        position = bound(position, 0, LEAVES - 1);
        bytes32[] memory proof = MerkleTreeLib.proof(leaves, position);
        bytes32 leaf = leaves[position] ^ bytes32(uint256(1) << bit);

        vm.warp(UNLOCK_AT);
        assertFalse(twin.verifyLeaf(leaf, proof));
        vm.expectRevert(TimeLockMerkleDropH01.InvalidProof.selector);
        twin.claim(position, leaf, proof);
    }

    /// @dev Random trees of 1 to 33 leaves: every leaf claims once, inside the window only.
    function testFuzz_randomTree(bytes32 seed, uint256 size, uint256 timestamp) public {
        size = bound(size, 1, 33);
        timestamp = bound(timestamp, UNLOCK_AT, EXPIRES_AT - 1);
        bytes32[] memory tree = new bytes32[](size);
        for (uint256 i; i < size; ++i) {
            tree[i] = keccak256(abi.encode(seed, i));
        }
        TimeLockMerkleDropH01 fuzzTwin = _deployTwin(MerkleTreeLib.root(tree), makeAddr("fuzz-twin"));

        for (uint256 i; i < size; ++i) {
            bytes32[] memory proof = MerkleTreeLib.proof(tree, i);
            address who = address(uint160(uint256(keccak256(abi.encode("who", seed, i)))));

            vm.warp(UNLOCK_AT - 1);
            vm.expectRevert(TimeLockMerkleDropH01.NotYetUnlocked.selector);
            fuzzTwin.claim(i, tree[i], proof);

            vm.warp(timestamp);
            assertTrue(fuzzTwin.verifyLeaf(tree[i], proof));
            vm.prank(who);
            fuzzTwin.claim(i, tree[i], proof);

            vm.expectRevert(TimeLockMerkleDropH01.AlreadyClaimed.selector);
            fuzzTwin.claim(i, tree[i], proof);

            (address claimant, bytes32 leaf, uint64 claimedAt) = fuzzTwin.claimRecord(i);
            assertEq(claimant, who);
            assertEq(leaf, tree[i]);
            assertEq(claimedAt, timestamp);
        }

        vm.warp(EXPIRES_AT);
        vm.expectRevert(TimeLockMerkleDropH01.DropExpired.selector);
        fuzzTwin.claim(size, tree[0], MerkleTreeLib.proof(tree, 0));
    }

    /*//////////////////////////////////////////////////////////////
          DOCUMENTED BEHAVIOUR OF THE SPECIFIED INTERFACE (README)
    //////////////////////////////////////////////////////////////*/

    /// @dev The leaf is the caller's argument, not something the contract derives from `index` or
    /// `msg.sender`: a valid leaf and proof can be recorded under any free index by any caller.
    function test_documented_leafIsNotBoundToIndexOrCaller() public {
        vm.warp(UNLOCK_AT);
        bytes32[] memory proof = MerkleTreeLib.proof(leaves, 0);
        address stranger = makeAddr("stranger");

        vm.prank(stranger);
        twin.claim(999, leaves[0], proof);
        (address claimant, bytes32 leaf,) = twin.claimRecord(999);
        assertEq(claimant, stranger);
        assertEq(leaf, leaves[0]);

        // The intended claimant is not blocked: index 0 is still free.
        vm.prank(accounts[0]);
        twin.claim(0, leaves[0], proof);
        assertTrue(twin.isClaimed(0));
    }

    /// @dev `MerkleProof.verify` accepts the root with an empty proof and any inner node with its path.
    /// Records carry the leaf so that readers can tell these apart from the published leaves.
    function test_documented_rootAndInnerNodesVerify() public {
        vm.warp(UNLOCK_AT);
        assertTrue(twin.verifyLeaf(root, _noProof()));
        twin.claim(1000, root, _noProof());
        (, bytes32 leaf,) = twin.claimRecord(1000);
        assertEq(leaf, root);

        bytes32 inner = MerkleTreeLib.hashPair(leaves[0], leaves[1]);
        bytes32[] memory proof0 = MerkleTreeLib.proof(leaves, 0);
        bytes32[] memory innerProof = new bytes32[](proof0.length - 1);
        for (uint256 i; i < innerProof.length; ++i) {
            innerProof[i] = proof0[i + 1];
        }
        assertTrue(twin.verifyLeaf(inner, innerProof));
    }
}
