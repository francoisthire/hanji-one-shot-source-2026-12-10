// SPDX-License-Identifier: BUSL-1.1
// (c) Long Gamma Labs, 2024-2025.
pragma solidity ^0.8.30;


import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { IERC3156FlashBorrower, IERC3156FlashLender } from "@openzeppelin/contracts/interfaces/IERC3156.sol";
import { IERC4626 } from "@openzeppelin/contracts/interfaces/IERC4626.sol";
import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";
import { Ownable } from "@openzeppelin/contracts/access/Ownable.sol";
import { Ownable2StepUpgradeable } from "@openzeppelin/contracts-upgradeable/access/Ownable2StepUpgradeable.sol";
import { SafeCast } from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { UUPSUpgradeable } from "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import { PausableUpgradeable } from "@openzeppelin/contracts-upgradeable/utils/PausableUpgradeable.sol";


import { FixedPointMathLib } from "@solmate/src/utils/FixedPointMathLib.sol";


// Import Pyth Interfaces
import { IPyth } from "@pythnetwork/pyth-sdk-solidity/IPyth.sol";
import { PythStructs } from "@pythnetwork/pyth-sdk-solidity/PythStructs.sol";


import { IOnchainCLOB } from "@onchainclob/contracts/IOnchainCLOB.sol";


import { ErrorReporter } from "./ErrorReporter.sol";
import { IBalancesConsumer } from "./interfaces/IBalancesConsumer.sol";
import {
    ILPManager,
    FeeConfig,
    LiquidityConfig,
    MarketMakerConfig,
    NativeTokenConfig,
    PriceConfig,
    VaultAndFlashLoanConfig
} from "./interfaces/ILPManager.sol";
import { IProxyLOB } from "./interfaces/IProxyLOB.sol";
import { IWGAS } from "./interfaces/IWGAS.sol";
import { LPToken } from "./LPToken.sol";
import { ProxyLOB } from "./ProxyLOB.sol";
import { ProxyPyth } from "./ProxyPyth.sol";
import { PythPriceHelper } from "./utils/PythPriceHelper.sol";
import { TokenValueCalculator } from "./utils/TokenValueCalculator.sol";


