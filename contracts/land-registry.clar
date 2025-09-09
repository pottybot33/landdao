;; Land Registry Smart Contract
;; A comprehensive NFT-based land ownership system for the LandDAO platform
;; This contract manages land parcels as NFTs with detailed metadata and ownership tracking

;; Error codes
(define-constant ERR-NOT-AUTHORIZED (err u401))
(define-constant ERR-ALREADY-EXISTS (err u402))
(define-constant ERR-NOT-FOUND (err u404))
(define-constant ERR-INVALID-COORDINATES (err u405))
(define-constant ERR-INVALID-SIZE (err u406))
(define-constant ERR-TRANSFER-FAILED (err u407))
(define-constant ERR-INSUFFICIENT-BALANCE (err u408))
(define-constant ERR-LAND-LOCKED (err u409))
(define-constant ERR-INVALID-PRICE (err u410))

;; Constants
(define-constant CONTRACT-OWNER tx-sender)
(define-constant REGISTRATION-FEE u100000) ;; 0.1 STX in microSTX
(define-constant TRANSFER-FEE u50000) ;; 0.05 STX in microSTX

;; NFT definition
(define-non-fungible-token land-parcel uint)

;; Data variables
(define-data-var next-land-id uint u1)
(define-data-var total-parcels uint u0)
(define-data-var contract-balance uint u0)

;; Land parcel structure
(define-map land-parcels uint {
    owner: principal,
    x-coordinate: uint,
    y-coordinate: uint,
    size: uint, ;; Size in square meters
    description: (string-ascii 256),
    registration-block: uint,
    last-transfer-block: uint,
    is-disputed: bool,
    is-locked: bool,
    market-price: uint,
    land-use-type: (string-ascii 64),
    verification-status: (string-ascii 32)
})

;; Owner land tracking
(define-map owner-lands principal (list 100 uint))

;; Land location index for spatial queries
(define-map location-index {x: uint, y: uint} uint)

;; Land market data
(define-map market-listings uint {
    seller: principal,
    price: uint,
    listed-at-block: uint,
    is-active: bool
})

;; Authorized operators (for land transfers)
(define-map authorized-operators {owner: principal, operator: principal} bool)

;; Land verification data
(define-map verification-requests uint {
    requestor: principal,
    verifier: principal,
    status: (string-ascii 32),
    requested-at: uint,
    verified-at: uint
})

;; Helper functions

;; Check if coordinates are valid (within reasonable bounds)
(define-private (is-valid-coordinates (x uint) (y uint))
    (and 
        (<= x u1000000) ;; Max 1,000,000 coordinate units
        (<= y u1000000)
        (> x u0)
        (> y u0)
    )
)

;; Check if size is valid
(define-private (is-valid-size (size uint))
    (and 
        (> size u0)
        (<= size u10000000) ;; Max 10,000,000 square meters (10,000 hectares)
    )
)

;; Get land owner
(define-private (get-land-owner (land-id uint))
    (match (map-get? land-parcels land-id)
        parcel (some (get owner parcel))
        none
    )
)

;; Check if caller is land owner
(define-private (is-land-owner (land-id uint) (caller principal))
    (match (get-land-owner land-id)
        owner (is-eq owner caller)
        false
    )
)

;; Add land to owner's list
(define-private (add-land-to-owner (owner principal) (land-id uint))
    (let ((current-lands (default-to (list) (map-get? owner-lands owner))))
        (map-set owner-lands owner (unwrap-panic (as-max-len? (append current-lands land-id) u100)))
    )
)

;; Remove land from owner's list
(define-private (remove-land-from-owner (owner principal) (land-id uint))
    (let ((current-lands (default-to (list) (map-get? owner-lands owner))))
        (map-set owner-lands owner (filter is-not-target-land current-lands))
    )
)

;; Filter helper for removing land from owner list
(define-private (is-not-target-land (id uint))
    (not (is-eq id (var-get next-land-id)))
)

;; Public functions

