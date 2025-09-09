;; Dispute Resolution Smart Contract
;; A comprehensive arbitration system for land disputes in the LandDAO platform
;; This contract manages dispute filing, evidence submission, arbitrator voting, and resolution execution

;; Error codes
(define-constant ERR-NOT-AUTHORIZED (err u401))
(define-constant ERR-ALREADY-EXISTS (err u402))
(define-constant ERR-NOT-FOUND (err u404))
(define-constant ERR-INVALID-INPUT (err u405))
(define-constant ERR-INSUFFICIENT-STAKE (err u406))
(define-constant ERR-DISPUTE-CLOSED (err u407))
(define-constant ERR-ALREADY-VOTED (err u408))
(define-constant ERR-INSUFFICIENT-BALANCE (err u409))
(define-constant ERR-VOTING-PERIOD-ENDED (err u410))
(define-constant ERR-DISPUTE-ACTIVE (err u411))
(define-constant ERR-ALREADY-ARBITRATOR (err u412))
(define-constant ERR-MINIMUM-VOTES-NOT-REACHED (err u413))

;; Constants
(define-constant CONTRACT-OWNER tx-sender)
(define-constant DISPUTE-FEE u50000) ;; 0.05 STX in microSTX
(define-constant ARBITRATOR-STAKE u500000) ;; 0.5 STX minimum stake
(define-constant VOTING-PERIOD u1008) ;; Approximately 1 week in blocks
(define-constant MINIMUM-ARBITRATORS u3) ;; Minimum number of arbitrators needed
(define-constant EVIDENCE-SUBMISSION-PERIOD u144) ;; 1 day for evidence submission

;; Data variables
(define-data-var next-dispute-id uint u1)
(define-data-var total-disputes uint u0)
(define-data-var total-arbitrators uint u0)
(define-data-var contract-balance uint u0)

;; Dispute structure
(define-map disputes uint {
    land-id: uint,
    plaintiff: principal,
    defendant: principal,
    dispute-type: (string-ascii 64),
    description: (string-ascii 512),
    evidence-hash: (optional (buff 32)),
    status: (string-ascii 32), ;; "active", "voting", "resolved", "appealed"
    created-at: uint,
    voting-started-at: uint,
    resolved-at: uint,
    resolution: (optional bool), ;; true = plaintiff wins, false = defendant wins
    total-votes: uint,
    votes-for-plaintiff: uint,
    votes-for-defendant: uint,
    required-votes: uint
})

;; Arbitrator structure
(define-map arbitrators principal {
    stake-amount: uint,
    reputation-score: uint,
    total-cases: uint,
    correct-votes: uint,
    registration-block: uint,
    is-active: bool,
    specialization: (string-ascii 64)
})

;; Arbitrator votes on disputes
(define-map arbitrator-votes {dispute-id: uint, arbitrator: principal} {
    vote: bool, ;; true = plaintiff wins, false = defendant wins
    confidence: uint, ;; 1-10 scale
    reasoning: (string-ascii 256),
    voted-at: uint
})

;; Evidence submissions
(define-map evidence uint {
    dispute-id: uint,
    submitter: principal,
    evidence-type: (string-ascii 32),
    evidence-hash: (buff 32),
    description: (string-ascii 256),
    submitted-at: uint
})

;; Appeal structure
(define-map appeals uint {
    original-dispute-id: uint,
    appellant: principal,
    appeal-reason: (string-ascii 256),
    appeal-fee: uint,
    created-at: uint,
    status: (string-ascii 32)
})

;; Active arbitrators list for random selection
(define-data-var active-arbitrators (list 100 principal) (list))

;; Helper functions

;; Check if principal is an active arbitrator
(define-private (is-active-arbitrator (arbitrator principal))
    (match (map-get? arbitrators arbitrator)
        arb (get is-active arb)
        false
    )
)

;; Check if dispute is in active status
(define-private (is-dispute-active (dispute-id uint))
    (match (map-get? disputes dispute-id)
        dispute (or (is-eq (get status dispute) "active") (is-eq (get status dispute) "voting"))
        false
    )
)

;; Check if voting period is still active
(define-private (is-voting-period-active (dispute-id uint))
    (match (map-get? disputes dispute-id)
        dispute (let ((voting-started (get voting-started-at dispute)))
            (and 
                (> voting-started u0)
                (< stacks-block-height (+ voting-started VOTING-PERIOD))
            )
        )
        false
    )
)

;; Calculate required votes based on dispute complexity
(define-private (calculate-required-votes (dispute-type (string-ascii 64)))
    (if (or (is-eq dispute-type "ownership-transfer") (is-eq dispute-type "boundary-dispute"))
        u5 ;; More complex cases need more votes
        u3 ;; Simple cases need fewer votes
    )
)

