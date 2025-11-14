# KipuBankV3

KipuBankV3 es la evolución DeFi de KipuBank: permite depositar ETH, USDC o cualquier token ERC20 soportado por Uniswap V2, convierte automáticamente a USDC y acredita el resultado en el balance del usuario en USDC (smallest units). El contrato respeta un `bankCap` total en USDC y mantiene controles de seguridad y accesos administrativos.

---

## ✅ Características principales

- Acepta depósitos de:
  - ETH (swap ETH -> USDC)
  - USDC (almacena directamente)
  - ERC20 con par en Uniswap V2 (swap token -> USDC). Se intentan rutas directas y vía WETH.
- Convierte automáticamente cualquier token a **USDC** usando **Uniswap V2 Router** y acredita al usuario.
- Balances denominados en **USDC smallest units** (ej. USDC = 6 decimales).
- Respeta `bankCap` (en USDC). Antes de ejecutar un swap se calcula el `minAmountOut` y se verifica que TVL + minAmountOut ≤ bankCap; si no, la operación revierte.
- Funciones de retiro:
  - `withdrawUSDC` — retirar USDC directamente.
  - `withdrawAsETH` — convertir USDC -> ETH on-chain y enviar ETH al usuario.
- Seguridad: `ReentrancyGuard`, `SafeERC20`, permisos con `AccessControl`, slippage control y manejo seguro de approvals.
- Admin puede extraer **solo surplus** (fondos no asignados a usuarios) a una dirección multisig con `withdrawSurplusTo`.

---

## Archivos

KipuBankV3/
├─ src/
│ └─ KipuBankV3.sol
├─ README.md


Al desplegar, debes pasar como constructor:

- `router` — Uniswap V2 Router (Sepolia) — **pasa la dirección del router en Sepolia**.  
- `usdc` — dirección del token USDC en Sepolia (6 decimales).  
- `weth` — dirección WETH para la red.  
- `bankCapUSDC` — ej. `100000000` representa 100 USDC (100 * 10^6).  
- `maxWithdrawalThresholdUSDC` — ej. `1000000` representa 1 USDC (1 * 10^6).  
- `maxSlippageBP` — ej. `100` = 1%.  
- `usdcDecimals` — normalmente `6`.

---

## Cómo desplegar en Remix (Sepolia) — pasos exactos

1. Abre https://remix.ethereum.org  
2. Crea un nuevo archivo `src/KipuBankV3.sol` y pega el contrato (tal cual).  
3. Compila:
   - Solidity compiler: `0.8.20` (o la versión especificada en pragma).
   - Enable optimization: `true`, runs = `200`.
4. Deploy:
   - En **Deploy & Run Transactions** selecciona **Injected Provider - MetaMask**.
   - Conecta MetaMask a **Sepolia** y asegúrate de tener ETH de test.
   - Inserta los argumentos del constructor (ver sección Parámetros).
   - Haz click en **Deploy** y confirma en MetaMask.
   - Copia la dirección desplegada.
5. Verificar en Etherscan:
   - En Remix: `File` → `Flatten` (archivo a un solo fichero).  
   - Ve a Sepolia Etherscan → `Verify and Publish Contract` → pega el flattened → selecciona versión del compilador y `Optimization = Yes (200)` → Verify.
   - Si Etherscan arroja errores de imports, usa exactamente el flattened de Remix.

---

## Cómo interactuar (ejemplos)

- `depositETH(deadline)` — enviar ETH junto a la llamada; deadline por ejemplo `block.timestamp + 300`.
- `depositToken(tokenAddr, amount, deadline)` — hacer `approve(contract, amount)` previamente desde tu wallet y luego llamar.
  - Si `tokenAddr == USDC`, se acreditará directamente (no swap).
  - Si otro token, intentará swap en Uniswap V2 (`token->USDC` o `token->WETH->USDC`).
- `withdrawUSDC(amount)` — retirar USDC.
- `withdrawAsETH(amountUSDC, deadline)` — convierte USDC a ETH y envía ETH al usuario.
- `withdrawSurplusTo(multisigAddr, amount)` — ADMIN ONLY: retirar surplus (USDC no asignado a balances).

---

## Notas de diseño / trade-offs

- **Bank cap en USDC**: simplifica la contabilidad y las verificaciones (todo se guarda en USDC).
- **Rutas**: se prueban rutas directas y vía WETH; no se intentan rutas multi-hop complejas por simplicidad/seguridad.
- **Slippage**: se exige un `minAmountOut` y se utiliza `maxSlippageBP`. Si el mercado se mueve por debajo del `minAmountOut`, la operación revertirá (seguridad contra front-run y MEV).
- **Fees on transfer**: el contrato usa las funciones `SupportingFeeOnTransferTokens` para mayor compatibilidad.
- **receive()**: el contrato acepta ETH pero **no** acredita automáticamente; los usuarios deben llamar a `depositETH()` para asegurar swap/cap-check.
- **Surplus-only admin withdraw**: admin sólo puede mover fondos no asignados a usuarios (surplus), esto evita retiros de fondos de usuarios.

---

## Recomendaciones de seguridad y operativas

- No uses claves privadas de admin en entornos inseguros; opera con multisig + timelock en producción.
- Testea swaps con cantidades pequeñas en Sepolia antes de operar a gran escala.
- Mantén `maxSlippageBP` conservador (ej. 100 = 1%).
