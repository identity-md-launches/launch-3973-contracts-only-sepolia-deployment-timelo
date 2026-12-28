// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Test} from "forge-std/Test.sol";
import {TimeLockMerkleDropH01} from "../../src/TimeLockMerkleDropH01.sol";

/// @notice Shared constants and helpers for the TimeLockMerkleDropH01 tests.
abstract contract DropFixture is Test {
    uint8 internal constant DROP_HOUR = 1;
    uint64 internal constant UNLOCK_AT = 1_798_653_600;
    uint64 internal constant EXPIRES_AT = 1_798_740_000;
    bytes32 internal constant MERKLE_ROOT = 0xb63505643141017e44aaae2c90ac6a857adfed5f5f2f0fc8f10414237bb3cf96;
    address internal constant OWNER = 0x293a101C65A367263141E0F354f1c6fCD190CEf3;

    event DropClaimed(
        uint8 indexed dropHour, uint256 indexed index, address indexed claimant, bytes32 leaf, uint64 claimedAt
    );
    event Funded(address indexed from, uint256 amount);
    event Swept(address indexed to, uint256 amount);

    function _noProof() internal pure returns (bytes32[] memory) {
        return new bytes32[](0);
    }

    /// @dev The leaf of the entry `(index, account)`, written out here independently of the contract:
    /// the OpenZeppelin StandardMerkleTree leaf of `["uint256", "address"]` values.
    function _leaf(uint256 index, address account) internal pure returns (bytes32) {
        return keccak256(bytes.concat(keccak256(abi.encode(index, account))));
    }

    function _leavesOf(uint256[] memory indexes, address[] memory accounts)
        internal
        pure
        returns (bytes32[] memory leaves)
    {
        require(indexes.length == accounts.length, "entries mismatch");
        leaves = new bytes32[](indexes.length);
        for (uint256 i; i < indexes.length; ++i) {
            leaves[i] = _leaf(indexes[i], accounts[i]);
        }
    }

    /// @dev Deploys the production contract, then installs a copy of its runtime code in which every
    /// occurrence of the production Merkle root is replaced by `newRoot`. Everything else, byte for byte,
    /// is the code the launch deploys, so tests can exercise real multi-leaf proofs against it.
    function _deployTwin(bytes32 newRoot, address at) internal returns (TimeLockMerkleDropH01 twin) {
        bytes memory code = address(new TimeLockMerkleDropH01()).code;
        uint256 replaced;
        bytes32 oldRoot = MERKLE_ROOT;
        for (uint256 i; i + 32 <= code.length; ++i) {
            bytes32 word;
            assembly ("memory-safe") {
                word := mload(add(add(code, 32), i))
            }
            if (word == oldRoot) {
                assembly ("memory-safe") {
                    mstore(add(add(code, 32), i), newRoot)
                }
                ++replaced;
                i += 31;
            }
        }
        require(replaced > 0, "root not found in runtime code");
        vm.etch(at, code);
        twin = TimeLockMerkleDropH01(payable(at));
        require(twin.MERKLE_ROOT() == newRoot, "twin root not patched");
    }
}
