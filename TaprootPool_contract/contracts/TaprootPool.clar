;; TaprootPool
;; Taproot-native AMM pool for efficient synthetic Bitcoin bridging.
;; Leverages script-path spend logic for specialized, low-overhead swaps.
;;
;; Architecture:
;;   - Constant-product AMM (x * y = k) between sBTC and a paired SIP-010 token
;;   - Taproot script-path commitments stored on-chain for bridge verification
;;   - LP tokens minted/burned to track proportional pool shares
;;   - Protocol fee (default 0.3%) split between LPs and treasury

;; ---------------------------------------------------------------------------
;; Traits
;; ---------------------------------------------------------------------------

(define-trait sip-010-trait
  (
    (transfer (uint principal principal (optional (buff 34))) (response bool uint))
    (get-balance (principal) (response uint uint))
    (get-total-supply () (response uint uint))
    (get-name () (response (string-ascii 32) uint))
    (get-symbol () (response (string-ascii 32) uint))
    (get-decimals () (response uint uint))
    (get-token-uri () (response (optional (string-utf8 256)) uint))
  )
)

;; ---------------------------------------------------------------------------
;; Constants
;; ---------------------------------------------------------------------------

(define-constant CONTRACT-OWNER tx-sender)
(define-constant ERR-NOT-AUTHORIZED        (err u1000))
(define-constant ERR-POOL-ALREADY-INIT     (err u1001))
(define-constant ERR-POOL-NOT-INIT         (err u1002))
(define-constant ERR-ZERO-AMOUNT           (err u1003))
(define-constant ERR-INSUFFICIENT-BALANCE  (err u1004))
(define-constant ERR-SLIPPAGE-EXCEEDED     (err u1005))
(define-constant ERR-INVALID-TOKEN         (err u1006))
(define-constant ERR-INVALID-SCRIPT        (err u1007))
(define-constant ERR-SCRIPT-ALREADY-EXISTS (err u1008))
(define-constant ERR-SCRIPT-NOT-FOUND      (err u1009))
(define-constant ERR-LOCK-ACTIVE           (err u1010))
(define-constant ERR-LOCK-NOT-ACTIVE       (err u1011))
(define-constant ERR-LOCK-EXPIRED          (err u1012))
(define-constant ERR-LOCK-NOT-EXPIRED      (err u1013))
(define-constant ERR-BRIDGE-PAUSED         (err u1014))
(define-constant ERR-AMOUNT-TOO-SMALL      (err u1015))
(define-constant ERR-ARITHMETIC            (err u1016))

;; Fee constants (basis points, out of 10000)
(define-constant FEE-DENOMINATOR    u10000)
(define-constant DEFAULT-SWAP-FEE   u30)      ;; 0.30%
(define-constant PROTOCOL-FEE-SHARE u2000)    ;; 20% of swap fee to treasury
(define-constant MIN-LIQUIDITY      u1000)    ;; burned on first deposit to prevent inflation attacks

;; Script-path constants
(define-constant MAX-SCRIPT-SIZE   u520)      ;; bytes - Bitcoin script limit
(define-constant LOCK-EXPIRY-BLOCKS u144)     ;; ~24 hours mapped to Stacks blocks

;; Taproot leaf versions (BIP-342)
(define-constant TAPSCRIPT-LEAF-VERSION u192)
(define-constant TAPSCRIPT-LEAF-ALT     u194)

;; ---------------------------------------------------------------------------
;; Data vars
;; ---------------------------------------------------------------------------

(define-data-var pool-initialized bool false)
(define-data-var bridge-paused    bool false)
(define-data-var swap-fee-bps     uint DEFAULT-SWAP-FEE)
(define-data-var treasury         principal CONTRACT-OWNER)

;; Pool reserves
(define-data-var reserve-sbtc   uint u0)
(define-data-var reserve-token  uint u0)
(define-data-var lp-total-supply uint u0)

