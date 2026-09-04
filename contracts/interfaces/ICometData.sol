// SPDX-License-Identifier: BUSL-1.1
pragma solidity =0.8.15;

/**
 * @title Comet Data
 * @author Woof
 * @notice Data structures used in the Comet
 * @custom:security-contact dmitriy@woof.software
 */
interface ICometData {
    // 512 bits total = 2 slots
    struct TotalsBasic {
        // 1st slot
        uint64 baseSupplyIndex;
        uint64 baseBorrowIndex;
        uint64 trackingSupplyIndex;
        uint64 trackingBorrowIndex;
        // 2nd slot
        uint104 totalSupplyBase;
        uint104 totalBorrowBase;
        uint40 lastAccrualTime;
        uint8 pauseFlags;
    }

    struct TotalsCollateral {
        uint128 totalSupplyAsset;
        uint128 _reserved;
    }

    struct UserBasic {
        int104 principal;
        uint64 baseTrackingIndex;
        uint64 baseTrackingAccrued;
        uint16 assetsIn;
        uint8 _reserved;
    }

    struct UserCollateral {
        uint128 balance;
        uint128 _reserved;
    }

    struct LiquidatorPoints {
        uint32 numAbsorbs;
        uint64 numAbsorbed;
        uint128 approxSpend;
        uint32 _reserved;
    }

    /**
     * @notice Which collateral factor gates the price lookup for an asset.
     * @dev Borrow      - an asset with borrowCollateralFactor == 0 has no borrowing power.
     *      Liquidation - an asset with liquidateCollateralFactor == 0 does not count toward the
     *                    liquidation threshold. These are different sets: a soft de-listed asset
     *                    (borrowCF == 0, liquidateCF > 0) is skipped for Borrow and priced for
     *                    Liquidation, which is what lets it wind down instead of vanishing.
     */
    enum PriceMode { Borrow, Liquidation }

    struct AssetInfo {
        uint8 offset;
        address asset;
        address priceFeed;
        uint64 scale;
        uint64 borrowCollateralFactor;
        uint64 liquidateCollateralFactor;
        uint64 liquidationFactor;
        uint128 supplyCap;
        /**
         * @notice The asset's current price, or zero if it was not worth pricing.
         * @dev Populated only by the mode-aware read. Plain reads that do not need a price leave it
         *      at zero rather than paying for an oracle call, so never treat a zero here as a market
         *      price - it means either "not priced" or "does not count for this mode".
         */
        uint256 price;
    }
}