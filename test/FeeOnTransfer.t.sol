// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Test} from "forge-std/Test.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {LendingPool} from "../src/LendingPool.sol";
import {InterestRateModel} from "../src/InterestRateModel.sol";
import {MockERC20} from "../src/mocks/MockERC20.sol";
import {MockPriceOracle} from "../src/oracle/MockPriceOracle.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

/// @dev 18-decimal token that burns a 1% fee on every transfer (fee-on-transfer behavior).
contract FeeOnTransferToken is ERC20 {
    uint256 public constant FEE_BPS = 100; // 1%

    constructor() ERC20("Fee USDC", "fUSDC") {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function _update(address from, address to, uint256 value) internal override {
        if (from == address(0) || to == address(0)) {
            super._update(from, to, value); // mint/burn: no fee
            return;
        }
        uint256 fee = (value * FEE_BPS) / 10_000;
        super._update(from, to, value - fee);
        super._update(from, address(0xdead), fee); // burn the fee to a sink
    }
}

/// @notice Verifies the pool's balance-delta accounting credits only tokens actually
///         received, so a fee-on-transfer borrow asset cannot desync internal accounting.
contract FeeOnTransferTest is Test {
    FeeOnTransferToken internal fUsdc;
    MockERC20 internal weth;
    MockPriceOracle internal oracle;
    InterestRateModel internal irm;
    LendingPool internal pool;

    address internal supplier = makeAddr("supplier");

    function setUp() public {
        fUsdc = new FeeOnTransferToken();
        weth = new MockERC20("Mock WETH", "WETH", 18);
        oracle = new MockPriceOracle(2_000e18);
        irm = new InterestRateModel(0, 0.04e18, 0.75e18, 0.8e18);
        pool = new LendingPool(
            LendingPool.Config({
                borrowAsset: IERC20(address(fUsdc)),
                collateralAsset: IERC20(address(weth)),
                rateModel: irm,
                oracle: oracle,
                collateralFactor: 0.75e18,
                liquidationBonus: 1.08e18,
                reserveFactor: 0.1e18,
                reserveRecipient: address(0xBEEF),
                closeFactor: 1e18,
                liquidationFee: 0,
                pauseGuardian: address(0)
            })
        );
        fUsdc.mint(supplier, 1_000_000e18);
    }

    function test_supply_creditsNetOfTransferFee() public {
        vm.startPrank(supplier);
        fUsdc.approve(address(pool), 1_000e18);
        pool.supply(1_000e18);
        vm.stopPrank();

        // 1% fee burned in transit ⇒ pool received 990, and the supplier is credited 990,
        // not the 1000 they sent. Internal accounting matches the real token balance.
        assertEq(pool.cash(), 990e18, "pool holds net amount");
        assertEq(pool.supplyBalance(supplier), 990e18, "supplier credited net amount");
        assertEq(pool.totalSupplyAssets(), 990e18, "total matches");
    }
}
