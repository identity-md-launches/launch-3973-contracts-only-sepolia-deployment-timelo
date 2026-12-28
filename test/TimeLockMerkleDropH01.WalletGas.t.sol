// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {TimeLockMerkleDropH01} from "src/TimeLockMerkleDropH01.sol";
import {DropFixture} from "./utils/DropFixture.sol";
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

/// @notice Apply the supplied estimator to the real, unmodified deployment bytecode.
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
        vm.warp(UNLOCK_AT);
        assertSameAtWalletGas(donor, address(drop), abi.encodeCall(drop.claim, (255, MERKLE_ROOT, _noProof())));
        assertFalse(drop.isClaimed(255));
        vm.prank(donor);
        drop.claim(255, MERKLE_ROOT, _noProof());
        assertSameAtWalletGas(donor, address(drop), abi.encodeCall(drop.claim, (0, MERKLE_ROOT, _noProof())));
        assertTrue(drop.isClaimed(255));
        assertFalse(drop.isClaimed(0));
    }

    function test_walletGasFundingPreservesEventAndValue() public {
        vm.deal(donor, 1 ether);
        assertSameAtWalletGas(donor, address(drop), 1 ether, bytes(""));
        assertEq(donor.balance, 1 ether);
        assertEq(address(drop).balance, 0);
    }
}