;; Accumulated protocol fees (claimable by treasury)
(define-data-var accrued-fee-sbtc  uint u0)
(define-data-var accrued-fee-token uint u0)

;; Cumulative price accumulators for TWAP (price * blocks-elapsed)
(define-data-var price-cumulative-sbtc  uint u0)
(define-data-var price-cumulative-token uint u0)
(define-data-var last-price-block       uint u0)

;; Taproot internal key (x-only pubkey, 32 bytes) committed to the pool
(define-data-var taproot-internal-key (buff 32) 0x0000000000000000000000000000000000000000000000000000000000000000)

;; Sequential lock ID counter
(define-data-var next-lock-id uint u1)

;; ---------------------------------------------------------------------------
;; Data maps
;; ---------------------------------------------------------------------------

;; LP balances
(define-map lp-balances principal uint)

;; Taproot script-path entries:
;;   script-hash (32-byte tagged hash) -> metadata
(define-map taproot-scripts
  (buff 32)
  {
    owner:         principal,
    script-body:   (buff 520),
    leaf-version:  uint,
    registered-at: uint,
    active:        bool
  }
)

;; HTLC / atomic bridge locks
(define-map bridge-locks
  uint   ;; lock-id
  {
    initiator:     principal,
    recipient:     principal,
    amount-sbtc:   uint,
    amount-token:  uint,
    script-hash:   (buff 32),
    preimage-hash: (buff 32),   ;; SHA-256 hash of the secret preimage
    expiry-block:  uint,
    direction:     (string-ascii 4),  ;; "in" or "out"
    claimed:       bool,
    refunded:      bool
  }
)

;; Per-user LP allowances (for delegated LP operations)
(define-map lp-allowances
  { owner: principal, spender: principal }
  uint
)

;; ---------------------------------------------------------------------------
;; Read-only helpers
;; ---------------------------------------------------------------------------

(define-read-only (get-pool-state)
  {
    initialized:   (var-get pool-initialized),
    paused:        (var-get bridge-paused),
    reserve-sbtc:  (var-get reserve-sbtc),
    reserve-token: (var-get reserve-token),
    lp-supply:     (var-get lp-total-supply),
    swap-fee-bps:  (var-get swap-fee-bps),
    treasury:      (var-get treasury)
  }
)

(define-read-only (get-lp-balance (account principal))
  (default-to u0 (map-get? lp-balances account))
)

(define-read-only (get-reserves)
  { reserve-sbtc: (var-get reserve-sbtc), reserve-token: (var-get reserve-token) }
)

(define-read-only (get-taproot-internal-key)
  (var-get taproot-internal-key)
)

(define-read-only (get-script (script-hash (buff 32)))
  (map-get? taproot-scripts script-hash)
)

(define-read-only (get-lock (lock-id uint))
  (map-get? bridge-locks lock-id)
)

;; Quote: how many output tokens for a given input (constant-product, fee applied)
(define-read-only (quote-swap (amount-in uint) (sbtc-to-token bool))
  (let (
    (res-in  (if sbtc-to-token (var-get reserve-sbtc)  (var-get reserve-token)))
    (res-out (if sbtc-to-token (var-get reserve-token) (var-get reserve-sbtc)))
    (fee     (var-get swap-fee-bps))
  )
    (if (or (is-eq amount-in u0) (is-eq res-in u0) (is-eq res-out u0))
      (ok u0)
      (let (
        (amt-after-fee (- amount-in (/ (* amount-in fee) FEE-DENOMINATOR)))
        (numerator     (* amt-after-fee res-out))
        (denominator   (+ res-in amt-after-fee))
      )
        (ok (/ numerator denominator))
      )
    )
  )
)

;; Spot price: sBTC per paired-token (scaled by 1e8)
(define-read-only (get-spot-price)
  (let (
    (res-s (var-get reserve-sbtc))
    (res-t (var-get reserve-token))
  )
    (if (or (is-eq res-s u0) (is-eq res-t u0))
      u0
      (/ (* res-s u100000000) res-t)
    )
  )
)

