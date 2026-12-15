;;;; kernel-media-test.lsp --- Multimodal turn-input boundaries.

(defpackage #:enchiridion-kernel-media-test
  (:use #:cl)
  (:import-from #:rove #:deftest #:ok)
  (:export #:run))

(in-package #:enchiridion-kernel-media-test)

(defun run ()
  (rove:run-tests '(rich-followups-retain-parts-and-sender-time
                    turn-media-budget-keeps-current-input-order
                    persisted-media-summary-is-text-only)))

(deftest rich-followups-retain-parts-and-sender-time ()
  (let* ((part (enchiridion.media:from-bytes #(137 80 78 71 13 10 26 10) "image/png" "sample.png"))
         (message (enchiridion.channel:normalize
                   :text "look" :ts 123 :parts (list part)))
         (values (multiple-value-list
                  (enchiridion.kernel::followup-entry message))))
    (ok (equal "look" (first values)))
    (ok (eql 123 (second values)))
    (ok (eq part (first (third values))))))

(deftest turn-media-budget-keeps-current-input-order ()
  (let* ((small (enchiridion.media:from-bytes #(137 80 78 71 13 10 26 10) "image/png"))
         (later (enchiridion.media:from-bytes #(137 80 78 71 13 10 26 10) "image/png"))
         (enchiridion.kernel::*turn-media-bytes* 0)
         (enchiridion.kernel::*turn-media-count* 0))
    (ok (equal (list small later)
               (enchiridion.kernel::bounded-media-parts (list small later))))
    (ok (= 16 enchiridion.kernel::*turn-media-bytes*))))

(deftest persisted-media-summary-is-text-only ()
  (let* ((part (enchiridion.media:from-bytes #(137 80 78 71 13 10 26 10) "image/png"))
         (text (enchiridion.kernel::summarized-user-text
                "describe this" (list part))))
    (ok (stringp text))
    (ok (search "describe this" text))
    (ok (> (length text) (length "describe this")))))
