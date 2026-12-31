// FeeSplitterFactory: creates FeeSplitters at addresses known in advance. The address depends on the recipients, the shares, their order and a salt, never on who creates it: creating the same one twice returns the first. No owner, no fee, no recipient added. Exports contract FeeSplitterFactory.
// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {PadHook} from "../PadHook.sol";
import {FeeSplitter} from "./FeeSplitter.sol";

contract FeeSplitterFactory {
    uint256 public constant MAX_RECIPIENTS = 8;
    uint256 public constant TOTAL_BPS = 10_000;

    PadHook public immutable hook;
    address public immutable poolManager;
    /// @notice The code shared by all splitters. It holds nothing and cannot be used directly.
    address public immutable implementation;

    /// @notice True for the splitters created here, and only for them.
    mapping(address splitter => bool) public isSplitter;

    event SplitterCreated(address indexed splitter, address[] recipients, uint256[] shares, bytes32 salt);
    /// @dev One per recipient, to find the splitters of a wallet from the logs.
    event RecipientSet(address indexed splitter, address indexed recipient, uint256 share);

    error InvalidRecipientCount();
    error InvalidRecipient(address recipient);
    error DuplicateRecipient(address recipient);
    error InvalidShares();
    error CreationFailed();

    /// @dev Calls nobody, so that it can be deployed before the hook, at whose address known in advance the core can then find
    ///      this factory. Whoever deploys must check both values.
    constructor(PadHook _hook, address _poolManager) {
        if (address(_hook) == address(0) || _poolManager == address(0)) revert InvalidRecipient(address(0));
        hook = _hook;
        poolManager = _poolManager;
        implementation = address(new FeeSplitter(_hook));
    }

    /// @notice Creates the splitter, or returns it if it exists.
    /// @param recipients 1 to 8 different addresses.
    /// @param shares One per recipient, in hundredths of a percent, none zero, adding up to exactly 10000.
    /// @param salt Any value. The same recipients, shares and order with another salt give another splitter.
    function create(address[] calldata recipients, uint256[] calldata shares, bytes32 salt)
        external
        returns (address splitter)
    {
        return _create(recipients, shares, salt);
    }

    /// @notice Same as create(), in the common form the launch factory uses for its payout factories. The token and the creator
    ///         play no part here.
    /// @param data abi.encode(address[] recipients, uint256[] shares, bytes32 salt)
    function createFor(address, address, bytes calldata data) external returns (address payout) {
        (address[] memory recipients, uint256[] memory shares, bytes32 salt) =
            abi.decode(data, (address[], uint256[], bytes32));
        return _create(recipients, shares, salt);
    }

    function _create(address[] memory recipients, uint256[] memory shares, bytes32 salt)
        private
        returns (address splitter)
    {
        bytes memory code = _creationCode(recipients, shares);
        splitter = _addressOf(code, salt);
        if (isSplitter[splitter]) return splitter;
        address made;
        assembly ("memory-safe") {
            made := create2(0, add(code, 0x20), mload(code), salt)
        }
        if (made != splitter) revert CreationFailed();
        isSplitter[splitter] = true;
        emit SplitterCreated(splitter, recipients, shares, salt);
        for (uint256 i; i < recipients.length; ++i) {
            emit RecipientSet(splitter, recipients[i], shares[i]);
        }
    }

    /// @notice The address create() gives for the same values. Reverts for the same reasons, so it also checks them.
    function predict(address[] calldata recipients, uint256[] calldata shares, bytes32 salt)
        external
        view
        returns (address)
    {
        return _addressOf(_creationCode(recipients, shares), salt);
    }

    function _addressOf(bytes memory code, bytes32 salt) private view returns (address) {
        return address(uint160(uint256(keccak256(abi.encodePacked(bytes1(0xff), address(this), salt, keccak256(code))))));
    }

    /// @dev An EIP-1167 minimal proxy (45 bytes) followed by one word per recipient, which the proxy never executes.
    function _creationCode(address[] memory recipients, uint256[] memory shares) private view returns (bytes memory) {
        uint256 n = recipients.length;
        if (n == 0 || n > MAX_RECIPIENTS || shares.length != n) revert InvalidRecipientCount();
        uint256[] memory words = new uint256[](n);
        uint256 sum;
        for (uint256 i; i < n; ++i) {
            address r = recipients[i];
            // Addresses of the pad that could never take their part out.
            if (r == address(0) || r == address(hook) || r == poolManager || r == address(this) || r == implementation) {
                revert InvalidRecipient(r);
            }
            for (uint256 j; j < i; ++j) {
                if (recipients[j] == r) revert DuplicateRecipient(r);
            }
            uint256 share = shares[i];
            if (share == 0 || share > TOTAL_BPS) revert InvalidShares();
            sum += share;
            words[i] = uint256(uint160(r)) << 96 | share;
        }
        if (sum != TOTAL_BPS) revert InvalidShares();
        return abi.encodePacked(
            hex"61",
            uint16(45 + 32 * n),
            hex"3d81600a3d39f3363d3d373d3d3d363d73",
            implementation,
            hex"5af43d82803e903d91602b57fd5bf3",
            words
        );
    }
}