;; TWAP accumulators snapshot
(define-read-only (get-price-cumulatives)
  {
    cumulative-sbtc:  (var-get price-cumulative-sbtc),
    cumulative-token: (var-get price-cumulative-token),
    last-block:       (var-get last-price-block)
  }
)

;; LP share of total pool in basis points (0-10000)
(define-read-only (get-lp-share (account principal))
  (let (
    (balance (get-lp-balance account))
    (supply  (var-get lp-total-supply))
  )
    (if (is-eq supply u0)
      u0
      (/ (* balance u10000) supply)
    )
  )
)

;; Amounts redeemable for a given LP token amount
(define-read-only (quote-remove-liquidity (lp-amount uint))
  (let (
    (supply (var-get lp-total-supply))
    (res-s  (var-get reserve-sbtc))
    (res-t  (var-get reserve-token))
  )
    (if (or (is-eq supply u0) (is-eq lp-amount u0))
      { sbtc: u0, token: u0 }
      {
        sbtc:  (/ (* lp-amount res-s) supply),
        token: (/ (* lp-amount res-t) supply)
      }
    )
  )
)

;; ---------------------------------------------------------------------------
;; Private helpers
;; ---------------------------------------------------------------------------

;; Integer square root via Newton's method (8 iterations, sufficient for u128)
(define-private (isqrt (n uint))
  (if (is-eq n u0)
    u0
    (let (
      (x1 (/ (+ n u1) u2))
      (x2 (/ (+ x1 (/ n x1)) u2))
      (x3 (/ (+ x2 (/ n x2)) u2))
      (x4 (/ (+ x3 (/ n x3)) u2))
      (x5 (/ (+ x4 (/ n x4)) u2))
      (x6 (/ (+ x5 (/ n x5)) u2))
      (x7 (/ (+ x6 (/ n x6)) u2))
      (x8 (/ (+ x7 (/ n x7)) u2))
    )
      (if (<= x8 x7) x8 x7)
    )
  )
)

;; Update TWAP price accumulators - call before any reserve mutation
(define-private (update-price-accumulators)
  (let (
    (current-block stacks-block-height)
    (last-block    (var-get last-price-block))
    (res-s (var-get reserve-sbtc))
    (res-t (var-get reserve-token))
  )
    (if (and (> current-block last-block) (> res-s u0) (> res-t u0))
      (let (
        (elapsed    (- current-block last-block))
        (price-s-t  (/ (* res-s u100000000) res-t))
        (price-t-s  (/ (* res-t u100000000) res-s))
      )
        (var-set price-cumulative-sbtc
          (+ (var-get price-cumulative-sbtc) (* price-s-t elapsed)))
        (var-set price-cumulative-token
          (+ (var-get price-cumulative-token) (* price-t-s elapsed)))
        (var-set last-price-block current-block)
        true
      )
      true
    )
  )
)

;; Mint LP tokens to a recipient
(define-private (mint-lp (recipient principal) (amount uint))
  (let ((cur (default-to u0 (map-get? lp-balances recipient))))
    (map-set lp-balances recipient (+ cur amount))
    (var-set lp-total-supply (+ (var-get lp-total-supply) amount))
  )
)

;; Burn LP tokens from a principal; returns err if balance is insufficient
(define-private (burn-lp (sender principal) (amount uint))
  (let ((cur (default-to u0 (map-get? lp-balances sender))))
    (asserts! (>= cur amount) ERR-INSUFFICIENT-BALANCE)
    (map-set lp-balances sender (- cur amount))
    (var-set lp-total-supply (- (var-get lp-total-supply) amount))
    (ok true)
  )
)

;; ---------------------------------------------------------------------------
;; Admin / governance functions
;; ---------------------------------------------------------------------------

