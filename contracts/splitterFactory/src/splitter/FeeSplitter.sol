// FeeSplitter: a payout address shared by 1 to 8 wallets with fixed shares. It is set as the payout of one or more launches, receives their creator fees, and each recipient takes their part whenever they want, per asset. No owner, no upgrade, no way to change recipients or shares. Deployed by FeeSplitterFactory as minimal proxies that carry their own shares in their code. Exports contract FeeSplitter.
// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {ERC20} from "solmate/src/tokens/ERC20.sol";
import {SafeTransferLib} from "solmate/src/utils/SafeTransferLib.sol";

import {PadHook} from "../PadHook.sol";
import {TransientLock} from "../libraries/TransientLock.sol";

/// @notice Assets are addresses, address(0) = OKB. What an account may have taken in total, for one asset, is
///         floor(everything ever received * share / 10000). Everything ever received = balance + everything paid out, so it does
///         not matter how or when the asset came in: claimed by anyone, sent directly, or sent before this contract existed.
///         The rounding remainder, less than one smallest unit per recipient, stays here and is shared with the next income.
contract FeeSplitter is TransientLock {
    /// @notice Shares are in hundredths of a percent.
    uint256 public constant TOTAL_BPS = 10_000;
    /// @dev Length of the proxy code that comes before the shares.
    uint256 private constant PROXY_LENGTH = 45;

    PadHook public immutable hook;
    address private immutable _implementation;

    /// @notice Everything paid out so far, per asset.
    mapping(address asset => uint256) public totalPaid;
    /// @notice What each recipient has taken so far, per asset.
    mapping(address asset => mapping(address recipient => uint256)) public paid;

    /// @dev `to` differs from `recipient` only when the recipient asked for it.
    event Paid(address indexed asset, address indexed recipient, address indexed to, uint256 amount);

    error NotRecipient();
    error NotPayout();
    error NothingDue();
    error InvalidDestination();
    error PaymentRefused();
    error NotASplitter();

    constructor(PadHook _hook) {
        hook = _hook;
        _implementation = address(this);
    }

    /// @dev Accepts OKB from anyone: the PoolManager pays the claims. The implementation itself refuses it.
    receive() external payable {
        if (address(this) == _implementation) revert NotASplitter();
    }

    // ------------------------------------------------------------------ taking one's part

    /// @notice Sends the caller's part of `asset` to `to`. A recipient that cannot receive an asset names another address here.
    function withdraw(address asset, address to) external nonReentrant returns (uint256) {
        return _pay(asset, msg.sender, to);
    }

    /// @notice Sends a recipient's part of `asset` to that recipient. Anyone can call.
    function release(address asset, address recipient) external nonReentrant returns (uint256) {
        return _pay(asset, recipient, recipient);
    }

    /// @notice Claims the creator fees of `launches` into this contract, then sends the caller's part of `asset` to `to`.
    ///         Launches with nothing to claim are skipped, so a claim made by somebody else just before changes nothing.
    function claimAndWithdraw(address[] calldata launches, address asset, address to)
        external
        nonReentrant
        returns (uint256)
    {
        uint256[] memory amounts = hook.claimableOf(launches);
        for (uint256 i; i < amounts.length; ++i) {
            if (amounts[i] > 0) {
                hook.claim(launches);
                break;
            }
        }
        return _pay(asset, msg.sender, to);
    }

    /// @dev Books before paying. If the payment fails everything reverts, for this recipient only.
    function _pay(address asset, address recipient, address to) private returns (uint256 amount) {
        if (to == address(0) || to == address(this)) revert InvalidDestination();
        uint256 share = shareOf(recipient);
        if (share == 0) revert NotRecipient();
        amount = _due(asset, recipient, share);
        if (amount == 0) revert NothingDue();
        paid[asset][recipient] += amount;
        totalPaid[asset] += amount;
        emit Paid(asset, recipient, to, amount);
        if (asset == address(0)) {
            bool ok;
            // Copies no return data: the receiver cannot make the caller pay for a huge answer.
            assembly ("memory-safe") {
                ok := call(gas(), to, amount, 0, 0, 0, 0)
            }
            if (!ok) revert PaymentRefused();
        } else {
            SafeTransferLib.safeTransfer(ERC20(asset), to, amount);
        }
    }

    // ------------------------------------------------------------------ becoming the payout of an existing launch

    /// @notice Second step of moving an existing launch here, after hook.setPayout(token, this splitter). Reserved to the
    ///         launch's current payout, who can still cancel until then. Final: this contract can never hand the launch on.
    function acceptPayout(address token) external {
        if (hook.launchOf(token).payout != msg.sender) revert NotPayout();
        hook.acceptPayout(token);
    }

    // ------------------------------------------------------------------ views

    /// @notice What `recipient` can take now, not counting fees still to be claimed from the hook.
    function due(address asset, address recipient) external view returns (uint256) {
        return _due(asset, recipient, shareOf(recipient));
    }

    /// @notice For each asset, what `recipient` can take once the fees of `launches` are claimed. Launches that are not paid to
    ///         this splitter count for nothing; list each launch once.
    function claimable(address recipient, address[] calldata assets, address[] calldata launches)
        external
        view
        returns (uint256[] memory amounts)
    {
        amounts = new uint256[](assets.length);
        uint256 share = shareOf(recipient);
        uint256[] memory fees = hook.claimableOf(launches);
        for (uint256 i; i < launches.length; ++i) {
            if (fees[i] == 0) continue;
            PadHook.Launch memory l = hook.launchOf(launches[i]);
            if (l.payout != address(this)) continue;
            for (uint256 j; j < assets.length; ++j) {
                if (assets[j] == l.quote) amounts[j] += fees[i];
            }
        }
        for (uint256 j; j < assets.length; ++j) {
            amounts[j] = _dueWith(assets[j], recipient, share, amounts[j]);
        }
    }

    /// @notice Everything received so far, per asset.
    function totalReceived(address asset) public view returns (uint256) {
        return _balance(asset) + totalPaid[asset];
    }

    /// @notice The share of an account in hundredths of a percent, zero if it is not a recipient.
    function shareOf(address account) public view returns (uint256) {
        uint256[] memory words = _words();
        for (uint256 i; i < words.length; ++i) {
            if (address(uint160(words[i] >> 96)) == account) return uint96(words[i]);
        }
        return 0;
    }

    /// @notice All recipients and their shares, in the order given at creation.
    function recipients() external view returns (address[] memory accounts, uint256[] memory shares) {
        uint256[] memory words = _words();
        accounts = new address[](words.length);
        shares = new uint256[](words.length);
        for (uint256 i; i < words.length; ++i) {
            accounts[i] = address(uint160(words[i] >> 96));
            shares[i] = uint96(words[i]);
        }
    }

    /// @dev If the issuer of an asset takes some back from this contract, those who took less are paid first, up to what is left.
    function _due(address asset, address recipient, uint256 share) private view returns (uint256) {
        return _dueWith(asset, recipient, share, 0);
    }

    /// @param incoming Fees about to arrive, only for claimable().
    function _dueWith(address asset, address recipient, uint256 share, uint256 incoming)
        private
        view
        returns (uint256 amount)
    {
        uint256 entitled = (totalReceived(asset) + incoming) * share / TOTAL_BPS;
        uint256 already = paid[asset][recipient];
        if (entitled <= already) return 0;
        amount = entitled - already;
        uint256 balance = _balance(asset) + incoming;
        if (amount > balance) amount = balance;
    }

    function _balance(address asset) private view returns (uint256) {
        return asset == address(0) ? address(this).balance : ERC20(asset).balanceOf(address(this));
    }

    /// @dev Reads the shares behind the proxy code: one word each, recipient (20 bytes) then share (12 bytes).
    function _words() private view returns (uint256[] memory words) {
        if (address(this) == _implementation) revert NotASplitter();
        uint256 size = address(this).code.length - PROXY_LENGTH;
        words = new uint256[](size / 32);
        assembly ("memory-safe") {
            extcodecopy(address(), add(words, 0x20), PROXY_LENGTH, size)
        }
    }
}
