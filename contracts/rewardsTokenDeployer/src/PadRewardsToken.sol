// PadRewardsToken: the launch token for creators who share their fees with holders. Same fixed supply, no owner, no tax, no block as PadToken. Fees brought in by collect(), open to anyone, are released evenly over the next UTC hour to holders, by balance and time held; holders claim by hand in the pair asset. Transfers read only this contract's storage and the clock, never another contract, and nothing about rewards can make them fail. Exports contract PadRewardsToken.
// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {ERC20} from "solmate/src/tokens/ERC20.sol";
import {SafeTransferLib} from "solmate/src/utils/SafeTransferLib.sol";

import {PadHook} from "./PadHook.sol";
import {TransientLock} from "./libraries/TransientLock.sol";
import {FeeSplitter} from "./splitter/FeeSplitter.sol";

interface IPadLaunches {
    function metadataURIOf(address token) external view returns (string memory);
    function creatorOf(address token) external view returns (address);
}

contract PadRewardsToken is TransientLock {
    uint256 public constant SUPPLY = 1_000_000_000 ether;
    uint8 public constant decimals = 18;
    /// @notice Released fees are divided by at least 1 % of the supply; what that leaves over is the creator's.
    uint256 public constant MIN_DIVISOR = SUPPLY / 100;
    address private constant DEAD = 0x000000000000000000000000000000000000dEaD;
    uint256 private constant HOUR = 3600;
    /// @dev Precision of the index. A release loses less than supply / 2^112 units, two ten-millionths of the smallest one, so even
    ///      one release per second takes nothing visible from holders of a coin without decimals.
    uint256 private constant SCALE = 112;
    uint256 private constant MASK96 = type(uint96).max;
    uint256 private constant MASK112 = type(uint112).max;
    uint256 private constant MASK160 = type(uint160).max;

    /// @notice The launchpad factory this token was launched from.
    address public immutable factory;
    PadHook public immutable hook;
    address public immutable poolManager;
    /// @notice The holders' part of the creator's fees, in hundredths of a percent.
    uint16 public immutable holderBps;
    uint256 private immutable _chainId;
    bytes32 private immutable _domainSeparator;

    // Same order as solmate's ERC20, so that the balance is where simulators look for it.
    string public name;
    string public symbol;
    uint256 public totalSupply;
    /// @dev Holder: balance (low 96 bits), then the index they are credited up to (160). PoolManager: balance (96), then the
    ///      sum of the other excluded balances (96).
    mapping(address => uint256) private _accounts;
    mapping(address => mapping(address => uint256)) public allowance;
    mapping(address => uint256) public nonces;

    /// @dev Index (low 160 bits): fees released per token unit since the beginning, times 2^112. Then the time of the last
    ///      release (64) and a count of releases (32), there only so that this slot changes, at the same cost, every time.
    uint256 private _clock;
    /// @dev Hour number (low 32 bits), whole amount of that hour's window (112), of the next hour's window (112). Written by
    ///      collections only: transfers work out by themselves which hours have passed.
    uint256 private _windows;
    /// @notice Pair asset held here that already belongs to somebody or to a window.
    uint256 public accounted;
    /// @dev Released while too few tokens were held outside the pool: the creator's, times 2^112.
    uint256 private _creatorOwed;
    /// @dev Settled and not claimed, times 2^112: fractions are kept. Each credit adds 1, a 5 x 10^33rd of the smallest unit, so
    ///      that the slot is never empty after the first receipt and always costs the same to write. It would take 2^112 credits
    ///      to make one unit of these, so no sum of payments can pass what was received.
    mapping(address => uint256) private _rewards;

    event Transfer(address indexed from, address indexed to, uint256 amount);
    event Approval(address indexed owner, address indexed spender, uint256 amount);
    /// @dev `hour` x 3600 is when the release of this amount starts.
    event Collected(address indexed asset, uint256 amount, uint256 hour);
    event RewardsClaimed(address indexed holder, address indexed asset, address to, uint256 amount);
    event CreatorPaid(address indexed asset, address indexed to, uint256 amount);

    error NotSelf();
    error NotCreator();
    error InvalidAsset();
    error InvalidDestination();
    error PaymentRefused();

    /// @param factory_ The launchpad factory. Given, because RewardsTokenDeployer deploys this token on its behalf.
    constructor(
        string memory name_,
        string memory symbol_,
        address factory_,
        address hook_,
        address poolManager_,
        uint16 holderBps_
    ) {
        name = name_;
        symbol = symbol_;
        factory = factory_;
        hook = PadHook(hook_);
        poolManager = poolManager_;
        holderBps = holderBps_;
        _chainId = block.chainid;
        _domainSeparator = _computeDomainSeparator();
        // Never zero, for the same reason: a first write later would make a sell dearer than its estimate.
        _clock = block.timestamp << 160;
        _windows = block.timestamp / HOUR;
        _creatorOwed = 1;
        totalSupply = SUPPLY;
        _accounts[hook_] = SUPPLY;
        emit Transfer(address(0), hook_, SUPPLY);
    }

    receive() external payable {}

    /// @notice Link to the token's metadata, fixed at launch.
    function contractURI() external view returns (string memory) {
        return IPadLaunches(factory).metadataURIOf(address(this));
    }

    // ------------------------------------------------------------------ ERC20

    function balanceOf(address account) public view returns (uint256) {
        return _accounts[account] & MASK96;
    }

    function approve(address spender, uint256 amount) external returns (bool) {
        allowance[msg.sender][spender] = amount;
        emit Approval(msg.sender, spender, amount);
        return true;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        _move(msg.sender, to, amount);
        return true;
    }

    function transferFrom(address from, address to, uint256 amount) external returns (bool) {
        uint256 allowed = allowance[from][msg.sender];
        if (allowed != type(uint256).max) allowance[from][msg.sender] = allowed - amount;
        _move(from, to, amount);
        return true;
    }

    /// @dev Fails only if `from` has too little. Both sides are credited on their old balances first.
    function _move(address from, address to, uint256 amount) private {
        uint256 index = _release();
        uint256 a = _accounts[from];
        uint256 left = (a & MASK96) - amount; // the only checked line: an insufficient balance reverts, as in any ERC20
        unchecked {
            if (from == poolManager) {
                _accounts[from] = a - amount;
            } else if (_isSink(from)) {
                _accounts[from] = left;
                _accounts[poolManager] -= amount << 96;
            } else {
                _credit(from, a, index);
                _accounts[from] = left | index << 96;
            }
            a = _accounts[to];
            if (to == poolManager) {
                _accounts[to] = a + amount;
            } else if (_isSink(to)) {
                _accounts[to] = (a & MASK96) + amount;
                _accounts[poolManager] += amount << 96;
            } else {
                _credit(to, a, index);
                _accounts[to] = ((a & MASK96) + amount) & MASK96 | index << 96;
            }
        }
        emit Transfer(from, to, amount);
    }

    /// @dev Addresses that can never claim: they earn nothing.
    function _isSink(address a) private view returns (bool) {
        return a == DEAD || a == address(0) || a == address(this);
    }

    // ------------------------------------------------------------------ rewards, inside transfers: storage and clock only

    // The gas of a transfer must not depend on the moment: wallets and terminals send what an estimate said some time before. So
    // the same slots are written each time, with a new value each time, whether something was released or not.

    /// @dev An index above the global one, as a simulator can write it, counts as nothing earned.
    function _credit(address holder, uint256 account, uint256 index) private {
        unchecked {
            uint256 own = account >> 96;
            uint256 before = _rewards[holder];
            uint256 total = before + (index > own ? (account & MASK96) * (index - own) : 0) + 1;
            _rewards[holder] = total < before ? type(uint256).max : total;
        }
    }

    /// @dev Credits everything the clock has freed since the last release, on the balances as they are.
    function _release() private returns (uint256 index) {
        unchecked {
            uint256 clock = _clock;
            (uint256 freed,) = _freed(_windows, (clock >> 160) & type(uint64).max);
            uint256 toCreator;
            (index, toCreator) = _share(freed, clock & MASK160);
            _clock = index | uint256(uint64(block.timestamp)) << 160 | ((clock >> 224) + 1) << 224;
            _creatorOwed += toCreator + 1; // written each time too, as holdings can cross 1 % of the supply at any moment
        }
    }

    /// @dev What both windows freed between `last` and now, and the windows as they stand in the present hour. An hour that
    ///      has passed has freed all of its amount, so at most two steps are ever needed.
    function _freed(uint256 w, uint256 last) private view returns (uint256 freed, uint256 rolled) {
        unchecked {
            uint256 hour = w & type(uint32).max;
            uint256 current = (w >> 32) & MASK112;
            uint256 next = w >> 144;
            freed = _part(current, hour * HOUR, last) + _part(next, (hour + 1) * HOUR, last);
            uint256 present = (block.timestamp / HOUR) & type(uint32).max;
            if (present <= hour) rolled = w;
            else if (present == hour + 1) rolled = present | next << 32;
            else rolled = present;
        }
    }

    /// @dev Difference of two totals counted from the start of the window: nothing is lost by rounding between two calls, and
    ///      the last second frees all that is left.
    function _part(uint256 amount, uint256 start, uint256 last) private view returns (uint256) {
        unchecked {
            if (amount == 0 || block.timestamp <= start) return 0;
            uint256 to = block.timestamp - start;
            uint256 from = last > start ? last - start : 0;
            if (to > HOUR) to = HOUR;
            if (from >= to) return 0;
            return amount * to / HOUR - amount * from / HOUR;
        }
    }

    /// @dev The divisor is never below 1 % of the supply, so it is never zero. `toCreator` is exactly what the holders cannot
    ///      get, times 2^112: released = credited to holders + creator, without a unit made up or lost.
    function _share(uint256 freed, uint256 index) private view returns (uint256 newIndex, uint256 toCreator) {
        unchecked {
            uint256 pool = _accounts[poolManager];
            uint256 excluded = (pool & MASK96) + (pool >> 96);
            uint256 eligible = excluded < SUPPLY ? SUPPLY - excluded : 0;
            uint256 divisor = eligible > MIN_DIVISOR ? eligible : MIN_DIVISOR;
            uint256 step = (freed << SCALE) / divisor;
            newIndex = index + step;
            if (newIndex > MASK160) return (index, freed << SCALE); // out of range: holders stop earning, nothing breaks
            if (eligible < divisor) toCreator = (freed << SCALE) - step * eligible;
        }
    }

    // ------------------------------------------------------------------ rewards, outside transfers

    /// @notice Brings in the fees waiting in the hook and the splitter; they are released over the next UTC hour. Anyone can
    ///         call. Pair asset sent here by any other way is shared the same.
    function collect() external nonReentrant returns (uint256) {
        return _collect();
    }

    /// @dev Only for claim(): the whole collection succeeds or fails as one.
    function collectSelf() external {
        if (msg.sender != address(this)) revert NotSelf();
        _collect();
    }

    function _collect() private returns (uint256 amount) {
        PadHook.Launch memory l = hook.launchOf(address(this));
        address[] memory t = new address[](1);
        t[0] = address(this);
        if (hook.claimableOf(t)[0] > 0) hook.claim(t);
        FeeSplitter s = FeeSplitter(payable(l.payout));
        if (s.due(l.quote, address(this)) > 0) s.release(l.quote, address(this));
        uint256 held = _held(l.quote);

        // No outside call from here on. A coin that called back may have moved tokens: everything is read now.
        _release();
        uint256 known = accounted;
        if (held <= known) return 0;
        unchecked {
            (, uint256 w) = _freed(_windows, block.timestamp);
            if (w == 0 || w & type(uint32).max < block.timestamp / HOUR) w = block.timestamp / HOUR;
            uint256 room = MASK112 - (w >> 144);
            amount = held - known;
            if (amount > room) amount = room; // the rest waits here for the next collection
            _windows = w + (amount << 144);
            accounted = known + amount;
            emit Collected(l.quote, amount, block.timestamp / HOUR + 1);
        }
    }

    /// @notice Sends the caller what they have earned so far, after collecting if that is possible now. Returns 0, without
    ///         failing, when nothing is earned yet: the collection still counts.
    function claim(address to) external nonReentrant returns (uint256 amount) {
        if (to == address(0) || to == address(this)) revert InvalidDestination();
        try this.collectSelf() {} catch {}
        uint256 index = _release();
        uint256 a = _accounts[msg.sender];
        _credit(msg.sender, a, index);
        _accounts[msg.sender] = (a & MASK96) | index << 96;
        address asset_ = asset();
        amount = _payable(asset_, _rewards[msg.sender] >> SCALE);
        if (amount == 0) return 0;
        _rewards[msg.sender] -= amount << SCALE;
        accounted -= amount;
        emit RewardsClaimed(msg.sender, asset_, to, amount);
        _send(asset_, to, amount);
    }

    /// @notice Sends the creator their part of the pair asset, or all of any other asset received here. Anyone can send it to
    ///         the creator; only the creator can name another address.
    function payCreator(address asset_, address to) external nonReentrant returns (uint256 amount) {
        address creator = IPadLaunches(factory).creatorOf(address(this));
        if (msg.sender != creator && to != creator) revert NotCreator();
        if (to == address(0) || to == address(this)) revert InvalidDestination();
        if (asset_ == address(this)) revert InvalidAsset();
        address pair = asset();
        if (asset_ == pair) {
            _release();
            amount = _payable(asset_, _creatorOwed >> SCALE);
            _creatorOwed -= amount << SCALE;
            accounted -= amount;
        } else {
            amount = _held(asset_);
        }
        if (amount == 0) return 0;
        emit CreatorPaid(asset_, to, amount);
        if (asset_ == pair) {
            _send(asset_, to, amount);
        } else {
            // A coin can have two addresses over the same balances: sending the other asset must not touch the holders' money.
            uint256 before = _held(pair);
            _send(asset_, to, amount);
            if (_held(pair) < before) revert InvalidAsset();
        }
    }

    /// @dev If the pair asset took some back, what is left is paid and the rest stays owed.
    function _payable(address asset_, uint256 owed) private view returns (uint256) {
        uint256 held = _held(asset_);
        if (held > accounted) held = accounted;
        return owed > held ? held : owed;
    }

    function _held(address asset_) private view returns (uint256) {
        return asset_ == address(0) ? address(this).balance : ERC20(asset_).balanceOf(address(this));
    }

    function _send(address asset_, address to, uint256 amount) private {
        if (asset_ == address(0)) {
            bool ok;
            // Copies no return data: the receiver cannot make the caller pay for a huge answer.
            assembly ("memory-safe") {
                ok := call(gas(), to, amount, 0, 0, 0, 0)
            }
            if (!ok) revert PaymentRefused();
        } else {
            SafeTransferLib.safeTransfer(ERC20(asset_), to, amount);
        }
    }

    // ------------------------------------------------------------------ views

    /// @notice The pair asset of the launch, in which rewards are paid. address(0) = OKB.
    function asset() public view returns (address) {
        return hook.launchOf(address(this)).quote;
    }

    /// @notice What payCreator() can send in the pair asset, as of the last release.
    function creatorOwed() external view returns (uint256) {
        return _creatorOwed >> SCALE;
    }

    /// @notice What `holder` has earned up to now and can claim.
    function earned(address holder) external view returns (uint256) {
        if (holder == poolManager || _isSink(holder)) return 0;
        uint256 index = _clock & MASK160;
        (uint256 freed,) = _freed(_windows, (_clock >> 160) & type(uint64).max);
        if (freed > 0) (index,) = _share(freed, index);
        uint256 a = _accounts[holder];
        uint256 own = a >> 96;
        return (_rewards[holder] + (index > own ? (a & MASK96) * (index - own) : 0)) >> SCALE;
    }

    /// @notice The hour being paid (x 3600 = its start), its whole amount, and what is waiting for the next hour.
    function stream() external view returns (uint256 hour, uint256 current, uint256 next) {
        hour = block.timestamp / HOUR;
        (, uint256 w) = _freed(_windows, block.timestamp);
        if (w & type(uint32).max == hour) (current, next) = ((w >> 32) & MASK112, w >> 144);
    }

    // ------------------------------------------------------------------ EIP-2612, as in solmate

    function permit(address owner, address spender, uint256 value, uint256 deadline, uint8 v, bytes32 r, bytes32 s)
        external
    {
        require(deadline >= block.timestamp, "PERMIT_DEADLINE_EXPIRED");
        bytes32 digest = keccak256(
            abi.encodePacked(
                "\x19\x01",
                DOMAIN_SEPARATOR(),
                keccak256(
                    abi.encode(
                        keccak256("Permit(address owner,address spender,uint256 value,uint256 nonce,uint256 deadline)"),
                        owner,
                        spender,
                        value,
                        nonces[owner]++,
                        deadline
                    )
                )
            )
        );
        address signer = ecrecover(digest, v, r, s);
        require(signer != address(0) && signer == owner, "INVALID_SIGNER");
        allowance[owner][spender] = value;
        emit Approval(owner, spender, value);
    }

    function DOMAIN_SEPARATOR() public view returns (bytes32) {
        return block.chainid == _chainId ? _domainSeparator : _computeDomainSeparator();
    }

    function _computeDomainSeparator() private view returns (bytes32) {
        return keccak256(
            abi.encode(
                keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"),
                keccak256(bytes(name)),
                keccak256("1"),
                block.chainid,
                address(this)
            )
        );
    }
}
