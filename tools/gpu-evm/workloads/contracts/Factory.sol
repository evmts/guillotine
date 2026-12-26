// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

/// A small child contract with constructor arguments and two storage slots.
contract Vault {
    event Opened(address indexed owner, uint256 amount);

    address public owner; // slot 0
    uint256 public amount; // slot 1

    error NotOwner();

    constructor(address holder, uint256 value) payable {
        owner = holder;
        amount = value;
        emit Opened(holder, value);
    }

    function close() external {
        if (msg.sender != owner) revert NotOwner();
        amount = 0;
        (bool ok,) = owner.call{value: address(this).balance}("");
        require(ok);
    }
}

/// Deploys children with CREATE and CREATE2, and 45-byte ERC-1167 clones. Both opcodes raise
/// the nonce of the factory, so all deployments through one factory depend on each other.
contract Factory {
    event Deployed(address indexed instance, address indexed creator);

    error DeploymentFailed();

    mapping(address => uint256) public deployments; // slot 0

    function deploy(bytes32 salt, uint256 amount) external returns (address instance) {
        instance = address(new Vault{salt: keccak256(abi.encode(msg.sender, salt))}(msg.sender, amount));
        _record(instance, 1);
    }

    function deployMany(uint256 n, uint256 amount) external returns (address instance) {
        for (uint256 i = 0; i < n; ++i) instance = address(new Vault(msg.sender, amount + i));
        _record(instance, n);
    }

    function clone(address implementation, bytes32 salt) external returns (address instance) {
        bytes32 unique = keccak256(abi.encode(msg.sender, salt));
        assembly ("memory-safe") {
            mstore(0x00, or(shr(0xe8, shl(0x60, implementation)), 0x3d602d80600a3d3981f3363d3d373d3d3d363d73000000))
            mstore(0x20, or(shl(0x78, implementation), 0x5af43d82803e903d91602b57fd5bf3))
            instance := create2(0, 0x09, 0x37, unique)
        }
        if (instance == address(0)) revert DeploymentFailed();
        _record(instance, 1);
    }

    function _record(address instance, uint256 n) private {
        deployments[msg.sender] += n;
        emit Deployed(instance, msg.sender);
    }
}
