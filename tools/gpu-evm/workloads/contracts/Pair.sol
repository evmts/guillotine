// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

interface IPoolToken {
    function balanceOf(address account) external view returns (uint256);
}

interface IFeeSource {
    function feeTo() external view returns (address);
}

interface ISwapReceiver {
    function uniswapV2Call(address sender, uint256 amount0, uint256 amount1, bytes calldata data) external;
}

/// Constant-product pool with the interface, the slot numbers and the storage traffic of a
/// Uniswap V2 pair: 112-bit reserves packed with a timestamp, price accumulators, a reentrancy
/// lock, a protocol fee that takes square roots, and Swap, Sync, Mint and Burn events.
contract Pair {
    event Transfer(address indexed from, address indexed to, uint256 value);
    event Approval(address indexed owner, address indexed spender, uint256 value);
    event Mint(address indexed sender, uint256 amount0, uint256 amount1);
    event Burn(address indexed sender, uint256 amount0, uint256 amount1, address indexed to);
    event Swap(
        address indexed sender,
        uint256 amount0In,
        uint256 amount1In,
        uint256 amount0Out,
        uint256 amount1Out,
        address indexed to
    );
    event Sync(uint112 reserve0, uint112 reserve1);

    error Locked();
    error Forbidden();
    error InsufficientLiquidity();
    error InsufficientInput();
    error InsufficientOutput();
    error InvalidReceiver();
    error InvariantBroken();
    error ReserveOverflow();
    error TransferFailed();

    uint256 public constant MINIMUM_LIQUIDITY = 1000;

    uint256 public totalSupply; // slot 0
    mapping(address => uint256) public balanceOf; // slot 1
    mapping(address => mapping(address => uint256)) public allowance; // slot 2
    bytes32 private _reserved; // slot 3
    mapping(address => uint256) public nonces; // slot 4
    address public factory; // slot 5
    address public token0; // slot 6
    address public token1; // slot 7
    uint112 private _reserve0; // slot 8, offset 0
    uint112 private _reserve1; // slot 8, offset 14
    uint32 private _timestamp; // slot 8, offset 28
    uint256 public price0CumulativeLast; // slot 9
    uint256 public price1CumulativeLast; // slot 10
    uint256 public kLast; // slot 11
    uint256 private _unlocked = 1; // slot 12

    modifier lock() {
        if (_unlocked != 1) revert Locked();
        _unlocked = 0;
        _;
        _unlocked = 1;
    }

    constructor() {
        factory = msg.sender;
    }

    function initialize(address a, address b) external {
        if (msg.sender != factory) revert Forbidden();
        token0 = a;
        token1 = b;
    }

    function getReserves() public view returns (uint112 reserve0, uint112 reserve1, uint32 timestamp) {
        reserve0 = _reserve0;
        reserve1 = _reserve1;
        timestamp = _timestamp;
    }

    function transfer(address to, uint256 value) external returns (bool) {
        _move(msg.sender, to, value);
        return true;
    }

    function approve(address spender, uint256 value) external returns (bool) {
        allowance[msg.sender][spender] = value;
        emit Approval(msg.sender, spender, value);
        return true;
    }

    function transferFrom(address from, address to, uint256 value) external returns (bool) {
        uint256 allowed = allowance[from][msg.sender];
        if (allowed != type(uint256).max) allowance[from][msg.sender] = allowed - value;
        _move(from, to, value);
        return true;
    }

    /// Issues liquidity for the tokens sent to the pool since the last update.
    function mint(address to) external lock returns (uint256 liquidity) {
        (uint112 r0, uint112 r1,) = getReserves();
        uint256 balance0 = IPoolToken(token0).balanceOf(address(this));
        uint256 balance1 = IPoolToken(token1).balanceOf(address(this));
        uint256 amount0 = balance0 - r0;
        uint256 amount1 = balance1 - r1;
        bool feeOn = _mintFee(r0, r1);
        uint256 supply = totalSupply;
        if (supply == 0) {
            liquidity = _sqrt(amount0 * amount1) - MINIMUM_LIQUIDITY;
            _issue(address(0), MINIMUM_LIQUIDITY);
        } else {
            uint256 share0 = amount0 * supply / r0;
            uint256 share1 = amount1 * supply / r1;
            liquidity = share0 < share1 ? share0 : share1;
        }
        if (liquidity == 0) revert InsufficientLiquidity();
        _issue(to, liquidity);
        _update(balance0, balance1, r0, r1);
        if (feeOn) kLast = uint256(_reserve0) * _reserve1;
        emit Mint(msg.sender, amount0, amount1);
    }

    /// Redeems the liquidity tokens that the pool holds.
    function burn(address to) external lock returns (uint256 amount0, uint256 amount1) {
        (uint112 r0, uint112 r1,) = getReserves();
        address a = token0;
        address b = token1;
        uint256 balance0 = IPoolToken(a).balanceOf(address(this));
        uint256 balance1 = IPoolToken(b).balanceOf(address(this));
        uint256 liquidity = balanceOf[address(this)];
        bool feeOn = _mintFee(r0, r1);
        uint256 supply = totalSupply;
        amount0 = liquidity * balance0 / supply;
        amount1 = liquidity * balance1 / supply;
        if (amount0 == 0 || amount1 == 0) revert InsufficientLiquidity();
        balanceOf[address(this)] -= liquidity;
        totalSupply = supply - liquidity;
        emit Transfer(address(this), address(0), liquidity);
        _send(a, to, amount0);
        _send(b, to, amount1);
        balance0 = IPoolToken(a).balanceOf(address(this));
        balance1 = IPoolToken(b).balanceOf(address(this));
        _update(balance0, balance1, r0, r1);
        if (feeOn) kLast = uint256(_reserve0) * _reserve1;
        emit Burn(msg.sender, amount0, amount1, to);
    }

    /// Pays out first and checks the invariant with the 0.3 % fee afterwards.
    function swap(uint256 amount0Out, uint256 amount1Out, address to, bytes calldata data) external lock {
        if (amount0Out == 0 && amount1Out == 0) revert InsufficientOutput();
        (uint112 r0, uint112 r1,) = getReserves();
        if (amount0Out >= r0 || amount1Out >= r1) revert InsufficientLiquidity();
        (uint256 balance0, uint256 balance1) = _pay(amount0Out, amount1Out, to, data);
        uint256 amount0In = balance0 > r0 - amount0Out ? balance0 - (r0 - amount0Out) : 0;
        uint256 amount1In = balance1 > r1 - amount1Out ? balance1 - (r1 - amount1Out) : 0;
        if (amount0In == 0 && amount1In == 0) revert InsufficientInput();
        {
            uint256 adjusted0 = balance0 * 1000 - amount0In * 3;
            uint256 adjusted1 = balance1 * 1000 - amount1In * 3;
            if (adjusted0 * adjusted1 < uint256(r0) * r1 * 1000 ** 2) revert InvariantBroken();
        }
        _update(balance0, balance1, r0, r1);
        emit Swap(msg.sender, amount0In, amount1In, amount0Out, amount1Out, to);
    }

    /// Makes the reserves match the balances.
    function sync() external lock {
        _update(
            IPoolToken(token0).balanceOf(address(this)),
            IPoolToken(token1).balanceOf(address(this)),
            _reserve0,
            _reserve1
        );
    }

    function _pay(uint256 amount0Out, uint256 amount1Out, address to, bytes calldata data)
        private
        returns (uint256 balance0, uint256 balance1)
    {
        address a = token0;
        address b = token1;
        if (to == a || to == b) revert InvalidReceiver();
        if (amount0Out > 0) _send(a, to, amount0Out);
        if (amount1Out > 0) _send(b, to, amount1Out);
        if (data.length > 0) ISwapReceiver(to).uniswapV2Call(msg.sender, amount0Out, amount1Out, data);
        balance0 = IPoolToken(a).balanceOf(address(this));
        balance1 = IPoolToken(b).balanceOf(address(this));
    }

    function _send(address token, address to, uint256 value) private {
        (bool ok, bytes memory data) = token.call(abi.encodeWithSelector(0xa9059cbb, to, value));
        if (!ok || (data.length != 0 && !abi.decode(data, (bool)))) revert TransferFailed();
    }

    function _update(uint256 balance0, uint256 balance1, uint112 r0, uint112 r1) private {
        if (balance0 > type(uint112).max || balance1 > type(uint112).max) revert ReserveOverflow();
        uint32 time = uint32(block.timestamp);
        unchecked {
            uint32 elapsed = time - _timestamp;
            if (elapsed > 0 && r0 != 0 && r1 != 0) {
                price0CumulativeLast += (uint256(r1) << 112) / r0 * elapsed;
                price1CumulativeLast += (uint256(r0) << 112) / r1 * elapsed;
            }
        }
        _reserve0 = uint112(balance0);
        _reserve1 = uint112(balance1);
        _timestamp = time;
        emit Sync(uint112(balance0), uint112(balance1));
    }

    /// One sixth of the growth of sqrt(k) since the last liquidity event goes to `feeTo`.
    function _mintFee(uint112 r0, uint112 r1) private returns (bool feeOn) {
        address feeTo = IFeeSource(factory).feeTo();
        feeOn = feeTo != address(0);
        uint256 last = kLast;
        if (!feeOn) {
            if (last != 0) kLast = 0;
            return false;
        }
        if (last == 0) return true;
        uint256 root = _sqrt(uint256(r0) * r1);
        uint256 rootLast = _sqrt(last);
        if (root > rootLast) {
            uint256 liquidity = totalSupply * (root - rootLast) / (root * 5 + rootLast);
            if (liquidity > 0) _issue(feeTo, liquidity);
        }
    }

    function _issue(address to, uint256 value) private {
        totalSupply += value;
        balanceOf[to] += value;
        emit Transfer(address(0), to, value);
    }

    function _move(address from, address to, uint256 value) private {
        balanceOf[from] -= value;
        balanceOf[to] += value;
        emit Transfer(from, to, value);
    }

    /// Heron's method from above, as the original pool computes it.
    function _sqrt(uint256 y) private pure returns (uint256 z) {
        if (y > 3) {
            z = y;
            uint256 x = y / 2 + 1;
            while (x < z) {
                z = x;
                x = (y / x + x) / 2;
            }
        } else if (y != 0) {
            z = 1;
        }
    }
}
