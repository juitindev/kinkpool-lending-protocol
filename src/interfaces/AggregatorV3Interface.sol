// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

/// @title AggregatorV3Interface
/// @notice Minimal subset of the Chainlink aggregator interface used by
///         `ChainlinkPriceOracle`. Declared locally so the project does not need to vendor
///         the full Chainlink contracts package. Matches Chainlink's on-chain ABI exactly.
interface AggregatorV3Interface {
    /// @notice Number of decimals in the feed's `answer`.
    function decimals() external view returns (uint8);

    /// @notice Human-readable description, e.g. "ETH / USD".
    function description() external view returns (string memory);

    /// @notice Latest round data for the feed.
    /// @return roundId          The round ID.
    /// @return answer           The price answer (feed-decimal scaled, may be ≤ 0 on error).
    /// @return startedAt        Round start timestamp.
    /// @return updatedAt        Timestamp the answer was last updated (0 ⇒ incomplete round).
    /// @return answeredInRound  Deprecated; the round the answer was computed in.
    function latestRoundData()
        external
        view
        returns (
            uint80 roundId,
            int256 answer,
            uint256 startedAt,
            uint256 updatedAt,
            uint80 answeredInRound
        );
}
