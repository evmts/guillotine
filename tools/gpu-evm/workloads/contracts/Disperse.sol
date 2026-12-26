// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

interface IERC20Like {
    function transfer(address to, uint256 value) external returns (bool);
    function transferFrom(address from, address to, uint256 value) external returns (bool);
}

/// Batch payouts, as exchanges and payroll contracts make them: one transaction, many receivers.
contract Disperse {
    error LengthMismatch();
    error PaymentFailed(address to);

    function disperseToken(IERC20Like token, address[] calldata to, uint256[] calldata values) external {
        if (to.length != values.length) revert LengthMismatch();
        uint256 total;
        for (uint256 i = 0; i < values.length; ++i) total += values[i];
        require(token.transferFrom(msg.sender, address(this), total));
        for (uint256 i = 0; i < to.length; ++i) require(token.transfer(to[i], values[i]));
    }

    function disperseEther(address[] calldata to, uint256[] calldata values) external payable {
        if (to.length != values.length) revert LengthMismatch();
        for (uint256 i = 0; i < to.length; ++i) {
            (bool ok,) = to[i].call{value: values[i]}("");
            if (!ok) revert PaymentFailed(to[i]);
        }
        uint256 rest = address(this).balance;
        if (rest > 0) {
            (bool ok,) = msg.sender.call{value: rest}("");
            if (!ok) revert PaymentFailed(msg.sender);
        }
    }
}
