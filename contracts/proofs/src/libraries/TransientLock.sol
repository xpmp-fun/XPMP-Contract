// TransientLock: a reentrancy guard on a transient-storage slot (EIP-1153, cancun), shared by the pad contracts. Exports abstract contract TransientLock with the `nonReentrant` modifier.
// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

/// @title TransientLock
/// @notice Reentrancy guard whose flag lives in transient storage, so it costs no persistent SSTORE and resets every transaction.
abstract contract TransientLock {
    error Reentrancy();

    /// @dev uint256(keccak256("pad.transient.lock")) - 1
    bytes32 private constant LOCK_SLOT = bytes32(uint256(keccak256("pad.transient.lock")) - 1);

    modifier nonReentrant() {
        bool locked;
        bytes32 slot = LOCK_SLOT;
        assembly ("memory-safe") {
            locked := tload(slot)
        }
        if (locked) revert Reentrancy();
        assembly ("memory-safe") {
            tstore(slot, 1)
        }
        _;
        assembly ("memory-safe") {
            tstore(slot, 0)
        }
    }
}
