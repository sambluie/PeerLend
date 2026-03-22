;; PeerLend - P2P Lending Escrow Contract
;; Collateral custody, repayment scheduling, and automatic liquidation
;; for trustless personal loans on the Stacks blockchain.

;; ============================================================
;; CONSTANTS
;; ============================================================

(define-constant CONTRACT-OWNER tx-sender)

;; Error codes
(define-constant ERR-NOT-AUTHORIZED          (err u100))
(define-constant ERR-LOAN-NOT-FOUND          (err u101))
(define-constant ERR-INVALID-AMOUNT          (err u102))
(define-constant ERR-INVALID-DURATION        (err u103))
(define-constant ERR-INVALID-RATE            (err u104))
(define-constant ERR-LOAN-ALREADY-EXISTS     (err u105))
(define-constant ERR-LOAN-NOT-PENDING        (err u106))
(define-constant ERR-LOAN-NOT-ACTIVE         (err u107))
(define-constant ERR-INSUFFICIENT-COLLATERAL (err u108))
(define-constant ERR-TRANSFER-FAILED         (err u109))
(define-constant ERR-LOAN-NOT-DUE            (err u110))
(define-constant ERR-LOAN-NOT-DEFAULTED      (err u111))
(define-constant ERR-ALREADY-REPAID          (err u112))
(define-constant ERR-LOAN-EXPIRED            (err u113))
(define-constant ERR-WRONG-REPAYMENT-AMOUNT  (err u114))
(define-constant ERR-PAUSED                  (err u115))
(define-constant ERR-INVALID-COLLATERAL-RATIO (err u116))
(define-constant ERR-ZERO-ADDRESS            (err u117))
(define-constant ERR-INVALID-FEE             (err u118))

;; Loan status codes
(define-constant STATUS-PENDING     u0)  ;; Created by borrower, awaiting lender
(define-constant STATUS-ACTIVE      u1)  ;; Funded by lender, loan is live
(define-constant STATUS-REPAID      u2)  ;; Fully repaid by borrower
(define-constant STATUS-DEFAULTED   u3)  ;; Missed repayment, awaiting liquidation
(define-constant STATUS-LIQUIDATED  u4)  ;; Collateral seized by lender
(define-constant STATUS-CANCELLED   u5)  ;; Cancelled before funding

;; Protocol constants
(define-constant BASIS-POINTS          u10000)  ;; 100.00%
(define-constant MIN-COLLATERAL-RATIO  u12000)  ;; 120% minimum collateral ratio (in basis points)
(define-constant MAX-INTEREST-RATE     u5000)   ;; 50% max annual interest rate (in basis points)
(define-constant MAX-LOAN-DURATION     u52560)  ;; ~1 year in blocks (~10 min/block)
(define-constant MIN-LOAN-DURATION     u144)    ;; ~1 day in blocks
(define-constant GRACE-PERIOD-BLOCKS   u144)    ;; ~1 day grace period before liquidation
(define-constant MAX-FEE-RATE          u500)    ;; 5% max protocol fee

;; ============================================================
;; DATA VARS
;; ============================================================

(define-data-var next-loan-id uint u1)
(define-data-var protocol-fee-rate uint u100)  ;; 1% default fee in basis points
(define-data-var fee-recipient principal CONTRACT-OWNER)
(define-data-var total-loans-created uint u0)
(define-data-var total-volume-stx uint u0)
(define-data-var is-paused bool false)
(define-data-var accumulated-fees uint u0)

;; ============================================================
;; DATA MAPS
;; ============================================================

;; Core loan record
(define-map loans
  { loan-id: uint }
  {
    borrower:          principal,
    lender:            (optional principal),
    principal-amount:  uint,   ;; STX requested by borrower (in microSTX)
    collateral-amount: uint,   ;; STX locked as collateral (in microSTX)
    interest-rate-bp:  uint,   ;; Annual interest rate in basis points
    duration-blocks:   uint,   ;; Loan term in blocks
    repayment-amount:  uint,   ;; Total owed: principal + interest
    funded-at-block:   uint,   ;; Block when lender funded
    due-at-block:      uint,   ;; Block when repayment is due
    status:            uint,
    created-at-block:  uint,
    collateral-ratio:  uint    ;; Actual collateral ratio in basis points
  }
)

