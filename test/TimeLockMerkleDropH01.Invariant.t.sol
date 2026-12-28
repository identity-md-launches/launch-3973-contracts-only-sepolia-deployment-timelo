// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Test} from "forge-std/Test.sol";
import {TimeLockMerkleDropH01} from "../src/TimeLockMerkleDropH01.sol";
import {DropFixture} from "./utils/DropFixture.sol";
import {MerkleTreeLib} from "./utils/MerkleTreeLib.sol";

/// @dev Drives the contract through random claims, forged claims, deposits, sweeps and time jumps.
/// `drop` is the production runtime code with the root of the test tree (`DropFixture._deployTwin`);
/// `production` is the contract exactly as deployed.
contract DropHandler is Test {
    uint64 internal constant UNLOCK_AT = 1_798_653_600;
    uint64 internal constant EXPIRES_AT = 1_798_740_000;
    bytes32 internal constant MERKLE_ROOT = 0xb63505643141017e44aaae2c90ac6a857adfed5f5f2f0fc8f10414237bb3cf96;
    address internal constant OWNER = 0x293a101C65A367263141E0F354f1c6fCD190CEf3;

    TimeLockMerkleDropH01 public immutable drop;
    TimeLockMerkleDropH01 public immutable production;
    address payable public immutable treasury;

    uint256[] public indexes;
    address[] public accounts;
    bytes32[] public leaves;

    uint256 public funded;
    uint256 public swept;
    uint256 public claims;
    uint256 public forgeries;
    bool public unexpectedClaim;
    bool public forgedClaim;
    bool public sweptBeforeExpiry;
    bool public strangerSwept;

    uint256[] public claimedPositions;
    mapping(uint256 index => uint64 claimedAt) public expectedClaimedAt;

    constructor(
        TimeLockMerkleDropH01 drop_,
        TimeLockMerkleDropH01 production_,
        address payable treasury_,
        uint256[] memory indexes_,
        address[] memory accounts_,
        bytes32[] memory leaves_
    ) {
        drop = drop_;
        production = production_;
        treasury = treasury_;
        indexes = indexes_;
        accounts = accounts_;
        leaves = leaves_;
    }

    function claimedCount() external view returns (uint256) {
        return claimedPositions.length;
    }

    function _open() internal view returns (bool) {
        return block.timestamp >= UNLOCK_AT && block.timestamp < EXPIRES_AT;
    }

    function warp(uint256 jump) external {
        jump = bound(jump, 1, 12 hours);
        vm.warp(block.timestamp + jump);
    }

    function fund(uint256 amount) external {
        amount = bound(amount, 0, 10 ether);
        vm.deal(address(this), amount);
        (bool ok,) = address(drop).call{value: amount}("");
        require(ok, "fund failed");
        funded += amount;
    }

    /// @dev A listed account claims its own entry with its real leaf and proof.
    function claim(uint256 positionSeed) external {
        uint256 position = bound(positionSeed, 0, leaves.length - 1);
        uint256 index = indexes[position];
        bool expected = _open() && !drop.isClaimed(index);

        vm.prank(accounts[position]);
        try drop.claim(index, leaves[position], MerkleTreeLib.proof(leaves, position)) {
            if (!expected) unexpectedClaim = true;
            ++claims;
            claimedPositions.push(position);
            expectedClaimedAt[index] = uint64(block.timestamp);
        } catch {
            require(!expected, "claim refused inside the window");
        }
    }

    /// @dev Everything that must never be recorded: the root as a leaf, an inner node, a real leaf sent by
    /// another caller or at another index, and the production root on the production contract.
    function forge(uint256 kind, uint256 positionSeed, uint256 index, uint256 callerSeed) external {
        uint256 position = bound(positionSeed, 0, leaves.length - 1);
        address caller = address(uint160(bound(callerSeed, 1, type(uint160).max)));
        bytes32[] memory proof = MerkleTreeLib.proof(leaves, position);
        TimeLockMerkleDropH01 target = drop;
        bytes32 leaf = leaves[position];
        kind = bound(kind, 0, 4);

        if (kind == 0) {
            // The public root with an empty proof.
            leaf = drop.MERKLE_ROOT();
            proof = new bytes32[](0);
        } else if (kind == 1) {
            // The parent of a leaf with the rest of the leaf's path.
            leaf = MerkleTreeLib.hashPair(leaf, proof[0]);
            bytes32[] memory rest = new bytes32[](proof.length - 1);
            for (uint256 i; i < rest.length; ++i) {
                rest[i] = proof[i + 1];
            }
            proof = rest;
        } else if (kind == 2) {
            // A real leaf and proof copied by another caller, at the entry's own index.
            index = indexes[position];
            if (caller == accounts[position]) return;
        } else if (kind == 3) {
            // A real leaf and proof replayed by its own account at another index.
            caller = accounts[position];
            if (index == indexes[position]) return;
        } else {
            target = production;
            leaf = MERKLE_ROOT;
            proof = new bytes32[](0);
        }

        ++forgeries;
        vm.prank(caller);
        try target.claim(index, leaf, proof) {
            forgedClaim = true;
        } catch {}
    }

    function sweepAsOwner() external {
        uint256 balance = address(drop).balance;
        vm.prank(OWNER);
        try drop.sweepAfterExpiry(treasury) {
            if (block.timestamp < EXPIRES_AT) sweptBeforeExpiry = true;
            swept += balance;
        } catch {
            require(block.timestamp < EXPIRES_AT, "sweep refused after expiry");
        }
    }

    function sweepAsStranger(address caller) external {
        if (caller == OWNER) return;
        vm.prank(caller);
        try drop.sweepAfterExpiry(payable(caller)) {
            strangerSwept = true;
        } catch {}
    }
}

