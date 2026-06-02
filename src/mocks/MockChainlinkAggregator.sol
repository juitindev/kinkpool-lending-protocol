// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {AggregatorV3Interface} from "../interfaces/AggregatorV3Interface.sol";

/// @title MockChainlinkAggregator
/// @notice Test double for a Chainlink feed with fully settable round data, so tests can
///         drive fresh/stale/zero/negative/incomplete-round paths. Test/MVP only.
contract MockChainlinkAggregator is AggregatorV3Interface {
    uint8 public immutable override decimals;
    string public override description;

    uint80 internal _roundId;
    int256 internal _answer;
    uint256 internal _startedAt;
    uint256 internal _updatedAt;
    uint80 internal _answeredInRound;

    constructor(uint8 decimals_, int256 initialAnswer, string memory description_) {
        decimals = decimals_;
        description = description_;
        _set(1, initialAnswer, block.timestamp);
    }

    /// @notice Set the answer and stamp it as updated now (round id auto-increments).
    function setAnswer(int256 answer_) external {
        _set(_roundId + 1, answer_, block.timestamp);
    }

    /// @notice Set the answer with an explicit `updatedAt` (use to simulate staleness).
    function setAnswerWithTimestamp(int256 answer_, uint256 updatedAt_) external {
        _set(_roundId + 1, answer_, updatedAt_);
    }

    /// @notice Force a raw round tuple (e.g. roundId 0 or updatedAt 0 to test guards).
    function setRound(uint80 roundId_, int256 answer_, uint256 startedAt_, uint256 updatedAt_)
        external
    {
        _roundId = roundId_;
        _answer = answer_;
        _startedAt = startedAt_;
        _updatedAt = updatedAt_;
        _answeredInRound = roundId_;
    }

    function _set(uint80 roundId_, int256 answer_, uint256 updatedAt_) internal {
        _roundId = roundId_;
        _answer = answer_;
        _startedAt = updatedAt_;
        _updatedAt = updatedAt_;
        _answeredInRound = roundId_;
    }

    function latestRoundData()
        external
        view
        override
        returns (uint80, int256, uint256, uint256, uint80)
    {
        return (_roundId, _answer, _startedAt, _updatedAt, _answeredInRound);
    }
}