;; Borrower index: borrower -> list of loan IDs they created
(define-map borrower-loans
  { borrower: principal }
  { loan-ids: (list 50 uint) }
)

;; Lender index: lender -> list of loan IDs they funded
(define-map lender-loans
  { lender: principal }
  { loan-ids: (list 50 uint) }
)

;; ============================================================
;; PRIVATE HELPER FUNCTIONS
;; ============================================================

;; Calculate total repayment for a loan.
;; Uses simple interest: principal + (principal * rate * duration / blocks-per-year)
;; blocks-per-year = 52560 (6 blocks/hour * 24 * 365)
(define-private (calculate-repayment (principal uint) (rate-bp uint) (duration-blocks uint))
  (let (
    (blocks-per-year u52560)
    (interest (/ (* (* principal rate-bp) duration-blocks) (* BASIS-POINTS blocks-per-year)))
  )
    (+ principal interest)
  )
)

;; Calculate the protocol fee cut from interest earned on a loan
(define-private (calculate-protocol-fee (repayment uint) (principal uint))
  (let (
    (interest-earned (if (> repayment principal) (- repayment principal) u0))
  )
    (/ (* interest-earned (var-get protocol-fee-rate)) BASIS-POINTS)
  )
)

;; Calculate the minimum required collateral for a given principal
(define-private (calculate-min-collateral (principal uint))
  (/ (* principal MIN-COLLATERAL-RATIO) BASIS-POINTS)
)

;; Append a loan ID to a borrower's history list
(define-private (add-loan-to-borrower (borrower principal) (loan-id uint))
  (let (
    (existing    (default-to { loan-ids: (list) } (map-get? borrower-loans { borrower: borrower })))
    (current-ids (get loan-ids existing))
  )
    (map-set borrower-loans
      { borrower: borrower }
      { loan-ids: (unwrap-panic (as-max-len? (append current-ids loan-id) u50)) }
    )
  )
)

;; Append a loan ID to a lender's history list
(define-private (add-loan-to-lender (lender principal) (loan-id uint))
  (let (
    (existing    (default-to { loan-ids: (list) } (map-get? lender-loans { lender: lender })))
    (current-ids (get loan-ids existing))
  )
    (map-set lender-loans
      { lender: lender }
      { loan-ids: (unwrap-panic (as-max-len? (append current-ids loan-id) u50)) }
    )
  )
)

;; Assert the contract is not paused
(define-private (assert-not-paused)
  (if (var-get is-paused) ERR-PAUSED (ok true))
)

;; ============================================================
;; PUBLIC FUNCTIONS
;; ============================================================

