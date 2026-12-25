// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

/// Limit order book with internal balances. A price level is a first-in first-out queue of
/// orders. Market `m` trades asset 2m against asset 2m + 1. Storage-heavy: `place` writes a new
/// order, the level and a balance; `take` walks the queue and settles with every maker.
contract OrderBook {
    struct Order {
        address owner;
        uint96 amount;
    }

    struct Level {
        uint64 head;
        uint64 tail;
        uint128 total;
    }

    event Placed(uint256 indexed market, address indexed owner, bool bid, uint64 price, uint96 amount, uint256 index);
    event Taken(uint256 indexed market, address indexed taker, bool bid, uint64 price, uint256 amount);
    event Cancelled(uint256 indexed market, address indexed owner, bool bid, uint64 price, uint256 index);

    error InsufficientBalance(uint256 available, uint256 needed);
    error NotOwner();
    error NothingToFill();
    error ZeroAmount();

    mapping(address trader => mapping(uint256 asset => uint256)) public balances; // slot 0
    mapping(bytes32 level => Level) public levels; // slot 1
    mapping(bytes32 level => mapping(uint256 index => Order)) public orders; // slot 2
    mapping(uint256 market => uint256) public volume; // slot 3

    function levelKey(uint256 market, bool bid, uint64 price) public pure returns (bytes32) {
        return keccak256(abi.encode(market, bid, price));
    }

    /// Queues an order and locks what it sells.
    function place(uint256 market, bool bid, uint64 price, uint96 amount) external returns (uint256 index) {
        if (amount == 0 || price == 0) revert ZeroAmount();
        _debit(msg.sender, bid ? 2 * market + 1 : 2 * market, bid ? uint256(amount) * price : amount);
        bytes32 key = levelKey(market, bid, price);
        Level memory level = levels[key];
        index = level.tail;
        orders[key][index] = Order(msg.sender, amount);
        level.tail += 1;
        level.total += amount;
        levels[key] = level;
        emit Placed(market, msg.sender, bid, price, amount, index);
    }

    /// Fills up to `amount` against the queue of the other side at `price`.
    function take(uint256 market, bool bid, uint64 price, uint96 amount) external returns (uint256 filled) {
        bytes32 key = levelKey(market, !bid, price);
        Level memory level = levels[key];
        uint256 makerAsset = bid ? 2 * market + 1 : 2 * market;
        while (filled < amount && level.head < level.tail) {
            Order memory order = orders[key][level.head];
            uint256 part = amount - filled;
            if (part >= order.amount) {
                part = order.amount;
                delete orders[key][level.head];
                level.head += 1;
            } else {
                orders[key][level.head].amount = uint96(order.amount - part);
            }
            if (part > 0) balances[order.owner][makerAsset] += bid ? part * price : part;
            filled += part;
        }
        if (filled == 0) revert NothingToFill();
        level.total -= uint128(filled);
        levels[key] = level;
        _debit(msg.sender, makerAsset, bid ? filled * price : filled);
        balances[msg.sender][bid ? 2 * market : 2 * market + 1] += bid ? filled : filled * price;
        volume[market] += filled;
        emit Taken(market, msg.sender, bid, price, filled);
    }

    /// Removes an order and returns what it locked.
    function cancel(uint256 market, bool bid, uint64 price, uint256 index) external {
        bytes32 key = levelKey(market, bid, price);
        Order memory order = orders[key][index];
        if (order.owner != msg.sender) revert NotOwner();
        orders[key][index].amount = 0;
        levels[key].total -= order.amount;
        balances[msg.sender][bid ? 2 * market + 1 : 2 * market] += bid ? uint256(order.amount) * price : order.amount;
        emit Cancelled(market, msg.sender, bid, price, index);
    }

    function _debit(address trader, uint256 asset, uint256 value) private {
        uint256 available = balances[trader][asset];
        if (available < value) revert InsufficientBalance(available, value);
        unchecked {
            balances[trader][asset] = available - value;
        }
    }
}
