// SPDX-License-Identifier: MIT
pragma solidity >=0.8.28;

// Original test contracts. They reproduce the state access shapes of common
// DeFi code (proxies, mappings, registries, per-item loops), not any product.

contract Proxy {
    // keccak256("eip1967.proxy.implementation") - 1
    bytes32 private constant SLOT = 0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;

    constructor(address target) {
        assembly { sstore(SLOT, target) }
    }

    fallback() external payable {
        assembly {
            calldatacopy(0, 0, calldatasize())
            let ok := delegatecall(gas(), sload(SLOT), 0, calldatasize(), 0, 0)
            returndatacopy(0, 0, returndatasize())
            switch ok
            case 0 { revert(0, returndatasize()) }
            default { return(0, returndatasize()) }
        }
    }
}

contract Token {
    bool public paused;
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;
    mapping(address => bool) public blocked;
    event Transfer(address indexed from, address indexed to, uint256 value);

    function mint(address to, uint256 value) external { balanceOf[to] += value; }
    function approve(address spender, uint256 value) external { allowance[msg.sender][spender] = value; }
    function transfer(address to, uint256 value) external returns (bool) {
        _move(msg.sender, to, value);
        return true;
    }
    function transferFrom(address from, address to, uint256 value) external returns (bool) {
        allowance[from][msg.sender] -= value;
        _move(from, to, value);
        return true;
    }
    function _move(address from, address to, uint256 value) private {
        require(!paused && !blocked[from] && !blocked[to], "transfer not allowed");
        balanceOf[from] -= value;
        balanceOf[to] += value;
        emit Transfer(from, to, value);
    }
}

contract Registry {
    uint256 public feeBps = 30;
    mapping(address => mapping(address => address)) public pool;
    function set(address a, address b, address p) external {
        pool[a][b] = p;
        pool[b][a] = p;
    }
}

contract Pool {
    Registry public registry;
    address public token0;
    address public token1;
    uint128 public reserve0;
    uint128 public reserve1;

    function init(Registry r, address a, address b, uint128 ra, uint128 rb) external {
        require(address(registry) == address(0));
        (registry, token0, token1, reserve0, reserve1) = (r, a, b, ra, rb);
    }
    function swap(address input, uint256 amount, address to) external returns (uint256 out) {
        bool forward = input == token0;
        (uint256 x, uint256 y) = forward ? (reserve0, reserve1) : (reserve1, reserve0);
        uint256 net = amount * (10_000 - registry.feeBps());
        out = (net * y) / (x * 10_000 + net);
        (x, y) = (x + amount, y - out);
        require(Token(input).balanceOf(address(this)) >= x, "input not paid");
        (reserve0, reserve1) = forward ? (uint128(x), uint128(y)) : (uint128(y), uint128(x));
        Token(forward ? token1 : token0).transfer(to, out);
    }
}

contract Router {
    Registry public registry;
    constructor(Registry r) { registry = r; }

    function swap(address[] calldata path, uint256 amount, uint256 min) external returns (uint256) {
        address pool = registry.pool(path[0], path[1]);
        Token(path[0]).transferFrom(msg.sender, pool, amount);
        for (uint256 i = 0; i + 1 < path.length; i++) {
            address next = i + 2 < path.length ? registry.pool(path[i + 1], path[i + 2]) : msg.sender;
            amount = Pool(pool).swap(path[i], amount, next);
            pool = next;
        }
        require(amount >= min, "output below minimum");
        return amount;
    }
}

contract Feed {
    uint256 public round;
    mapping(uint256 => uint256) public answer;
    function push(uint256 value) external { answer[++round] = value; }
}

contract Market {
    struct Asset { address feed; uint96 factor; }
    mapping(address => Asset) public assets;
    mapping(address => address[]) private entered;
    mapping(address => mapping(address => uint256)) public deposit;
    mapping(address => uint256) public debt;

    function list(address token, address feed, uint96 factor) external { assets[token] = Asset(feed, factor); }
    function open(address user, address[] calldata tokens, uint256 amount, uint256 owed) external {
        entered[user] = tokens;
        for (uint256 i = 0; i < tokens.length; i++) deposit[user][tokens[i]] = amount;
        debt[user] = owed;
    }
    function health(address user) external view returns (uint256 total, uint256 owed) {
        address[] storage list_ = entered[user];
        for (uint256 i = 0; i < list_.length; i++) {
            Asset memory a = assets[list_[i]];
            total += deposit[user][list_[i]] * Feed(a.feed).answer(Feed(a.feed).round()) * a.factor / 1e4;
        }
        owed = debt[user];
        require(total >= owed, "undercollateralized");
    }
}

/// Adverse shapes.
contract Adverse {
    mapping(uint256 => uint256) public next;
    uint256 public limit;

    function link(uint256 n) external {
        for (uint256 i = 0; i < n; i++) next[i] = i + 1;
        limit = 7;
    }
    /// Every key is the previous value: no guess can run ahead.
    function chase(uint256 n) external view returns (uint256 at) {
        for (uint256 i = 0; i < n; i++) at = next[at];
    }
    /// Reads inside a call that reverts; the caller continues.
    function swallow() external view returns (uint256) {
        try this.readThenRevert() { return 0; } catch (bytes memory data) { return data.length; }
    }
    function readThenRevert() external view {
        if (limit == 7) revert("limit is seven");
        revert();
    }
    /// With limit unknown (zero) this burns all its gas.
    function spin() external view returns (uint256 i) {
        while (limit == 0) i++;
        return limit;
    }
    function ancestor() external view returns (bytes32) { return blockhash(block.number - 1); }
}