;; ------------------------------------------------------------------
;; create-loan-request
;; Borrower deposits collateral and specifies loan terms.
;; The loan sits in PENDING state until a lender funds it.
;;
;; Parameters:
;;   principal-amount  - STX amount requested (in microSTX)
;;   interest-rate-bp  - Annual rate in basis points (e.g. 1000 = 10%)
;;   duration-blocks   - Loan term in Stacks blocks
;; ------------------------------------------------------------------
(define-public (create-loan-request
    (principal-amount uint)
    (interest-rate-bp uint)
    (duration-blocks  uint))
  (let (
    (loan-id        (var-get next-loan-id))
    (min-collateral (calculate-min-collateral principal-amount))
    (repayment      (calculate-repayment principal-amount interest-rate-bp duration-blocks))
  )
    ;; Guards
    (try! (assert-not-paused))
    (asserts! (> principal-amount u0)                ERR-INVALID-AMOUNT)
    (asserts! (<= interest-rate-bp MAX-INTEREST-RATE) ERR-INVALID-RATE)
    (asserts! (>= duration-blocks MIN-LOAN-DURATION)  ERR-INVALID-DURATION)
    (asserts! (<= duration-blocks MAX-LOAN-DURATION)  ERR-INVALID-DURATION)

    ;; Lock minimum collateral from borrower into this contract
    (try! (stx-transfer? min-collateral tx-sender (as-contract tx-sender)))

    ;; Record the loan
    (map-set loans
      { loan-id: loan-id }
      {
        borrower:          tx-sender,
        lender:            none,
        principal-amount:  principal-amount,
        collateral-amount: min-collateral,
        interest-rate-bp:  interest-rate-bp,
        duration-blocks:   duration-blocks,
        repayment-amount:  repayment,
        funded-at-block:   u0,
        due-at-block:      u0,
        status:            STATUS-PENDING,
        created-at-block:  stacks-block-height,
        collateral-ratio:  MIN-COLLATERAL-RATIO
      }
    )

    ;; Update borrower index and global counters
    (add-loan-to-borrower tx-sender loan-id)
    (var-set next-loan-id (+ loan-id u1))
    (var-set total-loans-created (+ (var-get total-loans-created) u1))

    (print {
      event:             "loan-request-created",
      loan-id:           loan-id,
      borrower:          tx-sender,
      principal-amount:  principal-amount,
      collateral-amount: min-collateral,
      interest-rate-bp:  interest-rate-bp,
      duration-blocks:   duration-blocks,
      repayment-amount:  repayment
    })
    (ok loan-id)
  )
)

;; ------------------------------------------------------------------
;; fund-loan
;; Lender sends the principal amount, activating the loan.
;; Principal is forwarded directly to the borrower.
;;
;; Parameters:
;;   loan-id  - ID of the PENDING loan to fund
;; ------------------------------------------------------------------
(define-public (fund-loan (loan-id uint))
  (let (
    (loan      (unwrap! (map-get? loans { loan-id: loan-id }) ERR-LOAN-NOT-FOUND))
    (due-block (+ stacks-block-height (get duration-blocks loan)))
  )
    ;; Guards
    (try! (assert-not-paused))
    (asserts! (is-eq (get status loan) STATUS-PENDING) ERR-LOAN-NOT-PENDING)
    (asserts! (not (is-eq tx-sender (get borrower loan))) ERR-NOT-AUTHORIZED)

    ;; Lender sends principal amount to this contract
    (try! (stx-transfer? (get principal-amount loan) tx-sender (as-contract tx-sender)))

    ;; Forward principal to the borrower immediately
    (try! (as-contract (stx-transfer?
      (get principal-amount loan)
      tx-sender
      (get borrower loan)
    )))

    ;; Update loan to ACTIVE
    (map-set loans
      { loan-id: loan-id }
      (merge loan {
        lender:          (some tx-sender),
        funded-at-block: stacks-block-height,
        due-at-block:    due-block,
        status:          STATUS-ACTIVE
      })
    )

    ;; Update lender index and total protocol volume
    (add-loan-to-lender tx-sender loan-id)
    (var-set total-volume-stx (+ (var-get total-volume-stx) (get principal-amount loan)))

    (print {
      event:            "loan-funded",
      loan-id:          loan-id,
      lender:           tx-sender,
      borrower:         (get borrower loan),
      principal-amount: (get principal-amount loan),
      due-at-block:     due-block
    })
    (ok true)
  )
)