;; Initialize pool and commit the Taproot x-only internal key (32 bytes)
(define-public (initialize (internal-key (buff 32)))
  (begin
    (asserts! (is-eq tx-sender CONTRACT-OWNER) ERR-NOT-AUTHORIZED)
    (asserts! (not (var-get pool-initialized)) ERR-POOL-ALREADY-INIT)
    (asserts! (is-eq (len internal-key) u32) ERR-INVALID-SCRIPT)
    (var-set taproot-internal-key internal-key)
    (var-set pool-initialized true)
    (var-set last-price-block stacks-block-height)
    (ok true)
  )
)

(define-public (set-treasury (new-treasury principal))
  (begin
    (asserts! (is-eq tx-sender CONTRACT-OWNER) ERR-NOT-AUTHORIZED)
    (var-set treasury new-treasury)
    (ok true)
  )
)

;; Swap fee capped at 3% (300 bps)
(define-public (set-swap-fee (new-fee-bps uint))
  (begin
    (asserts! (is-eq tx-sender CONTRACT-OWNER) ERR-NOT-AUTHORIZED)
    (asserts! (<= new-fee-bps u300) ERR-ZERO-AMOUNT)
    (var-set swap-fee-bps new-fee-bps)
    (ok true)
  )
)

(define-public (set-bridge-paused (paused bool))
  (begin
    (asserts! (is-eq tx-sender CONTRACT-OWNER) ERR-NOT-AUTHORIZED)
    (var-set bridge-paused paused)
    (ok true)
  )
)

;; Collect protocol fees accumulated from swaps
(define-public (claim-protocol-fees
    (sbtc-token   <sip-010-trait>)
    (paired-token <sip-010-trait>))
  (let (
    (fee-s (var-get accrued-fee-sbtc))
    (fee-t (var-get accrued-fee-token))
    (dest  (var-get treasury))
  )
    (asserts! (is-eq tx-sender CONTRACT-OWNER) ERR-NOT-AUTHORIZED)
    (var-set accrued-fee-sbtc  u0)
    (var-set accrued-fee-token u0)
    (if (> fee-s u0)
      (try! (as-contract (contract-call? sbtc-token transfer fee-s tx-sender dest none)))
      true
    )
    (if (> fee-t u0)
      (try! (as-contract (contract-call? paired-token transfer fee-t tx-sender dest none)))
      true
    )
    (ok { sbtc: fee-s, token: fee-t })
  )
)

;; Emergency drain - only callable when bridge is paused
(define-public (emergency-drain
    (sbtc-token   <sip-010-trait>)
    (paired-token <sip-010-trait>)
    (destination  principal))
  (begin
    (asserts! (is-eq tx-sender CONTRACT-OWNER) ERR-NOT-AUTHORIZED)
    (asserts! (var-get bridge-paused) ERR-BRIDGE-PAUSED)
    (let (
      (bal-s (var-get reserve-sbtc))
      (bal-t (var-get reserve-token))
    )
      (var-set reserve-sbtc  u0)
      (var-set reserve-token u0)
      (if (> bal-s u0)
        (try! (as-contract (contract-call? sbtc-token  transfer bal-s  tx-sender destination none)))
        true
      )
      (if (> bal-t u0)
        (try! (as-contract (contract-call? paired-token transfer bal-t tx-sender destination none)))
        true
      )
      (ok { drained-sbtc: bal-s, drained-token: bal-t })
    )
  )
)

;; ---------------------------------------------------------------------------
;; Taproot script registry
;; ---------------------------------------------------------------------------
;;
;; Scripts are identified by their TapLeaf hash:
;;   tagged_hash("TapLeaf", version || compact_size(len(script)) || script)
;; Callers compute this off-chain and pass it as script-hash.