;; Add arbitrator to active list
(define-private (add-to-active-arbitrators (arbitrator principal))
    (let ((current-list (var-get active-arbitrators)))
        (var-set active-arbitrators 
            (unwrap-panic (as-max-len? (append current-list arbitrator) u100))
        )
    )
)

;; Remove arbitrator from active list
(define-private (remove-from-active-arbitrators (arbitrator principal))
    (var-set active-arbitrators 
        (filter is-not-target-arbitrator (var-get active-arbitrators))
    )
)

;; Filter helper for removing arbitrator
(define-private (is-not-target-arbitrator (arb principal))
    (not (is-eq arb tx-sender))
)

;; Public functions

;; Register as arbitrator
(define-public (register-arbitrator 
    (stake-amount uint) 
    (specialization (string-ascii 64))
)
    (let (
        (caller tx-sender)
    )
        ;; Validate inputs
        (asserts! (>= stake-amount ARBITRATOR-STAKE) ERR-INSUFFICIENT-STAKE)
        (asserts! (>= (stx-get-balance caller) stake-amount) ERR-INSUFFICIENT-BALANCE)
        (asserts! (is-none (map-get? arbitrators caller)) ERR-ALREADY-ARBITRATOR)
        
        ;; Transfer stake
        (try! (stx-transfer? stake-amount caller (as-contract tx-sender)))
        
        ;; Register arbitrator
        (map-set arbitrators caller {
            stake-amount: stake-amount,
            reputation-score: u100, ;; Start with neutral reputation
            total-cases: u0,
            correct-votes: u0,
            registration-block: stacks-block-height,
            is-active: true,
            specialization: specialization
        })
        
        ;; Add to active arbitrators list
        (add-to-active-arbitrators caller)
        
        ;; Update counters
        (var-set total-arbitrators (+ (var-get total-arbitrators) u1))
        (var-set contract-balance (+ (var-get contract-balance) stake-amount))
        
        (ok true)
    )
)

;; File a dispute
(define-public (file-dispute 
    (land-id uint)
    (defendant principal)
    (dispute-type (string-ascii 64))
    (description (string-ascii 512))
    (evidence-hash (optional (buff 32)))
)
    (let (
        (dispute-id (var-get next-dispute-id))
        (caller tx-sender)
        (required-votes (calculate-required-votes dispute-type))
    )
        ;; Validate inputs
        (asserts! (not (is-eq caller defendant)) ERR-INVALID-INPUT)
        (asserts! (>= (stx-get-balance caller) DISPUTE-FEE) ERR-INSUFFICIENT-BALANCE)
        (asserts! (>= (var-get total-arbitrators) MINIMUM-ARBITRATORS) ERR-MINIMUM-VOTES-NOT-REACHED)
        
        ;; Transfer dispute fee
        (try! (stx-transfer? DISPUTE-FEE caller (as-contract tx-sender)))
        
        ;; Create dispute
        (map-set disputes dispute-id {
            land-id: land-id,
            plaintiff: caller,
            defendant: defendant,
            dispute-type: dispute-type,
            description: description,
            evidence-hash: evidence-hash,
            status: "active",
            created-at: stacks-block-height,
            voting-started-at: u0,
            resolved-at: u0,
            resolution: none,
            total-votes: u0,
            votes-for-plaintiff: u0,
            votes-for-defendant: u0,
            required-votes: required-votes
        })
        
        ;; Update counters
        (var-set next-dispute-id (+ dispute-id u1))
        (var-set total-disputes (+ (var-get total-disputes) u1))
        (var-set contract-balance (+ (var-get contract-balance) DISPUTE-FEE))
        
        (ok dispute-id)
    )
)

;; Submit evidence for a dispute
(define-public (submit-evidence 
    (dispute-id uint)
    (evidence-type (string-ascii 32))
    (evidence-hash (buff 32))
    (description (string-ascii 256))
)
    (let (
        (caller tx-sender)
        (dispute (unwrap! (map-get? disputes dispute-id) ERR-NOT-FOUND))
    )
        ;; Validate submission
        (asserts! (is-eq (get status dispute) "active") ERR-DISPUTE-CLOSED)
        (asserts! (or (is-eq caller (get plaintiff dispute)) (is-eq caller (get defendant dispute))) ERR-NOT-AUTHORIZED)
        (asserts! (< stacks-block-height (+ (get created-at dispute) EVIDENCE-SUBMISSION-PERIOD)) ERR-VOTING-PERIOD-ENDED)
        
        ;; Store evidence
        (map-set evidence (+ (* dispute-id u1000) stacks-block-height) {
            dispute-id: dispute-id,
            submitter: caller,
            evidence-type: evidence-type,
            evidence-hash: evidence-hash,
            description: description,
            submitted-at: stacks-block-height
        })
        
        (ok true)
    )
)

