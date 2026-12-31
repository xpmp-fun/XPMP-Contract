// PadProofs: optional launch proofs, separate from the launch path so that nothing here can affect launching, trading, fees or migration. The creator signs their launch with an ML-DSA-65 (FIPS 204) key and X Layer's verifier precompile checks it. The signed digest binds chain, this contract, factory, creator, token and launch terms; the token address is the nonce, and a token is proven once. Input format from the official okx/xlayer-sdk (pqc/js, pqc/rust): publicKey(1952) || signature(3309) || message, empty context, answer = 32-byte word 1 valid / 0 invalid. Exports contract PadProofs.
// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {PadFactory} from "./PadFactory.sol";

contract PadProofs {
    address public constant PRECOMPILE = 0x786C617965720000000000000000000000000100;
    uint256 public constant PUBLIC_KEY_LENGTH = 1952;
    uint256 public constant SIGNATURE_LENGTH = 3309;
    bytes32 public constant DOMAIN = keccak256("Xpmp.LaunchProof.v1");

    enum Status {
        Invalid,
        Valid,
        Unavailable // the precompile is missing or answered something unexpected
    }

    struct Proof {
        bytes32 publicKeyHash;
        uint40 provenAt;
    }

    PadFactory public immutable factory;
    mapping(address token => Proof) public proofOf;

    event LaunchProven(
        address indexed token,
        address indexed creator,
        bytes32 indexed publicKeyHash,
        bytes32 digest,
        bytes publicKey,
        bytes signature
    );

    error UnknownToken();
    error NotCreator();
    error AlreadyProven();
    error ProofInvalid();
    error ProofUnavailable();

    constructor(PadFactory _factory) {
        factory = _factory;
    }

    /// @notice Records the creator's proof for `token`. Only its creator, once.
    function prove(address token, bytes calldata publicKey, bytes calldata signature) external {
        bytes32 message = digestOf(token);
        if (factory.creatorOf(token) != msg.sender) revert NotCreator();
        if (proofOf[token].provenAt != 0) revert AlreadyProven();
        Status status = check(publicKey, signature, message);
        if (status == Status.Unavailable) revert ProofUnavailable();
        if (status != Status.Valid) revert ProofInvalid();
        bytes32 keyHash = keccak256(publicKey);
        proofOf[token] = Proof(keyHash, uint40(block.timestamp));
        emit LaunchProven(token, msg.sender, keyHash, message, publicKey, signature);
    }

    /// @notice The 32 bytes to sign with ML-DSA-65 (pure, empty context).
    function digestOf(address token) public view returns (bytes32) {
        address creator = factory.creatorOf(token);
        if (creator == address(0)) revert UnknownToken();
        return keccak256(
            abi.encode(DOMAIN, block.chainid, address(this), address(factory), creator, token, factory.termsHashOf(token))
        );
    }

    /// @notice Asks the precompile. Does not revert when the precompile is missing.
    function check(bytes calldata publicKey, bytes calldata signature, bytes32 message) public view returns (Status) {
        if (publicKey.length != PUBLIC_KEY_LENGTH || signature.length != SIGNATURE_LENGTH) return Status.Invalid;
        (bool ok, bytes memory out) = PRECOMPILE.staticcall(abi.encodePacked(publicKey, signature, message));
        if (!ok || out.length != 32) return Status.Unavailable;
        uint256 word = abi.decode(out, (uint256));
        if (word > 1) return Status.Unavailable;
        return word == 1 ? Status.Valid : Status.Invalid;
    }
}
