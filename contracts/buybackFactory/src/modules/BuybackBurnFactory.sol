// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {PadHook} from "../PadHook.sol";
import {BuybackBurn} from "./BuybackBurn.sol";

contract BuybackBurnFactory {
    PadHook public immutable hook;
    address public immutable implementation;

    event ModuleCreated(address indexed token, address indexed module);

    error InvalidToken();
    error CreationFailed();

    constructor(PadHook hook_) {
        hook = hook_;
        implementation = address(new BuybackBurn(hook_));
    }

    function create(address token) external returns (address module) {
        bytes memory code = _creationCode(token);
        bytes32 salt = bytes32(uint256(uint160(token)));
        module = _addressOf(code, salt);
        if (module.code.length != 0) return module;
        address made;
        assembly ("memory-safe") {
            made := create2(0, add(code, 32), mload(code), salt)
        }
        if (made != module) revert CreationFailed();
        emit ModuleCreated(token, module);
    }

    function predict(address token) external view returns (address module) {
        return _addressOf(_creationCode(token), bytes32(uint256(uint160(token))));
    }

    function _addressOf(bytes memory code, bytes32 salt) private view returns (address) {
        return
            address(uint160(uint256(keccak256(abi.encodePacked(bytes1(0xff), address(this), salt, keccak256(code))))));
    }

    function _creationCode(address token) private view returns (bytes memory) {
        if (token == address(0)) revert InvalidToken();
        return abi.encodePacked(
            hex"61",
            uint16(77),
            hex"3d81600a3d39f3363d3d373d3d3d363d73",
            implementation,
            hex"5af43d82803e903d91602b57fd5bf3",
            abi.encode(token)
        );
    }
}
