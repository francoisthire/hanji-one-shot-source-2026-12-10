// SPDX-License-Identifier: BUSL-1.1
// Central Limit Order Book (CLOB) exchange
// (c) Long Gamma Labs, 2023.
pragma solidity ^0.8.26;


import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Permit} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Permit.sol";
import {IERC165} from "@openzeppelin/contracts/utils/introspection/IERC165.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Ownable2StepUpgradeable} from "@openzeppelin/contracts-upgradeable/access/Ownable2StepUpgradeable.sol";
import {PausableUpgradeable} from "@openzeppelin/contracts-upgradeable/utils/PausableUpgradeable.sol";
import {ReentrancyGuardUpgradeable} from "@openzeppelin/contracts-upgradeable/utils/ReentrancyGuardUpgradeable.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {UUPSUpgradeable} from "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";


import {FixedPointMathLib} from "@solmate/src/utils/FixedPointMathLib.sol";


import {Errors} from "./Errors.sol";
import {FP24} from "./FP24.sol";
import {IWatchDog} from "./IWatchDog.sol";
import {IOnchainCLOB} from "./IOnchainCLOB.sol";
import {ITrie} from "./ITrie.sol";
import {ITrieFactory} from "./ITrieFactory.sol";
import {ITradeConsumer} from "./ITradeConsumer.sol";
import {IWETH} from "./IWETH.sol";


/// @title Trader structure
/// @notice Used to represent a trader's state within the LOB contract
/// @dev Stores trader's unique ID, token balances, and claimable status
struct Trader {
    uint64 trader_id; ///< Unique identifier for the trader
    uint128 token_x; ///< Balance of token X for the trader
    uint128 token_y; ///< Balance of token Y for the trader
    bool claimable; ///< Flag indicating if the trader's orders are claimable "automatically"
}


/// @title Execution Result
/// @notice Structure to store information about the result of aggressive or immediate part of order execution
/// @dev Used to return data about the executed order from execution functions
struct ExecutionResult {
    uint64 order_id;      /// order_id Unique identifier of the order
    uint128 executed_shares;  /// executed_shares Number of shares/tokens executed in the aggressive part
    uint128 executed_value;   /// executed_value Total value of the aggressively executed part of the order
    uint128 aggressive_fee;   /// aggressive_fee Fee for the aggressive execution
}


/// @title Market maker configuration
struct MarketMakerConfig {
    address marketmaker; /// Market maker address
    bool should_invoke_on_trade; /// Invoke the onTrade method for the LP contract after each trade
}


