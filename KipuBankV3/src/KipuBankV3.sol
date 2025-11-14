// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "@openzeppelin/contracts/access/AccessControl.sol";
import "@openzeppelin/contracts/security/ReentrancyGuard.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import "@openzeppelin/contracts/token/ERC20/IERC20.sol";

interface IUniswapV2Router02 {
    function WETH() external pure returns (address);

    function getAmountsOut(uint amountIn, address[] calldata path) external view returns (uint[] memory amounts);

    function swapExactTokensForTokensSupportingFeeOnTransferTokens(
        uint amountIn,
        uint amountOutMin,
        address[] calldata path,
        address to,
        uint deadline
    ) external;

    function swapExactETHForTokensSupportingFeeOnTransferTokens(
        uint amountOutMin,
        address[] calldata path,
        address to,
        uint deadline
    ) external payable;

    function swapExactTokensForETHSupportingFeeOnTransferTokens(
        uint amountIn,
        uint amountOutMin,
        address[] calldata path,
        address to,
        uint deadline
    ) external;
}

/* -------------------------------------------------------------------------- */
/*                          Custom Errors                                     */
/* -------------------------------------------------------------------------- */
error NotAdmin();
error DepositExceedsBankCap(uint256 attemptedNewTVL, uint256 bankCap);
error InsufficientBalance(uint256 available, uint256 requested);
error WithdrawalExceedsThreshold(uint256 requested, uint256 threshold);
error NoSwapPath();
error SwapFailed();
error ZeroAmount();
error InvalidAddress();