contract LPManager is ILPManager, ProxyLOB, IERC3156FlashLender, Ownable2StepUpgradeable, UUPSUpgradeable {
    using SafeCast for uint256; 
    using SafeERC20 for IERC20;
    using Math for uint256;
    using FixedPointMathLib for uint256;

    struct TokenInfo {
        address tokenAddress;
        bool isActive;
        uint16 targetWeight;
        uint16 lowerBoundWeight;
        uint16 upperBoundWeight;
        uint8 decimals;
        uint24 oracleConfRel;
        bytes32 oraclePriceId;
    }

    struct LobInfo {
        address lobAddress;
        uint8 tokenIdX;
        uint8 tokenIdY;
        bool isActive;
        uint16 maxOrderDistanceBps;
    }

    struct VaultInfo {
        address vaultAddress;
        uint8 tokenId;
        bool isActive;
    }

    mapping (address => uint256) public lastAddedAt;

    TokenInfo[] public tokens;
    uint24 public totalWeight;

    LobInfo[] public lobs;
    address public pendingPrimaryMarketMaker;
    address public primaryMarketMaker;
    mapping (address => bool) public marketMakers;
    address public pauser;

    LPToken internal liquidityToken;
    uint96 public hwmLPPrice;

    bool dynamicFeesEnabled;
    uint16 adminMintLPFeeBps;
    uint16 adminBurnLPFeeBps;
    uint16 feeBasisBps;
    uint16 taxBasisBps;
    uint24 cooldownDuration;
    uint16 maxOracleAge;
    uint128 minLiquidityValueUsd;
    uint128 maxLiquidityValueUsd;
    bool marketMakerLPShareEnabled;
    uint16 marketMakerLPShareBps;
    bool nativeTokenEnabled;
    uint8 nativeTokenTokenId;
    address adminFeeRecipient;
    uint24 priceValidityPeriod;
    uint64 baseMultiplier;
    uint64 maxAllowedPriceDeviation;
    uint16 perfFeeBps;
    uint16 adminPerfFeeBps;
    bool slashingAvailableStatus;

    uint16 constant MAX_FEE_BPS = 1e3;  // 10%
    uint16 constant MAX_PERFORMANCE_FEE_BPS = 3e3;  // 30%
    uint16 constant MAX_MARKET_MAKER_LP_TOKENS_SHARE_BPS = 1e4; // 100%
    uint24 constant ORACLE_REL_CONF_DIVISOR = 1e7;
    uint16 constant MAX_ORACLE_AGE = 3600; // 1 hour
    uint64 constant MIN_BASE_MULTIPLIER = 50e16;  // 50%
    uint64 constant MAX_BASE_MULTIPLIER = 100e16;  // 100%
    uint64 constant PRICE_CHANGE_LIMIT = 3401360544217687;  // 100% / sqrt(seconds_per_day)
    uint256 constant WAD = 1e18;

    ProxyPyth immutable proxyPyth;

    // New variables placed here to maintain:
    // 1) Binary compatibility with old vault versions
    // 2) Clean upgrade path for future implementations
    mapping (address => bool) public depositors;
    mapping(uint8 => uint256) public vaultTotalDeposits;
    mapping(uint8 => uint256) public tokenDeposits;
    VaultInfo[] public yieldVaults;
    uint64 lastVaultSyncedAt;
    uint24 maxVaultSyncDelay;

    bool isFlashloanEnabled;
    bool isPublicFlashloansAllowed;
    uint16 flashloanFeeBps;

    mapping (address => bool) public flashloaners;
    mapping (address => uint256) tokenToId;

    IBalancesConsumer internal balancesConsumer;

    event TokenChanged(
        uint8 tokenId,
        address tokenAddress,
        bool isActive,
        uint16 targetWeight,
        uint16 lowerBoundWeight,
        uint16 upperBoundWeight,
        uint8 decimals,
        uint24 oracleConfRel,
        bytes32 oraclePriceId
    );

    event LobChanged(
        uint8 lobId,
        address lobAddress,
        bool isActive,
        uint8 tokenIdX,
        uint8 tokenIdY,
        uint16 maxOrderDistanceBps
    );

    event MarketMakerChanged(
        address marketMaker,
        bool isActive
    );

    event PrimaryMarketMakerChanged(
        address oldMarketMaker,
        address newMarketMaker
    );

    event PendingPrimaryMarketMakerChanged(
        address oldPendingMarketMaker,
        address newPendingMarketMaker
    );

    event PauserChanged(
        address newPauser,
        address oldPauser
    );

    event ConfigSet(
        bool dynamicFeesEnabled,
        uint16 adminMintLPFeeBps,
        uint16 adminBurnLPFeeBps,
        uint16 feeBasisBps,
        uint16 taxBasisPoints,
        address adminFeeRecipient,
        uint16 perfFeeBps,
        uint16 adminPerfFeeBps,
        uint24 cooldownDuration,
        uint128 minLiquidityValueUsd,
        uint128 maxLiquidityValueUsd,
        bool marketMakerLPShareEnabled,
        uint16 marketMakerLPShareBps,
        bool nativeTokenEnabled,
        uint8 nativeTokenTokenId,
        uint16 maxOracleAge,
        uint24 priceValidityPeriod,
        uint64 baseMultiplier,
        uint64 maxAllowedPriceDeviation
    );

    event MakersSharesSlashed(
        address marketMaker,
        uint256 amount,
        uint256 totalSupply
    );

    event SlashingAvailableStatusChanged(
        bool status
    );

    event LiquidityAdded(
        address indexed account,
        address indexed token,
        uint256 tokenAmount,
        uint256 tokenUSDValue,
        uint256 totalUSDValue,
        uint256 protocolFee,
        uint256 mintedLP,
        uint256 accountLpShares,
        uint256 totalSupply
    );

    event LiquidityRemoved(
        address indexed account,
        address indexed token,
        uint256 tokenAmount,
        uint256 lpUSDValue,
        uint256 totalUSDValue,
        uint256 protocolFee,
        uint256 burnedLP,
        uint256 accountLpShares,
        uint256 totalSupply
    );

    event PerformanceFeesDistributed(
        uint256 currentPrice,
        uint256 previousHWM,
        uint256 adminFeeAmount,
        uint256 marketMakerFeeAmount,
        uint256 totalSupply
    );

    event Sync(
        address indexed token,
        uint256 tokenBalance,
        uint256 tokenReserved,
        uint256 tokenDeposited
    );

    event DepositorChanged(
        address depositor,
        bool isActive
    );

    event YieldVaultDeposited(
        uint8 indexed yieldVaultId,
        uint256 assets,
        uint256 shares,
        address indexed depositor
    );

    event YieldVaultRedeemed(
        uint8 indexed yieldVaultId,
        uint256 assets,
        uint256 shares,
        address indexed redeemer
    );

    event VaultSynced(uint256 timestamp);

    event YieldVaultAdded(
        uint8 indexed yieldVaultId,
        address vaultAddress,
        uint8 tokenId
    );

    event YieldVaultStatusChanged(
        uint8 indexed yieldVaultId,
        bool isActive
    );

    event FlashLoanerChanged(
        address flashloaner,
        bool isActive
    );

    event FlashLoan(
        address indexed receiver,
        address indexed token,
        uint256 amount,
        uint256 fee
    );

    event VaultAndFlashLoanConfigSet(
        uint24 maxVaultSyncDelay,
        bool isFlashloanEnabled,
        bool isPublicFlashloansAllowed,
        uint16 flashloanFeeBps
    );

    modifier ensure(uint256 expires) {
        _checkExpired(expires);
        _;
    }

    modifier nonZeroAmount(uint256 amount) {
        _checkNonZeroAmount(amount);
        _;
    }

    constructor(address _pythAddress, address _proxyPythAddress) {
        _disableInitializers();

        pyth = IPyth(_pythAddress);
        proxyPyth = ProxyPyth(_proxyPythAddress);
    }

    receive() external payable {
        IWGAS wgas = IWGAS(_getGASTokenAddress());
        wgas.deposit{value: msg.value}();
    }

    function initialize(
        address _owner,
        address _liquidityToken,
        address _adminFeeRecipient
    ) external initializer {
        __UUPSUpgradeable_init();
        __Ownable_init(_owner);
        __Ownable2Step_init();
        __ReentrancyGuardTransient_init();
        __Pausable_init();

        liquidityToken = LPToken(_liquidityToken);

        _checkForZeroAddress(_adminFeeRecipient);
        adminFeeRecipient = _adminFeeRecipient;
    }

    /// @notice Returns the address of the liquidity token associated with this contract.
    /// @return liquidityTokenAddress The address of the liquidity token.
    function getLiquidityToken() external view returns (address) {
        return address(liquidityToken);
    }

    /// @notice Returns the token identifier for a given token address.
    /// @param tokenAddress The address of the token to look up.
    /// @return success True if token exists, false otherwise.
    /// @return tokenId The identifier of the token in the tokens array (0-based), meaningless if success is false.
    function getTokenId(address tokenAddress) public view returns (bool success, uint8 tokenId) {
        uint256 rawTokenId = tokenToId[tokenAddress];
        if (rawTokenId == 0) {
            return (false, 0);
        }
        
        unchecked {  // we checked that rawTokenId > 0
            tokenId = uint8(rawTokenId - 1);
        }
        return (true, tokenId);
    }

    /// @notice Returns detailed breakdown of token allocation across different storage types.
    /// @param tokenId The identifier of the token to query.
    /// @return balance The current balance of tokens held directly by the contract.
    /// @return orderAmount The amount of tokens reserved in limit orders.
    /// @return depositAmount The amount of tokens in yield vault deposits.
    function getTokenAllocation(
        uint8 tokenId
    ) public view returns (
        uint256 balance,
        uint256 orderAmount,
        uint256 depositAmount
    ) {
        _checkForTokenId(tokenId);
        
        balance = _callBalanceOf(tokens[tokenId].tokenAddress, address(this));
        orderAmount = lobReservesByTokenId[tokenId];
        depositAmount = tokenDeposits[tokenId];
    }

    /// @notice Sets the configuration for the liquidity manager.
    /// @param feeConfig The configuration for the fees.
    /// @param liquidityConfig The configuration for the liquidity.
    /// @param mmConfig The configuration for the market maker.
    /// @param nativeConfig The configuration for the native token.
    /// @param priceConfig The configuration for the prices.
    function setConfig(
        FeeConfig calldata feeConfig,
        LiquidityConfig calldata liquidityConfig,
        MarketMakerConfig calldata mmConfig,
        NativeTokenConfig calldata nativeConfig,
        PriceConfig calldata priceConfig
    ) external onlyOwner {
        // slot 10
        bool _dynamicFeesEnabled = feeConfig.dynamicFeesEnabled;

        uint16 _adminMintLPFeeBps = feeConfig.adminMintLPFeeBps;
        uint16 _adminBurnLPFeeBps = feeConfig.adminBurnLPFeeBps;
        uint16 _feeBasisBps = feeConfig.feeBasisBps;
        uint16 _taxBasisBps = feeConfig.taxBasisBps;

        _checkFeeBps(_adminMintLPFeeBps);
        _checkFeeBps(_adminBurnLPFeeBps);
        _checkFeeBps(_feeBasisBps);
        _checkFeeBps(_taxBasisBps);

        uint24 _cooldownDuration = liquidityConfig.cooldownDuration;
        uint16 _maxOracleAge = priceConfig.maxOracleAge;
        require(_maxOracleAge <= MAX_ORACLE_AGE, ErrorReporter.MaxOracleAgeExceedsMaximum());
        uint128 _minLiquidityValueUsd = liquidityConfig.minLiquidityValueUsd;

        // assembly {
        //     let packedSlot10 := or(
        //         or(
        //             or(
        //                 _dynamicFeesEnabled,
        //                 shl(8, _adminMintLPFeeBps)
        //             ),
        //             or(
        //                 shl(24, _adminBurnLPFeeBps),
        //                 shl(40, _feeBasisBps)
        //             )
        //         ),
        //         or(
        //             or(
        //                 shl(56, _taxBasisBps),
        //                 shl(72, _cooldownDuration)
        //             ),
        //             or(
        //                 shl(96, _maxOracleAge),
        //                 shl(112, _minLiquidityValueUsd)
        //             )
        //         )
        //     )
        //     sstore(10, packedSlot10)
        // }
        dynamicFeesEnabled = _dynamicFeesEnabled;
        adminMintLPFeeBps = _adminMintLPFeeBps;
        adminBurnLPFeeBps = _adminBurnLPFeeBps;
        feeBasisBps = _feeBasisBps;
        taxBasisBps = _taxBasisBps;
        cooldownDuration = _cooldownDuration;
        maxOracleAge = _maxOracleAge;
        minLiquidityValueUsd = _minLiquidityValueUsd;

        // slot 11
        uint128 _maxLiquidityValueUsd = liquidityConfig.maxLiquidityValueUsd;
        require(
            _minLiquidityValueUsd <= _maxLiquidityValueUsd,
            ErrorReporter.InvalidLiquidityRange()
        );
        bool _marketMakerLPShareEnabled = mmConfig.marketMakerLPShareEnabled;
        uint16 _marketMakerLPShareBps = mmConfig.marketMakerLPShareBps;
        bool _nativeTokenEnabled = nativeConfig.enabled;
        uint8 _nativeTokenTokenId;
        if (_nativeTokenEnabled) {
            _nativeTokenTokenId = nativeConfig.tokenId;
            _checkForTokenId(_nativeTokenTokenId);
        } else {
            _nativeTokenTokenId = 0;
        }

        require(
            _marketMakerLPShareBps <= MAX_MARKET_MAKER_LP_TOKENS_SHARE_BPS,
            ErrorReporter.MarketMakerLPShareExceedsMaximum()
        );

        // assembly {
        //     let packedSlot11 := or(
        //         or(
        //             or(
        //                 _maxLiquidityValueUsd,
        //                 shl(128, _marketMakerLPShareEnabled)
        //             ),
        //             or(
        //                 shl(136, _marketMakerLPShareBps),
        //                 shl(152, _nativeTokenEnabled)
        //             )
        //         ),
        //         shl(160, _nativeTokenTokenId)
        //     )
        //     sstore(11, packedSlot11)
        // }
        maxLiquidityValueUsd = _maxLiquidityValueUsd;
        marketMakerLPShareEnabled = _marketMakerLPShareEnabled;
        marketMakerLPShareBps = _marketMakerLPShareBps;
        nativeTokenEnabled = _nativeTokenEnabled;
        nativeTokenTokenId = _nativeTokenTokenId;

        // slot 12
        address _adminFeeRecipient = feeConfig.adminFeeRecipient;
        _checkForZeroAddress(_adminFeeRecipient);

        uint24 _priceValidityPeriod = priceConfig.priceValidityPeriod;
        uint64 _baseMultiplier = priceConfig.baseMultiplier;
        require(
            (_baseMultiplier >= MIN_BASE_MULTIPLIER)
            &&
            (_baseMultiplier <= MAX_BASE_MULTIPLIER),
            ErrorReporter.InvalidPriceCheckConfiguration()
        );

        // assembly {
        //     let packedSlot12:= or(
        //         or(
        //             _adminFeeRecipient,
        //             shl(160, _priceValidityPeriod)
        //         ),
        //         shl(184, _baseMultiplier)
        //     )
        //     sstore(12, packedSlot12)
        // }
        adminFeeRecipient = _adminFeeRecipient;
        priceValidityPeriod = _priceValidityPeriod;
        baseMultiplier = _baseMultiplier;

        // slot 13
        uint64 _maxAllowedPriceDeviation = priceConfig.maxAllowedPriceDeviation;
        require(
            (_maxAllowedPriceDeviation <= PRICE_CHANGE_LIMIT),
            ErrorReporter.InvalidPriceCheckConfiguration()
        );

        uint16 _perfFeeBps = feeConfig.perfFeeBps;
        require(_perfFeeBps <= MAX_PERFORMANCE_FEE_BPS, ErrorReporter.FeeBpsExceedsMaximum());

        uint16 _adminPerfFeeBps = feeConfig.adminPerfFeeBps;
        require(_adminPerfFeeBps <= BASIS_POINTS_DIVISOR, ErrorReporter.FeeBpsExceedsMaximum());

        // assembly {
        //     let packedSlot13:= or(
        //         or(
        //             _maxAllowedPriceDeviation,
        //             shl(64, _perfFeeBps)
        //         ),
        //         shl(80, _adminPerfFeeBps)
        //     )
        //     sstore(13, packedSlot13)
        // }
        maxAllowedPriceDeviation = _maxAllowedPriceDeviation;
        perfFeeBps = _perfFeeBps;
        adminPerfFeeBps = _adminPerfFeeBps;

        emit ConfigSet(
            _dynamicFeesEnabled,
            _adminMintLPFeeBps,
            _adminBurnLPFeeBps,
            _feeBasisBps,
            _taxBasisBps,
            _adminFeeRecipient,
            _perfFeeBps,
            _adminPerfFeeBps,
            _cooldownDuration,
            _minLiquidityValueUsd,
            _maxLiquidityValueUsd,
            _marketMakerLPShareEnabled,
            _marketMakerLPShareBps,
            _nativeTokenEnabled,
            _nativeTokenTokenId,
            _maxOracleAge,
            _priceValidityPeriod,
            _baseMultiplier,
            _maxAllowedPriceDeviation
        );
    }

    /// @notice Retrieves the current configuration of the LPManager.
    /// @dev Returns all configuration parameters set by the setConfig function.
    /// @return feeConfig The configuration for the fees.
    /// @return liquidityConfig The configuration for the liquidity.
    /// @return mmConfig The configuration for the market maker.
    /// @return nativeConfig The configuration for the native token.
    /// @return priceConfig The configuration for the prices.
    /// @return slashingStatus The status of the slashing.
    function getConfig() external view returns (
        FeeConfig memory feeConfig,
        LiquidityConfig memory liquidityConfig,
        MarketMakerConfig memory mmConfig,
        NativeTokenConfig memory nativeConfig,
        PriceConfig memory priceConfig,
        bool slashingStatus
    ) {
        feeConfig = FeeConfig({
            dynamicFeesEnabled: dynamicFeesEnabled,
            adminMintLPFeeBps: adminMintLPFeeBps,
            adminBurnLPFeeBps: adminBurnLPFeeBps,
            feeBasisBps: feeBasisBps,
            taxBasisBps: taxBasisBps,
            perfFeeBps: perfFeeBps,
            adminPerfFeeBps: adminPerfFeeBps,
            adminFeeRecipient: adminFeeRecipient
        });

        liquidityConfig = LiquidityConfig({
            cooldownDuration: cooldownDuration,
            minLiquidityValueUsd: minLiquidityValueUsd,
            maxLiquidityValueUsd: maxLiquidityValueUsd
        });

        mmConfig = MarketMakerConfig({
            marketMakerLPShareEnabled: marketMakerLPShareEnabled,
            marketMakerLPShareBps: marketMakerLPShareBps
        });

        nativeConfig = NativeTokenConfig({
            enabled: nativeTokenEnabled,
            tokenId: nativeTokenTokenId
        });

        priceConfig = PriceConfig({
            maxOracleAge: maxOracleAge,
            priceValidityPeriod: priceValidityPeriod,
            baseMultiplier: baseMultiplier,
            maxAllowedPriceDeviation: maxAllowedPriceDeviation
        });

        slashingStatus = slashingAvailableStatus;
    }

    /// @notice Sets the configuration for yield vault synchronization and flash loans.
    /// @dev Can only be called by the contract owner,
    /// @param config Configuration parameters including:
    ///        - maxVaultSyncDelay: Maximum time between vault synchronizations
    ///        - isFlashloanEnabled: Whether flash loans are enabled at all
    ///        - isPublicFlashloansAllowed: Whether flash loans are available to everyone
    ///        - flashloanFeeBps: Flash loan fee in basis points
    function setVaultAndFlashLoanConfig(VaultAndFlashLoanConfig calldata config) external onlyOwner {
        uint24 _maxVaultSyncDelay = config.maxVaultSyncDelay;
        bool _isFlashloanEnabled = config.isFlashloanEnabled;
        bool _isPublicFlashloansAllowed = config.isPublicFlashloansAllowed;
        uint16 _flashloanFeeBps = config.flashloanFeeBps;
        
        _checkFeeBps(_flashloanFeeBps);
        
        maxVaultSyncDelay = _maxVaultSyncDelay;
        isFlashloanEnabled = _isFlashloanEnabled;
        isPublicFlashloansAllowed = _isPublicFlashloansAllowed;
        flashloanFeeBps = _flashloanFeeBps;

        emit VaultAndFlashLoanConfigSet(
            _maxVaultSyncDelay,
            _isFlashloanEnabled,
            _isPublicFlashloansAllowed,
            _flashloanFeeBps
        );
    }

    /// @notice Returns the current configuration for yield vault synchronization and flash loans.
    /// @return Configuration struct containing current parameters for vault sync and flash loans.
    function getVaultAndFlashLoanConfig() external view returns (VaultAndFlashLoanConfig memory) {
        return VaultAndFlashLoanConfig({
            maxVaultSyncDelay: maxVaultSyncDelay,
            isFlashloanEnabled: isFlashloanEnabled,
            isPublicFlashloansAllowed: isPublicFlashloansAllowed,
            flashloanFeeBps: flashloanFeeBps
        });
    }

    /// @notice Returns the current balances consumer contract address
    /// @return Address of the balances consumer contract, or zero address if not set
    function getBalancesConsumerAddress() external view returns (address) {
        return address(balancesConsumer);
    }

    /// @notice Sets the balances consumer contract address
    /// @dev Setting to address(0) effectively disables balances updates
    /// @param consumerAddress The address of the balances consumer contract
    function setBalancesConsumer(address consumerAddress) external onlyOwner {
        balancesConsumer = IBalancesConsumer(consumerAddress);
        _syncAllTokens();
    }

    /// @notice Updates the configuration for a specific token or adds a new token to the pool.
    /// @dev This function can only be called by the owner of the contract.
    /// @param _tokenAddress The address of the token to be updated or added.
    /// @param _isActive Determines whether the token is active or not.
    /// @param _targetWeight The target weight of the token in the pool.
    /// @param _lowerBoundWeight The lower bound weight of the token in the pool.
    /// @param _upperBoundWeight The upper bound weight of the token in the pool.
    /// @param _decimals The number of decimals the token uses, provided externally 
    ///                  since the decimals function may not be reliable or callable
    ///                  on the ERC20 token contract.
    /// @param _oracleConfRel The relative confidence interval for the oracle price.
    /// @param _oraclePriceId The identifier for the token's price in the oracle.
    function changeToken(
        address _tokenAddress,
        bool _isActive,
        uint16 _targetWeight,
        uint16 _lowerBoundWeight,
        uint16 _upperBoundWeight,
        uint8 _decimals,
        uint24 _oracleConfRel,
        bytes32 _oraclePriceId
    ) external onlyOwner {
        _checkForZeroAddress(_tokenAddress);
        require(
            (_lowerBoundWeight <= _targetWeight) && (_targetWeight <= _upperBoundWeight),
            ErrorReporter.InvalidTokenWeights()
        );
        require(
            _oracleConfRel <= ORACLE_REL_CONF_DIVISOR,
            ErrorReporter.InvalidOracleConfidenceLevel()
        );

        TokenInfo memory newTokenInfo = TokenInfo({
            tokenAddress: _tokenAddress,
            isActive: _isActive,
            targetWeight: _targetWeight,
            lowerBoundWeight: _lowerBoundWeight,
            upperBoundWeight: _upperBoundWeight,
            decimals: _decimals,
            oracleConfRel: _oracleConfRel,
            oraclePriceId: _oraclePriceId
        });

        (bool exists, uint8 tokenId) = getTokenId(_tokenAddress);
        if (exists) {
            // changing token info
            uint16 oldWeight = tokens[tokenId].targetWeight;
            unchecked {
            // Unchecked math is safe because:
            // - totalWeight (uint24) always >= oldWeight (uint16)
            // - max possible sum of all weights (256 tokens * uint16) fits into uint24
                totalWeight = (totalWeight - oldWeight + _targetWeight);
            }

            tokens[tokenId] = newTokenInfo;
        } else {
            // adding new token
            require(tokens.length < type(uint8).max, ErrorReporter.MaxTokensReached());

            tokenId = uint8(tokens.length);
            tokens.push(newTokenInfo);

            unchecked {
                tokenToId[_tokenAddress] = tokenId + 1;
            }

            totalWeight += _targetWeight;
        }

        emit TokenChanged(
            tokenId,
            _tokenAddress,
            _isActive,
            _targetWeight,
            _lowerBoundWeight,
            _upperBoundWeight,
            _decimals,
            _oracleConfRel,
            _oraclePriceId
        );
    }

    /// @notice Updates the status of a market maker address
    /// @dev Only callable by the contract owner. Updates the marketMakers mapping to enable/disable a market maker
    /// @param marketMaker The address of the market maker to update
    /// @param isActive Boolean flag indicating whether the market maker should be active (true) or inactive (false)
    function changeMarketMaker(address marketMaker, bool isActive) external onlyOwner {
        bool oldStatus = marketMakers[marketMaker];
        if (oldStatus == isActive) {
            return;
        }

        marketMakers[marketMaker] = isActive;

        emit MarketMakerChanged(
            marketMaker,
            isActive
        );
    }

    /// @notice Updates the status of a depositor address
    /// @dev Only callable by the contract owner. Updates the depositors mapping to enable/disable a depositor
    /// @param depositor The address of the depositor to update
    /// @param isActive Boolean flag indicating whether the depositor should be active (true) or inactive (false)
    function changeDepositor(address depositor, bool isActive) external onlyOwner {
        bool oldStatus = depositors[depositor];
        if (oldStatus == isActive) {
            return;
        }

        depositors[depositor] = isActive;

        emit DepositorChanged(
            depositor,
            isActive
        );
    }   

    /// @notice Changes the pending primary market maker address.
    /// @dev Only callable by the contract owner.
    /// @param _primaryMarketMaker The address of the new pending primary market maker.
    function changePendingPrimaryMarketMaker(address _primaryMarketMaker) external onlyOwner {
        address currentPendingPrimaryMarketMaker = pendingPrimaryMarketMaker;
        if (currentPendingPrimaryMarketMaker == _primaryMarketMaker) {
            return;
        }

        pendingPrimaryMarketMaker = _primaryMarketMaker;

        emit PendingPrimaryMarketMakerChanged(
            currentPendingPrimaryMarketMaker,
            _primaryMarketMaker
        );
    }

    /// @notice Accepts the pending primary market maker address.
    /// @dev Only callable by the pending primary market maker.
    function acceptPrimaryMarketMaker() external {
        require(
            pendingPrimaryMarketMaker == msg.sender,
            ErrorReporter.Forbidden()
        );
        pendingPrimaryMarketMaker = address(0);

        address currentPrimaryMarketMaker = primaryMarketMaker;
        if (currentPrimaryMarketMaker == msg.sender) {
            return;
        }

        primaryMarketMaker = msg.sender;

        emit PrimaryMarketMakerChanged(
            currentPrimaryMarketMaker,
            msg.sender
        );
    }

    /// @notice Pause contract
    /// @dev Can be called by administrator and pauser
    function pause() external {
        require(msg.sender == owner() || msg.sender == pauser, ErrorReporter.Forbidden());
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

    /// @notice Reduces the LP token share of the primary market maker.
    /// @dev Can only be called by the contract owner and requires the amount to be greater than zero and within the market maker's balance.
    /// @param amount The number of LP tokens to be burned from the market maker's balance.
    function slashMakersShares(uint256 amount) external onlyOwner nonZeroAmount(amount) {
        require(slashingAvailableStatus, ErrorReporter.SlashingUnAvailable());

        address marketMaker = primaryMarketMaker;

        require(
            _callBalanceOf(address(liquidityToken), marketMaker) >= amount,
            ErrorReporter.InsufficientBalance()
        );
        _callLiquidityTokenBurn(marketMaker, amount);

        emit MakersSharesSlashed(marketMaker, amount, _callLiquidityTokenTotalSupply());
    }

    /// @notice Disables the ability to slash the primary market maker's LP token share.
    /// @dev This function can only be called by the contract owner.
    function disableSlashingStatus() external onlyOwner {
        _changeSlashingStatus(false);
    }

    /// @notice Validates LP token price and distributes performance fees.
    /// @param priceUpdateData The array of price update data from Pyth oracle.
    function validateLPPriceAndDistributeFees(bytes[] calldata priceUpdateData) payable external {
        PythPriceHelper.updatePrices(pyth, priceUpdateData);
        _validateLPPriceAndDistributeFees();
    }

    /// @notice Adds liquidity to the pool for a specific token and mints LP tokens to the sender.
    /// @dev This function requires the token to be active and the amount to be greater than zero.
    ///      It also applies an admin fee and requires the transaction to not be expired.
    /// @param tokenId The index of the token in the tokens array for which liquidity is being added.
    /// @param amount The amount of the token to add to the liquidity pool.
    /// @param minUsdValue The minimum USD value the sender is willing to contribute in liquidity, before any fees are applied.
    /// @param minLPMinted The minimum amount of LP tokens the sender expects to receive.
    /// @param expires The timestamp until which this transaction is valid.
    /// @param priceUpdateData The array of price update data from Pyth oracle.
    /// @return The actual amount of LP tokens minted to the sender.
    function addLiquidity(
        uint8 tokenId,
        uint256 amount,
        uint256 minUsdValue,
        uint256 minLPMinted,
        uint256 expires,
        bytes[] calldata priceUpdateData
    ) external override ensure(expires) nonReentrant whenNotPaused nonZeroAmount(amount) payable returns (uint256) {
        _checkForTokenId(tokenId);
        _checkForActive(tokenId);

        PythPriceHelper.updatePrices(pyth, priceUpdateData);
        _validateLPPriceAndDistributeFees();
        ensureNotPartiallyPaused();

        (
            uint256 totalUSDValue,
            uint256 initialTokenUSDValue,
            uint256 tokenPrice,
            int32 tokenPriceExpo
        ) = proxyPyth.getReserves(tokenId, maxOracleAge, true);

        // For user convenience, we check minUsdValue before calculating fees, 
        // as it's much easier to calculate that way.
        uint256 tokenUSDValue = TokenValueCalculator.calcNormalizedValue(
            amount,
            tokens[tokenId].decimals,
            tokenPrice,
            tokenPriceExpo
        );
        require(tokenUSDValue >= minUsdValue, ErrorReporter.InsufficientUSDValue());

        uint256 adminAmount = amount.mulDivUp(adminMintLPFeeBps, BASIS_POINTS_DIVISOR);
        amount -= adminAmount;
        tokenUSDValue = TokenValueCalculator.calcNormalizedValue(
            amount,
            tokens[tokenId].decimals,
            tokenPrice,
            tokenPriceExpo
        );
        require(tokenUSDValue >= minLiquidityValueUsd, ErrorReporter.InsufficientLiquidityValue());

        uint256 nextTokenUSDValue = initialTokenUSDValue + tokenUSDValue;

        uint256 lpTokensToMint;

        uint256 lpTotalSupply = _callLiquidityTokenTotalSupply();
        uint256 protocolFee;
        if (lpTotalSupply != 0) {
            lpTokensToMint = tokenUSDValue * lpTotalSupply / totalUSDValue;
            uint256 protocolFeeBps = getFeeBasisPoints(
                totalUSDValue,
                initialTokenUSDValue,
                nextTokenUSDValue,
                tokens[tokenId].targetWeight
            );
            protocolFee = lpTokensToMint.mulDivUp(protocolFeeBps, BASIS_POINTS_DIVISOR);
            lpTokensToMint -= protocolFee;
        } else {
            // Adjusting the initial minting of LP tokens
            // to make the price of one LP token approximately equal to 1 USD
            lpTokensToMint = totalUSDValue + tokenUSDValue;
            // We add totalUSDValue for the unlikely event that someone transfers tokens
            // to the contract account before minting the initial liquidity.

            hwmLPPrice = 1e18;
        }

        lastAddedAt[msg.sender] = block.timestamp;

        // checks for weight and caps
        uint256 nextTotalUSDValue = totalUSDValue + tokenUSDValue;
        require(
            nextTotalUSDValue <= maxLiquidityValueUsd,
            ErrorReporter.MaxLiquidityValueExceeded()
        );
        require(
            nextTokenUSDValue * totalWeight <= nextTotalUSDValue * tokens[tokenId].upperBoundWeight,
            ErrorReporter.TokenWeightExceeded()
        );

        // actual token transfers
        IERC20 token = IERC20(tokens[tokenId].tokenAddress);
        if (adminAmount > 0) {
            token.safeTransferFrom(msg.sender, adminFeeRecipient, adminAmount);
        }
        token.safeTransferFrom(msg.sender, address(this), amount);

        require(lpTokensToMint >= minLPMinted, ErrorReporter.InsufficientMintedLP());
        _callLiquidityTokenMint(msg.sender, lpTokensToMint);

        validateMarketMakerLPShare();

        emit LiquidityAdded(
            msg.sender,
            address(token),
            amount,
            tokenUSDValue,
            nextTotalUSDValue,
            protocolFee,
            lpTokensToMint,
            _callBalanceOf(address(liquidityToken), msg.sender),
            lpTotalSupply + lpTokensToMint
        );

        _sync(tokenId);

        return lpTokensToMint;
    }

    /// @notice Removes liquidity from the pool and returns the underlying asset to the user.
    /// @dev This function burns LP tokens and sends the corresponding amount of the underlying asset to the user.
    ///      It also ensures that the operation respects the minimum USD value and token amount constraints.
    /// @param tokenId The identifier of the token to remove liquidity from.
    /// @param burnLP The amount of LP tokens to burn in exchange for the underlying asset.
    /// @param minUsdValue The minimum USD value of tokens before fee deductions; 
    ///                    serves as primary protection against price movements.
    /// @param minTokenGet The minimum net amount of tokens to receive after all fees;
    ///                    guarantees the final output amount.
    /// @param expires The timestamp until which this transaction is valid; reverts if the current time is beyond this point.
    /// @param priceUpdateData The array of price update data from Pyth oracle.
    /// @return tokenAmount The amount of the underlying asset returned to the user.
    function removeLiquidity(
        uint8 tokenId,
        uint256 burnLP,
        uint256 minUsdValue,
        uint256 minTokenGet,
        uint256 expires,
        bytes[] calldata priceUpdateData
    ) external override ensure(expires) nonReentrant whenNotPaused nonZeroAmount(burnLP) payable returns (uint256) {
        _checkForTokenId(tokenId);
        checkCooldown(msg.sender);

        PythPriceHelper.updatePrices(pyth, priceUpdateData);
        _validateLPPriceAndDistributeFees();

        if (msg.sender == primaryMarketMaker) {
            ensureNotPartiallyPaused();
        }

        uint256 initialLPBalance = _callBalanceOf(address(liquidityToken), msg.sender);
        require(initialLPBalance >= burnLP, ErrorReporter.InsufficientBalance());

        (
            uint256 totalUSDValue,
            uint256 initialTokenUSDValue,
            uint256 tokenPrice,
            int32 tokenPriceExpo
        ) = proxyPyth.getReserves(tokenId, maxOracleAge, false);

        uint256 lpTotalSupply = _callLiquidityTokenTotalSupply();

        uint256 lpUSDValue = totalUSDValue * burnLP / lpTotalSupply;
        require(lpUSDValue >= minUsdValue, ErrorReporter.InsufficientUSDValue());

        uint256 nextTokenUSDValue = _safeSubtract(initialTokenUSDValue, lpUSDValue);

        uint256 tokenAmount = TokenValueCalculator.calcTokenShares(
            lpUSDValue,
            tokens[tokenId].decimals,
            tokenPrice,
            tokenPriceExpo
        );

        uint256 protocolFee = 0;
        if (lpTotalSupply == burnLP) {
            proxyPyth.resetPrice(0);
        } else {
            uint256 protocolFeeBps = getFeeBasisPoints(
                totalUSDValue,
                initialTokenUSDValue,
                nextTokenUSDValue,
                tokens[tokenId].targetWeight
            );
            protocolFee = tokenAmount.mulDivUp(protocolFeeBps, BASIS_POINTS_DIVISOR);
        }

        // checks for weight
        uint256 protocolFeeUSDValue = TokenValueCalculator.calcNormalizedValue(
            protocolFee,
            tokens[tokenId].decimals,
            tokenPrice,
            tokenPriceExpo
        );

        totalUSDValue -= lpUSDValue - protocolFeeUSDValue;
        nextTokenUSDValue += protocolFeeUSDValue;
        require(
            nextTokenUSDValue * totalWeight >= totalUSDValue * tokens[tokenId].lowerBoundWeight,
            ErrorReporter.TokenWeightExceeded()
        );

        // actual token transfers
        _callLiquidityTokenBurn(msg.sender, burnLP);

        IERC20 token = IERC20(tokens[tokenId].tokenAddress);

        uint256 adminTokenAmount = tokenAmount.mulDivUp(adminBurnLPFeeBps, BASIS_POINTS_DIVISOR);
        if (adminTokenAmount > 0) {
            token.safeTransfer(adminFeeRecipient, adminTokenAmount);
        }

        tokenAmount -= (adminTokenAmount + protocolFee);
        require(tokenAmount >= minTokenGet, ErrorReporter.InsufficientTokenAmount());
        token.safeTransfer(msg.sender, tokenAmount);

        if (msg.sender == primaryMarketMaker) {
            validateMarketMakerLPShare();
        }

        emit LiquidityRemoved(
            msg.sender,
            address(token),
            tokenAmount,
            lpUSDValue,
            totalUSDValue,
            protocolFee,
            burnLP,
            initialLPBalance - burnLP,
            lpTotalSupply - burnLP
        );

        _sync(tokenId);

        return tokenAmount;
    }

    /// @notice Collects fees from all registered limit order books (LOBs) and withdraws tokens.
    /// @dev Iterates through all LOBs, calls transferFees to collect fees, and withdraws tokens to the LPManager.
    function collectFees() external nonReentrant whenNotPaused {
        for (uint8 i = 0; i < lobs.length; ++i) {
            if (!lobs[i].isActive) {
                continue;
            }
            address payable lobAddress = payable(lobs[i].lobAddress);
            IOnchainCLOB lob = IOnchainCLOB(lobAddress);
            lob.transferFees();
            lob.withdrawTokens(true, 0, 0, false);
        }

        _syncAllTokens();
    }

    function getTokensCount() external view returns (uint256) {
        return tokens.length;
    }

    /// @notice Calculates the fee basis points for adding or removing liquidity based on the target weight of the token.
    /// @dev This function can return a reduced fee if the dynamic fees are enabled and the next token value is closer
    ///      to the target than the initial token value, or it can increase the fee if the next token value is further from the target.
    /// @param totalValue The total USD value of all tokens in the liquidity pool.
    /// @param initialTokenValue The USD value of the token before the liquidity event.
    /// @param nextTokenValue The USD value of the token after the liquidity event.
    /// @param targetTokenWeight The target weight of the token in the pool.
    /// @return The calculated fee basis points.
    function getFeeBasisPoints(
        uint256 totalValue,
        uint256 initialTokenValue,
        uint256 nextTokenValue,
        uint16 targetTokenWeight
    ) public view returns (uint256) {
        uint256 _feeBasisPoints = feeBasisBps;
        uint256 _taxBasisPoints = taxBasisBps;

        if (!dynamicFeesEnabled) {
            return _feeBasisPoints;
        }

        uint256 targetTokenValue = totalValue * targetTokenWeight / totalWeight;
        if (targetTokenValue == 0) {
            return _feeBasisPoints;
        }

        uint256 initialDiff = _absDiff(initialTokenValue, targetTokenValue);
        uint256 nextDiff = _absDiff(nextTokenValue, targetTokenValue);

        if (nextDiff < initialDiff) {
            uint256 rebateBps = initialDiff.mulDiv(_taxBasisPoints, targetTokenValue);
            return _safeSubtract(_feeBasisPoints, rebateBps);
        }

        uint256 averageDiff = (initialDiff + nextDiff) / 2;
        if (averageDiff > targetTokenValue) {
            averageDiff = targetTokenValue;
        }
        uint256 taxBps = averageDiff.mulDiv(_taxBasisPoints, targetTokenValue);
        return _feeBasisPoints + taxBps;
    }

    /// @notice Checks if the cooldown period has passed for the given account.
    /// @dev This function reverts if the cooldown duration has not yet passed since the last liquidity was added.
    ///      If the cooldown duration is set to zero, the check is bypassed.
    /// @param account The address of the account to check the cooldown for.
    function checkCooldown(address account) public view {
        uint256 cachedCooldownDuration = cooldownDuration;

        if (cachedCooldownDuration == 0) {
            return;
        }
        require(
            block.timestamp - lastAddedAt[account] >= cachedCooldownDuration,
            ErrorReporter.CooldownDurationNotYetPassed()
        );
    }

    /// @notice Fetches the latest price of a token using the oracle, ensuring it's not older than maxOracleAge.
    /// @param tokenId The index of the token in the tokens array.
    /// @return price The latest price of the token scaled by the price exponent.
    /// @return priceExpo The exponent to scale the token price for normalization.
    function getPriceOf(uint8 tokenId) override(IProxyLOB, ProxyLOB) public view returns (uint256, int32) {
        _checkForTokenId(tokenId);

        PythStructs.Price memory pythPrice = pyth.getPriceNoOlderThan(
            tokens[tokenId].oraclePriceId,
            maxOracleAge
        );

        require(pythPrice.price > 0, ErrorReporter.NonPositivePrice());
        uint256 normalizedPrice = uint256(uint64(pythPrice.price));

        // Price confidence interval check
        require(
            ORACLE_REL_CONF_DIVISOR * pythPrice.conf <= tokens[tokenId].oracleConfRel * normalizedPrice,
            ErrorReporter.OracleConfTooHigh()
        );

        return (normalizedPrice, pythPrice.expo);
    }

    /// @notice Changes the state of a limit order book (LOB) on the exchange and updates token information.
    /// @dev Emits a LobChanged event with the parameters of the change.
    /// @param lobAddress The address of the limit order book on the exchange.
    /// @param isActive Indicates whether the limit order book is active.
    ///                 Changing `isActive` to false deactivates the LOB, preventing new orders and 
    ///                 making `claimOrder` unreachable. Ensure all open orders are claimed before deactivation. 
    ///                 If not, the LOB must be reactivated to claim them.
    /// @param tokenIdX The identifier of token X in the tokens array.
    /// @param tokenIdY The identifier of token Y in the tokens array.
    /// @param maxOrderDistanceBps The maximum allowed distance, in basis points, 
    ///                            between the order price and the oracle price; this value is uncapped.
    ///                            Special case: uint16.max (65535) disables price control checks.
    function changeLob(
        address lobAddress,
        bool isActive,
        uint8 tokenIdX,
        uint8 tokenIdY,
        uint16 maxOrderDistanceBps
    ) external onlyOwner {
        _checkForZeroAddress(lobAddress);

        uint8 i;
        for (i = 0; i < lobs.length; ++i) {
            if (lobs[i].lobAddress == lobAddress) {
                lobs[i].isActive = isActive;
                lobs[i].maxOrderDistanceBps = maxOrderDistanceBps;

                break;
            }
        }

        if (i == lobs.length) {
            // check token ids
            (
                ,
                ,
                address tokenX,
                address tokenY,
                ,
                ,
                ,
                ,
                ,
                ,
                ,
                ,
            ) = IOnchainCLOB(payable(lobAddress)).getConfig();        

            require(tokens[tokenIdX].tokenAddress == tokenX, ErrorReporter.WrongTokenId());
            require(tokens[tokenIdY].tokenAddress == tokenY, ErrorReporter.WrongTokenId());

            // adding new lob info
            require(lobs.length < type(uint8).max, ErrorReporter.MaxLobsReached());

            lobs.push(LobInfo({
                lobAddress: lobAddress,
                isActive: isActive,
                tokenIdX: tokenIdX,
                tokenIdY: tokenIdY,
                maxOrderDistanceBps: maxOrderDistanceBps
            }));

            IOnchainCLOB(payable(lobAddress)).setTraderConfig(false, true, false);
        } else {
            if (!isActive) {
                // When deactivating the pair, reset LOB contract allowances to zero
                _callApprove(tokens[lobs[i].tokenIdX].tokenAddress, lobAddress, 0);
                _callApprove(tokens[lobs[i].tokenIdY].tokenAddress, lobAddress, 0);
            }
        }

        emit LobChanged(
            i,
            lobAddress,
            isActive,
            tokenIdX,
            tokenIdY,
            maxOrderDistanceBps
        );
    }

    /// @notice Approves a specific LOB (Limit Order Book) to spend tokens on behalf of the contract
    /// @dev Only callable by the contract owner. Validates both LOB and token existence/activity before approval
    /// @param lobId The identifier of the LOB in the lobs array
    /// @param tokenId The identifier of the token to be approved in the tokens array
    /// @param value The amount of tokens to approve for spending
    function approveForLOB(uint8 lobId, uint8 tokenId, uint256 value) external onlyOwner {
        _checkLOB(lobId);
        _checkForTokenId(tokenId);
        _checkForActive(tokenId);

        address lobAddress = lobs[lobId].lobAddress;
        require(
            (lobs[lobId].tokenIdX == tokenId) || (lobs[lobId].tokenIdY == tokenId),
            ErrorReporter.WrongTokenId()
        );

        _callApprove(tokens[tokenId].tokenAddress, lobAddress, value);
    }

    /// @notice Validates if the primary market maker holds sufficient LP tokens share.
    /// @dev Checks if market maker's LP share meets the minimum required percentage when enabled.
    function validateMarketMakerLPShare() public view {
        if (!marketMakerLPShareEnabled) {
            return;
        }

        uint256 lpTotalSupply = _callLiquidityTokenTotalSupply();
        uint256 marketMakerLpShare = _callBalanceOf(address(liquidityToken), primaryMarketMaker);

        require(
            marketMakerLpShare * BASIS_POINTS_DIVISOR >= lpTotalSupply * marketMakerLPShareBps,
            ErrorReporter.InsufficientMarketMakerLPShare()
        );
    }

    /// @notice Ensures that the contract is not partially paused.
    function ensureNotPartiallyPaused() override(ILPManager, ProxyLOB) public view {
        require(!slashingAvailableStatus, ErrorReporter.PartiallyPaused());
    }

    /// @notice Returns true if the contract is paused, and false otherwise.
    /// @dev Override to resolve ambiguity between ILPManager and PausableUpgradeable interfaces.
    function paused() public view override(ILPManager, PausableUpgradeable) returns (bool) {
        return super.paused();
    }

    /// @notice Adds a new yield vault to the contract.
    /// @param vaultAddress Address of the ERC-4626 compliant vault.
    /// @param tokenId identifier of the token this vault accepts.
    function addYieldVault(
        address vaultAddress,
        uint8 tokenId
    ) external onlyOwner {
        _checkForZeroAddress(vaultAddress);
        _checkForTokenId(tokenId);

        // Ensure tokenId is correct.
        IERC4626 yieldVault = IERC4626(vaultAddress);
        require(tokens[tokenId].tokenAddress == yieldVault.asset(), ErrorReporter.InvalidVaultAsset());

        uint256 yieldVaultsCount = yieldVaults.length;
        require(yieldVaultsCount < type(uint8).max, ErrorReporter.MaxVaultsReached());

        // Ensure vault doesn't already exist.
        for (uint8 i = 0; i < yieldVaultsCount; ++i) {
            require(yieldVaults[i].vaultAddress != vaultAddress, ErrorReporter.VaultAlreadyExists());
        }

        yieldVaults.push(VaultInfo({
            vaultAddress: vaultAddress,
            tokenId: tokenId,
            isActive: true
        }));

        emit YieldVaultAdded(
            uint8(yieldVaultsCount),  // this cast is safe since we checked yieldVaultsCount < type(uint8).max
            vaultAddress,
            tokenId
        );
    }

    /// @notice Changes activation status of a yield vault.
    /// @param yieldVaultId Identifier of the vault to modify.
    /// @param newIsActive New activation status (true = active, false = inactive)
    function changeYieldVaultStatus(
        uint8 yieldVaultId,
        bool newIsActive
    ) external onlyOwner nonReentrant {
        require(yieldVaultId < yieldVaults.length, ErrorReporter.WrongYieldVaultId());

        if (yieldVaults[yieldVaultId].isActive == newIsActive) {
            return;
        }

        VaultInfo memory vaultInfo = yieldVaults[yieldVaultId];
        vaultInfo.isActive = newIsActive;
        yieldVaults[yieldVaultId] = vaultInfo;

        if (!newIsActive) {
            // We are disabling the vault.
            _withdrawVault(yieldVaultId);
        }

        emit YieldVaultStatusChanged(yieldVaultId, newIsActive);
    }

    /// @notice Deposits assets into a yield vault.
    /// @param yieldVaultId Identifier of the target vault.
    /// @param assets Amount of assets to deposit directly.
    /// @param shares Amount of shares to deposit (converted to assets)
    /// @param expires Timestamp when operation expires.
    function depositToYieldVault(
        uint8 yieldVaultId,
        uint256 assets,
        uint256 shares,
        uint256 expires
    ) external ensure(expires) nonReentrant whenNotPaused {
        _checkDepositor(msg.sender);

        require(yieldVaultId < yieldVaults.length, ErrorReporter.WrongYieldVaultId());
        VaultInfo memory vaultInfo = yieldVaults[yieldVaultId];
        require(vaultInfo.isActive, ErrorReporter.VaultDisabled());

        address yieldVaultAddress = vaultInfo.vaultAddress;
        uint8 tokenId = vaultInfo.tokenId;
        address tokenAddress = tokens[tokenId].tokenAddress;

        IERC4626 yieldVault = IERC4626(yieldVaultAddress);

        uint256 totalAssets = assets;
        if (shares > 0) {
            totalAssets += yieldVault.convertToAssets(shares);
        }

        _callApprove(tokenAddress, yieldVaultAddress, totalAssets);
        uint256 depositedShares = yieldVault.deposit(totalAssets, address(this));
        _callApprove(tokenAddress, yieldVaultAddress, 0);

        _updateVaultAndTokenDeposits(yieldVaultId, tokenId, yieldVault);

        emit YieldVaultDeposited(
            yieldVaultId,
            totalAssets,
            depositedShares,
            msg.sender
        );
    }

    /// @notice Withdraws assets from a yield vault.
    /// @param yieldVaultId Identifier of the target vault.
    /// @param assets Amount of assets to withdraw (converted to shares)
    /// @param shares Amount of shares to redeem directly.
    /// @param expires Timestamp when operation expires.
    function withdrawFromYieldVault(
        uint8 yieldVaultId,
        uint256 assets,
        uint256 shares,
        uint256 expires
    ) external ensure(expires) nonReentrant whenNotPaused {
        _checkDepositor(msg.sender);

        require(yieldVaultId < yieldVaults.length, ErrorReporter.WrongYieldVaultId());
        VaultInfo memory vaultInfo = yieldVaults[yieldVaultId];
        require(vaultInfo.isActive, ErrorReporter.VaultDisabled());

        address yieldVaultAddress = vaultInfo.vaultAddress;
        uint8 tokenId = vaultInfo.tokenId;

        IERC4626 yieldVault = IERC4626(yieldVaultAddress);

        uint256 totalShares = shares;
        if (assets > 0) {
            totalShares += yieldVault.previewWithdraw(assets);
        }

        uint256 redeemedAssets = _callRedeem(yieldVault, totalShares);

        _updateVaultAndTokenDeposits(yieldVaultId, tokenId, yieldVault);

        emit YieldVaultRedeemed(
            yieldVaultId,
            redeemedAssets,
            totalShares,
            msg.sender
        );
    }

    /// @notice Synchronizes the deposit state of all yield vaults and updates total token deposits.
    function syncYieldVaultDeposits() public {
        uint256 totalTokens = tokens.length;
        uint256[] memory localTokenDeposits = new uint256[](totalTokens);

        VaultInfo memory vaultInfo;
        uint256 yieldVaultsCount = yieldVaults.length;
        for (uint8 yieldVaultId = 0; yieldVaultId < yieldVaultsCount; ++yieldVaultId) {
            vaultInfo = yieldVaults[yieldVaultId];
            if (!vaultInfo.isActive) {
                continue;
            }

            IERC4626 yieldVault = IERC4626(vaultInfo.vaultAddress);
            uint8 tokenId = vaultInfo.tokenId;

            uint256 actualTotalDeposit = _getVaultDeposit(yieldVault);
            vaultTotalDeposits[yieldVaultId] = actualTotalDeposit;

            localTokenDeposits[tokenId] += actualTotalDeposit;
        }

        for (uint8 i = 0; i < totalTokens; ++i) {
            tokenDeposits[i] = localTokenDeposits[i];
        }

        lastVaultSyncedAt = block.timestamp.toUint64();
        emit VaultSynced(block.timestamp);

        _syncAllTokens();
    }

    /// @notice Updates the status of a flashloaner address
    /// @dev Only callable by the contract owner. Updates the flashloaners mapping to enable/disable a flashloaner
    /// @param flashloaner The address of the flashloaner to update
    /// @param isActive Boolean flag indicating whether the flashloaner should be active (true) or inactive (false)
    function changeFlashLoaner(address flashloaner, bool isActive) external onlyOwner {
        bool oldStatus = flashloaners[flashloaner];
        if (oldStatus == isActive) {
            return;
        }

        flashloaners[flashloaner] = isActive;

        emit FlashLoanerChanged(
            flashloaner,
            isActive
        );
    }

    /// @notice Returns the maximum flash loan amount available for a token.
    /// @dev Implements IERC3156FlashLender interface.
    ///      Returns 0 if flash loans are disabled.
    ///      For active tokens, returns the current contract balance.
    /// @param token The address of the token to be borrowed.
    /// @return uint256 The maximum amount of tokens available for flash loan.
    function maxFlashLoan(
        address token
    ) external view returns (uint256) {
        if (!(_isFlashLoanAvailable() && _isTokenAvailableForFlashLoan(token))) {
            return 0;
        }
        return _callBalanceOf(token, address(this));
    }

    /// @notice Calculates the fee for a flash loan.
    /// @dev Implements IERC3156FlashLender interface.
    ///      The fee is calculated as a percentage using flashloanFeeBps.
    ///      Reverts if flash loans are disabled (in _flashFee).
    /// @param token The address of the token to be borrowed (unused parameter required by ERC-3156).
    /// @param amount The amount of tokens to be borrowed.
    /// @return uint256 The fee amount in tokens that will be charged for the flash loan.
    function flashFee(address token, uint256 amount) external view returns (uint256) {
        return _flashFee(token, amount);
    }

    /// @notice Executes a flash loan operation according to ERC-3156 standard.
    /// @dev The receiver must implement IERC3156FlashBorrower interface.
    /// @param receiver The contract receiving the tokens and handling the flash loan.
    /// @param token The address of the token to be flash borrowed.
    /// @param amount The amount of tokens to be borrowed (must be > 0).
    /// @param data Arbitrary data to be passed to the receiver's callback function.
    /// @return bool Returns true if the flash loan was executed successfully.
    function flashLoan(
        IERC3156FlashBorrower receiver,
        address token,
        uint256 amount,
        bytes calldata data
    ) external nonReentrant whenNotPaused nonZeroAmount(amount) returns (bool) {
        uint256 fee = _flashFee(token, amount);
        IERC20(token).safeTransfer(address(receiver), amount);
        
        require(
            IERC3156FlashBorrower(receiver).onFlashLoan(
                msg.sender, token, amount, fee, data
            ) == keccak256("ERC3156FlashBorrower.onFlashLoan"),
            ErrorReporter.InvalidFlashLoanCallback()
        );
        
        IERC20(token).safeTransferFrom(address(receiver), address(this), amount + fee);
        
        emit FlashLoan(address(receiver), token, amount, fee);
        
        // Success was checked in _isTokenAvailableForFlashLoan function.
        (, uint8 tokenId) = getTokenId(token);
        _sync(tokenId);

        return true;
    }

    /// @notice Calculates the fee for a flash loan.
    function _flashFee(address token, uint256 amount) internal view returns (uint256) {
        require(_isFlashLoanAvailable(), ErrorReporter.FlashLoanUnavailable());
        require(_isTokenAvailableForFlashLoan(token), ErrorReporter.InvalidFlashLoanToken());
        return amount.mulDivUp(flashloanFeeBps, BASIS_POINTS_DIVISOR);
    }

    /// @notice Checks if a token is available for flash loans.
    /// @dev Returns false if token is not registered or inactive.
    /// @param token Address of the token.
    /// @return bool True if the token is supported and active.
    function _isTokenAvailableForFlashLoan(address token) internal view returns (bool) {
        (bool success, uint8 tokenId) = getTokenId(token);

        if (!success) {
            return false;
        }

        return tokens[tokenId].isActive;
    }

    /// @notice Updates the total deposits for both yield vault and its associated token.
    /// @param yieldVaultId The identifier of the yield vault to update.
    /// @param tokenId The identifier of the token associated with the yield vault.
    /// @param yieldVault The IERC4626 vault interface to query current deposit value.
    function _updateVaultAndTokenDeposits(
        uint8 yieldVaultId,
        uint8 tokenId,
        IERC4626 yieldVault
    ) internal {
        uint256 previousTotalDeposit = vaultTotalDeposits[yieldVaultId];
        uint256 actualTotalDeposit = _getVaultDeposit(yieldVault);
        vaultTotalDeposits[yieldVaultId] = actualTotalDeposit;

        uint256 newTokenDeposits = tokenDeposits[tokenId];
        unchecked {
            newTokenDeposits -= previousTotalDeposit;
        }
        tokenDeposits[tokenId] = newTokenDeposits + actualTotalDeposit;
    }

    /// @notice Returns the shares (balance) in the yield vault.
    function _getVaultShares(IERC4626 yieldVault) internal view returns (uint256) {
        return _callBalanceOf(address(yieldVault), address(this));
    }

    /// @notice Returns the total amount of tokens deposited in the yield vault.
    function _getVaultDeposit(IERC4626 yieldVault) internal view returns (uint256) {
        uint256 shares = _getVaultShares(yieldVault);
        return yieldVault.convertToAssets(shares);
    }

    /// @notice Withdraws all assets from yield vault and updates accounting.
    /// @param yieldVaultId identifier of the vault to withdraw from.
    function _withdrawVault(uint8 yieldVaultId) internal {
        VaultInfo memory vaultInfo = yieldVaults[yieldVaultId];

        IERC4626 yieldVault = IERC4626(vaultInfo.vaultAddress);
        uint256 actualTotalShares = _getVaultShares(yieldVault);
        _callRedeem(yieldVault, actualTotalShares);

        uint256 previousTotalDeposit = vaultTotalDeposits[yieldVaultId];
        vaultTotalDeposits[yieldVaultId] = 0;
        unchecked {
            tokenDeposits[vaultInfo.tokenId] -= previousTotalDeposit;
        }
    }

    /// @notice Synchronizes yield vault deposits if maximum delay time has passed.
    function _syncYieldVaultDepositsIfNeeded() internal {
        uint256 delay;
        unchecked {
            delay = block.timestamp - lastVaultSyncedAt;
        }
        if (delay >= maxVaultSyncDelay) {
            syncYieldVaultDeposits();
        }
    }

    /// @dev Retrieves total USD value of the reserves.
    /// @return totalUSDValue The total USD value of all tokens in the contract.
    function _getTotalValueOfReserves() internal view returns (uint256 totalUSDValue) {
        for (uint8 i = 0; i < tokens.length; ++i) {
            (uint256 balance, uint256 orderAmount, uint256 depositAmount) = getTokenAllocation(i);
            uint256 currentTokenShares = balance + orderAmount + depositAmount;
            (uint256 currentTokenPrice, int32 currentTokenPriceExpo) = getPriceOf(i);

            uint8 currentTokenDecimals = tokens[i].decimals;
            uint256 currentTokenValue = TokenValueCalculator.calcNormalizedValue(
                currentTokenShares,
                currentTokenDecimals,
                currentTokenPrice,
                currentTokenPriceExpo
            );
            totalUSDValue += currentTokenValue;
        }
    }

    /// @notice Validates the existence and active status of a Limit Order Book (LOB).
    /// @dev Performs two checks: existence of LOB identifier and its active status.
    /// @param lobId The identifier of the limit order book to validate.
    function _checkLOB(uint8 lobId) override internal view {
        require(lobId < lobs.length, ErrorReporter.UnknownLob());
        require(lobs[lobId].isActive, ErrorReporter.LobDisabled());
    }

    /// @notice Validates if the provided address is an authorized trader (market maker).
    /// @dev Checks if the address is registered in the marketMakers mapping.
    /// @param trader The address to validate.
    function _checkTrader(address trader) override internal view {
        require(marketMakers[trader], ErrorReporter.InvalidTrader());
    }

    /// @notice Validates if the provided address is an authorized depositor.
    /// @dev Checks if the address is registered in the depositors mapping.
    /// @param depositor The address to validate.
    function _checkDepositor(address depositor) internal view {
        require(depositors[depositor], ErrorReporter.InvalidDepositor());
    }

    /// @notice Gets information about a LOB by its identifier.
    /// @dev Returns all relevant parameters for the specified Limit Order Book.
    /// @param lobId The identifier of the limit order book to query.
    /// @return lobAddress The contract address of the LOB.
    /// @return tokenIdX The identifier of the first token in the trading pair.
    /// @return tokenIdY The identifier of the second token in the trading pair.
    /// @return maxOrderDistanceBps The maximum order distance in basis points.
    function _getLobById(uint8 lobId) override internal view returns (
        address lobAddress,
        uint8 tokenIdX,
        uint8 tokenIdY,
        uint16 maxOrderDistanceBps
    ) {
        return (lobs[lobId].lobAddress, lobs[lobId].tokenIdX, lobs[lobId].tokenIdY, lobs[lobId].maxOrderDistanceBps);
    }

    /// @notice Retrieves the number of decimals for a given token.
    /// @dev Internal helper function used to get token decimals from storage.
    /// @param tokenId The identifier of the token in the tokens array.
    /// @return uint8 The number of decimals for the specified token.
    function _getTokenDecimalsById(uint8 tokenId) override internal view returns (uint8) {
        return tokens[tokenId].decimals;
    }

    /// @notice Calculates the absolute difference between two numbers without overflow checking.
    /// @dev Uses unchecked for gas optimization, safe because it subtracts smaller from larger.
    /// @param a First number to compare.
    /// @param b Second number to compare.
    /// @return The absolute difference between numbers |a - b|.
    function _absDiff(uint256 a, uint256 b) internal pure returns (uint256) {
        unchecked {
            return a > b ? a - b : b - a;
        }
    }

    /// @notice Safely subtracts two numbers, returning 0 if result would be negative.
    /// @dev Uses unchecked for gas optimization, safe because result is bounded by 0.
    /// @param a The number to subtract from.
    /// @param b The number to subtract.
    /// @return The result of a - b if a >= b, otherwise 0.
    function _safeSubtract(uint256 a, uint256 b) internal pure returns (uint256) {
        unchecked {
            return b <= a ? a - b : 0;
        }
    }

    /// @notice Ensures that only the owner can authorize smart contract upgrades.
    /// @dev This function is an override of the UUPS upgradeable pattern's _authorizeUpgrade function.
    /// It restricts upgrade authorization to the contract owner only.
    /// @param newImplementation The address of the new contract implementation to which the upgrade will occur.
    function _authorizeUpgrade(address newImplementation) internal override onlyOwner {}

    /// @notice Retrieves the address of the native GAS token used for transactions if enabled.
    /// @dev Returns the address of the token marked as the native GAS token within the tokens array.
    ///      Assumes that nativeTokenEnabled is a flag indicating the presence of a native GAS token and
    ///      nativeTokenTokenId is the index of the native GAS token in the tokens array.
    /// @return The address of the native GAS token if enabled, otherwise reverts.
    function _getGASTokenAddress() internal view returns (address) {
        require(nativeTokenEnabled && tokens[nativeTokenTokenId].isActive, ErrorReporter.NativeGasTokenDisabled());
        return tokens[nativeTokenTokenId].tokenAddress;
    }

    /// @notice Changes the slashing availability status.
    /// @param newStatus New status to set.
    /// @dev Emits SlashingAvailableStatusChanged event only if status actually changes.
    function _changeSlashingStatus(bool newStatus) internal {
        if (slashingAvailableStatus != newStatus) {
            slashingAvailableStatus = newStatus;
            emit SlashingAvailableStatusChanged(newStatus);
        }
    }

    /// @notice Validates LP token price and distributes performance fees.
    function _validateLPPriceAndDistributeFees() override internal {
        uint256 totalSupply = _callLiquidityTokenTotalSupply();
        if (totalSupply == 0) {
            return;
        }

        _syncYieldVaultDepositsIfNeeded();
        
        uint256 totalValue = _getTotalValueOfReserves();

        uint256 currentPrice = WAD.mulDivDown(totalValue, totalSupply);

        if (currentPrice > hwmLPPrice) {
            if (perfFeeBps > 0 && primaryMarketMaker != address(0x0)){
                uint256 deltaPrice;
                unchecked {
                    deltaPrice = currentPrice - hwmLPPrice;
                }
                uint256 hwmFeeLPTokens = totalSupply * deltaPrice * perfFeeBps / (currentPrice * BASIS_POINTS_DIVISOR);

                uint256 adminHwmFeeLPTokens = hwmFeeLPTokens * adminPerfFeeBps / BASIS_POINTS_DIVISOR;
                if (adminHwmFeeLPTokens > 0) {
                    _callLiquidityTokenMint(adminFeeRecipient, adminHwmFeeLPTokens);
                }

                uint256 mmHwmFeeLPTokens;
                unchecked {
                    mmHwmFeeLPTokens = hwmFeeLPTokens - adminHwmFeeLPTokens;
                }
                if (mmHwmFeeLPTokens > 0) {
                    _callLiquidityTokenMint(primaryMarketMaker, mmHwmFeeLPTokens);
                }

                emit PerformanceFeesDistributed(
                    currentPrice,
                    hwmLPPrice,
                    adminHwmFeeLPTokens,
                    mmHwmFeeLPTokens,
                    totalSupply
                );
            }

            hwmLPPrice = currentPrice.toUint96();
        }

        if (!proxyPyth.validateAndResetPriceIfNeeded(currentPrice, priceValidityPeriod, baseMultiplier, maxAllowedPriceDeviation)) {
            _changeSlashingStatus(true);
        }
    }

    /// @notice Emits a Sync event with the current token balance and reserves for a given token identifier.
    /// @param tokenId The identifier of the token to sync.
    /// @dev This internal function is called after operations that modify token balances or reserves
    ///      to keep the event log updated with the latest state.
    function _sync(uint8 tokenId) internal override {
        address tokenAddress = tokens[tokenId].tokenAddress;
        (uint256 balance, uint256 orderAmount, uint256 depositAmount) = getTokenAllocation(tokenId);
        emit Sync(
            tokenAddress,
            balance,
            orderAmount,
            depositAmount
        );
        uint256 totalAssets = balance + orderAmount + depositAmount;

        if (address(balancesConsumer) != address(0x0)) {
            try balancesConsumer.updateTotalAssets(tokenId, totalAssets) {} catch {}
        }
    }

    /// @notice Packs a large number into 32-bit binary floating-point format.
    /// @dev Uses 24 bits for mantissa, 8 bits for binary exponent. Lossy compression.
    /// @param number Number to pack (0 to ~3.8e85)
    /// @return packed 32-bit value in mantissa|exponent format.
    function _packFP32(uint256 number) internal pure returns(uint256) {
        uint256 e = 0;
        uint256 m = number;
        while (m > type(uint24).max) {
            m >>= 1;
            e += 1;
        }
        return uint32(m | (e << 24));
    }

    /// @notice Synchronizes the state of all tokens in the system.
    function _syncAllTokens() internal {
        for (uint8 i = 0; i < tokens.length; ++i) {
            _sync(i);
        }
    }

    /// @notice Checks if the operation has not expired.
    /// @param expires The expiration timestamp to check against.
    function _checkExpired(uint256 expires) internal view {
        require(block.timestamp <= expires, ErrorReporter.Expired());
    }

    /// @notice Ensures that the amount is greater than zero.
    /// @param amount The amount to validate.
    function _checkNonZeroAmount(uint256 amount) internal pure {
        require(amount > 0, ErrorReporter.ZeroAmount());
    }

    /// @notice Checks if flash loan is available for the current caller (msg.sender)
    /// @dev Returns true if flash loans are enabled and either:
    ///      - public flash loans are allowed, or
    ///      - caller is in the `flashloaners` whitelist
    /// @return bool True if flash loan is available for the caller.
    function _isFlashLoanAvailable() internal view returns (bool) {
        return (
            isFlashloanEnabled
            &&
            (isPublicFlashloansAllowed || flashloaners[msg.sender])
        );
    }

    /// @notice Validates that fee basis points don't exceed maximum allowed value.
    /// @param feeBps The fee basis points to validate.
    function _checkFeeBps(uint256 feeBps) internal pure {
        require(feeBps <= MAX_FEE_BPS, ErrorReporter.FeeBpsExceedsMaximum());
    }

    /// @notice Checks that the address is not zero address.
    /// @param _address The address to validate.
    function _checkForZeroAddress(address _address) internal pure {
        require(_address != address(0), ErrorReporter.ZeroAddress());
    }

    /// @notice Validates that token identifier exists in the collection.
    /// @param tokenId The token identifier to validate.
    function _checkForTokenId(uint256 tokenId) internal view {
        require(tokenId < tokens.length, ErrorReporter.WrongTokenId());
    }

    /// @notice Validates that token identifier is not disabled.
    /// @param tokenId The token identifier to validate.
    function _checkForActive(uint256 tokenId) internal view {
        require(tokens[tokenId].isActive, ErrorReporter.TokenDisabled());
    }

    /// @notice Approves token spending for a spender address.
    /// @param token ERC20 token address.
    /// @param spender Address to grant allowance to.
    /// @param value Allowance amount (in token units).
    function _callApprove(address token, address spender, uint256 value) internal {
        IERC20(token).approve(spender, value);
    }

    /// @notice Retrieves the balance of an account for a given token.
    /// @param token The address of the token to check the balance of.
    /// @param account The address of the account to check the balance of.
    /// @return The balance of the account for the given token.
    function _callBalanceOf(address token, address account) internal view returns (uint256) {
        return IERC20(token).balanceOf(account);
    }

    /// @notice Redeems shares from a yield vault.
    /// @param yieldVault ERC4626 vault contract.
    /// @param shares Amount of shares to redeem.
    /// @return assetsReceived Actual amount of assets received from redemption
    function _callRedeem(
        IERC4626 yieldVault,
        uint256 shares
    ) internal returns (uint256 assetsReceived) {
        if (shares > 0) {
            assetsReceived = yieldVault.redeem(shares, address(this), address(this));
        }
    }

    /// @notice Retrieves the total supply of the liquidity token.
    /// @return The total supply of the liquidity token.
    function _callLiquidityTokenTotalSupply() internal view returns (uint256) {
        return liquidityToken.totalSupply();
    }

    /// @notice Burns a specified amount of liquidity tokens from an account.
    /// @param account The address of the account to burn tokens from.
    /// @param value The amount of tokens to burn.
    function _callLiquidityTokenBurn(address account, uint256 value) internal {
        liquidityToken.burn(account, value);
    }

    /// @notice Mints a specified amount of liquidity tokens to an account.
    /// @param account The address of the account to mint tokens to.
    /// @param value The amount of tokens to mint.
    function _callLiquidityTokenMint(address account, uint256 value) internal {
        liquidityToken.mint(account, value);
    }
}
