// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Test} from "forge-std/Test.sol";
import {TimeLockMerkleDropH01} from "../src/TimeLockMerkleDropH01.sol";
import {DropFixture} from "./utils/DropFixture.sol";

/// @dev Drives the production contract through random claims, deposits, sweeps and time jumps.
contract DropHandler is Test {
    uint64 internal constant UNLOCK_AT = 1_798_653_600;
    uint64 internal constant EXPIRES_AT = 1_798_740_000;
    bytes32 internal constant MERKLE_ROOT = 0xb63505643141017e44aaae2c90ac6a857adfed5f5f2f0fc8f10414237bb3cf96;
    address internal constant OWNER = 0x293a101C65A367263141E0F354f1c6fCD190CEf3;

    TimeLockMerkleDropH01 public immutable drop;
    address payable public immutable treasury;

    uint256 public funded;
    uint256 public swept;
    uint256 public claims;
    bool public claimedOutsideWindow;
    bool public sweptBeforeExpiry;
    bool public strangerSwept;

    uint256[] public claimedIndexes;
    mapping(uint256 index => address claimant) public expectedClaimant;
    mapping(uint256 index => uint64 claimedAt) public expectedClaimedAt;

    constructor(TimeLockMerkleDropH01 drop_, address payable treasury_) {
        drop = drop_;
        treasury = treasury_;
    }

    function claimedCount() external view returns (uint256) {
        return claimedIndexes.length;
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

    function claim(uint256 index, uint256 callerSeed) external {
        index = bound(index, 0, 600);
        address caller = address(uint160(bound(callerSeed, 1, type(uint160).max)));
        bool open = block.timestamp >= UNLOCK_AT && block.timestamp < EXPIRES_AT;
        bool already = drop.isClaimed(index);

        vm.prank(caller);
        try drop.claim(index, MERKLE_ROOT, new bytes32[](0)) {
            if (!open || already) claimedOutsideWindow = true;
            ++claims;
            claimedIndexes.push(index);
            expectedClaimant[index] = caller;
            expectedClaimedAt[index] = uint64(block.timestamp);
        } catch {
            require(!open || already, "claim refused inside the window");
        }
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
    TimeLockMerkleDropH01 internal drop;
    DropHandler internal handler;
    address payable internal treasury = payable(makeAddr("treasury"));

    function setUp() public {
        drop = new TimeLockMerkleDropH01();
        handler = new DropHandler(drop, treasury);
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

    /// @dev Claims only land inside the window, once per index, and their records never change.
    function invariant_claimsAreWindowedAndImmutable() public view {
        assertFalse(handler.claimedOutsideWindow());
        uint256 count = handler.claimedCount();
        assertEq(count, handler.claims());
        for (uint256 i; i < count; ++i) {
            uint256 index = handler.claimedIndexes(i);
            assertTrue(drop.isClaimed(index));
            (address claimant, bytes32 leaf, uint64 claimedAt) = drop.claimRecord(index);
            assertEq(claimant, handler.expectedClaimant(index));
            assertEq(claimedAt, handler.expectedClaimedAt(index));
            assertEq(leaf, MERKLE_ROOT);
            assertGe(claimedAt, UNLOCK_AT);
            assertLt(claimedAt, EXPIRES_AT);
        }
    }

    function invariant_parametersNeverChange() public view {
        assertEq(drop.totalSupply(), 0);
        assertEq(drop.owner(), OWNER);
        assertEq(drop.MERKLE_ROOT(), MERKLE_ROOT);
        assertEq(drop.UNLOCK_AT(), UNLOCK_AT);
        assertEq(drop.EXPIRES_AT(), EXPIRES_AT);
        assertEq(drop.isWindowOpen(), block.timestamp >= UNLOCK_AT && block.timestamp < EXPIRES_AT);
    }
}
