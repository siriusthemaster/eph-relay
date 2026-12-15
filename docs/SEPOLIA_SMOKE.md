**Sepolia smoke test**

Deployer and governor (testnet only): [0x443A02491ed123d2fd4b78f2DEb470534Ca0f796](https://sepolia.etherscan.io/address/0x443A02491ed123d2fd4b78f2DEb470534Ca0f796)

Contracts:

- bountyPool: [0x443A02491ed123d2fd4b78f2DEb470534Ca0f796](https://sepolia.etherscan.io/address/0x443A02491ed123d2fd4b78f2DEb470534Ca0f796)
- delegate: [0x812312156f17B5e2fe677627180d89c6b90e4A66](https://sepolia.etherscan.io/address/0x812312156f17B5e2fe677627180d89c6b90e4A66)
- deployer: [0x443A02491ed123d2fd4b78f2DEb470534Ca0f796](https://sepolia.etherscan.io/address/0x443A02491ed123d2fd4b78f2DEb470534Ca0f796)
- forwarder: [0x047058f5b7E72117678fdEd23bfc9A026d73D541](https://sepolia.etherscan.io/address/0x047058f5b7E72117678fdEd23bfc9A026d73D541)
- governor: [0x443A02491ed123d2fd4b78f2DEb470534Ca0f796](https://sepolia.etherscan.io/address/0x443A02491ed123d2fd4b78f2DEb470534Ca0f796)
- oracle: [0x02B2ecEa7dF76cC75b8C5Dd4F83Cd413fCE869df](https://sepolia.etherscan.io/address/0x02B2ecEa7dF76cC75b8C5Dd4F83Cd413fCE869df)
- params: [0x9C5A055761Dd5361dC406d6B724566940147a7E0](https://sepolia.etherscan.io/address/0x9C5A055761Dd5361dC406d6B724566940147a7E0)
- permit2: [0x000000000022D473030F116dDEE9F6B43aC78BA3](https://sepolia.etherscan.io/address/0x000000000022D473030F116dDEE9F6B43aC78BA3)
- registry: [0xD4Cbf9D6eDb57B10A2c1D19372591F2AEA0B1128](https://sepolia.etherscan.io/address/0xD4Cbf9D6eDb57B10A2c1D19372591F2AEA0B1128)
- spot: [0x72Cd7E5849f67ab774698322ddc29aF092Dd8568](https://sepolia.etherscan.io/address/0x72Cd7E5849f67ab774698322ddc29aF092Dd8568)
- tEPH: [0x4F405B4468b3D041444cB933cf6Ea24c06330139](https://sepolia.etherscan.io/address/0x4F405B4468b3D041444cB933cf6Ea24c06330139)
- tPLAIN: [0x8359d1D578C2Db66665a5b740EDe9D4A7c493171](https://sepolia.etherscan.io/address/0x8359d1D578C2Db66665a5b740EDe9D4A7c493171)
- tank: [0x40a4B5b4d2F8Cf00457FF40f8e5C9B934a261e9C](https://sepolia.etherscan.io/address/0x40a4B5b4d2F8Cf00457FF40f8e5C9B934a261e9C)

| Step | Gas | Link | Note |
|---|---:|---|---|
| queue admit ephemeral relayer | 369,576 | [tx](https://sepolia.etherscan.io/tx/0x8158542f2b13cb0b8d8c5b6eb257ccedef20070675f043cac1e3f3bdeb200c5b) |  |
| queue admit external relayer | 369,576 | [tx](https://sepolia.etherscan.io/tx/0x28437a86f8b0c43608b0430c77fd3d9eabb92d2adc7ef00aa61fa9453e0c8d08) |  |
| queue LATE_GRACE 30 s (testnet speed) | 369,545 | [tx](https://sepolia.etherscan.io/tx/0x1fd1c38b1167963abac7dd2c5386cdd27ed6a0f1f2e648955bf1ffdb300c80e7) |  |
| execute admit ephemeral relayer | 133,524 | [tx](https://sepolia.etherscan.io/tx/0x70e5927d18c39f42905ea50f299debe71db992b9549c66f4769e645fee3f7ef9) |  |
| execute admit external relayer | 133,524 | [tx](https://sepolia.etherscan.io/tx/0xf1da22e6dae23637733512ad881402f65c03563da6023b4940e7f05669058b63) |  |
| execute LATE_GRACE 30 s (testnet speed) | 55,548 | [tx](https://sepolia.etherscan.io/tx/0x9e638a281f8605f861d35920af84158d9170339dc73f938b08ed1ac678c0a6c4) |  |
| queue enable EPH credits | 371,510 | [tx](https://sepolia.etherscan.io/tx/0x33d0a0b31171582345e765c8f8091f161028d09180e3564fce173a4ea50a82f0) |  |
| mint tEPH for ephemeral relayer | 140,237 | [tx](https://sepolia.etherscan.io/tx/0x3dab6c55dd38e3bedaaad800632f4f7aa7a41f2a1bb70df5e17d660e486c4b05) |  |
| mint tEPH for external relayer | 140,237 | [tx](https://sepolia.etherscan.io/tx/0x0c31ae0c707b082494183f37a058180510f1cf224b62e5de2e8a9dd4c2f72f65) |  |
| register ephemeral relayer with the same bond | 394,101 | [tx](https://sepolia.etherscan.io/tx/0xa5517ec62e4a38a15ca54590e630de936f63826c5bc196bdbca36fc3005d8bdd) |  |
| setPolicy tEPH ephemeral relayer | 136,866 | [tx](https://sepolia.etherscan.io/tx/0xa37fa9dc16843693b37ad20a60f5419f28fb40dade88274b98b8987f742f6ad6) |  |
| setPolicy tPLAIN ephemeral relayer | 136,866 | [tx](https://sepolia.etherscan.io/tx/0x96a8c8e6f8bb0f0a54054da0628adc15bb0da1381ccb187515fe2f41bd6fb6da) |  |
| register external relayer with the same bond | 394,089 | [tx](https://sepolia.etherscan.io/tx/0xc9d0881b1600a9057643dd98f934a17d3031a54ac13440741335926bb141cd94) |  |
| setPolicy tEPH external relayer | 136,866 | [tx](https://sepolia.etherscan.io/tx/0xf8c4154de212d8d98a94daab7d9c3429b0b6cf1b89546b7fe0410fa2003f0fff) |  |
| setPolicy tPLAIN external relayer | 136,866 | [tx](https://sepolia.etherscan.io/tx/0x799ced94460cd0c177a73206a60daed00482115e500536a6036f20eb615bfc27) |  |
| mint tEPH to a token-only stealth address | 140,237 | [tx](https://sepolia.etherscan.io/tx/0x7531a8b44b379b0de7f7c9399146325d83f710f8d59f3e0f8a83c4d2a165b950) |  |
| withdraw: EIP-2612 permit, tEPH, relayer fee from the token | 402,512 | [tx](https://sepolia.etherscan.io/tx/0x9c195ecad261afd0b69d13a84aec5d03e16fc7831171fb479434d3bee790a6f7) |  |
| mint tPLAIN to a token-only stealth address | 238,109 | [tx](https://sepolia.etherscan.io/tx/0xb2b90ef85e04b2672e6e731ab48eb656adcbf34d28a24b52bed3dba51eeb0ba1) |  |
| withdraw: EIP-7702 first use, token without permit | 630,815 | [tx](https://sepolia.etherscan.io/tx/0x94fd0500e7a2a7d12303dc5ff554a4ba9da04c568fcfb0c13598cf66e6161303) |  |
| integrator prepays ETH credits | 139,521 | [tx](https://sepolia.etherscan.io/tx/0xaf515eec4007d7cfd4a41536c136fba0a708d390bd1c964d414c9c1ac6c6125a) |  |
| mint tPLAIN for sponsored by ETH credits (ephemeral relayer) | 140,177 | [tx](https://sepolia.etherscan.io/tx/0x6b1355845382efb11712fb0e418583dca67a0340912317546d6f23854d0cb3da) |  |
| withdraw: sponsored by ETH credits (ephemeral relayer) | 664,444 | [tx](https://sepolia.etherscan.io/tx/0x1674fb3afb550c67be3e27118d4c8a039d2dfa6261aea010a00430ffa08b920b) |  |
| relayer claims ETH from the tank | 32,634 | [tx](https://sepolia.etherscan.io/tx/0xe868bb1308038f3f2a8905e68c601fc85f23754a66dfca5d4640e15215212c70) |  |
| buyWithEph while EPH credits are closed |  |  | reverted with EphCreditsClosed |
| mint tEPH for the integrator | 140,213 | [tx](https://sepolia.etherscan.io/tx/0x0f035f7fc713af7de808026a39eb08b12c47b9c6fd39ca1dafe047b465364974) |  |
| integrator approves the tank | 128,114 | [tx](https://sepolia.etherscan.io/tx/0x0ea65fdc38846905d7f3e4ca39cca4ac1869635be510e6b5495f5135766dd3d1) |  |
| execute enable EPH credits | 56,341 | [tx](https://sepolia.etherscan.io/tx/0x20e4bfaddc02c77d30d747059c7167f27f7f11dcfb111ba8a380289d747a4390) |  |
| oracle poke | 352,761 | [tx](https://sepolia.etherscan.io/tx/0x7930e7db88554b2b2730d1817adbf91cb7601f3a4d9e4258f74bcc9118ae8686) |  |
| oracle poke | 260,506 | [tx](https://sepolia.etherscan.io/tx/0xa599977accc2d9777c40975856e46fdd4a225934d6b3fac170c4486bc0264eaf) |  |
| oracle poke | 162,586 | [tx](https://sepolia.etherscan.io/tx/0x1c3adcdc327773aa8b9131fe2a7c6786165155c03cc5218623654e2e99449f6a) |  |
| oracle poke | 162,586 | [tx](https://sepolia.etherscan.io/tx/0xb4a5f6062af678f93e28ffbd9c542624f944634fcdfa1aae481f8b302f098b7d) |  |
| integrator buys EPH credits (TWAP minus 30%) | 510,705 | [tx](https://sepolia.etherscan.io/tx/0x15203cf42b04a727ee10e018201574c06cd736a2f8b21b722f3e972b59c6b33e) |  |
| mint tPLAIN for sponsored by EPH credits (external relayer) | 140,177 | [tx](https://sepolia.etherscan.io/tx/0x54d57e0bb5598ec0b8393006fcf06be7f250b823a9259f251b3243ccd4f230bf) |  |
| withdraw: sponsored by EPH credits (external relayer) | 676,971 | [tx](https://sepolia.etherscan.io/tx/0x09be95cdb522446d0a00a473c055cadc399ecaf0859217c93a7b403a9a08e4ee) |  |
| relayer claims tEPH from the tank | 50,796 | [tx](https://sepolia.etherscan.io/tx/0x56f5b459aaaffb354ea606773477d8eee5937162d9dd31b50351f971d60419bc) |  |
| mint tPLAIN for the slash drill | 42,257 | [tx](https://sepolia.etherscan.io/tx/0x95972cdbcf75a5eeb34916b341aa4b9745aebd1574fde42be9285c187985de77) |  |
| watcher executes the late withdrawal | 398,084 | [tx](https://sepolia.etherscan.io/tx/0x3f7a6dc360271c6273590f1bffb780fe4e76e1237945b33527aa68eb983b0908) | earns the fee |
| automatic slash: 2% of MIN_BOND | 420,924 | [tx](https://sepolia.etherscan.io/tx/0x21790c42173a3c779da6c2425058aee31adc869c46bec0ce8a06e4ea93e90f80) |  |
| bounty pool received (automatic slash) |  |  | 18000 tEPH |
| queue governance slash (eject, 10%) | 480,009 | [tx](https://sepolia.etherscan.io/tx/0x551708d59babe3759e29b7fe978bc652086d9c9803b991c47b95fc4bb35321c7) |  |
| execute governance slash | 113,096 | [tx](https://sepolia.etherscan.io/tx/0xdac1391a96c5616087a28c1e2da47dcaeabf72d5bcb62e7c03ebedb80226a7c5) |  |
| bounty pool received (governance slash) |  |  | 98000 tEPH |

Run at 08/12/2026, 16:04:16 (Bratislava time). tEPH is a worthless test token standing in for $EPH. Not reviewed. Not mainnet.