contract KipuBankV3 is AccessControl, ReentrancyGuard {
    using SafeERC20 for IERC20;

    // Roles
    bytes32 public constant BANK_ADMIN_ROLE = keccak256("BANK_ADMIN_ROLE");

    // Balances & stats (in USDC smallest units)
    mapping(address => uint256) public usdcBalances;

    struct Stats {
        uint256 totalDeposits;           // deposit operations count
        uint256 totalWithdrawals;        // withdrawal operations count
        uint256 totalValueLockedUSDC;    // TVL in USDC smallest units
    }
    Stats public stats;

    // Config params (immutable after deployment)
    IUniswapV2Router02 public immutable router;
    IERC20 public immutable usdc;
    address public immutable weth;
    uint8 public immutable usdcDecimals;

    uint256 public immutable bankCapUSDC;
    uint256 public immutable maxWithdrawalThresholdUSDC;
    uint16 public maxSlippageBP;

    // Events
    event DepositUSDC(address indexed user, uint256 amountUSDC);
    event DepositConverted(address indexed user, address indexed tokenIn, uint256 amountIn, uint256 amountUSDC);
    event WithdrawUSDC(address indexed user, uint256 amountUSDC);
    event WithdrawETH(address indexed user, uint256 amountETHWei);
    event SwapExecuted(address indexed tokenIn, address[] path, uint256 amountIn, uint256 amountOut);
    event MaxSlippageUpdated(uint16 newBP);
    event SurplusWithdrawn(address indexed to, uint256 amountUSDC);

    constructor(
        address _router,
        address _usdc,
        address _weth,
        uint256 _bankCapUSDC,
        uint256 _maxWithdrawalThresholdUSDC,
        uint16 _maxSlippageBP,
        uint8 _usdcDecimals
    ) {
        if (_router == address(0) || _usdc == address(0) || _weth == address(0)) revert InvalidAddress();

        router = IUniswapV2Router02(_router);
        usdc = IERC20(_usdc);
        weth = _weth;
        bankCapUSDC = _bankCapUSDC;
        maxWithdrawalThresholdUSDC = _maxWithdrawalThresholdUSDC;
        maxSlippageBP = _maxSlippageBP;
        usdcDecimals = _usdcDecimals;

        _grantRole(DEFAULT_ADMIN_ROLE, msg.sender);
        _grantRole(BANK_ADMIN_ROLE, msg.sender);
    }

    // Deposit ETH -> swap to USDC -> credit user
    function depositETH(uint256 deadline) external payable nonReentrant {
        uint256 amountIn = msg.value;
        if (amountIn == 0) revert ZeroAmount();

        address[] memory path = new address[](2);
        path[0] = weth;
        path[1] = address(usdc);

        uint256 estimatedOut = _tryGetAmountsOutETH(amountIn, path);
        if (estimatedOut == 0) revert NoSwapPath();

        uint256 minAmountOut = _withSlippageDown(estimatedOut, maxSlippageBP);

        uint256 projectedTVL = stats.totalValueLockedUSDC + minAmountOut;
        if (projectedTVL > bankCapUSDC) revert DepositExceedsBankCap(projectedTVL, bankCapUSDC);

        uint256 balanceBefore = usdc.balanceOf(address(this));
        router.swapExactETHForTokensSupportingFeeOnTransferTokens{value: amountIn}(
            minAmountOut,
            path,
            address(this),
            deadline
        );
        uint256 balanceAfter = usdc.balanceOf(address(this));
        uint256 received = balanceAfter - balanceBefore;
        if (received == 0) revert SwapFailed();

        usdcBalances[msg.sender] += received;
        unchecked {
            stats.totalDeposits += 1;
            stats.totalValueLockedUSDC += received;
        }

        emit DepositConverted(msg.sender, address(0), amountIn, received);
        emit SwapExecuted(address(0), path, amountIn, received);
    }

    // Deposit ERC20 token
    function depositToken(address tokenIn, uint256 amountIn, uint256 deadline) external nonReentrant {
        if (amountIn == 0) revert ZeroAmount();
        if (tokenIn == address(0)) revert InvalidAddress();

        IERC20(tokenIn).safeTransferFrom(msg.sender, address(this), amountIn);

        if (tokenIn == address(usdc)) {
            uint256 newTVLDirect = stats.totalValueLockedUSDC + amountIn;
            if (newTVLDirect > bankCapUSDC) revert DepositExceedsBankCap(newTVLDirect, bankCapUSDC);

            usdcBalances[msg.sender] += amountIn;
            unchecked { stats.totalDeposits += 1; stats.totalValueLockedUSDC += amountIn; }

            emit DepositUSDC(msg.sender, amountIn);
            return;
        }

        address[] memory pathDirect = new address[](2);
        pathDirect[0] = tokenIn;
        pathDirect[1] = address(usdc);

        address[] memory pathViaWETH = new address[](3);
        pathViaWETH[0] = tokenIn;
        pathViaWETH[1] = weth;
        pathViaWETH[2] = address(usdc);

        (uint256 estimatedOut, address[] memory pathUsed) = _findBestPath(amountIn, pathDirect, pathViaWETH);
        if (estimatedOut == 0) revert NoSwapPath();

        uint256 minAmountOut = _withSlippageDown(estimatedOut, maxSlippageBP);

        uint256 projectedTVL = stats.totalValueLockedUSDC + minAmountOut;
        if (projectedTVL > bankCapUSDC) revert DepositExceedsBankCap(projectedTVL, bankCapUSDC);

        IERC20(tokenIn).approve(address(router), 0);
        IERC20(tokenIn).approve(address(router), amountIn);

        uint256 balanceBefore = usdc.balanceOf(address(this));
        router.swapExactTokensForTokensSupportingFeeOnTransferTokens(
            amountIn,
            minAmountOut,
            pathUsed,
            address(this),
            deadline
        );
        uint256 balanceAfter = usdc.balanceOf(address(this));
        uint256 received = balanceAfter - balanceBefore;

        IERC20(tokenIn).approve(address(router), 0);

        if (received == 0) revert SwapFailed();

        usdcBalances[msg.sender] += received;
        unchecked { stats.totalDeposits += 1; stats.totalValueLockedUSDC += received; }

        emit DepositConverted(msg.sender, tokenIn, amountIn, received);
        emit SwapExecuted(tokenIn, pathUsed, amountIn, received);
    }

    function withdrawUSDC(uint256 amountUSDC) external nonReentrant {
        if (amountUSDC == 0) revert ZeroAmount();
        uint256 bal = usdcBalances[msg.sender];
        if (bal < amountUSDC) revert InsufficientBalance(bal, amountUSDC);
        if (amountUSDC > maxWithdrawalThresholdUSDC) revert WithdrawalExceedsThreshold(amountUSDC, maxWithdrawalThresholdUSDC);

        usdcBalances[msg.sender] = bal - amountUSDC;
        unchecked { stats.totalWithdrawals += 1; stats.totalValueLockedUSDC -= amountUSDC; }

        usdc.safeTransfer(msg.sender, amountUSDC);

        emit WithdrawUSDC(msg.sender, amountUSDC);
    }

    function withdrawAsETH(uint256 amountUSDC, uint256 deadline) external nonReentrant {
        if (amountUSDC == 0) revert ZeroAmount();
        uint256 bal = usdcBalances[msg.sender];
        if (bal < amountUSDC) revert InsufficientBalance(bal, amountUSDC);
        if (amountUSDC > maxWithdrawalThresholdUSDC) revert WithdrawalExceedsThreshold(amountUSDC, maxWithdrawalThresholdUSDC);

        address[] memory path = new address[](2);
        path[0] = address(usdc);
        path[1] = weth;

        uint256 estimatedOut;
        try router.getAmountsOut(amountUSDC, path) returns (uint[] memory amounts) {
            estimatedOut = amounts[amounts.length - 1];
        } catch {
            revert NoSwapPath();
        }
        if (estimatedOut == 0) revert NoSwapPath();

        uint256 minAmountOut = _withSlippageDown(estimatedOut, maxSlippageBP);

        usdcBalances[msg.sender] = bal - amountUSDC;
        unchecked { stats.totalWithdrawals += 1; stats.totalValueLockedUSDC -= amountUSDC; }

        usdc.approve(address(router), 0);
        usdc.approve(address(router), amountUSDC);

        router.swapExactTokensForETHSupportingFeeOnTransferTokens(
            amountUSDC,
            minAmountOut,
            path,
            msg.sender,
            deadline
        );

        usdc.approve(address(router), 0);

        emit WithdrawETH(msg.sender, minAmountOut);
    }

    function updateMaxSlippageBP(uint16 newBP) external onlyRole(BANK_ADMIN_ROLE) {
        maxSlippageBP = newBP;
        emit MaxSlippageUpdated(newBP);
    }

    function withdrawSurplusTo(address to, uint256 amountUSDC) external onlyRole(BANK_ADMIN_ROLE) nonReentrant {
        if (to == address(0)) revert InvalidAddress();

        uint256 contractUSDC = usdc.balanceOf(address(this));
        uint256 assigned = stats.totalValueLockedUSDC;

        if (contractUSDC <= assigned) revert InsufficientBalance(0, amountUSDC);

        uint256 surplus = contractUSDC - assigned;
        require(amountUSDC <= surplus, "amount > surplus");

        usdc.safeTransfer(to, amountUSDC);
        emit SurplusWithdrawn(to, amountUSDC);
    }

    function _tryGetAmountsOutETH(uint256 amountIn, address[] memory path) internal view returns (uint256) {
        uint256 amountOut = 0;
        try router.getAmountsOut(amountIn, path) returns (uint[] memory amounts) {
            amountOut = amounts[amounts.length - 1];
        } catch {
            amountOut = 0;
        }
        return amountOut;
    }

    // Parche: quitar parámetro tokenIn
    function _findBestPath(
        uint256 amountIn,
        address[] memory pathDirect,
        address[] memory pathViaWETH
    ) internal view returns (uint256 estimatedOut, address[] memory pathUsed) {
        estimatedOut = 0;
        pathUsed = pathDirect;
        try router.getAmountsOut(amountIn, pathDirect) returns (uint[] memory amounts) {
            estimatedOut = amounts[amounts.length - 1];
            pathUsed = pathDirect;
            return (estimatedOut, pathUsed);
        } catch { }
        try router.getAmountsOut(amountIn, pathViaWETH) returns (uint[] memory amounts2) {
            estimatedOut = amounts2[amounts2.length - 1];
            pathUsed = pathViaWETH;
            return (estimatedOut, pathUsed);
        } catch { }
        return (0, pathDirect);
    }

    function _withSlippageDown(uint256 amount, uint16 bp) internal pure returns (uint256) {
        return (amount * (uint256(10000) - uint256(bp))) / 10000;
    }

    function contractUSDCBalance() external view returns (uint256) {
        return usdc.balanceOf(address(this));
    }

    function getLimits() external view returns (uint256 _bankCap, uint256 _maxWithdrawalThreshold) {
        return (bankCapUSDC, maxWithdrawalThresholdUSDC);
    }

    receive() external payable { }
}