;; Register/mint a new land parcel
(define-public (mint-land 
    (x-coord uint) 
    (y-coord uint) 
    (parcel-size uint) 
    (description (string-ascii 256))
    (land-use (string-ascii 64))
)
    (let (
        (land-id (var-get next-land-id))
        (caller tx-sender)
    )
        ;; Validate inputs
        (asserts! (is-valid-coordinates x-coord y-coord) ERR-INVALID-COORDINATES)
        (asserts! (is-valid-size parcel-size) ERR-INVALID-SIZE)
        (asserts! (is-none (map-get? location-index {x: x-coord, y: y-coord})) ERR-ALREADY-EXISTS)
        (asserts! (>= (stx-get-balance caller) REGISTRATION-FEE) ERR-INSUFFICIENT-BALANCE)
        
        ;; Transfer registration fee
        (try! (stx-transfer? REGISTRATION-FEE caller (as-contract tx-sender)))
        
        ;; Mint NFT
        (try! (nft-mint? land-parcel land-id caller))
        
        ;; Store land data
        (map-set land-parcels land-id {
            owner: caller,
            x-coordinate: x-coord,
            y-coordinate: y-coord,
            size: parcel-size,
            description: description,
            registration-block: stacks-block-height,
            last-transfer-block: stacks-block-height,
            is-disputed: false,
            is-locked: false,
            market-price: u0,
            land-use-type: land-use,
            verification-status: "pending"
        })
        
        ;; Update indexes
        (map-set location-index {x: x-coord, y: y-coord} land-id)
        (add-land-to-owner caller land-id)
        
        ;; Update counters
        (var-set next-land-id (+ land-id u1))
        (var-set total-parcels (+ (var-get total-parcels) u1))
        (var-set contract-balance (+ (var-get contract-balance) REGISTRATION-FEE))
        
        (ok land-id)
    )
)

;; Transfer land ownership
(define-public (transfer-land (land-id uint) (new-owner principal))
    (let (
        (caller tx-sender)
        (parcel (unwrap! (map-get? land-parcels land-id) ERR-NOT-FOUND))
    )
        ;; Validate transfer
        (asserts! (is-land-owner land-id caller) ERR-NOT-AUTHORIZED)
        (asserts! (not (get is-locked parcel)) ERR-LAND-LOCKED)
        (asserts! (not (get is-disputed parcel)) ERR-LAND-LOCKED)
        (asserts! (>= (stx-get-balance caller) TRANSFER-FEE) ERR-INSUFFICIENT-BALANCE)
        
        ;; Transfer fee
        (try! (stx-transfer? TRANSFER-FEE caller (as-contract tx-sender)))
        
        ;; Transfer NFT
        (try! (nft-transfer? land-parcel land-id caller new-owner))
        
        ;; Update land data
        (map-set land-parcels land-id (merge parcel {
            owner: new-owner,
            last-transfer-block: stacks-block-height
        }))
        
        ;; Update owner lists
        (remove-land-from-owner caller land-id)
        (add-land-to-owner new-owner land-id)
        
        ;; Update contract balance
        (var-set contract-balance (+ (var-get contract-balance) TRANSFER-FEE))
        
        (ok true)
    )
)

;; List land for sale
(define-public (list-for-sale (land-id uint) (price uint))
    (let (
        (caller tx-sender)
        (parcel (unwrap! (map-get? land-parcels land-id) ERR-NOT-FOUND))
    )
        (asserts! (is-land-owner land-id caller) ERR-NOT-AUTHORIZED)
        (asserts! (not (get is-locked parcel)) ERR-LAND-LOCKED)
        (asserts! (not (get is-disputed parcel)) ERR-LAND-LOCKED)
        (asserts! (> price u0) ERR-INVALID-PRICE)
        
        ;; Create market listing
        (map-set market-listings land-id {
            seller: caller,
            price: price,
            listed-at-block: stacks-block-height,
            is-active: true
        })
        
        ;; Update land market price
        (map-set land-parcels land-id (merge parcel {
            market-price: price
        }))
        
        (ok true)
    )
)

;; Purchase listed land
(define-public (purchase-land (land-id uint))
    (let (
        (buyer tx-sender)
        (listing (unwrap! (map-get? market-listings land-id) ERR-NOT-FOUND))
        (parcel (unwrap! (map-get? land-parcels land-id) ERR-NOT-FOUND))
        (seller (get seller listing))
        (price (get price listing))
    )
        (asserts! (get is-active listing) ERR-NOT-FOUND)
        (asserts! (not (get is-disputed parcel)) ERR-LAND-LOCKED)
        (asserts! (>= (stx-get-balance buyer) (+ price TRANSFER-FEE)) ERR-INSUFFICIENT-BALANCE)
        
        ;; Transfer payment to seller
        (try! (stx-transfer? price buyer seller))
        ;; Transfer fee to contract
        (try! (stx-transfer? TRANSFER-FEE buyer (as-contract tx-sender)))
        
        ;; Transfer NFT
        (try! (nft-transfer? land-parcel land-id seller buyer))
        
        ;; Update land ownership
        (map-set land-parcels land-id (merge parcel {
            owner: buyer,
            last-transfer-block: stacks-block-height,
            market-price: u0
        }))
        
        ;; Deactivate listing
        (map-set market-listings land-id (merge listing {
            is-active: false
        }))
        
        ;; Update owner lists
        (remove-land-from-owner seller land-id)
        (add-land-to-owner buyer land-id)
        
        ;; Update contract balance
        (var-set contract-balance (+ (var-get contract-balance) TRANSFER-FEE))
        
        (ok true)
    )
)