;; ------------------------------------------------------------------
;; repay-loan
;; Borrower sends the full repayment amount (principal + interest).
;; Lender receives proceeds minus protocol fee. Collateral is returned.
;;
;; Parameters:
;;   loan-id  - ID of the ACTIVE loan to repay
;; ------------------------------------------------------------------
(define-public (repay-loan (loan-id uint))
  (let (
    (loan            (unwrap! (map-get? loans { loan-id: loan-id }) ERR-LOAN-NOT-FOUND))
    (lender          (unwrap! (get lender loan) ERR-LOAN-NOT-ACTIVE))
    (fee             (calculate-protocol-fee (get repayment-amount loan) (get principal-amount loan)))
    (lender-proceeds (- (get repayment-amount loan) fee))
  )
    ;; Guards
    (try! (assert-not-paused))
    (asserts! (is-eq (get status loan) STATUS-ACTIVE) ERR-LOAN-NOT-ACTIVE)
    (asserts! (is-eq tx-sender (get borrower loan))   ERR-NOT-AUTHORIZED)

    ;; Borrower sends full repayment to the contract
    (try! (stx-transfer? (get repayment-amount loan) tx-sender (as-contract tx-sender)))

    ;; Pay lender their proceeds (repayment minus protocol fee)
    (try! (as-contract (stx-transfer? lender-proceeds tx-sender lender)))

    ;; Accumulate protocol fee for later withdrawal
    (var-set accumulated-fees (+ (var-get accumulated-fees) fee))

    ;; Return collateral to the borrower
    (try! (as-contract (stx-transfer?
      (get collateral-amount loan)
      tx-sender
      (get borrower loan)
    )))

    ;; Mark loan as REPAID
    (map-set loans
      { loan-id: loan-id }
      (merge loan { status: STATUS-REPAID })
    )

    (print {
      event:               "loan-repaid",
      loan-id:             loan-id,
      borrower:            (get borrower loan),
      lender:              lender,
      repayment-amount:    (get repayment-amount loan),
      collateral-returned: (get collateral-amount loan),
      protocol-fee:        fee
    })
    (ok true)
  )
)

;; ------------------------------------------------------------------
;; mark-defaulted
;; Anyone may call this once the due block + grace period has passed.
;; Transitions the loan from ACTIVE -> DEFAULTED, enabling liquidation.
;;
;; Parameters:
;;   loan-id  - ID of the overdue ACTIVE loan
;; ------------------------------------------------------------------
(define-public (mark-defaulted (loan-id uint))
  (let (
    (loan                    (unwrap! (map-get? loans { loan-id: loan-id }) ERR-LOAN-NOT-FOUND))
    (liquidation-trigger-block (+ (get due-at-block loan) GRACE-PERIOD-BLOCKS))
  )
    ;; Guards - no pause check; anyone can mark default permissionlessly
    (asserts! (is-eq (get status loan) STATUS-ACTIVE) ERR-LOAN-NOT-ACTIVE)
    (asserts! (>= stacks-block-height liquidation-trigger-block) ERR-LOAN-NOT-DUE)

    ;; Transition to DEFAULTED
    (map-set loans
      { loan-id: loan-id }
      (merge loan { status: STATUS-DEFAULTED })
    )

    (print {
      event:         "loan-defaulted",
      loan-id:       loan-id,
      borrower:      (get borrower loan),
      lender:        (get lender loan),
      due-at-block:  (get due-at-block loan),
      current-block: stacks-block-height
    })
    (ok true)
  )
)

;; ------------------------------------------------------------------
;; liquidate-collateral
;; Lender calls this after the loan is DEFAULTED.
;; Transfers the locked collateral to the lender as compensation.
;; A protocol fee is deducted from the collateral.
;;
;; Parameters:
;;   loan-id  - ID of the DEFAULTED loan to liquidate
;; ------------------------------------------------------------------
(define-public (liquidate-collateral (loan-id uint))
  (let (
    (loan              (unwrap! (map-get? loans { loan-id: loan-id }) ERR-LOAN-NOT-FOUND))
    (lender            (unwrap! (get lender loan) ERR-LOAN-NOT-ACTIVE))
    (fee               (/ (* (get collateral-amount loan) (var-get protocol-fee-rate)) BASIS-POINTS))
    (lender-collateral (- (get collateral-amount loan) fee))
  )
    ;; Guards
    (asserts! (is-eq (get status loan) STATUS-DEFAULTED) ERR-LOAN-NOT-DEFAULTED)
    (asserts! (is-eq tx-sender lender)                   ERR-NOT-AUTHORIZED)

    ;; Transfer collateral to lender (minus protocol fee)
    (try! (as-contract (stx-transfer? lender-collateral tx-sender lender)))

    ;; Accumulate protocol fee
    (var-set accumulated-fees (+ (var-get accumulated-fees) fee))

    ;; Mark loan as LIQUIDATED
    (map-set loans
      { loan-id: loan-id }
      (merge loan { status: STATUS-LIQUIDATED })
    )

    (print {
      event:             "loan-liquidated",
      loan-id:           loan-id,
      lender:            lender,
      borrower:          (get borrower loan),
      collateral-seized: lender-collateral,
      protocol-fee:      fee
    })
    (ok true)
  )
)

