// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {TimeLockMerkleDropH01} from "src/TimeLockMerkleDropH01.sol";
import {DropFixture} from "./utils/DropFixture.sol";
import {MerkleTreeLib} from "./utils/MerkleTreeLib.sol";

/// @dev Simulate ETH arriving without executing the vault's receive function.
contract ForcedDropFunding {
    constructor(address payable recipient) payable {
        selfdestruct(recipient);
    }
}

contract CustodySweepReceiver {
    uint256 public received;

    receive() external payable {
        received += msg.value;
    }
}

contract CustodySweepRefuser {
    receive() external payable {
        revert("recipient refused ETH");
    }
}

/// @notice Independent model: expected claim state never comes from isClaimed or claimRecord.
/// @dev `drop` is the production runtime code with the root of this handler's tree (`DropFixture._deployTwin`).
/// The tree lists `(indexes[i], actors[i % 4])`, so each actor owns four entries and none of the others.
contract DropCustodyHandler is DropFixture {
    struct ExpectedClaim {
        bool claimed;
        address claimant;
        uint64 claimedAt;
    }

    TimeLockMerkleDropH01 public immutable drop;
    address payable public immutable treasury;
    CustodySweepReceiver public immutable receiver;
    CustodySweepRefuser public immutable refuser;
    address[4] public actors;
    uint256[16] public indexes;
    bytes32[] internal leaves;
    bytes32 public immutable root;
    mapping(uint256 => ExpectedClaim) public expected;

    uint256 public deposited;
    uint256 public forced;
    uint256 public sweptToTreasury;
    uint256 public sweptToReceiver;
    uint256 public successfulClaims;
    bool public expired;

    constructor(address payable treasury_) {
        treasury = treasury_;
        receiver = new CustodySweepReceiver();
        refuser = new CustodySweepRefuser();
        actors = [makeAddr("custody-alice"), makeAddr("custody-bob"), makeAddr("custody-carol"), OWNER];
        indexes = [
            uint256(0),
            1,
            127,
            128,
            254,
            255,
            256,
            257,
            511,
            512,
            513,
            (uint256(1) << 128) - 1,
            uint256(1) << 128,
            (uint256(1) << 128) + 255,
            type(uint256).max - 1,
            type(uint256).max
        ];
        for (uint256 i; i < indexes.length; ++i) {
            leaves.push(_leaf(indexes[i], listed(i)));
        }
        root = MerkleTreeLib.root(leaves);
        drop = _deployTwin(root, makeAddr("custody-drop"));
    }

    /// @notice The only account the tree lists for `indexes[position]`.
    function listed(uint256 position) public view returns (address) {
        return actors[position % actors.length];
    }

    function advance(uint256 elapsed) external {
        // Time only moves forward. Each sequence can cross the expiry and keep funding/sweeping.
        elapsed = bound(elapsed, 0, 6 hours);
        uint256 nextTimestamp = vm.getBlockTimestamp() + elapsed;
        vm.warp(nextTimestamp);
        if (nextTimestamp >= EXPIRES_AT) expired = true;
    }

    function fund(uint256 amount, uint8 actorSeed) external {
        amount = bound(amount, 0, 10 ether);
        address actor = actors[actorSeed % actors.length];
        vm.deal(actor, amount);
        vm.prank(actor);
        (bool ok,) = address(drop).call{value: amount}("");
        assertTrue(ok, "plain funding must succeed in every phase");
        deposited += amount;
    }

    function forceFund(uint256 amount) external {
        amount = bound(amount, 0, 10 ether);
        vm.deal(address(this), amount);
        new ForcedDropFunding{value: amount}(payable(address(drop)));
        forced += amount;
    }

    function claimValid(uint8 indexSeed) external {
        uint256 position = indexSeed % indexes.length;
        _claim(position, listed(position), leaves[position], MerkleTreeLib.proof(leaves, position), true);
    }

    /// @dev One defect at a time in an otherwise acceptable claim.
    function claimInvalid(uint8 indexSeed, uint8 otherSeed, uint8 kind) external {
        uint256 position = indexSeed % indexes.length;
        address actor = listed(position);
        bytes32 leaf = leaves[position];
        bytes32[] memory proof = MerkleTreeLib.proof(leaves, position);
        // Any other position, and any other actor.
        uint256 other = (position + 1 + otherSeed % (indexes.length - 1)) % indexes.length;
        address stranger = actors[(position + 1 + otherSeed % (actors.length - 1)) % actors.length];

        kind = kind % 6;
        if (kind == 0) {
            leaf = bytes32(0);
        } else if (kind == 1) {
            // The caller's own leaf without its proof.
            proof = _noProof();
        } else if (kind == 2) {
            // The entry copied by somebody else.
            actor = stranger;
        } else if (kind == 3) {
            // Somebody else presents their own, unlisted leaf for this index.
            actor = stranger;
            leaf = _leaf(indexes[position], stranger);
        } else if (kind == 4) {
            // A real entry, presented by its own account at an index it does not own.
            actor = listed(other);
            leaf = leaves[other];
            proof = MerkleTreeLib.proof(leaves, other);
        } else {
            // The public root, which proves against itself with an empty proof.
            leaf = root;
            proof = _noProof();
        }
        _claim(position, actor, leaf, proof, false);
    }

    function claimDuplicate(uint8 actorSeed) external {
        // Index zero is seeded in setUp, so duplicate checks cannot become vacuous. A caller the tree does
        // not list for it is told the same thing as the claimant: it is taken.
        _claim(0, actors[actorSeed % actors.length], leaves[0], MerkleTreeLib.proof(leaves, 0), true);
    }

    function _claim(uint256 position, address actor, bytes32 leaf, bytes32[] memory proof, bool valid) internal {
        uint256 index = indexes[position];
        uint256 beforeBalance = address(drop).balance;
        bytes4 error;
        if (block.timestamp < UNLOCK_AT) error = TimeLockMerkleDropH01.NotYetUnlocked.selector;
        else if (block.timestamp >= EXPIRES_AT) error = TimeLockMerkleDropH01.DropExpired.selector;
        else if (expected[index].claimed) error = TimeLockMerkleDropH01.AlreadyClaimed.selector;
        else if (!valid) error = TimeLockMerkleDropH01.InvalidProof.selector;

        vm.prank(actor);
        (bool ok, bytes memory result) = address(drop).call(abi.encodeCall(drop.claim, (index, leaf, proof)));
        if (error == bytes4(0)) {
            assertTrue(ok, "a fresh valid claim inside the window must succeed");
            assertEq(result.length, 0);
            expected[index] = ExpectedClaim(true, actor, uint64(block.timestamp));
            ++successfulClaims;
        } else {
            assertFalse(ok, "invalid claim unexpectedly succeeded");
            assertEq(result, abi.encodeWithSelector(error), "wrong claim error or check order");
        }
        assertEq(address(drop).balance, beforeBalance, "claim changed ETH custody");
    }

    function sweepAsOwner(uint8 recipientSeed) external {
        uint256 beforeBalance = address(drop).balance;
        uint256 beforeTreasury = treasury.balance;
        uint256 beforeReceiver = address(receiver).balance;
        uint256 mode = recipientSeed % 5;
        address payable recipient = _recipient(mode);
        bytes4 error;
        if (block.timestamp < EXPIRES_AT) error = TimeLockMerkleDropH01.NotExpired.selector;
        else if (mode >= 3) error = TimeLockMerkleDropH01.InvalidRecipient.selector;
        else if (mode == 2) error = TimeLockMerkleDropH01.SweepFailed.selector;

        vm.prank(OWNER);
        (bool ok, bytes memory result) = address(drop).call(abi.encodeCall(drop.sweepAfterExpiry, (recipient)));
        if (error == bytes4(0)) {
            assertTrue(ok, "post-expiry sweep to an accepting recipient must succeed");
            assertEq(result.length, 0);
            // Use independently tracked inflows and outflows for the expected payout.
            uint256 expectedAmount = deposited + forced - sweptToTreasury - sweptToReceiver;
            if (mode == 0) sweptToTreasury += expectedAmount;
            else sweptToReceiver += expectedAmount;
            assertEq(address(drop).balance, 0, "sweep must empty the entire balance");
        } else {
            assertFalse(ok, "forbidden or rejected sweep unexpectedly succeeded");
            assertEq(result, abi.encodeWithSelector(error), "wrong sweep error or check order");
            assertEq(address(drop).balance, beforeBalance, "failed sweep lost funds");
            assertEq(treasury.balance, beforeTreasury);
            assertEq(address(receiver).balance, beforeReceiver);
        }
    }

    function sweepAsStranger(uint8 actorSeed, uint8 recipientSeed) external {
        // The last actor is the owner, so choose one of the first three here.
        address actor = actors[actorSeed % 3];
        uint256 beforeBalance = address(drop).balance;
        vm.prank(actor);
        (bool ok, bytes memory result) =
            address(drop).call(abi.encodeCall(drop.sweepAfterExpiry, (_recipient(recipientSeed % 5))));
        assertFalse(ok, "non-owner swept ETH");
        assertEq(result, abi.encodeWithSelector(TimeLockMerkleDropH01.NotOwner.selector));
        assertEq(address(drop).balance, beforeBalance);
    }

    function _recipient(uint256 mode) internal view returns (address payable) {
        if (mode == 0) return treasury;
        if (mode == 1) return payable(address(receiver));
        if (mode == 2) return payable(address(refuser));
        if (mode == 3) return payable(address(0));
        return payable(address(drop));
    }
}