;; Update land description
(define-public (update-description (land-id uint) (new-description (string-ascii 256)))
    (let (
        (caller tx-sender)
        (parcel (unwrap! (map-get? land-parcels land-id) ERR-NOT-FOUND))
    )
        (asserts! (is-land-owner land-id caller) ERR-NOT-AUTHORIZED)
        (asserts! (not (get is-locked parcel)) ERR-LAND-LOCKED)
        
        (map-set land-parcels land-id (merge parcel {
            description: new-description
        }))
        
        (ok true)
    )
)

;; Lock/unlock land (admin function)
(define-public (set-land-lock (land-id uint) (lock-status bool))
    (let (
        (parcel (unwrap! (map-get? land-parcels land-id) ERR-NOT-FOUND))
    )
        (asserts! (is-eq tx-sender CONTRACT-OWNER) ERR-NOT-AUTHORIZED)
        
        (map-set land-parcels land-id (merge parcel {
            is-locked: lock-status
        }))
        
        (ok true)
    )
)

;; Set dispute status (admin function)
(define-public (set-dispute-status (land-id uint) (dispute-status bool))
    (let (
        (parcel (unwrap! (map-get? land-parcels land-id) ERR-NOT-FOUND))
    )
        (asserts! (is-eq tx-sender CONTRACT-OWNER) ERR-NOT-AUTHORIZED)
        
        (map-set land-parcels land-id (merge parcel {
            is-disputed: dispute-status
        }))
        
        (ok true)
    )
)

;; Request land verification
(define-public (request-verification (land-id uint))
    (let (
        (caller tx-sender)
        (parcel (unwrap! (map-get? land-parcels land-id) ERR-NOT-FOUND))
    )
        (asserts! (is-land-owner land-id caller) ERR-NOT-AUTHORIZED)
        
        (map-set verification-requests land-id {
            requestor: caller,
            verifier: CONTRACT-OWNER,
            status: "pending",
            requested-at: stacks-block-height,
            verified-at: u0
        })
        
        (ok true)
    )
)

;; Verify land (admin function)
(define-public (verify-land (land-id uint) (verification-result (string-ascii 32)))
    (let (
        (parcel (unwrap! (map-get? land-parcels land-id) ERR-NOT-FOUND))
        (request (unwrap! (map-get? verification-requests land-id) ERR-NOT-FOUND))
    )
        (asserts! (is-eq tx-sender CONTRACT-OWNER) ERR-NOT-AUTHORIZED)
        
        ;; Update verification request
        (map-set verification-requests land-id (merge request {
            status: verification-result,
            verified-at: stacks-block-height
        }))
        
        ;; Update land verification status
        (map-set land-parcels land-id (merge parcel {
            verification-status: verification-result
        }))
        
        (ok true)
    )
)

;; Read-only functions

;; Get land parcel details
(define-read-only (get-land-details (land-id uint))
    (map-get? land-parcels land-id)
)

;; Get land by coordinates
(define-read-only (get-land-by-coordinates (x uint) (y uint))
    (match (map-get? location-index {x: x, y: y})
        land-id (map-get? land-parcels land-id)
        none
    )
)

;; Get lands owned by principal
(define-read-only (get-owner-lands (owner principal))
    (map-get? owner-lands owner)
)

;; Get market listing
(define-read-only (get-market-listing (land-id uint))
    (map-get? market-listings land-id)
)

;; Get verification request
(define-read-only (get-verification-request (land-id uint))
    (map-get? verification-requests land-id)
)

;; Get total registered parcels
(define-read-only (get-total-parcels)
    (var-get total-parcels)
)

;; Get next land ID
(define-read-only (get-next-land-id)
    (var-get next-land-id)
)

;; Get contract balance
(define-read-only (get-contract-balance)
    (var-get contract-balance)
)

;; Get NFT owner
(define-read-only (get-owner (land-id uint))
    (ok (nft-get-owner? land-parcel land-id))
)

;; Get NFT URI (for metadata)
(define-read-only (get-token-uri (land-id uint))
    (ok (some (concat "https://landdao.io/metadata/" (int-to-ascii (to-int land-id)))))
)

;; Get last token ID
(define-read-only (get-last-token-id)
    (ok (- (var-get next-land-id) u1))
)
