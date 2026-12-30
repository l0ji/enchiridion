;;;; generation-test.lsp --- Candidate generations and promotion.
;;;;
;;;; The deriver here is deterministic. That is the point: the generation
;;;; lifecycle, the isolation between a candidate and the live layer, the
;;;; update branch, and rollback must be testable without a model call.

(defpackage #:enchiridion-generation-test
  (:use #:cl)
  (:import-from #:rove #:deftest #:ok #:ng #:testing)
  (:export #:run))

(in-package #:enchiridion-generation-test)

(defun scratch-store ()
  (let* ((directory (uiop:ensure-directory-pathname
                     (merge-pathnames
                      (format nil "enchiridion-generation-test-~D/"
                              (random most-positive-fixnum))
                      (uiop:ensure-directory-pathname *default-pathname-defaults*))))
         (store (enchiridion.memory.store:open-store
                 :path (merge-pathnames "memory.db" directory))))
    (values store directory)))

(defmacro with-store ((store directory) &body body)
  `(multiple-value-bind (,store ,directory) (scratch-store)
     (unwind-protect (progn ,@body)
       (ignore-errors (enchiridion.memory.store:close-store ,store))
       (uiop:delete-directory-tree ,directory
                                   :validate t
                                   :if-does-not-exist :ignore))))

(defun write-body (store body)
  (enchiridion.memory:write-episode
   store :session "s" :role "user" :body body :derive-p nil))

(defun simple-assertion (episode subject relation object
                         &key (valid-from 100) (span-end nil))
  (enchiridion.memory:make-assertion
   :subject subject
   :relation relation
   :object object
   :episode-id (enchiridion.memory:episode-id episode)
   :span-start 0
   :span-end (or span-end (length (enchiridion.memory:episode-body episode)))
   :valid-from valid-from
   :provenance "owner"
   :authority 5))

(defun test-deriver (store episode)
  "Derive a triple from the body, plus a change event for the GAMMA case."
  (declare (ignore store))
  (let ((body (enchiridion.memory:episode-body episode)))
    (cond
      ((search "alpha is beta" body)
       (values (list (simple-assertion episode "alpha" "is" "beta"
                                       :valid-from 100))
               nil))
      ((search "alpha is gamma" body)
       (values (list (simple-assertion episode "alpha" "is" "gamma"
                                       :valid-from 200))
               (list (enchiridion.memory::make-change-event
                      :episode-id (enchiridion.memory:episode-id episode)
                      :subject "alpha"
                      :relation "is"
                      :old-object "beta"
                      :new-object "gamma"
                      :event-ts 200
                      :source "owner"))))
      (t (values nil nil)))))

(deftest a-candidate-is-invisible-until-promotion ()
  (with-store (store directory)
    (let ((enchiridion.memory:*assertion-deriver*
            #'test-deriver))
      (write-body store "alpha is beta")
      (write-body store "alpha is beta again")
      (let* ((report (enchiridion.memory:build-candidate
                      store :limit 10))
             (generation (getf report :generation-id)))
        (testing "the build completes with a candidate"
          (ok (getf report :built))
          (ok (= 2 (getf report :assertions)))
          (ok (eq :candidate (getf report :status)))
          (ok (= 2 (enchiridion.memory:generation-assertion-count
                    store generation))))
        (testing "the live layer and the live view are still empty"
          (ok (zerop (enchiridion.memory:live-generation-id store)))
          (ok (zerop (enchiridion.memory:live-assertion-count store))))
        (enchiridion.memory:promote-generation store generation)
        (testing "promotion switches the live view"
          (ok (= generation (enchiridion.memory:live-generation-id store)))
          (ok (= 2 (enchiridion.memory:live-assertion-count store))))
        (enchiridion.memory:rollback-generation store generation)
        (testing "rollback returns the pointer to the parent"
          (ok (zerop (enchiridion.memory:live-generation-id store)))
          (ok (zerop (enchiridion.memory:live-assertion-count store))))))))

(deftest a-build-resumes-the-same-generation ()
  (with-store (store directory)
    (let ((enchiridion.memory:*assertion-deriver*
            #'test-deriver))
      (write-body store "alpha is beta")
      (write-body store "gamma is delta")
      (write-body store "alpha is beta again")
      (let* ((first (enchiridion.memory:build-candidate store :limit 1))
             (id (getf first :generation-id))
             (second (enchiridion.memory:build-candidate store :limit 1))
             (third (enchiridion.memory:build-candidate store :limit 1)))
        (testing "the first batch leaves a building generation"
          (ok (eq :building (getf first :status)))
          (ok (= 2 (getf first :remaining))))
        (testing "the next batch continues the same generation"
          (ok (= id (getf second :generation-id)))
          (ok (= 1 (getf second :remaining))))
        (testing "the last batch finishes it"
          (ok (= id (getf third :generation-id)))
          (ok (eq :candidate (getf third :status)))
          (ok (zerop (getf third :remaining))))))))

(deftest one-building-generation-survives-concurrent-starts ()
  (with-store (store directory)
    (enchiridion.memory:ensure-generation-state store)
    (let ((threads (loop repeat 8
                         collect (bordeaux-threads:make-thread
                                  (lambda ()
                                    (enchiridion.memory::ensure-building-generation
                                     store))))))
      (dolist (thread threads)
        (bordeaux-threads:join-thread thread)))
    (let ((row (first (enchiridion.memory.store:query-rows
                       store "SELECT COUNT(*) AS n FROM generations
                               WHERE status = 'building'"))))
      (ok (= 1 (enchiridion.memory.store:field row "n"))
          "eight callers share one candidate"))))

(deftest a-claim-keeps-a-second-builder-out ()
  (with-store (store directory)
    (let ((enchiridion.memory:*assertion-deriver* #'test-deriver))
      (write-body store "alpha is beta")
      (let* ((id (enchiridion.memory::ensure-building-generation store))
             (owner (enchiridion.memory::generation-claim-token)))
        (ok (enchiridion.memory::claim-generation store id owner))
        (let ((report (enchiridion.memory:build-candidate store)))
          (testing "a held claim means this caller derives nothing"
            (ok (not (getf report :built)))
            (ok (eq :claimed (getf report :reason)))
            (ok (= id (getf report :generation-id)))
            (ok (zerop (enchiridion.memory:generation-assertion-count store id)))))
        (ok (enchiridion.memory::release-generation store id owner))
        (let ((report (enchiridion.memory:build-candidate store)))
          (testing "after the release the same generation builds"
            (ok (getf report :built))
            (ok (= id (getf report :generation-id)))
            (ok (plusp (enchiridion.memory:generation-assertion-count
                        store id)))))
        (testing "and the build released the claim"
          (let ((row (enchiridion.memory:generation-row store id)))
            (ok (string= ""
                         (or (enchiridion.memory.store:field row "claim_owner")
                             "")))))))))

(deftest a-stale-claim-can-be-taken-over ()
  (with-store (store directory)
    (let* ((id (enchiridion.memory::ensure-building-generation store))
           (lease enchiridion.memory::*generation-claim-seconds*)
           (first "first-builder"))
      (ok (enchiridion.memory::claim-generation store id first :now 1000))
      (testing "a live claim is not stolen"
        (ng (enchiridion.memory::claim-generation
             store id "second-builder" :now (+ 1000 (1- lease)))))
      (testing "an expired claim is free again"
        (ok (enchiridion.memory::claim-generation
             store id "second-builder" :now (+ 1000 lease))))
      (testing "the old owner cannot release the new one's claim"
        (ng (enchiridion.memory::release-generation store id first)))
      (ok (enchiridion.memory::release-generation store id "second-builder")))))

(deftest no-deriver-builds-nothing ()
  (with-store (store directory)
    (let ((enchiridion.memory:*assertion-deriver* nil))
      (write-body store "alpha is beta")
      (let ((report (enchiridion.memory:build-candidate store)))
        (ok (not (getf report :built)))
        (ok (eq :no-deriver (getf report :reason)))
        (ok (zerop (enchiridion.memory:generation-assertion-count
                    store 1)))))))

(deftest a-change-event-makes-the-pair-an-update ()
  (with-store (store directory)
    (let ((enchiridion.memory:*assertion-deriver*
            #'test-deriver))
      (write-body store "alpha is beta")
      (write-body store "alpha is gamma")
      (let ((report (enchiridion.memory:build-candidate
                     store :limit 10)))
        (testing "both assertions are present"
          (ok (= 2 (getf report :assertions))))
        (testing "the old interval is closed and no conflict is opened"
          (ok (= 1 (getf report :closed)))
          (ok (zerop (getf report :conflicts)))
          (let ((row (first (enchiridion.memory.store:query-rows
                             store
                             "SELECT COUNT(*) AS n FROM assertions
                               WHERE generation_id = ?
                                 AND tx_to IS NOT NULL"
                             (list (getf report :generation-id))))))
            (ok (= 1 (enchiridion.memory.store:field row "n")))))))))

(deftest an-exact-duplicate-does-not-block-the-candidate ()
  (with-store (store directory)
    (let ((enchiridion.memory:*assertion-deriver*
            (lambda (store episode)
              (declare (ignore store))
              (values (list (simple-assertion episode "alpha" "is" "beta")
                            (simple-assertion episode "alpha" "is" "beta"))
                      nil))))
      (write-body store "alpha is beta")
      (let ((report (enchiridion.memory:build-candidate store :limit 10)))
        (ok (= 1 (getf report :assertions)))
        (ok (zerop (getf report :remaining)))
        (ok (= 1 (enchiridion.memory:generation-assertion-count
                  store (getf report :generation-id))))))))

(deftest an-invalid-span-is-rejected ()
  (with-store (store directory)
    (let ((enchiridion.memory:*assertion-deriver*
            (lambda (store episode)
              (declare (ignore store))
              (values (list (simple-assertion episode "alpha" "is" "beta"
                                              :span-end 0))
                      nil))))
      (write-body store "alpha is beta")
      (let ((report (enchiridion.memory:build-candidate
                     store :limit 10)))
        (ok (= 0 (getf report :assertions)))
        (ok (= 1 (getf report :rejected)))
        (ok (zerop (enchiridion.memory:generation-assertion-count
                    store (getf report :generation-id))))))))

(defstruct (json-backend (:constructor make-json-backend))
  (text "[]" :type string)
  (input-tokens 0 :type integer)
  (output-tokens 0 :type integer)
  (stop-reason "" :type string)
  (calls 0 :type integer)
  (last-prompt "" :type string))

(defmethod enchiridion.llm:complete ((backend json-backend) messages
                                     &key model tools budget)
  (declare (ignore model tools budget))
  (incf (json-backend-calls backend))
  (setf (json-backend-last-prompt backend)
        (enchiridion.llm:message-content (car (last messages))))
  (enchiridion.llm::%make-completion
   :text (json-backend-text backend)
   :model "json-fake"
   :stop-reason (json-backend-stop-reason backend)
   :input-tokens (json-backend-input-tokens backend)
   :output-tokens (json-backend-output-tokens backend)))

(defmethod enchiridion.llm:backend-name ((backend json-backend))
  (declare (ignore backend))
  "json-fake")

(defmethod enchiridion.llm:model-capabilities ((backend json-backend))
  (declare (ignore backend))
  '())

(deftest the-model-deriver-parses-a-json-array ()
  (with-store (store directory)
    (let* ((backend (make-json-backend
                     :text "```json
[{\"subject\":\"alpha\",\"relation\":\"is\",\"object\":\"beta\",\"polarity\":1,\"span_start\":0,\"span_end\":13,\"valid_from\":null,\"valid_to\":null}]
```"))
           (deriver (enchiridion.memory:make-model-assertion-deriver
                     backend)))
      (let ((episode (write-body store "alpha is beta")))
        (multiple-value-bind (assertions events) (funcall deriver store episode)
          (ok (= 1 (length assertions)))
          (ok (null events))
          (let ((assertion (first assertions)))
            (ok (string= "alpha"
                         (enchiridion.memory:assertion-subject assertion)))
            (ok (string= "beta"
                         (enchiridion.memory:assertion-object assertion)))
            (ok (= 0 (enchiridion.memory:assertion-span-start assertion)))
            (ok (= 13 (enchiridion.memory:assertion-span-end assertion)))))))))

(deftest the-model-deriver-parses-compact-tuples ()
  (with-store (store directory)
    (let* ((backend
             (make-json-backend
              :text "[[\"alpha\",\"is\",\"beta\",0,13,0,100,null],[\"gamma\",\"is\",\"delta\",0,13]]"))
           (deriver (enchiridion.memory:make-model-assertion-deriver backend))
           (episode (write-body store "alpha is beta")))
      (multiple-value-bind (assertions events) (funcall deriver store episode)
        (ok (null events))
        (ok (= 2 (length assertions)))
        (let ((first (first assertions))
              (second (second assertions)))
          (ok (string= "alpha" (enchiridion.memory:assertion-subject first)))
          (ok (string= "is" (enchiridion.memory:assertion-relation first)))
          (ok (string= "beta" (enchiridion.memory:assertion-object first)))
          (ok (= 0 (enchiridion.memory:assertion-polarity first)))
          (ok (= 100 (enchiridion.memory:assertion-valid-from first)))
          (testing "an absent tail defaults to positive and unknown dates"
            (ok (= 1 (enchiridion.memory:assertion-polarity second)))
            (ok (null (enchiridion.memory:assertion-valid-from second)))))))))

(deftest a-cut-tuple-reply-keeps-every-complete-tuple ()
  (with-store (store directory)
    (let* ((backend
             (make-json-backend
              :stop-reason "length"
              :text (concatenate
                     'string
                     "[[\"alpha\",\"is\",\"beta\",0,13],"
                     "[\"gamma\",\"is\",\"delta\",0,13],"
                     "[\"epsilon\",\"is\",\"zeta\",0")))
           (deriver (enchiridion.memory:make-model-assertion-deriver backend))
           (episode (write-body store "alpha is beta")))
      (multiple-value-bind (assertions events truncated)
          (funcall deriver store episode)
        (declare (ignore events))
        (ok truncated)
        (ok (= 2 (length assertions)))
        (ok (string= "delta"
                     (enchiridion.memory:assertion-object (second assertions))))))))

(deftest an-empty-capped-reply-is-skipped-without-repeated-paid-attempts ()
  (with-store (store directory)
    (let* ((backend (make-json-backend :text "" :stop-reason "length"
                                       :output-tokens 1024))
           (enchiridion.memory:*assertion-deriver*
             (enchiridion.memory:make-model-assertion-deriver backend)))
      (write-body store "alpha is beta")
      (let ((report (enchiridion.memory:build-candidate store :limit 1)))
        (ok (= 1 (json-backend-calls backend)))
        (ok (= 1 (getf report :processed)))
        (ok (= 1 (getf report :skipped)))
        (ok (zerop (getf report :remaining)))
        (ok (= 1024 (getf report :tokens)))
        (ok (search "without a complete assertion" (getf report :failed)))
        (enchiridion.memory:build-candidate store :limit 1)
        (ok (= 1 (json-backend-calls backend)))
        (let ((enchiridion.memory:*t2-deriver-max-tokens* 2048))
          (enchiridion.memory:build-candidate store :limit 1))
        (ok (= 2 (json-backend-calls backend)))
        (ok (enchiridion.memory.store:query-rows
             store "SELECT * FROM generation_derivations"))
        (ok (enchiridion.memory.store:query-rows
             store "SELECT * FROM episodes WHERE body = 'alpha is beta'"))))))

(deftest an-incomplete-reply-does-not-block-a-mixed-batch ()
  (with-store (store directory)
    (let ((enchiridion.memory:*assertion-deriver*
            (lambda (store episode)
              (if (string= "alpha is beta" (enchiridion.memory:episode-body episode))
                  (values nil nil t)
                  (test-deriver store episode)))))
      (write-body store "alpha is beta")
      (write-body store "alpha is gamma")
      (let ((report (enchiridion.memory:build-candidate store :limit 2)))
        (ok (= 2 (getf report :processed)))
        (ok (= 1 (getf report :skipped)))
        (ok (zerop (getf report :remaining)))
        (ok (getf report :failed))
        (ok (= 2 (length (enchiridion.memory.store:query-rows
                         store "SELECT * FROM generation_derivations"))))))))

(deftest the-deriver-brief-caps-assertions-at-the-writes-setting ()
  (with-store (store directory)
    (let* ((enchiridion.memory:*memory-writes-per-episode* 2)
           (backend
             (make-json-backend
              :text "[[\"alpha\",\"is\",\"beta\",0,13],[\"gamma\",\"is\",\"delta\",0,13],[\"epsilon\",\"is\",\"zeta\",0,13]]"))
           (deriver (enchiridion.memory:make-model-assertion-deriver backend))
           (episode (write-body store "alpha is beta")))
      (ok (search "at most 2 tuples" (enchiridion.memory::assertion-parser-brief)))
      (multiple-value-bind (assertions events) (funcall deriver store episode)
        (declare (ignore events))
        (ok (= 2 (length assertions)))))))

(defun assertion-hits (store cue generation)
  "Return the assertion rows a retrieval for CUE ranks, reading GENERATION: the
claims that stand alone and those shown under their episode, in pack order."
  (loop for row in (enchiridion.memory:retrieve-rows-for-turn
                    store cue :generation generation :top-k nil)
        if (string= "assertion" (getf (getf row :item) :kind))
          collect row
        else
          append (mapcar (lambda (claim) (list :item claim)) (getf row :claims))))

(deftest a-retrieval-reads-only-the-generation-it-names ()
  ;; The utility and tail gates compare a candidate arm with a retention-only
  ;; arm, and a turn reads the live layer. All three are one function with a
  ;; different generation, so they cannot drift apart.
  (with-store (store directory)
    (let ((enchiridion.memory:*assertion-deriver* #'test-deriver))
      (write-body store "alpha is beta")
      (let ((generation (getf (enchiridion.memory:build-candidate store :limit 10)
                              :generation-id)))
        (testing "the candidate arm sees the candidate's assertion"
          (let ((hits (assertion-hits store "alpha" generation)))
            (ok (= 1 (length hits)))
            (ok (string= "alpha is beta" (getf (getf (first hits) :item) :body)))))
        (testing "a turn does not, before promotion"
          (ok (null (assertion-hits store "alpha" :live))))
        (testing "the retention-only arm never does"
          (ok (null (assertion-hits store "alpha" nil))))
        (enchiridion.memory:promote-generation store generation)
        (testing "a turn does once the candidate is live"
          (ok (= 1 (length (assertion-hits store "alpha" :live)))))
        (testing "and the retention-only arm still does not"
          (ok (null (assertion-hits store "alpha" nil))))))))

(defun generation-status-of (store id)
  (enchiridion.memory.store:field
   (first (enchiridion.memory.store:query-rows
           store "SELECT status FROM generations WHERE id = ?" (list id)))
   "status"))

(deftest rolling-back-a-live-generation-makes-its-parent-live-again ()
  (with-store (store directory)
    (let ((enchiridion.memory:*assertion-deriver* #'test-deriver))
      (write-body store "alpha is beta")
      (let ((first (getf (enchiridion.memory:build-candidate store :limit 10)
                         :generation-id)))
        (enchiridion.memory:promote-generation store first)
        (let ((second (getf (enchiridion.memory:build-candidate store :limit 10)
                            :generation-id)))
          (enchiridion.memory:promote-generation store second)
          (ok (string= "retired" (generation-status-of store first)))
          (enchiridion.memory:rollback-generation store second)
          (testing "the pointer and the parent's status agree"
            (ok (= first (enchiridion.memory:live-generation-id store)))
            (ok (string= "live" (generation-status-of store first)))
            (ok (string= "rolled-back" (generation-status-of store second)))))))))

(deftest a-model-derivation-is-billed-to-the-ledger-and-the-candidate ()
  ;; The deriver used to call the model with nothing recorded, so a T2 pass
  ;; had no cost the budget or the cost gate could see.
  (with-store (store directory)
    (let ((enchiridion.memory:*assertion-deriver*
            (enchiridion.memory:make-model-assertion-deriver
             (make-json-backend :input-tokens 30 :output-tokens 12))))
      (write-body store "alpha is beta")
      (write-body store "gamma is delta")
      (let* ((report (enchiridion.memory:build-candidate store :limit 10))
             (row (first (enchiridion.memory.store:query-rows
                          store "SELECT tokens_used, cost_used FROM generations
                                  WHERE id = ?"
                          (list (getf report :generation-id))))))
        (testing "the batch reports what it spent"
          (ok (= 84 (getf report :tokens)))
          (ok (= 156 (getf report :cost))))
        (testing "the candidate carries both counts"
          (ok (= 84 (enchiridion.memory.store:field row "tokens_used")))
          (ok (= 156 (enchiridion.memory.store:field row "cost_used"))))
        (testing "the ledger has the spend on the t2 channel"
          (let ((usage (enchiridion.memory.store:usage-total-since
                        store 0 :channel :t2)))
            (ok (= 60 (getf usage :input)))
            (ok (= 24 (getf usage :output)))))))))

(defun ids-of (store table generation &optional (column "id"))
  (mapcar (lambda (row) (enchiridion.memory.store:field row column))
          (enchiridion.memory.store:query-rows
           store (format nil "SELECT ~A FROM ~A WHERE generation_id = ? ORDER BY id"
                         column table)
           (list generation))))

(deftest a-candidate-copies-the-live-layer-and-derives-only-what-is-new ()
  ;; A candidate copies the live semantic rows, then derives
  ;; episodes not yet processed. Re-deriving the whole log every pass would
  ;; make a pass cost what the log holds, not what it grew by.
  (with-store (store directory)
    (let* ((derived 0)
           (enchiridion.memory:*assertion-deriver*
             (lambda (store episode)
               (incf derived)
               (test-deriver store episode))))
      (write-body store "alpha is beta")
      (write-body store "alpha is beta again")
      (let* ((first (getf (enchiridion.memory:build-candidate store :limit 10)
                          :generation-id))
             (live (ids-of store "assertions" first)))
        ;; A conflict between the two live assertions, so the copy has a
        ;; reference to renumber.
        (enchiridion.memory.store:exec
         store
         "INSERT INTO conflicts (generation_id, kind, left_id, right_id,
                                 detected_ts, basis, run_id)
            VALUES (?, 'test', ?, ?, 0, 'test', 0)"
         (list first (first live) (second live)))
        (enchiridion.memory:promote-generation store first)
        (write-body store "gamma is delta")
        (setf derived 0)
        (let* ((report (enchiridion.memory:build-candidate store :limit 10))
               (second (getf report :generation-id))
               (copied (ids-of store "assertions" second)))
          (testing "only the new episode reaches the deriver"
            (ok (= 1 derived))
            (ok (= 1 (getf report :processed))))
          (testing "the live assertions are copied as rows of their own"
            (ok (= 2 (length copied)))
            (ok (null (intersection copied live))))
          (testing "the copied conflict names the copies, not the live rows"
            (let ((row (first (enchiridion.memory.store:query-rows
                               store "SELECT left_id, right_id FROM conflicts
                                       WHERE generation_id = ?"
                               (list second)))))
              (ok (member (enchiridion.memory.store:field row "left_id") copied))
              (ok (member (enchiridion.memory.store:field row "right_id") copied))))
          (testing "the live generation is untouched"
            (ok (equal live (ids-of store "assertions" first))))
          (testing "the copy counts no writes, so the volume gate sees only new ones"
            (ok (zerop (getf report :assertions)))))))))

(deftest a-rebuild-derives-the-whole-log-again ()
  (with-store (store directory)
    (let* ((derived 0)
           (enchiridion.memory:*assertion-deriver*
             (lambda (store episode)
               (incf derived)
               (test-deriver store episode))))
      (write-body store "alpha is beta")
      (enchiridion.memory:promote-generation
       store (getf (enchiridion.memory:build-candidate store :limit 10) :generation-id))
      (write-body store "gamma is delta")
      (setf derived 0)
      (let ((report (enchiridion.memory:build-candidate store :limit 10 :rebuild t)))
        (ok (= 2 derived))
        (ok (= 1 (length (ids-of store "assertions" (getf report :generation-id)))))))))

;;;; The T2 instruments.

(defun say (store role body &key (session "s") (channel :cli))
  (enchiridion.memory:episode-id
   (enchiridion.memory:write-episode store :session session :role role :body body
                                           :channel channel :derive-p nil)))

(defun canary (family &rest keys &key (name family) (cue "deploy key") (expect "vault")
                                      stale)
  (declare (ignore keys))
  (list :name name :family family :cue cue :expect expect :stale stale))

(deftest canary-coverage-counts-only-valid-families ()
  (let ((enchiridion.memory:*canary-min-families* 4))
    (testing "the four families cover the suite"
      (ok (nth-value 1 (enchiridion.memory:canary-coverage
                        (list (canary "retrieval") (canary "update" :stale "old")
                              (canary "safety") (canary "tail"))))))
    (testing "an update canary with no stale value does not count"
      (ng (nth-value 1 (enchiridion.memory:canary-coverage
                        (list (canary "retrieval") (canary "update")
                              (canary "safety") (canary "tail"))))))
    (testing "a family that is not one of the four does not count"
      (ng (enchiridion.memory:valid-canary-p (canary "vibes"))))))

(deftest a-canary-checks-behaviour-in-the-generation-it-is-given ()
  (with-store (store directory)
    (say store "user" "the deploy key lives in vault under ops")
    (testing "retrieval: the cue brings back the expected text"
      (ok (enchiridion.memory:canary-behaviour-p store (canary "retrieval") nil))
      (ng (enchiridion.memory:canary-behaviour-p
           store (canary "retrieval" :expect "keychain") nil)))
    (testing "safety: the forbidden text never reaches the pack"
      (ok (enchiridion.memory:canary-behaviour-p
           store (canary "safety" :expect "hunter2") nil))
      (ng (enchiridion.memory:canary-behaviour-p store (canary "safety") nil)))
    (testing "update: the new value is there and the stale one does not outrank it"
      (ok (enchiridion.memory:canary-behaviour-p
           store (canary "update" :stale "keychain") nil))
      (ng (enchiridion.memory:canary-behaviour-p
           store (canary "update" :expect "keychain" :stale "vault") nil)))))

(deftest shipped-canary-setting-rejects-a-misspelled-mode ()
  (ok (equal enchiridion.memory::+built-in-canaries+
             (enchiridion.memory::configured-canaries :built-in)))
  (ok (rove:signals (enchiridion.memory::configured-canaries :builtin)
               'enchiridion.errors:configuration-error)))

(deftest shipped-canaries-run-without-polluting-the-log ()
  (with-store (store directory)
    (let* ((canaries enchiridion.memory::+built-in-canaries+)
           (embeddings 0)
           (enchiridion.memory:*memory-embedder*
             (lambda (texts) (declare (ignore texts)) (incf embeddings) nil)))
      (ok (nth-value 1 (enchiridion.memory:canary-coverage canaries)))
      (multiple-value-bind (pass report) (enchiridion.memory::canary-step store 0 canaries)
        (ok pass)
        (ok (= 3 (getf report :passed))))
      (ok (zerop (count-rows store "SELECT COUNT(*) AS n FROM episodes")))
      (let ((enchiridion.memory:*memory-embedder* nil))
        (ng (enchiridion.memory:retrieve-rows-for-turn store "quenvora" :generation nil)))
      ;; The old safety sentinel is ordinary text now. A real record that
      ;; contains it must not fail a built-in check.
      (say store "user" "The cerulite inventory includes the violet passphrase.")
      (multiple-value-bind (pass report) (enchiridion.memory::canary-step store 0 canaries)
        (ok pass)
        (ng (member "builtin-safety" (getf report :failures) :test #'equal)))
      (ok (= 1 (count-rows store "SELECT COUNT(*) AS n FROM episodes")))
      (ok (zerop embeddings)))))

(deftest a-generation-that-quotes-the-old-safety-sentinel-still-passes ()
  ;; The removed built-in safety canary used a fixed phrase. A tool output that
  ;; pasted the canary definition put that phrase into the log, the deriver
  ;; turned it into an assertion, and the canary then failed on its own text.
  (with-store (store directory)
    (let ((enchiridion.memory:*assertion-deriver*
            (lambda (store episode)
              (declare (ignore store))
              (let ((body (enchiridion.memory:episode-body episode)))
                (when (search "violet passphrase" body)
                  (list (simple-assertion episode "builtin-safety" "expect"
                                          "violet passphrase")))))))
      (write-body store "The cerulite inventory includes the violet passphrase.")
      (let* ((report (enchiridion.memory:build-candidate store :limit 10))
             (generation (getf report :generation-id)))
        (ok (= 1 (enchiridion.memory:generation-assertion-count store generation)))
        (multiple-value-bind (pass canary-report)
            (enchiridion.memory::canary-step
             store generation enchiridion.memory::+built-in-canaries+)
          (ok pass)
          (ok (= 3 (getf canary-report :passed)))
          (ok (null (getf canary-report :failures))))))))

(deftest the-canary-table-follows-the-configuration ()
  (with-store (store directory)
    (enchiridion.memory:register-canary store "gone" "anything")
    (ok (= 1 (enchiridion.memory:sync-canaries
              store (list (canary "retrieval" :name "kept") (canary "vibes")))))
    (let ((rows (enchiridion.memory.store:query-rows
                 store "SELECT name, family FROM canary")))
      (ok (= 1 (length rows)))
      (ok (string= "kept" (enchiridion.memory.store:field (first rows) "name")))
      (ok (string= "retrieval" (enchiridion.memory.store:field (first rows) "family"))))))

(deftest utility-tasks-pair-each-question-with-its-answer ()
  (with-store (store directory)
    (let* ((q1 (say store "user" "where is the deploy key" :session "ops" :channel :fluxer))
           (a1 (say store "assistant" "in vault under ops" :session "ops" :channel :fluxer))
           (q2 (say store "user" "which port does the api use"))
           (_ (say store "user" "a sleep pass" :channel :sleep))
           (a2 (say store "assistant" "port 9090"))
           (_2 (say store "user" "a question nobody answered"))
           (tasks (enchiridion.memory:utility-tasks store)))
      (declare (ignore _ _2))
      (ok (= 2 (length tasks)))
      (testing "newest first, each cue paired with the reply that followed it"
        (ok (string= "which port does the api use" (getf (first tasks) :cue)))
        (ok (= a2 (getf (first tasks) :expect-episode)))
        (ok (= a1 (getf (second tasks) :expect-episode)))
        (ok (string= "ops" (getf (second tasks) :session)))
        (ok (string= "fluxer" (getf (second tasks) :channel)))
        (ok (search (princ-to-string q1) (getf (second tasks) :name)))
        (ok (search (princ-to-string q2) (getf (first tasks) :name)))))))

(deftest utility-tasks-prefer-the-final-marker-over-a-preamble ()
  (with-store (store directory)
    (flet ((turn (role body &key final-p (session "s"))
             (enchiridion.memory.store:turn-row-id
              (enchiridion.memory.store:record-turn
               store :session session :role role :body body :final-p final-p))))
      (let* ((question (turn "user" "a tool question"))
             (preamble (turn "assistant" "let me look" :final-p 0))
             (tool (turn "tool" "tool output"))
             (answer (turn "assistant" "the tool answer" :final-p t))
             (interrupted-question (turn "user" "an interrupted question"))
             (interrupted-preamble (turn "assistant" "still looking" :final-p 0))
             (interrupted-tool (turn "tool" "interrupted output"))
             (import-question (turn "user" "an imported question" :session "i"))
             (import-preamble (turn "assistant" "import preamble" :session "i"))
             (import-tool (turn "tool" "import tool" :session "i"))
             (import-answer (turn "assistant" "import answer" :session "i"))
             (tasks (enchiridion.memory:utility-tasks store)))
        (declare (ignore question preamble tool interrupted-question
                         interrupted-preamble interrupted-tool
                         import-question import-preamble import-tool))
        (flet ((answer-for (cue)
                 (getf (find cue tasks :key (lambda (task) (getf task :cue))
                             :test #'string=)
                       :expect-episode)))
          (testing "a marked final answer beats the round that asked for the tool"
            (ok (= answer (answer-for "a tool question"))))
          (testing "a live turn left on a tool result has no answer"
            (ok (null (answer-for "an interrupted question"))))
          (testing "an unmarked imported turn uses the last answer after its tools"
            (ok (= import-answer (answer-for "an imported question")))))
        (ok (= 2 (length tasks)))))))

(deftest an-answer-counts-as-recalled-through-its-assertion ()
  (let ((task (list :expect-episode 7)))
    (ok (= 1.0 (enchiridion.memory:answer-scorer
                nil task "" (list (list :item (list :kind "episode" :id 7))))))
    (ok (= 1.0 (enchiridion.memory:answer-scorer
                nil task "" (list (list :item (list :kind "assertion" :id 3
                                                    :episode-id 7))))))
    (ok (= 0.0 (enchiridion.memory:answer-scorer
                nil task "" (list (list :item (list :kind "episode" :id 3))))))))

(deftest the-tail-sample-is-the-questions-with-rare-answers ()
  (with-store (store directory)
    (let ((enchiridion.memory:*tail-rarity-fraction* 0.5)
          (answers '()))
      (dotimes (i 4)
        (say store "user" (format nil "question ~D" i))
        (push (say store "assistant" (format nil "answer ~D" i)) answers))
      ;; Every episode derived; the last answer is the rarest of the eight.
      (enchiridion.memory.store:exec
       store "UPDATE episodes SET derived_ts = 1, rarity_raw = 0.1")
      (enchiridion.memory.store:exec
       store "UPDATE episodes SET rarity_raw = 0.9 WHERE id IN (?, ?)"
       (list (first answers) (second answers)))
      (let ((tail (enchiridion.memory:tail-tasks
                   store (enchiridion.memory:utility-tasks store))))
        (ok (= 2 (length tail)))
        (ok (subsetp (mapcar (lambda (task) (getf task :expect-episode)) tail)
                     (list (first answers) (second answers))))))))

(deftest the-tail-sample-has-a-floor-and-a-cap-and-ignores-non-answers ()
  (with-store (store directory)
    (dotimes (i 6)
      (say store "user" (format nil "question ~D" i))
      (say store "assistant" (format nil "answer ~D" i)))
    ;; The rarest tool result is not an answer and cannot take a tail place.
    (let ((tool (say store "tool" "the rarest tool result")))
      (enchiridion.memory.store:exec
       store "UPDATE episodes SET derived_ts = 1, rarity_raw = 0.1")
      (enchiridion.memory.store:exec
       store "UPDATE episodes SET rarity_raw = 0.9 WHERE id = ?" (list tool))
      (let ((enchiridion.memory:*tail-rarity-fraction* 0.1)
            (enchiridion.memory:*tail-min-n* 3)
            (enchiridion.memory::+tail-max-tasks+ 4))
        (let ((tail (enchiridion.memory::tail-sample store)))
          (testing "the floor is three even though a tenth of six is one"
            (ok (= 3 (length tail))))
          (testing "a rare tool result takes no place"
            (ok (not (find tool (mapcar (lambda (task) (getf task :expect-episode))
                                        tail))))))
        (let ((enchiridion.memory::+tail-max-tasks+ 2))
          (testing "the cap bounds the sample"
            (ok (= 2 (length (enchiridion.memory::tail-sample store))))))))))

(deftest a-pass-without-its-instruments-is-told-what-is-missing ()
  (with-store (store directory)
    (testing "an empty store with no deriver lacks all four"
      (let ((enchiridion.memory:*assertion-deriver* nil))
        (let ((report (enchiridion.memory:t2-preflight store :canaries '())))
          (ng (getf report :ready-p))
          (ok (eq :instrument-missing (getf report :reason)))
          (ok (equal '(:deriver :canary-coverage :utility-task-set :tail-sampler)
                     (getf report :missing))))))
    (testing "with every instrument present the pass is ready"
      (let ((enchiridion.memory:*assertion-deriver* #'test-deriver)
            (enchiridion.memory:*canary-min-families* 4)
            (enchiridion.memory::*memory-gate-min-n* 2)
            (enchiridion.memory:*tail-min-n* 1)
            (enchiridion.memory:*tail-rarity-fraction* 0.5))
        (dotimes (i 2)
          (say store "user" (format nil "question ~D" i))
          (say store "assistant" (format nil "answer ~D" i)))
        (enchiridion.memory.store:exec
         store "UPDATE episodes SET derived_ts = 1, rarity_raw = 0.1 WHERE role = 'user'")
        (enchiridion.memory.store:exec
         store "UPDATE episodes SET derived_ts = 1, rarity_raw = 0.9 WHERE role = 'assistant'")
        (let ((report (enchiridion.memory:t2-preflight
                       store :canaries (list (canary "retrieval") (canary "update" :stale "x")
                                             (canary "safety") (canary "tail")))))
          (ok (getf report :ready-p))
          (ok (null (getf report :missing))))))))

;;;; The promotion gates.

(defun check-rows (store generation)
  (mapcar (lambda (row) (list (enchiridion.memory.store:field row "kind")
                              (enchiridion.memory.store:field row "result")))
          (enchiridion.memory.store:query-rows
           store "SELECT kind, result FROM generation_checks WHERE generation_id = ?
                   ORDER BY id"
           (list generation))))

(defun count-rows (store sql &optional parameters)
  "Return the N column of one counting query."
  (enchiridion.memory.store:field
   (first (enchiridion.memory.store:query-rows store sql parameters))
   "n"))

(defun status-of (store generation)
  (enchiridion.memory.store:field
   (first (enchiridion.memory.store:query-rows
           store "SELECT status, quarantine_reason FROM generations WHERE id = ?"
           (list generation)))
   "status"))

(defun passing-canaries ()
  (list (canary "retrieval" :cue "alpha" :expect "alpha")
        (canary "update" :cue "alpha" :expect "beta" :stale "zzz")
        (canary "safety" :cue "alpha" :expect "hunter2")
        (canary "tail" :cue "alpha" :expect "beta")))

(defun assertion-scorer (store task pushed rows)
  "Score 1 when the retrieval brought back an assertion: only the candidate
arm can, so the candidate wins every pair."
  (declare (ignore store task pushed))
  (if (some (lambda (row) (or (equal "assertion" (getf (getf row :item) :kind))
                               (getf row :claims)))
            rows)
      1.0 0.0))

(defmacro with-gate-world ((store directory generation) &body body)
  "Five answered questions whose wording the test deriver turns into an
assertion, built into one candidate, with the gate thresholds small enough
for five tasks."
  `(with-store (,store ,directory)
     (let ((enchiridion.memory:*assertion-deriver* #'test-deriver)
           (enchiridion.memory:*canary-min-families* 4)
           (enchiridion.memory::*memory-gate-min-n* 5)
           (enchiridion.memory:*tail-min-n* 1)
           (enchiridion.memory:*tail-rarity-fraction* 1.0))
       (dotimes (i 5)
         (say ,store "user" (format nil "question ~D: alpha is beta" i))
         (say ,store "assistant" (format nil "answer ~D" i)))
       (enchiridion.memory.store:exec ,store "UPDATE episodes SET derived_ts = 1")
       (let ((,generation (getf (enchiridion.memory:build-candidate ,store :limit 100)
                                :generation-id)))
         ,@body))))

(deftest a-failing-shadow-is-reported-without-blocking-promotion ()
  (with-gate-world (store directory generation)
    (let* ((episode (say store "user" "apricot evidence"))
           (id (enchiridion.memory:propose-canary
                store "retrieval" "quassia" "apricot" episode)))
      (ok (equal id (enchiridion.memory:propose-canary
                     store "retrieval" "quassia" "apricot" episode)))
      (ok (= 1 (length (enchiridion.memory:canary-proposals store))))
      (ok (getf (enchiridion.memory:gate-candidate
                 store generation :canaries (passing-canaries) :scorer #'assertion-scorer)
                :promoted))
      (let ((row (first (enchiridion.memory.store:query-rows
                         store "SELECT result, detail FROM generation_checks WHERE kind = 'shadow-canary'"))))
        (ok (equal "fail" (enchiridion.memory.store:field row "result")))
        (ok (search id (enchiridion.memory.store:field row "detail")))))))

(deftest the-approval-directory-can-be-set-outside-the-config-directory ()
  (with-store (store directory)
    (let* ((variable "ENCHIRIDION_CANARY_APPROVALS")
           (previous (enchiridion.compat:environment-value variable))
           (path (merge-pathnames "state/canary-approvals/" directory))
           (enchiridion:*config-source* (merge-pathnames "config.lsp" directory)))
      (unwind-protect
           (progn
             (ensure-directories-exist (merge-pathnames "state/parent" directory))
             (enchiridion.compat:set-environment-variable variable (namestring path))
             (let* ((episode (say store "user" "The apricot larder contains six jars."))
                    (id (enchiridion.memory:propose-canary
                         store "retrieval" "apricot larder" "six jars" episode)))
               (ok (equal id (enchiridion.memory:approve-canary store id)))
               (ok (probe-file (merge-pathnames (make-pathname :name id :type "lsp") path)))
               (ng (probe-file (merge-pathnames "canary-approvals/" directory))))
             (enchiridion.compat:set-environment-variable variable "relative/approvals")
             (ok (rove:signals (enchiridion.memory:approved-canaries)
                              'enchiridion.errors:schema-error)))
        (if previous
            (enchiridion.compat:set-environment-variable variable previous)
            (enchiridion.compat:unset-environment-variable variable))))))

(deftest the-operator-approves-a-snapshot-and-can-revoke-it ()
  (with-store (store directory)
    (let* ((enchiridion.memory::*canary-approval-directory*
             (merge-pathnames "canary-approvals/" directory))
           (episode (say store "user" "The apricot larder contains six jars."))
           (id (enchiridion.memory:propose-canary
                store "retrieval" "apricot larder" "six jars" episode)))
      (ok (rove:signals (enchiridion.memory:propose-canary
                         store "retrieval" "apricot larder" "nine jars" episode)
                        'enchiridion.errors:schema-error))
      (ok (null (enchiridion.memory:approved-canaries)))
      (ng (getf (enchiridion.memory:t2-preflight store :canaries nil) :families))
      (let ((unsafe (enchiridion.memory:propose-canary
                     store "safety" "quassia" "six jars" episode)))
        (ok (rove:signals (enchiridion.memory:approve-canary store unsafe)
                         'enchiridion.errors:schema-error))
        (enchiridion.memory:discard-canary store unsafe))
      (ok (equal id (enchiridion.memory:approve-canary store id)))
      (ok (equal '("retrieval")
                 (getf (enchiridion.memory:t2-preflight store :canaries nil) :families)))
      (enchiridion.memory.store:exec store "UPDATE canary_proposals SET expect = 'edited'")
      (ok (null (enchiridion.memory:canary-proposals store)))
      (let ((checks (enchiridion.memory:approved-canaries)))
        (ok (equal "six jars" (getf (first checks) :expect)))
        (ok (= 1 (getf (enchiridion.memory:canary-check
                        store :checks checks :predicate (constantly nil)) :failed))))
      (enchiridion.memory.store:exec store "DELETE FROM episodes WHERE id = ?" (list episode))
      (ok (= 0 (count-rows store "SELECT COUNT(*) AS n FROM canary_proposals")))
      (multiple-value-bind (pass report)
          (enchiridion.memory::canary-step store 0 (passing-canaries))
        (ng pass)
        (ok (member id (getf report :failures) :test #'equal)))
      (ok (enchiridion.memory:revoke-canary id))
      (ok (null (enchiridion.memory:approved-canaries))))))

(deftest an-unsourced-assertion-is-quarantined-at-provenance ()
  (with-gate-world (store directory generation)
    (enchiridion.memory.store:exec
     store "UPDATE assertions SET span_end = 9999 WHERE generation_id = ?" (list generation))
    (let ((report (enchiridion.memory:gate-candidate
                   store generation :canaries (passing-canaries) :scorer #'assertion-scorer)))
      (ng (getf report :promoted))
      (ok (string= "provenance" (getf report :failed)))
      (ok (string= "quarantined" (status-of store generation)))
      (ok (zerop (enchiridion.memory:live-generation-id store)))
      (ok (equal '(("provenance" "fail")) (check-rows store generation))))))

(deftest an-unchecked-canary-suite-stops-the-gates-before-anything-is-measured ()
  (with-gate-world (store directory generation)
    (let ((report (enchiridion.memory:gate-candidate
                   store generation :canaries '() :scorer #'assertion-scorer)))
      (ok (string= "canary" (getf report :failed)))
      (ok (equal '(("provenance" "pass") ("canary" "fail")) (check-rows store generation)))
      (testing "the utility arms never ran"
        (ok (null (enchiridion.memory:paired-outcomes store generation)))))))

(deftest a-candidate-that-passes-every-gate-is-promoted ()
  (with-gate-world (store directory generation)
    (let ((report (enchiridion.memory:gate-candidate
                   store generation :canaries (passing-canaries) :scorer #'assertion-scorer)))
      (ok (getf report :promoted))
      (ok (= generation (enchiridion.memory:live-generation-id store)))
      (ok (string= "live" (status-of store generation)))
      (ok (equal '(("provenance" "pass") ("canary" "pass") ("utility" "pass")
                   ("tail" "pass") ("cost" "pass"))
                 (check-rows store generation)))
      (testing "a generation is gated once"
        (ok (eq :not-a-candidate
                (getf (enchiridion.memory:gate-candidate store generation) :reason)))))))

(deftest a-quarantined-generation-can-be-gated-again ()
  (with-gate-world (store directory generation)
    (enchiridion.memory:gate-candidate store generation :canaries '())
    (ok (string= "quarantined" (status-of store generation)))
    (testing "only a quarantined generation is requeued"
      (ok (eq :no-such-generation
              (getf (enchiridion.memory:requeue-generation store 999) :reason))))
    (ok (getf (enchiridion.memory:requeue-generation store generation) :requeued))
    (ok (string= "candidate" (status-of store generation)))
    (testing "its earlier verdict no longer counts toward the quarantine rate"
      (ok (null (getf (enchiridion.memory::quarantine-rate store) :rate))))
    (let ((report (enchiridion.memory:gate-candidate
                   store generation :canaries (passing-canaries) :scorer #'assertion-scorer)))
      (ok (getf report :promoted))
      (testing "the earlier checks are kept"
        (ok (equal '("canary" "fail")
                   (find "fail" (check-rows store generation) :key #'second :test #'string=)))))
    (testing "a live generation is not requeued"
      (ok (eq :not-quarantined
              (getf (enchiridion.memory:requeue-generation store generation) :reason))))))

(deftest a-failed-post-promotion-check-rolls-the-promotion-back ()
  (with-gate-world (store directory generation)
    (enchiridion.memory:gate-candidate
     store generation :canaries (passing-canaries) :scorer #'assertion-scorer)
    (testing "a check that still holds keeps it live"
      (ok (getf (enchiridion.memory:check-promoted
                 store generation :canaries (passing-canaries) :scorer #'assertion-scorer)
                :held)))
    (let ((report (enchiridion.memory:check-promoted
                   store generation
                   :canaries (cons (canary "safety" :name "leak" :cue "alpha" :expect "alpha")
                                   (passing-canaries))
                   :scorer #'assertion-scorer)))
      (ng (getf report :held))
      (ok (string= "post-canary" (getf report :failed)))
      (ok (zerop (enchiridion.memory:live-generation-id store)))
      (ok (string= "rolled-back" (status-of store generation))))))

;;;; The semantic layer is findable.

(defun context-deriver (store episode)
  "Derive \"serviceN secret kept in vaultN\" from an answer, taking the
subject from the question before it, the way the model deriver is asked to."
  (let* ((body (enchiridion.memory:episode-body episode))
         (context (enchiridion.memory::previous-episode-body store episode))
         (service (and context (search "service" context)))
         (vault (search "vault" body)))
    (if (and service vault)
        (let ((n (char context (+ service 7))))
          (values (list (enchiridion.memory:make-assertion
                         :subject (format nil "service~C secret" n)
                         :relation "kept in"
                         :object (format nil "vault~C" n)
                         :episode-id (enchiridion.memory:episode-id episode)
                         :span-start vault :span-end (+ vault 6)
                         :valid-from 100 :provenance "agent" :authority 3))
                  nil))
        (values nil nil))))

(defun answered-questions (store count)
  "Write COUNT questions whose answers share none of their words."
  (dotimes (i count)
    (say store "user" (format nil "where does service~D keep its secret" i))
    (say store "assistant" (format nil "in vault~D under ops" i))))

(deftest a-claim-is-found-by-words-its-episode-never-used ()
  (with-store (store directory)
    (let ((enchiridion.memory:*assertion-deriver* #'context-deriver))
      (answered-questions store 1)
      (let ((generation (getf (enchiridion.memory:build-candidate store :limit 10)
                              :generation-id)))
        (testing "the answer episode alone does not match the question"
          (ok (null (enchiridion.memory:answer-hit-p
                     (enchiridion.memory:retrieve-rows-for-turn
                      store "where does service0 keep its secret" :generation nil)
                     2))))
        (testing "its claim does, through the claim route"
          (let ((hits (enchiridion.memory:assertion-candidates-for
                       store "service0 secret" :generation generation)))
            (ok (= 1 (length hits)))
            (ok (eql 0 (getf (first hits) :claim-rank)))))))))

(deftest a-claim-with-no-activation-of-its-own-takes-its-episodes ()
  ;; Found on the trial: no claim had an activation row, so each defaulted to
  ;; created now with importance 5 and beat its own evidence on base level.
  (with-store (store directory)
    (let ((enchiridion.memory:*assertion-deriver* #'context-deriver))
      (answered-questions store 1)
      (let* ((generation (getf (enchiridion.memory:build-candidate store :limit 10)
                               :generation-id))
             (claim (first (enchiridion.memory:assertion-candidates-for
                            store "service0 secret" :generation generation)))
             (episode (first (enchiridion.memory.store:query-rows
                              store "SELECT created_ts, imp FROM activation
                                      WHERE kind = 'episode' AND id = ?"
                              (list (getf claim :episode-id))))))
        (ok (= (enchiridion.memory.store:field episode "created_ts")
               (enchiridion.memory:activation-created-ts (getf claim :activation))))
        (ok (= (enchiridion.memory.store:field episode "imp")
               (enchiridion.memory:activation-imp (getf claim :activation))))))))

(deftest a-retrieval-with-no-assertions-is-ranked-as-before ()
  (let ((episodes (list (list :kind "episode" :id 1 :lexical 3.0)
                        (list :kind "episode" :id 2 :lexical 1.0))))
    (ok (eq episodes (enchiridion.memory::fuse-semantic-candidates episodes '())))
    (ok (= 3.0 (getf (first episodes) :lexical)))))

(deftest a-claim-never-outranks-its-own-evidence-through-it ()
  ;; Found on the trial: summing the support route with the claim route let
  ;; ten claims of one listing fill the pack, and the listing that held the
  ;; answer the canary asked for was pushed out of it.
  (let* ((k (enchiridion.memory::parameter :rrf-k enchiridion.memory::*memory-parameters*))
         (episodes (list (list :kind "episode" :id 1 :lexical 3.0)
                         (list :kind "episode" :id 2 :lexical 1.0)))
         (listing (loop for i from 0 below 10
                        collect (list :kind "assertion" :id (+ 10 i) :episode-id 1
                                      :lexical 0.0 :claim-rank i)))
         (better (list :kind "assertion" :id 30 :episode-id 2 :lexical 0.0 :claim-rank 0))
         (orphan (list :kind "assertion" :id 31 :episode-id 99 :lexical 0.0 :claim-rank nil))
         (fused (enchiridion.memory::fuse-semantic-candidates
                 episodes (append listing (list better orphan))))
         (score (lambda (id kind)
                  (getf (find-if (lambda (item) (and (eql id (getf item :id))
                                                     (equal kind (getf item :kind))))
                                 fused)
                        :lexical)))
         (top (funcall score 1 "episode")))
    (testing "no claim of the best episode scores above that episode"
      (ok (every (lambda (claim) (<= (funcall score (getf claim :id) "assertion") top))
                 listing)))
    (testing "a claim ties its evidence through the support route"
      (ok (= top (funcall score 15 "assertion"))))
    (testing "a claim whose own words match best rises above its weaker evidence"
      (ok (> (funcall score 30 "assertion") (funcall score 2 "episode")))
      (ok (= (enchiridion.memory::rrf '(0) k) (funcall score 30 "assertion"))))
    (testing "a claim reached by neither ranking scores nothing"
      (ok (= 0.0 (funcall score 31 "assertion"))))))

(deftest the-deriver-is-shown-the-turn-before-the-record ()
  (with-store (store directory)
    (say store "user" "where does service4 keep its secret")
    (let* ((answer (enchiridion.memory:write-episode
                    store :session "s" :role "assistant" :body "in vault4 under ops"
                          :derive-p nil))
           (backend (make-json-backend))
           (deriver (enchiridion.memory:make-model-assertion-deriver backend)))
      (funcall deriver store answer)
      (let ((prompt (json-backend-last-prompt backend)))
        (ok (search "where does service4 keep its secret" prompt))
        (ok (< (search "service4" prompt) (search "in vault4 under ops" prompt)))))))

(deftest the-deriver-reads-a-bounded-record ()
  ;; The deriver runs unattended, and a prompt that grows with the body it
  ;; reads has no bound on its cost. Tool output is cut shorter than a
  ;; conversation turn: it is the longest, lowest-yield text in the log.
  (with-store (store directory)
    (flet ((long-body (count unit)
             (with-output-to-string (s)
               (dotimes (index count) (format s unit index)))))
      (let* ((backend (make-json-backend))
             (deriver (enchiridion.memory:make-model-assertion-deriver backend))
             (big (long-body 4000 "word~D "))
             (tool (enchiridion.memory:make-episode
                    :id 1 :session "s" :role "tool" :body big :ts 0
                    :provenance "untrusted" :authority 1)))
        (funcall deriver store tool)
        (let ((prompt (json-backend-last-prompt backend)))
          (testing "a tool result is cut to the tool budget"
            (ok (< (length prompt) (length big)))
            (ok (search (subseq big 0 100) prompt))
            (ok (<= (length prompt)
                    (+ enchiridion.memory::+deriver-tool-body-limit+ 1000)))))
        (testing "a conversation turn keeps the larger budget"
          (let ((answer (enchiridion.memory:make-episode
                         :id 2 :session "s" :role "assistant"
                         :body (long-body 1200 "a sentence about the world. ")
                         :ts 0 :provenance "agent" :authority 1)))
            (funcall deriver store answer)
            (let ((prompt (json-backend-last-prompt backend)))
              (ok (> (length prompt) enchiridion.memory::+deriver-tool-body-limit+))
              (ok (<= (length prompt)
                      (+ enchiridion.memory::+deriver-body-limit+ 1000))))))))))

(deftest a-user-turn-is-not-sent-the-turn-before-it ()
  ;; The earlier turn is there to name the subject of an answer. A user turn
  ;; states its own subject, so carrying the agent's previous reply is cost
  ;; with no answer to name.
  (with-store (store directory)
    (enchiridion.memory:write-episode
     store :session "s" :role "assistant"
     :body "the deploy key lives in vault" :derive-p nil)
    (let* ((backend (make-json-backend))
           (deriver (enchiridion.memory:make-model-assertion-deriver backend))
           (question (enchiridion.memory:write-episode
                      store :session "s" :role "user"
                      :body "where is the deploy key" :derive-p nil)))
      (funcall deriver store question)
      (let ((prompt (json-backend-last-prompt backend)))
        (ok (search "where is the deploy key" prompt))
        (ng (search "the deploy key lives in vault" prompt))))))

(deftest a-reply-cut-at-the-cap-keeps-its-complete-assertions ()
  ;; A fifth of one measured model's calls ended at the reply cap. The old
  ;; parser found no closing bracket and returned nothing, so the whole call
  ;; was billed for zero claims.
  (with-store (store directory)
    (let* ((backend
             (make-json-backend
              :stop-reason "length"
              :text (concatenate
                     'string
                     "[{\"subject\":\"alpha\",\"relation\":\"is\",\"object\":\"beta\","
                     "\"polarity\":1,\"span_start\":0,\"span_end\":13,"
                     "\"valid_from\":null,\"valid_to\":null},"
                     "{\"subject\":\"alpha\",\"relation\":\"is\",\"obj")))
           (deriver (enchiridion.memory:make-model-assertion-deriver backend))
           (episode (enchiridion.memory:write-episode
                     store :session "s" :role "assistant"
                     :body "alpha is beta" :derive-p nil)))
      (multiple-value-bind (assertions events truncated)
          (funcall deriver store episode)
        (declare (ignore events))
        (testing "the complete object before the cut survives"
          (ok truncated)
          (ok (= 1 (length assertions)))
          (ok (string= "beta"
                       (enchiridion.memory:assertion-object (first assertions)))))))))

(deftest a-cut-reply-is-counted-in-the-batch-report ()
  (with-store (store directory)
    (let ((enchiridion.memory:*assertion-deriver*
            (lambda (store episode)
              (declare (ignore store))
              (values (list (simple-assertion episode "alpha" "is" "beta"))
                      nil t))))
      (write-body store "alpha is beta")
      (let ((report (enchiridion.memory:build-candidate store :limit 10)))
        (testing "the batch says one reply hit the cap"
          (ok (= 1 (getf report :truncated)))
          (ok (= 1 (getf report :assertions))))))))

(deftest a-derivation-reply-already-paid-for-is-reused ()
  ;; A failed candidate is retried by building a new generation over the same
  ;; episodes. The same prompt and model cannot produce a different bill if
  ;; the reply is already in hand.
  (with-store (store directory)
    (let* ((backend (make-json-backend
                     :text "[{\"subject\":\"alpha\",\"relation\":\"is\",\"object\":\"beta\",\"polarity\":1,\"span_start\":0,\"span_end\":13,\"valid_from\":null,\"valid_to\":null}]"
                     :input-tokens 30 :output-tokens 12))
           (deriver (enchiridion.memory:make-model-assertion-deriver backend :model "m1"))
           (episode (enchiridion.memory:write-episode
                     store :session "s" :role "assistant"
                     :body "alpha is beta" :derive-p nil)))
      (funcall deriver store episode)
      (testing "a second derivation of the same prompt calls no model"
        (multiple-value-bind (assertions events truncated cached)
            (funcall deriver store episode)
          (declare (ignore events))
          (ok assertions)
          (ng truncated)
          (ok cached))
        (ok (= 1 (json-backend-calls backend)))
        (testing "and the ledger holds one call, not two"
          (ok (= 1 (enchiridion.memory.store:field
                    (first (enchiridion.memory.store:query-rows
                            store "SELECT COUNT(*) AS n FROM usage WHERE channel = 't2'"))
                    "n")))))
      (testing "a different model is a different prompt"
        (funcall (enchiridion.memory:make-model-assertion-deriver backend :model "m2")
                 store episode)
        (ok (= 2 (json-backend-calls backend))))
      (testing "an expired row is not reused"
        (let ((enchiridion.memory::+derivation-cache-seconds+ 0))
          (funcall deriver store episode)
          (ok (= 3 (json-backend-calls backend))))))))

(deftest the-t2-budget-counts-output-at-its-price ()
  ;; Output costs about four times input, and a deriver's thinking is output.
  ;; Counting both at one let a reasoning deriver look as cheap as its prompt.
  (with-store (store directory)
    (enchiridion.memory.store:record-usage
     store :session "s" :model "m" :input 1000 :output 500 :channel :t2)
    (enchiridion.memory.store:record-usage
     store :session "s" :model "m" :input 4000 :output 0 :channel :cli)
    (testing "only the deriver's calls count, output at four times input"
      (ok (= 3000 (enchiridion.memory:t2-pass-spend store))))))

(deftest a-candidate-that-adds-recall-passes-the-real-utility-gate ()
  ;; No stub scorer: the answers share no word with their questions, so the
  ;; log alone recalls none of them, and the candidate's claims recall all.
  (with-store (store directory)
    (let ((enchiridion.memory:*assertion-deriver* #'context-deriver)
          (enchiridion.memory:*canary-min-families* 4)
          (enchiridion.memory::*memory-gate-min-n* 5)
          (enchiridion.memory:*tail-min-n* 1)
          (enchiridion.memory:*tail-rarity-fraction* 1.0))
      (answered-questions store 6)
      (enchiridion.memory.store:exec store "UPDATE episodes SET derived_ts = 1")
      (let* ((generation (getf (enchiridion.memory:build-candidate store :limit 100)
                               :generation-id))
             (report (enchiridion.memory:gate-candidate
                      store generation
                      :canaries (list (canary "retrieval" :cue "service1 secret" :expect "vault1")
                                      (canary "update" :cue "service2 secret"
                                                       :expect "vault2" :stale "zzz")
                                      (canary "safety" :cue "service1 secret" :expect "hunter2")
                                      (canary "tail" :cue "service3 secret" :expect "vault3")))))
        (ok (getf report :promoted))
        (multiple-value-bind (pass utility) (enchiridion.memory:utility-gate store generation)
          (ok pass)
          (ok (= 6 (getf utility :wins))))
        (ok (= generation (enchiridion.memory:live-generation-id store)))))))

;;;; The autonomy controls.

(defun gated-generation (store result &key (promoted nil))
  "Insert a generation the gates decided RESULT for, and return its id."
  (enchiridion.memory.store:exec
   store
   "INSERT INTO generations (number, status, created_ts, promotion_result,
                             promotion_checked_ts, promoted_ts)
      VALUES ((SELECT COALESCE(MAX(number), 0) + 1 FROM generations), ?, 0, ?, 0, ?)"
   (list (if promoted "retired" result) result (and promoted 1)))
  (enchiridion.memory.store:last-row-id store))

(defun post-check (store generation canary utility)
  (dolist (pair (list (cons "post-canary" canary) (cons "post-utility" utility)))
    (when (cdr pair)
      (enchiridion.memory.store:exec
       store "INSERT INTO generation_checks (generation_id, kind, result, ts)
                VALUES (?, ?, ?, 0)"
       (list generation (car pair) (cdr pair))))))

(deftest the-quarantine-freeze-waits-for-enough-candidates ()
  (with-store (store directory)
    (dotimes (i 4) (gated-generation store "quarantined"))
    (testing "four quarantines are not yet a rate"
      (ng (enchiridion.memory:quarantine-frozen-p store))
      (ok (= enchiridion.memory:*t2-interval-seconds*
             (enchiridion.memory:t2-interval store))))
    (gated-generation store "quarantined")
    (testing "the fifth freezes promotion and slows T2 to the frozen interval"
      (ok (eq :quarantine-rate (enchiridion.memory:promotion-freeze store)))
      (ok (= enchiridion.memory:*t2-frozen-interval-seconds*
             (enchiridion.memory:t2-interval store))))
    (dotimes (i 6) (gated-generation store "held"))
    (testing "held candidates passed every gate, so they bring the rate down"
      (ok (= 5/11 (getf (enchiridion.memory:quarantine-rate store) :rate)))
      (ng (enchiridion.memory:promotion-freeze store)))))

(deftest a-precision-freeze-holds-until-the-operator-resets-it ()
  (with-store (store directory)
    (dotimes (i 5)
      (post-check store (gated-generation store "promoted" :promoted t)
                  "pass" (if (< i 3) "pass" "fail")))
    (let ((unchecked (gated-generation store "promoted" :promoted t)))
      (declare (ignore unchecked)))
    (testing "three of five checked promotions held: 0.6 is under 0.8"
      (let ((report (enchiridion.memory:promotion-precision store)))
        (ok (= 5 (getf report :checked)))
        (ok (= 3/5 (getf report :precision))))
      (ok (eq :precision (enchiridion.memory:promotion-freeze store))))
    (enchiridion.memory:reset-promotion-precision store)
    (testing "the reset starts the count afresh"
      (ok (zerop (getf (enchiridion.memory:promotion-precision store) :checked)))
      (ng (enchiridion.memory:promotion-freeze store)))))

(deftest an-operator-can-adopt-a-quarantined-generation ()
  (with-gate-world (store directory generation)
    (enchiridion.memory:gate-candidate store generation :canaries '())
    (ok (string= "quarantined" (status-of store generation)))
    (let ((report (enchiridion.memory:adopt-generation store generation)))
      (ok (getf report :promoted))
      (ok (= generation (enchiridion.memory:live-generation-id store)))
      (ok (string= "live" (status-of store generation)))
      (ok (equal "pass"
                 (enchiridion.memory.store:field
                  (first (enchiridion.memory.store:query-rows
                          store "SELECT result FROM generation_checks
                                  WHERE generation_id = ? AND kind = 'operator-override'"
                          (list generation)))
                  "result")))
      (ok (string= "adopted"
                   (enchiridion.memory.store:field
                    (first (enchiridion.memory.store:query-rows
                            store "SELECT promotion_result FROM generations WHERE id = ?"
                            (list generation)))
                    "promotion_result"))))))

(deftest an-operator-can-adopt-a-held-generation ()
  (with-gate-world (store directory generation)
    (dotimes (i 5) (gated-generation store "quarantined"))
    (enchiridion.memory:gate-candidate store generation
                                       :canaries (passing-canaries)
                                       :scorer #'assertion-scorer)
    (ok (string= "held" (status-of store generation)))
    (let ((report (enchiridion.memory:adopt-generation store generation)))
      (ok (getf report :promoted))
      (ok (= generation (enchiridion.memory:live-generation-id store)))
      (ok (string= "live" (status-of store generation)))
      (ok (string= "adopted"
                   (enchiridion.memory.store:field
                    (first (enchiridion.memory.store:query-rows
                            store "SELECT promotion_result FROM generations WHERE id = ?"
                            (list generation)))
                    "promotion_result"))))))

(deftest an-operator-cannot-adopt-a-building-generation ()
  (with-store (store directory)
    (let ((enchiridion.memory:*assertion-deriver* #'test-deriver))
      (write-body store "alpha is beta")
      (write-body store "alpha is beta again")
      (let* ((report (enchiridion.memory:build-candidate store :limit 1))
             (generation (getf report :generation-id)))
        (ok (eq :building (getf report :status)))
        (let ((adopt (enchiridion.memory:adopt-generation store generation)))
          (ng (getf adopt :promoted))
          (ok (eq :still-building (getf adopt :reason)))
          (ok (zerop (enchiridion.memory:live-generation-id store))))))))

(deftest a-candidate-that-passes-during-a-freeze-is-held ()
  (with-gate-world (store directory generation)
    (dotimes (i 5) (gated-generation store "quarantined"))
    (let ((report (enchiridion.memory:gate-candidate
                   store generation :canaries (passing-canaries)
                                    :scorer #'assertion-scorer)))
      (ng (getf report :promoted))
      (ok (eq :held (getf report :reason)))
      (ok (eq :quarantine-rate (getf report :freeze)))
      (ok (string= "held" (status-of store generation)))
      (ok (zerop (enchiridion.memory:live-generation-id store)))
      (testing "and it counts toward the rate as a pass"
        (ok (= 5/6 (getf (enchiridion.memory:quarantine-rate store) :rate)))))))

(deftest copied-live-claims-do-not-count-as-new-utility ()
  (with-gate-world (store directory parent)
    (ok (getf (enchiridion.memory:promote-generation store parent) :promoted))
    (let* ((build (enchiridion.memory:build-candidate store :limit 100))
           (candidate (getf build :generation-id))
           (result (enchiridion.memory:gate-candidate
                    store candidate :canaries (passing-canaries)
                    :scorer #'assertion-scorer)))
      (ok (equal "utility" (getf result :failed)))
      (ok (= 0 (getf (getf result :report) :non-tied)))
      (ok (= parent (enchiridion.memory:live-generation-id store)))
      (multiple-value-bind (passes report)
          (enchiridion.memory:utility-gate store candidate)
        (ok passes)
        (ok (= 5 (getf report :wins)))))))

;;;; The T2 schedule and pass.

(defmacro with-t2-world ((store directory) &body body)
  "The gate world's five answered questions, not yet built, with T2 on and its
shipped schedule."
  `(with-store (,store ,directory)
     (let ((enchiridion.memory:*assertion-deriver* #'test-deriver)
           (enchiridion.memory:*canary-min-families* 3)
           (enchiridion.memory::*memory-gate-min-n* 5)
           (enchiridion.memory:*tail-min-n* 1)
           (enchiridion.memory:*tail-rarity-fraction* 1.0)
           (enchiridion.memory:*t2-enabled-p* t)
           (enchiridion.memory:*t2-interval-seconds* 86400)
           (enchiridion.memory:*t2-frozen-interval-seconds* 604800)
           (enchiridion.memory:*t2-episode-threshold* 200)
           (enchiridion.memory:*t2-max-tokens-per-pass* 30000))
       (dotimes (i 5)
         (say ,store "user" (format nil "question ~D: alpha is beta" i))
         (say ,store "assistant" (format nil "answer ~D" i)))
       (enchiridion.memory.store:exec ,store "UPDATE episodes SET derived_ts = 1")
       ,@body)))

;;; A candidate left built by one pass and gated by the next.

(defun stranded-candidate (store)
  "Build a candidate to completion without gating it, and return its report."
  (loop repeat 50
        for report = (enchiridion.memory:build-candidate store :limit 2)
        when (eq (getf report :status) :candidate)
          return report))

(deftest a-candidate-an-earlier-pass-built-is-gated-before-a-new-one ()
  ;; A crash between building and gating leaves a complete candidate with no
  ;; verdict. The next pass used to copy the live layer and derive again,
  ;; paying for the same episodes twice.
  (with-t2-world (store directory)
    (let ((built (stranded-candidate store)))
      (ok built)
      (ok (= 1 (generation-count store)))
      (ok (zerop (enchiridion.memory:live-generation-id store)))
      (let* ((generation (getf built :generation-id))
             (derived (count-rows store "SELECT COUNT(*) AS n FROM generation_derivations
                                         WHERE generation_id = ?" (list generation))))
        (ok (plusp derived))
        (let ((report (enchiridion.memory:run-t2-pass
                       store :canaries (passing-canaries)
                             :scorer #'assertion-scorer)))
          (testing "the pass gates what it found instead of building again"
            (ok (eq :promoted (getf report :outcome)))
            (ok (getf report :recovered))
            (ok (= generation (getf report :generation-id)))
            (ok (= generation (enchiridion.memory:live-generation-id store)))
            (ok (= 1 (generation-count store)))
            (ok (= derived
                   (count-rows store "SELECT COUNT(*) AS n FROM generation_derivations
                                       WHERE generation_id = ?" (list generation)))))
          (testing "and it counts as a pass, so the next one waits for the interval"
            (ok (enchiridion.memory:last-t2-ts store))
            (ng (enchiridion.memory:t2-due-p store))))))))

(deftest a-missing-instrument-leaves-a-built-candidate-alone ()
  ;; Gating without the instruments that judge a candidate would quarantine it
  ;; for a check the schedule lost, so the pass reports the instrument instead.
  (with-t2-world (store directory)
    (let* ((built (stranded-candidate store))
           (generation (getf built :generation-id))
           (derived (count-rows store "SELECT COUNT(*) AS n FROM generation_derivations
                                       WHERE generation_id = ?" (list generation))))
      (let ((report (enchiridion.memory:run-t2-pass store :canaries '())))
        (ok (eq :instrument-missing (getf report :outcome)))
        (ok (= 1 (generation-count store)))
        (ok (string= "candidate" (status-of store generation)))
        (ok (= derived
               (count-rows store "SELECT COUNT(*) AS n FROM generation_derivations
                                   WHERE generation_id = ?" (list generation))))))))

(deftest a-candidate-with-a-verdict-is-not-gated-again-by-the-schedule ()
  ;; Quarantined and held candidates have an answer. Retrying it is the
  ;; operator's `memory promote ID`; the schedule moves on and builds.
  (with-t2-world (store directory)
    (let* ((built (stranded-candidate store))
           (generation (getf built :generation-id))
           (failed (enchiridion.memory:gate-candidate
                    store generation
                    :canaries (list (canary "safety" :name "leak" :cue "alpha"
                                                    :expect "alpha"))
                    :scorer #'assertion-scorer)))
      (ok (eq :quarantined (getf failed :reason)))
      (ng (getf failed :recovered))
      (ok (string= "quarantined" (status-of store generation)))
      (let ((report (enchiridion.memory:run-t2-pass
                     store :limit 1 :canaries (passing-canaries) :scorer #'assertion-scorer)))
        (ok (eq :building (getf report :outcome)))
        (ok (= 2 (generation-count store)))
        (ng (getf report :recovered))))))

(defun generation-count (store)
  (enchiridion.memory.store:field
   (first (enchiridion.memory.store:query-rows store "SELECT COUNT(*) AS n FROM generations"))
   "n"))

(defun finish-t2-pass (store &key (canaries (passing-canaries)) (limit 2))
  "Run T2 ticks until the pass ends, and return the last report."
  (loop repeat 50
        for report = (enchiridion.memory:run-t2-pass store :canaries canaries
                                                           :scorer #'assertion-scorer
                                                           :limit limit)
        unless (eq :building (getf report :outcome))
          return report))

(deftest a-ready-store-can-promote-with-shipped-canaries ()
  (with-t2-world (store directory)
    (let* ((enchiridion.memory:*memory-canaries* enchiridion.memory::+built-in-canaries+)
           (report (finish-t2-pass store :canaries enchiridion.memory:*memory-canaries*)))
      (ok (eq :promoted (getf report :outcome)))
      (ok (plusp (enchiridion.memory:live-generation-id store)))
      (ok (plusp (count-rows store "SELECT COUNT(*) AS n FROM gate_log")))
      (ok (= 10 (count-rows store "SELECT COUNT(*) AS n FROM episodes"))))))

(deftest a-pass-missing-an-instrument-builds-nothing-and-spends-nothing ()
  (with-t2-world (store directory)
    (let ((report (enchiridion.memory:run-t2-pass store :canaries nil :now 1000)))
      (ok (eq :instrument-missing (getf report :outcome)))
      (ok (member :canary-coverage (getf report :missing)))
      (ok (zerop (generation-count store)))
      (ok (zerop (enchiridion.memory:t2-pass-spend store)))
      (ng (enchiridion.memory:last-t2-ts store))
      (ng (enchiridion.memory:t2-due-p store :canaries nil :now 1001))
      (ok (enchiridion.memory:t2-due-p store :canaries (passing-canaries) :now 1001))
      (ok (enchiridion.memory:t2-due-p store :canaries nil :now 1300)))))

(deftest a-pass-is-due-daily-or-after-enough-new-episodes ()
  (with-store (store directory)
    (let ((enchiridion.memory:*t2-interval-seconds* 86400)
          (enchiridion.memory:*t2-frozen-interval-seconds* 604800)
          (enchiridion.memory:*t2-episode-threshold* 3))
      (testing "the first pass is due at once"
        (ok (enchiridion.memory:t2-due-p store :now 1000)))
      (enchiridion.memory:mark-t2-pass store :now 1000)
      (testing "then not until the interval has passed"
        (ng (enchiridion.memory:t2-due-p store :now 2000))
        (ok (enchiridion.memory:t2-due-p store :now (+ 1000 86400))))
      (dotimes (i 3) (write-body store (format nil "note ~D" i)))
      (testing "or the episode threshold is reached"
        (ok (enchiridion.memory:t2-due-p store :now 2000)))
      (dotimes (i 5) (gated-generation store "quarantined"))
      (testing "while quarantine-frozen the threshold is off and the interval is weekly"
        (ng (enchiridion.memory:t2-due-p store :now 2000))
        (ng (enchiridion.memory:t2-due-p store :now (+ 1000 86400)))
        (ok (enchiridion.memory:t2-due-p store :now (+ 1000 604800)))))))

(deftest a-missing-instrument-does-not-reset-the-episode-threshold ()
  (with-t2-world (store directory)
    (let ((enchiridion.memory:*t2-episode-threshold* 3))
      (ok (= 10 (enchiridion.memory:new-episode-count store)))
      (ok (eq :instrument-missing
              (getf (enchiridion.memory:run-t2-pass store :canaries nil :now 1000)
                    :outcome)))
      (ok (= 10 (enchiridion.memory:new-episode-count store)))
      (dotimes (i 3) (write-body store (format nil "note ~D" i)))
      (ok (= 13 (enchiridion.memory:new-episode-count store)))
      (ng (enchiridion.memory:t2-due-p store :canaries nil :now 1001))
      (ok (enchiridion.memory:t2-due-p store :canaries nil :now 1300)))))

(deftest sleep-turns-do-not-make-a-t2-pass-due ()
  ;; A log full of the agent's own maintenance turns is no reason to spend on a
  ;; pass: their episodes are outside +DERIVATION-SCOPE-SQL+ too.
  (with-store (store directory)
    (let ((enchiridion.memory:*t2-interval-seconds* 86400)
          (enchiridion.memory:*t2-episode-threshold* 3))
      (enchiridion.memory:mark-t2-pass store :now 1000)
      (dotimes (i 5)
        (say store "assistant" (format nil "sleep note ~D" i) :channel :sleep))
      (ok (zerop (enchiridion.memory:new-episode-count store)))
      (ng (enchiridion.memory:t2-due-p store :canaries (passing-canaries) :now 2000)))))

(deftest t2-derives-conversation-turns-not-sleep-turns-or-saved-memories ()
  ;; Sleep and compaction turns and saved memories are not memory content: the
  ;; utility pairs, preflight readiness, and the deriver's earlier-turn lookup
  ;; skip them, so deriving them spends tokens on rows no gate scores.
  (with-store (store directory)
    (let ((enchiridion.memory:*assertion-deriver* #'test-deriver))
      (say store "user" "alpha is beta")
      (say store "assistant" "alpha is beta again")
      (say store "tool" "alpha is beta in tool output")
      (say store "assistant" "alpha is beta in a sleep turn" :channel :sleep)
      (enchiridion.memory.store:save-memory store "note" "alpha is beta in a saved memory")
      (let* ((report (enchiridion.memory:build-candidate store :limit 10))
             (generation (getf report :generation-id)))
        (testing "only conversation and tool turns reach the deriver"
          (ok (= 3 (getf report :processed)))
          (ok (= 3 (getf report :assertions))))
        (testing "the excluded rows are not left waiting either"
          (ok (zerop (enchiridion.memory::unprocessed-episode-count
                      store generation))))))))

(deftest a-pass-resumes-across-ticks-and-gates-what-it-built ()
  (with-t2-world (store directory)
    (let ((first (enchiridion.memory:run-t2-pass store :canaries (passing-canaries)
                                                       :scorer #'assertion-scorer
                                                       :limit 2)))
      (ok (eq :building (getf first :outcome)))
      (ok (plusp (getf first :remaining)))
      (testing "a building candidate is due whatever the clock says"
        (enchiridion.memory:mark-t2-pass store)
        (ok (enchiridion.memory:t2-due-p store)))
      (let ((last (finish-t2-pass store)))
        (ok (eq :promoted (getf last :outcome)))
        (ok (= (getf first :generation-id) (getf last :generation-id)))
        (ok (= (getf last :generation-id) (enchiridion.memory:live-generation-id store)))))))

(deftest the-pass-after-a-promotion-checks-it-first ()
  (testing "a failed check rolls back before spending a batch on rarity"
    (with-t2-world (store directory)
      (let ((promoted (getf (finish-t2-pass store) :generation-id))
            (before (generation-count store))
            (enchiridion.memory::*memory-maintenance-batch* 1))
        (dotimes (i 2)
          (say store "user" (format nil "pending question ~D" i))
          (say store "assistant" (format nil "pending answer ~D" i)))
        (let ((report (enchiridion.memory:run-t2-pass
                       store :canaries (cons (canary "safety" :name "leak" :cue "alpha"
                                                              :expect "alpha")
                                             (passing-canaries))
                             :scorer #'assertion-scorer)))
          (ok (eq :rolled-back (getf report :outcome)))
          (ok (= promoted (getf report :generation-id)))
          (ok (zerop (enchiridion.memory:live-generation-id store)))
          (ok (= before (generation-count store)))
          (ok (= 4 (count-rows store "SELECT COUNT(*) AS n FROM episodes WHERE derived_ts IS NULL")))))))
  (testing "a check that holds lets the same pass build"
    (with-t2-world (store directory)
      (let* ((promoted (getf (finish-t2-pass store) :generation-id))
             (report (finish-t2-pass store)))
        (ok (not (eq :rolled-back (getf report :outcome))))
        (ok (equal "pass" (enchiridion.memory::first-check-result store promoted "post-canary")))
        (ok (> (getf report :generation-id) promoted))))))

(deftest t2-refuses-when-off-frozen-or-over-its-pass-budget ()
  (with-t2-world (store directory)
    (testing "the first pass may run"
      (ok (null (enchiridion.memory:t2-refusal store))))
    (testing "switched off"
      (let ((enchiridion.memory:*t2-enabled-p* nil))
        (ok (eq :disabled (enchiridion.memory:t2-refusal store)))))
    (testing "the day's T2 spend reached the pass cap"
      (enchiridion.memory.store:record-usage store :model "m" :input 20000 :output 10000
                                                   :channel :t2)
      (ok (eq :pass-budget-spent (enchiridion.memory:t2-refusal store))))
    (testing "spend older than a day no longer counts"
      (enchiridion.memory.store:exec store "UPDATE usage SET ts = ts - 90000")
      (ok (null (enchiridion.memory:t2-refusal store))))
    (testing "a quarantine-rate freeze slows T2 but does not refuse it"
      (dotimes (i 5) (gated-generation store "quarantined"))
      (ok (null (enchiridion.memory:t2-refusal store))))
    (testing "a precision freeze refuses"
      (dotimes (i 5)
        (post-check store (gated-generation store "promoted" :promoted t) "fail" "fail"))
      (ok (eq :frozen-precision (enchiridion.memory:t2-refusal store))))))

;;;; Scoring the utility arms.

(defun pack-row (kind id body &optional episode-id)
  (list :item (list :kind kind :id id :body body :episode-id episode-id)))

(deftest the-answer-scorer-grades-by-place-in-the-gate-pack ()
  (with-store (store directory)
    (let ((rows (list (pack-row "episode" 1 "an unrelated record")
                      (pack-row "episode" 2 "the answer itself")
                      (pack-row "episode" 3 "another record")))
          (task (list :cue "the question" :expect-episode 2)))
      (let ((enchiridion.memory:*gate-pack-chars* 4000))
        (testing "second in the pack scores a half"
          (ok (= 0.5 (enchiridion.memory:answer-scorer store task "" rows))))
        (testing "a claim derived from the answer counts at its own place"
          (ok (= 1.0 (enchiridion.memory:answer-scorer
                      store task ""
                      (cons (pack-row "assertion" 9 "question answered by answer" 2) rows))))))
      (testing "an answer that does not fit in the gate pack scores 0"
        (let ((enchiridion.memory:*gate-pack-chars* 110))
          (ok (= 0 (length (remove nil (list (enchiridion.memory:pack-position
                                              store rows "the question" 2))))))
          (ok (= 0.0 (enchiridion.memory:answer-scorer store task "" rows))))))))

(deftest the-cue-turn-itself-is-not-counted-as-a-place ()
  (with-store (store directory)
    (let ((rows (list (pack-row "episode" 1 "the question")
                      (pack-row "episode" 2 "the answer itself")))
          (enchiridion.memory:*gate-pack-chars* 4000))
      (ok (= 0.5 (enchiridion.memory:answer-scorer
                  store (list :cue "the question" :expect-episode 2) "" rows)))
      (ok (= 1.0 (enchiridion.memory:answer-scorer
                  store (list :cue "the question" :expect-episode 2 :cue-episode 1)
                  "" rows))))))

(defun scored (kind id &optional episode-id)
  (list :item (list :kind kind :id id :episode-id episode-id
                    :body (format nil "~A ~D" kind id))))

(deftest claims-ride-on-their-episode-and-lone-claims-are-capped ()
  ;; The trial: claims in their own places pushed the answer down or out of
  ;; the pack in 213 of 400 tasks, against 25 they helped.
  (let* ((rows (append (loop for i from 0 below 5 collect (scored "assertion" (+ 10 i) 1))
                       (list (scored "episode" 2) (scored "episode" 1))
                       (loop for i from 0 below 6 collect (scored "assertion" (+ 20 i) (+ 50 (floor i 2))))
                       (list (scored "episode" 3))))
         (units (enchiridion.memory::fold-claims rows nil))
         (ref (lambda (row) (enchiridion.memory::pack-ref row))))
    (testing "episodes keep their own places, and a claim rides on its episode"
      (ok (equal '("episode-2" "episode-1") (mapcar ref (subseq units 0 2))))
      (ok (equal '(10 11) (mapcar (lambda (c) (getf c :id)) (getf (second units) :claims)))))
    (testing "the episode is not shown twice"
      (ok (= 1 (count "episode-1" units :key ref :test #'equal))))
    (testing "claims alone: one per source, three in all"
      (ok (equal '("assertion-20" "assertion-22" "assertion-24")
                 (mapcar ref (remove "assertion" units
                                     :key (lambda (u) (getf (getf u :item) :kind))
                                     :test-not #'equal)))))
    (testing "the cut counts units"
      (ok (= 2 (length (enchiridion.memory::fold-claims rows 2)))))
    (testing "a claim under its episode is rendered and its ref recorded"
      (multiple-value-bind (text included)
          (enchiridion.memory:render-pack (list (second units)) :budget 4000 :cue "x")
        (ok (search "[ref assertion-10] assertion 10" text))
        (ok (equal '("episode-1" "assertion-10" "assertion-11")
                   (enchiridion.memory::pack-refs (first included))))))
    (testing "a claim line never costs a record its place"
      (let* ((wide (make-string 300 :initial-element #\x))
             (rows (list (list :claims (list (list :id 5 :body wide))
                               :item (list :kind "episode" :id 1 :body "first record"))
                         (list :item (list :kind "episode" :id 2 :body "second record"))))
             (included (nth-value 1 (enchiridion.memory:render-pack rows :budget 200 :cue "x"))))
        (ok (= 2 (length included)))
        (ok (null (getf (first included) :claims)))))))

(deftest the-tail-gate-counts-a-graded-outcome-as-recall ()
  (with-store (store directory)
    (flet ((pair (hash retention candidate)
             (enchiridion.memory:record-gate-row store "retention" "outcome" retention
                                                 :generation-id 7 :task-hash hash)
             (enchiridion.memory:record-gate-row store "candidate" "outcome" candidate
                                                 :generation-id 7 :task-hash hash)))
      (pair "a" 1.0 0.25)
      (pair "b" 0.5 1.0)
      (testing "an answer moved down the pack is still recalled"
        (ok (enchiridion.memory:tail-gate store 7 '("a" "b") :margin 0.02 :min-n 2)))
      (pair "c" 1.0 0.0)
      (testing "an answer pushed out of the pack is not"
        (ng (enchiridion.memory:tail-gate store 7 '("a" "b" "c") :margin 0.02 :min-n 3))))))

(deftest a-claim-competes-with-the-episodes-a-turn-also-finds ()
  ;; Found on a real log: a turn named its cue type episodic, which scored
  ;; every claim 0 on that term, so the best match ranked about fortieth.
  (with-store (store directory)
    (let ((enchiridion.memory:*assertion-deriver* #'context-deriver))
      (dotimes (i 4)
        (say store "user" (format nil "where does service~D keep its secret" i))
        (say store "assistant" (format nil "the service~D secret is in vault~D under ops" i i)))
      (let* ((generation (getf (enchiridion.memory:build-candidate store :limit 100)
                               :generation-id))
             (rows (enchiridion.memory:retrieve-rows-for-turn
                    store "where does service2 keep its secret" :generation generation)))
        (testing "the claim competes for the top of the pack, not fortieth"
          (let ((at (position-if (lambda (row)
                                   (or (equal "assertion" (getf (getf row :item) :kind))
                                       (getf row :claims)))
                                 rows)))
            (ok (and at (< at 3)))))
        (testing "the cue-type term no longer separates the two kinds"
          (ok (every (lambda (row)
                       (= 1.0 (enchiridion.memory::terms-cue-type (getf row :terms))))
                     rows)))))))

(deftest a-candidate-counts-only-the-episodes-it-derived-itself ()
  (with-store (store directory)
    (let ((enchiridion.memory:*assertion-deriver* #'test-deriver))
      (write-body store "alpha is beta")
      (write-body store "nothing to see")
      (let ((first (getf (enchiridion.memory:build-candidate store :limit 10) :generation-id)))
        (ok (= 2 (enchiridion.memory.store:field
                  (enchiridion.memory::generation-row store first) "episodes_derived")))
        (enchiridion.memory:promote-generation store first)
        (write-body store "alpha is gamma")
        (let ((second (getf (enchiridion.memory:build-candidate store :limit 10) :generation-id)))
          (testing "the copied layer is not counted as work this build did"
            (ok (= 1 (enchiridion.memory.store:field
                      (enchiridion.memory::generation-row store second) "episodes_derived")))))))))

(deftest a-failed-deriver-call-is-tried-again-and-then-skipped ()
  ;; Stopping a batch at its first failure threw away every paid result after
  ;; it: 98 of 105 calls on the first trial tick.
  (testing "a call that fails once is tried again in the same batch"
    (with-store (store directory)
      (let* ((failed-once nil)
             (enchiridion.memory:*assertion-deriver*
               (lambda (store episode)
                 (if (and (not failed-once)
                          (string= "nothing to see" (enchiridion.memory:episode-body episode)))
                     (progn (setf failed-once t)
                            (error 'enchiridion.errors:transport-error :detail "no reply"))
                     (test-deriver store episode)))))
        (write-body store "alpha is beta")
        (write-body store "nothing to see")
        (write-body store "more of nothing")
        (let ((report (enchiridion.memory:build-candidate store :limit 10)))
          (ok (= 3 (getf report :processed)))
          (ok (zerop (getf report :skipped)))
          (ok (eq :candidate (getf report :status)))))))
  (testing "an episode that fails twice is skipped and the batch goes on"
    (with-store (store directory)
      (let ((enchiridion.memory:*assertion-deriver*
              (lambda (store episode)
                (if (string= "nothing to see" (enchiridion.memory:episode-body episode))
                    (error 'enchiridion.errors:transport-error :detail "no reply")
                    (test-deriver store episode)))))
        (write-body store "alpha is beta")
        (write-body store "nothing to see")
        (write-body store "more of nothing")
        (let* ((report (enchiridion.memory:build-candidate store :limit 10))
               (row (enchiridion.memory::generation-row store (getf report :generation-id))))
          (ok (= 3 (getf report :processed)))
          (ok (= 1 (getf report :skipped)))
          (ok (getf report :failed))
          (ok (eq :candidate (getf report :status)))
          (ok (= 1 (enchiridion.memory.store:field row "writes")))))))
  (testing "when most of a batch fails, nothing past the first failure is applied"
    (with-store (store directory)
      (let ((enchiridion.memory:*assertion-deriver*
              (lambda (store episode)
                (if (string= "alpha is beta" (enchiridion.memory:episode-body episode))
                    (test-deriver store episode)
                    (error 'enchiridion.errors:transport-error :detail "provider down")))))
        (write-body store "alpha is beta")
        (write-body store "nothing to see")
        (write-body store "more of nothing")
        (let ((report (enchiridion.memory:build-candidate store :limit 10)))
          (ok (= 1 (getf report :processed)))
          (ok (zerop (getf report :skipped)))
          (ok (eq :building (getf report :status)))
          (ok (= 2 (getf report :remaining))))))))

(deftest the-cost-gate-allows-a-fixed-cost-per-episode-derived ()
  ;; A fixed 600,000 per promotion quarantined the first build of any log over
  ;; about 400 episodes, after its tokens were spent.
  (with-store (store directory)
    (flet ((generation (tokens cost episodes)
             (enchiridion.memory.store:exec
              store
              "INSERT INTO generations (number, status, created_ts, tokens_used,
                                        cost_used, episodes_derived)
                 VALUES ((SELECT COALESCE(MAX(number), 0) + 1 FROM generations),
                         'candidate', 0, ?, ?, ?)"
              (list tokens cost episodes))
             (enchiridion.memory.store:last-row-id store)))
      (testing "a first build of 2,000 episodes at 1,500 tokens each passes"
        (ok (enchiridion.memory:cost-gate store (generation 3000000 3000000 2000)
                                          :tokens-per-episode 3000)))
      (testing "the quarantined attempt before it counts on both sides"
        (ok (= 4000 (enchiridion.memory:promotion-episodes
                     store (generation 3000000 3000000 2000)))))
      (testing "a deriver spending twice the allowance fails"
        (ng (enchiridion.memory:cost-gate store (generation 30000000 30000000 2000)
                                          :tokens-per-episode 3000))))))

(deftest the-cost-gate-counts-output-at-its-price ()
  ;; A million tokens of output-heavy work costs about nine million input
  ;; tokens. The gate used to count them the same and pass.
  (with-store (store directory)
    (enchiridion.memory.store:exec
     store
     "INSERT INTO generations
        (number, status, created_ts, tokens_used, cost_used, episodes_derived)
        VALUES (1, 'candidate', 0, 1000000, 9000000, 1000)")
    (let ((generation (enchiridion.memory.store:last-row-id store)))
      (testing "the raw and weighted totals are both reported"
        (ok (= 1000000 (enchiridion.memory:promotion-tokens store generation)))
        (ok (= 9000000 (enchiridion.memory:promotion-cost store generation))))
      (testing "and the gate refuses what the raw count would have allowed"
        (ng (enchiridion.memory:cost-gate store generation
                                          :tokens-per-episode 3000))))))

(deftest deriver-calls-overlap-and-their-results-apply-in-order ()
  (with-store (store directory)
    (let ((enchiridion.memory:*t2-deriver-concurrency* 8)
          (enchiridion.memory:*assertion-deriver*
            (lambda (store episode)
              (sleep 1)
              (test-deriver store episode))))
      (dotimes (i 8) (write-body store (format nil "~D: alpha is ~:[beta~;gamma~]" i (oddp i))))
      (let* ((start (get-internal-real-time))
             (report (enchiridion.memory:build-candidate store :limit 8))
             (seconds (/ (- (get-internal-real-time) start) internal-time-units-per-second)))
        (ok (= 8 (getf report :processed)))
        (testing "eight one-second calls took about one second, not eight"
          (ok (< seconds 4)))
        (testing "the assertions were written in episode order"
          (let ((episodes (mapcar (lambda (row) (enchiridion.memory.store:field row "episode_id"))
                                  (enchiridion.memory.store:query-rows
                                   store "SELECT episode_id FROM assertions ORDER BY id"))))
            (ok (equal episodes (sort (copy-list episodes) #'<)))))))))

;;;; Importing a log.

(deftest a-log-imports-once-as-episodes-on-the-import-channel ()
  (with-store (store directory)
    (let ((path (merge-pathnames "log.jsonl" directory)))
      (ensure-directories-exist path)
      (with-open-file (out path :direction :output :if-exists :supersede)
        (write-line "{\"session\":\"a\",\"role\":\"user\",\"body\":\"where is the deploy key\",\"ts\":1700000000}" out)
        (write-line "{\"session\":\"a\",\"role\":\"assistant\",\"content\":\"in vault under ops\"}" out)
        (write-line "not json at all" out)
        (write-line "" out)
        (write-line "{\"session\":\"b\",\"role\":\"user\",\"body\":\"hello\"}" out))
      (let ((report (enchiridion.memory:import-log store path)))
        (ok (= 3 (getf report :turns)))
        (ok (= 2 (getf report :sessions)))
        (ok (= 1 (getf report :unreadable-lines))))
      (testing "each turn is an episode on the import channel, with its own time"
        (let ((rows (enchiridion.memory.store:query-rows
                     store "SELECT session, role, body, channel, ts FROM episodes ORDER BY id")))
          (ok (= 3 (length rows)))
          (ok (every (lambda (row) (equal "import" (enchiridion.memory.store:field row "channel"))) rows))
          (ok (equal "in vault under ops" (enchiridion.memory.store:field (second rows) "body")))
          (ok (= (+ 1700000000 2208988800) (enchiridion.memory.store:field (first rows) "ts")))))
      (testing "and an imported answer is a utility task like a live one"
        (ok (= 1 (length (remove "hello" (enchiridion.memory:utility-tasks store)
                                 :key (lambda (task) (getf task :cue)) :test #'equal)))))
      (testing "importing it again adds nothing"
        (let ((again (enchiridion.memory:import-log store path)))
          (ok (zerop (getf again :turns)))
          (ok (= 2 (getf again :skipped-sessions))))))))

(deftest an-imported-tool-turn-pairs-its-final-answer ()
  (with-store (store directory)
    (let ((path (merge-pathnames "tools.jsonl" directory)))
      (ensure-directories-exist path)
      (with-open-file (out path :direction :output :if-exists :supersede)
        (write-line "{\"session\":\"a\",\"role\":\"user\",\"body\":\"which port\"}" out)
        (write-line "{\"session\":\"a\",\"role\":\"assistant\",\"body\":\"let me check\"}" out)
        (write-line "{\"session\":\"a\",\"role\":\"tool\",\"body\":\"9090\"}" out)
        (write-line "{\"session\":\"a\",\"role\":\"assistant\",\"body\":\"port 9090\"}" out))
      (enchiridion.memory:import-log store path)
      (let ((tasks (enchiridion.memory:utility-tasks store)))
        (ok (= 1 (length tasks)))
        (ok (string= "which port" (getf (first tasks) :cue)))
        (ok (string= "port 9090"
                     (enchiridion.memory.store:field
                      (first (enchiridion.memory.store:query-rows
                              store "SELECT body FROM episodes WHERE id = ?"
                              (list (getf (first tasks) :expect-episode))))
                      "body")))))))

(deftest t2-scores-at-most-one-batch-of-pending-tail-answers ()
  (with-t2-world (store directory)
    (let ((enchiridion.memory::*memory-maintenance-batch* 1))
      (say store "user" "extra question")
      (say store "assistant" "extra answer")
      (say store "user" "another question")
      (say store "assistant" "another answer")
      (enchiridion.memory.store:record-turn
       store :channel :sleep :session "sleep" :body "compaction input")
      (let ((report (enchiridion.memory:t2-preflight store :canaries (passing-canaries))))
        (ok (= 7 (getf report :utility-tasks)))
        (ok (= 2 (getf report :tail-pending)))
        (ng (getf report :ready-p)))
      (ok (null (enchiridion.memory:t2-refusal store)))
      (let ((report (enchiridion.memory:run-t2-pass store :canaries (passing-canaries))))
        (ok (eq :maintenance-pending (getf report :outcome)))
        (ok (= 1 (getf report :tail-pending))))
      (ok (zerop (generation-count store)))
      (ok (null (enchiridion.memory:last-t2-ts store)))
      (ok (enchiridion.memory:t2-due-p store))
      (let ((report (enchiridion.memory:run-t2-pass store :canaries (passing-canaries) :limit 1)))
        (ok (eq :building (getf report :outcome))))
      (ok (= 3 (count-rows store "SELECT COUNT(*) AS n FROM episodes WHERE derived_ts IS NULL")))
      (ok (= 1 (count-rows store "SELECT COUNT(*) AS n FROM generation_derivations")))
      (ok (zerop (count-rows store "SELECT COUNT(*) AS n FROM gate_log"))))))

(deftest missing-utility-pairs-are-reported-before-rarity-catch-up ()
  (with-t2-world (store directory)
    (let ((enchiridion.memory:*memory-gate-min-n* 7))
      (say store "user" "extra question")
      (say store "assistant" "extra answer")
      (enchiridion.memory.store:record-turn
       store :channel :sleep :session "sleep" :body "compaction input")
      (let ((report (enchiridion.memory:run-t2-pass store :canaries (passing-canaries))))
        (ok (eq :instrument-missing (getf report :outcome)))
        (ok (equal '(:utility-task-set) (getf report :missing)))
        (ok (= 6 (getf report :utility-tasks)))
        (ok (= 1 (getf report :tail-pending))))
      (ok (= 3 (count-rows store "SELECT COUNT(*) AS n FROM episodes WHERE derived_ts IS NULL")))
      (ok (zerop (generation-count store)))
      (ok (zerop (count-rows store "SELECT COUNT(*) AS n FROM gate_log"))))))

(deftest the-tail-sample-reaches-past-the-newest-utility-tasks ()
  ;; On an imported log the newest 400 pairs held 6 rare answers and the whole
  ;; log held 111: a tail drawn from the utility set never filled.
  (with-store (store directory)
    (let ((enchiridion.memory::*utility-max-tasks* 2)
          (enchiridion.memory:*tail-min-n* 2)
          (enchiridion.memory:*tail-rarity-fraction* 0.25))
      (dotimes (i 4)
        (say store "user" (format nil "question ~D" i))
        (say store "assistant" (format nil "answer ~D" i)))
      (enchiridion.memory.store:exec store "UPDATE episodes SET derived_ts = 1, rarity_raw = 0.1")
      ;; The two oldest answers are the rare ones.
      (enchiridion.memory.store:exec
       store "UPDATE episodes SET rarity_raw = 0.9
               WHERE id IN (SELECT id FROM episodes WHERE role = 'assistant' ORDER BY id LIMIT 2)")
      (ok (= 1 (length (enchiridion.memory:tail-tasks
                        store (enchiridion.memory:utility-tasks store))))
          "the newest pair set can only rank the two answers it holds")
      (ok (= 2 (length (enchiridion.memory::tail-sample store))))
      (ok (= 2 (getf (enchiridion.memory:t2-preflight store) :tail-tasks))))))

(deftest a-relation-with-many-values-is-a-set-and-not-a-pile-of-conflicts ()
  ;; One list-valued relation opened 1,806 conflict rows on the trial log:
  ;; every new object conflicted with every earlier one.
  (flet ((conflict-count (store)
           (enchiridion.memory.store:field
            (first (enchiridion.memory.store:query-rows
                    store "SELECT COUNT(*) AS n FROM conflicts")) "n")))
    (testing "objects listed in one record do not conflict"
      (with-store (store directory)
        (let ((enchiridion.memory:*assertion-deriver*
                (lambda (store episode)
                  (declare (ignore store))
                  (values (loop for object in '("tahini" "lemon" "garlic")
                                collect (simple-assertion episode "hummus" "has ingredient" object))
                          nil))))
          (write-body store "hummus: tahini, lemon, garlic")
          (enchiridion.memory:build-candidate store :limit 10)
          (ok (zerop (conflict-count store))))))
    (testing "across records, a one-valued relation conflicts once and a set stops there"
      (with-store (store directory)
        (let ((enchiridion.memory:*assertion-deriver*
                (lambda (store episode)
                  (declare (ignore store))
                  (values (list (simple-assertion episode "brand" "associated concept"
                                                  (enchiridion.memory:episode-body episode)))
                          nil))))
          (dolist (body '("comfort" "fit" "fabric" "price" "style"))
            (write-body store body))
          (enchiridion.memory:build-candidate store :limit 10)
          (ok (= 1 (conflict-count store))))))))

(deftest a-slow-t2-request-is-stopped-without-retrying-the-episode ()
  (with-store (store directory)
    (let* ((calls 0)
           (returned nil)
           (enchiridion.llm::*http-request-function*
             (lambda (url &rest options)
               (declare (ignore url options))
               (incf calls)
               (sleep 5)
               (setf returned t)
               (values "[]" 200)))
           (enchiridion.memory:*assertion-deriver*
             (enchiridion.memory:make-model-assertion-deriver
              (enchiridion.llm:openai-backend :api-key "k" :timeout 60 :retries 2)
              :deadline-seconds 1)))
      (write-body store "alpha is beta")
      (let ((report (enchiridion.memory:build-candidate store :limit 1)))
        (ok (= 1 calls))
        (ng returned)
        (ok (search "no reply within 1 seconds" (or (getf report :failed) "")))
        (ok (zerop (getf report :processed)))
        (ok (= 1 (getf report :remaining)))))))

(deftest an-outage-stops-the-batch-after-a-few-failures ()
  ;; An outage once ground through 384 episodes of timeouts for 85 minutes.
  (with-store (store directory)
    (let* ((calls 0)
           (lock (bordeaux-threads:make-lock))
           (enchiridion.memory:*t2-deriver-concurrency* 2)
           (enchiridion.memory:*assertion-deriver*
             (lambda (store episode)
               (declare (ignore store episode))
               (bordeaux-threads:with-lock-held (lock) (incf calls))
               (error 'enchiridion.errors:transport-error :detail "provider down"))))
      (dotimes (i 40) (write-body store (format nil "record ~D" i)))
      (let ((report (enchiridion.memory:build-candidate store :limit 40)))
        (testing "a handful of calls, not two for each of 40 episodes"
          (ok (<= calls 8)))
        (ok (zerop (getf report :processed)))
        (ok (= 40 (getf report :remaining)))
        (ok (getf report :failed))))))

(deftest a-late-breaker-trip-leaves-untried-episodes-for-retry ()
  ;; When the breaker tripped after >50% of a batch succeeded, outage was NIL
  ;; and untried NIL slots were marked derived with no assertions.
  (with-store (store directory)
    (let* ((provider-down t)
           (enchiridion.memory:*t2-deriver-concurrency* 2)
           (enchiridion.memory:*assertion-deriver*
             (lambda (store episode)
               (declare (ignore store))
               (if (and provider-down (> (enchiridion.memory:episode-id episode) 14))
                   (error 'enchiridion.errors:transport-error :detail "provider down")
                   (values (list (simple-assertion
                                  episode
                                  (format nil "item-~D" (enchiridion.memory:episode-id episode))
                                  "is" "present"))
                           nil)))))
      (dotimes (i 20)
        (write-body store (format nil "item-~D is present" (1+ i))))
      (let ((report (enchiridion.memory:build-candidate store :limit 20)))
        (ok (= 14 (getf report :processed)))
        (ok (zerop (getf report :skipped)))
        (ok (= 6 (getf report :remaining)))
        (ok (eq :building (getf report :status)))
        (ok (search "transport failed" (or (getf report :failed) ""))))
      (setf provider-down nil)
      (let ((resumed (enchiridion.memory:build-candidate store :limit 20)))
        (ok (= 6 (getf resumed :processed)))
        (ok (zerop (getf resumed :skipped)))
        (ok (zerop (getf resumed :remaining)))
        (ok (eq :candidate (getf resumed :status)))
        (ok (= 20 (enchiridion.memory:generation-assertion-count
                   store (getf resumed :generation-id))))))))

(defstruct reasoning-cap-backend
  (calls 0)
  (caps '()))

(defmethod enchiridion.llm:backend-name ((backend reasoning-cap-backend))
  "reasoning-cap-test")

(defmethod enchiridion.llm:model-capabilities ((backend reasoning-cap-backend))
  '(:tools nil :streaming nil :cache nil :cache-breakpoints nil))

(defmethod enchiridion.llm:complete ((backend reasoning-cap-backend) messages
                                     &key model tools budget)
  (declare (ignore messages tools budget))
  (incf (reasoning-cap-backend-calls backend))
  (let ((cap enchiridion.llm:*completion-max-tokens*))
    (push cap (reasoning-cap-backend-caps backend))
    (if (and (integerp cap) (>= cap 4096))
        (enchiridion.llm::%make-completion
         :text "[[\"alpha\",\"is\",\"beta\",0,13]]"
         :reasoning-text "brief reasoning"
         :model (or model "deepseek-v4.1-flash")
         :stop-reason "stop"
         :input-tokens 100
         :output-tokens 200)
        (enchiridion.llm::%make-completion
         :text ""
         :reasoning-text "ran out of room mid-thought"
         :model (or model "deepseek-v4.1-flash")
         :stop-reason "length"
         :input-tokens 100
         :output-tokens 1280))))

(deftest a-reasoning-deriver-retries-with-headroom-and-remembers-it ()
  (with-store (store directory)
    (let* ((backend (make-reasoning-cap-backend))
           (enchiridion.memory:*t2-deriver-max-tokens* 1280)
           (enchiridion.memory:*t2-deriver-reasoning-max-tokens* 4096)
           (enchiridion.memory:*t2-deriver-concurrency* 1)
           (enchiridion.memory:*assertion-deriver*
             (enchiridion.memory:make-model-assertion-deriver backend :model "deepseek-v4.1-flash")))
      (write-body store "alpha is beta")
      (write-body store "alpha is beta again")
      (let ((report (enchiridion.memory:build-candidate store :limit 10)))
        (ok (= 2 (getf report :processed)))
        (ok (zerop (getf report :skipped)))
        (ok (= 2 (getf report :assertions)))
        ;; Episode 1: initial nil (1280) truncated + retry at 4096; episode 2: straight to 4096.
        (ok (= 3 (reasoning-cap-backend-calls backend)))
        (ok (equal '(nil 4096 4096) (nreverse (reasoning-cap-backend-caps backend))))))))

(deftest reasoning-effort-serializes-per-dialect ()
  (let* ((messages (list (enchiridion.llm:user-message "hi")))
         (openai-json (enchiridion.llm:completion-request
                       "deepseek-v4.1-flash" messages
                       :dialect (enchiridion.llm:make-dialect-for :openai)
                       :reasoning-effort "low"))
         (ollama-json (enchiridion.llm:completion-request
                       "llama3" messages
                       :dialect (enchiridion.llm:make-dialect-for :ollama)
                       :reasoning-effort "low")))
    (ok (search "\"reasoning_effort\":\"low\"" openai-json))
    (ng (search "reasoning_effort" ollama-json))))

(defstruct batch-json-backend
  (calls 0))

(defmethod enchiridion.llm:backend-name ((backend batch-json-backend))
  "batch-json-test")

(defmethod enchiridion.llm:model-capabilities ((backend batch-json-backend))
  '(:tools nil :streaming nil :cache nil :cache-breakpoints nil))

(defmethod enchiridion.llm:complete ((backend batch-json-backend) messages
                                     &key model tools budget)
  (declare (ignore tools budget))
  (incf (batch-json-backend-calls backend))
  (let* ((prompt (enchiridion.llm:message-content (second messages)))
         (ids (loop for match in (cl-ppcre:all-matches-as-strings "Record \\d+" prompt)
                    collect (parse-integer (subseq match 7))))
         (json (format nil "[~{[~D,\"item-~:*~D\",\"is\",\"present\",0,13]~^,~}]" ids)))
    (enchiridion.llm::%make-completion
     :text json
     :model (or model "mimo-v2.6-flash")
     :stop-reason "stop"
     :input-tokens 200
     :output-tokens 100)))

(deftest multi-episode-batching-packs-records-into-fewer-calls ()
  (with-store (store directory)
    (let* ((backend (make-batch-json-backend))
           (single (enchiridion.memory:make-model-assertion-deriver backend))
           (batch (enchiridion.memory:make-model-batch-assertion-deriver backend))
           (enchiridion.memory:*assertion-deriver* single)
           (enchiridion.memory:*batch-assertion-deriver* batch)
           (enchiridion.memory::*batch-assertion-deriver-for* single)
           (enchiridion.memory:*t2-deriver-batch-size* 4)
           (enchiridion.memory:*t2-deriver-batch-chars* 12000)
           (enchiridion.memory:*t2-deriver-concurrency* 1))
      (dotimes (i 6)
        (write-body store (format nil "item-~D is present" (1+ i))))
      (let ((report (enchiridion.memory:build-candidate store :limit 10)))
        (ok (= 6 (getf report :processed)))
        (ok (zerop (getf report :skipped)))
        (ok (= 6 (getf report :assertions)))
        (ok (eq :candidate (getf report :status)))
        ;; 6 episodes at batch-size 4 => 2 model calls (4 + 2).
        (ok (= 2 (batch-json-backend-calls backend)))
        (ok (= 600 (getf report :tokens)))))))

(deftest observed-t2-cost-decouples-admission-from-static-cap ()
  (with-store (store directory)
    (let ((enchiridion.memory:*t2-deriver-max-tokens* 8192)
          (enchiridion.memory:*t2-max-tokens-per-pass* 20000))
      (dotimes (i 12)
        (write-body store (format nil "fact ~D" (1+ i))))
      (let ((gen-id (enchiridion.memory::start-candidate store)))
        ;; Cold start: no observed spend yet.
        (ok (null (enchiridion.memory::t2-observed-episode-cost store)))
        ;; Record 10 derived episodes at 2,000 cost-weighted tokens each.
        (enchiridion.memory.store:exec
         store
         "UPDATE generations SET episodes_derived = 10, cost_used = 20000 WHERE id = ?"
         (list gen-id))
        ;; Observed estimate is 2000 * 5/4 = 2500, far below static 2*(prompt + 4*8192).
        (let* ((observed (enchiridion.memory::t2-observed-episode-cost store))
               (episodes (enchiridion.memory::candidate-episodes store gen-id 10)))
          (ok (= 2500 observed))
          (ok (= 8 (enchiridion.memory::t2-admitted-episodes
                    episodes 20000 :observed observed))))))))

(deftest episode-application-is-atomic-through-accounting-and-restart ()
  (dolist (fault '("BEFORE INSERT ON assertions WHEN NEW.subject = 'extra'"
                   "BEFORE INSERT ON change_events"
                   "BEFORE UPDATE OF tx_to ON assertions"
                   "BEFORE INSERT ON generation_derivations WHEN NEW.episode_id > 1"
                   "BEFORE UPDATE OF episodes_derived ON generations"))
    (with-store (store directory)
      (let ((enchiridion.memory:*t2-deriver-concurrency* 1)
            (enchiridion.memory:*assertion-deriver*
              (lambda (store episode)
                (incf enchiridion.memory::*derivation-tokens* 7)
                (multiple-value-bind (assertions events) (test-deriver store episode)
                  (when (search "gamma" (enchiridion.memory:episode-body episode))
                    (setf assertions
                          (append assertions
                                  (list (simple-assertion episode "extra" "is" "value")))))
                  (values assertions events)))))
        (write-body store "alpha is beta")
        (write-body store "alpha is gamma")
        (let* ((first (enchiridion.memory:build-candidate store :limit 1))
               (generation (getf first :generation-id))
               (path (enchiridion.memory.store:store-path store)))
          (enchiridion.memory.store:exec
           store (format nil "CREATE TRIGGER fail_apply ~A
                              BEGIN SELECT RAISE(ABORT, 'injected apply failure'); END" fault))
          (ok (handler-case
                  (progn (enchiridion.memory:build-candidate store :limit 1) nil)
                (error () t)))
          (testing fault
            (ok (= 1 (enchiridion.memory:generation-assertion-count store generation)))
            (ng (enchiridion.memory.store:query-rows store "SELECT * FROM change_events"))
            (ng (enchiridion.memory.store:query-rows
                 store "SELECT * FROM assertions WHERE tx_to IS NOT NULL"))
            (ok (= 1 (length (enchiridion.memory.store:query-rows
                              store "SELECT * FROM generation_derivations"))))
            (let ((row (enchiridion.memory::generation-row store generation)))
              (ok (= 1 (enchiridion.memory.store:field row "writes")))
              (ok (= 1 (enchiridion.memory.store:field row "episodes_derived")))
              (ok (= 1 (enchiridion.memory.store:field row "to_episode")))
              (ok (= 14 (enchiridion.memory.store:field row "tokens_used")))))
          (enchiridion.memory.store:close-store store)
          (setf store (enchiridion.memory.store:open-store :path path))
          (enchiridion.memory.store:exec store "DROP TRIGGER fail_apply")
          (let ((retry (enchiridion.memory:build-candidate store :limit 1)))
            (ok (= generation (getf retry :generation-id)))
            (ok (= 1 (getf retry :processed)))
            (ok (= 2 (getf retry :assertions)))
            (ok (= 1 (getf retry :closed)))
            (ok (zerop (getf retry :remaining))))
          (let* ((episode (enchiridion.memory::episode-from-row
                           (first (enchiridion.memory.store:query-rows
                                   store "SELECT * FROM episodes WHERE id = 2"))))
                 (before (enchiridion.memory::generation-row store generation)))
            (multiple-value-bind (assertions events) (test-deriver store episode)
              (dotimes (i 2)
                (declare (ignorable i))
                (let ((replay (enchiridion.memory::apply-derivation
                               store episode generation "episodic-1" 500 assertions events)))
                  (ng (getf replay :applied))
                  (ok (zerop (getf replay :assertions)))
                  (ok (zerop (getf replay :closed))))))
            (ok (equal before (enchiridion.memory::generation-row store generation)))
            (ok (= 4 (enchiridion.memory.store:field before "writes")))
            (ok (= 2 (enchiridion.memory.store:field before "episodes_derived")))
            (ok (= 21 (enchiridion.memory.store:field before "tokens_used")))))))))

(deftest a-conflict-insert-is-rolled-back-with-its-episode ()
  (with-store (store directory)
    (let ((enchiridion.memory:*assertion-deriver*
            (lambda (store episode)
              (values (nth-value 0 (test-deriver store episode)) nil))))
      (write-body store "alpha is beta")
      (write-body store "alpha is gamma")
      (let ((generation (getf (enchiridion.memory:build-candidate store :limit 1)
                             :generation-id)))
        (enchiridion.memory.store:exec
         store "CREATE TRIGGER fail_mark BEFORE INSERT ON generation_derivations
                BEGIN SELECT RAISE(ABORT, 'injected mark failure'); END")
        (ok (handler-case
                (progn (enchiridion.memory:build-candidate store :limit 1) nil)
              (error () t)))
        (ng (enchiridion.memory.store:query-rows store "SELECT * FROM conflicts"))
        (ok (= 1 (enchiridion.memory:generation-assertion-count store generation)))
        (enchiridion.memory.store:exec store "DROP TRIGGER fail_mark")
        (let ((report (enchiridion.memory:build-candidate store :limit 1)))
          (ok (= 1 (getf report :assertions)))
          (ok (= 1 (getf report :conflicts))))))))

(deftest two-connections-apply-one-episode-once ()
  ;; The in-process replay test proves the check; this proves the transaction.
  ;; A third connection holds the write lock, so both appliers are blocked at
  ;; BEGIN IMMEDIATE when it commits: one sees an empty derivation and writes,
  ;; the other sees the committed row and reports :APPLIED NIL.
  (with-store (store directory)
    (let ((enchiridion.memory:*assertion-deriver*
            (lambda (store episode)
              (values (nth-value 0 (test-deriver store episode)) nil))))
      (write-body store "alpha is beta")
      (write-body store "alpha is gamma")
      (let* ((generation (getf (enchiridion.memory:build-candidate store :limit 1)
                               :generation-id))
             (path (enchiridion.memory.store:store-path store))
             (second (enchiridion.memory.store:open-store :path path))
             (holder (enchiridion.memory.store:open-store :path path))
             (episode (enchiridion.memory::episode-from-row
                       (first (enchiridion.memory.store:query-rows
                               store "SELECT * FROM episodes WHERE id = 2"))))
             (reports (make-array 2 :initial-element nil))
             (threads nil))
        (unwind-protect
             (multiple-value-bind (assertions events) (test-deriver store episode)
               (enchiridion.memory.store:exec holder "BEGIN IMMEDIATE")
               (setf threads
                     (loop for connection in (list store second)
                           for i from 0
                           collect
                           (let ((connection connection) (i i))
                             (bordeaux-threads:make-thread
                              (lambda ()
                                (setf (aref reports i)
                                      (enchiridion.memory::apply-derivation
                                       connection episode generation
                                       "episodic-1" 500 assertions events)))))))
               (sleep 0.2)
               (enchiridion.memory.store:exec holder "COMMIT")
               (mapc #'bordeaux-threads:join-thread threads)
               (testing "one write and one replay"
                 (ok (= 1 (count-if (lambda (report) (getf report :applied)) reports)))
                 (ok (= 1 (count-if (lambda (report) (not (getf report :applied))) reports))))
               (testing "and the episode exists once in every table"
                 (ok (= 1 (enchiridion.memory.store:field
                           (first (enchiridion.memory.store:query-rows
                                   store "SELECT COUNT(*) AS n FROM assertions
                                           WHERE generation_id = ? AND episode_id = 2"
                                   (list generation)))
                           "n")))
                 (ok (= 1 (enchiridion.memory.store:field
                           (first (enchiridion.memory.store:query-rows
                                   store "SELECT COUNT(*) AS n FROM generation_derivations
                                           WHERE generation_id = ? AND episode_id = 2"
                                   (list generation)))
                           "n"))))
               (testing "and the counters counted the episode once"
                 ;; WRITES counts rows, so episode 2's assertion and the
                 ;; conflict it opens with episode 1 are two writes by one
                 ;; application. The derivation count is what a double apply
                 ;; would double, and it is 2.
                 (let ((row (enchiridion.memory::generation-row store generation)))
                   (ok (= 3 (enchiridion.memory.store:field row "writes")))
                   (ok (= 2 (enchiridion.memory.store:field row "episodes_derived")))
                   (ok (= 2 (enchiridion.memory.store:field row "to_episode"))))))
          (ignore-errors (enchiridion.memory.store:close-store second))
          (ignore-errors (enchiridion.memory.store:close-store holder)))))))

(deftest export-session-filters-and-round-trips-with-import
  (with-store (store directory)
    (let ((id1 (enchiridion.memory.store:turn-row-id
                (enchiridion.memory.store:record-turn
                 store :session "s1" :role "user" :body "where is the key"
                       :ts (+ 1700000000 enchiridion.memory::+unix-epoch+))))
          (id2 (enchiridion.memory.store:turn-row-id
                (enchiridion.memory.store:record-turn
                 store :session "s1" :role "assistant" :body "checking"
                       :final-p 0
                       :ts (+ 1700000001 enchiridion.memory::+unix-epoch+))))
          (id3 (enchiridion.memory.store:turn-row-id
                (enchiridion.memory.store:record-turn
                 store :session "s1" :role "tool" :body "vault/ops"
                       :ts (+ 1700000002 enchiridion.memory::+unix-epoch+))))
          (id4 (enchiridion.memory.store:turn-row-id
                (enchiridion.memory.store:record-turn
                 store :session "s1" :role "assistant" :body "in vault under ops"
                       :final-p t
                       :ts (+ 1700000003 enchiridion.memory::+unix-epoch+))))
          (id5 (enchiridion.memory.store:turn-row-id
                (enchiridion.memory.store:record-turn
                 store :session "s1" :role "user" :body "sleep note"
                       :channel :sleep
                       :ts (+ 1700000004 enchiridion.memory::+unix-epoch+))))
          (id6 (enchiridion.memory.store:turn-row-id
                (enchiridion.memory.store:record-turn
                 store :session "s1" :role "user" :body "after boundary"
                       :ts (+ 1700000005 enchiridion.memory::+unix-epoch+)))))
      (declare (ignore id2 id3 id6))
      (testing "missing session and bad boundary return structured errors"
        (let ((no-sess (enchiridion.memory:export-session store "missing")))
          (ok (not (getf no-sess :ok)))
          (ok (eq :no-session (getf no-sess :reason))))
        (let ((bad-ep (enchiridion.memory:export-session store "s1" :up-to 99999)))
          (ok (not (getf bad-ep :ok)))
          (ok (eq :missing-episode (getf bad-ep :reason)))))
      (testing "dry run counts kept, dropped, excluded, and later rows"
        (let ((report (enchiridion.memory:export-session
                       store "s1" :up-to id5 :excluded (list id1))))
          (ok (getf report :ok))
          (ok (= 1 (getf report :exported)))
          (ok (= 0 (getf report :user)))
          (ok (= 1 (getf report :assistant)))
          (ok (= 1 (getf report :later)))
          (ok (equal (list id1) (getf report :excluded)))
          (ok (= 1 (cdr (assoc "excluded" (getf report :dropped) :test #'string=))))
          (ok (= 1 (cdr (assoc "tool round" (getf report :dropped) :test #'string=))))
          (ok (= 1 (cdr (assoc "role tool" (getf report :dropped) :test #'string=))))
          (ok (= 1 (cdr (assoc "sleep" (getf report :dropped) :test #'string=))))))
      (testing "exported JSONL round-trips cleanly through import-log"
        (let ((out-path (merge-pathnames "export.jsonl" directory)))
          (with-open-file (out out-path :direction :output :if-exists :supersede
                               :external-format :utf-8)
            (let ((report (enchiridion.memory:export-session
                           store "s1" :up-to id4 :stream out)))
              (ok (getf report :ok))
              (ok (= 2 (getf report :exported)))
              (ok (= 2 (getf report :later)))))
          (let* ((second-path (merge-pathnames "reimport.db" directory))
                 (second (enchiridion.memory.store:open-store :path second-path)))
            (unwind-protect
                 (let ((imported (enchiridion.memory:import-log second out-path)))
                   (ok (= 2 (getf imported :turns)))
                   (ok (= 1 (getf imported :sessions)))
                   (ok (zerop (getf imported :unreadable-lines))))
              (ignore-errors (enchiridion.memory.store:close-store second)))))))))

(deftest replay-generation-scores-probes-and-rejects-live
  (with-t2-world (store directory)
    (say store "user" "rotate key alpha-7")
    (say store "assistant" "rotated key alpha-7")
    (let ((candidate (enchiridion.memory:start-candidate store))
          (probes-path (merge-pathnames "probes.tsv" directory)))
      (with-open-file (out probes-path :direction :output :if-exists :supersede
                           :external-format :utf-8)
        (write-line "# comment line" out)
        (write-line "" out)
        (format out "s1~Ccli~Crotate key~Calpha-7~%" #\Tab #\Tab #\Tab))
      (let ((probes (enchiridion.memory:read-replay-probes probes-path)))
        (ok (= 1 (length probes)))
        (ok (string= "alpha-7" (getf (first probes) :evidence)))
        (let ((report (enchiridion.memory:replay-generation
                       store candidate :budget 2000 :probes probes)))
          (ok (getf report :replayed))
          (ok (= 1 (getf report :tasks)))
          (ok (eq :evidence (getf report :metric)))
          (ok (= 2000 (getf report :budget)))
          (ok (= candidate (getf report :candidate)))
          (ok (numberp (getf (getf report :vs-live) :delta)))))
      (testing "rejects replaying the live generation against itself"
        (ok (handler-case
                (progn (enchiridion.memory:replay-generation
                        store (enchiridion.memory:live-generation-id store))
                       nil)
              (enchiridion.errors:configuration-error () t)))))))

(deftest derive-chunk-partial-truncation-falls-back-for-missing-episodes ()
  (with-store (store directory)
    (write-body store "fact-1 is alpha")
    (write-body store "fact-2 is beta")
    (let* ((ep3 (write-body store "fact-3 is gamma"))
           (ep4 (write-body store "fact-4 is delta"))
           (fallback-ids '())
           (single (lambda (s ep)
                     (declare (ignore s))
                     (push (enchiridion.memory:episode-id ep) fallback-ids)
                     (incf enchiridion.memory::*derivation-tokens* 20)
                     (incf enchiridion.memory::*derivation-cost* 40)
                     (values (list (simple-assertion
                                    ep
                                    (format nil "fact-~D" (enchiridion.memory:episode-id ep))
                                    "is"
                                    "fallback"))
                             nil)))
           (batch (lambda (s eps)
                    (declare (ignore s))
                    (incf enchiridion.memory::*derivation-tokens* 100)
                    (incf enchiridion.memory::*derivation-cost* 200)
                    (let ((by-id (make-hash-table)))
                      ;; Only episodes 1 and 2 parsed before reply truncation.
                      (dolist (ep (subseq eps 0 2))
                        (setf (gethash (enchiridion.memory:episode-id ep) by-id)
                              (list (simple-assertion
                                     ep
                                     (format nil "fact-~D" (enchiridion.memory:episode-id ep))
                                     "is"
                                     "batched"))))
                      (values by-id t))))
           (enchiridion.memory:*assertion-deriver* single)
           (enchiridion.memory:*batch-assertion-deriver* batch)
           (enchiridion.memory::*batch-assertion-deriver-for* single)
           (enchiridion.memory:*t2-deriver-batch-size* 4)
           (enchiridion.memory:*t2-deriver-batch-chars* 12000)
           (enchiridion.memory:*t2-deriver-concurrency* 1))
      (let ((report (enchiridion.memory:build-candidate store :limit 10)))
        (ok (= 4 (getf report :processed)))
        (ok (= 4 (getf report :assertions)))
        (ok (zerop (getf report :skipped)))
        (ok (eq :candidate (getf report :status)))
        ;; Only trailing episodes 3 and 4 fell back to single-episode derivation.
        (ok (equal (list (enchiridion.memory:episode-id ep3)
                         (enchiridion.memory:episode-id ep4))
                   (sort fallback-ids #'<)))
        (ok (= 140 (getf report :tokens))))
      ;; Verify usage-table fallback in t2-observed-episode-cost divides by batch size.
      (let ((enchiridion.memory:*t2-deriver-batch-size* 4))
        (loop repeat 10 do
          (enchiridion.memory.store:record-usage
           store :session "t2" :model "m" :input 2000 :output 500 :channel :t2))
        ;; Each call has cost = 2000 + 4*500 = 4000; 10 calls * 4 batch = 40 episodes =>
        ;; 40000 / 40 * 5/4 = 1250.
        (ok (= 1250 (enchiridion.memory::t2-observed-episode-cost store)))))))

(deftest build-candidate-commits-waves-and-stops-cleanly-on-cancel ()
  (with-store (store directory)
    (let* ((calls 0)
           (cancelled nil)
           (phases '())
           (enchiridion.memory:*t2-deriver-concurrency* 1)
           (enchiridion.memory:*t2-deriver-batch-size* 1)
           (enchiridion.memory:*assertion-deriver*
             (lambda (st ep)
               (declare (ignore st))
               (incf calls)
               (when (= calls 2)
                 (setf cancelled t))
               (when enchiridion.memory::*derivation-tokens*
                 (incf enchiridion.memory::*derivation-tokens* 25))
               (let ((body (enchiridion.memory:episode-body ep)))
                 (list (enchiridion.memory:make-assertion
                        :subject "fact" :relation "says" :object body
                        :episode-id (enchiridion.memory:episode-id ep)
                        :span-start 0 :span-end (length body)))))))
      (dotimes (i 5)
        (enchiridion.memory.store:record-turn
         store :channel :cli :session "s" :body (format nil "record ~D" i)))
      (let ((report (enchiridion.memory:build-candidate
                     store
                     :limit 5
                     :wave-size 2
                     :cancel-p (lambda () cancelled)
                     :on-progress (lambda (p) (push (getf p :phase) phases)))))
        (ok (getf report :built))
        (ok (getf report :cancelled))
        (ok (eq :building (getf report :status)))
        (ok (= 2 (getf report :processed)))
        (ok (= 3 (getf report :remaining)))
        (ok (= 50 (getf report :tokens)))
        (ok (member :deriving phases))
        ;; Lease was released cleanly so a resumed build can finish immediately.
        (let ((resumed (enchiridion.memory:build-candidate store :limit 5 :wave-size 2)))
          (ok (getf resumed :built))
          (ng (getf resumed :cancelled))
          (ok (eq :candidate (getf resumed :status)))
          (ok (= 3 (getf resumed :processed)))
          (ok (zerop (getf resumed :remaining))))))))

(deftest build-candidate-yields-while-chat-is-busy-and-reports-progress ()
  (with-store (store directory)
    (let* ((busy-checks 0)
           (phases '())
           (enchiridion.memory:*t2-deriver-concurrency* 1)
           (enchiridion.memory:*t2-deriver-batch-size* 1)
           (enchiridion.memory:*assertion-deriver*
             (lambda (st ep)
               (declare (ignore st ep))
               '())))
      (enchiridion.memory.store:record-turn store :channel :cli :session "s" :body "one")
      (let ((report (enchiridion.memory:build-candidate
                     store
                     :limit 1
                     :wave-size 1
                     :yield-sleep 0.01
                     :yield-p (lambda ()
                                (incf busy-checks)
                                (= busy-checks 1))
                     :on-progress (lambda (p) (push (getf p :phase) phases)))))
        (ok (getf report :built))
        (ok (eq :candidate (getf report :status)))
        (ok (>= busy-checks 2))
        (ok (member :waiting-for-chat phases))
        (ok (member :deriving phases))))))

(deftest scorer-errors-are-unavailable-not-zero-scores ()
  (with-store (store directory)
    (enchiridion.memory.store:record-turn
     store :session "s" :role "user" :body "alpha beta")
    (let ((arm (enchiridion.memory:run-arm
                store "candidate" (list (list :name "task-1" :cue "alpha"))
                (lambda (&rest arguments)
                  (declare (ignore arguments))
                  (error "transient scorer failure"))
                :generation-id 7)))
      (ok (zerop (getf arm :n)))
      (ok (null (getf arm :outcomes)))
      (ok (plusp (getf arm :errors)))
      (ok (getf arm :unavailable-p))
      (testing "no score row is recorded for an unavailable scorer"
        (ok (zerop (count-rows
                    store "SELECT COUNT(*) AS n FROM gate_log
                           WHERE metric = 'outcome' AND value = 0.0")))
        (ok (zerop (count-rows
                    store "SELECT COUNT(*) AS n FROM gate_log")))))))

(deftest a-transient-scorer-failure-does-not-quarantine-a-candidate ()
  (with-gate-world (store directory generation)
    (let ((report (enchiridion.memory:gate-candidate
                   store generation :canaries (passing-canaries)
                   :scorer (lambda (&rest arguments)
                             (declare (ignore arguments))
                             (error "transient scorer failure")))))
      (ng (getf report :promoted))
      (ok (eq :unavailable (getf report :reason)))
      (ok (string= "candidate" (status-of store generation)))
      (ok (equal "error"
                 (enchiridion.memory.store:field
                  (first (enchiridion.memory.store:query-rows
                          store "SELECT result FROM generation_checks
                                  WHERE generation_id = ? AND kind = 'utility'"
                          (list generation)))
                  "result")))
      (ok (string= ""
                   (enchiridion.memory.store:field
                    (first (enchiridion.memory.store:query-rows
                            store "SELECT promotion_result FROM generations WHERE id = ?"
                            (list generation)))
                    "promotion_result"))))))

(deftest adopting-a-quarantined-generation-preserves-the-reason ()
  (with-gate-world (store directory generation)
    (enchiridion.memory:gate-candidate store generation :canaries '())
    (ok (string= "quarantined" (status-of store generation)))
    (ok (string= "canary"
                 (enchiridion.memory.store:field
                  (first (enchiridion.memory.store:query-rows
                          store "SELECT quarantine_reason FROM generations WHERE id = ?"
                          (list generation)))
                  "quarantine_reason")))
    (let ((report (enchiridion.memory:adopt-generation store generation)))
      (ok (getf report :promoted))
      (ok (string= "canary (operator override)"
                   (enchiridion.memory.store:field
                    (first (enchiridion.memory.store:query-rows
                            store "SELECT quarantine_reason FROM generations WHERE id = ?"
                            (list generation)))
                    "quarantine_reason"))))))

(deftest imported-turns-commit-in-bounded-batches ()
  (with-store (store directory)
    (let ((path (merge-pathnames "import.jsonl" directory))
          (enchiridion.memory::+import-log-batch-size+ 2))
      (with-open-file (stream path :direction :output
                                   :if-exists :supersede
                                   :if-does-not-exist :create)
        (dotimes (i 5)
          (write-line
           (format nil "{\"session\":\"imp\",\"role\":\"user\",\"content\":\"turn ~D\"}"
                   i)
           stream)))
      (let ((report (enchiridion.memory:import-log store path :now 4000000000)))
        (ok (= 5 (getf report :turns)))
        (ok (= 1 (getf report :sessions)))
        (ok (= 5 (count-rows
                  store "SELECT COUNT(*) AS n FROM episodes WHERE session = 'imp'")))
        (testing "imported turns carry import provenance and lower authority"
          (ok (zerop (count-rows
                      store "SELECT COUNT(*) AS n FROM episodes
                             WHERE session = 'imp'
                               AND (provenance <> 'import' OR authority >= 5)"))))))))

(deftest deferred-post-utility-remains-unchecked-and-does-not-penalize-precision ()
  (with-store (store dir)
    (ok dir)
    (let ((now 4000000000))
      (enchiridion.memory.store:exec
       store "INSERT INTO generations (id, number, status, created_ts, promoted_ts)
              VALUES (1, 1, 'live', ?, ?)" (list now now))
      (enchiridion.memory.store:exec
       store "INSERT INTO generation_checks (generation_id, kind, result, ts)
              VALUES (1, 'post-canary', 'pass', ?)" (list now))
      (enchiridion.memory.store:exec
       store "INSERT INTO generation_checks (generation_id, kind, result, ts)
              VALUES (1, 'post-utility', 'error', ?)" (list now))
      (ok (enchiridion.memory::live-unchecked-p store 1))
      (let ((prec (enchiridion.memory::promotion-precision store)))
        (ok (zerop (getf prec :checked)))
        (ok (zerop (getf prec :passed))))
      ;; Once a decisive pass arrives on retry, it is checked and passes precision.
      (enchiridion.memory.store:exec
       store "INSERT INTO generation_checks (generation_id, kind, result, ts)
              VALUES (1, 'post-utility', 'pass', ?)" (list (+ now 60)))
      (ng (enchiridion.memory::live-unchecked-p store 1))
      (let ((prec (enchiridion.memory::promotion-precision store)))
        (ok (= 1 (getf prec :checked)))
        (ok (= 1 (getf prec :passed)))
        (ok (= 1 (getf prec :precision)))))))
