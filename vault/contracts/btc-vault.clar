;; Programmable Bitcoin Vault Smart Contract
;; A secure vault system with time-locks, withdrawal limits, and multi-sig support

;; Constants
(define-constant contract-owner tx-sender)
(define-constant err-owner-only (err u100))
(define-constant err-not-authorized (err u101))
(define-constant err-vault-locked (err u102))
(define-constant err-insufficient-balance (err u103))
(define-constant err-invalid-amount (err u104))
(define-constant err-vault-exists (err u105))
(define-constant err-vault-not-found (err u106))
(define-constant err-withdrawal-limit (err u107))
(define-constant err-cooldown-active (err u108))
(define-constant err-invalid-timelock (err u109))
(define-constant err-guardian-exists (err u110))
(define-constant err-not-guardian (err u111))

;; Data Variables
(define-data-var vault-counter uint u0)
(define-data-var emergency-mode bool false)
(define-data-var global-fee-percentage uint u100) ;; 1% fee (in basis points)

;; Data Maps
(define-map vaults
  uint
  {
    owner: principal,
    balance: uint,
    timelock: uint,
    daily-limit: uint,
    withdrawn-today: uint,
    last-withdrawal: uint,
    is-active: bool,
    required-signatures: uint
  }
)

(define-map vault-guardians
  {vault-id: uint, guardian: principal}
  {approved: bool, added-at: uint}
)

(define-map withdrawal-approvals
  {vault-id: uint, withdrawal-id: uint}
  {amount: uint, recipient: principal, approvals: uint, executed: bool, created-at: uint}
)

(define-map user-vault-ids principal (list 50 uint))

;; Private Functions
(define-private (is-vault-owner (vault-id uint) (caller principal))
  (match (map-get? vaults vault-id)
    vault-data (is-eq (get owner vault-data) caller)
    false
  )
)

(define-private (is-guardian (vault-id uint) (caller principal))
  (default-to false 
    (get approved (map-get? vault-guardians {vault-id: vault-id, guardian: caller}))
  )
)

(define-private (get-current-day)
  (/ block-height u144) ;; Approx blocks per day
)

(define-private (reset-daily-limit (vault-id uint) (vault-data (tuple (owner principal) (balance uint) (timelock uint) (daily-limit uint) (withdrawn-today uint) (last-withdrawal uint) (is-active bool) (required-signatures uint))))
  (let ((current-day (get-current-day)))
    (if (> current-day (get last-withdrawal vault-data))
      (map-set vaults vault-id (merge vault-data {withdrawn-today: u0, last-withdrawal: current-day}))
      true
    )
  )
)

;; Public Functions - Vault Management
(define-public (create-vault (timelock-blocks uint) (daily-limit uint) (required-sigs uint))
  (let (
    (vault-id (+ (var-get vault-counter) u1))
    (current-height block-height)
  )
    (asserts! (> timelock-blocks u0) err-invalid-timelock)
    (asserts! (> daily-limit u0) err-invalid-amount)
    (asserts! (> required-sigs u0) err-invalid-amount)
    
    (map-set vaults vault-id {
      owner: tx-sender,
      balance: u0,
      timelock: (+ current-height timelock-blocks),
      daily-limit: daily-limit,
      withdrawn-today: u0,
      last-withdrawal: (get-current-day),
      is-active: true,
      required-signatures: required-sigs
    })
    
    (match (map-get? user-vault-ids tx-sender)
      existing-vaults (map-set user-vault-ids tx-sender (unwrap! (as-max-len? (append existing-vaults vault-id) u50) err-vault-exists))
      (map-set user-vault-ids tx-sender (list vault-id))
    )
    
    (var-set vault-counter vault-id)
    (ok vault-id)
  )
)