;; ------------------------------------------------------------------
;; cancel-loan-request
;; Borrower cancels their PENDING loan request before it is funded.
;; Collateral is returned in full with no fees.
;;
;; Parameters:
;;   loan-id  - ID of the PENDING loan to cancel
;; ------------------------------------------------------------------
(define-public (cancel-loan-request (loan-id uint))
  (let (
    (loan (unwrap! (map-get? loans { loan-id: loan-id }) ERR-LOAN-NOT-FOUND))
  )
    ;; Guards
    (asserts! (is-eq tx-sender (get borrower loan))    ERR-NOT-AUTHORIZED)
    (asserts! (is-eq (get status loan) STATUS-PENDING) ERR-LOAN-NOT-PENDING)

    ;; Return collateral to borrower in full
    (try! (as-contract (stx-transfer?
      (get collateral-amount loan)
      tx-sender
      (get borrower loan)
    )))

    ;; Mark loan as CANCELLED
    (map-set loans
      { loan-id: loan-id }
      (merge loan { status: STATUS-CANCELLED })
    )

    (print {
      event:               "loan-request-cancelled",
      loan-id:             loan-id,
      borrower:            (get borrower loan),
      collateral-returned: (get collateral-amount loan)
    })
    (ok true)
  )
)

;; ============================================================
;; ADMIN FUNCTIONS
;; ============================================================

;; ------------------------------------------------------------------
;; set-protocol-fee-rate
;; Owner adjusts the protocol fee (in basis points, capped at 5%).
;; ------------------------------------------------------------------
(define-public (set-protocol-fee-rate (new-rate uint))
  (begin
    (asserts! (is-eq tx-sender CONTRACT-OWNER) ERR-NOT-AUTHORIZED)
    (asserts! (<= new-rate MAX-FEE-RATE)       ERR-INVALID-FEE)
    (var-set protocol-fee-rate new-rate)
    (print { event: "fee-rate-updated", new-rate: new-rate })
    (ok true)
  )
)

;; ------------------------------------------------------------------
;; set-fee-recipient
;; Owner redirects accumulated protocol fees to a new address.
;; ------------------------------------------------------------------
(define-public (set-fee-recipient (new-recipient principal))
  (begin
    (asserts! (is-eq tx-sender CONTRACT-OWNER) ERR-NOT-AUTHORIZED)
    (var-set fee-recipient new-recipient)
    (print { event: "fee-recipient-updated", new-recipient: new-recipient })
    (ok true)
  )
)

;; ------------------------------------------------------------------
;; withdraw-protocol-fees
;; Owner or designated fee-recipient claims all accumulated fees.
;; ------------------------------------------------------------------
(define-public (withdraw-protocol-fees)
  (let (
    (fees      (var-get accumulated-fees))
    (recipient (var-get fee-recipient))
  )
    (asserts! (or (is-eq tx-sender CONTRACT-OWNER)
                  (is-eq tx-sender recipient))
              ERR-NOT-AUTHORIZED)
    (asserts! (> fees u0) ERR-INVALID-AMOUNT)

    ;; Zero out fees before transfer to prevent re-entrancy
    (var-set accumulated-fees u0)
    (try! (as-contract (stx-transfer? fees tx-sender recipient)))

    (print { event: "fees-withdrawn", amount: fees, recipient: recipient })
    (ok fees)
  )
)

