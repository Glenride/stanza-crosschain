// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {LicenseSplitter} from "../src/LicenseSplitter.sol";
import {LicenseRegistry} from "../src/LicenseRegistry.sol";

contract MockUSDC {
    mapping(address => uint256) public balanceOf;

    function mint(address to, uint256 amount) external {
        balanceOf[to] += amount;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        require(balanceOf[msg.sender] >= amount, "insufficient");
        balanceOf[msg.sender] -= amount;
        balanceOf[to] += amount;
        return true;
    }
}

contract LicenseSplitterTest is Test {
    LicenseRegistry registry;
    LicenseSplitter splitter;
    MockUSDC usdc;

    address relayer = address(0xBEEF);
    address treasury = address(0x7EA5);
    address scholar = address(0x5C01);
    bytes32 workId = keccak256("work-1");
    bytes32 proofHash = keccak256("license-1");

    function setUp() public {
        registry = new LicenseRegistry(relayer);
        usdc = new MockUSDC();
        splitter = new LicenseSplitter(relayer, treasury, address(usdc), address(registry));
        registry.registerWork(workId, scholar, "ipfs://work-1");
    }

    function testSplitReadTierOneDollar() public {
        // $1 Read tier = 1_000_000 micro-USDC -> scholar 0.60, treasury 0.40
        usdc.mint(address(splitter), 1_000_000);
        vm.prank(relayer);
        splitter.split(workId, proofHash, 1_000_000);
        assertEq(usdc.balanceOf(scholar), 600_000);
        assertEq(usdc.balanceOf(treasury), 400_000);
        assertEq(usdc.balanceOf(address(splitter)), 0);
    }

    function testSplitCommercialTier() public {
        // $150 Commercial = 150_000_000 -> scholar 90, treasury 60
        usdc.mint(address(splitter), 150_000_000);
        vm.prank(relayer);
        splitter.split(workId, proofHash, 150_000_000);
        assertEq(usdc.balanceOf(scholar), 90_000_000);
        assertEq(usdc.balanceOf(treasury), 60_000_000);
    }

    function testOnlyRelayer() public {
        usdc.mint(address(splitter), 1_000_000);
        vm.expectRevert(LicenseSplitter.NotRelayer.selector);
        splitter.split(workId, proofHash, 1_000_000);
    }

    function testReplayProtection() public {
        usdc.mint(address(splitter), 2_000_000);
        vm.startPrank(relayer);
        splitter.split(workId, proofHash, 1_000_000);
        vm.expectRevert(LicenseSplitter.AlreadySplit.selector);
        splitter.split(workId, proofHash, 1_000_000);
        vm.stopPrank();
    }

    function testUnknownWorkReverts() public {
        usdc.mint(address(splitter), 1_000_000);
        vm.prank(relayer);
        vm.expectRevert(LicenseSplitter.UnknownWork.selector);
        splitter.split(keccak256("nope"), proofHash, 1_000_000);
    }

    function testInsufficientBalanceReverts() public {
        vm.prank(relayer);
        vm.expectRevert(LicenseSplitter.InsufficientBalance.selector);
        splitter.split(workId, proofHash, 1_000_000);
    }
}
