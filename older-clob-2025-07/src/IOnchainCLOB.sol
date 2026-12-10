// SPDX-License-Identifier: BUSL-1.1
// Central Limit Order Book (CLOB) exchange
// (c) Long Gamma Labs, 2023.
pragma solidity ^0.8.26;


interface IOnchainCLOB {
    function getConfig() external view returns (
        uint256 _scaling_factor_token_x,
        uint256 _scaling_factor_token_y,
        address _token_x,
        address _token_y,
        bool _supports_native_eth,
        bool _is_token_x_weth,
        address _ask_trie,
        address _bid_trie,
        uint64 _admin_commission_rate,
        uint64 _total_aggressive_commission_rate,
        uint64 _total_passive_commission_rate,
        uint64 _passive_order_payout_rate,
        bool _should_invoke_on_trade
    );

    receive() external payable;

    function getTraderBalance(address address_) external view returns (uint128, uint128, bool);

    function changeMarketMaker(
        address _marketmaker,
        bool _should_invoke_on_trade,
        uint64 _admin_commission_rate
    ) external;

    function setClaimableStatus(bool status) external;

    function placeOrder(
        bool isAsk,
        uint128 quantity,
        uint72 price,
        uint128 max_commission,
        bool market_only,
        bool post_only,
        bool transfer_executed_tokens,
        uint256 expires
    ) external payable returns (
        uint64 order_id,
        uint128 executed_shares,
        uint128 executed_value,
        uint128 aggressive_fee
    );

    function placeOrder(
        bool isAsk,
        uint128 quantity,
        uint72 price,
        uint128 max_commission,
        uint128 amount_to_approve,
        bool market_only,
        bool post_only,
        bool transfer_executed_tokens,
        uint256 expires,
        uint8 v,
        bytes32 r,
        bytes32 s
    ) external payable returns (
        uint64 order_id,
        uint128 executed_shares,
        uint128 executed_value,
        uint128 aggressive_fee
    );

    function placeMarketOrderWithTargetValue(
        bool isAsk,
        uint128 target_token_y_value,
        uint72 price,
        uint128 max_commission,
        uint128 amount_to_approve,
        bool transfer_executed_tokens,
        uint256 expires,
        uint8 v,
        bytes32 r,
        bytes32 s
    ) external payable returns (
        uint128 executed_shares,
        uint128 executed_value,
        uint128 aggressive_fee
    );

    function placeMarketOrderWithTargetValue(
        bool isAsk,
        uint128 target_token_y_value,
        uint72 price,
        uint128 max_commission,
        bool transfer_executed_tokens,
        uint256 expires
    ) external payable returns (
        uint128 executed_shares,
        uint128 executed_value,
        uint128 aggressive_fee
    );

    function claimOrder(
        uint64 order_id,
        bool only_claim,
        bool transfer_tokens,
        uint256 expires
    ) external;

    function batchClaim(
        address[] memory addresses,
        uint64[] memory order_ids,
        bool only_claim,
        uint256 expires
    ) external;

    function changeOrder(
        uint64 old_order_id, 
        uint128 new_quantity, 
        uint72 new_price,
        uint128 max_commission,
        bool post_only,
        bool transfer_tokens,
        uint256 expires
    ) external returns (uint64);

    function batchChangeOrder(
        uint64[] memory order_ids, 
        uint128[] memory quantities, 
        uint72[] memory prices,
        uint128 max_commission_per_order,
        bool post_only,
        bool transfer_tokens,
        uint256 expires
    ) external returns (uint64[] memory new_order_ids);

    function depositTokens(uint128 token_x_amount, uint128 token_y_amount) external;

    function depositTokens(
        uint128 token_x_amount,
        uint128 token_y_amount,
        uint8 v_x,
        bytes32 r_x,
        bytes32 s_x,
        uint8 v_y,
        bytes32 r_y,
        bytes32 s_y,
        uint256 expires
    ) external;

    function withdrawTokens(bool withdraw_all, uint128 token_x_amount, uint128 token_y_amount) external;

    function getAccumulatedFees() external returns (uint256);

    function transferFees() external;
}
