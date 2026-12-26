// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

interface IStakeToken {
    function transfer(address to, uint256 value) external returns (bool);
    function transferFrom(address from, address to, uint256 value) external returns (bool);
}

/// Reward pool after the Synthetix StakingRewards design. Every user action first updates the
/// pool-wide accumulators, so all actions on one pool depend on each other.
contract Staking {
    event Staked(address indexed user, uint256 amount);
    event Withdrawn(address indexed user, uint256 amount);
    event RewardPaid(address indexed user, uint256 reward);

    error Reentrancy();
    error ZeroAmount();
    error TransferFailed();

    uint256 private _status; // slot 0, 1 = idle
    IStakeToken public stakingToken; // slot 1
    IStakeToken public rewardsToken; // slot 2
    uint256 public periodFinish; // slot 3
    uint256 public rewardRate; // slot 4
    uint256 public lastUpdateTime; // slot 5
    uint256 public rewardPerTokenStored; // slot 6
    mapping(address => uint256) public userRewardPerTokenPaid; // slot 7
    mapping(address => uint256) public rewards; // slot 8
    uint256 public totalSupply; // slot 9
    mapping(address => uint256) public balanceOf; // slot 10

    modifier nonReentrant() {
        if (_status == 2) revert Reentrancy();
        _status = 2;
        _;
        _status = 1;
    }

    modifier updateReward(address account) {
        rewardPerTokenStored = rewardPerToken();
        lastUpdateTime = lastTimeRewardApplicable();
        rewards[account] = earned(account);
        userRewardPerTokenPaid[account] = rewardPerTokenStored;
        _;
    }

    function lastTimeRewardApplicable() public view returns (uint256) {
        return block.timestamp < periodFinish ? block.timestamp : periodFinish;
    }

    function rewardPerToken() public view returns (uint256) {
        if (totalSupply == 0) return rewardPerTokenStored;
        return rewardPerTokenStored + (lastTimeRewardApplicable() - lastUpdateTime) * rewardRate * 1e18 / totalSupply;
    }

    function earned(address account) public view returns (uint256) {
        return balanceOf[account] * (rewardPerToken() - userRewardPerTokenPaid[account]) / 1e18 + rewards[account];
    }

    function stake(uint256 amount) external nonReentrant updateReward(msg.sender) {
        if (amount == 0) revert ZeroAmount();
        totalSupply += amount;
        balanceOf[msg.sender] += amount;
        if (!stakingToken.transferFrom(msg.sender, address(this), amount)) revert TransferFailed();
        emit Staked(msg.sender, amount);
    }

    function withdraw(uint256 amount) external nonReentrant updateReward(msg.sender) {
        if (amount == 0) revert ZeroAmount();
        totalSupply -= amount;
        balanceOf[msg.sender] -= amount;
        if (!stakingToken.transfer(msg.sender, amount)) revert TransferFailed();
        emit Withdrawn(msg.sender, amount);
    }

    function getReward() external nonReentrant updateReward(msg.sender) {
        uint256 reward = rewards[msg.sender];
        if (reward == 0) return;
        rewards[msg.sender] = 0;
        if (!rewardsToken.transfer(msg.sender, reward)) revert TransferFailed();
        emit RewardPaid(msg.sender, reward);
    }
}
