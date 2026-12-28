// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

/// @notice Test-only Merkle tree builder that matches OpenZeppelin's `MerkleProof` (sorted-pair keccak256).
/// A node without a sibling is carried up to the next layer unchanged.
library MerkleTreeLib {
    function hashPair(bytes32 a, bytes32 b) internal pure returns (bytes32) {
        return a < b ? keccak256(abi.encode(a, b)) : keccak256(abi.encode(b, a));
    }

    function root(bytes32[] memory leaves) internal pure returns (bytes32) {
        require(leaves.length > 0, "no leaves");
        bytes32[] memory layer = leaves;
        while (layer.length > 1) {
            layer = _next(layer);
        }
        return layer[0];
    }

    function proof(bytes32[] memory leaves, uint256 position) internal pure returns (bytes32[] memory path) {
        require(position < leaves.length, "no such leaf");
        bytes32[] memory buffer = new bytes32[](256);
        uint256 length;
        bytes32[] memory layer = leaves;
        while (layer.length > 1) {
            bool carried = position == layer.length - 1 && layer.length % 2 == 1;
            if (!carried) {
                buffer[length++] = layer[position ^ 1];
            }
            position /= 2;
            layer = _next(layer);
        }
        path = new bytes32[](length);
        for (uint256 i; i < length; ++i) {
            path[i] = buffer[i];
        }
    }

    function _next(bytes32[] memory layer) private pure returns (bytes32[] memory next) {
        uint256 n = layer.length;
        next = new bytes32[]((n + 1) / 2);
        for (uint256 i; i < n / 2; ++i) {
            next[i] = hashPair(layer[2 * i], layer[2 * i + 1]);
        }
        if (n % 2 == 1) {
            next[n / 2] = layer[n - 1];
        }
    }
}
