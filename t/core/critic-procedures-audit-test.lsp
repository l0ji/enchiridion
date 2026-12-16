(defpackage #:enchiridion-critic-procedures-audit-test
  (:use #:cl)
  (:import-from #:rove #:deftest #:ok #:ng #:testing)
  (:export #:run))

(in-package #:enchiridion-critic-procedures-audit-test)

(defun scratch-store ()
  "Return a fresh store and its directory."
  (let* ((directory (uiop:ensure-directory-pathname
                     (merge-pathnames
                      (format nil "enchiridion-phase4-test-~D/"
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

(defun ensure-generation (store)
  (let ((live (enchiridion.memory:live-generation-id store)))
    (if (and (integerp live) (plusp live))
        live
        (progn
          (enchiridion.memory.store:exec
           store
           "INSERT INTO generations (id, number, status, created_ts, promoted_ts) VALUES (1, 1, 'live', 1, 1)")
          (enchiridion.memory.store:exec
           store
           "INSERT OR REPLACE INTO memory_state (id, live_generation_id) VALUES (1, 1)")
          1))))

(deftest critic-rejects-proposal-and-logs-sim
  (testing "adaptation critic rejection blocks write and records critic-rejected in SIM"
    (with-store (store directory)
      (let* ((turn (enchiridion.memory.store:record-turn
                    store :role "user"
                    :body "Always answer in one word."
                    :channel :cli))
             (enchiridion.kernel:*adaptation-critic*
               (lambda (entry current-text store-arg)
                 (declare (ignore entry current-text store-arg))
                 (values nil "conflicts with baseline")))
             (proposal (list :kind "explicit"
                             :category "style"
                             :text "Always answer in one word."
                             :quote "Always answer in one word."
                             :evidence (list (enchiridion.memory.store:turn-row-id turn))))
             (result (enchiridion.kernel:adaptation-apply-proposal
                      store directory proposal)))
        (ok (eq :refused (getf result :status)))
        (ok (search "conflicts" (or (getf result :reason) "")))
        (let ((attempts (remove-if-not
                         (lambda (row)
                           (string= "critic-rejected"
                                    (or (enchiridion.memory.store:field row "verdict") "")))
                         (enchiridion.memory:sim-attempts store))))
          (ok (= 1 (length attempts)))
          (ok (string= "adapt-style"
                       (enchiridion.memory.store:field (first attempts) "problem_slug"))))))))

(deftest procedures-crud-compile-match-outcome
  (testing "procedures support recording, compilation, cue matching, and outcomes"
    (with-store (store directory)
      (progn directory)
      (ensure-generation store)
      (let ((id1 (enchiridion.memory:record-procedure
                  store
                  :name "run-nix-check"
                  :applicable-when "nix build check"
                  :body "Run nix run path:.#check"))
            (id2 (enchiridion.memory:record-procedure
                  store
                  :name "deploy-prod"
                  :applicable-when "kubernetes deploy"
                  :body "Run kubectl apply")))
        (ok (integerp id1))
        (ok (integerp id2))
        (ok (enchiridion.memory:compile-procedure
             store id1 :body "Always run nix run path:.#check before tests."))
        (ok (enchiridion.memory:record-procedure-outcome store id1 t))
        (let ((compiled (enchiridion.memory:matching-procedures
                         store "run nix check" :form "compiled")))
          (ok (= 1 (length compiled)))
          (ok (string= "run-nix-check"
                       (enchiridion.memory.store:field (first compiled) "name")))
          (ok (= 2 (enchiridion.memory.store:field
                    (first compiled) "evidence_count"))))))))

(deftest hash-chained-capture-and-tamper-detection
  (testing "transfer audits hash-chain cleanly and tampering fails verification"
    (with-store (store directory)
      (progn store)
      (let* ((capture-path (merge-pathnames "private/capture.jsonl" directory))
             (enchiridion.memory:*retrieval-capture-p* t)
             (enchiridion.memory::*retrieval-capture-file* capture-path))
        (clrhash enchiridion.memory::*retrieval-capture-last-hashes*)
        (clrhash enchiridion.memory::*retrieval-capture-counts*)
        (ok (enchiridion.memory:record-transfer-audit
             "compaction" "Compacted session 1"
             :id 1 :session "s1" :directory directory :db "memory.db"))
        (ok (enchiridion.memory:record-transfer-audit
             "memory_write" "Promoted generation 2"
             :id 2 :session "s1" :directory directory :db "memory.db"))
        (ok (enchiridion.memory:flush-retrieval-captures :timeout 5))
        (multiple-value-bind (ok-p count)
            (enchiridion.memory:verify-capture-chain capture-path)
          (ok ok-p)
          (ok (= 2 count)))
        ;; Tamper with line 2's text field without updating entry_hash.
        (let* ((lines (uiop:read-file-lines capture-path))
               (obj (com.inuoe.jzon:parse (second lines))))
          (setf (gethash "text" obj) "Tampered payload")
          (with-open-file (out capture-path :direction :output
                                            :if-exists :supersede
                                            :external-format :utf-8)
            (write-line (first lines) out)
            (write-line (com.inuoe.jzon:stringify obj) out))
          (multiple-value-bind (ok-p bad-line)
              (enchiridion.memory:verify-capture-chain capture-path)
            (ng ok-p)
            (ok (eql 2 bad-line)))
          ;; Restore valid file, then tamper with provenance and authority metadata.
          (with-open-file (out capture-path :direction :output
                                            :if-exists :supersede
                                            :external-format :utf-8)
            (write-line (first lines) out)
            (write-line (second lines) out))
          (let ((prov-obj (com.inuoe.jzon:parse (second lines))))
            (setf (gethash "provenance" prov-obj) "untrusted")
            (with-open-file (out capture-path :direction :output
                                              :if-exists :supersede
                                              :external-format :utf-8)
              (write-line (first lines) out)
              (write-line (com.inuoe.jzon:stringify prov-obj) out))
            (multiple-value-bind (ok-p bad-line)
                (enchiridion.memory:verify-capture-chain capture-path)
              (ng ok-p)
              (ok (eql 2 bad-line))))
          (let ((auth-obj (com.inuoe.jzon:parse (second lines))))
            (setf (gethash "authority" auth-obj) 9)
            (with-open-file (out capture-path :direction :output
                                              :if-exists :supersede
                                              :external-format :utf-8)
              (write-line (first lines) out)
              (write-line (com.inuoe.jzon:stringify auth-obj) out))
            (multiple-value-bind (ok-p bad-line)
                (enchiridion.memory:verify-capture-chain capture-path)
              (ng ok-p)
              (ok (eql 2 bad-line)))))))))

(deftest hash-chain-survives-restart-with-large-last-line
  (testing "clearing hash cache with a >8 KiB last line preserves hash-chain continuity"
    (with-store (store directory)
      (progn store)
      (let* ((capture-path (merge-pathnames "private/large-capture.jsonl" directory))
             (enchiridion.memory:*retrieval-capture-p* t)
             (enchiridion.memory::*retrieval-capture-file* capture-path)
             (large-payload (make-string 12000 :initial-element #\a)))
        (clrhash enchiridion.memory::*retrieval-capture-last-hashes*)
        (clrhash enchiridion.memory::*retrieval-capture-counts*)
        (ok (enchiridion.memory:record-transfer-audit
             "compaction" large-payload
             :id 1 :session "s1" :directory directory :db "memory.db"))
        (ok (enchiridion.memory:flush-retrieval-captures :timeout 5))
        ;; Simulate process restart by clearing the in-memory caches.
        (clrhash enchiridion.memory::*retrieval-capture-last-hashes*)
        (clrhash enchiridion.memory::*retrieval-capture-counts*)
        (ok (enchiridion.memory:record-transfer-audit
             "memory_write" "After restart"
             :id 2 :session "s1" :directory directory :db "memory.db"))
        (ok (enchiridion.memory:flush-retrieval-captures :timeout 5))
        (multiple-value-bind (ok-p count)
            (enchiridion.memory:verify-capture-chain capture-path)
          (ok ok-p)
          (ok (= 2 count)))
        (let* ((lines (uiop:read-file-lines capture-path))
               (first-obj (com.inuoe.jzon:parse (first lines)))
               (second-obj (com.inuoe.jzon:parse (second lines))))
          (ok (string= (gethash "entry_hash" first-obj)
                       (gethash "prev_hash" second-obj))))))))

(defstruct (critic-fake-backend (:constructor make-critic-fake-backend))
  (seen-deadline nil))

(defmethod enchiridion.llm:complete ((backend critic-fake-backend) messages
                                     &key model tools budget)
  (declare (ignore messages tools budget))
  (setf (critic-fake-backend-seen-deadline backend)
        enchiridion.llm:*http-deadline-limit-seconds*)
  (enchiridion.llm::%make-completion
   :text "APPROVED"
   :model (or model "critic-fake")
   :input-tokens 42
   :output-tokens 7))

(defmethod enchiridion.llm:model-capabilities ((backend critic-fake-backend))
  (declare (ignore backend))
  '(:tools nil))

(defmethod enchiridion.llm:backend-name ((backend critic-fake-backend))
  (declare (ignore backend))
  "critic-fake")

(deftest model-adaptation-critic-binds-deadline-and-records-usage
  (testing "make-model-adaptation-critic enforces HTTP deadline and records token usage"
    (with-store (store directory)
      (progn directory)
      (let* ((backend (make-critic-fake-backend))
             (critic (enchiridion.kernel:make-model-adaptation-critic
                      backend :model "critic-model" :deadline-seconds 25)))
        (multiple-value-bind (ok-p reason)
            (funcall critic
                     '(:kind "explicit" :category "style" :text "Be concise.")
                     ""
                     store)
          (ok ok-p)
          (ng reason)
          (ok (eql 25 (critic-fake-backend-seen-deadline backend)))
          (let ((usage (enchiridion.memory.store:usage-rows store)))
            (ok (= 1 (length usage)))
            (ok (= 42 (enchiridion.memory.store:field (first usage) "input")))
            (ok (= 7 (enchiridion.memory.store:field (first usage) "output")))))))))

(defun run ()
  (rove:run-suite *package*))
