// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import "@openzeppelin/contracts/access/Ownable.sol";
import "@openzeppelin/contracts/token/ERC20/IERC20.sol";

/**
 * @title CoffeeChange
 * @notice Accepts ETH deposits and manages investments in Aave V3
 * @dev Roundup calculations done off-chain, contract only tracks funds
 */
contract CoffeeChange is ReentrancyGuard, Ownable {
    
    // Investment threshold in USD (18 decimals)
    uint256 public investmentThresholdUSD = 1e18; // $1.00
    
    // User balances
    struct UserBalance {
        uint256 depositedETH;        // Total ETH deposited by user
        uint256 investedETH;         // ETH currently in Aave
        uint256 pendingETH;          // ETH not yet invested
        uint256 aTokenBalance;       // aEthWETH balance (from Aave)
        bool autoInvestEnabled;      // Auto-invest to Aave when threshold reached
        uint256 lastDepositTime;     // Timestamp of last deposit
    }
    
    mapping(address => UserBalance) public userBalances;
    
    // Contract stats
    uint256 public totalETHDeposited;
    uint256 public totalETHInvested;
    uint256 public totalUsers;
    
    // Events
    event ETHDeposited(address indexed user, uint256 amount, uint256 timestamp);
    event ETHInvested(address indexed user, uint256 amount, uint256 aTokensReceived);
    event ETHWithdrawn(address indexed user, uint256 amount, uint256 timestamp);
    event AutoInvestToggled(address indexed user, bool enabled);
    event ThresholdUpdated(uint256 newThreshold);
    
    constructor() Ownable(msg.sender) {
        // Kiss the Chronicle oracle to get whitelisted
        ISelfKisser selfKisser = ISelfKisser(0x70E58b7A1c884fFFE7dbce5249337603a28b8422);
        selfKisser.selfKiss(address(CHRONICLE_ETH_USD));
    }
    
    /**
     * @notice Deposit ETH to vault (user sends ETH equivalent to their USD roundups)
     */
    function depositETH() external payable nonReentrant {
        require(msg.value > 0, "Must deposit ETH");
        
        UserBalance storage balance = userBalances[msg.sender];
        
        // First deposit - initialize user
        if (balance.depositedETH == 0) {
            totalUsers++;
            balance.autoInvestEnabled = true; // Enable auto-invest by default
        }
        
        balance.depositedETH += msg.value;
        balance.pendingETH += msg.value;
        balance.lastDepositTime = block.timestamp;
        
        totalETHDeposited += msg.value;
        
        emit ETHDeposited(msg.sender, msg.value, block.timestamp);
        
        // Check if should auto-invest
        if (balance.autoInvestEnabled && _canInvest(msg.sender)) {
            _investToAave(msg.sender);
        }
    }
    
    /**
     * @notice Check if user's pending ETH meets investment threshold
     */
    function _canInvest(address user) internal view returns (bool) {
        UserBalance memory balance = userBalances[user];
        if (balance.pendingETH == 0) return false;
        
        // Get ETH/USD price from Chronicle Oracle
        (uint256 ethPriceUSD, ) = CHRONICLE_ETH_USD.readWithAge();
        
        // Calculate USD value of pending ETH
        // ethPriceUSD is in 18 decimals, pendingETH is in 18 decimals
        uint256 pendingValueUSD = (balance.pendingETH * ethPriceUSD) / 1e18;
        
        return pendingValueUSD >= investmentThresholdUSD;
    }
    
    /**
     * @notice Invest pending ETH to Aave V3
     */
    function _investToAave(address user) internal {
        UserBalance storage balance = userBalances[user];
        uint256 amountToInvest = balance.pendingETH;
        
        require(amountToInvest > 0, "No pending ETH");
        
        // Update balances before external call
        balance.pendingETH = 0;
        balance.investedETH += amountToInvest;
        totalETHInvested += amountToInvest;
        
        // Deposit ETH to Aave
        // Aave V3 accepts native ETH through the Pool contract
        AAVE_POOL.supply{value: amountToInvest}(
            address(0), // Native ETH
            amountToInvest,
            user, // aTokens sent to user
            0 // referral code
        );
        
        // Note: aTokens are minted directly to the user's address
        // We track this in aTokenBalance for display purposes
        balance.aTokenBalance += amountToInvest; // 1:1 initially
        
        emit ETHInvested(user, amountToInvest, amountToInvest);
    }
    
    /**
     * @notice Manually invest to Aave (if auto-invest disabled)
     */
    function investToAave() external nonReentrant {
        require(_canInvest(msg.sender), "Below investment threshold");
        _investToAave(msg.sender);
    }
    
    /**
     * @notice Withdraw ETH from Aave back to user
     * @param amount Amount of ETH to withdraw (0 = withdraw all)
     */
    function withdrawFromAave(uint256 amount) external nonReentrant {
        UserBalance storage balance = userBalances[msg.sender];
        require(balance.investedETH > 0, "No invested ETH");
        
        uint256 withdrawAmount = amount == 0 ? balance.investedETH : amount;
        require(withdrawAmount <= balance.investedETH, "Insufficient balance");
        
        // Update state before external call
        balance.investedETH -= withdrawAmount;
        balance.aTokenBalance -= withdrawAmount;
        totalETHInvested -= withdrawAmount;
        
        // Withdraw from Aave
        // This returns ETH + yield to msg.sender
        AAVE_POOL.withdraw(
            address(0), // Native ETH
            withdrawAmount,
            msg.sender
        );
        
        emit ETHWithdrawn(msg.sender, withdrawAmount, block.timestamp);
    }
    
    /**
     * @notice Toggle auto-invest to Aave
     */
    function setAutoInvest(bool enabled) external {
        userBalances[msg.sender].autoInvestEnabled = enabled;
        emit AutoInvestToggled(msg.sender, enabled);
    }
    
    /**
     * @notice Get ETH/USD price from Chronicle Oracle
     * @return price ETH price in USD (18 decimals)
     * @return age Timestamp of last update
     */
    function getETHPrice() public view returns (uint256 price, uint256 age) {
        return CHRONICLE_ETH_USD.readWithAge();
    }
    
    /**
     * @notice Calculate how much ETH is needed for a USD amount
     * @param usdAmount Amount in USD (18 decimals)
     * @return ethAmount ETH needed (18 decimals)
     */
    function calculateETHForUSD(uint256 usdAmount) public view returns (uint256 ethAmount) {
        (uint256 ethPriceUSD, ) = CHRONICLE_ETH_USD.readWithAge();
        
        // ethAmount = usdAmount / ethPriceUSD
        ethAmount = (usdAmount * 1e18) / ethPriceUSD;
    }
    
    /**
     * @notice Calculate USD value of ETH amount
     * @param ethAmount Amount in ETH (18 decimals)
     * @return usdAmount USD value (18 decimals)
     */
    function calculateUSDForETH(uint256 ethAmount) public view returns (uint256 usdAmount) {
        (uint256 ethPriceUSD, ) = CHRONICLE_ETH_USD.readWithAge();
        
        // usdAmount = ethAmount * ethPriceUSD
        usdAmount = (ethAmount * ethPriceUSD) / 1e18;
    }
    
    /**
     * @notice Get user balance details
     */
    function getUserBalance(address user) external view returns (
        uint256 depositedETH,
        uint256 investedETH,
        uint256 pendingETH,
        uint256 aTokenBalance,
        bool autoInvestEnabled,
        uint256 lastDepositTime,
        bool canInvest,
        uint256 pendingUSDValue
    ) {
        UserBalance memory balance = userBalances[user];
        
        return (
            balance.depositedETH,
            balance.investedETH,
            balance.pendingETH,
            balance.aTokenBalance,
            balance.autoInvestEnabled,
            balance.lastDepositTime,
            _canInvest(user),
            calculateUSDForETH(balance.pendingETH)
        );
    }
    
    /**
     * @notice Get contract stats
     */
    function getContractStats() external view returns (
        uint256 _totalETHDeposited,
        uint256 _totalETHInvested,
        uint256 _totalUsers,
        uint256 contractETHBalance,
        uint256 currentETHPrice
    ) {
        (uint256 ethPrice, ) = getETHPrice();
        
        return (
            totalETHDeposited,
            totalETHInvested,
            totalUsers,
            address(this).balance,
            ethPrice
        );
    }
    
    /**
     * @notice Update investment threshold (owner only)
     * @param newThreshold New threshold in USD (18 decimals)
     */
    function setInvestmentThreshold(uint256 newThreshold) external onlyOwner {
        investmentThresholdUSD = newThreshold;
        emit ThresholdUpdated(newThreshold);
    }
    
    /**
     * @notice Emergency withdraw contract balance (owner only)
     */
    function emergencyWithdraw() external onlyOwner {
        payable(owner()).transfer(address(this).balance);
    }
    
    // Receive function to accept ETH
    receive() external payable {
        // ETH received through deposit or Aave returns
    }
}

// ============================================
// INTERFACES
// ============================================

/**
 * @notice Chronicle Oracle interface
 */
interface IChronicle {
    function read() external view returns (uint256 value);
    function readWithAge() external view returns (uint256 value, uint256 age);
}

/**
 * @notice SelfKisser interface for Chronicle whitelist
 */
interface ISelfKisser {
    function selfKiss(address oracle) external;
}

/**
 * @notice Aave V3 Pool interface
 */
interface IPool {
    function supply(
        address asset,
        uint256 amount,
        address onBehalfOf,
        uint16 referralCode
    ) external payable;
    
    function withdraw(
        address asset,
        uint256 amount,
        address to
    ) external returns (uint256);
}