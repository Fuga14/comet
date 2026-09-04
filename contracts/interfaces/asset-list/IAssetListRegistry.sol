// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.15;

import { ICometData } from "../ICometData.sol";
import { CometConfiguration } from "../../CometConfiguration.sol";
import { IAssetListRegistryErrors } from "./IAssetListRegistryErrors.sol";
import { IAssetListRegistryEvents } from "./IAssetListRegistryEvents.sol";

/**
 * @title Asset List Registry Interface
 * @notice The read and write surface of a market's collateral list.
 * @dev Function documentation is maintained in the registry implementation contract.
 * @author Compound
 */
interface IAssetListRegistry is IAssetListRegistryErrors, IAssetListRegistryEvents {
    /**
     * @notice Everything a collateral walk needs from the registry, in one call.
     * @param assetsPointer The data contract holding the packed asset list.
     * @param numAssets The number of assets in that list.
     * @param baseScale The scale of the base token.
     * @param basePrice The current base token price, scaled by PRICE_SCALE.
     */
    struct MarketInfo {
        address assetsPointer;
        uint8 numAssets;
        uint64 baseScale;
        uint256 basePrice;
    }

    /// @notice Batched read for consumers that walk the asset list; fetches the base price too.
    function getMarketInfo() external view returns (MarketInfo memory);

    /// @notice The account allowed to update the list.
    function governor() external view returns (address);

    /// @notice The market's base token.
    function baseToken() external view returns (address);

    /// @notice The price feed for the base token.
    function baseTokenPriceFeed() external view returns (address);

    /// @notice The scale of the base token (10 ** decimals).
    function baseScale() external view returns (uint64);

    /// @notice The number of decimals of the base token.
    function decimals() external view returns (uint8);

    /// @notice The contract whose bytecode holds the current packed asset list.
    function assetsPointer() external view returns (address);

    /// @notice The number of assets currently listed.
    function numAssets() external view returns (uint8);

    /// @notice The i-th asset info, in the order the assets were listed.
    function getAssetInfo(uint8 i) external view returns (ICometData.AssetInfo memory);

    /// @notice Every asset info, indexed by offset.
    function getAssetInfos() external view returns (ICometData.AssetInfo[] memory);

    /// @notice The asset info of the asset matching the given address.
    function getAssetInfoByAddress(address asset) external view returns (ICometData.AssetInfo memory);

    /// @notice Replace the asset list. Append-only: existing indexes keep their asset.
    function setAssetList(CometConfiguration.AssetConfig[] memory assetConfigs) external;

    /// @notice Replace the base token's price feed.
    function setBaseTokenPriceFeed(address newPriceFeed) external;

    /// @notice Transfer the right to update the list.
    function transferGovernor(address newGovernor) external;
}