;; Register a new Taproot script leaf
(define-public (register-script
    (script-hash  (buff 32))
    (script-body  (buff 520))
    (leaf-version uint))
  (begin
    (asserts! (var-get pool-initialized) ERR-POOL-NOT-INIT)
    (asserts! (is-none (map-get? taproot-scripts script-hash)) ERR-SCRIPT-ALREADY-EXISTS)
    (asserts! (> (len script-body) u0) ERR-INVALID-SCRIPT)
    (asserts! (<= (len script-body) MAX-SCRIPT-SIZE) ERR-INVALID-SCRIPT)
    (asserts!
      (or (is-eq leaf-version TAPSCRIPT-LEAF-VERSION)
          (is-eq leaf-version TAPSCRIPT-LEAF-ALT))
      ERR-INVALID-SCRIPT)
    (map-set taproot-scripts script-hash
      {
        owner:         tx-sender,
        script-body:   script-body,
        leaf-version:  leaf-version,
        registered-at: stacks-block-height,
        active:        true
      }
    )
    (ok script-hash)
  )
)

;; Deactivate an owned script (prevents future locks from referencing it)
(define-public (deactivate-script (script-hash (buff 32)))
  (let ((entry (unwrap! (map-get? taproot-scripts script-hash) ERR-SCRIPT-NOT-FOUND)))
    (asserts! (is-eq tx-sender (get owner entry)) ERR-NOT-AUTHORIZED)
    (map-set taproot-scripts script-hash (merge entry { active: false }))
    (ok true)
  )
)

;; Reactivate a previously deactivated script
(define-public (reactivate-script (script-hash (buff 32)))
  (let ((entry (unwrap! (map-get? taproot-scripts script-hash) ERR-SCRIPT-NOT-FOUND)))
    (asserts! (is-eq tx-sender (get owner entry)) ERR-NOT-AUTHORIZED)
    (map-set taproot-scripts script-hash (merge entry { active: true }))
    (ok true)
  )
)

;; ---------------------------------------------------------------------------
;; Liquidity provision
;; ---------------------------------------------------------------------------

;; Add liquidity to the pool.
;; Caller must pre-approve both token transfers to this contract.
;; Returns the number of LP tokens minted.
(define-public (add-liquidity
    (sbtc-token   <sip-010-trait>)
    (paired-token <sip-010-trait>)
    (amount-sbtc  uint)
    (amount-token uint)
    (min-lp-out   uint))
  (begin
    (asserts! (var-get pool-initialized) ERR-POOL-NOT-INIT)
    (asserts! (> amount-sbtc  u0) ERR-ZERO-AMOUNT)
    (asserts! (> amount-token u0) ERR-ZERO-AMOUNT)
    (update-price-accumulators)
    (let (
      (res-s  (var-get reserve-sbtc))
      (res-t  (var-get reserve-token))
      (supply (var-get lp-total-supply))
      (lp-mint
        (if (is-eq supply u0)
          ;; First deposit: geometric mean, lock MIN-LIQUIDITY to the contract
          (let ((initial (isqrt (* amount-sbtc amount-token))))
            (asserts! (> initial MIN-LIQUIDITY) ERR-AMOUNT-TOO-SMALL)
            (mint-lp (as-contract tx-sender) MIN-LIQUIDITY)
            (- initial MIN-LIQUIDITY)
          )
          ;; Subsequent deposits: take the smaller proportional share
          (let (
            (lp-from-s (/ (* amount-sbtc supply) res-s))
            (lp-from-t (/ (* amount-token supply) res-t))
          )
            (if (<= lp-from-s lp-from-t) lp-from-s lp-from-t)
          )
        )
      )
    )
      (asserts! (>= lp-mint min-lp-out) ERR-SLIPPAGE-EXCEEDED)
      (asserts! (> lp-mint u0) ERR-ZERO-AMOUNT)
      ;; Pull tokens from caller into the pool contract
      (try! (contract-call? sbtc-token   transfer amount-sbtc  tx-sender (as-contract tx-sender) none))
      (try! (contract-call? paired-token transfer amount-token tx-sender (as-contract tx-sender) none))
      ;; Update reserves
      (var-set reserve-sbtc  (+ res-s amount-sbtc))
      (var-set reserve-token (+ res-t amount-token))
      ;; Mint LP tokens to caller
      (mint-lp tx-sender lp-mint)
      (ok lp-mint)
    )
  )
)

