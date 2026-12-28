// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {MerkleProof} from "@openzeppelin/contracts/utils/cryptography/MerkleProof.sol";
import {TimeLockMerkleDropH01} from "../src/TimeLockMerkleDropH01.sol";
import {DropFixture} from "./utils/DropFixture.sol";
import {MerkleTreeLib} from "./utils/MerkleTreeLib.sol";

/// @notice Real multi-leaf Merkle proofs against the production bytecode.
/// @dev The entries behind the production root are the requester's and are not in this repository, so these
/// tests run the production runtime code with only its 32-byte root swapped for a tree built here
/// (`DropFixture._deployTwin`). Leaves are the ones `claim` requires: the OpenZeppelin StandardMerkleTree
/// leaf of `(uint256 index, address account)`.
contract TimeLockMerkleDropH01TreeTest is DropFixture {
    uint256 internal constant LEAVES = 7;

    TimeLockMerkleDropH01 internal twin;
    bytes32[] internal leaves;
    address[] internal accounts;
    bytes32 internal root;

    address internal mallory = address(0xBAD);

    function setUp() public {
        for (uint256 i; i < LEAVES; ++i) {
            address account = makeAddr(string.concat("claimant-", vm.toString(i)));
            accounts.push(account);
            leaves.push(_leaf(i, account));
        }
        root = MerkleTreeLib.root(leaves);
        twin = _deployTwin(root, makeAddr("twin"));
    }

    function _expectInvalid(
        TimeLockMerkleDropH01 target,
        address caller,
        uint256 index,
        bytes32 leaf,
        bytes32[] memory proof
    ) internal {
        vm.expectRevert(TimeLockMerkleDropH01.InvalidProof.selector);
        vm.prank(caller);
        target.claim(index, leaf, proof);
        assertFalse(target.isClaimed(index));
        (address claimant,,) = target.claimRecord(index);
        assertEq(claimant, address(0));
    }

    function _pair(bytes32 a, bytes32 b) internal pure returns (bytes32[] memory proof) {
        proof = new bytes32[](2);
        (proof[0], proof[1]) = (a, b);
    }

    function _one(bytes32 a) internal pure returns (bytes32[] memory proof) {
        proof = new bytes32[](1);
        proof[0] = a;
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
            assertEq(twin.leafOf(i, accounts[i]), leaves[i]);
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

    /// @dev Every call here comes from the entry's own account with its own leaf, so what is refused is the proof.
    function test_wrongProofsRevert() public {
        vm.warp(UNLOCK_AT);
        bytes32[] memory proof0 = MerkleTreeLib.proof(leaves, 0);
        bytes32[] memory proof1 = MerkleTreeLib.proof(leaves, 1);

        // Another leaf's proof.
        _expectInvalid(twin, accounts[0], 0, leaves[0], MerkleTreeLib.proof(leaves, 4));

        // An entry that is not in the tree, with a listed entry's proof.
        _expectInvalid(twin, address(this), 0, _leaf(0, address(this)), proof0);
        _expectInvalid(twin, accounts[0], LEAVES, _leaf(LEAVES, accounts[0]), proof0);

        // An empty proof for a real leaf.
        _expectInvalid(twin, accounts[0], 0, leaves[0], _noProof());

        // A truncated proof.
        bytes32[] memory truncated = new bytes32[](proof1.length - 1);
        for (uint256 i; i < truncated.length; ++i) {
            truncated[i] = proof1[i];
        }
        _expectInvalid(twin, accounts[1], 1, leaves[1], truncated);

        // A proof with one extra element.
        bytes32[] memory extended = new bytes32[](proof1.length + 1);
        for (uint256 i; i < proof1.length; ++i) {
            extended[i] = proof1[i];
        }
        extended[proof1.length] = keccak256("extra");
        _expectInvalid(twin, accounts[1], 1, leaves[1], extended);

        // The production root means nothing to another tree.
        _expectInvalid(twin, accounts[0], 0, MERKLE_ROOT, _noProof());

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
        _expectInvalid(twin, accounts[position], position, leaves[position], proof);
    }

    function testFuzz_tamperedLeafReverts(uint256 position, uint8 bit) public {
        position = bound(position, 0, LEAVES - 1);
        bytes32[] memory proof = MerkleTreeLib.proof(leaves, position);
        bytes32 leaf = leaves[position] ^ bytes32(uint256(1) << bit);

        vm.warp(UNLOCK_AT);
        assertFalse(twin.verifyLeaf(leaf, proof));
        _expectInvalid(twin, accounts[position], position, leaf, proof);
    }

    /// @dev An entry is claimable by its own account at its own index and by nothing else: not by another
    /// caller with the same calldata, not by another caller with their own leaf, not at another index.
    function testFuzz_onlyTheListedAccountClaimsItsIndex(uint256 position, address caller, uint256 index) public {
        position = bound(position, 0, LEAVES - 1);
        vm.assume(caller != accounts[position]);
        vm.assume(index != position);
        bytes32[] memory proof = MerkleTreeLib.proof(leaves, position);
        vm.warp(UNLOCK_AT);

        _expectInvalid(twin, caller, position, leaves[position], proof);
        _expectInvalid(twin, caller, position, _leaf(position, caller), proof);
        _expectInvalid(twin, accounts[position], index, leaves[position], proof);
        _expectInvalid(twin, accounts[position], index, _leaf(index, accounts[position]), proof);
        _expectInvalid(twin, caller, index, leaves[position], proof);

        vm.prank(accounts[position]);
        twin.claim(position, leaves[position], proof);
        (address claimant, bytes32 leaf,) = twin.claimRecord(position);
        assertEq(claimant, accounts[position]);
        assertEq(leaf, leaves[position]);
    }

    /// @dev Random trees of 1 to 33 entries: every entry claims once, inside the window only.
    function testFuzz_randomTree(bytes32 seed, uint256 size, uint256 timestamp) public {
        size = bound(size, 1, 33);
        timestamp = bound(timestamp, UNLOCK_AT, EXPIRES_AT - 1);
        bytes32[] memory tree = new bytes32[](size);
        address[] memory who = new address[](size);
        for (uint256 i; i < size; ++i) {
            who[i] = address(uint160(uint256(keccak256(abi.encode("who", seed, i)))));
            tree[i] = _leaf(i, who[i]);
        }
        TimeLockMerkleDropH01 fuzzTwin = _deployTwin(MerkleTreeLib.root(tree), makeAddr("fuzz-twin"));

        for (uint256 i; i < size; ++i) {
            bytes32[] memory proof = MerkleTreeLib.proof(tree, i);

            vm.warp(UNLOCK_AT - 1);
            vm.expectRevert(TimeLockMerkleDropH01.NotYetUnlocked.selector);
            vm.prank(who[i]);
            fuzzTwin.claim(i, tree[i], proof);

            vm.warp(timestamp);
            assertTrue(fuzzTwin.verifyLeaf(tree[i], proof));
            _expectInvalid(fuzzTwin, mallory, i, tree[i], proof);
            vm.prank(who[i]);
            fuzzTwin.claim(i, tree[i], proof);

            vm.expectRevert(TimeLockMerkleDropH01.AlreadyClaimed.selector);
            vm.prank(who[i]);
            fuzzTwin.claim(i, tree[i], proof);

            (address claimant, bytes32 leaf, uint64 claimedAt) = fuzzTwin.claimRecord(i);
            assertEq(claimant, who[i]);
            assertEq(leaf, tree[i]);
            assertEq(claimedAt, timestamp);
        }

        vm.warp(EXPIRES_AT);
        vm.expectRevert(TimeLockMerkleDropH01.DropExpired.selector);
        vm.prank(who[0]);
        fuzzTwin.claim(0, tree[0], MerkleTreeLib.proof(tree, 0));
    }

    /// @dev A tree with one entry has that entry's leaf as its root and an empty proof. The listed account
    /// still claims, and the root is still worthless to anyone else.
    function test_singleEntryTree() public {
        address only = makeAddr("only");
        bytes32 leaf = _leaf(5, only);
        TimeLockMerkleDropH01 single = _deployTwin(leaf, makeAddr("single-twin"));
        vm.warp(UNLOCK_AT);

        _expectInvalid(single, mallory, 5, leaf, _noProof());
        _expectInvalid(single, mallory, 0, leaf, _noProof());
        _expectInvalid(single, only, 6, leaf, _noProof());

        vm.prank(only);
        single.claim(5, leaf, _noProof());
        (address claimant,,) = single.claimRecord(5);
        assertEq(claimant, only);
    }

    /*//////////////////////////////////////////////////////////////
        A TREE BUILT BY OPENZEPPELIN'S OWN LIBRARY (npm: openzeppelin/merkle-tree)
    //////////////////////////////////////////////////////////////*/

    /// @dev Root, leaves and proofs below were produced by `StandardMerkleTree.of(values, ["uint256",
    /// "address"])` of the npm package openzeppelin/merkle-tree 1.0.8 for the entries (7, 0xA0), (107, 0xA1), (207, 0xA2),
    /// (307, 0xA3), (407, 0xA4). They pin the contract's leaf encoding to the library the README tells the
    /// owner to build the tree with, independently of this repository's own tree helper.
    function test_openZeppelinStandardMerkleTreeVector() public {
        TimeLockMerkleDropH01 oz =
            _deployTwin(0x1691a0a1489ede77db9a1bef166355501051732d7d1cc4341ba4dbe8a69ba142, makeAddr("oz-twin"));
        // Entry k is (7 + 100 * k, 0xA0 + k).
        bytes32[5] memory leaf = [
            bytes32(0x53d871477dce8d2d347a80ef446eb5c98e998c21f7b83fc4d26ee48eb8cce328),
            0x2ef05c9218d3085c21afea34e938c10489e31c5987f9b8c9f3e2ede54bb3cafa,
            0x3a0dbb87ce8c9b73762ce83d69578161f8e42901bc33d4aa7c654b030937e8cf,
            0x506b4fe3a07bf44a05b60df3d1d0bf05e22231ddf9284aebff32523cb271f740,
            0x13e9679109122d65ba007e4847362c2e5177609de442880c124c1ad8a8e1b6c5
        ];
        bytes32 nodeA = 0x6b736eeac32fca4357727157b7ea2695c79e1181dedb420d3739bf6b587396c4;
        bytes32 nodeB = 0xf0257df1a42d2bc21c2a0993e7426d60908f4d36477f575f331b3bf4a13f38be;

        bytes32[][] memory proof = new bytes32[][](5);
        proof[0] = _pair(0xaa2befee0fc36cdd95fedb72e8281922a3ca62db69e4e6bffc000d4b726f42fe, nodeA);
        proof[1] = new bytes32[](3);
        (proof[1][0], proof[1][1], proof[1][2]) = (leaf[4], leaf[0], nodeA);
        proof[2] = _pair(leaf[3], nodeB);
        proof[3] = _pair(leaf[2], nodeB);
        proof[4] = new bytes32[](3);
        (proof[4][0], proof[4][1], proof[4][2]) = (leaf[1], leaf[0], nodeA);

        vm.warp(UNLOCK_AT);
        // The library's proofs are worthless to anyone but the listed account, and at any other index.
        _expectInvalid(oz, mallory, 107, leaf[1], proof[1]);
        _expectInvalid(oz, address(0xA1), 7, leaf[1], proof[1]);
        _expectInvalid(oz, address(0xA0), 107, leaf[1], proof[1]);

        for (uint256 k; k < 5; ++k) {
            uint256 index = 7 + 100 * k;
            address account = address(uint160(0xA0 + k));
            assertEq(oz.leafOf(index, account), leaf[k]);
            assertTrue(oz.verifyLeaf(leaf[k], proof[k]));

            vm.prank(account);
            oz.claim(index, leaf[k], proof[k]);

            (address claimant, bytes32 recorded, uint64 claimedAt) = oz.claimRecord(index);
            assertEq(claimant, account);
            assertEq(recorded, leaf[k]);
            assertEq(claimedAt, UNLOCK_AT);
            assertTrue(oz.isClaimed(index));
        }
    }

    /*//////////////////////////////////////////////////////////////
               REVIEW FINDINGS 7db3fdb2 AND 2d1689c3, AS REPORTED
    //////////////////////////////////////////////////////////////*/

    /// @dev The reviewer's tree: l_i = leaf(i, 0xA0 + i) for i = 0..3, n01 = H(l0, l1), n23 = H(l2, l3),
    /// root = H(n01, n23).
    function _reviewTree()
        internal
        returns (TimeLockMerkleDropH01 target, bytes32[4] memory l, bytes32 n01, bytes32 n23, bytes32 reviewRoot)
    {
        for (uint256 i; i < 4; ++i) {
            l[i] = _leaf(i, address(uint160(0xA0 + i)));
        }
        n01 = MerkleTreeLib.hashPair(l[0], l[1]);
        n23 = MerkleTreeLib.hashPair(l[2], l[3]);
        reviewRoot = MerkleTreeLib.hashPair(n01, n23);
        target = _deployTwin(reviewRoot, makeAddr("review-twin"));
        vm.warp(UNLOCK_AT);
    }

    /// @dev Finding 7db3fdb2: the root with an empty proof and inner nodes with the rest of their path pass
    /// plain Merkle verification. `claim` refuses them all, from a stranger and from listed accounts.
    function test_rootAndInnerNodesAreRejected() public {
        (TimeLockMerkleDropH01 target, bytes32[4] memory l, bytes32 n01, bytes32 n23, bytes32 reviewRoot) =
            _reviewTree();

        // `verifyLeaf` is plain membership and stays true for these, as documented.
        assertTrue(target.verifyLeaf(reviewRoot, _noProof()));
        assertTrue(target.verifyLeaf(n01, _one(n23)));
        assertTrue(target.verifyLeaf(n23, _one(n01)));

        address[3] memory callers = [mallory, address(0xA0), address(0xA2)];
        uint256[5] memory indexes = [uint256(0), 2, 101, 103, type(uint256).max];
        for (uint256 c; c < callers.length; ++c) {
            for (uint256 i; i < indexes.length; ++i) {
                _expectInvalid(target, callers[c], indexes[i], reviewRoot, _noProof());
                _expectInvalid(target, callers[c], indexes[i], n01, _one(n23));
                _expectInvalid(target, callers[c], indexes[i], n23, _one(n01));
            }
        }

        // Nothing was squatted: the listed account claims its index.
        vm.prank(address(0xA2));
        target.claim(2, l[2], _pair(l[3], n01));
        (address claimant,,) = target.claimRecord(2);
        assertEq(claimant, address(0xA2));
    }

    /// @dev Finding 2d1689c3, steps 1 to 6: a copied pending claim, a leaf replayed at other indexes and a
    /// sibling leaf read from a published proof are all refused; the listed accounts are not delayed.
    function test_copiedReplayedAndSiblingLeavesAreRejected() public {
        (TimeLockMerkleDropH01 target, bytes32[4] memory l,, bytes32 n23,) = _reviewTree();
        bytes32[] memory p0 = _pair(l[1], n23);
        bytes32[] memory p1 = _pair(l[0], n23);

        // 1. mallory copies 0xA0's pending claim(0, l0, P0) and sends it first.
        _expectInvalid(target, mallory, 0, l[0], p0);

        // 2. 0xA0's own transaction lands.
        vm.prank(address(0xA0));
        target.claim(0, l[0], p0);
        (address claimant, bytes32 leaf,) = target.claimRecord(0);
        assertEq(claimant, address(0xA0));
        assertEq(leaf, l[0]);

        // 3. The published (l0, P0) is replayed at other indexes, by mallory and by 0xA0 itself.
        uint256[4] memory others = [uint256(1), 2, 77, 1 << 200];
        for (uint256 i; i < others.length; ++i) {
            _expectInvalid(target, mallory, others[i], l[0], p0);
            _expectInvalid(target, address(0xA0), others[i], l[0], p0);
        }

        // 4. mallory reads l1 from P0[0] and builds its proof [l0, n23].
        _expectInvalid(target, mallory, 8, l[1], p1);
        _expectInvalid(target, mallory, 1, l[1], p1);
        // mallory's own leaf for those indexes is not in the tree either.
        _expectInvalid(target, mallory, 1, _leaf(1, mallory), p1);

        // 5. 0xA1 claims with their own valid proof.
        vm.prank(address(0xA1));
        target.claim(1, l[1], p1);
        (claimant, leaf,) = target.claimRecord(1);
        assertEq(claimant, address(0xA1));
        assertEq(leaf, l[1]);

        // 6. One record per entry, each under its own index and account.
        assertTrue(target.isClaimed(0) && target.isClaimed(1));
        assertFalse(target.isClaimed(2) || target.isClaimed(3) || target.isClaimed(8) || target.isClaimed(77));
    }
}