/// @title Limit Order Book (LOB) Contract for  Protocol
/// @notice Implements an on-chain limit order book for trading pairs
/// @dev Manages order placement, execution, and claiming processes
contract OnchainCLOB is IOnchainCLOB, UUPSUpgradeable, Ownable2StepUpgradeable, ReentrancyGuardUpgradeable, PausableUpgradeable {
    using FixedPointMathLib for uint256;
    using SafeCast for uint256;
    using SafeERC20 for IERC20;

    event OrderPlaced(
        address indexed owner,
        uint64 order_id,
        bool indexed isAsk,
        uint128 quantity,
        uint72 price,
        uint128 passive_shares,
        uint128 passive_fee,
        uint128 aggressive_shares,
        uint128 aggressive_value,
        uint128 aggressive_fee,
        bool market_only,
        bool post_only
    );
    event OrderClaimed(
        uint64 order_id,
        uint128 order_shares_remaining,
        uint128 token_x_sent,
        uint128 token_y_sent,
        uint128 passive_payout,
        bool only_claim
    );
    event ClaimableStatusChanged(
        address indexed owner,
        bool status
    );
    event MarketMakerChanged(
        address new_marketmaker,
        address old_marketmaker
    );
    event PauserChanged(
        address new_pauser,
        address old_pauser
    );
    event Deposited(
        address indexed owner,
        uint128 token_x,
        uint128 token_y
    );
    event Withdrawn(
        address indexed owner,
        uint128 token_x,
        uint128 token_y
    );

    uint8 constant nonce_length = 39;
    uint8 constant price_length = 24;
    uint256 constant wad = 1e18;

    uint256 scaling_factor_token_x;
    uint256 scaling_factor_token_y;

    IERC20 token_x;
    IERC20 token_y;
    bool supports_native_eth;
    bool is_token_x_weth;

    ITrie askTrie;
    ITrie bidTrie;

    uint64 admin_commission_rate;
    uint64 total_aggressive_commission_rate;  // for market orders
    uint64 total_passive_commission_rate;  // for out-of-money limit orders
    uint64 passive_order_payout_rate;

    MarketMakerConfig public marketmaker_config;

    address public pauser;
    uint64 public nonce;

    IWatchDog immutable watch_dog;

    uint64 last_used_trader_id;
    mapping (address => Trader) traders;

    uint256 accumulated_fees;

    modifier ensure(uint256 expires) {
        if (block.timestamp > expires) {
            revert Errors.Expired();
        }
        _;
    }

    constructor(address _watch_dog) {
        watch_dog = IWatchDog(_watch_dog);
        _disableInitializers();
    }

    /// @notice Initialize lob contract state
    /// @dev Method is used instead of a constructor to initialize the contract state for compatibility with Upgradeable logic
    /// @param _trie_factory Trie factory
    /// @param _tokenXAddress Token X address
    /// @param _tokenYAddress Token Y address
    /// @param _supports_native_eth Indicates if the contract supports native ETH transactions
    /// @param _is_token_x_weth Indicates if token X is WETH (Wrapped Ether)
    /// @param scaling_token_x Scaling factor for token X
    /// @param scaling_token_y Scaling factor for token Y
    /// @param _administrator Administrator address
    /// @param _marketmaker Market maker address
    /// @param _pauser Pauser address
    /// @param _should_invoke_on_trade Flag indicating whether to invoke the onTrade method for the LP contract after each trade
    /// @param _admin_commission_rate The commission rate for the administrator
    /// @param _total_aggressive_commission_rate The total commission rate for aggressive orders
    /// @param _total_passive_commission_rate The total commission rate for passive orders
    /// @param _passive_order_payout_rate Payout for passive orders
    function initialize(
        address _trie_factory,
        address _tokenXAddress,
        address _tokenYAddress,
        bool _supports_native_eth,
        bool _is_token_x_weth,
        uint256 scaling_token_x,
        uint256 scaling_token_y,
        address _administrator,
        address _marketmaker,
        address _pauser,
        bool _should_invoke_on_trade,
        uint64 _admin_commission_rate,
        uint64 _total_aggressive_commission_rate,
        uint64 _total_passive_commission_rate,
        uint64 _passive_order_payout_rate
    ) public initializer {
        __UUPSUpgradeable_init();
        __Ownable_init(_administrator);
        __Ownable2Step_init();
        __ReentrancyGuard_init();
        __Pausable_init();

        require(_trie_factory != address(0), Errors.AddressIsZero());
        require(_tokenXAddress != address(0), Errors.AddressIsZero());
        require(_tokenYAddress != address(0), Errors.AddressIsZero());

        nonce = (uint64(1) << nonce_length) - uint64(1);
        last_used_trader_id = 0;

        scaling_factor_token_x = scaling_token_x;
        scaling_factor_token_y = scaling_token_y;

        token_x = IERC20(_tokenXAddress);
        token_y = IERC20(_tokenYAddress);
        supports_native_eth = _supports_native_eth;
        is_token_x_weth = _is_token_x_weth;

        ITrieFactory trie_factory = ITrieFactory(_trie_factory);
        address ask_trie_address = trie_factory.createTrie(address(this));
        askTrie = ITrie(ask_trie_address);
        address bid_trie_address = trie_factory.createTrie(address(this));
        bidTrie = ITrie(bid_trie_address);

        pauser = _pauser;
        _changeMarketMaker(_marketmaker, _should_invoke_on_trade);

        uint256 max_rate = 2e17;  // 20%
        require(
            _admin_commission_rate <= 1e18 &&
            _total_aggressive_commission_rate <= max_rate &&
            _total_passive_commission_rate <= max_rate &&
            _passive_order_payout_rate <= max_rate &&
            (_passive_order_payout_rate == 0 || _total_passive_commission_rate == 0),
            Errors.InvalidCommissionRate()
        );

        admin_commission_rate = _admin_commission_rate;
        total_aggressive_commission_rate = _total_aggressive_commission_rate;
        total_passive_commission_rate = _total_passive_commission_rate;
        passive_order_payout_rate = _passive_order_payout_rate;

        accumulated_fees = 1;  // This is a simple trick to avoid zeroing out issue
    }

    /// @notice Returns the contract configuration
    /// @dev This function provides access to the main contract parameters such as scaling factors, commissions, and token addresses
    /// @return _scaling_factor_token_x Scaling factor for token X
    /// @return _scaling_factor_token_y Scaling factor for token Y
    /// @return _token_x Address of token X
    /// @return _token_y Address of token Y
    /// @return _supports_native_eth Indicates if the contract supports native ETH transactions
    /// @return _is_token_x_weth Indicates if token X is WETH (Wrapped Ether)
    /// @return _ask_trie Address of askTrie
    /// @return _bid_trie Address of bidTrie
    /// @return _admin_commission_rate The commission rate for the administrator
    /// @return _total_aggressive_commission_rate The total commission rate for aggressive orders
    /// @return _total_passive_commission_rate The total commission rate for passive orders
    /// @return _passive_order_payout_rate Payout for passive orders
    /// @return _should_invoke_on_trade Flag indicating whether to invoke the onTrade method for the LP contract after each trade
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
    ) {
        return (
            scaling_factor_token_x,
            scaling_factor_token_y,
            address(token_x),
            address(token_y),
            supports_native_eth,
            is_token_x_weth,
            address(askTrie),
            address(bidTrie),
            admin_commission_rate,
            total_aggressive_commission_rate,
            total_passive_commission_rate,
            passive_order_payout_rate,
            marketmaker_config.should_invoke_on_trade
        );
    }

    /// @notice Fallback function to handle incoming ETH deposits.
    receive() external payable {
        require(supports_native_eth 
            && (
                (is_token_x_weth && msg.sender == address(token_x))
             ||(!is_token_x_weth && msg.sender == address(token_y))
            ),
            Errors.Forbidden()
        );
    }

    /// @notice Retrieves the balance of a trader by address in tokens stored on the LOB contract
    /// @dev Returns the balances of tokens X and Y, and the claimable status for the specified address
    /// @param address_ The address of the trader for whom the balance is being retrieved
    /// @return token_x Balance of token X for the trader
    /// @return token_y Balance of token Y for the trader
    /// @return claimable Status indicating whether the user's orders can be automatically claimed from other addresses
    function getTraderBalance(address address_) external view returns (uint128, uint128, bool) {
        Trader memory trader = traders[address_];
        if (trader.trader_id == 0) {
            trader.claimable = true;  // true by default
        }
        return (trader.token_x, trader.token_y, trader.claimable);
    }

    /// @notice Allows the administrator to change the market maker address
    /// @param _marketmaker The new address of the market maker
    /// @param _should_invoke_on_trade Flag indicating that the market maker must implement ITradeConsumer
    /// @param _admin_commission_rate The commission rate for the administrator
    /// @dev If the market maker address is null, it can be set by anyone
    function changeMarketMaker(
        address _marketmaker,
        bool _should_invoke_on_trade,
        uint64 _admin_commission_rate
    ) external nonReentrant {
        address administrator = owner();
        require(msg.sender == administrator, Errors.Forbidden());

        _transferFees();

        require(_admin_commission_rate <= 1e18, Errors.InvalidCommissionRate());
        admin_commission_rate = _admin_commission_rate;

        address marketmaker = marketmaker_config.marketmaker;

        if (marketmaker != _marketmaker) {
            emit MarketMakerChanged(_marketmaker, marketmaker);
        }

        _changeMarketMaker(_marketmaker, _should_invoke_on_trade);
    }

    /// @notice The new owner accepts the ownership transfer.
    function acceptOwnership() public override nonReentrant {
        _transferFees();
        super.acceptOwnership();
    }

    /// @notice Sets the claimable status for the trader calling the function
    /// @param status The new claimable status
    function setClaimableStatus(bool status) external nonReentrant whenNotPaused {
        _getOrCreateTraderId(msg.sender);
        traders[msg.sender].claimable = status;
        emit ClaimableStatusChanged(msg.sender, status);
    }

    /// @param isAsk Indicates if the order is a sell order (true) or a buy order (false)
    /// @param quantity The amount of tokens to order divided by the scaling factor. This amount would be multiplied by the scaling factor inside the function
    /// @param price The price per token in the order, no more than 6 significant digits
    /// @param max_commission The maximum commission, which may include passive and/or aggressive fee
    /// @param market_only Indicates if the order should be executed only against existing orders in the market
    /// @param post_only Indicates if the order should be posted only and not executed immediately
    /// @param transfer_executed_tokens Flag for transferring executed tokens (true) or crediting them to the balance (false)
    /// @param expires The time at which the order will expire
    /// @return order_id The identifier of the created order
    /// @return executed_shares Number of executed shares
    /// @return executed_value Executed value
    /// @return aggressive_fee Aggressive fee
    function placeOrder(
        bool isAsk,
        uint128 quantity,
        uint72 price,
        uint128 max_commission,
        bool market_only,
        bool post_only,
        bool transfer_executed_tokens,
        uint256 expires
    ) public payable ensure(expires) whenNotPaused returns (
        uint64 order_id,
        uint128 executed_shares,
        uint128 executed_value,
        uint128 aggressive_fee
    ) {
        ExecutionResult memory result = _placeOrder(
            isAsk,
            quantity,
            price,
            max_commission,
            market_only,
            post_only,
            transfer_executed_tokens
        );
        order_id = result.order_id;
        executed_shares = result.executed_shares;
        executed_value = result.executed_value;
        aggressive_fee = result.aggressive_fee;

        _invokeTradeConsumerCallback(result.executed_shares, isAsk);
    }

    /// @param isAsk Indicates if the order is a sell order (true) or a buy order (false)
    /// @param quantity The amount of tokens to order divided by the scaling factor. This amount would be multiplied by the scaling factor inside the function
    /// @param price The price per token in the order, no more than 6 significant digits
    /// @param max_commission The maximum commission, which may include passive and/or aggressive fee
    /// @param amount_to_approve The amount of tokens to approve divided by the scaling factor. This amount would be multiplied by the scaling factor inside the function
    /// @param market_only Indicates if the order should be executed only against existing orders in the market
    /// @param post_only Indicates if the order should be posted only and not executed immediately
    /// @param transfer_executed_tokens Flag for transferring executed tokens (true) or crediting them to the balance (false)
    /// @param expires The time at which the order will expire
    /// @param v The component V of the signature
    /// @param r The component R of the signature
    /// @param s The component S of the signature
    /// @return order_id The identifier of the created order
    /// @return executed_shares Number of executed shares
    /// @return executed_value Executed value
    /// @return aggressive_fee Aggressive fee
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
    ) public payable ensure(expires) whenNotPaused returns (
        uint64 order_id,
        uint128 executed_shares,
        uint128 executed_value,
        uint128 aggressive_fee
    ) {
        address token_address = isAsk
            ? address(token_x)
            : address(token_y);
        IERC20Permit token = IERC20Permit(token_address);
        uint256 value = isAsk
            ? amount_to_approve * scaling_factor_token_x
            : amount_to_approve * scaling_factor_token_y;

        try token.permit(msg.sender, address(this), value, expires, v, r, s) {} catch {}

        ExecutionResult memory result = _placeOrder(
            isAsk,
            quantity,
            price,
            max_commission,
            market_only,
            post_only,
            transfer_executed_tokens
        );
        order_id = result.order_id;
        executed_shares = result.executed_shares;
        executed_value = result.executed_value;
        aggressive_fee = result.aggressive_fee;

        _invokeTradeConsumerCallback(result.executed_shares, isAsk);
    }

    /// @notice Places a market order with a target token Y
    /// @param isAsk Order direction: true for sell (ask), false for buy (bid)
    /// @param target_token_y_value Target value of token Y for execution
    /// @param price Order price
    /// @param max_commission Maximum commission
    /// @param transfer_executed_tokens Flag for transferring executed tokens
    /// @param expires Time when the order expires
    /// @return executed_shares Number of executed shares
    /// @return executed_value Executed value
    /// @return aggressive_fee Aggressive fee
    function placeMarketOrderWithTargetValue(
        bool isAsk,
        uint128 target_token_y_value,
        uint72 price,
        uint128 max_commission,
        bool transfer_executed_tokens,
        uint256 expires
    ) public payable ensure(expires) whenNotPaused returns (
        uint128 executed_shares,
        uint128 executed_value,
        uint128 aggressive_fee
    ) {
        uint24 packed_price = FP24.packFP24(price);
        uint64 price_id = _genPriceId(packed_price, isAsk);

        uint128 order_quantity;
        uint128 total_fees_and_payout_rate = total_aggressive_commission_rate + passive_order_payout_rate;
        if (isAsk) {
            uint128 adjusted_token_y_value = uint256(target_token_y_value).mulDivDown(
                wad, wad - total_fees_and_payout_rate
            ).toUint128();
            (order_quantity, ) = bidTrie.previewExecuteRight(
                price_id, type(uint128).max, adjusted_token_y_value
            );
        } else {
            uint128 adjusted_token_y_value = uint256(target_token_y_value).mulDivDown(
                wad, wad + total_fees_and_payout_rate
            ).toUint128();
            (order_quantity, ) = askTrie.previewExecuteRight(
                price_id, type(uint128).max, adjusted_token_y_value
            );
        }

        ExecutionResult memory result = _placeOrder(
            isAsk,
            order_quantity,
            price,
            max_commission,
            true,  // market_only
            false, // post_only
            transfer_executed_tokens
        );
        executed_shares = result.executed_shares;
        executed_value = result.executed_value;
        aggressive_fee = result.aggressive_fee;

        _invokeTradeConsumerCallback(result.executed_shares, isAsk);
    }

    /// @notice Places a market order with a target token Y value using EIP-2612 permit
    /// @param isAsk Order direction: true for sell (ask), false for buy (bid)
    /// @param target_token_y_value Target value of token Y for execution
    /// @param price Order price
    /// @param max_commission Maximum commission
    /// @param amount_to_approve The amount of tokens to approve divided by the scaling factor. This amount would be multiplied by the scaling factor inside the function
    /// @param transfer_executed_tokens Flag for transferring executed tokens
    /// @param expires Time when the order expires
    /// @param v Signature component v
    /// @param r Signature component r
    /// @param s Signature component s
    /// @return executed_shares Number of executed shares
    /// @return executed_value Executed value
    /// @return aggressive_fee Aggressive fee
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
    ) external payable ensure(expires) whenNotPaused returns (
        uint128 executed_shares,
        uint128 executed_value,
        uint128 aggressive_fee
    ) {
        address token_address = isAsk
            ? address(token_x)
            : address(token_y);
        IERC20Permit token = IERC20Permit(token_address);
        uint256 value = isAsk
            ? amount_to_approve * scaling_factor_token_x
            : amount_to_approve * scaling_factor_token_y;

        try token.permit(msg.sender, address(this), value, expires, v, r, s) {} catch {}
        
        return placeMarketOrderWithTargetValue(
            isAsk,
            target_token_y_value,
            price,
            max_commission,
            transfer_executed_tokens,
            expires
        );
    }

    /// @notice Allows a trader to claim or fully cancel the order
    /// @param order_id The identifier of the order to claim
    /// @param only_claim A flag indicating that only the executed part of the order should be sent 
    /// without unnecessarily removing the order.
    /// @param transfer_tokens If true, transfers the tokens to the trader's address
    /// @param expires The time at which the order will expire
    function claimOrder(
        uint64 order_id,
        bool only_claim,
        bool transfer_tokens,
        uint256 expires
    ) public ensure(expires) nonReentrant whenNotPaused {
        _calculateAndSendOrderPayout(msg.sender, order_id, only_claim, transfer_tokens);
    }

    /// @notice Allows batch claiming of orders for multiple addresses
    /// @param addresses Array of trader addresses claiming orders
    /// @param order_ids Array of order IDs corresponding to trader addresses
    /// @param only_claim A flag indicating that only the executed part of the order should be sent 
    /// without unnecessarily removing the order.
    /// @param expires The time at which the order will expire
    function batchClaim(
        address[] memory addresses,
        uint64[] memory order_ids,
        bool only_claim,
        uint256 expires
    ) external ensure(expires) nonReentrant whenNotPaused {
        require(addresses.length == order_ids.length, Errors.ArrayLengthMismatch());
        for (uint i = 0; i < addresses.length; i++) {
            _calculateAndSendOrderPayout(addresses[i], order_ids[i], only_claim, true);
        }
    }

    /// @notice Claiming/canceling an existing order and creating the new one with the same (bid/ask) direction
    /// @param old_order_id The identifier of the order to modify
    /// @param new_quantity The amount of tokens for the new order
    /// @param new_price The price per token for new order, no more than 6 significant digits
    /// @param max_commission The maximum commission, which may include passive and/or aggressive fee
    /// @param post_only Indicates if the order should be posted only and not executed immediately
    /// @param transfer_tokens If true, tokens will be transferred to the order owner
    /// @param expires The time at which the order will expire
    function changeOrder(
        uint64 old_order_id,
        uint128 new_quantity,
        uint72 new_price,
        uint128 max_commission,
        bool post_only,
        bool transfer_tokens,
        uint256 expires
    ) public whenNotPaused returns (uint64 order_id) {
        if (old_order_id > 0x1) {
            claimOrder(old_order_id, false, transfer_tokens, expires);
        }
        if (new_quantity > 0) {
            bool isAsk = (old_order_id & uint64(0x1)) == 0x1;
            (order_id, , , ) = placeOrder(
                isAsk,
                new_quantity,
                new_price,
                max_commission,
                false,
                post_only,
                transfer_tokens,
                expires
            );
        }
    }

    /// @notice Allows batch placing or changing of orders for multiple addresses
    /// @param order_ids Array of order IDs or directions corresponding to orders
    /// @param quantities Array of amounts of tokens for the new orders
    /// @param prices Array of prices per token for new orders, no more than 6 significant digits for every price
    /// @param max_commission_per_order The maximum commission per order, which may include passive and/or aggressive fee
    /// @param post_only Indicates if the order should be posted only and not executed immediately
    /// @param transfer_tokens If true, tokens will be transferred to the order owners
    /// @param expires The time at which the order will expire
    /// @return new_order_ids Array of new order IDs
    function batchChangeOrder(
        uint64[] memory order_ids,
        uint128[] memory quantities,
        uint72[] memory prices,
        uint128 max_commission_per_order,
        bool post_only,
        bool transfer_tokens,
        uint256 expires
    ) external ensure(expires) whenNotPaused returns (uint64[] memory new_order_ids) {
        require(
            order_ids.length == quantities.length && order_ids.length == prices.length,
            Errors.ArrayLengthMismatch()
        );
        new_order_ids = new uint64[](order_ids.length);
        for (uint i = 0; i < order_ids.length; i++) {
            new_order_ids[i] = changeOrder(
                order_ids[i],
                quantities[i],
                prices[i],
                max_commission_per_order,
                post_only,
                transfer_tokens,
                expires
            );
        }
        return new_order_ids;
    }

    /// @notice Deposits the specified amounts of token X and token Y into the trader's balance on the contract
    /// @param token_x_amount The amount of token X to deposit
    /// @param token_y_amount The amount of token Y to deposit
    function depositTokens(
        uint128 token_x_amount,
        uint128 token_y_amount
    ) public nonReentrant whenNotPaused {
        uint256 actual_token_x_to_receive = 0;
        uint256 actual_token_y_to_receive = 0;

        if (token_x_amount > 0) {
            traders[msg.sender].token_x += token_x_amount;
            actual_token_x_to_receive = _convertToActualTokenXAmount(token_x_amount);
        }

        if (token_y_amount > 0) {
            traders[msg.sender].token_y += token_y_amount;
            actual_token_y_to_receive = _convertToActualTokenYAmount(token_y_amount);
        }

        // actual erc20 transactions
        if (actual_token_x_to_receive > 0) {
            _safeTansferFromWithBalanceCheck(token_x, msg.sender, address(this), actual_token_x_to_receive);
        }
        if (actual_token_y_to_receive > 0) {
            _safeTansferFromWithBalanceCheck(token_y, msg.sender, address(this), actual_token_y_to_receive);
        }

        emit Deposited(msg.sender, token_x_amount, token_y_amount);
    }

    /// @notice Deposits the specified amounts of token X and token Y into the trader's balance on the contract
    /// @param token_x_amount The amount of token X to deposit
    /// @param token_y_amount The amount of token Y to deposit
    /// @param v_x The component V of the signature for token X
    /// @param r_x The component R of the signature for token X
    /// @param s_x The component S of the signature for token X
    /// @param v_y The component V of the signature for token Y
    /// @param r_y The component R of the signature for token Y
    /// @param s_y The component S of the signature for token Y
    /// @param expires The time at which the signatures will expire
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
    ) external whenNotPaused {
        if (token_x_amount > 0) {
            IERC20Permit token_x_permit = IERC20Permit(address(token_x));
            try token_x_permit.permit(
                msg.sender,
                address(this),
                token_x_amount * scaling_factor_token_x,
                expires,
                v_x,
                r_x,
                s_x
            ) {} catch {}
        }

        if (token_y_amount > 0) {
            IERC20Permit token_y_permit = IERC20Permit(address(token_y));
            try token_y_permit.permit(
                msg.sender,
                address(this),
                token_y_amount * scaling_factor_token_y,
                expires,
                v_y,
                r_y,
                s_y
            ) {} catch {}
        }

        depositTokens(token_x_amount, token_y_amount);
    }

    /// @notice Withdraws specified amounts of token X and token Y from the trader's balance on the contract
    /// @param withdraw_all If set to true, withdraws all the trader's tokens; otherwise, uses the specified amounts
    /// @param token_x_amount The amount of token X to withdraw (ignored if withdraw_all = true)
    /// @param token_y_amount The amount of token Y to withdraw (ignored if withdraw_all = true)
    function withdrawTokens(
        bool withdraw_all,
        uint128 token_x_amount,
        uint128 token_y_amount
    ) external nonReentrant whenNotPaused {
        uint256 actual_token_x_to_send = 0;
        uint256 actual_token_y_to_send = 0;

        uint128 clients_shares = traders[msg.sender].token_x;
        uint128 clients_value = traders[msg.sender].token_y;

        if (withdraw_all) {
            token_x_amount = clients_shares;
            token_y_amount = clients_value;
        }

        if (token_x_amount > 0) {
            require(clients_shares >= token_x_amount, Errors.InsufficientTokenXBalance());
            unchecked {
                traders[msg.sender].token_x = clients_shares - token_x_amount;
            }

            actual_token_x_to_send = _convertToActualTokenXAmount(token_x_amount);
        }

        if (token_y_amount > 0) {
            require(clients_value >= token_y_amount, Errors.InsufficientTokenYBalance());
            unchecked {
                traders[msg.sender].token_y = clients_value - token_y_amount;
            }

            actual_token_y_to_send = _convertToActualTokenYAmount(token_y_amount);
        }

        // actual erc20 transactions
        if (actual_token_x_to_send > 0) {
            token_x.safeTransfer(msg.sender, actual_token_x_to_send);
        }
        if (actual_token_y_to_send > 0) {
            token_y.safeTransfer(msg.sender, actual_token_y_to_send);
        }

        emit Withdrawn(msg.sender, token_x_amount, token_y_amount);
    }

    /// @notice Returns the accumulated fees.
    /// @return The actual accumulated fees.
    function getAccumulatedFees() external view returns (uint256) {
        return (accumulated_fees - 1);
    }

    /// @notice Transfers the accumulated commissions to the administrator and marketmaker.
    function transferFees() external whenNotPaused {
        _transferFees();
    }

    /// @notice Pause contract
    /// @dev Can be called by administrator and pauser
    function pause() external {
        require(msg.sender == owner() || msg.sender == pauser, Errors.Forbidden());
        _pause();
    }

    /// @notice Unpause contract
    /// @dev Can be called by administrator
    function unpause() external onlyOwner {
        _unpause();
    }

    /// @notice Change pauser by administrator
    /// @param pauser_ New pauser address
    /// @dev Can be called only by administrator
    function changePauser(address pauser_) external onlyOwner {
        if (pauser == pauser_) {
            return;
        }

        emit PauserChanged(pauser_, pauser);
        pauser = pauser_;
    }

    /// @notice Extracts the direction and price from the given order ID.
    /// @param order_id The unique identifier of the order.
    /// @return isAsk A boolean indicating if the order is an ask (true) or a bid (false).
    /// @return price The price of the order.
    function _extractDirectionAndPrice(uint64 order_id) internal pure returns (bool isAsk, uint72 price) {
        // Orders with an order_id ending in 1 are asks, and those ending in 0 are bids.
        isAsk = (order_id & uint64(0x1)) == 0x1;

        uint24 packed_price = uint24(order_id >> (nonce_length + 1));
        if (isAsk) {
            unchecked{
                packed_price = type(uint24).max - packed_price;
            }
        }
        price = FP24.unPackFP24(packed_price);
    }

    function _authorizeUpgrade(address) internal override onlyOwner {}

    /// @param isAsk Indicates if the order is a sell order (true) or a buy order (false)
    /// @param quantity The amount of tokens to order divided by the scaling factor. This amount would be multiplied by the scaling factor inside the function
    /// @param price The price per token in the order, no more than 6 significant digits
    /// @param max_commission The maximum commission, which may include passive and/or aggressive fee
    /// @param market_only Indicates if the order should be executed only against existing orders in the market
    /// @param post_only Indicates if the order should be posted only and not executed immediately
    /// @param transfer_executed_tokens Flag for transferring executed tokens (true) or crediting them to the balance (false)
    /// @return execution_result ExecutionResult structure containing information about the executed order
    function _placeOrder(
        bool isAsk,
        uint128 quantity,
        uint72 price,
        uint128 max_commission,
        bool market_only,
        bool post_only,
        bool transfer_executed_tokens
    ) internal nonReentrant returns (ExecutionResult memory execution_result) {
        require(!market_only || !post_only, Errors.MarketOnlyAndPostOnlyFlagsConflict());
        require(quantity != 0 && price != 0, Errors.ZeroTokenTransferNotAllowed());

        require(
            msg.value == 0 || (supports_native_eth && (isAsk == is_token_x_weth)),
            Errors.NativeETHDisabled()
        );

        uint24 packed_price = FP24.packFP24(price);
        uint64 price_id = _genPriceId(packed_price, isAsk);

        if (post_only) {
            bool aggressive_trade = false;
            if (isAsk) {
                if (price_id <= bidTrie.best_offer()) {
                    aggressive_trade = true;
                }
            } else {
                if (price_id <= askTrie.best_offer()) {
                    aggressive_trade = true;
                }
            }
            if (aggressive_trade) {
                if (msg.value > 0) {
                    _sendETH(msg.sender, msg.value);
                }

                emit OrderPlaced(
                    msg.sender,
                    0x0, // order_id
                    isAsk,
                    quantity,
                    price,
                    0, // passive_shares,
                    0, // passive_fee
                    0, // executed_shares
                    0, // executed_value
                    0, // aggressive_fee
                    false, // market_only,
                    true   // post_only
                );

                return execution_result;
            }
        }

        uint128 x_to_send;
        uint128 y_to_send;

        uint128 x_to_receive;
        uint128 y_to_receive;

        // processing aggressive part
        uint128 executed_shares;
        uint128 executed_value;
        uint128 aggressive_fee;
        if (!post_only) {
            if (isAsk) {
                (executed_shares, executed_value) = bidTrie.executeRight(price_id, quantity);

                x_to_receive = executed_shares;
                y_to_send = executed_value;
            } else {
                (executed_shares, executed_value) = askTrie.executeRight(price_id, quantity);

                x_to_send = executed_shares;
                y_to_receive = executed_value;
            }
            aggressive_fee = _calculateAndTransferTotalAggressiveFeesAndPayout(executed_value);
            y_to_receive += aggressive_fee;

            if (executed_shares > 0){
                require(watch_dog.isChainStable(), Errors.ChainIsUnstableForTrades());
            }

            execution_result.executed_shares = executed_shares;
            execution_result.executed_value = executed_value;
            execution_result.aggressive_fee = aggressive_fee;
        }

        // processing passive part
        uint64 order_id;
        uint128 passive_shares = !market_only ? (quantity - executed_shares) : 0;
        uint128 passive_fee;
        if (passive_shares > 0) {
            order_id = _genOrderId(packed_price, isAsk);
            uint64 trader_id = _getOrCreateTraderId(msg.sender);
            uint128 total_value = passive_shares * price;
            passive_fee = _calculateTotalPassiveCommission(total_value);
            if (isAsk) {
                askTrie.addOrder(trader_id, order_id, passive_shares, total_value);

                x_to_receive += passive_shares;
            } else {
                bidTrie.addOrder(trader_id, order_id, passive_shares, total_value);
                // Orders with an order_id ending in 1 are asks, and those ending in 0 are bids.
                order_id ^= 0x1;

                y_to_receive += total_value + passive_fee;
            }
            execution_result.order_id = order_id;
        }

        require(passive_fee + aggressive_fee <= max_commission, Errors.MaxCommissionFailure());

        emit OrderPlaced(
            msg.sender,
            order_id,
            isAsk,
            quantity,
            price,
            passive_shares,
            passive_fee,
            executed_shares,
            executed_value,
            aggressive_fee,
            market_only,
            post_only
        );

        // actual token transfer
        _handleTokenTransfer(
            msg.sender,
            transfer_executed_tokens,
            x_to_send,
            x_to_receive,
            y_to_send,
            y_to_receive
        );
    }

    /// @notice Change market maker address and should invoke on trade flag
    /// @param _marketmaker New market maker address
    /// @param _should_invoke_on_trade Flag indicating that the market maker must implement ITradeConsumer
    function _changeMarketMaker(
        address _marketmaker,
        bool _should_invoke_on_trade
    ) internal {
        if (_should_invoke_on_trade) {
            IERC165 maker = IERC165(_marketmaker);
            if (!maker.supportsInterface(type(ITradeConsumer).interfaceId)) {
                revert Errors.InvalidMarketMaker();
            }
        }

        require(_marketmaker != address(0), Errors.AddressIsZero());

        marketmaker_config = MarketMakerConfig ({
            marketmaker: _marketmaker,
            should_invoke_on_trade: _should_invoke_on_trade
        });
    }

    /// @notice Transfers the accumulated commissions to the administrator and marketmaker.
    function _transferFees() internal {
        uint256 total_fees = (accumulated_fees - 1) / wad;
        accumulated_fees -= total_fees * wad;

        if (total_fees == 0) {
            return;
        }

        address administrator = owner();

        uint256 admin_fees = total_fees.mulWadUp(admin_commission_rate);

        uint256 marketmaker_fees = total_fees - admin_fees;
        if (marketmaker_fees > 0) {
            traders[marketmaker_config.marketmaker].token_y += marketmaker_fees.toUint128();
        }

        uint256 actual_token_y_to_send = _convertToActualTokenYAmount(admin_fees.toUint128());
        if (actual_token_y_to_send > 0){
            token_y.safeTransfer(administrator, actual_token_y_to_send);
        }
    }

    /// @notice Retrieves or creates a trader ID for a given address.
    /// @param trader_address The address of the trader for whom the ID is to be retrieved or created.
    /// @return trader_id The trader ID associated with the given address.
    function _getOrCreateTraderId(address trader_address) internal returns (uint64 trader_id) {
        trader_id = traders[trader_address].trader_id;
        if (trader_id == 0) {
            // initialize a new Trader structure
            trader_id = ++last_used_trader_id;

            traders[trader_address].trader_id = trader_id;
            traders[trader_address].claimable = true;
        }
    }

    /// @notice Calculates and transfers the total fees and payout.
    /// @param executed_value The value of the executed order.
    /// @return The total aggressive fees calculated and transferred.
    function _calculateAndTransferTotalAggressiveFeesAndPayout(uint128 executed_value) internal 
        returns (uint128) {

        if (executed_value == 0) {
            return 0;
        }

        uint128 total_fees_and_payout_rate = total_aggressive_commission_rate + passive_order_payout_rate;
        if (total_fees_and_payout_rate == 0) {
            return 0;
        }

        uint256 total_aggressive_fees_and_payout = uint256(executed_value).mulWadUp(
            total_fees_and_payout_rate
        );

        accumulated_fees += (
            total_aggressive_fees_and_payout * wad
            - executed_value * uint256(passive_order_payout_rate)
            + executed_value * uint256(total_passive_commission_rate)
        );

        return total_aggressive_fees_and_payout.toUint128();
    }

    /// @notice Calculates the total passive commission for a given value.
    /// @param total_value The total value for which the passive commission is to be calculated.
    /// @return The total passive commission calculated.
    function _calculateTotalPassiveCommission(uint128 total_value) internal view returns (uint128) {
        if (total_passive_commission_rate == 0){
            return 0;
        }
        uint256 total_passive_commissions = uint256(total_value).mulWadUp(total_passive_commission_rate);
        return total_passive_commissions.toUint128();
    }

    /// @notice Calculates the passive order payout or refunded commissions based on the remaining shares.
    /// @param isAsk A boolean flag indicating whether the order is an ask (true) or a bid (false).
    /// @param price The price of the order.
    /// @param remain_shares The remaining shares of the order.
    /// @param total_shares The total shares of the order.
    /// @return refund_value The calculated passive payout or refunded commissions.
    /// @return fee_rounding_error The rounding error in the fee calculation.
    function _calculatePassiveOrderPayoutOrRefundedCommissions(
        bool isAsk,
        uint72 price,
        uint128 remain_shares,
        uint128 total_shares
    ) internal view returns(uint128 refund_value, uint256 fee_rounding_error) {
        if (passive_order_payout_rate > 0) {
            uint256 executed_value = price * (total_shares - remain_shares);
            uint256 passive_payout = executed_value.mulWadDown(passive_order_payout_rate);
            refund_value = passive_payout.toUint128();
            fee_rounding_error = executed_value * passive_order_payout_rate - refund_value * wad;
        } else {
            // Refunding part of the passive commission.
            uint128 executed_value = price * (total_shares - remain_shares);           
            uint256 executed_fees = _calculateTotalPassiveCommission(executed_value);
            fee_rounding_error = executed_fees * wad - executed_value * total_passive_commission_rate;

            if (!isAsk) {
                uint128 total_value = price * total_shares;
                uint128 total_fees = _calculateTotalPassiveCommission(total_value);
                refund_value = total_fees - executed_fees.toUint128();
            }
        }
    }

    /// @notice Decrements the nonce and returns the new value, reverts if nonce reaches zero.
    /// @dev This function is used to ensure unique order identifiers by decrementing the nonce.
    ///      If the nonce reaches zero, the function will revert to prevent identifier collisions.
    /// @return c_nonce The decremented nonce value.
    function _getAndUpdateNonce() internal returns (uint64 c_nonce) {
        c_nonce = nonce;
        unchecked {
            nonce -= 1;
        }
        require(nonce > 0, Errors.NonceExhaustedFailure());
    }
    
    /// @notice Generates a unique price identifier based on the given price and order type.
    /// @param packed_price The FP2 price of the order.
    /// @param isAsk A boolean indicating whether the order is an ask (true) or a bid (false).
    /// @return price_id The generated unique identifier for the price.
    function _genPriceId(uint24 packed_price, bool isAsk) internal pure returns (uint64 price_id) {
        if (isAsk) {
            price_id = uint64(packed_price) << nonce_length;
        } else {
            uint64 max_price = type(uint24).max;
            unchecked {
                price_id = (max_price - packed_price) << nonce_length;
            }
        }
        price_id = price_id << 1 ^ 0x1;
    }
    
    /// @notice Generates a unique order identifier based on the price and order type.
    /// @param packed_price The FP24 price of the order.
    /// @param isAsk A boolean indicating whether the order is an ask (true) or a bid (false).
    /// @return order_id The generated unique identifier for the order.
    function _genOrderId(uint24 packed_price, bool isAsk) internal returns (uint64 order_id) {
        uint64 c_nonce = _getAndUpdateNonce();
        if (isAsk) {
            unchecked {
                order_id = ((uint64(type(uint24).max - packed_price) << nonce_length) | c_nonce);
            }
        } else {
            order_id = ((uint64(packed_price) << nonce_length) | c_nonce);
        }
        order_id = order_id << 1 ^ 0x1;
    }
    
    /// @notice Converts the amount of token X from a simplified representation to the actual ERC20 amount.
    /// @dev Multiplies the amount of token X by the scaling factor to obtain the actual amount.
    /// @param token The amount of token X in a simplified representation.
    /// @return Returns the actual amount of token X after scaling.
    function _convertToActualTokenXAmount(uint128 token) internal view returns (uint256) {
        return token * scaling_factor_token_x;
    }

    /// @notice Converts the amount of token Y from a simplified representation to the actual ERC20 amount.
    /// @dev Multiplies the amount of token Y by the scaling factor to obtain the actual amount.
    /// @param token The amount of token Y in a simplified representation.
    /// @return Returns the actual amount of token Y after scaling.
    function _convertToActualTokenYAmount(uint128 token) internal view returns (uint256) {
        return token * scaling_factor_token_y;
    }

    /// @dev Calculates the payout for an order and, if necessary, transfers the tokens.
    /// @param owner The owner of the order for which the payout is being calculated.
    /// @param order_id The identifier of the order for which the payout is being calculated.
    /// @param only_claim A flag indicating that only the executed part of the order should be sent 
    /// without unnecessarily removing the order.
    /// @param transfer_tokens If true, tokens will be transferred to the order owner.
    function _calculateAndSendOrderPayout(
        address owner,
        uint64 order_id,
        bool only_claim,
        bool transfer_tokens
    ) internal {
        uint64 trader_id = _getOrCreateTraderId(owner);
        require(traders[owner].claimable || (msg.sender == owner), Errors.ClaimNotAllowed());

        (bool isAsk, uint72 price) = _extractDirectionAndPrice(order_id);

        uint128 x_to_send;
        uint128 y_to_send;

        uint128 total_shares;
        uint128 remain_shares;

        uint128 order_shares_remaining = 0;

        if (isAsk) {
            if (only_claim) {
                uint128 executed_shares;
                (executed_shares, order_shares_remaining) = askTrie.claimExecuted(order_id, trader_id);

                total_shares = executed_shares;
                remain_shares = 0;
            } else {
                (total_shares, remain_shares) = askTrie.removeOrder(order_id, trader_id);
            }
            
            uint128 executed_value = (total_shares - remain_shares) * price;
            uint128 fees = _calculateTotalPassiveCommission(executed_value);

            x_to_send = remain_shares;
            y_to_send = executed_value - fees;
        } else {
            if (only_claim) {
                uint128 executed_shares;
                (executed_shares, order_shares_remaining) = bidTrie.claimExecuted(order_id|0x1, trader_id);

                total_shares = executed_shares;
                remain_shares = 0;
            } else {
                (total_shares, remain_shares) = bidTrie.removeOrder(order_id|0x1, trader_id);
            }

            x_to_send = total_shares - remain_shares;
            y_to_send = remain_shares * price;
        }

        (uint128 passive_payout, uint256 fee_rounding_error) = _calculatePassiveOrderPayoutOrRefundedCommissions(
            isAsk, price, remain_shares, total_shares
        );
        emit OrderClaimed(order_id, order_shares_remaining, x_to_send, y_to_send, passive_payout, only_claim);
        y_to_send += passive_payout;
        accumulated_fees += fee_rounding_error;

        require((remain_shares == 0) || (msg.sender == owner), Errors.OnlyOwnerCanCancelOrders());

        _handleTokenTransfer(owner, transfer_tokens, x_to_send, 0, y_to_send, 0);
    }

    /// @dev Handles the transfer of tokens during the execution or claiming/cancelling of an order.
    /// @param client The address of the trader executing the order.
    /// @param transfer_tokens A boolean flag indicating whether to transfer the tokens immediately.
    /// @param x_to_send The amount of token X to send.
    /// @param x_to_receive The amount of token X to receive.
    /// @param y_to_send The amount of token Y to send.
    /// @param y_to_receive The amount of token Y to receive.
    function _handleTokenTransfer(
        address client,
        bool transfer_tokens,
        uint128 x_to_send,
        uint128 x_to_receive,
        uint128 y_to_send,
        uint128 y_to_receive
    ) internal {
        uint256 actual_token_x_to_send = 0;
        uint256 actual_token_x_to_receive = 0;

        uint256 actual_token_y_to_send = 0;
        uint256 actual_token_y_to_receive = 0;

        IWETH weth = is_token_x_weth ? IWETH(address(token_x)) : IWETH(address(token_y));
        
        if (msg.value > 0) {
            if (is_token_x_weth) {
                uint128 extra_x = (msg.value / scaling_factor_token_x).toUint128();
                uint256 actual_value = _convertToActualTokenXAmount(extra_x);

                x_to_send += extra_x;

                uint256 rounded_value = msg.value - actual_value;
                actual_token_x_to_send = rounded_value;
            } else {
                uint128 extra_y = (msg.value / scaling_factor_token_y).toUint128();
                uint256 actual_value = _convertToActualTokenYAmount(extra_y);

                y_to_send += extra_y;

                uint256 rounded_value = msg.value - actual_value;
                actual_token_y_to_send = rounded_value;
            }
        }

        // processing token_x
        if (x_to_send > x_to_receive) {
            uint128 shares_to_send;
            unchecked {
                shares_to_send = x_to_send - x_to_receive;
            }
            if (transfer_tokens) {
                actual_token_x_to_send += _convertToActualTokenXAmount(shares_to_send);
            } else {
                traders[client].token_x += shares_to_send;
                emit Deposited(client, shares_to_send, 0);
            }
        } else if (x_to_send < x_to_receive) {
            uint128 shares_to_receive;
            unchecked {
                shares_to_receive = x_to_receive - x_to_send;
            }
            uint128 clients_shares = traders[client].token_x;
            if (clients_shares >= shares_to_receive) {
                unchecked {
                    traders[client].token_x -= shares_to_receive;
                }
                emit Withdrawn(client, shares_to_receive, 0);
            } else {
                unchecked {
                    shares_to_receive -= clients_shares;
                }
                actual_token_x_to_receive = _convertToActualTokenXAmount(shares_to_receive);

                traders[client].token_x = 0;
                emit Withdrawn(client, clients_shares, 0);
            }
        }

        // processing token_y
        if (y_to_send > y_to_receive) {
            uint128 value_to_send;
            unchecked {
                value_to_send = y_to_send - y_to_receive;
            }
            if (transfer_tokens) {
                actual_token_y_to_send += _convertToActualTokenYAmount(value_to_send);
            } else {
                traders[client].token_y += value_to_send;
                emit Deposited(client, 0, value_to_send);
            }
        } else if (y_to_send < y_to_receive) {
            uint128 value_to_receive;
            unchecked {
                value_to_receive = y_to_receive - y_to_send;
            }
            uint128 clients_value = traders[client].token_y;
            if (clients_value >= value_to_receive) {
                unchecked {
                    traders[client].token_y -= value_to_receive;
                }
                emit Withdrawn(client, 0, value_to_receive);
            } else {
                unchecked {
                    value_to_receive -= clients_value;
                }
                actual_token_y_to_receive = _convertToActualTokenYAmount(value_to_receive);

                traders[client].token_y = 0;
                emit Withdrawn(client, 0, clients_value);
            }
        }

        // Withdrawing WETH
        if (supports_native_eth) {
            uint256 value_to_withdraw;

            if (is_token_x_weth && (actual_token_x_to_send > address(this).balance)) {
                value_to_withdraw = actual_token_x_to_send - address(this).balance;
            }

            if (!is_token_x_weth && (actual_token_y_to_send > address(this).balance)) {
                value_to_withdraw = actual_token_y_to_send - address(this).balance;
            }

            if (value_to_withdraw > 0) {
                weth.withdraw(value_to_withdraw);
            }
        }

        // actual erc20 transactions
        if (actual_token_x_to_send > 0) {
            if (supports_native_eth && is_token_x_weth) {
                _sendETH(client, actual_token_x_to_send);
            } else {
                token_x.safeTransfer(client, actual_token_x_to_send);
            }
        }
        if (actual_token_x_to_receive > 0) {
            _safeTansferFromWithBalanceCheck(token_x, client, address(this), actual_token_x_to_receive);
        }
        if (actual_token_y_to_send > 0) {
            if (supports_native_eth && !is_token_x_weth) {
                _sendETH(client, actual_token_y_to_send);
            } else {
                token_y.safeTransfer(client, actual_token_y_to_send);
            }
        }
        if (actual_token_y_to_receive > 0) {
            _safeTansferFromWithBalanceCheck(token_y, client, address(this), actual_token_y_to_receive);
        }

        // Depositing WETH
        if (supports_native_eth && (address(this).balance > 0)) {
            weth.deposit{value: address(this).balance}();
        }
    }

    /// @dev Transfer tokens safely with balance check
    /// @param token Token contract
    /// @param from The address from which tokens are sent
    /// @param to The address to which tokens are sent
    /// @param value Amount of tokens
    function _safeTansferFromWithBalanceCheck(IERC20 token, address from, address to, uint256 value) internal {
        uint256 balance_before = token.balanceOf(address(this));
        token.safeTransferFrom(from, to, value);
        uint256 balance_after = token.balanceOf(address(this));
        require(balance_after - balance_before == value, Errors.InvalidTransfer());
    }

    /// @notice Sends ETH to the specified address
    /// @dev Uses a low-level call to send ETH, which allows bypassing the 2300 gas limit imposed by transfer function
    /// @param to The recipient address for ETH
    /// @param value The amount of ETH to send (in wei)
    function _sendETH(address to, uint256 value) internal {
        (bool success, ) = to.call{value: value}("");
        require(success, Errors.TransferFailed());
    }

    /// @dev Invoke TradeConsumer onTrade callback if executed shares are greater than zero, msg.sender is not
    /// market maker and should_invoke_on_trade is true
    /// @param executed_shares Executed shares
    /// @param isAsk A boolean indicating whether the order is an ask (true) or a bid (false)
    function _invokeTradeConsumerCallback(uint128 executed_shares, bool isAsk) internal {
        if (executed_shares == 0)
            return;

        if (marketmaker_config.should_invoke_on_trade && msg.sender != marketmaker_config.marketmaker) {
            ITradeConsumer(marketmaker_config.marketmaker).onTrade(isAsk);
        }
    }
}
