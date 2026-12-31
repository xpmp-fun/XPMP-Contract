// CashbackPot: holds the part of a launch's creator fees that goes back to its traders, in OKB. A server posts one list for each period, as a Merkle root with its own money; it counts after a public day, during which it can be refused; then each wallet of the list claims its amount once. Exports contract CashbackPot.
// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {MerkleProofLib} from "solmate/src/utils/MerkleProofLib.sol";

interface ISplitters {
    function isSplitter(address splitter) external view returns (bool);
}

/// @notice Each round has its own total, set aside when it is posted: no later list can touch what an earlier one promised. What
///         a list says cannot be checked here, only what it can cost: at most `maxRound` for each NOTICE, never more than the
///         money that is here and promised to nobody. Once open, a round cannot be stopped or changed by anyone. The only money
///         that comes in is the creator's: from a fee splitter or from their wallet. Traders never pay anything in.
contract CashbackPot {
    /// @notice Time between the posting of a round and the first claim, to compute the list again and refuse it if it is wrong.
    uint256 public constant NOTICE = 24 hours;
    /// @notice Time to claim, at least. After that the round can be closed, and what is left in it goes to `leftTo`.
    uint256 public constant KEEP = 30 days;

    struct Round {
        bytes32 root;
        uint128 total;
        uint128 paid;
        uint64 opensAt;
        uint64 fromBlock;
        uint64 toBlock;
        bool closed; // refused, or over
    }

    /// @notice The creator's wallet. Never changes.
    address public immutable owner;
    ISplitters public immutable splitters;
    /// @notice Receives what nobody claimed, for example the buyback module of the token, which only buys and burns. Fixed.
    address payable public immutable leftTo;
    /// @notice Posts the rounds. Zero: nobody but the owner.
    address public poster;
    /// @notice Can only refuse a round that waits.
    address public stopper;
    /// @notice Largest total of one round.
    uint256 public maxRound;
    /// @notice Last block covered by a round. The next round begins right after it.
    uint64 public lastBlock;
    /// @notice What the rounds that are not closed still have to pay.
    uint256 public owed;
    Round[] private _rounds;
    mapping(uint256 id => mapping(address account => bool)) public claimed;

    event Posted(uint256 indexed id, bytes32 root, uint256 total, uint64 fromBlock, uint64 toBlock, uint64 opensAt);
    event Refused(uint256 indexed id, address by);
    event OpenedNow(uint256 indexed id);
    event Claimed(uint256 indexed id, address indexed account, uint256 amount);
    event Closed(uint256 indexed id, uint256 left);
    event TakenBack(uint256 amount);
    event PosterChanged(address poster);
    event StopperChanged(address stopper);
    event MaxRoundChanged(uint256 maxRound);

    error InvalidSettings();
    error NotAccepted();
    error NotAllowed();
    error InvalidRound();
    error WrongPeriod(uint64 expectedFrom);
    error RoundWaiting(uint256 id);
    error AboveMax(uint256 maxRound);
    error NotEnough(uint256 free);
    error NotWaiting();
    error RoundNotOpen();
    error RoundClosed();
    error TooEarly(uint256 allowedAt);
    error WrongLengths();
    error AlreadyClaimed();
    error WrongProof();
    error AboveTotal();
    error PaymentRefused();

    /// @param _firstBlock First block of the first round.
    constructor(
        ISplitters _splitters,
        address _owner,
        address payable _leftTo,
        address _poster,
        address _stopper,
        uint256 _maxRound,
        uint64 _firstBlock
    ) {
        if (_owner == address(0) || _leftTo == address(0) || _firstBlock == 0) revert InvalidSettings();
        if (_splitters.isSplitter(address(this))) revert InvalidSettings(); // also: the factory answers
        splitters = _splitters;
        owner = _owner;
        leftTo = _leftTo;
        (poster, stopper, maxRound, lastBlock) = (_poster, _stopper, _maxRound, _firstBlock - 1);
        emit PosterChanged(_poster);
        emit StopperChanged(_stopper);
        emit MaxRoundChanged(_maxRound);
    }

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotAllowed();
        _;
    }

    /// @dev Creator fees only: from a splitter of our factory, or from the owner.
    receive() external payable {
        if (msg.sender != owner && !splitters.isSplitter(msg.sender)) revert NotAccepted();
    }

    // ------------------------------------------------------------------ rounds

    /// @notice Posts the list of a period and sets its total aside. One at a time: the round before must be open or refused.
    /// @param root Merkle root, pairs sorted, of the leaves keccak256(keccak256(abi.encode(account, amount, salt))), one for
    ///        each account.
    function post(bytes32 root, uint256 total, uint64 fromBlock, uint64 toBlock) external returns (uint256 id) {
        if (msg.sender != poster && msg.sender != owner) revert NotAllowed();
        id = _rounds.length;
        if (id > 0 && _waits(_rounds[id - 1])) revert RoundWaiting(id - 1);
        if (root == 0 || total == 0 || total > type(uint128).max) revert InvalidRound();
        if (fromBlock != lastBlock + 1 || toBlock < fromBlock || toBlock >= block.number) revert WrongPeriod(lastBlock + 1);
        if (total > maxRound) revert AboveMax(maxRound);
        if (total > free()) revert NotEnough(free());
        uint64 opensAt = uint64(block.timestamp + NOTICE);
        _rounds.push(Round(root, uint128(total), 0, opensAt, fromBlock, toBlock, false));
        owed += total;
        lastBlock = toBlock;
        emit Posted(id, root, total, fromBlock, toBlock, opensAt);
    }

    /// @notice Refuses a round that waits. Its money is free again, and its period can be posted again.
    function refuse(uint256 id) external {
        if (msg.sender != owner && msg.sender != stopper && msg.sender != poster) revert NotAllowed();
        Round storage r = _rounds[id];
        if (!_waits(r)) revert NotWaiting();
        r.closed = true;
        owed -= r.total;
        lastBlock = r.fromBlock - 1; // only the last round can wait
        emit Refused(id, msg.sender);
    }

    /// @notice The owner opens a round that waits, without the rest of the notice.
    /// @param root The root they have checked.
    function openNow(uint256 id, bytes32 root) external onlyOwner {
        Round storage r = _rounds[id];
        if (!_waits(r) || r.root != root) revert NotWaiting();
        r.opensAt = uint64(block.timestamp);
        emit OpenedNow(id);
    }

    /// @notice Pays the caller their amount in each of these rounds, all or none.
    function claim(
        uint256[] calldata ids,
        uint256[] calldata amounts,
        bytes32[] calldata salts,
        bytes32[][] calldata proofs
    ) external returns (uint256 sum) {
        uint256 n = ids.length;
        if (n == 0 || n != amounts.length || n != salts.length || n != proofs.length) revert WrongLengths();
        for (uint256 i; i < n; ++i) {
            (uint256 id, uint256 amount) = (ids[i], amounts[i]);
            Round storage r = _rounds[id];
            if (r.closed) revert RoundClosed();
            if (block.timestamp < r.opensAt) revert RoundNotOpen();
            if (claimed[id][msg.sender]) revert AlreadyClaimed();
            bytes32 leaf = keccak256(bytes.concat(keccak256(abi.encode(msg.sender, amount, salts[i]))));
            if (!MerkleProofLib.verify(proofs[i], r.root, leaf)) revert WrongProof();
            // A list that promises more than its total never reaches the money of another round.
            if (amount > r.total - r.paid) revert AboveTotal();
            claimed[id][msg.sender] = true;
            r.paid += uint128(amount);
            sum += amount;
            emit Claimed(id, msg.sender, amount);
        }
        owed -= sum;
        _pay(msg.sender, sum);
    }

    /// @notice Ends a round that has been open for KEEP, and sends what nobody claimed to `leftTo`. Anyone. Until somebody
    ///         does, it can still be claimed.
    function close(uint256 id) external {
        Round storage r = _rounds[id];
        if (r.closed) revert RoundClosed();
        if (block.timestamp < r.opensAt + KEEP) revert TooEarly(r.opensAt + KEEP);
        r.closed = true;
        uint256 left = r.total - r.paid;
        owed -= left;
        emit Closed(id, left);
        _pay(leftTo, left);
    }

    // ------------------------------------------------------------------ the owner

    /// @notice Sends the owner money that is promised to nobody, such as the part of wallets that get no cashback.
    function takeBack(uint256 amount) external onlyOwner {
        if (amount > free()) revert NotEnough(free());
        emit TakenBack(amount);
        _pay(owner, amount);
    }

    function setPoster(address to) external onlyOwner {
        poster = to;
        emit PosterChanged(to);
    }

    function setStopper(address to) external onlyOwner {
        stopper = to;
        emit StopperChanged(to);
    }

    /// @notice For the rounds to come.
    function setMaxRound(uint256 to) external onlyOwner {
        maxRound = to;
        emit MaxRoundChanged(to);
    }

    // ------------------------------------------------------------------ views

    /// @notice Money here that no round has promised.
    function free() public view returns (uint256) {
        return address(this).balance - owed;
    }

    function roundCount() external view returns (uint256) {
        return _rounds.length;
    }

    function round(uint256 id) external view returns (Round memory) {
        return _rounds[id];
    }

    // ------------------------------------------------------------------ inside

    function _waits(Round storage r) private view returns (bool) {
        return !r.closed && block.timestamp < r.opensAt;
    }

    /// @dev Books before paying. Copies no return data.
    function _pay(address to, uint256 amount) private {
        bool ok;
        assembly ("memory-safe") {
            ok := call(gas(), to, amount, 0, 0, 0, 0)
        }
        if (!ok) revert PaymentRefused();
    }
}
