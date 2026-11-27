// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {ZeroAllowSeal} from "../src/ZeroAllowSeal.sol";
import {ZeroAllowSafeGuard} from "../src/ZeroAllowSafeGuard.sol";
import {ZeroAllowLib} from "../src/ZeroAllowLib.sol";
import {MockERC20, VulnerableRouter} from "../src/mocks/Mocks.sol";

interface ISafe {
    function setup(
        address[] calldata owners,
        uint256 threshold,
        address to,
        bytes calldata data,
        address fallbackHandler,
        address paymentToken,
        uint256 payment,
        address paymentReceiver
    ) external;
    function execTransaction(
        address to,
        uint256 value,
        bytes calldata data,
        uint8 operation,
        uint256 safeTxGas,
        uint256 baseGas,
        uint256 gasPrice,
        address gasToken,
        address refundReceiver,
        bytes calldata signatures
    ) external payable returns (bool);
    function getTransactionHash(
        address to,
        uint256 value,
        bytes calldata data,
        uint8 operation,
        uint256 safeTxGas,
        uint256 baseGas,
        uint256 gasPrice,
        address gasToken,
        address refundReceiver,
        uint256 nonce
    ) external view returns (bytes32);
    function nonce() external view returns (uint256);
    function approveHash(bytes32 hash) external;
    function enableModule(address module) external;
    function setGuard(address guard) external;
    function setModuleGuard(address guard) external;
    function execTransactionFromModule(address to, uint256 value, bytes calldata data, uint8 operation)
        external
        returns (bool);
}

interface IProxyFactory {
    function createProxyWithNonce(address singleton, bytes calldata initializer, uint256 saltNonce)
        external
        returns (address);
}

contract FakeMultiSend {
    function multiSend(bytes calldata) external {
        MockERC20(address(0xc0ffee)).approve(address(0xbad), type(uint256).max);
    }
}

contract MultiSendHarness {
    function parse(bytes memory d) external view returns (uint256 code, bytes memory vb) {
        return ZeroAllowLib.multiSendBlob(d, address(this));
    }

    function run(address batcher, bytes calldata d) external {
        (bool ok,) = batcher.delegatecall(d);
        require(ok, "batch");
    }
}

