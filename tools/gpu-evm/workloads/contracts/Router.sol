// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {PAIR_CODE_HASH} from "./PairCodeHash.sol";

interface IPool {
    function getReserves() external view returns (uint112 reserve0, uint112 reserve1, uint32 timestamp);
    function mint(address to) external returns (uint256 liquidity);
    function burn(address to) external returns (uint256 amount0, uint256 amount1);
    function swap(uint256 amount0Out, uint256 amount1Out, address to, bytes calldata data) external;
    function transferFrom(address from, address to, uint256 value) external returns (bool);
}

interface IWeth {
    function deposit() external payable;
    function transfer(address to, uint256 value) external returns (bool);
    function withdraw(uint256 value) external;
}

/// Router with the call pattern of the Uniswap V2 router: CREATE2 pool addresses, quotes from
/// the reserves, transferFrom into the first pool, then one nested `swap` per hop.
contract Router {
    address public constant factory = 0x5C69bEe701ef814a2B6a3EDD4B1652CB9cc5aA6f;
    address public constant WETH = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2;

    error Expired();
    error IdenticalTokens();
    error InvalidPath();
    error InsufficientAmount();
    error InsufficientLiquidity();
    error InsufficientOutput();
    error TransferFailed();

    modifier ensure(uint256 deadline) {
        if (deadline < block.timestamp) revert Expired();
        _;
    }

    receive() external payable {
        assert(msg.sender == WETH);
    }

    function swapExactTokensForTokens(
        uint256 amountIn,
        uint256 amountOutMin,
        address[] calldata path,
        address to,
        uint256 deadline
    ) external ensure(deadline) returns (uint256[] memory amounts) {
        amounts = getAmountsOut(amountIn, path);
        if (amounts[amounts.length - 1] < amountOutMin) revert InsufficientOutput();
        _pull(path[0], msg.sender, pairFor(path[0], path[1]), amounts[0]);
        _swap(amounts, path, to);
    }

    function swapExactETHForTokens(uint256 amountOutMin, address[] calldata path, address to, uint256 deadline)
        external
        payable
        ensure(deadline)
        returns (uint256[] memory amounts)
    {
        if (path[0] != WETH) revert InvalidPath();
        amounts = getAmountsOut(msg.value, path);
        if (amounts[amounts.length - 1] < amountOutMin) revert InsufficientOutput();
        IWeth(WETH).deposit{value: amounts[0]}();
        assert(IWeth(WETH).transfer(pairFor(path[0], path[1]), amounts[0]));
        _swap(amounts, path, to);
    }

    function swapExactTokensForETH(
        uint256 amountIn,
        uint256 amountOutMin,
        address[] calldata path,
        address to,
        uint256 deadline
    ) external ensure(deadline) returns (uint256[] memory amounts) {
        if (path[path.length - 1] != WETH) revert InvalidPath();
        amounts = getAmountsOut(amountIn, path);
        uint256 out = amounts[amounts.length - 1];
        if (out < amountOutMin) revert InsufficientOutput();
        _pull(path[0], msg.sender, pairFor(path[0], path[1]), amounts[0]);
        _swap(amounts, path, address(this));
        IWeth(WETH).withdraw(out);
        (bool ok,) = to.call{value: out}("");
        if (!ok) revert TransferFailed();
    }

    function addLiquidity(
        address tokenA,
        address tokenB,
        uint256 desiredA,
        uint256 desiredB,
        uint256 minA,
        uint256 minB,
        address to,
        uint256 deadline
    ) external ensure(deadline) returns (uint256 amountA, uint256 amountB, uint256 liquidity) {
        (amountA, amountB) = _optimal(tokenA, tokenB, desiredA, desiredB, minA, minB);
        address pair = pairFor(tokenA, tokenB);
        _pull(tokenA, msg.sender, pair, amountA);
        _pull(tokenB, msg.sender, pair, amountB);
        liquidity = IPool(pair).mint(to);
    }

    function removeLiquidity(
        address tokenA,
        address tokenB,
        uint256 liquidity,
        uint256 minA,
        uint256 minB,
        address to,
        uint256 deadline
    ) external ensure(deadline) returns (uint256 amountA, uint256 amountB) {
        address pair = pairFor(tokenA, tokenB);
        IPool(pair).transferFrom(msg.sender, pair, liquidity);
        (uint256 amount0, uint256 amount1) = IPool(pair).burn(to);
        (address token0,) = sortTokens(tokenA, tokenB);
        (amountA, amountB) = tokenA == token0 ? (amount0, amount1) : (amount1, amount0);
        if (amountA < minA || amountB < minB) revert InsufficientAmount();
    }

    function sortTokens(address a, address b) public pure returns (address token0, address token1) {
        if (a == b) revert IdenticalTokens();
        (token0, token1) = a < b ? (a, b) : (b, a);
        if (token0 == address(0)) revert IdenticalTokens();
    }

    function pairFor(address a, address b) public pure returns (address) {
        (address token0, address token1) = sortTokens(a, b);
        bytes32 salt = keccak256(abi.encodePacked(token0, token1));
        return address(uint160(uint256(keccak256(abi.encodePacked(hex"ff", factory, salt, PAIR_CODE_HASH)))));
    }

    function getAmountOut(uint256 amountIn, uint256 reserveIn, uint256 reserveOut) public pure returns (uint256) {
        if (amountIn == 0) revert InsufficientAmount();
        if (reserveIn == 0 || reserveOut == 0) revert InsufficientLiquidity();
        uint256 withFee = amountIn * 997;
        return withFee * reserveOut / (reserveIn * 1000 + withFee);
    }

    function getAmountsOut(uint256 amountIn, address[] calldata path) public view returns (uint256[] memory amounts) {
        if (path.length < 2) revert InvalidPath();
        amounts = new uint256[](path.length);
        amounts[0] = amountIn;
        for (uint256 i = 0; i < path.length - 1; ++i) {
            (uint256 reserveIn, uint256 reserveOut) = _reserves(path[i], path[i + 1]);
            amounts[i + 1] = getAmountOut(amounts[i], reserveIn, reserveOut);
        }
    }

    function _reserves(address a, address b) private view returns (uint256 reserveA, uint256 reserveB) {
        (address token0,) = sortTokens(a, b);
        (uint112 r0, uint112 r1,) = IPool(pairFor(a, b)).getReserves();
        (reserveA, reserveB) = a == token0 ? (r0, r1) : (r1, r0);
    }

    function _optimal(address a, address b, uint256 desiredA, uint256 desiredB, uint256 minA, uint256 minB)
        private
        view
        returns (uint256, uint256)
    {
        (uint256 reserveA, uint256 reserveB) = _reserves(a, b);
        if (reserveA == 0 && reserveB == 0) return (desiredA, desiredB);
        uint256 optimalB = desiredA * reserveB / reserveA;
        if (optimalB <= desiredB) {
            if (optimalB < minB) revert InsufficientAmount();
            return (desiredA, optimalB);
        }
        uint256 optimalA = desiredB * reserveA / reserveB;
        if (optimalA > desiredA || optimalA < minA) revert InsufficientAmount();
        return (optimalA, desiredB);
    }

    function _swap(uint256[] memory amounts, address[] calldata path, address last) private {
        for (uint256 i = 0; i < path.length - 1; ++i) {
            (address input, address output) = (path[i], path[i + 1]);
            (address token0,) = sortTokens(input, output);
            uint256 out = amounts[i + 1];
            (uint256 out0, uint256 out1) = input == token0 ? (uint256(0), out) : (out, uint256(0));
            address to = i < path.length - 2 ? pairFor(output, path[i + 2]) : last;
            IPool(pairFor(input, output)).swap(out0, out1, to, new bytes(0));
        }
    }

    function _pull(address token, address from, address to, uint256 value) private {
        (bool ok, bytes memory data) = token.call(abi.encodeWithSelector(0x23b872dd, from, to, value));
        if (!ok || (data.length != 0 && !abi.decode(data, (bool)))) revert TransferFailed();
    }
}