contract TimeLockMerkleDropH01InvariantTest is DropFixture {
    uint256 internal constant ENTRIES = 24;

    TimeLockMerkleDropH01 internal drop;
    TimeLockMerkleDropH01 internal production;
    DropHandler internal handler;
    address payable internal treasury = payable(makeAddr("treasury"));
    bytes32 internal root;

    function setUp() public {
        // 24 entries spread over three bitmap words.
        uint256[] memory indexes = new uint256[](ENTRIES);
        address[] memory accounts = new address[](ENTRIES);
        for (uint256 i; i < ENTRIES; ++i) {
            indexes[i] = i * 26;
            accounts[i] = address(uint160(0xA11CE000 + i));
        }
        bytes32[] memory leaves = _leavesOf(indexes, accounts);
        root = MerkleTreeLib.root(leaves);
        drop = _deployTwin(root, makeAddr("twin"));
        production = new TimeLockMerkleDropH01();
        handler = new DropHandler(drop, production, treasury, indexes, accounts, leaves);
        // Start half a day before the unlock so runs cross both boundaries.
        vm.warp(UNLOCK_AT - 12 hours);
        targetContract(address(handler));
    }

    /// @dev ETH only leaves through an owner sweep after expiry, and then all of it goes to the recipient.
    function invariant_ethIsConserved() public view {
        assertEq(address(drop).balance + handler.swept(), handler.funded());
        assertEq(treasury.balance, handler.swept());
        assertFalse(handler.sweptBeforeExpiry());
        assertFalse(handler.strangerSwept());
    }

    /// @dev Claims only land inside the window, once per entry, under the entry's own index and account,
    /// and their records never change.
    function invariant_claimsAreWindowedBoundAndImmutable() public view {
        assertFalse(handler.unexpectedClaim());
        uint256 count = handler.claimedCount();
        assertEq(count, handler.claims());
        assertLe(count, ENTRIES);
        for (uint256 i; i < count; ++i) {
            uint256 position = handler.claimedPositions(i);
            uint256 index = handler.indexes(position);
            address account = handler.accounts(position);
            assertTrue(drop.isClaimed(index));
            (address claimant, bytes32 leaf, uint64 claimedAt) = drop.claimRecord(index);
            assertEq(claimant, account);
            assertEq(leaf, _leaf(index, account));
            assertEq(leaf, handler.leaves(position));
            assertEq(claimedAt, handler.expectedClaimedAt(index));
            assertGe(claimedAt, UNLOCK_AT);
            assertLt(claimedAt, EXPIRES_AT);
        }
    }

    /// @dev The root, inner nodes, copied leaves and replayed leaves are never recorded, on the twin or on
    /// the production contract, whatever the time.
    function invariant_nothingForgedIsEverRecorded() public view {
        assertFalse(handler.forgedClaim());
        // Indexes the tree does not list stay free.
        for (uint256 index = 1; index < 26; ++index) {
            assertFalse(drop.isClaimed(index));
        }
        assertFalse(production.isClaimed(0));
    }

    function invariant_parametersNeverChange() public view {
        assertEq(drop.totalSupply(), 0);
        assertEq(drop.owner(), OWNER);
        assertEq(drop.MERKLE_ROOT(), root);
        assertEq(production.MERKLE_ROOT(), MERKLE_ROOT);
        assertEq(drop.UNLOCK_AT(), UNLOCK_AT);
        assertEq(drop.EXPIRES_AT(), EXPIRES_AT);
        assertEq(drop.isWindowOpen(), block.timestamp >= UNLOCK_AT && block.timestamp < EXPIRES_AT);
    }
}
