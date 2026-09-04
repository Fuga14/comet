// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.15;

import "../IPriceFeed.sol";
import "../IERC20NonStandard.sol";
import "../CometMainInterface.sol";
import "./AssetListDecoder.sol";
import { IAssetListRegistry } from "../interfaces/asset-list/IAssetListRegistry.sol";

/**
 * @title Asset List Registry
 * @notice The single source of truth for a market's collateral list, shared by Comet and the
 *         liquidation module. Its address is stable, so updating a collateral config no longer
 *         requires redeploying either of them.
 * @dev The list is not held in storage. It is encoded into the runtime bytecode of a data contract
 *      (SSTORE2) and only the address of that contract lives in storage, so an update is one CREATE
 *      plus one SSTORE, and a read is one SLOAD plus an EXTCODECOPY. Consumers that inherit
 *      AssetListDecoder should read `assetsPointer()` once and decode locally rather than calling
 *      `getAssetInfo` per asset.
 *
 *      Update rules, enforced on chain:
 *        - the list may only grow; entries are never removed
 *        - the asset address at a given index may never change
 *
 *      Both exist because the index of an asset is the bit position of that asset in every account's
 *      `UserBasic.assetsIn`. Reordering or removing an entry would silently rebind the collateral of
 *      every existing borrower to a different token. Everything else about an entry (price feed,
 *      factors, supply cap) may be updated; de-listing is done by zeroing the factors.
 * @author Compound
 */
