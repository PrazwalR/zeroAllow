# zeroallow

Every DeFi interaction leaves zero residual token allowance, enforced on-chain with EIP-8141 frame transactions. Swaps through Uniswap V2, V3 and V4 (through the Universal Router) can skip approvals altogether, and the approvals that remain shrink to the amount the action actually needs. It works for zeroallow's own account, for any 8141 account through one STATICCALL, for accounts that route every call through their own `execute` (ERC-7579, Coinbase Smart Wallet, LightAccount and SimpleAccount formats), for Kernel and other ERC-7579 accounts on today's chains through a hook module (tested against the real Kernel v3.3 and EntryPoint v0.7 code), for Safe through a transaction guard, and for ERC-5792 wallets. A scanner cleans up what is already exposed.

## Problem

An ERC-20 approval lasts forever but is needed for one transaction. The allowance lives in the token contract, keyed by spender, with no expiry, and disconnecting a dApp does nothing. When any spender is later broken (router bug, upgrade, stolen admin key) the attacker inherits every approval anyone ever gave it, with no new signature. In 2026 this drained SwapNet (~$13.4M), Ekubo (~$1.42M, the main victim's approval was 158 days old), router clones and a BNB Chain router.

The same shape exists beyond ERC-20: NFT operators, Permit2 sub-allowances, ERC-6909 operators, and lending delegations that let a third party borrow against or move deposited collateral (Aave credit delegation, Compound III managers, Morpho authorizations, Balancer relayers).

EIP-8141's own **Example 2** (atomic approve + swap) only protects you when the swap fails. When it succeeds the allowance stays.

## Fix

Allowances last one transaction: bounded to what the action needs, revoked before the transaction ends, and proven by reading state. Where the venue allows it, no allowance is created at all.

| Layer | What it does |
|---|---|
| Compiler | Rewrites a dApp's calls into `approve(exact) → action → revoke → seal`, one atomic batch |
| Direct route | V2 pairs, V3 pools and the Universal Router (V2, V3 and V4 swaps) are paid by `transfer` inside one atomic batch. No approval exists at any point, and the router leaves the trust path |
| `--tighten` | Shrinks each remaining approval to the smallest amount the dApp itself stated that still simulates, so a spender that turns greedy inside the transaction gets the trade amount, not the balance |
| `ZeroAllowSeal` | Closes the batch. It reads its own batch with the frame opcodes, finds every grant touched, reads each from state, and reverts the whole batch if any is still open. Catches revokes that silently fail. Also works inside an ERC-7579 `execute` batch |
| `ZeroAllowAccount` | During VERIFY it reads every frame and refuses to `APPROVE` a transaction where a grant is not inside an atomic batch closed by the Seal. Holds even when the frontend is compromised. A new user needs no setup transaction: the first frame of their first transaction deploys the account as a 65-byte proxy |
| `ZeroAllowPolicy` | The guard as a stateless canonical contract. One STATICCALL during VERIFY enforces zeroallow for any 8141 account, including accounts that route every call through their own `execute`. It returns a verdict, never an approval: the account still checks its own signature |
| `ZeroAllowHook` | An ERC-7579 hook module (Kernel v3.3 `IHook`, plus the Kernel v4 scoped-hook signature). After every batch it reads each touched grant from state and reverts if one is open. Needs no frame opcodes, so it protects ERC-4337 accounts on chains running today |
| `ZeroAllowSafeGuard` | A Safe transaction guard, and module guard on Safe 1.5.0. Before each Safe transaction it parses the call or the `multiSend` batch with the same table; after it, it reads each touched grant from state and reverts if one is open. Tested against the real Safe 1.3.0, 1.4.1 and 1.5.0 bytecode |
| Today-mode | Same bracket as an ERC-5792 `wallet_sendCalls` batch with `atomicRequired`, closed by `seal.check(keys)` |
| `scan` / `revoke` | Finds standing grants from events, reads live exposure and age, and closes all of them in one sealed batch |

## Results on the Hegotá testnet (chain 8141)

| Check | Result |
|---|---|
| Spec Example 2 vs zeroallow, then the router is exploited | spec account: unlimited allowance, **drained 900 USDC** ([tx](https://dora.privacy.ethrex.xyz/tx/0x5763ac6d0fb8d1662924fe35c858c7315d559ab153e85e0e4edccc88ea8dcd2e)). zeroallow account: allowance 0, attack reverts, keeps 900 |
| Spec Example 2 from the guarded account | `valid=false` at simulate, never broadcast |
| Same calls compiled by zeroallow from the guarded account | accepted, allowance 0 ([tx](https://dora.privacy.ethrex.xyz/tx/0x244a20a2133f9f76cc51f23279517ec779f2a61c696c8a21e6e949de08cfcc97)) |
| Seal fails in the closing frame | whole batch rolled back, allowance stays 0 |
| A router that takes whatever it is allowed during a 100 USDC swap | dApp's request: **paid 1,000 USDC** ([tx](https://dora.privacy.ethrex.xyz/tx/0x971ce68ee1faad8616086feecd0e932c6cac12e2ddcb0aad2755d0d2eb3effe4)). Bracket alone, approval capped to balance: **paid 1,000 USDC** ([tx](https://dora.privacy.ethrex.xyz/tx/0xb59f957e5fb86535cc73e7caa25a62c66561ef7c8f5538cfa115df2b58f89b74)). Bracket with `--tighten`: approval shrunk from 1,000 to 100 by the frame simulator, paid 100 ([tx](https://dora.privacy.ethrex.xyz/tx/0x1044fd2585e82e87f8be2fba7b6c49dc5bce59811b1ffd7f6c0416fcffe6cc1c)) |
| V2 router asks for `approve(router, max)` + swap. A signs it, D uses `--strategy direct`, router exploited | A **drained 900 USDC** ([tx](https://dora.privacy.ethrex.xyz/tx/0x8534c1b86518279944a419bf5275ad61e95f4cbb39eb04695a050935338a79c6)). D never approves or calls the router ([tx](https://dora.privacy.ethrex.xyz/tx/0x56e35b6b1ef291ecc7d8abe70e5cdd73fab3872da77a3c74f429182016170bb8)), keeps 900 |
| SwapRouter02-style V3 router, `multicall(deadline, [exactInputSingle])`, same comparison | A **drained 900 USDC** ([tx](https://dora.privacy.ethrex.xyz/tx/0xdb16d57ab78a3f572ce0c7dcd8f76df0355f3457c83929eb9c22f9e7c1efef31)). D's swapper pays the pool in its callback ([tx](https://dora.privacy.ethrex.xyz/tx/0xcb92e47617ef65a6fd688a18b96b6527658aa4c753bfc025994d290a41f55ff1)), keeps 900 |
| Universal Router V3 swap with Permit2 (`approve(Permit2)` + `Permit2.approve(router)` + `execute`), same comparison | A **drained 900 USDC** through Permit2 ([tx](https://dora.privacy.ethrex.xyz/tx/0xcd4963ad5b5da345bcb6b44fad741fdc7538e2fdb974006e408a45c801f672c6)). D sends the same `execute` with `payerIsUser=false` and no Permit2 grant ([tx](https://dora.privacy.ethrex.xyz/tx/0xcbdbacad04c349c291a5a3e286127eb358fa9bed85d5621c284235cdf792a140)), keeps 900 |
| Universal Router `V4_SWAP` (`SWAP_EXACT_IN_SINGLE`, `SETTLE_ALL`, `TAKE_ALL`) with Permit2, same comparison | A **drained 900 USDC** through Permit2 ([tx](https://dora.privacy.ethrex.xyz/tx/0x24ff7599d7dcf63b11c667af157182589ba2195cda0c99102a111aefd58614b8)). D's plan settles from the router's balance (`SETTLE(OPEN_DELTA, payerIsUser=false)`) after a plain transfer ([tx](https://dora.privacy.ethrex.xyz/tx/0xe05990ba37e9d79d4db1d80ecef54e25c570b55a762e02bb38aaf45d2b4bc2ed)), keeps 900 |
| The guarded account on all four direct routes | accepted, nothing left behind, every exploit reverts |
| SwapRouter02's V2 swap, `multicall(deadline, [swapExactTokensForTokens])`, same comparison | A **drained 900 USDC** ([tx](https://dora.privacy.ethrex.xyz/tx/0x2973845ee1cb37b65a9fefb35cf4064476d8a0675138d0eadc92b0bc176a8365)). D pays the pair directly through the swapper ([tx](https://dora.privacy.ethrex.xyz/tx/0xae81aa95772c8327a63607730145a61e4c36de1fa1c227924ad0746586b5d233)), keeps 900 |
| V2 router exact output, `swapTokensForExactTokens(0.01 WETH, max 100 USDC)` | A **drained 979.86 USDC** ([tx](https://dora.privacy.ethrex.xyz/tx/0x1969418462a920050a49ce1f1d5dc48607c3cb3ae0bfc6ed27ae103588ef7751)). D sends the maximum to the swapper, which pays the pair exactly what the reserves require and refunds the rest, 0.01 WETH out ([tx](https://dora.privacy.ethrex.xyz/tx/0x1bc1d8ed513491834562cecb6cc45fcff48bf1d66a2604ed8b7ed09b782d9085)) |
| Universal Router `PERMIT2_TRANSFER_FROM` then a `payerIsUser=false` swap | A **drained 900 USDC** through Permit2 ([tx](https://dora.privacy.ethrex.xyz/tx/0x34159ebc7b56e163131cf88a767886bef868a7d967b0b5b56daf5933182382d9)). D's pull becomes a plain transfer, no Permit2 grant ([tx](https://dora.privacy.ethrex.xyz/tx/0x4b0046dd938de99269c603f32bff844341ecf7524885976fc31e9a4ad91e8890)) |
| Universal Router `V4_SWAP` paying out native ETH | A **drained 999 USDC** through Permit2 ([tx](https://dora.privacy.ethrex.xyz/tx/0xbf7a724c7e814c2caf9d7a46053004b231f524b0c23745a19f7d82b0f6d315d4)). D pre-funds the router, receives ETH, leftovers swept back ([tx](https://dora.privacy.ethrex.xyz/tx/0xad0ca400df3d7951fd5fb070bcfd0f07dd93ff6fb50bc9692ff2c4eff7dbd387)) |
| ERC-7579 account that routes every call through `execute` | Example 2 shape inside one `execute`: invalid. Same calls plus one frame that bypasses `execute`: invalid. Delegatecall mode: invalid. Compiled batch: accepted, allowance 0 ([tx](https://dora.privacy.ethrex.xyz/tx/0x7735273ef0b796ea5d5c7e4cdf80c446081ae93a299216b5e7c05c4123ffc980)) |
| Coinbase-style `executeBatch(Call[])` and LightAccount-style `executeBatch(address[],uint256[],bytes[])` accounts | Example 2 shape: invalid. Compiled batches: accepted, allowance 0 ([tx](https://dora.privacy.ethrex.xyz/tx/0xc499112dd921694435aa5b4beab5ff3328135160fc336f95d6e97fdbc8ddbbe8), [tx](https://dora.privacy.ethrex.xyz/tx/0xb89cdb066c1dad27cd42b01a5afc5473a6b292ed79a747f04634652409e218ca)) |
| Kernel-style account with `ZeroAllowHook`, as an ERC-4337 user operation (no frame opcodes) | dApp batch reverts with `Open(1, USDC, router, max)` ([tx](https://dora.privacy.ethrex.xyz/tx/0xfc812df420e8733d707c932484abf94d8319e83f30fa306f6a9ce32eb7c191de)). Compiled batch succeeds, allowance 0 ([tx](https://dora.privacy.ethrex.xyz/tx/0x7e0e085bc2030524522caf4f808607ff5cd5a035b1f63547c41ac31bc8b5c25e)); the exploit reverts |
| Real Kernel v3.3 account (mainnet runtime bytecode) behind the real EntryPoint v0.7, root ECDSA validator hooked with `ZeroAllowHook`, user operations through `handleOps` | dApp batch: `UserOperationRevertReason` `Open(1, USDC, router, max)` ([tx](https://dora.privacy.ethrex.xyz/tx/0xa68280ea492ee01e755b144e2cb42377e2915753744bd4c85506b3ee3f687afb)). Compiled batch succeeds, allowance 0 ([tx](https://dora.privacy.ethrex.xyz/tx/0x3c711561fd62462eb5496ee0dd0f83c2cc062d4cef85eddc5eccd68b56c6f774)); the exploit reverts |
| Real Kernel v3.3 account created without a hook (the SDK default) that later adopts `ZeroAllowHook`; the dApp hides its batch in `executeUserOp(op, hash of an earlier user operation)` | hook before the fix: the hidden batch runs unchecked, allowance max ([tx](https://dora.privacy.ethrex.xyz/tx/0x8171e6d95496eed99b56507bfd675364719e8f1e3401badfdabac629d7a11273)), **drained 990 USDC** ([tx](https://dora.privacy.ethrex.xyz/tx/0x910480f72f8949efaada02f51b8d8dec87f59ca21baea2e3be738c279e45a20a)). Hook now: refused with `NestedUserOp()` ([tx](https://dora.privacy.ethrex.xyz/tx/0x050906e805db961f78d09c240da9873372953b48bbc635e655144172a3e52fa7)), the exploit reverts |
| A new user's first transaction: no code at the account address, `deploy` frame first | spec Example 2 with the deploy frame: `valid=false`, never broadcast, address still empty. Compiled: deploy (15.2k), VERIFY through the proxy (14.9k), bracket and seal in one transaction, allowance 0 ([tx](https://dora.privacy.ethrex.xyz/tx/0xc8022c973e02adda22f5a9862cdef9f303724d83a781d624ea338ee2ca1bf8b1)); the next transaction needs no deploy frame ([tx](https://dora.privacy.ethrex.xyz/tx/0x8bee73ed318ce2c29bbf41d58abaa6c437819baa659039ab73e48a8df9684b62)) |
| Real Safe 1.4.1 bytecode (singleton, proxy factory, MultiSendCallOnly), the dApp's `approve(router, max)` + swap as one `multiSend`, then the router is exploited | no guard: allowance max ([tx](https://dora.privacy.ethrex.xyz/tx/0x7f523e93d9d23fb4879212fd3d4805e81cb81d0845e155871c94c1d1fc85048a)), **drained 990 USDC** ([tx](https://dora.privacy.ethrex.xyz/tx/0xbd23cf9112a0b9eb91e6b9283c0eb854e4d688c776fc9ce3efcd31e0b5b51c2d)). With `ZeroAllowSafeGuard`: the same batch reverts with `Open(1, USDC, router, max)` ([tx](https://dora.privacy.ethrex.xyz/tx/0xd0cb4aed9eff9eaf3bbecaa473093aa3cf774cd0feccf11742136c070e6e076c)), a delegatecall to the router is refused with `DelegateCall()`, the compiled batch succeeds with allowance 0 ([tx](https://dora.privacy.ethrex.xyz/tx/0x8a42edcdb79ed8def3b578aedafdefb72d59f9d9cab1564245b880941fb3f526)), and the exploit reverts |
| Third-party style account calling `ZeroAllowPolicy.enforce()` in VERIFY | spec Example 2 invalid. Compiled bracket accepted, allowance 0 ([tx](https://dora.privacy.ethrex.xyz/tx/0xd600f6f7832f9ffb73f65d605e3bb2e8a335d281e6b9b2d498d2c14e9ee129dc)) |
| `scan` an EOA with 10 standing grants across every family, `revoke` | all 10 closed in one sealed frame transaction, rescan empty ([tx](https://dora.privacy.ethrex.xyz/tx/0xa8d5798b7c413f2857d97ef480b3bad1d7d35ac4e0d84036d07e9787b83dee85)) |
| Today-mode, 7702 EOA, dApp calls as sent + `seal.check` | preview reverts `Open(1, USDC, router, 0)`, on-chain the whole batch reverts ([tx](https://dora.privacy.ethrex.xyz/tx/0x0f6c4b3b47b37bea4703e64bc6511a02b711baa4c972fd005808c8fed19f926b)) |
| Today-mode, same calls compiled | succeeds, allowance 0 ([tx](https://dora.privacy.ethrex.xyz/tx/0xb9e373700c080bb75f26cc357a5f0debd24b67e3d45425ee4e09780454e3e867)) |

| Gas | Measured |
|---|---|
| Bracket overhead per interaction (revoke + seal) | +23k against a first-time approve, +34k against re-approving an allowance that is already set |
| VERIFY, `ZeroAllowAccount`, 5 frames | 10.9k |
| VERIFY at `MAX_FRAMES` (64): 62 revokes / slowest selector path (Permit2) | 67.7k / 78.1k |
| VERIFY, policy account | 21.1k |
| VERIFY, ERC-7579 account: 4 / 33 / 49 executions | 24.9k / 62.4k / 83.9k (≈1.3k per execution; 65 does not fit) |
| VERIFY, Coinbase-style / LightAccount-style account, 4 executions | 24.3k / 25.1k |

The VERIFY budget is `MAX_VERIFY_GAS` (100k) minus the 2,800 secp256k1 signature cost, which the public mempool counts against the same cap: 97.2k.

| Direct route gas | dApp's request, first approval | dApp's request, approval already set | zeroallow direct |
|---|---|---|---|
| V2 router | 112.1k | 102.5k | 91.3k |
| V3 router (multicall) | 98.0k | 88.1k | 102.1k |
| Universal Router V3 swap + Permit2 | 118.9k | 99.0k | 101.3k |
| Universal Router V4 swap + Permit2 | — | 135.6k | 138.0k |

Canonical CREATE2 addresses (salt 0, deterministic deployer `0x4e59…956c`, canonical Permit2), identical on any chain where the deployer exists: FrameOps `0x726c4A879937d11F89c6cF533Ab16a9cc90CA484`, ZeroAllowSeal `0x5b42D503C481EeB8376F0d68B001309a07965057`, ZeroAllowSwapper `0x1E7158a100aDA7ad231859553aEd61Cea01fe5e7`, ZeroAllowPolicy `0xf94792bfd02A490d705b9169D197AD144737D5D5`, ZeroAllowHook `0xB697b78e8AdDa09ea1dF8668E264A7c1610e570a`, ZeroAllowSafeGuard `0xFd3477d5Ccc58C002eE072cd87E2EC595Bc7769c`, ZeroAllowAccount implementation for proxies `0xAda30660800E70702d5e10dAcC81E040b27701aE`. Testnet demo: ZeroAllowAccount `0x86C4a4b10d836eF43C6330b86550314E2B30bD25`, ERC-7579 account `0x40d0Df2f3e2c4243807614a5c5624f6C035d701e`, Coinbase-style `0x1427f881d4677AD917d6AA5b9362ed76D10c0ABD`, LightAccount-style `0x94890B2073d6414e70205C90E37aF0A479768312`, Kernel-style `0x4B6a88888D0b4bb82753b3F1e4325cAa0fA78431`, policy account `0x6d51dfA953b4a8A961604f7cA8a38beBf95FDcd2`, VulnerableRouter `0x9C621764F4989bDCE26d1EcbDbddF36194FF5F39`, V2 router `0x6a1140284b517e82e622e378c4a7705dF870D069`, V3 router `0xB7FcC560409F6497b979CfE4AE2ccC10e0E12d1A`, Universal Router `0x9f02369DFB3009792220D8982924cbf9847e75Be`, V4 PoolManager `0x7F8837747718Ae3d6f14D6CC38B0B0A79c5c7F09`, BatchExecutor `0x642A7eEA0219293c1018aF3929e60319F6BA9256`, Safe 1.4.1 singleton `0x3FC8E492b4C018d409fa02E24682daE15529e9FC`, SafeProxyFactory `0x82ba95283D3630953Ff71d6D4d5D7f723D47E63f`, MultiSendCallOnly `0xa62EC68b70c9E12335c01A07A8CFA910C8FE62e7`, guarded Safe `0x6AA54592C84Ed756599998f70bed3d8BFF9e5dc2`, unguarded Safe `0x3D3Ca814d78748259b16b4479A0bCF8417E90893`. Safe's contracts are deployed there from their mainnet runtime bytecode, so the code hashes match the official deployments. EntryPoint v0.7 is deployed at its canonical address `0x0000000071727De22E5E9d8BAf0edAc6f37da032` from its published creation code and salt (byte-identical runtime); Kernel v3.3 `0xBC7C510E031f84CBEC5BbfeA471f80E777E421cf`, its ECDSA validator `0xf8FF097827dE6a1Bc7335Cb3fa0fb208b1338D09` and a second copy `0xF4568A61d3FF85d4e7c771b810792644FE8f5992` from their mainnet runtime, KernelFactory `0x8299a2b3a91fcf3D9899218a17aF911b28969c63` with its one immutable (the implementation) pointed at that copy. Kernel accounts: hooked `0x14F10A68ED69b0c279a668F91F00a81e3AF08184`, adopted the old hook `0x281D9B8EBf050173c9E8463a02E991FE4430a74B`, adopted the fixed hook `0xEef33a22738266D8Da6f980100079FD132C7d75b`. First-transaction account `0x1055D9C02F90B1cF891f6f36bE31C639B41E65Ca`. The routers are mocks with an injected arbitrary-call bug, so the exploits are real transactions against them.

## Frame layout

```
0  VERIFY  sender  scope 3   validate(0) → guard → APPROVE
1  SENDER  token   atomic    approve(router, 0)       only when the token is race-protected or an allowance already exists
2  SENDER  seal    atomic    snapshot([tokenOut])     only with --min-out
3  SENDER  token   atomic    approve(router, exact)
4  SENDER  router  atomic    the dApp's call, unchanged
5  SENDER  token   atomic    approve(router, 0)       1 wei for tokens that revert on zero
6  SENDER  seal              checkFrames(outs)        closes the batch; a revert rolls back 1-6
```

## First transaction (counterfactual account)

A new user should not need a setup transaction before zeroallow protects them. EIP-8141 lets the first frame of a transaction deploy the sender (`deploy`, a DEFAULT frame, Example 1b), and the public mempool admits `deploy → self_verify → …` as long as the validation prefix stays inside its budgets: `MAX_VERIFY_GAS` (100k execution, signature included) and `MAX_VERIFY_STATE_GAS` (500k). Creating an account costs 183,600 state gas and every byte of code 1,530, so a full `ZeroAllowAccount` (3.2 KB, about 5M) never fits. A proxy does:

- The account is an ERC-1167 proxy to the canonical `ZeroAllowAccount` implementation with the owner's address appended: 65 bytes, about 283k of state gas. The implementation reads its owner from the last 20 bytes of the proxy's code (`EXTCODECOPY` on itself, allowed in VERIFY). Called directly, the implementation has no owner, so it can never validate.
- The deploy frame calls the deterministic deployer `0x4e59…956c` with `salt ‖ initcode`, so anyone may send it and the address depends only on owner, implementation and salt. It writes no storage. `accountClone(owner)` returns the address, the initcode and the frame, with limits of 50k execution and 300k state; the planner gives VERIFY the remaining 47.2k, so the prefix stays under `MAX_VERIFY_GAS`.
- The guard ignores the deploy frame (DEFAULT frames run as `ENTRY_POINT` and cannot grant), so the same rules hold from the first transaction on: spec Example 2 with a deploy frame is invalid and never reaches the chain, which also means the account is not created by a leaky transaction.

```
zeroallow address --owner <addr>                                          # fund this address
zeroallow send --account zeroallow --deploy --sender <that address> --calls calls.json
```

## Direct route

`--strategy direct` takes the router out of the trust path. No allowance is created at any point; the input moves by `transfer`, and the transfer and the swap share one atomic batch, so a failed swap returns the input.

| dApp asks for | zeroallow sends |
|---|---|
| UniswapV2Router02 `swapExactTokensForTokens` (and the fee-on-transfer variant), SwapRouter02's V2 `swapExactTokensForTokens` (resolved through `factoryV2`) | `transfer(tokenIn, pair0, amountIn)` → `ZeroAllowSwapper.swapV2(pairs, …)` |
| UniswapV2Router02 and SwapRouter02 `swapTokensForExactTokens` | `transfer(tokenIn, swapper, amountInMax)` → `ZeroAllowSwapper.swapV2ExactOut(…)`, which pays the pair exactly what the reserves require and refunds the rest |
| SwapRouter / SwapRouter02 `exactInputSingle`, `exactInput`, also wrapped in `multicall(deadline, […])` | `transfer(tokenIn, swapper, amountIn)` → `ZeroAllowSwapper.swapV3(path, factory, …)`, which pays each pool in its swap callback |
| Universal Router `execute` with V2/V3 swaps where `payerIsUser = true`, plus `PERMIT2_PERMIT` | `transfer(tokenIn, router, amount)` → the same `execute` with `payerIsUser` set to false, the permit commands dropped, and `SWEEP(tokenIn, msg.sender)` appended |
| Universal Router `V4_SWAP` whose `SETTLE_ALL(currency, maxAmount)` (or `SETTLE` with `payerIsUser`) pays from the user | `transfer(currency, router, maxAmount)` → the same plan with `SETTLE(currency, OPEN_DELTA, false)`, so the router settles the exact debt from its own balance, then `SWEEP` returns the rest |
| Universal Router `PERMIT2_TRANSFER_FROM` (and the batch form) before any other command | a plain `transfer` to the same recipient before the call; the Permit2 pull disappears |
| Universal Router calls that carry ETH (native V4 settles, `WRAP_ETH`) | the value stays on the call, native settles are paid from `msg.value` as the router does anyway, and unused ETH is swept back |

- Pools and pairs are resolved through the router's own factory on-chain. If one is missing, or a V2/V3 router call sends ETH, sets a price limit, keeps the output in the router, uses the router's balance as the amount, pulls through `PERMIT2_TRANSFER_FROM` after another command has run (moving it earlier could change what that command sees), contains any other Universal Router command, settles an open delta from the user in V4, or uses a V4 action outside swaps, settles and takes, that call keeps the bracket. So does a plan where one of its own commands could move a token the rewrite pre-funded (a swap input, which an exact-output swap or a partial fill leaves partly unspent, or a V4 `SETTLE_ALL` maximum): a `SWEEP`, `PAY_PORTION` or `UNWRAP_WETH` to anyone but the user, a router-paid swap, or a router-paid V4 settle.
- Approvals to a rewritten router are dropped, and so is the Permit2 layer when nothing kept could still need it. Anything kept is revoked by the bracket.
- A Universal Router call that keeps the bracket has the Permit2 allowances its `PERMIT2_PERMIT` commands grant revoked as well (`permit2.approve(token, router, 0, 0)` inside the sealed batch).
- The swapper holds the input only between the two frames of one atomic batch. The V3 callback pays only the pool currently being called, at most that hop's amount, behind a reentrancy lock. Leftovers go back to the caller, and the output is checked as the recipient's balance change against `minOut`.
- The Universal Router keeps `payerIsUser` at word `0x80` both in the deployed 5-field swap inputs and in the current 6-field layout (`minHopPriceX36`), so the rewrite patches that one word and leaves the rest byte-identical.

## Exact amounts (`--tighten`)

The bracket bounds exposure to one transaction, but inside that transaction the spender can still pull up to the approved amount; an unlimited approval is first capped to the balance. `--tighten` shrinks each `approve` and Permit2 `approve` further, using only amounts the dApp itself stated:

1. Every ABI word in the dApp's non-grant calls is a candidate (amounts, but also deadlines and fees, which simply fail).
2. Success is monotone in the approved amount, so for each grant a binary search over the sorted candidates finds the smallest one at which the whole compiled transaction still simulates: about log₂(candidates) simulations.
3. The tightened amounts are simulated together once more; if anything fails, the original amounts stay and the CLI says so.

Simulation goes through `ethrex_simulateFrameTransaction` for frame transactions signed with the key (works on the Hegotá testnet), or `eth_simulateV1` for ERC-5792 batches. The candidates come from the calldata rather than from observed transfers on purpose: a router that takes whatever it is allowed shows up in simulation as pulling the full allowance, but it still works with exactly `amountIn`, so that is what it gets.

## Accounts that route through their own `execute`

An ERC-8286 account with `executionRoute() == 1` sends every SENDER frame to its own batch function. The grants then sit inside a self-call, which the frame-level guard refuses. `ZeroAllowPolicy` decodes them instead, for these formats:

| Format | Used by | Batch semantics |
|---|---|---|
| `execute(bytes32 mode, bytes executionCalldata)`, also `executeFromExecutor` | ERC-7579 (Kernel, Safe7579, Nexus) | single, batch, try mode from the first two mode bytes; the other 30 must be zero |
| `executeBatch((address,uint256,bytes)[])` | Coinbase Smart Wallet | revert-all batch |
| `executeBatch(address[],uint256[],bytes[])`, `executeBatch(address[],bytes[])` | LightAccount, SimpleAccount | revert-all batch; an empty value array means zero values; mismatched lengths are refused |
| `execute(address,uint256,bytes)` | all of the above | single call |

1. For each SENDER frame that targets the sender with one of these selectors, it reads the frame's full calldata (FrameOps op 5, `FRAMEDATACOPY`) and parses the executions with a strict parser that never reverts; malformed input is refused.
2. The executions become a virtual frame list. A revert-all batch maps to atomic frames closed by its last execution; single and try modes map to unflagged frames. The same guard runs on that list, so a grant must be followed by `seal.checkFrames` as the batch's last execution, and a single call or a try-mode batch cannot carry a grant.
3. Delegatecall and staticcall modes, any non-zero mode selector or payload (ERC-7821 shares this selector, and its `0x78210002` batch-of-batches mode would otherwise decode differently), and executions that target the account itself, are refused.
4. The Seal, called from inside `execute`, sees that the current frame targets the sender, decodes the same batch and checks every grant executed before its own call. A transient counter keyed by frame index tells it which seal call it is.

The reference accounts (`Dispatch7579Account`, `CoinbaseLikeAccount`, `LightLikeAccount`) follow ERC-8286: each checks the owner's signature and that it is running in a VERIFY frame, requires `ZeroAllowPolicy.check()` to pass, clears execution approval if any SENDER frame bypasses `execute`, then APPROVEs. Every format's parser is fuzzed against `abi.decode` (well-formed batches, 20k runs) and against single-word corruptions of valid encodings, and the ERC-7579 one also against random bytes. VERIFY costs ≈1.3k gas per execution, so `revoke` splits these accounts' batches at 40 grants.

## Kernel and other ERC-7579 accounts on today's chains (`ZeroAllowHook`)

The VERIFY-time policy needs EIP-8141. `ZeroAllowHook` gives the same guarantee to any ERC-7579 account that supports hooks, on any chain, at execution time:

- `preCheck(msgSender, msgValue, msgData)` parses `msgData` with the same strict parser (all formats above), classifies every execution with the same table, and returns the touched grants as `hookData`. Delegatecall mode, calls back into the account and a nested `executeUserOp` are refused (a delegatecall could grant anything invisibly); static calls and other non-execute calls pass.
- `postCheck(hookData)` asks the canonical Seal `isClosed(key, account)` for each grant and reverts with `Open(kind, token, spender, id)` if one is still open, which reverts the whole user operation.
- Kernel v3.3 calls hooks around `executeUserOp` (with the inner `execute(...)` calldata) and `executeFromExecutor`, and when the root validator has a hook it rejects any user operation that does not start with `executeUserOp` (`OnlyExecuteUserOp`), so the hook cannot be skipped by calling `execute` directly. Kernel v4 calls `preCheck(id, caller, value, data)` / `postCheck(id, hookData)`, which the hook also implements (module types 4 and 11).

Tested against the real code: the mainnet runtime of EntryPoint v0.7, Kernel v3.3 (`kernel.advanced.v0.3.3`), its factory and the ECDSA validator sits in `vectors/kernel.json`, and the tests create accounts through the factory, sign user operations with the owner key and send them through `handleOps`, then install an executor and run `executeFromExecutor`. A fuzz test sends random and corrupted batches through both the hook's parser and the real Kernel, recording every call the account makes; whenever the parser accepts a batch, Kernel runs exactly the parsed calls, in order, with the same targets, values and calldata.

That testing found one bypass the Kernel-shaped mock could not show. Kernel stores the hook chosen for each user operation in `executionHook[userOpHash]` and never clears it; a validator without a hook stores `address(1)`, meaning none. `executeUserOp` is `onlyEntryPoint`, and a self-delegatecall keeps the EntryPoint as `msg.sender`, so a hooked user operation whose inner call is `executeUserOp(op, oldHash)` reaches a second `executeUserOp` that looks up `oldHash`. If that hash came from a validator without a hook, which is every user operation of an account that adopted the hook later, or of any session key installed without it, the inner batch runs with no hook at all. The hook now refuses `executeUserOp` as inner calldata; nothing legitimate nests it. Executors and fallback handlers installed without the hook still run unchecked, like Safe modules.

A dApp's leaky batch reverts; the same calls compiled by zeroallow (`compileCalls`, revokes included) pass. About 29.5k gas around a three-call batch.

## Safe (`ZeroAllowSafeGuard`)

Safe calls a transaction guard before and after every `execTransaction`. `ZeroAllowSafeGuard` applies the same rule there, on any chain, with no change to the Safe:

- `checkTransaction` sees exactly what the Safe will run. A call (`operation 0`) is classified as it is. A delegatecall (`operation 1`) is accepted only into `MultiSend` or `MultiSendCallOnly` from Safe 1.3.0, 1.4.1 or 1.5.0, recognised by code hash, so a copy at another address works and a look-alike does not. The packed batch is parsed strictly: the ABI offset must be `0x20`, the entries must fill the bytes exactly, and any inner delegatecall is refused. A fuzz test sends random batches, lying lengths and trailing bytes through both this parser and the real `MultiSendCallOnly`, and the two agree.
- The touched grants are kept in transient storage, one entry per Safe and nesting depth, so a Safe transaction that calls the Safe's own `execTransaction` is checked at each level. `checkAfterExecution` asks the canonical Seal `isClosed` for each and reverts with `Open(kind, token, spender, id)`. A transaction whose call failed (`success == false`, possible when `safeTxGas` or `gasPrice` is set) changed nothing and is not checked.
- Calls back into the Safe pass (owner changes, `setGuard`, a nested `execTransaction`, which runs the guard again), except `execTransactionFromModule` and its `ReturnData` form, which would hide a call. `MultiSend` 1.5.0 sends `to = 0` to the Safe itself; the guard reads it that way for every version.
- A call from the Safe to the guard itself is refused (`GuardCall`). Without this, one batch could pop its own pending check with `checkAfterExecution(…, false)`, leave an `approve`, and push an empty check in its place.
- `setGuard(0)` always passes, so the guard cannot lock a Safe. Other delegatecall libraries (`SignMessageLib`, `CreateCall`, migrations) are refused while the guard is set; remove it first.
- Modules: Safe 1.3.0 and 1.4.1 run module transactions without the transaction guard (Safe4337Module included), so a module can leave a grant open. Safe 1.5.0 calls a module guard around them, which the same contract implements (`checkModuleTransaction`, `checkAfterModuleExecution`), so `setModuleGuard` closes that path too.
- Off-chain signatures: with a fallback handler such as `CompatibilityFallbackHandler`, the owners can sign ERC-1271 messages without a transaction, so a token whose `permit` accepts ERC-1271 signatures (USDC since v2.2) can get an allowance the guard never sees. A Permit2 signature gives nothing while the Safe's ERC-20 allowance to Permit2 is closed, which the guard enforces.

From code, `safeTx(calls)` builds the Safe transaction (one call direct, several through `MultiSendCallOnly`), `safeCheck(tx, safe)` returns the guard's verdict and the grants it will check before anyone signs, and `compileCalls` produces the bracket as for any other account. The tests run against the real Safe 1.3.0, 1.4.1 and 1.5.0 singletons, proxy factories and batchers: their runtime bytecode is read from mainnet into `vectors/safe.json`, and every code hash equals the one published in `safe-deployments`. About 34k gas around a three-call batch.

## Guard rules

Calldata only, at VERIFY time. Only SENDER frames can grant (DEFAULT runs as `ENTRY_POINT`, VERIFY is static). The account first checks that it really is running in a VERIFY frame (`FRAMEPARAM` mode), since a DEFAULT frame also has caller `ENTRY_POINT` and may carry approval-scope flags (ERC-8286 makes this a MUST).

1. A SENDER frame targeting the sender is refused, unless it is one of the account batch formats that the policy decodes as above. This closes the self-call path that would hide nested grants.
2. Every grant must carry the atomic flag.
3. Its batch must close with a SENDER frame to the pinned Seal calling `checkFrames`.
4. A grant selector with calldata too short to parse, or a Permit2 batch permit, is refused.

The Seal, not the guard, decides from state whether each grant is closed, so the guard never trusts the check's arguments, and the ERC-20/ERC-721 `approve` selector collision fails closed. The guard's hot path is one assembly block: a one-word first-byte filter rejects non-grant selectors, `approve` has a fast path, and a two-level split on the selector bounds every other grant to two range checks and at most six comparisons. A differential fuzz test (50k runs) holds it equal to the readable `classify` the Seal uses, and 41 golden vectors hold the Solidity and TypeScript guards equal.

## Tracked grants

The 1-wei tolerance exists only for ERC-20 allowances, because some tokens reject `approve(0)`; every other kind must read exactly zero.

| Grant | Seal reads | Revoke |
|---|---|---|
| ERC-20 `approve`, `increaseAllowance`, `increaseApproval`, ERC-1363 `approveAndCall`, EIP-2612/DAI `permit` (owner = sender) | `allowance ≤ 1` | `approve(spender, 0)` |
| ERC-721 `approve` | `getApproved(id) ≠ spender` | `approve(0, id)` |
| ERC-721/1155 `setApprovalForAll` | `isApprovedForAll == false` | `setApprovalForAll(op, false)` |
| Permit2 `approve`, `permit` | `allowance(owner, token, spender).amount == 0` | `approve(token, spender, 0, 0)` |
| ERC-6909 `approve`, `setOperator` | `allowance == 0`, `isOperator == false` | `approve(…, 0)`, `setOperator(…, false)` |
| Aave `approveDelegation` | `borrowAllowance == 0` | `approveDelegation(d, 0)` |
| Compound III `allow` | `isAllowed == false` | `allow(m, false)` |
| Morpho `setAuthorization` | `isAuthorized == false` | `setAuthorization(a, false)` |
| Balancer `setRelayerApproval` (sender = owner) | `hasApprovedRelayer == false` | `setRelayerApproval(owner, r, false)` |
| ERC-777 `authorizeOperator` | `isOperatorFor == false` | `revokeOperator(op)` |

## Threat model

Stops: future compromise of any spender you used, frontends that build leaky transactions, revokes that silently fail, old allowances on any token/spender a transaction touches. For a `ZeroAllowAccount`, off-chain permit signatures cannot create allowances at all: the account has no private key (CREATE2-deployed) and no ERC-1271 `isValidSignature`, so EIP-2612, DAI, USDC-style 1271 permits and Permit2 signatures all fail for it.

The direct route removes the router from the trust path: only the pool code and the swapper are touched, and the swapper keeps no custody between transactions and holds no approvals. With the Universal Router rewrite the router is still called, but it is paid in advance from the same batch instead of being trusted with a standing Permit2 grant.

An ERC-7579 account is protected only if its VERIFY checks its own signature, asks the policy and refuses frames that bypass `execute` (ERC-8286 step 5); the policy cannot overrule an account whose own code ignores it. The policy is deliberately not an ERC-8286 frame validator: ERC-8286 applies a validator's result as the whole authorization, so a guard that approves would let anyone send any grant-free transaction, such as `transfer(attacker, balance)`.

Does not stop: theft inside the same transaction up to the approved amount (unlimited approvals are capped to balance, `--tighten` lowers that to the smallest amount the dApp stated that still works, `--min-out` bounds output), key compromise of an EOA, malicious tokens, ERC-777 default operators, grants through functions outside the table, tokens someone sends to the swapper outside a batch (anyone can take those). A 7702-delegated EOA still holds its key and can send a plain `approve`; account enforcement is only real for code accounts with no key bypass. Today-mode gives the zero-residual result but not the account-enforced guarantee.

## Audit

An internal review of every contract and of the TypeScript route rewrites, walking the EVM audit checklists (assembly, precision math, ERC-20, ERC-721, general, DeFi AMM, flash loans, DoS, ERC-4337, access control, signatures) against the EIP-8141 and ERC-8286 drafts, Solady's ERC-7821 and the Universal Router sources. Each finding was reproduced by a test that failed before its fix.

| # | Severity | Finding | Fix | Test |
|---|---|---|---|---|
| 1 | High | ERC-7821 accounts use the same `execute(bytes32,bytes)` as ERC-7579. The parser read only the call and exec type bytes, so the batch-of-batches mode `0x01…78210002` was decoded as a plain batch: crafted calldata showed the guard one harmless call while a Solady-style account ran a hidden `approve(attacker, max)` | the other 30 mode bytes must be zero, in Solidity and TypeScript; the hook inherits it | `test_erc7821_batch_of_batches_cannot_hide_a_grant`, `test_erc7579_mode_must_be_default_beyond_call_and_exec_type` |
| 2 | High | `ZeroAllowPolicy` declared itself an ERC-8286 frame validator (module type 11) and returned execution and payment approval whenever the guard passed. ERC-8286 applies that mode as the whole authorization, so an account that installed it would approve a grant-free transaction from anyone | the policy returns a verdict only (`check`, `enforce`); accounts combine it with their own signature check, as the reference accounts do | `test_policy_is_not_a_frame_validator` |
| 3 | Medium | The Universal Router rewrite pre-funds the router with each swap's input (an exact-output swap's `amountInMax`, or an exact-input amount a partial fill leaves unspent) or a V4 `SETTLE_ALL` `maxAmount`, and the plan's own commands were kept. A `SWEEP`, `PAY_PORTION` or `UNWRAP_WETH` to a third party, a router-paid swap, or a router-paid settle followed by a `TAKE` could send the unspent part away, while the original plan pulled only what it used. Needs `--strategy direct` and a hostile plan; bounded by the stated maximum | such plans keep the bracket | `keeps the bracket when the plan could move the pre-funded surplus to someone else` |
| 4 | Medium | The Seal tolerated a residual of 1 for Permit2, ERC-6909 and Aave delegation, whose revokes always write 0. A lone `approve(spender, id, 1)` on an ERC-6909 id passed with no revoke; for an id with supply 1 that unit is the whole asset | exactly 0 for those kinds | `test_seal_no_residual_for_6909_permit2_and_delegation` |
| 5 | Low | A pool could call `uniswapV3SwapCallback` more than once per swap (only reachable through a malicious factory the user signed) | the callback clears the expected pool before paying | V3 route tests |
| 6 | High | Found later, by running the hook against the real Kernel v3.3: a hooked user operation could call `executeUserOp(op, oldHash)` and replay the stored hook of an earlier, unhooked user operation, so its inner batch ran with no check. Shown on the testnet with the hook as deployed before the fix (990 USDC drained) | the hook refuses a nested `executeUserOp` (`NestedUserOp`) | `test_real_kernel_nested_execute_user_op_cannot_replay_an_unhooked_hash` |
| 7 | High | Found while building the Safe guard, before release: a Safe batch could call the guard itself, pop its own pending check with `checkAfterExecution(…, false)`, leave an `approve`, and push an empty check | the guard refuses calls from the Safe to the guard (`GuardCall`) | `test_batch_cannot_call_the_guard_to_reset_its_own_check` |

Checked and found clean: every assembly block's bounds (all reads stay below the parsed region's end, all writes inside fresh allocations), the selector table and first-byte filter against keccak, the assembly classifier against the readable one, batch boundaries against the spec's atomic-batch definition, FrameOps operand order against the opcode tables, APPROVE only taking effect under the frame target's own delegatecall, the account's signature check (scheme, signer, empty `msg` binding the transaction's sig hash, no ERC-1271), Seal reads failing closed (no code, short or reverting returns), the swapper's math (`getAmountIn + 1` per hop, minimums measured at the recipient, refunds, reentrancy lock, callback window), the other route rewrites (recipients, minimums, deadlines, price limits, ETH), and the planner's limits. Not covered: grants made by signature outside the table (ERC-4494 position `permit`, Comet `allowBySig`, Aave `delegationWithSig`, Morpho `setAuthorizationWithSig`), which need an ERC-1271 signer and so cannot exist for a `ZeroAllowAccount`, and the same signatures from a Safe's owners (see the Safe section). Findings 6 and 7 came from testing the Kernel hook and the Safe guard against real bytecode after this review. This review is no substitute for an external audit.

## Use

```
bun install
cd contracts && forge build && forge test   # 90 tests: guard, seal per kind, drain, permits, 7702, V2/V3/V4/Universal Router routes, exact output, greedy router, ERC-7579/Coinbase/LightAccount accounts, the account as a first-frame proxy, Kernel-style hook, real Kernel v3.3 + EntryPoint v0.7, real Safe 1.3.0/1.4.1/1.5.0, parser fuzzing against both, gas budgets, vectors
cd packages/core && bunx vitest run          # 98 tests, incl. scan, revoke-all, today-mode, tighten, Safe batches, the deploy frame and its budgets, every direct route, the Kernel-style hook and a real Safe 1.4.1 with the guard executed on anvil (prague)
bun run vectors                              # regenerate vectors/guard.json
```

CLI, with `ZEROALLOW_KEY` and `ZEROALLOW_RPC` in `.env` (`--seal`, `--permit2` and `--swapper` default to the canonical addresses):

```
zeroallow compile --sender <addr> --calls calls.json [--account eoa|zeroallow|dispatched|coinbase|lightaccount] [--strategy direct] [--tighten] [--min-out token:amount] [--mode 5792] [--verify-data 0x…]
zeroallow send    --sender <addr> --calls calls.json [--account …] [--strategy direct] [--tighten] [--deploy [--owner <addr>] [--salt 0x…]] [--dry-run]
zeroallow check   --sender <addr> --frames frames.json
zeroallow scan    --owner <addr> [--from-block n] [--json]
zeroallow revoke  --owner <addr> [--account …] [--mode 5792] [--send | --dry-run]
zeroallow address --owner <addr> [--salt 0x…] [--json]
```

`calls.json` is the ERC-5792 shape: `[{ "to": "0x…", "data": "0x…", "value": "0" }]`. `--account dispatched|coinbase|lightaccount` compiles into one batch call in that account's format; `--verify-data` sets a third-party account's VERIFY calldata. `--mode 5792` prints a `wallet_sendCalls` payload with `atomicRequired: true`. From code, `sendAtomic` refuses any wallet that does not report `atomic: supported | ready`, and `previewCalls` runs the batch plus `seal.isClosed` reads through `eth_simulateV1`.

Gas limits are planned, not guessed: frames are fitted under the EIP-7825 cap, re-planned when a frame fails, then tightened to simulated usage before signing. A frame can fail with execution gas to spare: under EIP-8037 every new storage slot costs about 98k of state gas from the frame's separate `limits.state` budget, so a failing frame gets more execution and up to 4M of state gas before the planner gives up, and a raised state limit is never tightened back.

Demos (fund the `.env` key from `faucet.privacy.ethrex.xyz`): `bun demo/m0.ts` probes, `bun demo/m1.ts` drain comparison and in-transaction theft with and without `--tighten`, `bun demo/m2.ts` guard, VERIFY gas at 64 frames, the policy account and the ERC-7579 account, `bun demo/m3.ts` scan, revoke-all and today-mode, `bun demo/m4.ts` the four direct routes (V2, V3, Universal Router V3 and V4) against the dApp's request, `bun demo/m5.ts` exact output, SwapRouter02 V2, Permit2 pulls, native ETH and the Kernel-style hook, `bun demo/m6.ts` a real Safe 1.4.1 with and without `ZeroAllowSafeGuard`, `bun demo/m7.ts` the real EntryPoint v0.7 and Kernel v3.3 with the hook, including the nested `executeUserOp` replay against the hook before and after the fix, `bun demo/m8.ts` a new user's first transaction deploying the account.

## Layout

```
contracts/src/FrameOps.yul          frame opcodes via verbatim (stock solc)
contracts/src/ZeroAllowLib.sol      readable classifier (seal), assembly guard, ERC-7579 execute parser
contracts/src/ZeroAllowSeal.sol     checkFrames closer (frame batches and execute batches), check(keys), snapshot/min-out
contracts/src/ZeroAllowAccount.sol  the 8141 account; owner fixed at construction or read from its 65-byte proxy
contracts/src/ZeroAllowSwapper.sol  stateless V2/V3 hop executor for the direct route
contracts/src/ZeroAllowPolicy.sol   the guard for any 8141 account, called during VERIFY
contracts/src/ZeroAllowHook.sol     ERC-7579 hook (Kernel v3.3 and v4 signatures) enforcing the same rule at execution time
contracts/src/ZeroAllowSafeGuard.sol Safe transaction guard and 1.5.0 module guard, same rule, MultiSend parser
contracts/src/mocks/                quirky tokens, NFT, delegations, 1271 permit token, Permit2, V2/V3 pools and routers, V4 PoolManager, Universal Router subset (V2, V3, V4, Permit2 pulls, native ETH), greedy router, ERC-7579/Coinbase/LightAccount style accounts, Kernel-style hooked account, 7702 executor
contracts/test/                     ZeroAllow, Routes (V2/V3/V4, Universal Router, Permit2), Dispatch (account formats, parser fuzzing), Hook (Kernel-style), Kernel (real Kernel v3.3 and EntryPoint v0.7), Safe (real Safe bytecode), Vectors
packages/core/src/                  compiler, direct routes, Universal Router and V4 codec, tighten, TS guard mirror, Safe batches and guard mirror, first-frame account deploy, scan, today-mode, frametx-kit adapter
packages/cli/                       zeroallow CLI
vectors/guard.json                  golden vectors checked by both vitest and forge
vectors/safe.json                   Safe 1.3.0/1.4.1/1.5.0 runtime bytecode (singleton, proxy factory, MultiSend, MultiSendCallOnly)
vectors/kernel.json                 EntryPoint v0.7 (runtime and creation code), SenderCreator, Kernel v3.3, KernelFactory, ECDSA validator runtime bytecode
demo/                               testnet scripts
```

## Pinned

| | |
|---|---|
| Spec | EIP-8141 draft at ethereum/EIPs `dc5d5fa688` (2026-11-01). Approve + swap is Example 2. ERC-8286 draft (2026-09-13) |
| Chain | ethrex Hegotá testnet, chain ID 8141, `ethrex/v23.0.0-hegota-testnet-hotfix-64b8fc09`. No `eth_simulateV1`; supports type-4 transactions; canonical Permit2 deployed |
| Encoding | `@jaw.id/frametx-kit` 0.5.0, keyed nonces (EIP-8250), limits `{execution, state}` |
| Opcodes | APPROVE `0xaa` `[offset,length,scope]`, TXPARAM `0xb0`, FRAMEDATALOAD `0xb1`, FRAMEDATACOPY `0xb2` `[mem,off,len,frame]`, FRAMEPARAM `0xb3` `[frame,param]`, SIGPARAM `0xb4` `[sig,param]` (first operand on top) |
| Behaviour relied on | transient storage cleared between frames, unbatched frame reverts do not undo earlier frames, batch rollback when the closer fails, VERIFY static + sender-only SLOAD, VERIFY limit + signature cost ≤ 100k, Σ execution limits ≤ 16,777,216, no SSTORE refunds in frame txs |
| Universal Router | `COMMAND_TYPE_MASK` `0x7f`, allow-revert flag `0x80`, `MSG_SENDER` = address(1); `payerIsUser` at input word `0x80` in both swap-input layouts; `V4_SWAP` `0x10` input is `abi.encode(bytes actions, bytes[] params)`, passed to `PoolManager.unlock` |
| V4 actions | `SWAP_EXACT_IN_SINGLE` `0x06` … `SWAP_EXACT_OUT` `0x09`, `SETTLE` `0x0b` `(currency, amount, payerIsUser)`, `SETTLE_ALL` `0x0c` `(currency, maxAmount)`, `TAKE` `0x0e`, `TAKE_ALL` `0x0f`, `TAKE_PORTION` `0x10`; `OPEN_DELTA` = 0 |
| ERC-7579 | `execute(bytes32,bytes)` `0xe9ae5c53`, `executeFromExecutor` `0xd691c964`; mode byte 0 callType (`0x00` single, `0x01` batch), byte 1 execType (`0x00` revert, `0x01` try); batch = `abi.encode(Execution[])` |
| Other wallets | Coinbase `executeBatch((address,uint256,bytes)[])` `0x34fcd5be`; LightAccount/SimpleAccount `executeBatch(address[],uint256[],bytes[])` `0x47e1da2a`, `executeBatch(address[],bytes[])` `0x18dfb3c7`; `execute(address,uint256,bytes)` `0xb61d27f6` |
| Kernel hooks | v3.3 `IHook.preCheck(address,uint256,bytes)` / `postCheck(bytes)` (module type 4), called around `executeUserOp` and `executeFromExecutor`; v4 beta `IScopedExecutionHook.preCheck(bytes32,address,uint256,bytes)` / `postCheck(bytes32,bytes)` (module type 11). Kernel v3.3 `0xd6CEDDe84be40893d153Be9d467CD6aD37875b28`, factory `0x2577507b78c2008Ff367261CB6285d44ba5eF2E9`, ECDSA validator `0x845ADb2C711129d4f3966735eD98a9F09fC4cE57`, EntryPoint v0.7 `0x0000000071727De22E5E9d8BAf0edAc6f37da032` (salt `0x90d8…1de3`); `executeUserOp` `0x8dd7712f`; user-operation nonce `mode(1) ‖ type(1) ‖ validator(20) ‖ key(2) ‖ seq(8)` |
| Deploy frame | DEFAULT, first, no atomic flag; prefix budgets `MAX_VERIFY_GAS` 100,000 and `MAX_VERIFY_STATE_GAS` 500,000; `CPSB` 1,530; new account 183,600 state gas; ERC-1167 runtime `363d3d373d3d3d363d73 ‖ impl ‖ 5af43d82803e903d91602b57fd5bf3`, owner appended |
| Safe | guard `checkTransaction(address,uint256,bytes,uint8,uint256,uint256,uint256,address,address,bytes,address)` `0x75f0bb52`, `checkAfterExecution(bytes32,bool)` `0x93271368`, ERC-165 `0xe6d7a83a` (checked by `setGuard` from 1.4.0); 1.5.0 module guard `checkModuleTransaction` `0x728c2972`, `checkAfterModuleExecution` `0x2acc37aa`, `0x58401ed8`; `multiSend(bytes)` `0x8d80ff0a` over packed `(uint8 operation, address to, uint256 value, uint256 dataLength, bytes data)`; guard slot `0x4a20…34c8` |
| Compiler | solc 0.8.30, via-IR, no metadata (deterministic CREATE2 addresses) |

## Next

- the hook against Kernel v4 once its addresses are published (the scoped-hook signature is implemented, not yet run against real v4 code)
- an external audit before any mainnet deployment
