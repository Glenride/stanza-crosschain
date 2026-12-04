// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script} from "forge-std/Script.sol";
import {LicenseSplitter} from "../src/LicenseSplitter.sol";

/// Deploy LicenseSplitter to Base mainnet.
///   forge script script/DeployLicenseSplitter.s.sol --rpc-url https://mainnet.base.org --broadcast --private-key $DEPLOYER_KEY
/// Constructor args are fixed to the live record:
///   relayer  = MPC-derived relayer (stanza_glenride.near, ethereum-1)
///   treasury = STANZA treasury Safe
///   usdc     = USDC on Base
///   registry = LicenseRegistry (live)
contract DeployLicenseSplitter is Script {
    address constant RELAYER = 0x4D538abf011e0885a6f87667Db466837B10b49f9;
    address constant TREASURY = 0x0f166D7631350dE1F9c4190dEA4fAE9565B19231;
    address constant USDC = 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;
    address constant REGISTRY = 0x3407bBf34488AC73B85B7f32463b1913Fcf9eA00;

    function run() external returns (LicenseSplitter splitter) {
        vm.startBroadcast();
        splitter = new LicenseSplitter(RELAYER, TREASURY, USDC, REGISTRY);
        vm.stopBroadcast();
    }
}
