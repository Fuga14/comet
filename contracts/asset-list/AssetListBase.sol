// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.15;

import "../IPriceFeed.sol";
import "../IERC20NonStandard.sol";
import "../CometMainInterface.sol";
import "./AssetListDecoder.sol";
import { IAssetListRegistry } from "../interfaces/asset-list/IAssetListRegistry.sol";

/**
 * @title Comet's Asset List
 * @notice Everything Comet knows about its base asset and its collateral assets.
 * @dev The collateral list itself is not held here. It lives in the AssetListRegistry, a separately
 *      deployed contract with a stable address that Comet and the liquidation module both read, so a
 *      collateral config change no longer requires redeploying either of them. Only the registry's
 *      address is kept, as an immutable, so:
 *
 *        - Comet declares no new storage and the layout it shares with CometExt is untouched;
 *        - the immutable lives in the implementation's code, so nothing has to be seeded on the proxy.
 *
 *      Reads go through AssetListDecoder: the registry hands out the address of the data contract
 *      holding the packed list, and the decoding happens locally. Callers walking the whole list
 *      should fetch the pointer once and decode in a loop rather than calling getAssetInfo per asset.
 * @author Compound
 */
abstract contract AssetListBase is CometMainInterface, AssetListDecoder {
    /// @notice The address of the base token contract
    address public override immutable baseToken;

    /// @notice The scale for base token (must be less than 18 decimals)
    /// @dev uint64
    uint public override immutable baseScale;

    /// @notice The number of decimals for wrapped base token
    uint8 public override immutable decimals;

    /// @notice The registry holding this market's collateral list
    address public immutable assetListRegistry;

    constructor(address assetListRegistry_) {
        if (assetListRegistry_ == address(0)) revert ZeroAddress();

        IAssetListRegistry registry = IAssetListRegistry(assetListRegistry_);

        // The base asset is fixed for the life of the market, so it is copied into immutables here and
        // costs nothing to read. The base price feed is not: it stays on the registry and is read from
        // there, so governance can migrate a deprecated feed without redeploying Comet.
        assetListRegistry = assetListRegistry_;
        baseToken = registry.baseToken();
        baseScale = registry.baseScale();
        decimals = registry.decimals();
    }

    /**
     * @notice The address of the price feed for the base token
     */
    function baseTokenPriceFeed() override public view returns (address) {
        return IAssetListRegistry(assetListRegistry).baseTokenPriceFeed();
    }

    /**
     * @notice The address holding the asset list
     * @dev The liquidation module and the dex adapters read the list through IAssetList, which the
     *      registry implements.
     */
    function assetList() override external view returns (address) {
        return assetListRegistry;
    }

    /**
     * @notice The number of assets this market supports
     */
    function numAssets() override external view returns (uint8) {
        return _numAssets(_assetsPointer());
    }

    /**
     * @notice Get the i-th asset info, according to the order they were passed in originally
     * @param i The index of the asset info to get
     * @return The asset info object
     */
    function getAssetInfo(uint8 i) override public view returns (AssetInfo memory) {
        return _readAsset(_assetsPointer(), i);
    }

    /**
     * @notice Determine the asset info of the asset that matches the given address
     * @param asset The address of the collateral asset
     * @return The asset info object
     */
    function getAssetInfoByAddress(address asset) override public view returns (AssetInfo memory) {
        return _findAsset(_assetsPointer(), asset);
    }

    /**
     * @notice Get the current price from a feed
     * @param priceFeed The address of a price feed
     * @return The price, scaled by `PRICE_SCALE`
     */
    function getPrice(address priceFeed) override public view returns (uint256) {
        (, int price, , , ) = IPriceFeed(priceFeed).latestRoundData();
        if (price <= 0) revert BadPrice();
        return uint256(price);
    }

    /**
     * @dev The data contract holding the current packed list. One external call; fetch it once and
     *      reuse it when reading more than a single asset.
     */
    function _assetsPointer() internal view returns (address) {
        return IAssetListRegistry(assetListRegistry).assetsPointer();
    }
}
