(defpackage #:enchiridion-sim-test
  (:use #:cl)
  (:import-from #:rove #:deftest #:ok #:ng #:testing)
  (:export #:run))

(in-package #:enchiridion-sim-test)

(defun scratch-store ()
  "Return a fresh store and its directory."
  (let* ((directory (uiop:ensure-directory-pathname
                     (merge-pathnames
                      (format nil "enchiridion-sim-test-~D/"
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

(deftest sim-problem-and-attempt-lifecycle ()
  (with-store (store directory)
    (ok (pathnamep directory))
    (let* ((a1 (enchiridion.memory:record-sim-attempt
                store "premature-stop"
                :category "control"
                :summary "Agent stops before running tests"
                :target-kind "hook"
                :change-ref "hook-1"
                :rationale "Add pre-stop test reminder"
                :predicted-outcome "Reduce premature stops by 50%"
                :model "test-model"
                :channel "cli"))
           (problems (enchiridion.memory:sim-problems store))
           (attempts (enchiridion.memory:sim-attempts store :problem-slug "premature-stop")))
      (ok (integerp a1))
      (ok (= 1 (length problems)))
      (ok (string= "premature-stop"
                   (enchiridion.memory.store:field (first problems) "slug")))
      (ok (= 1 (length attempts)))
      (ok (string= "pending"
                   (enchiridion.memory.store:field (first attempts) "verdict")))
      (ok (enchiridion.memory:resolve-sim-attempt
           store a1
           :observed-outcome "Premature stops dropped to 0"
           :verdict "accepted"
           :problem-status "resolved"))
      (let* ((updated-attempts (enchiridion.memory:sim-attempts store :problem-slug "premature-stop"))
             (updated-problems (enchiridion.memory:sim-problems store :status "resolved"))
             (ctx (enchiridion.memory:format-sim-context store)))
        (ok (string= "accepted"
                     (enchiridion.memory.store:field (first updated-attempts) "verdict")))
        (ok (= 1 (length updated-problems)))
        (ok (and (stringp ctx) (search "premature-stop" ctx) (search "accepted" ctx)))))))

(deftest sim-records-adaptation-and-prompts-include-sim ()
  (with-store (store directory)
    (let ((turn (enchiridion.memory.store:record-turn
                 store :session "default" :role "user"
                 :body "Please keep answers concise and direct."
                 :channel :cli)))
      (let ((res (enchiridion.kernel:adaptation-apply-proposal
                  store directory
                  (list :kind "explicit"
                        :category "style"
                        :text "Keep answers concise and direct."
                        :evidence (list (enchiridion.memory.store:turn-row-id turn))
                        :quote "keep answers concise"))))
        (ok (eq :applied (getf res :status)))
        (let ((attempts (enchiridion.memory:sim-attempts store :problem-slug "adapt-style"))
              (prompt (enchiridion.kernel:adaptation-maintenance-prompt "Base" directory store)))
          (ok (= 1 (length attempts)))
          (ok (string= "accepted"
                       (enchiridion.memory.store:field (first attempts) "verdict")))
          (ok (search "Self-improvement memory" prompt))
          (ok (search "adapt-style" prompt)))))))

(deftest detect-tool-friction-deduplicates-sim-attempts-and-nil-verdict-pending ()
  (with-store (store directory)
    (ok (pathnamep directory))
    (dotimes (i 3)
      (enchiridion.memory.store:record-turn
       store :session "s1" :role "tool" :name "flaky-tool"
       :body (format nil "error: failure ~D" i)))
    (let ((first-run (enchiridion.kernel:detect-tool-friction store :min-failures 3))
          (second-run (enchiridion.kernel:detect-tool-friction store :min-failures 3)))
      (ok (= 1 (length first-run)))
      (ok (= 1 (length second-run)))
      (ok (= 1 (length (enchiridion.memory:sim-attempts
                        store :problem-slug "tool-friction-flaky-tool")))))
    ;; A new failing episode records a new attempt.
    (enchiridion.memory.store:record-turn
     store :session "s1" :role "tool" :name "flaky-tool"
     :body "error: failure 3")
    (enchiridion.kernel:detect-tool-friction store :min-failures 3)
    (ok (= 2 (length (enchiridion.memory:sim-attempts
                      store :problem-slug "tool-friction-flaky-tool"))))
    ;; Explicit :verdict nil normalizes to "pending" with NULL evaluated_ts.
    (let ((attempt-id (enchiridion.memory:record-sim-attempt
                       store "nil-verdict-problem" :verdict nil)))
      (ok (integerp attempt-id))
      (let ((row (first (enchiridion.memory:sim-attempts
                         store :problem-slug "nil-verdict-problem"))))
        (ok (string= "pending" (enchiridion.memory.store:field row "verdict")))
        (ok (null (enchiridion.memory.store:field row "evaluated_ts")))))))

(defun run ()
  (rove:run-suite *package*))
