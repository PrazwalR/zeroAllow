// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Test, Vm} from "forge-std/Test.sol";
import {VmSafe} from "forge-std/Vm.sol";
import {ZeroAllowSeal} from "../src/ZeroAllowSeal.sol";
import {ZeroAllowHook} from "../src/ZeroAllowHook.sol";
import {ZeroAllowLib} from "../src/ZeroAllowLib.sol";
import {MockERC20, VulnerableRouter} from "../src/mocks/Mocks.sol";

struct PackedUserOperation {
    address sender;
    uint256 nonce;
    bytes initCode;
    bytes callData;
    bytes32 accountGasLimits;
    uint256 preVerificationGas;
    bytes32 gasFees;
    bytes paymasterAndData;
    bytes signature;
}

struct Execution {
    address target;
    uint256 value;
    bytes callData;
}

interface IEntryPoint07 {
    function handleOps(PackedUserOperation[] calldata ops, address payable beneficiary) external;
    function getUserOpHash(PackedUserOperation calldata op) external view returns (bytes32);
    function getNonce(address sender, uint192 key) external view returns (uint256);
}

interface IKernel33 {
    function initialize(
        bytes21 root,
        address hook,
        bytes calldata validatorData,
        bytes calldata hookData,
        bytes[] calldata initConfig
    ) external;
    function execute(bytes32 mode, bytes calldata ec) external payable;
    function executeUserOp(PackedUserOperation calldata op, bytes32 hash) external payable;
    function executeFromExecutor(bytes32 mode, bytes calldata ec) external payable returns (bytes[] memory);
    function installModule(uint256 moduleType, address module, bytes calldata initData) external payable;
    function changeRootValidator(bytes21 root, address hook, bytes calldata validatorData, bytes calldata hookData)
        external
        payable;
    function accountId() external view returns (string memory);
}

interface IKernelFactory {
    function createAccount(bytes calldata data, bytes32 salt) external payable returns (address);
}

contract KernelExecutor {
    function onInstall(bytes calldata) external {}

    function run(address account, bytes32 mode, bytes calldata ec) external {
        IKernel33(account).executeFromExecutor(mode, ec);
    }
}

