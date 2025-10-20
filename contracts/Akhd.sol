// SPDX-License-Identifier: MIT
// Compatible with OpenZeppelin Contracts ^5.4.0
pragma solidity ^0.8.27;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {ERC20Permit} from "@openzeppelin/contracts/token/ERC20/extensions/ERC20Permit.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {ERC20Pausable} from "@openzeppelin/contracts/token/ERC20/extensions/ERC20Pausable.sol";

// PancakeSwap interfaces
interface IPancakeFactory {
    function createPair(
        address tokenA,
        address tokenB
    ) external returns (address pair);
}

interface IPancakeRouter02 {
    function factory() external pure returns (address);

    function WETH() external pure returns (address);
}

contract MyToken is ERC20, ERC20Pausable, Ownable, ERC20Permit {
    // ===== Pancake =====
    address public pancakeV2Pair;
    IPancakeRouter02 public pancakeV2Router;

    // ===== Fees =====
    uint16 public constant MAX_FEE_BPS = 500; // 5.00% max
    uint16 public constant BPS_DENOM = 10_000; // 100.00%
    uint16 public feeBps; // e.g., 100 = 1.00%

    // Splits are relative to the FEE (must sum to 10_000 = 100% of fee)
    uint16 public feeSplitMarketingBps; // e.g., 5000 = 50% of fee
    uint16 public feeSplitLiquidityBps; // e.g., 2500 = 25% of fee
    uint16 public feeSplitStakingBps; // e.g., 2500 = 25% of fee

    address public marketingWallet;
    address public liquidityWallet;
    address public stakingWallet;

    mapping(address => bool) public isFeeExempt;

    // ===== Events =====
    event FeeUpdated(uint16 feeBps);
    event FeeSplitsUpdated(
        uint16 marketingSplitBps,
        uint16 liquiditySplitBps,
        uint16 stakingSplitBps
    );
    event FeeExemptUpdated(address indexed account, bool isExempt);
    event FeeWalletsUpdated(
        address marketing,
        address liquidity,
        address staking
    );

    constructor(
        address initialOwner
    )
        ERC20("AHKD PROPERTIES", "AHKD")
        Ownable(initialOwner)
        ERC20Permit("AHKD PROPERTIES")
    {
        // PancakeSwap V2 router address (BSC mainnet)
        // Mainnet: 0x10ED43C718714eb63d5aA57B78B54704E256024E
        // Testnet: 0xD99D1c33F9fC3444f8101754aBC46c52416550D1
        pancakeV2Router = IPancakeRouter02(
            0x10ED43C718714eb63d5aA57B78B54704E256024E
        );

        // Create the token–WBNB pair
        address factory = pancakeV2Router.factory();
        address wbnb = pancakeV2Router.WETH();
        pancakeV2Pair = IPancakeFactory(factory).createPair(
            address(this),
            wbnb
        );

        // --- Default fee config (example): 1.00% total, split 50/25/25 ---
        _setFeeBps(100); // 1.00%
        _setFeeSplits(5000, 2500, 2500); // 50%, 25%, 25% of the fee

        // --- Default wallets: start as owner; update later via setters ---
        marketingWallet = initialOwner;
        liquidityWallet = initialOwner;
        stakingWallet = initialOwner;
        emit FeeWalletsUpdated(marketingWallet, liquidityWallet, stakingWallet);

        // --- Default exemptions: owner + wallets exempt from fees ---
        _setFeeExempt(initialOwner, true);
        _setFeeExempt(marketingWallet, true);
        _setFeeExempt(liquidityWallet, true);
        _setFeeExempt(stakingWallet, true);

        // Mint initial supply to the initial owner
        _mint(initialOwner, 1_000_000_000 * 10 ** decimals());
    }

    // ===== Owner controls =====
    function setFeeBps(uint16 _feeBps) external onlyOwner {
        _setFeeBps(_feeBps);
    }

    function _setFeeBps(uint16 _feeBps) internal {
        require(_feeBps <= MAX_FEE_BPS, "Fee too high");
        feeBps = _feeBps;
        emit FeeUpdated(_feeBps);
    }

    // Splits must sum to 100% of the fee
    function setFeeSplits(
        uint16 marketingSplitBps,
        uint16 liquiditySplitBps,
        uint16 stakingSplitBps
    ) external onlyOwner {
        _setFeeSplits(marketingSplitBps, liquiditySplitBps, stakingSplitBps);
    }

    function _setFeeSplits(
        uint16 marketingSplitBps,
        uint16 liquiditySplitBps,
        uint16 stakingSplitBps
    ) internal {
        require(
            uint32(marketingSplitBps) + liquiditySplitBps + stakingSplitBps ==
                BPS_DENOM,
            "Splits must sum to 100%"
        );
        feeSplitMarketingBps = marketingSplitBps;
        feeSplitLiquidityBps = liquiditySplitBps;
        feeSplitStakingBps = stakingSplitBps;
        emit FeeSplitsUpdated(
            marketingSplitBps,
            liquiditySplitBps,
            stakingSplitBps
        );
    }

    function setFeeWallets(
        address _marketing,
        address _liquidity,
        address _staking
    ) external onlyOwner {
        require(
            _marketing != address(0) &&
                _liquidity != address(0) &&
                _staking != address(0),
            "Zero wallet"
        );
        marketingWallet = _marketing;
        liquidityWallet = _liquidity;
        stakingWallet = _staking;
        emit FeeWalletsUpdated(_marketing, _liquidity, _staking);
    }

    function setFeeExempt(address account, bool exempt) external onlyOwner {
        _setFeeExempt(account, exempt);
    }

    function _setFeeExempt(address account, bool exempt) internal {
        isFeeExempt[account] = exempt;
        emit FeeExemptUpdated(account, exempt);
    }

    // ===== Pause controls =====
    function pause() public onlyOwner {
        _pause();
    }

    function unpause() public onlyOwner {
        _unpause();
    }

    // ===== Core transfer hook with fee logic (OZ v5 style) =====
    function _update(
        address from,
        address to,
        uint256 value
    ) internal override(ERC20, ERC20Pausable) {
        // No fees on mint or burn
        if (from == address(0) || to == address(0) || feeBps == 0) {
            super._update(from, to, value);
            return;
        }

        // If either side is fee-exempt, skip fee
        if (isFeeExempt[from] || isFeeExempt[to]) {
            super._update(from, to, value);
            return;
        }

        // Compute fee
        uint256 feeAmount = (value * feeBps) / BPS_DENOM;
        if (feeAmount == 0) {
            super._update(from, to, value);
            return;
        }

        uint256 remaining = value - feeAmount;

        // Split the fee according to the configured proportions (sum = 100% of fee)
        uint256 mktAmount = (feeAmount * feeSplitMarketingBps) / BPS_DENOM;
        uint256 liqAmount = (feeAmount * feeSplitLiquidityBps) / BPS_DENOM;
        uint256 stkAmount = feeAmount - mktAmount - liqAmount; // avoid rounding dust

        // Route fees directly from sender to wallets
        if (mktAmount > 0) super._update(from, marketingWallet, mktAmount);
        if (liqAmount > 0) super._update(from, liquidityWallet, liqAmount);
        if (stkAmount > 0) super._update(from, stakingWallet, stkAmount);

        // Deliver the net amount to the recipient
        super._update(from, to, remaining);
    }
}