/// forge-config: default.invariant.runs = 256
/// forge-config: default.invariant.depth = 128
contract TimeLockMerkleDropH01CustodyInvariantTest is DropFixture {
    TimeLockMerkleDropH01 internal drop;
    DropCustodyHandler internal handler;
    address payable internal treasury = payable(makeAddr("custody-treasury"));

    function setUp() public {
        handler = new DropCustodyHandler(treasury);
        drop = handler.drop();
        vm.warp(UNLOCK_AT);
        // A live balance and an immutable claim exist before every random sequence.
        handler.fund(1 ether, 0);
        handler.claimValid(0);

        bytes4[] memory selectors = new bytes4[](8);
        selectors[0] = handler.advance.selector;
        selectors[1] = handler.fund.selector;
        selectors[2] = handler.forceFund.selector;
        selectors[3] = handler.claimValid.selector;
        selectors[4] = handler.claimInvalid.selector;
        selectors[5] = handler.claimDuplicate.selector;
        selectors[6] = handler.sweepAsOwner.selector;
        selectors[7] = handler.sweepAsStranger.selector;
        targetContract(address(handler));
        targetSelector(FuzzSelector({addr: address(handler), selectors: selectors}));
    }

    function invariant_allETHIsAccountedForIncludingForcedDeposits() public view {
        uint256 treasuryOut = handler.sweptToTreasury();
        uint256 receiverOut = handler.sweptToReceiver();
        assertEq(address(drop).balance + treasuryOut + receiverOut, handler.deposited() + handler.forced());
        assertEq(treasury.balance, treasuryOut);
        CustodySweepReceiver receiver = handler.receiver();
        assertEq(address(receiver).balance, receiverOut);
        assertEq(receiver.received(), receiverOut);
        assertEq(address(handler.refuser()).balance, 0);
    }

    function invariant_claimedAndUntouchedIndexesAgreeWithIndependentModel() public view {
        uint256 count;
        for (uint256 i; i < 16; ++i) {
            uint256 index = handler.indexes(i);
            (bool claimed, address expectedCaller, uint64 expectedTime) = handler.expected(index);
            assertEq(drop.isClaimed(index), claimed, "bitmap changed an untouched bit or forgot a claim");
            (address claimant, bytes32 leaf, uint64 claimedAt) = drop.claimRecord(index);
            assertEq(claimant, expectedCaller);
            assertEq(claimedAt, expectedTime);
            assertEq(leaf, claimed ? _leaf(index, handler.listed(i)) : bytes32(0));
            if (claimed) {
                assertEq(claimant, handler.listed(i), "somebody the tree does not list holds the index");
                ++count;
                assertGe(claimedAt, UNLOCK_AT);
                assertLt(claimedAt, EXPIRES_AT);
            }
        }
        assertEq(count, handler.successfulClaims(), "a claim was accepted twice");
    }

    function invariant_expiryNeverReopensAndThereIsNoTokenSupply() public view {
        if (handler.expired()) {
            assertGe(block.timestamp, EXPIRES_AT);
            assertFalse(drop.isWindowOpen());
        }
        assertEq(drop.totalSupply(), 0);
        assertEq(drop.symbol(), "TLMD01");
        assertEq(drop.owner(), OWNER);
        assertEq(drop.DROP_HOUR(), DROP_HOUR);
        assertEq(drop.MERKLE_ROOT(), handler.root());
        assertEq(drop.UNLOCK_AT(), UNLOCK_AT);
        assertEq(drop.EXPIRES_AT(), EXPIRES_AT);
    }

    function afterInvariant() public {
        // A failed recipient or an earlier failed authorization must never poison the guard.
        if (block.timestamp < EXPIRES_AT) vm.warp(EXPIRES_AT);
        handler.sweepAsOwner(0);
        assertEq(address(drop).balance, 0);
        invariant_allETHIsAccountedForIncludingForcedDeposits();
        invariant_claimedAndUntouchedIndexesAgreeWithIndependentModel();
    }

    function test_handlerExercisesFailuresAndRecoveryAcrossExpiry() public {
        for (uint8 kind; kind < 6; ++kind) {
            handler.claimInvalid(1, 1, kind);
        }
        handler.claimDuplicate(0);
        handler.claimDuplicate(1);
        handler.claimValid(5);
        handler.sweepAsOwner(0);
        handler.sweepAsStranger(0, 0);
        handler.forceFund(1 wei);
        vm.warp(EXPIRES_AT);
        handler.claimValid(6);
        handler.sweepAsOwner(2);
        handler.sweepAsOwner(3);
        handler.sweepAsOwner(4);
        handler.sweepAsStranger(1, 1);
        handler.sweepAsOwner(1);
        handler.fund(2 ether, 1);
        handler.sweepAsOwner(0);
        invariant_allETHIsAccountedForIncludingForcedDeposits();
        invariant_claimedAndUntouchedIndexesAgreeWithIndependentModel();
        assertEq(handler.successfulClaims(), 2);
        assertEq(handler.sweptToReceiver(), 1 ether + 1 wei);
        assertEq(handler.sweptToTreasury(), 2 ether);
    }
}
