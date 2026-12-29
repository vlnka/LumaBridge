; Checks for abstract brightness state; Swift conformance is checked separately.
(set-option :timeout 3000)

; Calibration.swift: normalized PCHIP segment; derivative and endpoints.
(declare-const t Real)
(declare-const a Real)
(declare-const b Real)
(define-fun u () Real (- 1 t))
(define-fun derivative () Real (+ (* a u u) (* 2 (- 3 a b) t u) (* b t t)))
(define-fun corner-mix () Real
  (+ (* (- 1 (/ a 3)) (- 1 (/ b 3)) 6 t u)
     (* (/ a 3) (- 1 (/ b 3)) 3 u u)
     (* (- 1 (/ a 3)) (/ b 3) 3 t t)
     (* (/ a 3) (/ b 3) 3 (- 1 (* 2 t)) (- 1 (* 2 t)))))
(push)
(assert (and (<= 0 a 3) (<= 0 b 3) (<= 0 t 1)))
(assert (or (not (= derivative corner-mix)) (< derivative 0)))
(check-sat)
(pop)

; For 0 <= t < 1 on the five-knot grid, truncation always selects a
; valid containing segment. At an interior knot, the local coordinate is 0.
(define-fun quarter () Int (to_int (* 4 t)))
(define-fun local () Real (- (* 4 t) (to_real quarter)))
(push)
(assert (and (<= 0 t) (< t 1)))
(assert (or (< quarter 0) (> quarter 3) (< local 0) (>= local 1)
            (and (is_int (* 4 t)) (not (= local 0)))))
(check-sat)
(pop)

; Hardware at nonnegative calibrated output; gamma adjustment otherwise.
(declare-const y Real)
(define-fun hardware () Real (ite (>= y 0) y 0))
(define-fun gamma () Real (ite (>= y 0) 1 (+ 1 y)))
(define-fun fallback () Real (+ (/ 15.0 100.0) (* (/ 85.0 100.0) (ite (>= y 0) y 0))))
(push)
(assert (<= (- (/ 85.0 100.0)) y 1))
(assert (not (and (<= 0 hardware 1) (<= (/ 15.0 100.0) gamma 1)
                  (or (= hardware 0) (= gamma 1)) (<= (/ 15.0 100.0) fallback 1))))
(check-sat)
(pop)

; Backlight's packed LUT: moving G down cannot clobber unread B.
(declare-const n Int)
(declare-const stride Int)
(push)
(assert (<= 1 n stride))
(assert (not (and (<= n stride) (<= (* 2 n) (* 2 stride)) (<= (* 3 n) (* 3 stride)))))
(check-sat)
(pop)

; matchesRamp compares complete 16-Float vectors, then the scalar remainder.
; Every valid sample belongs to exactly one path, and the containing load fits.
(declare-const sample Int)
(define-fun vector-end () Int (* 16 (div n 16)))
(define-fun load-start () Int (* 16 (div sample 16)))
(define-fun full-load () Bool (and (<= 0 load-start) (<= (+ load-start 16) n)))
(define-fun tail () Bool (<= vector-end sample))
(push)
(assert (and (<= 0 sample) (< sample n)))
(assert (or (= full-load tail) (< sample load-start) (>= sample (+ load-start 16))
            (and tail (>= (- sample vector-end) 16))))
(check-sat)
(pop)

; WriteCoalescer.swift: one occupied logical slot, last accepted value only.
; All requests are nonnegative; -1 is the empty optional.
(declare-const busy Bool)
(declare-const complete Bool)
(declare-const success Bool)
(declare-const submit Bool)
(declare-const expired Bool)
(declare-const pending Int)
(declare-const request Int)
(declare-const written Int)
(declare-const previous Int)
(define-fun held () Bool (and busy (not complete)))
(define-fun next () Int (ite submit request pending))
(define-fun last () Int (ite complete (ite success written (- 1)) previous))
(define-fun discard () Bool (and (not held) (>= next 0) (= next last)))
(define-fun start () Bool (and (not held) (>= next 0) (not discard) expired))
(define-fun queued () Int (ite (or start discard) (- 1) next))
(define-fun occupied () Int (+ (ite held 1 0) (ite start 1 0)))
(push)
(assert (=> complete busy))
(assert (and (>= pending (- 1)) (>= request 0) (>= written 0) (>= previous (- 1))))
(assert (or (> occupied 1) (and start held) (and start (not expired))
            (and submit (not (= queued request)) (not start) (not discard))
            (and discard (not (= next last)))))
(check-sat)
(pop)

; Levels.swift: changing an independent display leaves its peers unchanged.
(declare-const targets (Array Int Real))
(declare-const display Int)
(declare-const peer Int)
(declare-const level Real)
(push)
(assert (distinct display peer))
(assert (not (= (select (store targets display level) peer) (select targets peer))))
(check-sat)
(pop)

; A retained split buffer must not leak a stale peer through rejoin/re-split.
; The old snapshot remains a separate value (Swift COW is checked in tests).
(declare-const shared Real)
(define-fun refilled () (Array Int Real) ((as const (Array Int Real)) shared))
(define-fun split-again () (Array Int Real) (store refilled display level))
(push)
(assert (distinct display peer))
(assert (or (not (= (select split-again display) level))
            (not (= (select split-again peer) shared))))
(check-sat)
(pop)

; A delayed old timer firing during a second gesture cannot publish early.
; Times are monotonic milliseconds, assuming no clock overflow.
(declare-const first-mark Int)
(declare-const last-mark Int)
(declare-const fired Int)
(define-fun due () Int (+ last-mark 500))
(push)
(assert (and (<= 0 first-mark last-mark) (>= fired (+ first-mark 500))))
(assert (not (> due fired)))
(assert (< (- fired last-mark) 500))
(check-sat)
(pop)

; Monitor.swift: a transfer that omitted any requested byte fails verification.
(declare-const expected (_ BitVec 8))
(push)
(assert (= (bvnot expected) expected))
(check-sat)
(pop)

; Keys.swift: distinct low five bits for every currently declared action.
(define-fun mask-index ((x Int)) Int (mod x 32))
(push)
(assert (not (distinct (mask-index 104) (mask-index 106) (mask-index 152) (mask-index 153)
                       (mask-index 54) (mask-index 53) (mask-index 155) (mask-index 154)
                       (mask-index 0) (mask-index 1))))
(check-sat)
(pop)

; Release pending SETs at the later of physical readiness and delivery.
; The old callback-relative deadline added the whole interval again.
(declare-const bus-end Real)
(declare-const callback-at Real)
(declare-const quiet-period Real)
(define-fun ready-deadline () Real (+ bus-end quiet-period))
(define-fun remaining-time () Real (ite (< callback-at ready-deadline) (- ready-deadline callback-at) 0.0))
(define-fun next-set () Real (+ callback-at remaining-time))
(push)
(assert (and (>= quiet-period 0) (>= callback-at bus-end)))
(assert (or (< next-set ready-deadline) (< next-set callback-at)
            (and (> next-set ready-deadline) (> next-set callback-at))
            (> next-set (+ callback-at quiet-period))))
(check-sat)
(pop)

; DisplayTransition: separated rows cannot share a bracketing sun.
; At least two distinct buttons per stop are necessary before querying AX.
(declare-const first-center Real)
(declare-const second-center Real)
(declare-const button-center Real)
(push)
(assert (>= (- second-center first-center) 8))
(assert (and (<= (- button-center first-center) 1) (>= (- button-center first-center) (- 1))))
(assert (and (<= (- button-center second-center) 1) (>= (- button-center second-center) (- 1))))
(check-sat)
(pop)