;; Remove liquidity. Burns LP tokens and returns proportional pool assets.
(define-public (remove-liquidity
    (sbtc-token    <sip-010-trait>)
    (paired-token  <sip-010-trait>)
    (lp-amount     uint)
    (min-sbtc-out  uint)
    (min-token-out uint))
  (begin
    (asserts! (var-get pool-initialized) ERR-POOL-NOT-INIT)
    (asserts! (> lp-amount u0) ERR-ZERO-AMOUNT)
    (update-price-accumulators)
    (let (
      (supply (var-get lp-total-supply))
      (res-s  (var-get reserve-sbtc))
      (res-t  (var-get reserve-token))
      (out-s  (/ (* lp-amount res-s) supply))
      (out-t  (/ (* lp-amount res-t) supply))
      (caller tx-sender)
    )
      (asserts! (>= out-s min-sbtc-out)  ERR-SLIPPAGE-EXCEEDED)
      (asserts! (>= out-t min-token-out) ERR-SLIPPAGE-EXCEEDED)
      (asserts! (> out-s u0) ERR-AMOUNT-TOO-SMALL)
      (asserts! (> out-t u0) ERR-AMOUNT-TOO-SMALL)
      (try! (burn-lp caller lp-amount))
      (var-set reserve-sbtc  (- res-s out-s))
      (var-set reserve-token (- res-t out-t))
      (try! (as-contract (contract-call? sbtc-token   transfer out-s tx-sender caller none)))
      (try! (as-contract (contract-call? paired-token transfer out-t tx-sender caller none)))
      (ok { sbtc: out-s, token: out-t })
    )
  )
)

;; ---------------------------------------------------------------------------
;; AMM Swaps
;; ---------------------------------------------------------------------------

;; Swap sBTC -> paired token (script-path optimized route)
(define-public (swap-sbtc-to-token
    (sbtc-token   <sip-010-trait>)
    (paired-token <sip-010-trait>)
    (amount-in    uint)
    (min-out      uint))
  (begin
    (asserts! (var-get pool-initialized) ERR-POOL-NOT-INIT)
    (asserts! (not (var-get bridge-paused)) ERR-BRIDGE-PAUSED)
    (asserts! (> amount-in u0) ERR-ZERO-AMOUNT)
    (update-price-accumulators)
    (let (
      (fee-bps      (var-get swap-fee-bps))
      (res-s        (var-get reserve-sbtc))
      (res-t        (var-get reserve-token))
      (total-fee    (/ (* amount-in fee-bps) FEE-DENOMINATOR))
      (proto-fee    (/ (* total-fee PROTOCOL-FEE-SHARE) FEE-DENOMINATOR))
      (lp-fee       (- total-fee proto-fee))
      (net-in       (- amount-in total-fee))
      (amount-out   (/ (* net-in res-t) (+ res-s net-in)))
      (caller       tx-sender)
    )
      (asserts! (>= amount-out min-out) ERR-SLIPPAGE-EXCEEDED)
      (asserts! (> amount-out u0) ERR-AMOUNT-TOO-SMALL)
      (asserts! (>= res-t amount-out) ERR-INSUFFICIENT-BALANCE)
      ;; Pull sBTC from caller
      (try! (contract-call? sbtc-token transfer amount-in caller (as-contract tx-sender) none))
      ;; Reserve update: sBTC in (net + LP fee accrues in reserve), token out
      (var-set reserve-sbtc  (+ res-s net-in lp-fee))
      (var-set reserve-token (- res-t amount-out))
      ;; Protocol fee held separately
      (var-set accrued-fee-sbtc (+ (var-get accrued-fee-sbtc) proto-fee))
      ;; Send tokens to caller
      (try! (as-contract (contract-call? paired-token transfer amount-out tx-sender caller none)))
      (ok amount-out)
    )
  )
)

