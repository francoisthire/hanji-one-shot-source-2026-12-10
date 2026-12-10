// SPDX-License-Identifier: BUSL-1.1
// Central Limit Order Book (CLOB) exchange
// (c) Long Gamma Labs, 2023-2025.
pragma solidity ^0.8.30;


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

    function getWatchDogAddress() external view returns (address);

    function getBidAskConsumerAddress() external view returns (address);

    function marketMakerConfig() external view returns (address, bool);

    function setProxyTraderPermissions(
        address proxy_trader,
        bool allow_create,
        bool allow_cancel
    ) external;

    function proxyTraderPermissions(address owner, address proxy_trader) external view returns (bool, bool);

    function traderBalances(address address_) external view returns (uint128, uint128);

    function getTraderConfig(address address_) external view returns (bool, bool, bool);

    function setTraderConfig(bool is_claimable, bool transfer_tokens, bool withdraw_as_native_eth) external;

    function setTraderFilterEnabled(bool _enabled) external;

    function tryPermitEIP2612(
        bool is_token_x,
        uint256 value,
        uint256 expires,
        uint8 v,
        bytes32 r,
        bytes32 s
    ) external;

    function changeMarketMaker(
        address _marketmaker,
        bool _should_invoke_on_trade,
        uint64 _admin_commission_rate
    ) external;

    function setAllowedTrader(
        address trader, 
        bool isAllowed
    ) external;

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

    function placeOrderByProxy(
        bool isAsk,
        uint128 quantity,
        uint72 price,
        uint128 max_commission,
        bool market_only,
        bool post_only,
        bool transfer_executed_tokens,
        bool withdraw_as_native_eth,
        address order_owner,
        uint256 expires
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
        bool transfer_executed_tokens,
        uint256 expires
    ) external payable returns (
        uint128 executed_shares,
        uint128 executed_value,
        uint128 aggressive_fee
    );

    function placeMarketOrderWithTargetValueByProxy(
        bool isAsk,
        uint128 target_token_y_value,
        uint72 price,
        uint128 max_commission,
        bool transfer_executed_tokens,
        bool withdraw_as_native_eth,
        address order_owner,
        uint256 expires
    ) external payable returns (
        uint128 executed_shares,
        uint128 executed_value,
        uint128 aggressive_fee
    );

    function claimOrder(
        address trader,
        uint64 order_id,
        bool only_claim,
        bool transfer_tokens,
        bool withdraw_as_native_eth,
        uint256 expires
    ) external;

    function depositTokens(uint128 token_x_amount, uint128 token_y_amount) external;

    function withdrawTokens(
        bool withdraw_all,
        uint128 token_x_amount,
        uint128 token_y_amount,
        bool withdraw_as_native_eth
    ) external;

    function getAccumulatedFees() external view returns (uint256 token_amount, uint256 raw_fees);

    function transferFees() external;

    function feesReceiver() external view returns (address);

    function batchExecute(bytes[] calldata data) external returns (bytes[] memory results);

    function changeFeesReceiver(address fees_receiver_) external;
}
