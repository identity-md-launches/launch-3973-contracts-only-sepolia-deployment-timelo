// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {TimeLockMerkleDropH01} from "src/TimeLockMerkleDropH01.sol";
import {DropFixture} from "./utils/DropFixture.sol";
import {MerkleTreeLib} from "./utils/MerkleTreeLib.sol";
import {WalletGas} from "./utils/WalletGas.sol";

contract SweepGasReceiver {
    uint256 public received;
    uint256 public calls;

    event Received(uint256 amount);

    receive() external payable {
        received += msg.value;
        ++calls;
        emit Received(msg.value);
    }
}

contract SweepGasRefuser {
    receive() external payable {
        revert("refused");
    }
}

/// @notice Apply the supplied estimator to the real deployment bytecode. Only the claim case, which needs an
/// entry nobody has published, uses the fixture's copy with the root of a tree built here.
contract TimeLockMerkleDropH01WalletGasTest is WalletGas, DropFixture {
    TimeLockMerkleDropH01 internal drop;
    address internal donor = makeAddr("wallet-gas-donor");
    address payable internal treasury = payable(makeAddr("wallet-gas-treasury"));

    function setUp() public {
        drop = new TimeLockMerkleDropH01();
        vm.warp(EXPIRES_AT);
    }

    function _fund(uint256 amount) internal {
        vm.deal(donor, amount);
        vm.prank(donor);
        (bool ok,) = address(drop).call{value: amount}("");
        assertTrue(ok);
    }

    function test_walletGasSweepToEOA() public {
        _fund(1 ether);
        assertSameAtWalletGas(OWNER, address(drop), abi.encodeCall(drop.sweepAfterExpiry, (treasury)));
        // The helper restores state; perform the sweep as well to check custody effects.
        assertEq(address(drop).balance, 1 ether);
        assertEq(treasury.balance, 0);
        vm.prank(OWNER);
        drop.sweepAfterExpiry(treasury);
        assertEq(treasury.balance, 1 ether);
        assertEq(address(drop).balance, 0);
    }

    function test_walletGasSweepExecutesRecipientStorageWritesAndEvents() public {
        _fund(2 ether);
        SweepGasReceiver recipient = new SweepGasReceiver();
        assertSameAtWalletGas(
            OWNER, address(drop), abi.encodeCall(drop.sweepAfterExpiry, (payable(address(recipient))))
        );
        assertEq(recipient.calls(), 0);
        vm.prank(OWNER);
        drop.sweepAfterExpiry(payable(address(recipient)));
        assertEq(recipient.received(), 2 ether);
        assertEq(recipient.calls(), 1);
        assertEq(address(recipient).balance, 2 ether);
        assertEq(address(drop).balance, 0);
    }

    function test_walletGasZeroBalanceStillExecutesRecipient() public {
        SweepGasReceiver recipient = new SweepGasReceiver();
        assertSameAtWalletGas(
            OWNER, address(drop), abi.encodeCall(drop.sweepAfterExpiry, (payable(address(recipient))))
        );
        vm.prank(OWNER);
        drop.sweepAfterExpiry(payable(address(recipient)));
        assertEq(recipient.calls(), 1);
        assertEq(recipient.received(), 0);
    }

    function test_walletGasRetryAfterRejectedSweepAndLaterFunding() public {
        _fund(1 wei);
        SweepGasRefuser refuser = new SweepGasRefuser();
        vm.expectRevert(TimeLockMerkleDropH01.SweepFailed.selector);
        vm.prank(OWNER);
        drop.sweepAfterExpiry(payable(address(refuser)));

        assertSameAtWalletGas(OWNER, address(drop), abi.encodeCall(drop.sweepAfterExpiry, (treasury)));
        vm.prank(OWNER);
        drop.sweepAfterExpiry(treasury);
        _fund(3 ether);
        assertSameAtWalletGas(OWNER, address(drop), abi.encodeCall(drop.sweepAfterExpiry, (treasury)));
    }

    function test_walletGasClaimInEmptyAndPartlyFilledBitmapWord() public {
        bytes32[] memory leaves = new bytes32[](2);
        leaves[0] = _leaf(255, donor);
        leaves[1] = _leaf(0, donor);
        TimeLockMerkleDropH01 twin = _deployTwin(MerkleTreeLib.root(leaves), makeAddr("wallet-gas-twin"));
        bytes memory first = abi.encodeCall(twin.claim, (255, leaves[0], MerkleTreeLib.proof(leaves, 0)));
        bytes memory second = abi.encodeCall(twin.claim, (0, leaves[1], MerkleTreeLib.proof(leaves, 1)));

        vm.warp(UNLOCK_AT);
        assertSameAtWalletGas(donor, address(twin), first);
        assertFalse(twin.isClaimed(255));
        vm.prank(donor);
        (bool ok,) = address(twin).call(first);
        assertTrue(ok);
        assertSameAtWalletGas(donor, address(twin), second);
        assertTrue(twin.isClaimed(255));
        assertFalse(twin.isClaimed(0));
    }

    function test_walletGasFundingPreservesEventAndValue() public {
        vm.deal(donor, 1 ether);
        assertSameAtWalletGas(donor, address(drop), 1 ether, bytes(""));
        assertEq(donor.balance, 1 ether);
        assertEq(address(drop).balance, 0);
    }
}