contract AssetListRegistry is AssetListDecoder, IAssetListRegistry {
    /// @dev The max number of assets, bounded by the width of UserBasic.assetsIn plus UserBasic._reserved
    uint8 internal constant MAX_ASSETS_FOR_ASSET_LIST = 24;

    /// @dev The decimals required for a price feed
    uint8 internal constant PRICE_FEED_DECIMALS = 8;

    /// @dev The max number of decimals the base token can have
    uint8 internal constant MAX_BASE_DECIMALS = 18;

    /// @dev The scale for base tracking accrual; the base token must not be coarser than this
    uint64 internal constant BASE_ACCRUAL_SCALE = 1e6;

    /// @dev The max value for a collateral factor (1)
    uint64 internal constant MAX_COLLATERAL_FACTOR = ASSET_FACTOR_SCALE;

    /// @notice The account allowed to update the list; expected to be the same timelock that owns the Configurator
    address public override governor;

    /// @notice The contract whose bytecode holds the current packed asset list
    address public override assetsPointer;

    /// @notice The market's base token
    address public override immutable baseToken;

    /// @notice The scale of the base token (10 ** decimals)
    uint64 public override immutable baseScale;

    /// @notice The number of decimals of the base token
    uint8 public override immutable decimals;

    /**
     * @notice The price feed for the base token
     * @dev Mutable so a deprecated or migrated feed can be replaced by governance without redeploying
     *      Comet. Everything else about the base asset is fixed for the life of the market: positions
     *      are denominated in it, so the token itself and its scale can never change.
     */
    address public override baseTokenPriceFeed;

    constructor(
        address governor_,
        address baseToken_,
        address baseTokenPriceFeed_,
        CometConfiguration.AssetConfig[] memory assetConfigs
    ) {
        if (governor_ == address(0) || baseToken_ == address(0)) revert CometMainInterface.ZeroAddress();

        uint8 baseDecimals = IERC20NonStandard(baseToken_).decimals();
        if (baseDecimals > MAX_BASE_DECIMALS) revert CometMainInterface.BadDecimals();
        uint64 baseScale_ = uint64(10 ** baseDecimals);
        if (baseScale_ < BASE_ACCRUAL_SCALE) revert CometMainInterface.BadDecimals();

        governor = governor_;
        baseToken = baseToken_;
        decimals = baseDecimals;
        baseScale = baseScale_;

        _setBaseTokenPriceFeed(baseTokenPriceFeed_);
        _writeAssetList(assetConfigs);
    }

    modifier onlyGovernor() {
        if (msg.sender != governor) revert CometMainInterface.Unauthorized();
        _;
    }

    /**
     * @notice Replace the asset list
     * @dev The new list must contain every currently listed asset, at its current index, in order.
     *      Appending new assets is allowed; changing the feed, factors or supply cap of an existing
     *      asset is allowed; removing or reordering is not.
     * @param assetConfigs The full new list, including the unchanged prefix
     */
    function setAssetList(CometConfiguration.AssetConfig[] memory assetConfigs) external override onlyGovernor {
        address oldPointer = assetsPointer;
        uint8 oldNumAssets = _numAssets(oldPointer);

        if (assetConfigs.length < oldNumAssets) revert AssetListShrunk();
        for (uint8 i; i < oldNumAssets; ) {
            if (assetConfigs[i].asset != _assetAddress(oldPointer, i)) revert AssetIndexReused(i);
            unchecked { i++; }
        }

        _writeAssetList(assetConfigs);
    }

    /**
     * @notice Replace the base token's price feed
     * @dev Comet and the liquidation module read the feed through this registry on every use, so the
     *      new feed takes effect immediately for both. Mispricing the base asset mass-liquidates the
     *      market, so this is a risk parameter change, not a config edit.
     * @param newPriceFeed The new base token price feed
     */
    function setBaseTokenPriceFeed(address newPriceFeed) external override onlyGovernor {
        _setBaseTokenPriceFeed(newPriceFeed);
    }

    /**
     * @notice Transfer the right to update the list
     */
    function transferGovernor(address newGovernor) external override onlyGovernor {
        if (newGovernor == address(0)) revert CometMainInterface.ZeroAddress();
        emit GovernorTransferred(governor, newGovernor);
        governor = newGovernor;
    }

    /**
     * @notice Everything a collateral walk needs from the registry, in one call
     * @dev Consumers that iterate the asset list — the collateralization check, the seizure plan —
     *      should call this once per operation instead of reading the pointer, the scale and the base
     *      price separately. Note that this reads the base price feed, so it reverts if that feed is
     *      broken; callers that do not need the base price should use the individual getters.
     */
    function getMarketInfo() external override view returns (MarketInfo memory) {
        address pointer = assetsPointer;
        return MarketInfo({
            assetsPointer: pointer,
            numAssets: _numAssets(pointer),
            baseScale: baseScale,
            basePrice: _getPrice(baseTokenPriceFeed)
        });
    }

    /**
     * @notice The number of assets currently listed
     */
    function numAssets() external override view returns (uint8) {
        return _numAssets(assetsPointer);
    }

    /**
     * @notice Get the i-th asset info, according to the order they were passed in originally
     * @dev Kept so the liquidation module and the dex adapters keep working through IAssetList.
     *      In-protocol consumers should inherit AssetListDecoder and decode the blob locally.
     */
    function getAssetInfo(uint8 i) external override view returns (ICometData.AssetInfo memory) {
        return _readAsset(assetsPointer, i);
    }

    /**
     * @notice Get every asset info in a single copy
     */
    function getAssetInfos() external override view returns (ICometData.AssetInfo[] memory) {
        return _readAssets(assetsPointer);
    }

    /**
     * @notice Determine the asset info of the asset that matches the given address
     */
    function getAssetInfoByAddress(address asset) external override view returns (ICometData.AssetInfo memory) {
        return _findAsset(assetsPointer, asset);
    }

    /**
     * @dev Check and set the base token price feed
     */
    function _setBaseTokenPriceFeed(address newPriceFeed) internal {
        if (newPriceFeed == address(0)) revert CometMainInterface.ZeroAddress();
        if (IPriceFeed(newPriceFeed).decimals() != PRICE_FEED_DECIMALS) revert CometMainInterface.BadDecimals();

        emit BaseTokenPriceFeedUpdated(baseTokenPriceFeed, newPriceFeed);
        baseTokenPriceFeed = newPriceFeed;
    }

    /**
     * @dev Validate, pack and deploy the list as the bytecode of a fresh data contract
     */
    function _writeAssetList(CometConfiguration.AssetConfig[] memory assetConfigs) internal {
        uint256 n = assetConfigs.length;
        if (n > MAX_ASSETS_FOR_ASSET_LIST) revert CometMainInterface.TooManyAssets();

        // Zero-initialized, so byte 0 is already the STOP opcode
        bytes memory blob = new bytes(DATA_OFFSET + n * ASSET_SIZE);

        for (uint256 i; i < n; ) {
            (uint256 word_a, uint256 word_b) = _packAsset(assetConfigs[i]);
            assembly ("memory-safe") {
                // blob data starts at blob+0x20; asset i starts DATA_OFFSET + i*ASSET_SIZE into it
                let dst := add(add(blob, 0x20), add(1, mul(i, 64)))
                mstore(dst, word_a)
                mstore(add(dst, 0x20), word_b)
            }
            unchecked { i++; }
        }

        // Init code that returns `blob` as the runtime code of the deployed contract:
        //   61 <len>  PUSH2 len
        //   80        DUP1
        //   600a      PUSH1 10          (offset of the payload within this init code)
        //   3d        RETURNDATASIZE    (0, cheaper than PUSH1 0)
        //   39        CODECOPY          memory[0..len] = initCode[10..10+len]
        //   3d        RETURNDATASIZE    (0)
        //   f3        RETURN            return memory[0..len]
        bytes memory initCode = abi.encodePacked(hex"61", uint16(blob.length), hex"80600a3d393df3", blob);

        address pointer;
        assembly ("memory-safe") {
            pointer := create(0, add(initCode, 0x20), mload(initCode))
        }
        if (pointer == address(0)) revert DataContractDeploymentFailed();

        emit AssetListUpdated(assetsPointer, pointer, uint8(n));
        assetsPointer = pointer;
    }

    /**
     * @dev Checks and gets the packed asset info for storage in 2 variables
     * - in first variable, the asset address is stored in the lower 160 bits (address can be interpreted as uint160),
     *      the borrow collateral factor in the next 16 bits,
     *      the liquidate collateral factor in the next 16 bits,
     *      and the liquidation factor in the next 16 bits
     * - in the second variable, the price feed address is stored in the lower 160 bits,
     *      the asset decimals in the next 8 bits,
     *      and the supply cap in the next 64 bits
     * @param assetConfig The asset configuration to pack
     * @return The packed asset info
     */
    function _packAsset(CometConfiguration.AssetConfig memory assetConfig) internal view returns (uint256, uint256) {
        address asset = assetConfig.asset;
        address priceFeed = assetConfig.priceFeed;
        uint8 decimals_ = assetConfig.decimals;

        // Short-circuit if asset is nil
        if (asset == address(0)) {
            return (0, 0);
        }

        // Sanity check price feed and asset decimals
        if (IPriceFeed(priceFeed).decimals() != PRICE_FEED_DECIMALS) revert CometMainInterface.BadDecimals();
        if (IERC20NonStandard(asset).decimals() != decimals_) revert CometMainInterface.BadDecimals();

        // Sanity checks for factors ordering: BCF < LCF < LF <= MAX_COLLATERAL_FACTOR
        if (assetConfig.borrowCollateralFactor >= assetConfig.liquidateCollateralFactor && assetConfig.borrowCollateralFactor != 0)
            revert CometMainInterface.BorrowCFTooLarge();
        if (assetConfig.liquidateCollateralFactor >= assetConfig.liquidationFactor && assetConfig.liquidateCollateralFactor != 0)
            revert CometMainInterface.LiquidateCFTooLarge();
        if (assetConfig.liquidationFactor > MAX_COLLATERAL_FACTOR) revert CometMainInterface.LiqPenaltyTooHigh();

        // Valid collateral factor configurations:
        //  1. Both BCF and LCF are 0 => collateral is fully de-listed
        //  2. borrowCF=0, liquidateCF>0 => soft de-list (no new borrows, controlled liquidation wind-down)
        //  3. Both non-zero, properly ordered => active collateral
        //  4. Liquidation penalty (LF) can be set to 0 only with BCF and LCF set to 0, meaning non-liquidatable asset
        // Invalid: borrowCF>0, liquidateCF=0 => reverts (borrow power without liquidation coverage)

        unchecked {
            // Keep 4 decimals for each factor
            uint64 descale = ASSET_FACTOR_SCALE / 1e4;
            uint16 borrowCollateralFactor = uint16(assetConfig.borrowCollateralFactor / descale);
            uint16 liquidateCollateralFactor = uint16(assetConfig.liquidateCollateralFactor / descale);
            uint16 liquidationFactor = uint16(assetConfig.liquidationFactor / descale);

            // safety checks duplicate sanity checks on original values to ensure no values skewing after descaling and type conversion
            if (borrowCollateralFactor >= liquidateCollateralFactor && borrowCollateralFactor != 0) revert CometMainInterface.BorrowCFTooLarge();
            if (liquidateCollateralFactor >= liquidationFactor && liquidateCollateralFactor != 0) revert CometMainInterface.LiquidateCFTooLarge();

            // Keep whole units of asset for supply cap
            uint64 supplyCap = uint64(assetConfig.supplyCap / (10 ** decimals_));

            uint256 word_a = (uint160(asset) << 0 |
                              uint256(borrowCollateralFactor) << 160 |
                              uint256(liquidateCollateralFactor) << 176 |
                              uint256(liquidationFactor) << 192);
            uint256 word_b = (uint160(priceFeed) << 0 |
                              uint256(decimals_) << 160 |
                              uint256(supplyCap) << 168);

            return (word_a, word_b);
        }
    }
}
