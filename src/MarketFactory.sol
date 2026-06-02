// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Ownable2Step, Ownable} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {LendingPool} from "./LendingPool.sol";

/// @title MarketFactory — permissionless deployer + curated registry of isolated markets
/// @author KinkPool
/// @notice Deploys `LendingPool` markets and tracks them on-chain. Each market is fully
///         isolated and immutable: its own assets, oracle, rate model, risk parameters,
///         pause guardian, and treasury. A bad or insolvent market can never affect another
///         (there is no cross-collateral between markets — the documented trade-off is no
///         portfolio cross-margin).
///
/// @dev Trust model, stated plainly:
///      - `createMarket` is PERMISSIONLESS. Anyone may deploy a market with any config;
///        users choose which market to use, so this adds no trust to the system.
///      - The `Ownable2Step` owner controls ONLY the advisory `isCurated` flag. That flag
///        is a pure frontend/endorsement signal: it has ZERO effect on any market's
///        behavior, parameters, or funds. The owner cannot gate creation, alter, pause, or
///        touch any market or any user's funds.
contract MarketFactory is Ownable2Step {
    /// @notice Every market ever created by this factory, in creation order.
    address[] public allMarkets;
    /// @notice True for any pool address this factory deployed.
    mapping(address => bool) public isMarket;
    /// @notice Advisory "protocol-endorsed" flag, owner-controlled. Frontend signal only.
    mapping(address => bool) public isCurated;

    event MarketCreated(
        address indexed pool,
        address indexed borrowAsset,
        address indexed collateralAsset,
        address creator
    );
    event MarketCurated(address indexed pool, bool curated);

    error NotAMarket();

    constructor(address initialOwner) Ownable(initialOwner) {}

    /// @notice Deploy a new isolated, immutable lending market. Permissionless.
    /// @param config The market's full immutable configuration.
    /// @return pool The newly deployed market.
    function createMarket(LendingPool.Config calldata config) external returns (LendingPool pool) {
        pool = new LendingPool(config);

        address poolAddr = address(pool);
        allMarkets.push(poolAddr);
        isMarket[poolAddr] = true;

        emit MarketCreated(
            poolAddr, address(config.borrowAsset), address(config.collateralAsset), msg.sender
        );
    }

    /// @notice Toggle the advisory curation flag for a market (owner only).
    /// @dev Affects only the `isCurated` label — never the market's behavior or funds.
    function setCurated(address pool, bool curated) external onlyOwner {
        if (!isMarket[pool]) revert NotAMarket();
        isCurated[pool] = curated;
        emit MarketCurated(pool, curated);
    }

    /// @notice Number of markets created by this factory.
    function marketsCount() external view returns (uint256) {
        return allMarkets.length;
    }

    /// @notice The full list of markets created by this factory.
    function getMarkets() external view returns (address[] memory) {
        return allMarkets;
    }
}