;; Start voting period for a dispute
(define-public (start-voting (dispute-id uint))
    (let (
        (dispute (unwrap! (map-get? disputes dispute-id) ERR-NOT-FOUND))
    )
        ;; Validate voting start
        (asserts! (is-eq (get status dispute) "active") ERR-DISPUTE-CLOSED)
        (asserts! (>= stacks-block-height (+ (get created-at dispute) EVIDENCE-SUBMISSION-PERIOD)) ERR-INVALID-INPUT)
        (asserts! (>= (var-get total-arbitrators) MINIMUM-ARBITRATORS) ERR-MINIMUM-VOTES-NOT-REACHED)
        
        ;; Update dispute status
        (map-set disputes dispute-id (merge dispute {
            status: "voting",
            voting-started-at: stacks-block-height
        }))
        
        (ok true)
    )
)

;; Arbitrator votes on a dispute
(define-public (vote-on-dispute 
    (dispute-id uint)
    (vote bool) ;; true = plaintiff wins, false = defendant wins
    (confidence uint)
    (reasoning (string-ascii 256))
)
    (let (
        (caller tx-sender)
        (dispute (unwrap! (map-get? disputes dispute-id) ERR-NOT-FOUND))
        (arbitrator-data (unwrap! (map-get? arbitrators caller) ERR-NOT-AUTHORIZED))
    )
        ;; Validate vote
        (asserts! (get is-active arbitrator-data) ERR-NOT-AUTHORIZED)
        (asserts! (is-eq (get status dispute) "voting") ERR-DISPUTE-CLOSED)
        (asserts! (is-voting-period-active dispute-id) ERR-VOTING-PERIOD-ENDED)
        (asserts! (is-none (map-get? arbitrator-votes {dispute-id: dispute-id, arbitrator: caller})) ERR-ALREADY-VOTED)
        (asserts! (and (>= confidence u1) (<= confidence u10)) ERR-INVALID-INPUT)
        
        ;; Record vote
        (map-set arbitrator-votes {dispute-id: dispute-id, arbitrator: caller} {
            vote: vote,
            confidence: confidence,
            reasoning: reasoning,
            voted-at: stacks-block-height
        })
        
        ;; Update dispute vote counts
        (let (
            (new-total-votes (+ (get total-votes dispute) u1))
            (new-plaintiff-votes (if vote (+ (get votes-for-plaintiff dispute) u1) (get votes-for-plaintiff dispute)))
            (new-defendant-votes (if vote (get votes-for-defendant dispute) (+ (get votes-for-defendant dispute) u1)))
        )
            (map-set disputes dispute-id (merge dispute {
                total-votes: new-total-votes,
                votes-for-plaintiff: new-plaintiff-votes,
                votes-for-defendant: new-defendant-votes
            }))
        )
        
        ;; Update arbitrator stats
        (map-set arbitrators caller (merge arbitrator-data {
            total-cases: (+ (get total-cases arbitrator-data) u1)
        }))
        
        (ok true)
    )
)

;; Resolve dispute after voting period
(define-public (resolve-dispute (dispute-id uint))
    (let (
        (dispute (unwrap! (map-get? disputes dispute-id) ERR-NOT-FOUND))
        (plaintiff-votes (get votes-for-plaintiff dispute))
        (defendant-votes (get votes-for-defendant dispute))
        (total-votes (get total-votes dispute))
        (required-votes (get required-votes dispute))
    )
        ;; Validate resolution
        (asserts! (is-eq (get status dispute) "voting") ERR-DISPUTE-CLOSED)
        (asserts! (not (is-voting-period-active dispute-id)) ERR-VOTING-PERIOD-ENDED)
        (asserts! (>= total-votes required-votes) ERR-MINIMUM-VOTES-NOT-REACHED)
        
        ;; Determine resolution
        (let (
            (plaintiff-wins (> plaintiff-votes defendant-votes))
        )
            ;; Update dispute with resolution
            (map-set disputes dispute-id (merge dispute {
                status: "resolved",
                resolved-at: stacks-block-height,
                resolution: (some plaintiff-wins)
            }))
            
            ;; Update arbitrator reputations based on majority vote
            ;; This would be implemented with additional helper functions
            
            (ok plaintiff-wins)
        )
    )
)