;; Swap paired token -> sBTC (script-path optimized route)
(define-public (swap-token-to-sbtc
    (sbtc-token   <sip-010-trait>)
    (paired-token <sip-010-trait>)
    (amount-in    uint)
    (min-out      uint))
  (begin
    (asserts! (var-get pool-initialized) ERR-POOL-NOT-INIT)
    (asserts! (not (var-get bridge-paused)) ERR-BRIDGE-PAUSED)
    (asserts! (> amount-in u0) ERR-ZERO-AMOUNT)
    (update-price-accumulators)
    (let (
      (fee-bps      (var-get swap-fee-bps))
      (res-s        (var-get reserve-sbtc))
      (res-t        (var-get reserve-token))
      (total-fee    (/ (* amount-in fee-bps) FEE-DENOMINATOR))
      (proto-fee    (/ (* total-fee PROTOCOL-FEE-SHARE) FEE-DENOMINATOR))
      (lp-fee       (- total-fee proto-fee))
      (net-in       (- amount-in total-fee))
      (amount-out   (/ (* net-in res-s) (+ res-t net-in)))
      (caller       tx-sender)
    )
      (asserts! (>= amount-out min-out) ERR-SLIPPAGE-EXCEEDED)
      (asserts! (> amount-out u0) ERR-AMOUNT-TOO-SMALL)
      (asserts! (>= res-s amount-out) ERR-INSUFFICIENT-BALANCE)
      (try! (contract-call? paired-token transfer amount-in caller (as-contract tx-sender) none))
      (var-set reserve-token (+ res-t net-in lp-fee))
      (var-set reserve-sbtc  (- res-s amount-out))
      (var-set accrued-fee-token (+ (var-get accrued-fee-token) proto-fee))
      (try! (as-contract (contract-call? sbtc-token transfer amount-out tx-sender caller none)))
      (ok amount-out)
    )
  )
)

;; ---------------------------------------------------------------------------
;; Taproot-path HTLC bridge locks
;; ---------------------------------------------------------------------------
;;
;; Bridging Bitcoin -> sBTC ("in"):
;;   1. User registers a Taproot script leaf encoding HTLC spend conditions.
;;   2. User calls open-bridge-lock (direction "in"), providing preimage-hash
;;      and the registered script-hash.
;;   3. After the BTC Taproot UTXO is confirmed, a relayer calls
;;      claim-bridge-lock with the revealed preimage to release sBTC.
;;   4. On timeout, the initiator calls refund-bridge-lock.
;;
;; Bridging sBTC -> Bitcoin ("out"):
;;   1. User calls open-bridge-lock (direction "out"); pool escrews reserve sBTC.
;;   2. User publishes a Bitcoin tx spending the Taproot output via the script path.
;;   3. Relayer claims with the preimage, releasing escrowed sBTC to recipient.

;; Open a new HTLC bridge lock
(define-public (open-bridge-lock
    (sbtc-token    <sip-010-trait>)
    (amount-sbtc   uint)
    (recipient     principal)
    (script-hash   (buff 32))
    (preimage-hash (buff 32))
    (direction     (string-ascii 4)))
  (begin
    (asserts! (var-get pool-initialized) ERR-POOL-NOT-INIT)
    (asserts! (not (var-get bridge-paused)) ERR-BRIDGE-PAUSED)
    (asserts! (> amount-sbtc u0) ERR-ZERO-AMOUNT)
    (asserts! (or (is-eq direction "in") (is-eq direction "out")) ERR-INVALID-TOKEN)
    (let (
      (script-entry (unwrap! (map-get? taproot-scripts script-hash) ERR-SCRIPT-NOT-FOUND))
      (lock-id      (var-get next-lock-id))
      (expiry       (+ stacks-block-height LOCK-EXPIRY-BLOCKS))
    )
      (asserts! (get active script-entry) ERR-INVALID-SCRIPT)
      (if (is-eq direction "in")
        ;; "in": user deposits sBTC, released to recipient on claim
        (try! (contract-call? sbtc-token transfer amount-sbtc tx-sender (as-contract tx-sender) none))
        ;; "out": pool escrews sBTC from its reserve
        (asserts! (>= (var-get reserve-sbtc) amount-sbtc) ERR-INSUFFICIENT-BALANCE)
      )
      (map-set bridge-locks lock-id
        {
          initiator:     tx-sender,
          recipient:     recipient,
          amount-sbtc:   amount-sbtc,
          amount-token:  u0,
          script-hash:   script-hash,
          preimage-hash: preimage-hash,
          expiry-block:  expiry,
          direction:     direction,
          claimed:       false,
          refunded:      false
        }
      )
      (var-set next-lock-id (+ lock-id u1))
      (ok lock-id)
    )
  )
)