;; ------------------------------------------------------------------
;; set-paused
;; Owner can pause or unpause the contract for emergency situations.
;; ------------------------------------------------------------------
(define-public (set-paused (paused bool))
  (begin
    (asserts! (is-eq tx-sender CONTRACT-OWNER) ERR-NOT-AUTHORIZED)
    (var-set is-paused paused)
    (print { event: "pause-state-changed", paused: paused })
    (ok true)
  )
)

;; ============================================================
;; READ-ONLY FUNCTIONS
;; ============================================================

;; Return the full loan record for a given loan ID
(define-read-only (get-loan (loan-id uint))
  (map-get? loans { loan-id: loan-id })
)

;; Return only the status uint for a given loan ID
(define-read-only (get-loan-status (loan-id uint))
  (match (map-get? loans { loan-id: loan-id })
    loan (some (get status loan))
    none
  )
)

;; Return all loan IDs associated with a borrower principal
(define-read-only (get-borrower-loans (borrower principal))
  (default-to { loan-ids: (list) } (map-get? borrower-loans { borrower: borrower }))
)

;; Return all loan IDs associated with a lender principal
(define-read-only (get-lender-loans (lender principal))
  (default-to { loan-ids: (list) } (map-get? lender-loans { lender: lender }))
)

;; Return true if the loan is past its grace period and can be marked defaulted
(define-read-only (is-loan-defaultable (loan-id uint))
  (match (map-get? loans { loan-id: loan-id })
    loan (and
      (is-eq (get status loan) STATUS-ACTIVE)
      (>= stacks-block-height (+ (get due-at-block loan) GRACE-PERIOD-BLOCKS))
    )
    false
  )
)

;; Return the number of blocks remaining until a loan is due (none if not active)
(define-read-only (blocks-until-due (loan-id uint))
  (match (map-get? loans { loan-id: loan-id })
    loan (if (and
               (is-eq (get status loan) STATUS-ACTIVE)
               (> (get due-at-block loan) stacks-block-height))
            (some (- (get due-at-block loan) stacks-block-height))
            none)
    none
  )
)

;; Preview repayment and collateral figures for given loan parameters (no state change)
(define-read-only (preview-repayment
    (principal-amount uint)
    (interest-rate-bp uint)
    (duration-blocks  uint))
  {
    principal:        principal-amount,
    interest-rate-bp: interest-rate-bp,
    duration-blocks:  duration-blocks,
    repayment-amount: (calculate-repayment principal-amount interest-rate-bp duration-blocks),
    min-collateral:   (calculate-min-collateral principal-amount),
    collateral-ratio: MIN-COLLATERAL-RATIO
  }
)

;; Return aggregate protocol-level statistics
(define-read-only (get-protocol-stats)
  {
    total-loans-created: (var-get total-loans-created),
    total-volume-stx:    (var-get total-volume-stx),
    accumulated-fees:    (var-get accumulated-fees),
    protocol-fee-rate:   (var-get protocol-fee-rate),
    fee-recipient:       (var-get fee-recipient),
    is-paused:           (var-get is-paused),
    next-loan-id:        (var-get next-loan-id)
  }
)

;; Return the minimum collateral required for a given principal amount
(define-read-only (get-min-collateral (principal-amount uint))
  (calculate-min-collateral principal-amount)
)

;; Return all protocol configuration constants
(define-read-only (get-constants)
  {
    min-collateral-ratio: MIN-COLLATERAL-RATIO,
    max-interest-rate:    MAX-INTEREST-RATE,
    max-loan-duration:    MAX-LOAN-DURATION,
    min-loan-duration:    MIN-LOAN-DURATION,
    grace-period-blocks:  GRACE-PERIOD-BLOCKS,
    max-fee-rate:         MAX-FEE-RATE,
    basis-points:         BASIS-POINTS
  }
)
