// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {ZeroAllowLib} from "./ZeroAllowLib.sol";
import {ISealView} from "./ZeroAllowHook.sol";

contract ZeroAllowSafeGuard {
    address public immutable seal;
    address public immutable permit2;

    error Open(uint8 kind, address token, address spender, uint256 id);
    error Unparseable();
    error SelfCall();
    error DelegateCall();
    error GuardCall();

    constructor(address seal_, address permit2_) {
        seal = seal_;
        permit2 = permit2_;
    }

    function supportsInterface(bytes4 id) external pure returns (bool) {
        return id == 0xe6d7a83a || id == 0x58401ed8 || id == 0x01ffc9a7;
    }

    function checkTransaction(
        address to,
        uint256 value,
        bytes calldata data,
        uint8 operation,
        uint256,
        uint256,
        uint256,
        address,
        address,
        bytes calldata,
        address
    ) external {
        _push(to, value, data, operation);
    }

    function checkAfterExecution(bytes32, bool success) external {
        _pop(success);
    }

    function checkModuleTransaction(address to, uint256 value, bytes calldata data, uint8 operation, address)
        external
        returns (bytes32)
    {
        return _push(to, value, data, operation);
    }

    function checkAfterModuleExecution(bytes32, bool success) external {
        _pop(success);
    }

    function isBatcher(bytes32 h) public pure returns (bool) {
        return h == 0xa9865ac2d9c7a1591619b188c4d88167b50df6cc0c5327fcbd1c8c75f7c066ad
            || h == 0xecd5bd14a08c5d2122379900b2f272bdf107a7e92423c10dd5fe3254386c9939
            || h == 0xcdbdcec38d2f1c7d961b0029ff8416b7e86e9974d6f0e9c9580c7d17fcfb6663
            || h == 0x0208282bd262360d0320862c5ac70f375f5ed3b9d89a83a615b4d398415bdc83
            || h == 0x81db0e4afdf5178583537b58c5ad403bd47a4ac7f9bde2442ef3e341d433126a
            || h == 0x0e4f7fc66550a322d1e7688e181b75e217e662a4f3f4d6a29b22bc61217c4b77
            || h == 0xca1147a12963172a93910c5cb2bfa5ad0e941c7f03fc7eb017dd06a8ea4e5604;
    }

    function _push(address to, uint256 value, bytes calldata data, uint8 operation) internal returns (bytes32 frame) {
        bytes memory vb;
        if (operation == 0) {
            vb = ZeroAllowLib.callBlob(to, value, data);
        } else {
            if (operation != 1 || !isBatcher(to.codehash)) revert DelegateCall();
            uint256 code;
            (code, vb) = ZeroAllowLib.multiSendBlob(data, msg.sender);
            if (code == ZeroAllowLib.DELEGATE_CALL) revert DelegateCall();
            if (code != ZeroAllowLib.OK) revert Unparseable();
        }
        uint256 depth;
        assembly {
            depth := add(tload(caller()), 1)
            tstore(caller(), depth)
        }
        frame = keccak256(abi.encode(msg.sender, depth));
        uint256 n = ZeroAllowLib.count(vb);
        uint256 m;
        for (uint256 k; k < n; ++k) {
            uint256 target = ZeroAllowLib.word(vb, k, 0);
            if (target == uint160(address(this))) revert GuardCall();
            if (target == uint160(msg.sender)) {
                bytes4 s = ZeroAllowLib.selector(vb, k);
                if (s == 0x468721a7 || s == 0x5229073f) revert SelfCall();
            }
            (uint8 kind, address token, address spender, uint256 id) =
                ZeroAllowLib.classify(vb, k, msg.sender, permit2);
            if (kind == ZeroAllowLib.MALFORMED) revert Unparseable();
            if (kind == ZeroAllowLib.NONE) continue;
            uint256 w0 = (uint256(kind) << 160) | uint160(token);
            uint256 w1 = uint160(spender);
            assembly {
                let slot := add(frame, add(1, mul(3, m)))
                tstore(slot, w0)
                tstore(add(slot, 1), w1)
                tstore(add(slot, 2), id)
            }
            ++m;
        }
        assembly {
            tstore(frame, m)
        }
    }

    function _pop(bool success) internal {
        uint256 depth;
        assembly {
            depth := tload(caller())
        }
        if (depth == 0) return;
        assembly {
            tstore(caller(), sub(depth, 1))
        }
        if (!success) return;
        bytes32 frame = keccak256(abi.encode(msg.sender, depth));
        uint256 m;
        assembly {
            m := tload(frame)
        }
        for (uint256 k; k < m; ++k) {
            uint256 w0;
            uint256 w1;
            uint256 id;
            assembly {
                let slot := add(frame, add(1, mul(3, k)))
                w0 := tload(slot)
                w1 := tload(add(slot, 1))
                id := tload(add(slot, 2))
            }
            ZeroAllowLib.Key memory key =
                ZeroAllowLib.Key(uint8(w0 >> 160), address(uint160(w0)), address(uint160(w1)), id);
            if (!ISealView(seal).isClosed(key, msg.sender)) revert Open(key.kind, key.token, key.spender, key.id);
        }
    }
}