contract SafeGuardTest is Test {
    string json;
    ZeroAllowSeal seal;
    ZeroAllowSafeGuard guard;
    VulnerableRouter router;
    MockERC20 usdc;
    MockERC20 weth;
    address owner = makeAddr("owner");
    address module = makeAddr("module");
    address attacker = address(0xbad);
    address fake;
    string[3] versions = ["v130", "v141", "v150"];
    address[3] callOnly = [
        0x40A2aCCbd92BCA938b02010E17A5b8929b49130D,
        0x9641d764fc13c8B624c04430C7356C1C7C8102e2,
        0xA83c336B20401Af773B6219BA5027174338D1836
    ];
    address[3] singletons = [
        0xd9Db270c1B5E3Bd161E8c8503c55cEABeE709552,
        0x41675C099F32341bf84BFc5382aF534df5C7461a,
        0xFf51A5898e281Db6DfC7855790607438dF2ca44b
    ];
    address[3] factories = [
        0xa6B71E26C5e0845f74c812102Ca7114b6a896AB2,
        0x4e1DCf7AD4e460CfD30791CCC4F9c8a4f820ec67,
        0x14F2982D601c9458F93bd70B218933A6f8165e7b
    ];
    uint256 salt;
    address[3] full = [
        0xA238CBeb142c10Ef7Ad8442C6D1f9E89e07e7761,
        0x38869bf66a61cF6bDB996A6aE40D5853Fd43B526,
        0x218543288004CD07832472D464648173c77D7eB7
    ];

    function setUp() public {
        json = vm.readFile(string.concat(vm.projectRoot(), "/../vectors/safe.json"));
        seal = new ZeroAllowSeal(address(0), address(0));
        guard = new ZeroAllowSafeGuard(address(seal), address(0));
        for (uint256 i; i < 3; ++i) {
            vm.etch(callOnly[i], _code(versions[i], "multiSendCallOnly"));
            vm.etch(full[i], _code(versions[i], "multiSend"));
            vm.etch(singletons[i], _code(versions[i], "safe"));
            vm.etch(factories[i], _code(versions[i], "proxyFactory"));
            assertTrue(guard.isBatcher(callOnly[i].codehash));
            assertTrue(guard.isBatcher(full[i].codehash));
        }
        fake = address(new FakeMultiSend());
        router = new VulnerableRouter();
        usdc = new MockERC20("USD Coin", "USDC");
        weth = new MockERC20("Wrapped Ether", "WETH");
        usdc.mint(address(router), 1_000_000e18);
        weth.mint(address(router), 1_000_000e18);
    }

    function _code(string memory v, string memory name) internal view returns (bytes memory) {
        return vm.parseJsonBytes(json, string.concat(".", v, ".", name));
    }

    function _safe(uint256 i) internal returns (ISafe safe) {
        address[] memory owners = new address[](1);
        owners[0] = owner;
        bytes memory init =
            abi.encodeCall(ISafe.setup, (owners, 1, address(0), "", address(0), address(0), 0, address(0)));
        safe = ISafe(IProxyFactory(factories[i]).createProxyWithNonce(singletons[i], init, ++salt));
        usdc.mint(address(safe), 1_000e18);
        _exec(safe, address(safe), abi.encodeCall(ISafe.setGuard, (address(guard))), 0);
    }

    function _sig() internal view returns (bytes memory) {
        return abi.encodePacked(uint256(uint160(owner)), uint256(0), uint8(1));
    }

    function _exec(ISafe safe, address to, bytes memory data, uint8 op) internal {
        vm.prank(owner);
        safe.execTransaction(to, 0, data, op, 0, 0, 0, address(0), address(0), _sig());
    }

    function _pack(address[] memory to, bytes[] memory data, uint8 op) internal pure returns (bytes memory p) {
        for (uint256 i; i < to.length; ++i) {
            p = abi.encodePacked(p, op, to[i], uint256(0), uint256(data[i].length), data[i]);
        }
    }

    function _ms(address[] memory to, bytes[] memory data) internal pure returns (bytes memory) {
        return abi.encodeWithSelector(0x8d80ff0a, _pack(to, data, 0));
    }

    function _approve(uint256 v) internal view returns (bytes memory) {
        return abi.encodeWithSelector(0x095ea7b3, address(router), v);
    }

    function _swap(address to, uint256 amt) internal view returns (bytes memory) {
        return abi.encodeCall(VulnerableRouter.swapExactIn, (address(usdc), address(weth), amt, 0, to));
    }

    function _leaky(address safe) internal view returns (address[] memory to, bytes[] memory data) {
        to = new address[](2);
        data = new bytes[](2);
        (to[0], data[0]) = (address(usdc), _approve(type(uint256).max));
        (to[1], data[1]) = (address(router), _swap(safe, 100e18));
    }

    function _bracket(address safe) internal view returns (address[] memory to, bytes[] memory data) {
        to = new address[](3);
        data = new bytes[](3);
        (to[0], data[0]) = (address(usdc), _approve(100e18));
        (to[1], data[1]) = (address(router), _swap(safe, 100e18));
        (to[2], data[2]) = (address(usdc), _approve(0));
    }

    function _open(uint256 v) internal view returns (bytes memory) {
        return abi.encodeWithSelector(ZeroAllowSafeGuard.Open.selector, 1, address(usdc), address(router), v);
    }

    function test_real_safe_versions_refuse_open_grants_and_pass_brackets() public {
        for (uint256 i; i < 3; ++i) {
            ISafe safe = _safe(i);
            vm.expectRevert(_open(type(uint256).max));
            _exec(safe, address(usdc), _approve(type(uint256).max), 0);

            (address[] memory to, bytes[] memory data) = _leaky(address(safe));
            vm.expectRevert(_open(type(uint256).max));
            _exec(safe, callOnly[i], _ms(to, data), 1);
            vm.expectRevert(_open(type(uint256).max));
            _exec(safe, full[i], _ms(to, data), 1);

            (to, data) = _bracket(address(safe));
            _exec(safe, callOnly[i], _ms(to, data), 1);
            _exec(safe, full[i], _ms(to, data), 1);
            assertEq(usdc.allowance(address(safe), address(router)), 0);
            assertEq(usdc.balanceOf(address(safe)), 800e18);

            vm.prank(attacker);
            vm.expectRevert(bytes("call"));
            router.multicall(address(usdc), abi.encodeWithSelector(0x23b872dd, address(safe), attacker, 1));
        }
    }

    function test_refuses_paths_the_parser_cannot_see() public {
        for (uint256 i; i < 3; ++i) {
            ISafe safe = _safe(i);
            (address[] memory to, bytes[] memory data) = _bracket(address(safe));
            bytes memory ms = _ms(to, data);

            vm.expectRevert(ZeroAllowSafeGuard.DelegateCall.selector);
            _exec(safe, fake, ms, 1);

            vm.expectRevert(ZeroAllowSafeGuard.DelegateCall.selector);
            _exec(safe, full[i], abi.encodeWithSelector(0x8d80ff0a, _pack(to, data, 1)), 1);

            vm.expectRevert(ZeroAllowSafeGuard.Unparseable.selector);
            _exec(safe, callOnly[i], abi.encodeWithSelector(0x8d80ff0a, bytes.concat(_pack(to, data, 0), hex"00")), 1);

            bytes memory moduleCall =
                abi.encodeCall(ISafe.execTransactionFromModule, (address(usdc), 0, _approve(type(uint256).max), 0));
            vm.expectRevert(ZeroAllowSafeGuard.SelfCall.selector);
            _exec(safe, address(safe), moduleCall, 0);
            to[1] = address(0);
            data[1] = moduleCall;
            vm.expectRevert(ZeroAllowSafeGuard.SelfCall.selector);
            _exec(safe, callOnly[i], _ms(to, data), 1);

            address copy = makeAddr(string.concat("copy", versions[i]));
            vm.etch(copy, callOnly[i].code);
            (to, data) = _bracket(address(safe));
            _exec(safe, copy, _ms(to, data), 1);

            _exec(safe, address(safe), abi.encodeCall(ISafe.setGuard, (address(0))), 0);
            _exec(safe, address(usdc), _approve(type(uint256).max), 0);
            assertEq(usdc.allowance(address(safe), address(router)), type(uint256).max);
        }
    }

    function test_batch_cannot_call_the_guard_to_reset_its_own_check() public {
        for (uint256 i; i < 3; ++i) {
            ISafe safe = _safe(i);
            address[] memory to = new address[](3);
            bytes[] memory data = new bytes[](3);
            (to[0], data[0]) = (address(guard), abi.encodeCall(ZeroAllowSafeGuard.checkAfterExecution, (bytes32(0), false)));
            (to[1], data[1]) = (address(usdc), _approve(type(uint256).max));
            (to[2], data[2]) = (
                address(guard),
                abi.encodeCall(
                    ZeroAllowSafeGuard.checkTransaction,
                    (address(weth), 0, "", 0, 0, 0, 0, address(0), address(0), "", owner)
                )
            );
            vm.expectRevert(ZeroAllowSafeGuard.GuardCall.selector);
            _exec(safe, callOnly[i], _ms(to, data), 1);
            vm.expectRevert(ZeroAllowSafeGuard.GuardCall.selector);
            _exec(safe, address(guard), data[0], 0);
            assertEq(usdc.allowance(address(safe), address(router)), 0);
        }
    }

    function test_nested_exec_transaction_checks_each_level() public {
        ISafe safe = _safe(1);
        uint256 n = safe.nonce();
        bytes memory inner = _ms(_one(address(usdc)), _oneData(_approve(type(uint256).max)));
        bytes32 h = safe.getTransactionHash(callOnly[1], 0, inner, 1, 0, 0, 0, address(0), address(0), n + 1);
        vm.prank(owner);
        safe.approveHash(h);
        bytes memory nested = abi.encodeCall(
            ISafe.execTransaction, (callOnly[1], 0, inner, 1, 0, 0, 0, address(0), address(0), _sig())
        );
        vm.expectRevert(bytes("GS013"));
        _exec(safe, address(safe), nested, 0);

        (address[] memory to, bytes[] memory data) = _bracket(address(safe));
        inner = _ms(to, data);
        h = safe.getTransactionHash(callOnly[1], 0, inner, 1, 0, 0, 0, address(0), address(0), n + 1);
        vm.prank(owner);
        safe.approveHash(h);
        nested = abi.encodeCall(
            ISafe.execTransaction, (callOnly[1], 0, inner, 1, 0, 0, 0, address(0), address(0), _sig())
        );
        to = new address[](3);
        data = new bytes[](3);
        (to[0], data[0]) = (address(usdc), abi.encodeWithSelector(0x095ea7b3, attacker, 5));
        (to[1], data[1]) = (address(safe), nested);
        (to[2], data[2]) = (address(usdc), abi.encodeWithSelector(0x095ea7b3, attacker, 0));
        _exec(safe, callOnly[1], _ms(to, data), 1);
        assertEq(safe.nonce(), n + 2);
        assertEq(usdc.allowance(address(safe), address(router)), 0);
        assertEq(usdc.allowance(address(safe), attacker), 0);
        assertEq(usdc.balanceOf(address(safe)), 900e18);
    }

    function test_v150_module_guard_covers_module_transactions() public {
        ISafe safe = _safe(2);
        _exec(safe, address(safe), abi.encodeCall(ISafe.enableModule, (module)), 0);
        _exec(safe, address(safe), abi.encodeCall(ISafe.setModuleGuard, (address(guard))), 0);

        vm.prank(module);
        vm.expectRevert(_open(type(uint256).max));
        safe.execTransactionFromModule(address(usdc), 0, _approve(type(uint256).max), 0);

        vm.prank(module);
        vm.expectRevert(ZeroAllowSafeGuard.DelegateCall.selector);
        safe.execTransactionFromModule(fake, 0, "", 1);

        (address[] memory to, bytes[] memory data) = _bracket(address(safe));
        vm.prank(module);
        assertTrue(safe.execTransactionFromModule(callOnly[2], 0, _ms(to, data), 1));
        assertEq(usdc.allowance(address(safe), address(router)), 0);
        assertEq(usdc.balanceOf(address(safe)), 900e18);
    }

    function test_modules_skip_the_transaction_guard_before_v150() public {
        ISafe safe = _safe(1);
        _exec(safe, address(safe), abi.encodeCall(ISafe.enableModule, (module)), 0);
        vm.prank(module);
        safe.execTransactionFromModule(address(usdc), 0, _approve(type(uint256).max), 0);
        assertEq(usdc.allowance(address(safe), address(router)), type(uint256).max);
    }

    function test_interfaces_and_gas() public {
        assertTrue(guard.supportsInterface(0xe6d7a83a));
        assertTrue(guard.supportsInterface(0x58401ed8));
        assertTrue(guard.supportsInterface(0x01ffc9a7));
        assertFalse(guard.supportsInterface(0xffffffff));
        ISafe safe = _safe(1);
        (address[] memory to, bytes[] memory data) = _bracket(address(safe));
        bytes memory ms = _ms(to, data);
        vm.prank(address(safe));
        uint256 g = gasleft();
        guard.checkTransaction(callOnly[1], 0, ms, 1, 0, 0, 0, address(0), address(0), "", owner);
        vm.prank(address(safe));
        guard.checkAfterExecution(bytes32(0), true);
        g -= gasleft();
        emit log_named_uint("safe guard check+after gas, 3-call multiSend bracket", g);
        assertLt(g, 60_000);
    }

    function testFuzz_multisend_parser_matches_what_multisend_runs(bytes[] memory datas, uint8 extra, bool lie)
        public
    {
        uint256 n = datas.length % 6;
        assembly {
            mstore(datas, n)
        }
        address[] memory to = new address[](n);
        for (uint256 i; i < n; ++i) {
            to[i] = address(uint160(0x1000 + i));
        }
        bytes memory packed = _pack(to, datas, 0);
        uint256 tail = extra % 0x55;
        bool bad = n > 0 && (lie || tail != 0);
        if (bad && lie) {
            uint256 at = packed.length - datas[n - 1].length - 32 + 0x20;
            uint256 grown = datas[n - 1].length + 1 + tail;
            assembly {
                mstore(add(packed, at), grown)
            }
        } else if (bad) {
            packed = bytes.concat(packed, new bytes(tail));
        }
        MultiSendHarness h = new MultiSendHarness();
        bytes memory call = abi.encodeWithSelector(0x8d80ff0a, packed);
        (uint256 code, bytes memory vb) = h.parse(call);
        if (bad) {
            assertEq(code, ZeroAllowLib.UNPARSEABLE);
            return;
        }
        assertEq(code, ZeroAllowLib.OK);
        assertEq(ZeroAllowLib.count(vb), n);
        for (uint256 i; i < n; ++i) {
            assertEq(ZeroAllowLib.word(vb, i, 0), uint160(to[i]));
            assertEq(ZeroAllowLib.word(vb, i, 4), datas[i].length);
            vm.expectCall(to[i], datas[i]);
        }
        h.run(callOnly[1], call);
    }

    function _one(address a) internal pure returns (address[] memory x) {
        x = new address[](1);
        x[0] = a;
    }

    function _oneData(bytes memory d) internal pure returns (bytes[] memory x) {
        x = new bytes[](1);
        x[0] = d;
    }
}