contract KernelTest is Test {
    bytes32 constant BATCH = bytes32(uint256(1) << 248);
    address constant ENTRY_POINT = 0x0000000071727De22E5E9d8BAf0edAc6f37da032;
    address constant SENDER_CREATOR = 0xEFC2c1444eBCC4Db75e7613d20C6a62fF67A167C;
    address constant KERNEL = 0xd6CEDDe84be40893d153Be9d467CD6aD37875b28;
    address constant FACTORY = 0x2577507b78c2008Ff367261CB6285d44ba5eF2E9;
    address constant ECDSA = 0x845ADb2C711129d4f3966735eD98a9F09fC4cE57;
    bytes32 constant OP_EVENT = keccak256("UserOperationEvent(bytes32,address,address,uint256,bool,uint256,uint256)");
    bytes32 constant OP_REVERT = keccak256("UserOperationRevertReason(bytes32,address,uint256,bytes)");

    IEntryPoint07 ep = IEntryPoint07(ENTRY_POINT);
    ZeroAllowSeal seal;
    ZeroAllowHook hook;
    VulnerableRouter router;
    MockERC20 usdc;
    MockERC20 weth;
    KernelExecutor executor;
    address ecdsa2 = makeAddr("ecdsa2");
    uint256 ownerKey = 0xa11ce;
    address bundler = makeAddr("bundler");
    address attacker = address(0xbad);
    uint256 salt;

    function setUp() public {
        string memory json = vm.readFile(string.concat(vm.projectRoot(), "/../vectors/kernel.json"));
        vm.etch(ENTRY_POINT, vm.parseJsonBytes(json, ".entryPoint"));
        vm.etch(SENDER_CREATOR, vm.parseJsonBytes(json, ".senderCreator"));
        vm.etch(KERNEL, vm.parseJsonBytes(json, ".kernel"));
        vm.etch(FACTORY, vm.parseJsonBytes(json, ".factory"));
        vm.etch(ECDSA, vm.parseJsonBytes(json, ".ecdsaValidator"));
        vm.etch(ecdsa2, ECDSA.code);
        assertEq(IKernel33(KERNEL).accountId(), "kernel.advanced.v0.3.3");
        seal = new ZeroAllowSeal(address(0), address(0));
        hook = new ZeroAllowHook(address(seal), address(0));
        router = new VulnerableRouter();
        executor = new KernelExecutor();
        usdc = new MockERC20("USD Coin", "USDC");
        weth = new MockERC20("Wrapped Ether", "WETH");
        usdc.mint(address(router), 1_000_000e18);
        weth.mint(address(router), 1_000_000e18);
    }

    function _root(address validator) internal pure returns (bytes21) {
        return bytes21(abi.encodePacked(uint8(1), validator));
    }

    function _account(address rootHook, bytes[] memory initConfig) internal returns (address a) {
        bytes memory init = abi.encodeCall(
            IKernel33.initialize, (_root(ECDSA), rootHook, abi.encodePacked(vm.addr(ownerKey)), "", initConfig)
        );
        a = IKernelFactory(FACTORY).createAccount(init, bytes32(++salt));
        vm.deal(a, 10 ether);
        usdc.mint(a, 1_000e18);
    }

    function _execute(Execution[] memory xs) internal pure returns (bytes memory) {
        return abi.encodeCall(IKernel33.execute, (BATCH, abi.encode(xs)));
    }

    function _hooked(Execution[] memory xs) internal pure returns (bytes memory) {
        return abi.encodePacked(IKernel33.executeUserOp.selector, _execute(xs));
    }

    function _op(address account, bytes memory callData) internal view returns (PackedUserOperation memory op) {
        op = PackedUserOperation({
            sender: account,
            nonce: ep.getNonce(account, 0),
            initCode: "",
            callData: callData,
            accountGasLimits: bytes32((uint256(2_000_000) << 128) | 3_000_000),
            preVerificationGas: 100_000,
            gasFees: bytes32((uint256(1 gwei) << 128) | 2 gwei),
            paymasterAndData: "",
            signature: ""
        });
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(ownerKey, ep.getUserOpHash(op));
        op.signature = abi.encodePacked(r, s, v);
    }

    function _send(PackedUserOperation memory op) internal returns (bool ok, bytes memory reason, bytes32 hash) {
        PackedUserOperation[] memory ops = new PackedUserOperation[](1);
        ops[0] = op;
        hash = ep.getUserOpHash(op);
        vm.recordLogs();
        vm.prank(bundler, bundler);
        ep.handleOps(ops, payable(bundler));
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != ENTRY_POINT || logs[i].topics.length < 2 || logs[i].topics[1] != hash) continue;
            if (logs[i].topics[0] == OP_EVENT) (, ok,,) = abi.decode(logs[i].data, (uint256, bool, uint256, uint256));
            if (logs[i].topics[0] == OP_REVERT) (, reason) = abi.decode(logs[i].data, (uint256, bytes));
        }
    }

    function _x(address t, bytes memory d) internal pure returns (Execution memory) {
        return Execution(t, 0, d);
    }

    function _approve(uint256 v) internal view returns (bytes memory) {
        return abi.encodeWithSelector(0x095ea7b3, address(router), v);
    }

    function _swap(address to) internal view returns (bytes memory) {
        return abi.encodeCall(VulnerableRouter.swapExactIn, (address(usdc), address(weth), 100e18, 0, to));
    }

    function _leaky(address a) internal view returns (Execution[] memory xs) {
        xs = new Execution[](2);
        xs[0] = _x(address(usdc), _approve(type(uint256).max));
        xs[1] = _x(address(router), _swap(a));
    }

    function _bracket(address a) internal view returns (Execution[] memory xs) {
        xs = new Execution[](3);
        xs[0] = _x(address(usdc), _approve(100e18));
        xs[1] = _x(address(router), _swap(a));
        xs[2] = _x(address(usdc), _approve(0));
    }

    function _open() internal view returns (bytes memory) {
        return abi.encodeWithSelector(ZeroAllowHook.Open.selector, 1, address(usdc), address(router), type(uint256).max);
    }

    function _drainable(address a) internal returns (bool) {
        vm.prank(attacker);
        try router.multicall(address(usdc), abi.encodeWithSelector(0x23b872dd, a, attacker, 1)) {
            return true;
        } catch {
            return false;
        }
    }

    function test_entry_point_init_code_deploys_the_canonical_v07() public {
        string memory json = vm.readFile(string.concat(vm.projectRoot(), "/../vectors/kernel.json"));
        bytes memory runtime = ENTRY_POINT.code;
        vm.etch(ENTRY_POINT, "");
        vm.etch(SENDER_CREATOR, "");
        bytes32 epSalt = 0x90d8084deab30c2a37c45e8d47f49f2f7965183cb6990a98943ef94940681de3;
        (bool ok,) = 0x4e59b44847b379578588920cA78FbF26c0B4956C.call(
            bytes.concat(epSalt, vm.parseJsonBytes(json, ".entryPointInit"))
        );
        assertTrue(ok);
        assertEq(keccak256(ENTRY_POINT.code), keccak256(runtime));
        assertEq(SENDER_CREATOR.code.length, 451);
    }

    function test_real_kernel_v33_user_ops_through_entry_point_v07() public {
        address a = _account(address(hook), new bytes[](0));

        (bool ok, bytes memory reason,) = _send(_op(a, _hooked(_leaky(a))));
        assertFalse(ok);
        assertEq(reason, _open());
        assertEq(usdc.allowance(a, address(router)), 0);

        (ok,,) = _send(_op(a, _hooked(_bracket(a))));
        assertTrue(ok);
        assertEq(usdc.allowance(a, address(router)), 0);
        assertEq(usdc.balanceOf(a), 900e18);
        assertFalse(_drainable(a));

        PackedUserOperation[] memory ops = new PackedUserOperation[](1);
        ops[0] = _op(a, _execute(_leaky(a)));
        vm.prank(bundler, bundler);
        vm.expectRevert();
        ep.handleOps(ops, payable(bundler));
    }

    function test_real_kernel_nested_execute_user_op_cannot_replay_an_unhooked_hash() public {
        address a = _account(address(0), new bytes[](0));
        Execution[] memory xs = new Execution[](1);
        xs[0] = _x(address(usdc), abi.encodeWithSelector(0xa9059cbb, a, 1));
        (bool ok,, bytes32 old) = _send(_op(a, _execute(xs)));
        assertTrue(ok);

        bytes memory adopt =
            abi.encodeCall(IKernel33.changeRootValidator, (_root(ecdsa2), address(hook), abi.encodePacked(vm.addr(ownerKey)), ""));
        (ok,,) = _send(_op(a, adopt));
        assertTrue(ok);

        (bool sent, bytes memory reason,) = _send(_op(a, _hooked(_leaky(a))));
        assertFalse(sent);
        assertEq(reason, _open());

        PackedUserOperation memory inner;
        inner.callData = abi.encodePacked(bytes4(0), _execute(_leaky(a)));
        bytes memory nested =
            abi.encodePacked(IKernel33.executeUserOp.selector, abi.encodeCall(IKernel33.executeUserOp, (inner, old)));
        (sent, reason,) = _send(_op(a, nested));
        assertFalse(sent);
        assertEq(reason, abi.encodeWithSelector(ZeroAllowHook.NestedUserOp.selector));
        assertEq(usdc.allowance(a, address(router)), 0);
        assertFalse(_drainable(a));
    }

    function test_real_kernel_executor_path() public {
        address a = _account(address(hook), new bytes[](0));
        bytes memory install = abi.encodeCall(
            IKernel33.installModule, (2, address(executor), abi.encodePacked(address(hook), abi.encode(bytes(""), bytes(""))))
        );
        (bool ok,,) = _send(_op(a, abi.encodePacked(IKernel33.executeUserOp.selector, install)));
        assertTrue(ok);

        vm.expectRevert(_open());
        executor.run(a, BATCH, abi.encode(_leaky(a)));
        executor.run(a, BATCH, abi.encode(_bracket(a)));
        assertEq(usdc.allowance(a, address(router)), 0);
        assertEq(usdc.balanceOf(a), 900e18);
        assertFalse(_drainable(a));
    }

    function testFuzz_parser_matches_what_real_kernel_executes(
        bytes[] memory datas,
        uint256[] memory values,
        uint256 at,
        uint256 v,
        bool corrupt
    ) public {
        bytes[] memory cfg = new bytes[](1);
        cfg[0] = abi.encodeCall(
            IKernel33.installModule, (2, address(executor), abi.encodePacked(address(0), abi.encode(bytes(""), bytes(""))))
        );
        address a = _account(address(0), cfg);
        uint256 n = datas.length % 5;
        Execution[] memory xs = new Execution[](n);
        for (uint256 i; i < n; ++i) {
            xs[i] = Execution(address(uint160(0x1000 + i)), i < values.length ? values[i] % 3 : 0, datas[i]);
        }
        bytes memory ec = abi.encode(xs);
        if (corrupt && ec.length >= 32) {
            uint256 w = (at % (ec.length / 32)) * 32 + 32;
            uint256 nv = v & 1 == 0 ? v : v % (ec.length + 96);
            assembly {
                mstore(add(ec, w), nv)
            }
        }
        (uint256 code, bytes memory vb) =
            ZeroAllowLib.virtualBlob(abi.encodeCall(IKernel33.executeFromExecutor, (BATCH, ec)));

        vm.startStateDiffRecording();
        try executor.run(a, BATCH, ec) {} catch {}
        VmSafe.AccountAccess[] memory acc = vm.stopAndReturnStateDiff();
        if (code != ZeroAllowLib.OK) return;
        uint256 k;
        bool ran;
        for (uint256 i; i < acc.length; ++i) {
            if (acc[i].accessor != a || acc[i].kind != VmSafe.AccountAccessKind.Call || acc[i].reverted) continue;
            ran = true;
            assertLt(k, ZeroAllowLib.count(vb), "kernel ran more calls than parsed");
            assertEq(uint160(acc[i].account), ZeroAllowLib.word(vb, k, 0));
            assertEq(acc[i].value, ZeroAllowLib.word(vb, k, 3));
            assertEq(acc[i].data.length, ZeroAllowLib.word(vb, k, 4));
            uint256 h = acc[i].data.length < 0xe0 ? acc[i].data.length : 0xe0;
            for (uint256 j; j < h; ++j) {
                assertEq(uint8(acc[i].data[j]), uint8(vb[0x20 + 0xa0 + k * 0x180 + j]));
            }
            ++k;
        }
        if (!corrupt && n > 0) assertTrue(ran, "well-formed batch did not run");
        if (ran) assertEq(k, ZeroAllowLib.count(vb), "kernel ran fewer calls than parsed");
    }
}
