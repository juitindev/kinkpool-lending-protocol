// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Test} from "forge-std/Test.sol";
import {LendingPool} from "../src/LendingPool.sol";
import {InterestRateModel} from "../src/InterestRateModel.sol";
import {MockERC20} from "../src/mocks/MockERC20.sol";
import {MockPriceOracle} from "../src/oracle/MockPriceOracle.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

/// @notice Covers constructor guards, the mock oracle, and the mock token edge paths.
contract GuardsAndMocksTest is Test {
    uint256 internal constant WAD = 1e18;

    MockERC20 internal usdc;
    MockERC20 internal weth;
    MockPriceOracle internal oracle;
    InterestRateModel internal irm;

    function setUp() public {
        usdc = new MockERC20("Mock USDC", "USDC", 18);
        weth = new MockERC20("Mock WETH", "WETH", 18);
        oracle = new MockPriceOracle(2_000e18);
        irm = new InterestRateModel(0, 0.04e18, 0.75e18, 0.8e18);
    }

    function _deploy(
        address borrowAsset,
        address collateralAsset,
        address rateModel,
        address oracle_,
        uint256 cf,
        uint256 bonus,
        uint256 reserve
    ) internal returns (LendingPool) {
        return new LendingPool(
            LendingPool.Config({
                borrowAsset: IERC20(borrowAsset),
                collateralAsset: IERC20(collateralAsset),
                rateModel: InterestRateModel(rateModel),
                oracle: MockPriceOracle(oracle_),
                collateralFactor: cf,
                liquidationBonus: bonus,
                reserveFactor: reserve,
                reserveRecipient: address(0xBEEF),
                closeFactor: 1e18,
                liquidationFee: 0,
                pauseGuardian: address(0)
            })
        );
    }

    /// @dev Deploy with explicit close factor / liquidation fee (valid base otherwise).
    function _deployLiq(uint256 closeFactor, uint256 liquidationFee)
        internal
        returns (LendingPool)
    {
        return new LendingPool(
            LendingPool.Config({
                borrowAsset: IERC20(address(usdc)),
                collateralAsset: IERC20(address(weth)),
                rateModel: irm,
                oracle: oracle,
                collateralFactor: 0.75e18,
                liquidationBonus: 1.08e18,
                reserveFactor: 0.1e18,
                reserveRecipient: address(0xBEEF),
                closeFactor: closeFactor,
                liquidationFee: liquidationFee,
                pauseGuardian: address(0)
            })
        );
    }

    /* ────────────────────── LendingPool constructor guards ─────────────────── */

    function test_ctor_revertsZeroBorrowAsset() public {
        vm.expectRevert(LendingPool.ZeroAddress.selector);
        _deploy(address(0), address(weth), address(irm), address(oracle), 0.75e18, 1.08e18, 0.1e18);
    }

    function test_ctor_revertsZeroCollateralAsset() public {
        vm.expectRevert(LendingPool.ZeroAddress.selector);
        _deploy(address(usdc), address(0), address(irm), address(oracle), 0.75e18, 1.08e18, 0.1e18);
    }

    function test_ctor_revertsZeroRateModel() public {
        vm.expectRevert(LendingPool.ZeroAddress.selector);
        _deploy(address(usdc), address(weth), address(0), address(oracle), 0.75e18, 1.08e18, 0.1e18);
    }

    function test_ctor_revertsZeroOracle() public {
        vm.expectRevert(LendingPool.ZeroAddress.selector);
        _deploy(address(usdc), address(weth), address(irm), address(0), 0.75e18, 1.08e18, 0.1e18);
    }

    function test_ctor_revertsZeroCollateralFactor() public {
        vm.expectRevert(LendingPool.InvalidCollateralFactor.selector);
        _deploy(address(usdc), address(weth), address(irm), address(oracle), 0, 1.08e18, 0.1e18);
    }

    function test_ctor_revertsCollateralFactorTooHigh() public {
        vm.expectRevert(LendingPool.InvalidCollateralFactor.selector);
        _deploy(address(usdc), address(weth), address(irm), address(oracle), WAD, 1.08e18, 0.1e18);
    }

    function test_ctor_revertsLiquidationBonusBelowOne() public {
        vm.expectRevert(LendingPool.InvalidLiquidationBonus.selector);
        _deploy(
            address(usdc), address(weth), address(irm), address(oracle), 0.75e18, WAD - 1, 0.1e18
        );
    }

    function test_ctor_revertsReserveFactorTooHigh() public {
        vm.expectRevert(LendingPool.InvalidReserveFactor.selector);
        _deploy(address(usdc), address(weth), address(irm), address(oracle), 0.75e18, 1.08e18, WAD);
    }

    function test_ctor_revertsNonStandardDecimals() public {
        MockERC20 sixDec = new MockERC20("Six", "SIX", 6);
        vm.expectRevert(LendingPool.NonStandardDecimals.selector);
        _deploy(
            address(sixDec), address(weth), address(irm), address(oracle), 0.75e18, 1.08e18, 0.1e18
        );
    }

    function test_ctor_revertsZeroCloseFactor() public {
        vm.expectRevert(LendingPool.InvalidCloseFactor.selector);
        _deployLiq(0, 0);
    }

    function test_ctor_revertsCloseFactorAboveOne() public {
        vm.expectRevert(LendingPool.InvalidCloseFactor.selector);
        _deployLiq(WAD + 1, 0);
    }

    function test_ctor_acceptsFullCloseFactor() public {
        LendingPool p = _deployLiq(WAD, 0); // 100% close is valid
        assertEq(p.closeFactor(), WAD);
    }

    function test_ctor_revertsLiquidationFeeTooHigh() public {
        vm.expectRevert(LendingPool.InvalidLiquidationFee.selector);
        _deployLiq(0.5e18, WAD);
    }

    /* ──────────────────────────── MockPriceOracle ─────────────────────────── */

    function test_oracle_constructorRevertsOnZeroPrice() public {
        vm.expectRevert(MockPriceOracle.ZeroPrice.selector);
        new MockPriceOracle(0);
    }

    function test_oracle_getPrice() public view {
        assertEq(oracle.getPrice(), 2_000e18);
    }

    function test_oracle_setPrice() public {
        oracle.setPrice(1_500e18);
        assertEq(oracle.getPrice(), 1_500e18);
    }

    function test_oracle_setPriceRevertsOnZero() public {
        vm.expectRevert(MockPriceOracle.ZeroPrice.selector);
        oracle.setPrice(0);
    }

    function test_oracle_setPriceRevertsForNonOwner() public {
        vm.prank(makeAddr("stranger"));
        vm.expectRevert(MockPriceOracle.NotOwner.selector);
        oracle.setPrice(1_500e18);
    }

    function test_oracle_transferOwnership() public {
        address newOwner = makeAddr("newOwner");
        oracle.transferOwnership(newOwner);
        assertEq(oracle.owner(), newOwner);
        // Old owner can no longer set the price.
        vm.expectRevert(MockPriceOracle.NotOwner.selector);
        oracle.setPrice(1_000e18);
        // New owner can.
        vm.prank(newOwner);
        oracle.setPrice(1_000e18);
        assertEq(oracle.getPrice(), 1_000e18);
    }

    function test_oracle_transferOwnershipRevertsOnZero() public {
        vm.expectRevert(MockPriceOracle.ZeroAddress.selector);
        oracle.transferOwnership(address(0));
    }

    function test_oracle_transferOwnershipRevertsForNonOwner() public {
        vm.prank(makeAddr("stranger"));
        vm.expectRevert(MockPriceOracle.NotOwner.selector);
        oracle.transferOwnership(makeAddr("x"));
    }

    /* ─────────────────────────────── MockERC20 ────────────────────────────── */

    function test_token_mintAndBurn() public {
        address u = makeAddr("u");
        usdc.mint(u, 100e18);
        assertEq(usdc.balanceOf(u), 100e18);
        usdc.burn(u, 40e18);
        assertEq(usdc.balanceOf(u), 60e18);
    }

    function test_token_decimals() public view {
        assertEq(usdc.decimals(), 18);
        assertEq(MockERC20(address(weth)).decimals(), 18);
    }
}
