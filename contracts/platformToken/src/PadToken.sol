// PadToken: the plain fixed-supply ERC20 every launch deploys (1,000,000,000 tokens, 18 decimals, minted once to the hook, which puts it in the pool). No owner, no mint, no tax, no blacklist, no pause; EIP-2612 permit from solmate. Two read-only links for explorers and terminals: factory() and contractURI() (ERC-7572 name), the metadata URI given at launch. Exports contract PadToken.
// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {ERC20} from "solmate/src/tokens/ERC20.sol";

interface IPadMetadata {
    function metadataURIOf(address token) external view returns (string memory);
}

contract PadToken is ERC20 {
    uint256 public constant SUPPLY = 1_000_000_000 ether;
    /// @notice The launchpad factory that deployed this token.
    address public immutable factory;

    constructor(string memory name_, string memory symbol_, address recipient) ERC20(name_, symbol_, 18) {
        factory = msg.sender;
        _mint(recipient, SUPPLY);
    }

    /// @notice Link to the token's metadata, fixed at launch. Read from the factory, so that the token's address does not
    ///         depend on it.
    function contractURI() external view returns (string memory) {
        return IPadMetadata(factory).metadataURIOf(address(this));
    }
}