(define-public (deposit (vault-id uint) (amount uint))
  (let ((vault-data (unwrap! (map-get? vaults vault-id) err-vault-not-found)))
    (asserts! (get is-active vault-data) err-vault-locked)
    (asserts! (> amount u0) err-invalid-amount)
    (asserts! (not (var-get emergency-mode)) err-vault-locked)
    
    (try! (stx-transfer? amount tx-sender (as-contract tx-sender)))
    
    (map-set vaults vault-id (merge vault-data {balance: (+ (get balance vault-data) amount)}))
    (ok true)
  )
)

(define-public (withdraw (vault-id uint) (amount uint))
  (let (
    (vault-data (unwrap! (map-get? vaults vault-id) err-vault-not-found))
    (current-height block-height)
  )
    (asserts! (is-vault-owner vault-id tx-sender) err-not-authorized)
    (asserts! (get is-active vault-data) err-vault-locked)
    (asserts! (>= current-height (get timelock vault-data)) err-vault-locked)
    (asserts! (> amount u0) err-invalid-amount)
    (asserts! (<= amount (get balance vault-data)) err-insufficient-balance)
    (asserts! (not (var-get emergency-mode)) err-vault-locked)
    
    (reset-daily-limit vault-id vault-data)
    
    (let ((updated-vault (unwrap! (map-get? vaults vault-id) err-vault-not-found)))
      (asserts! (<= (+ (get withdrawn-today updated-vault) amount) (get daily-limit updated-vault)) err-withdrawal-limit)
      
      (try! (as-contract (stx-transfer? amount tx-sender (get owner updated-vault))))
      
      (map-set vaults vault-id (merge updated-vault {
        balance: (- (get balance updated-vault) amount),
        withdrawn-today: (+ (get withdrawn-today updated-vault) amount)
      }))
      (ok true)
    )
  )
)

;; Guardian Management
(define-public (add-guardian (vault-id uint) (guardian principal))
  (let ((vault-data (unwrap! (map-get? vaults vault-id) err-vault-not-found)))
    (asserts! (is-vault-owner vault-id tx-sender) err-not-authorized)
    (asserts! (is-none (map-get? vault-guardians {vault-id: vault-id, guardian: guardian})) err-guardian-exists)
    
    (map-set vault-guardians {vault-id: vault-id, guardian: guardian} 
      {approved: true, added-at: block-height})
    (ok true)
  )
)

(define-public (remove-guardian (vault-id uint) (guardian principal))
  (let ((vault-data (unwrap! (map-get? vaults vault-id) err-vault-not-found)))
    (asserts! (is-vault-owner vault-id tx-sender) err-not-authorized)
    
    (map-delete vault-guardians {vault-id: vault-id, guardian: guardian})
    (ok true)
  )
)

;; Multi-Signature Withdrawal
(define-public (propose-withdrawal (vault-id uint) (withdrawal-id uint) (amount uint) (recipient principal))
  (let ((vault-data (unwrap! (map-get? vaults vault-id) err-vault-not-found)))
    (asserts! (or (is-vault-owner vault-id tx-sender) (is-guardian vault-id tx-sender)) err-not-authorized)
    (asserts! (> amount u0) err-invalid-amount)
    (asserts! (<= amount (get balance vault-data)) err-insufficient-balance)
    
    (map-set withdrawal-approvals {vault-id: vault-id, withdrawal-id: withdrawal-id}
      {amount: amount, recipient: recipient, approvals: u1, executed: false, created-at: block-height})
    (ok true)
  )
)

(define-public (approve-withdrawal (vault-id uint) (withdrawal-id uint))
  (let (
    (vault-data (unwrap! (map-get? vaults vault-id) err-vault-not-found))
    (withdrawal-data (unwrap! (map-get? withdrawal-approvals {vault-id: vault-id, withdrawal-id: withdrawal-id}) err-vault-not-found))
  )
    (asserts! (is-guardian vault-id tx-sender) err-not-guardian)
    (asserts! (not (get executed withdrawal-data)) err-vault-locked)
    
    (map-set withdrawal-approvals {vault-id: vault-id, withdrawal-id: withdrawal-id}
      (merge withdrawal-data {approvals: (+ (get approvals withdrawal-data) u1)}))
    (ok true)
  )
)

