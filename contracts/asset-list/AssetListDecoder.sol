// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.15;

import "../CometMainInterface.sol";
import "../IPriceFeed.sol";
import "../interfaces/ICometData.sol";

/**
 * @title Asset List Decoder
 * @notice Read side of the packed asset list. Stateless on purpose: it holds no storage and no
 *         immutables, so both Comet and the liquidation module can inherit it and decode the list
 *         locally instead of making one external call per asset.
 * @dev The list lives in the runtime bytecode of a data contract (SSTORE2) whose address is supplied
 *      by the caller. Layout of that bytecode:
 *
 *        byte 0                     : 0x00 (STOP) so the blob can never be executed
 *        bytes 1 + i*64  .. +32     : word_a of asset i
 *        bytes 1 + i*64 + 32 .. +32 : word_b of asset i
 *
 *      word_a : asset address (160) | borrowCF (16) | liquidateCF (16) | liquidationFactor (16)
 *      word_b : price feed (160)    | decimals (8)  | supplyCap in whole units (64)
 *
 *      Factors are stored descaled to 4 decimals and rescaled on read; see AssetListRegistry for the
 *      encoding side and the sanity checks applied before anything reaches the blob.
 * @author Compound
 */
abstract contract AssetListDecoder {
    /// @dev Bytes occupied by a single asset (two packed words)
    uint256 internal constant ASSET_SIZE = 64;

    /// @dev Offset of the first asset, past the leading STOP byte
    uint256 internal constant DATA_OFFSET = 1;

    /// @dev The scale for factors, duplicated here so the decoder stays free of Comet's inheritance chain
    uint64 internal constant ASSET_FACTOR_SCALE = 1e18;

    /**
     * @dev The current price from a feed, scaled by PRICE_SCALE
     *      The single definition of how this protocol prices an asset: Comet, the liquidation module
     *      and the registry all reach it through inheritance. A non-positive answer reverts rather
     *      than returning zero, so a broken feed can never be mistaken for a deliberate skip.
     */
    function _getPrice(address priceFeed) internal view returns (uint256) {
        (, int256 price, , , ) = IPriceFeed(priceFeed).latestRoundData();
        if (price <= 0) revert CometMainInterface.BadPrice();
        return uint256(price);
    }

    /**
     * @dev The number of assets held by the blob, derived from its code size
     */
    function _numAssets(address pointer) internal view returns (uint8) {
        return uint8((pointer.code.length - DATA_OFFSET) / ASSET_SIZE);
    }

    /**
     * @dev Read the i-th asset out of the blob and price it according to `mode`
     *
     *      This is the single definition of "which collateral factor decides whether an asset is
     *      worth pricing". A zero price means the asset does not count for this mode, so callers skip
     *      it without repeating the factor test. A feed that returns a non-positive answer reverts
     *      inside _getPrice, so a zero can never stand in for a broken oracle: a dead feed on an
     *      asset that counts fails the whole check rather than silently dropping the collateral out
     *      of the sum, and a dead feed on an asset that does not count is never touched at all.
     */
    function _readAsset(address pointer, uint8 i, ICometData.PriceMode mode) internal view returns (ICometData.AssetInfo memory asset) {
        asset = _readAsset(pointer, i);

        uint64 factor = mode == ICometData.PriceMode.Liquidation
            ? asset.liquidateCollateralFactor
            : asset.borrowCollateralFactor;

        if (factor != 0) asset.price = _getPrice(asset.priceFeed);
    }

    /**
     * @dev Read the i-th asset out of the blob
     */
    function _readAsset(address pointer, uint8 i) internal view returns (ICometData.AssetInfo memory) {
        if (i >= _numAssets(pointer)) revert CometMainInterface.BadAsset();
        (uint256 word_a, uint256 word_b) = _readWords(pointer, i);
        return _unpackAsset(i, word_a, word_b);
    }

    /**
     * @dev Read every asset out of the blob in a single copy. Callers that walk the whole list should
     *      use this instead of calling _readAsset in a loop.
     */
    function _readAssets(address pointer) internal view returns (ICometData.AssetInfo[] memory assets) {
        uint256 n = _numAssets(pointer);
        bytes memory blob = new bytes(n * ASSET_SIZE);
        assembly ("memory-safe") {
            extcodecopy(pointer, add(blob, 0x20), 1, mul(n, 64))
        }

        assets = new ICometData.AssetInfo[](n);
        for (uint256 i; i < n; ) {
            uint256 word_a;
            uint256 word_b;
            assembly ("memory-safe") {
                let src := add(add(blob, 0x20), mul(i, 64))
                word_a := mload(src)
                word_b := mload(add(src, 0x20))
            }
            assets[i] = _unpackAsset(uint8(i), word_a, word_b);
            unchecked { i++; }
        }
    }

    /**
     * @dev Determine the asset info of the asset that matches the given address. The whole list is
     *      copied once and scanned in memory, so the cost does not depend on the asset's position.
     */
    function _findAsset(address pointer, address asset) internal view returns (ICometData.AssetInfo memory) {
        uint256 n = _numAssets(pointer);
        bytes memory blob = new bytes(n * ASSET_SIZE);
        assembly ("memory-safe") {
            extcodecopy(pointer, add(blob, 0x20), 1, mul(n, 64))
        }

        for (uint256 i; i < n; ) {
            uint256 word_a;
            uint256 word_b;
            assembly ("memory-safe") {
                let src := add(add(blob, 0x20), mul(i, 64))
                word_a := mload(src)
                word_b := mload(add(src, 0x20))
            }
            // The asset address occupies the lower 160 bits of word_a
            if (address(uint160(word_a)) == asset) {
                return _unpackAsset(uint8(i), word_a, word_b);
            }
            unchecked { i++; }
        }

        revert CometMainInterface.BadAsset();
    }

    /**
     * @dev The address of asset `i` without decoding the rest of the entry
     */
    function _assetAddress(address pointer, uint8 i) internal view returns (address) {
        (uint256 word_a, ) = _readWords(pointer, i);
        return address(uint160(word_a));
    }

    /**
     * @dev The two packed words of asset `i`
     */
    function _readWords(address pointer, uint8 i) internal view returns (uint256 word_a, uint256 word_b) {
        assembly ("memory-safe") {
            // One asset is exactly 64 bytes, which is exactly the scratch space at 0x00..0x3f
            extcodecopy(pointer, 0x00, add(1, mul(i, 64)), 64)
            word_a := mload(0x00)
            word_b := mload(0x20)
        }
    }

    /**
     * @dev Decode the two packed words of asset `i` into an AssetInfo
     */
    function _unpackAsset(uint8 i, uint256 word_a, uint256 word_b) internal pure returns (ICometData.AssetInfo memory) {
        address asset = address(uint160(word_a & type(uint160).max));
        uint64 rescale = ASSET_FACTOR_SCALE / 1e4;
        uint64 borrowCollateralFactor = uint64(((word_a >> 160) & type(uint16).max) * rescale);
        uint64 liquidateCollateralFactor = uint64(((word_a >> 176) & type(uint16).max) * rescale);
        uint64 liquidationFactor = uint64(((word_a >> 192) & type(uint16).max) * rescale);

        address priceFeed = address(uint160(word_b & type(uint160).max));
        uint8 decimals_ = uint8(((word_b >> 160) & type(uint8).max));
        uint64 scale = uint64(10 ** decimals_);
        uint128 supplyCap = uint128(((word_b >> 168) & type(uint64).max) * scale);

        return ICometData.AssetInfo({
            price: 0,
            offset: i,
            asset: asset,
            priceFeed: priceFeed,
            scale: scale,
            borrowCollateralFactor: borrowCollateralFactor,
            liquidateCollateralFactor: liquidateCollateralFactor,
            liquidationFactor: liquidationFactor,
            supplyCap: supplyCap
         });
    }
}