;; Appeal a dispute resolution
(define-public (appeal-dispute 
    (dispute-id uint)
    (appeal-reason (string-ascii 256))
)
    (let (
        (caller tx-sender)
        (dispute (unwrap! (map-get? disputes dispute-id) ERR-NOT-FOUND))
        (appeal-fee (* DISPUTE-FEE u2)) ;; Double the original dispute fee
    )
        ;; Validate appeal
        (asserts! (is-eq (get status dispute) "resolved") ERR-DISPUTE-ACTIVE)
        (asserts! (or (is-eq caller (get plaintiff dispute)) (is-eq caller (get defendant dispute))) ERR-NOT-AUTHORIZED)
        (asserts! (>= (stx-get-balance caller) appeal-fee) ERR-INSUFFICIENT-BALANCE)
        (asserts! (< stacks-block-height (+ (get resolved-at dispute) EVIDENCE-SUBMISSION-PERIOD)) ERR-VOTING-PERIOD-ENDED)
        
        ;; Transfer appeal fee
        (try! (stx-transfer? appeal-fee caller (as-contract tx-sender)))
        
        ;; Create appeal record
        (map-set appeals dispute-id {
            original-dispute-id: dispute-id,
            appellant: caller,
            appeal-reason: appeal-reason,
            appeal-fee: appeal-fee,
            created-at: stacks-block-height,
            status: "pending"
        })
        
        ;; Update dispute status
        (map-set disputes dispute-id (merge dispute {
            status: "appealed"
        }))
        
        ;; Update contract balance
        (var-set contract-balance (+ (var-get contract-balance) appeal-fee))
        
        (ok true)
    )
)

;; Deactivate arbitrator
(define-public (deactivate-arbitrator)
    (let (
        (caller tx-sender)
        (arbitrator-data (unwrap! (map-get? arbitrators caller) ERR-NOT-FOUND))
    )
        (asserts! (get is-active arbitrator-data) ERR-NOT-FOUND)
        
        ;; Deactivate arbitrator
        (map-set arbitrators caller (merge arbitrator-data {
            is-active: false
        }))
        
        ;; Remove from active list
        (remove-from-active-arbitrators caller)
        
        ;; Return stake (in a real implementation, this might have conditions)
        (as-contract (stx-transfer? (get stake-amount arbitrator-data) tx-sender caller))
    )
)

;; Withdraw contract fees (admin function)
(define-public (withdraw-fees (amount uint))
    (begin
        (asserts! (is-eq tx-sender CONTRACT-OWNER) ERR-NOT-AUTHORIZED)
        (asserts! (<= amount (var-get contract-balance)) ERR-INSUFFICIENT-BALANCE)
        
        (as-contract (try! (stx-transfer? amount tx-sender CONTRACT-OWNER)))
        (var-set contract-balance (- (var-get contract-balance) amount))
        
        (ok true)
    )
)

;; Read-only functions

;; Get dispute details
(define-read-only (get-dispute-details (dispute-id uint))
    (map-get? disputes dispute-id)
)

;; Get arbitrator info
(define-read-only (get-arbitrator-info (arbitrator principal))
    (map-get? arbitrators arbitrator)
)

;; Get arbitrator vote
(define-read-only (get-arbitrator-vote (dispute-id uint) (arbitrator principal))
    (map-get? arbitrator-votes {dispute-id: dispute-id, arbitrator: arbitrator})
)

;; Get appeal info
(define-read-only (get-appeal-info (dispute-id uint))
    (map-get? appeals dispute-id)
)

;; Get total disputes
(define-read-only (get-total-disputes)
    (var-get total-disputes)
)

;; Get total arbitrators
(define-read-only (get-total-arbitrators)
    (var-get total-arbitrators)
)

;; Get next dispute ID
(define-read-only (get-next-dispute-id)
    (var-get next-dispute-id)
)

;; Get active arbitrators
(define-read-only (get-active-arbitrators)
    (var-get active-arbitrators)
)

;; Get contract balance
(define-read-only (get-contract-balance)
    (var-get contract-balance)
)

;; Check if dispute can be resolved
(define-read-only (can-resolve-dispute (dispute-id uint))
    (match (map-get? disputes dispute-id)
        dispute (and
            (is-eq (get status dispute) "voting")
            (not (is-voting-period-active dispute-id))
            (>= (get total-votes dispute) (get required-votes dispute))
        )
        false
    )
)

;; Get dispute resolution status
(define-read-only (get-dispute-resolution (dispute-id uint))
    (match (map-get? disputes dispute-id)
        dispute (get resolution dispute)
        none
    )
)
