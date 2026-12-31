// RewardsTokenDeployer: creates the rewards version of the launch token for whoever calls, with that caller as the token's factory. It exists only because the code of both tokens does not fit in PadFactory, which checks the hash of this contract's code when it is deployed. No state, no owner, no money, no constructor argument. The caller is part of the salt, so nobody can take an address meant for somebody else. Exports contract RewardsTokenDeployer.
// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {PadRewardsToken} from "./PadRewardsToken.sol";

contract RewardsTokenDeployer {
    /// @notice Creates the token, whole supply to `hook`. The token's factory is the caller.
    function deploy(
        bytes32 salt,
        string calldata name,
        string calldata symbol,
        address hook,
        address poolManager,
        uint16 holderBps
    ) external returns (address) {
        return address(
            new PadRewardsToken{salt: keccak256(abi.encode(msg.sender, salt))}(
                name, symbol, msg.sender, hook, poolManager, holderBps
            )
        );
    }

    /// @notice Hash of the creation code that deploy() uses for `factory` as caller, to compute the address in advance.
    function initCodeHash(
        address factory,
        string calldata name,
        string calldata symbol,
        address hook,
        address poolManager,
        uint16 holderBps
    ) external pure returns (bytes32) {
        return keccak256(
            abi.encodePacked(
                type(PadRewardsToken).creationCode, abi.encode(name, symbol, factory, hook, poolManager, holderBps)
            )
        );
    }
}