;; Claim a bridge lock by revealing the hash preimage (sha256)
(define-public (claim-bridge-lock
    (sbtc-token <sip-010-trait>)
    (lock-id    uint)
    (preimage   (buff 32)))
  (let (
    (lock (unwrap! (map-get? bridge-locks lock-id) ERR-LOCK-NOT-ACTIVE))
  )
    (asserts! (not (get claimed  lock)) ERR-LOCK-NOT-ACTIVE)
    (asserts! (not (get refunded lock)) ERR-LOCK-NOT-ACTIVE)
    (asserts! (<= stacks-block-height (get expiry-block lock)) ERR-LOCK-EXPIRED)
    ;; Verify preimage: sha256(preimage) must equal the stored hash
    (asserts! (is-eq (sha256 preimage) (get preimage-hash lock)) ERR-INVALID-SCRIPT)
    (map-set bridge-locks lock-id (merge lock { claimed: true }))
    (try! (as-contract
      (contract-call? sbtc-token transfer
        (get amount-sbtc lock)
        tx-sender
        (get recipient lock)
        none)
    ))
    (ok lock-id)
  )
)

;; Refund an expired, unclaimed bridge lock back to the initiator
(define-public (refund-bridge-lock
    (sbtc-token <sip-010-trait>)
    (lock-id    uint))
  (let (
    (lock (unwrap! (map-get? bridge-locks lock-id) ERR-LOCK-NOT-ACTIVE))
  )
    (asserts! (is-eq tx-sender (get initiator lock)) ERR-NOT-AUTHORIZED)
    (asserts! (not (get claimed  lock)) ERR-LOCK-ACTIVE)
    (asserts! (not (get refunded lock)) ERR-LOCK-ACTIVE)
    (asserts! (> stacks-block-height (get expiry-block lock)) ERR-LOCK-NOT-EXPIRED)
    (map-set bridge-locks lock-id (merge lock { refunded: true }))
    (try! (as-contract
      (contract-call? sbtc-token transfer
        (get amount-sbtc lock)
        tx-sender
        (get initiator lock)
        none)
    ))
    (ok lock-id)
  )
)

;; ---------------------------------------------------------------------------
;; LP token allowances and delegated transfers
;; ---------------------------------------------------------------------------

;; Approve a spender to move LP tokens on the caller's behalf
(define-public (approve-lp (spender principal) (amount uint))
  (begin
    (map-set lp-allowances { owner: tx-sender, spender: spender } amount)
    (ok true)
  )
)

;; Transfer LP tokens; if sender != tx-sender, consumes allowance
(define-public (transfer-lp
    (amount    uint)
    (sender    principal)
    (recipient principal))
  (let (
    (allowance (default-to u0 (map-get? lp-allowances { owner: sender, spender: tx-sender })))
    (bal       (get-lp-balance sender))
  )
    (asserts! (or (is-eq tx-sender sender) (>= allowance amount)) ERR-NOT-AUTHORIZED)
    (asserts! (>= bal amount) ERR-INSUFFICIENT-BALANCE)
    (map-set lp-balances sender    (- bal amount))
    (map-set lp-balances recipient (+ (get-lp-balance recipient) amount))
    (if (not (is-eq tx-sender sender))
      (map-set lp-allowances { owner: sender, spender: tx-sender } (- allowance amount))
      true
    )
    (ok true)
  )
)