(define-public (execute-withdrawal (vault-id uint) (withdrawal-id uint))
  (let (
    (vault-data (unwrap! (map-get? vaults vault-id) err-vault-not-found))
    (withdrawal-data (unwrap! (map-get? withdrawal-approvals {vault-id: vault-id, withdrawal-id: withdrawal-id}) err-vault-not-found))
  )
    (asserts! (>= (get approvals withdrawal-data) (get required-signatures vault-data)) err-not-authorized)
    (asserts! (not (get executed withdrawal-data)) err-vault-locked)
    (asserts! (<= (get amount withdrawal-data) (get balance vault-data)) err-insufficient-balance)
    
    (try! (as-contract (stx-transfer? (get amount withdrawal-data) tx-sender (get recipient withdrawal-data))))
    
    (map-set vaults vault-id (merge vault-data {balance: (- (get balance vault-data) (get amount withdrawal-data))}))
    (map-set withdrawal-approvals {vault-id: vault-id, withdrawal-id: withdrawal-id}
      (merge withdrawal-data {executed: true}))
    (ok true)
  )
)

;; Vault Configuration
(define-public (update-timelock (vault-id uint) (new-timelock uint))
  (let ((vault-data (unwrap! (map-get? vaults vault-id) err-vault-not-found)))
    (asserts! (is-vault-owner vault-id tx-sender) err-not-authorized)
    (asserts! (> new-timelock block-height) err-invalid-timelock)
    
    (map-set vaults vault-id (merge vault-data {timelock: new-timelock}))
    (ok true)
  )
)

(define-public (update-daily-limit (vault-id uint) (new-limit uint))
  (let ((vault-data (unwrap! (map-get? vaults vault-id) err-vault-not-found)))
    (asserts! (is-vault-owner vault-id tx-sender) err-not-authorized)
    (asserts! (> new-limit u0) err-invalid-amount)
    
    (map-set vaults vault-id (merge vault-data {daily-limit: new-limit}))
    (ok true)
  )
)

(define-public (toggle-vault-status (vault-id uint))
  (let ((vault-data (unwrap! (map-get? vaults vault-id) err-vault-not-found)))
    (asserts! (is-vault-owner vault-id tx-sender) err-not-authorized)
    
    (map-set vaults vault-id (merge vault-data {is-active: (not (get is-active vault-data))}))
    (ok true)
  )
)

;; Emergency Functions
(define-public (toggle-emergency-mode)
  (begin
    (asserts! (is-eq tx-sender contract-owner) err-owner-only)
    (var-set emergency-mode (not (var-get emergency-mode)))
    (ok true)
  )
)

;; Read-Only Functions
(define-read-only (get-vault-info (vault-id uint))
  (map-get? vaults vault-id)
)

(define-read-only (get-vault-balance (vault-id uint))
  (match (map-get? vaults vault-id)
    vault-data (ok (get balance vault-data))
    err-vault-not-found
  )
)

(define-read-only (get-user-vaults (user principal))
  (default-to (list) (map-get? user-vault-ids user))
)

(define-read-only (is-vault-unlocked (vault-id uint))
  (match (map-get? vaults vault-id)
    vault-data (ok (>= block-height (get timelock vault-data)))
    err-vault-not-found
  )
)

(define-read-only (get-withdrawal-info (vault-id uint) (withdrawal-id uint))
  (map-get? withdrawal-approvals {vault-id: vault-id, withdrawal-id: withdrawal-id})
)

(define-read-only (get-remaining-daily-limit (vault-id uint))
  (match (map-get? vaults vault-id)
    vault-data 
      (if (> (get-current-day) (get last-withdrawal vault-data))
        (ok (get daily-limit vault-data))
        (ok (- (get daily-limit vault-data) (get withdrawn-today vault-data)))
      )
    err-vault-not-found
  )
)

(define-read-only (get-emergency-status)
  (ok (var-get emergency-mode))
)

(define-read-only (get-total-vaults)
  (ok (var-get vault-counter))
)