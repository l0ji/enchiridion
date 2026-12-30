;;;; sleep-test.lsp --- The heartbeat, the sleep agent, and compaction.
;;;;
;;;; The backend here is a fake that counts its calls, because most of what
;;;; this file tests is what a tick does NOT do: no model call for an empty
;;;; queue, none past a spent cap, none while bootstrap still owns the seed
;;;; files. A tick that quietly spends money is the failure worth a test.

(defpackage #:enchiridion-sleep-test
  (:use #:cl)
  (:import-from #:rove #:deftest #:ok #:ng #:testing)
  (:export #:run))

(in-package #:enchiridion-sleep-test)

(defstruct (counting-backend (:constructor make-counting-backend))
  (calls 0 :type integer)
  (reply "done" :type string)
  (fail-p nil :type boolean)
  ;; How many answers ask for a tool before the backend settles on TEXT. It
  ;; is how a test gets a multi-round pass, which is the only shape that can
  ;; overspend a tick cap between requests.
  (tool-rounds 0 :type integer)
  (last-prompt "" :type string))

(defmethod enchiridion.llm:complete ((backend counting-backend) messages
                                     &key model tools budget)
  (declare (ignore model tools budget))
  (incf (counting-backend-calls backend))
  (let ((user (find "user" messages :key #'enchiridion.llm:message-role
                                    :test #'string= :from-end t)))
    (when user
      (setf (counting-backend-last-prompt backend)
            (enchiridion.llm:message-content user))))
  (when (counting-backend-fail-p backend)
    (error 'enchiridion.errors:backend-error :backend "counting"))
  (if (plusp (counting-backend-tool-rounds backend))
      (progn
        (decf (counting-backend-tool-rounds backend))
        (enchiridion.llm::%make-completion
         :text ""
         :model "counting-model"
         :input-tokens 11
         :output-tokens 5
         :stop-reason "tool_calls"
         :tool-calls (list (enchiridion.llm::%make-tool-call
                            :id (format nil "call-~D"
                                        (counting-backend-calls backend))
                            :name "no_such_tool"
                            :arguments "{}"))))
      (enchiridion.llm::%make-completion
       :text (counting-backend-reply backend)
       :model "counting-model"
       :input-tokens 11
       :output-tokens 5)))

(defmethod enchiridion.llm:model-capabilities ((backend counting-backend))
  (declare (ignore backend))
  '(:tools nil))

(defmethod enchiridion.llm:backend-name ((backend counting-backend))
  (declare (ignore backend))
  "counting")

(defun scratch-directory ()
  "Return a fresh directory under the directory this build may write."
  (uiop:ensure-directory-pathname
   (merge-pathnames
    (format nil "enchiridion-sleep-test-~D/" (random most-positive-fixnum))
    (uiop:ensure-directory-pathname *default-pathname-defaults*))))

(defmacro with-scratch-world ((store supervisor &key (config nil)) &body body)
  "Bind STORE to a scratch store and SUPERVISOR to a supervisor over it.
The supervisor carries one counting agent, so a tick's model calls are
countable from the test."
  `(let* ((directory (scratch-directory))
          (,store (enchiridion.memory.store:open-store
                   :path (merge-pathnames "memory.db" directory)))
          (agent (enchiridion.kernel:make-agent
                  :backend (make-counting-backend)
                  :directory (namestring directory)
                  :budget '(:max-tokens-per-tick 4000 :max-tokens-per-day 400000)
                  :store ,store))
          (session (enchiridion.kernel:make-session :agent agent))
          (,supervisor (enchiridion.supervisor:make-supervisor
                        :directory (namestring directory)
                        :run-directory (namestring (merge-pathnames "run/" directory))
                        :store ,store
                        :agent agent
                        :session session
                        :config ,config
                        :tick-function #'enchiridion.kernel:heartbeat)))
     ;; IGNORABLE and not IGNORE: a test that only wants the store, or only the
     ;; supervisor, is a normal test, and the binding the macro makes is not a
     ;; variable the test has to use to be correct.
     (declare (ignorable ,store ,supervisor))
     (unwind-protect
          (progn ,@body)
       (ignore-errors (enchiridion.memory.store:close-store ,store))
       (uiop:delete-directory-tree directory
                                   :validate t
                                   :if-does-not-exist :ignore))))

(defun agent-of (supervisor)
  "Return the agent the supervisor owns."
  (enchiridion.supervisor:supervisor-agent supervisor))

(defun backend-of (supervisor)
  "Return the counting backend behind the supervisor's agent."
  (enchiridion.kernel:agent-backend (agent-of supervisor)))

(defun calls-made (supervisor)
  "Return how many model calls the supervisor's agent has made."
  (counting-backend-calls (backend-of supervisor)))

(defun store-of (supervisor)
  "Return the store the supervisor owns."
  (enchiridion.supervisor:supervisor-store supervisor))

;;;; Tasks.

(deftest the-task-queue-is-the-store-under-another-name ()
  (with-scratch-world (store supervisor)
    (let ((first (enchiridion.kernel:enqueue-task store "write the guide"))
          (second (enchiridion.kernel:enqueue-task store "read the journal")))
      (ok (= 2 (enchiridion.kernel:task-queue-length store)))
      (ok (string= "write the guide"
                   (enchiridion.memory.store:task-row-body
                    (first (enchiridion.kernel:task-queue store)))))
      (testing "a claimed task is running, not done"
        (let ((claimed (enchiridion.kernel:dequeue-task store)))
          (ok (string= "write the guide"
                       (enchiridion.memory.store:task-row-body claimed)))
          (ok (eq :running (enchiridion.memory.store:task-row-status claimed)))
          (ok (= 1 (enchiridion.kernel:task-queue-length store)))))
      (testing "and only the running one can be finished"
        (ok (enchiridion.memory.store:complete-task
             store (enchiridion.memory.store:task-row-id first)))
        (ok (= 1 (enchiridion.memory.store:count-tasks store :status :done)))
        (ok (string= "read the journal"
                     (enchiridion.memory.store:task-row-body second)))))))

(deftest a-task-left-running-by-a-dead-process-is-failed ()
  (with-scratch-world (store supervisor)
    (enchiridion.kernel:enqueue-task store "unfinished business")
    (enchiridion.kernel:dequeue-task store)
    (ok (= 1 (enchiridion.memory.store:count-tasks store :status :running)))
    (let ((report (enchiridion.kernel:heartbeat supervisor)))
      (ok (getf report :ok-p))
      (ok (search "interrupted" (getf report :report))))
    (testing "the row says failed rather than in progress"
      (ok (= 1 (enchiridion.memory.store:count-tasks store :status :failed)))
      (ok (zerop (enchiridion.memory.store:count-tasks store :status :running))))))

;;;; The sleep agent.

(deftest the-sleep-agent-owns-the-identity-files ()
  (let ((agent (enchiridion.kernel:sleep-agent
                :backend (make-counting-backend)
                :directory nil)))
    (dolist (block (enchiridion.kernel:agent-blocks agent))
      (case (enchiridion.memory:block-label block)
        ((:persona :operator :world)
         (testing (format nil "~A is writable for the sleep agent"
                          (enchiridion.memory:block-label block))
           (ok (enchiridion.memory:block-writable-p block))))
        (:adapt
         (testing "the adaptation block stays harness-owned"
           (ng (enchiridion.memory:block-writable-p block))))
        (t
         (testing (format nil "~A stays a harness block"
                          (enchiridion.memory:block-label block))
           (ok (enchiridion.memory:block-writable-p block))))))
    (testing "and the operator's agent does not own them"
      (let ((primary (enchiridion.kernel:make-agent :backend (make-counting-backend))))
        (dolist (block (enchiridion.kernel:agent-blocks primary))
          (when (member (enchiridion.memory:block-label block)
                        '(:persona :operator :world :adapt)
                        :test #'eq)
            (ng (enchiridion.memory:block-writable-p block))))))))

(deftest sleep-inherits-the-interactive-tool-round-limit ()
  (let* ((agent (enchiridion.kernel:make-agent :tool-rounds 128))
         (sleep (enchiridion.kernel::sleep-pass-agent agent nil nil)))
    (ok (= 128 (enchiridion.kernel::agent-tool-rounds sleep)))))

(deftest the-tick-agents-share-the-operator-lock ()
  (with-scratch-world (store supervisor)
    (let* ((agent (agent-of supervisor))
           (sleep (enchiridion.kernel::sleep-pass-agent agent nil store))
           (compactor (enchiridion.kernel::compactor-agent agent))
           (lock (enchiridion.kernel::agent-lock agent)))
      (testing "the constructors pass the operator's lock, not a fresh one"
        (ok (eq lock (enchiridion.kernel::agent-lock sleep)))
        (ok (eq lock (enchiridion.kernel::agent-lock compactor))))
      (testing "and a turn on either is busy while the operator's turn holds it"
        (let ((held (bordeaux-threads:make-semaphore :count 0))
              (release (bordeaux-threads:make-semaphore :count 0))
              (holder nil))
          (setf holder
                (bordeaux-threads:make-thread
                 (lambda ()
                   (bordeaux-threads:acquire-lock lock t)
                   (bordeaux-threads:signal-semaphore held)
                   (bordeaux-threads:wait-on-semaphore release)
                   (bordeaux-threads:release-lock lock))
                 :name "enchiridion sleep test holder"))
          (bordeaux-threads:wait-on-semaphore held)
          (unwind-protect
               (dolist (other (list sleep compactor))
                 (ok (handler-case
                         (progn (enchiridion.kernel:run-turn other "hello"
                                                             :block-p nil)
                                nil)
                       (enchiridion.errors:turn-busy () t))))
            (bordeaux-threads:signal-semaphore release)
            (bordeaux-threads:join-thread holder)))))))

(deftest a-pass-with-a-task-runs-one-turn-and-completes-it ()
  (with-scratch-world (store supervisor)
    (let* ((queued (enchiridion.kernel:enqueue-task store "say hello"))
           (task (enchiridion.kernel:dequeue-task store))
           (agent (agent-of supervisor))
           (result (enchiridion.kernel:run-sleep-pass agent store :task task)))
      (declare (ignore queued))
      (ok (getf result :ran-p))
      (ok (eq :done (getf result :status)))
      (ok (eql (enchiridion.memory.store:task-row-id task) (getf result :task-id)))
      (ok (= 1 (calls-made supervisor)))
      (testing "the task is done and nothing is left running"
        (ok (= 1 (enchiridion.memory.store:count-tasks store :status :done)))
        (ok (zerop (enchiridion.memory.store:count-tasks store :status :running))))
      (testing "and the transcript names the sleep channel"
        (let ((row (first (enchiridion.memory.store:recent-turns store :limit 1))))
          (ok row)
          (ok (eq :sleep (enchiridion.memory.store:turn-row-channel row))))))))

(deftest a-pass-that-fails-marks-the-task-failed ()
  (with-scratch-world (store supervisor)
    (enchiridion.kernel:enqueue-task store "do the impossible")
    (let* ((task (enchiridion.kernel:dequeue-task store))
           (agent (agent-of supervisor)))
      (setf (counting-backend-fail-p (backend-of supervisor)) t)
      (let ((result (enchiridion.kernel:run-sleep-pass agent store :task task)))
        (ok (eq :failed (getf result :status)))
        (ok (search "counting" (getf result :note))))
      (testing "the row says failed rather than done"
        (ok (= 1 (enchiridion.memory.store:count-tasks store :status :failed)))
        (ok (zerop (enchiridion.memory.store:count-tasks store :status :done)))))))

;;;; The tick.

(deftest a-tick-with-no-store-reports-and-does-not-signal ()
  (let ((supervisor (enchiridion.supervisor:make-supervisor
                     :directory (namestring (scratch-directory))
                     :run-directory (namestring (merge-pathnames
                                                 "run/" (scratch-directory))))))
    (let ((report (enchiridion.kernel:heartbeat supervisor)))
      (ok (listp report))
      (ok (search "no memory store" (getf report :report))))))

(deftest an-idle-tick-costs-nothing ()
  (with-scratch-world (store supervisor)
    (let ((report (enchiridion.kernel:heartbeat supervisor)))
      (ok (getf report :ok-p))
      (testing "no queued task and no new turn means no model call"
        (ok (search "idle" (getf report :report)))
        (ok (zerop (calls-made supervisor)))))))

(deftest a-failed-sleep-pass-marks-the-tick-unhealthy ()
  (with-scratch-world (store supervisor)
    (enchiridion.kernel:enqueue-task store "fixture")
    (setf (counting-backend-fail-p (backend-of supervisor)) t)
    (let ((report (enchiridion.kernel:heartbeat supervisor)))
      (ok (not (getf report :ok-p)))
      (ok (search "counting" (getf report :report))))))

(deftest a-tick-drains-one-task-and-writes-the-ledger ()
  (with-scratch-world (store supervisor)
    (enchiridion.kernel:enqueue-task store "write the world file")
    (let ((report (enchiridion.kernel:heartbeat supervisor)))
      (ok (getf report :ok-p))
      (ok (search "done" (getf report :report)))
      (ok (= 1 (calls-made supervisor))))
    (testing "the ledger block carries the spend"
      (let ((ledger (enchiridion.memory.store:ledger-block store)))
        (ok (plusp (length ledger)))
        (ok (search "session in" ledger))
        (ok (<= (length ledger) (enchiridion.memory:default-block-limit :ledger)))))
    (testing "and the queue is empty afterwards"
      (ok (zerop (enchiridion.kernel:task-queue-length store))))))

(deftest a-tick-cap-is-this-tick-and-not-the-process ()
  ;; The cap bounds one pass. Measuring it from a timestamp put a one second
  ;; window around the tick in which an operator's own turn counted as
  ;; unattended spend, and measuring it from the whole in-memory ledger let one
  ;; operator turn disable the sleep agent until the process restarted.
  ;;
  ;; The cap is soft at the first request: a provider reports usage only after
  ;; the call returns, so one request may finish over the cap. What must not
  ;; happen is that its spend carries into the next tick.
  (with-scratch-world (store supervisor)
    (setf (enchiridion.kernel:agent-budget (agent-of supervisor))
          '(:max-tokens-per-tick 10 :max-tokens-per-day 400000))
    (enchiridion.kernel:enqueue-task store "the first task")
    (enchiridion.kernel:enqueue-task store "the second task")
    (let ((first (enchiridion.kernel:heartbeat supervisor)))
      (ok (getf first :ok-p))
      (ok (search "done" (getf first :report)))
      (testing "the one request that was already affordable may overshoot"
        (ok (> (enchiridion.kernel::store-total store) 10))))
    (testing "and the next tick has its own budget"
      (let ((second (enchiridion.kernel:heartbeat supervisor)))
        (ok (getf second :ok-p))
        (ok (search "done" (getf second :report)))))
    (ok (= 2 (calls-made supervisor)))))

(deftest due-compaction-has-first-claim-on-the-tick-cap ()
  ;; Compaction used to run last. A task that made one tool call spent the cap
  ;; first, so compaction was skipped on every tick and the session block went
  ;; stale. A due compaction now runs before T2, embedding, and the sleep
  ;; agent, and the task waits for the next tick.
  (with-scratch-world (store supervisor)
    (dotimes (index 4)
      (enchiridion.memory.store:record-turn
       store :session "operator" :role "user"
       :body (format nil "turn ~D" index)))
    (enchiridion.kernel:enqueue-task store "a task that must wait")
    (setf (enchiridion.kernel:agent-budget (agent-of supervisor))
          '(:max-tokens-per-tick 10 :max-tokens-per-day 400000))
    (let ((first (enchiridion.kernel:heartbeat supervisor)))
      (ok (getf first :ok-p))
      (ok (search "session block was compacted" (getf first :report)))
      (testing "and the sleep agent is the phase the cap stops"
        (ok (search "sleep skipped" (getf first :report)))
        (ok (search "tick cap" (getf first :report))))
      (testing "the task is still waiting, not claimed"
        (ok (= 1 (enchiridion.kernel:task-queue-length store)))
        (ok (zerop (enchiridion.memory.store:count-tasks store :status :running))))
      (ok (= 1 (calls-made supervisor))))
    (testing "the next tick has its own budget and drains the task"
      (let ((second (enchiridion.kernel:heartbeat supervisor)))
        (ok (getf second :ok-p))
        (ok (search "done" (getf second :report))))
      (ok (= 2 (calls-made supervisor))))))

(deftest a-spent-tick-cap-stops-a-pass-between-rounds ()
  ;; A task with tools makes several requests. Checking the budget only before
  ;; the pass let the later rounds spend many times the cap. The pre-request
  ;; hook sees the two rounds' actual usage and refuses the third.
  (with-scratch-world (store supervisor)
    (let ((agent (agent-of supervisor))
          (backend (backend-of supervisor)))
      (setf (enchiridion.kernel:agent-budget agent)
            '(:max-tokens-per-tick 25 :max-tokens-per-day 400000))
      (setf (counting-backend-tool-rounds backend) 10)
      (enchiridion.kernel:enqueue-task store "keep using the tool")
      (let ((report (getf (enchiridion.kernel:heartbeat supervisor) :report)))
        (ok (search "failed" report))
        (ok (search "budget is spent" report))
        (testing "two rounds ran, and the third was refused"
          (ok (= 2 (calls-made supervisor))))
        (testing "the task is failed, not complete, and not retried"
          (ok (= 1 (enchiridion.memory.store:count-tasks store :status :failed)))
          (ok (zerop (enchiridion.memory.store:count-tasks store :status :done)))
          (ok (zerop (enchiridion.memory.store:count-tasks store :status :running)))))
      (testing "and a later tick does not run it again"
        (let ((before (calls-made supervisor)))
          (enchiridion.kernel:heartbeat supervisor)
          (ok (= before (calls-made supervisor)))
          (ok (zerop (enchiridion.kernel:task-queue-length store))))))))

(deftest a-round-the-store-missed-still-counts-against-the-tick ()
  ;; The store and the in-memory ledger are the same spend seen twice. A usage
  ;; write can fail while the call still happened, so the larger recorded
  ;; total is what refuses the next request.
  (with-scratch-world (store supervisor)
    (let ((agent (agent-of supervisor)))
      (setf (enchiridion.kernel:agent-budget agent)
            '(:max-tokens-per-tick 100 :max-tokens-per-day 400000))
      (flet ((record (input)
               (enchiridion.kernel:record-spend
                agent
                (enchiridion.llm::%make-completion
                 :text "spent" :model "counting" :input-tokens input :output-tokens 0)
                :channel :sleep)))
        (record 60)
        (ok (null (enchiridion.kernel::budget-refusal agent store 0 0)))
        (record 60)
        (testing "the second row is only in memory, and the cap still closes"
          (ok (search "tick cap"
                      (enchiridion.kernel::budget-refusal agent store 0 0))))))))

(deftest a-spent-day-cap-stops-the-tick-before-it-spends ()
  (with-scratch-world (store supervisor)
    (setf (enchiridion.kernel:agent-budget (agent-of supervisor))
          '(:max-tokens-per-tick 4000 :max-tokens-per-day 20))
    ;; The day window is the rolling twenty-four hours, so a row written before
    ;; the tick counts, which is the whole point of a day cap.
    (enchiridion.memory.store:record-usage store :model "counting" :input 15 :output 15)
    (enchiridion.kernel:enqueue-task store "a task that must wait")
    (let ((report (enchiridion.kernel:heartbeat supervisor)))
      (ok (search "sleep skipped" (getf report :report)))
      (ok (search "day cap" (getf report :report)))
      (ok (zerop (calls-made supervisor))))
    (testing "and the task is still waiting rather than claimed"
      (ok (= 1 (enchiridion.kernel:task-queue-length store)))
      (ok (zerop (enchiridion.memory.store:count-tasks store :status :running))))))

(deftest an-operator-turn-does-not-spend-the-sleep-budget ()
  ;; The tick cap is about this tick. An operator turn recorded on the same
  ;; agent used to count against it forever, which turned a busy afternoon into
  ;; an agent that never slept again.
  (with-scratch-world (store supervisor)
    (let ((agent (agent-of supervisor)))
      (setf (enchiridion.kernel:agent-budget agent)
            '(:max-tokens-per-tick 50 :max-tokens-per-day 400000))
      (enchiridion.kernel:record-spend
       agent
       (enchiridion.llm::%make-completion :text "operator turn" :model "counting"
                                          :input-tokens 40 :output-tokens 24)
       :channel :http)
      (enchiridion.memory.store:record-usage store :session "operator"
                                                   :model "counting"
                                                   :input 40 :output 24
                                                   :channel :http)
      (enchiridion.kernel:enqueue-task store "a task that must still run")
      (let ((report (enchiridion.kernel:heartbeat supervisor)))
        (ok (getf report :ok-p))
        (ok (search "done" (getf report :report)))
        (ok (= 1 (calls-made supervisor)))))))

(deftest an-oversized-task-body-says-it-was-cut ()
  (with-scratch-world (store supervisor)
    (enchiridion.kernel:enqueue-task store (make-string 9000 :initial-element #\x))
    (let ((report (enchiridion.kernel:heartbeat supervisor)))
      (ok (getf report :ok-p))
      (ok (search "body cut" (getf report :report)))
      (testing "and the row still holds the whole body"
        (ok (= 9000 (length (enchiridion.memory.store:task-row-body
                             (first (enchiridion.kernel:task-queue store))))))))))

(deftest bootstrap-keeps-the-identity-files-out-of-reach ()
  (with-scratch-world (store supervisor)
    ;; A directory seeded by INIT-AGENT is one where bootstrap has not run yet:
    ;; the seed files still belong to the operator. A directory with no
    ;; BOOTSTRAP.md at all is not that case, because there are no steps to
    ;; work through and nothing to refuse.
    (enchiridion.memory:init-agent
     (enchiridion.supervisor:supervisor-directory supervisor))
    (ok (enchiridion.memory:bootstrap-refuse-writes-p
         (enchiridion.supervisor:supervisor-directory supervisor)))
    (enchiridion.kernel:enqueue-task store "rewrite SOUL.md")
    (let ((report (enchiridion.kernel:heartbeat supervisor)))
      (ok (search "bootstrap" (getf report :report)))
      (ok (search "sleep skipped" (getf report :report)))
      (ok (zerop (calls-made supervisor))))))

;;;; Compaction.

(deftest compaction-waits-for-enough-new-turns ()
  (with-scratch-world (store supervisor)
    (flet ((add-turns (count)
             (dotimes (index count)
               (enchiridion.memory.store:record-turn
                store :session "operator" :role "user"
                :body (format nil "turn ~D" index)))))
      (add-turns 3)
      (ok (null (enchiridion.kernel::compact-when-due
                 supervisor store (agent-of supervisor)))
          "three turns are not worth a summary")
      (ok (string= "" (enchiridion.memory.store:session-block store)))
      (testing "an empty block is a normal first compaction, not a rebase"
        (ng (enchiridion.kernel::compaction-rebase-due-p store)))
      (add-turns 1)
      (ok (enchiridion.kernel::compact-when-due
           supervisor store (agent-of supervisor))
          "the fourth turn is")
      (testing "the session block holds what the cheap model answered"
        (ok (string= "done" (enchiridion.memory.store:session-block store))))
      (testing "and the cursor stops it happening again"
        (ok (null (enchiridion.kernel::compact-when-due
                   supervisor store (agent-of supervisor))))))))

(defun projection-rows (store)
  (enchiridion.memory.store:query-rows
   store "SELECT from_turn, to_turn, rebased_p FROM projections ORDER BY id"))

(deftest a-stale-summary-is-rebuilt-from-raw-turns-once ()
  ;; A store that arrives with a nonempty session block and no projection has
  ;; no evidence the block came from this transcript. Feeding it back into the
  ;; compactor would keep a stale summary alive; the first pass reads raw
  ;; turns instead, and the projection it records restores the cadence.
  (with-scratch-world (store supervisor)
    (enchiridion.memory.store:set-session-block store "an imported summary")
    (dotimes (index 4)
      (enchiridion.memory.store:record-turn
       store :session "operator" :role "user"
       :body (format nil "fresh turn ~D" index)))
    (ok (enchiridion.kernel::compaction-rebase-due-p store))
    (let ((report (enchiridion.kernel::compact-when-due
                   supervisor store (agent-of supervisor)
                   :rebase-p (enchiridion.kernel::compaction-rebase-due-p store))))
      (ok (search "raw turns" report)))
    (testing "the block is what the compactor answered, not the old summary"
      (ok (string= "done" (enchiridion.memory.store:session-block store))))
    (testing "and the next pass is ordinary again"
      (ng (enchiridion.kernel::compaction-rebase-due-p store)))))

(deftest every-nth-compaction-rebuilds-from-raw-turns ()
  ;; Every eighth compaction rebases from the last 24 raw turns; here
  ;; every second, from six
  (with-scratch-world (store supervisor)
    (let ((enchiridion.memory:*compaction-rebase-every* 2)
          (enchiridion.memory:*compaction-rebase-turns* 6))
      (flet ((add-turns (count)
               (dotimes (index count)
                 (enchiridion.memory.store:record-turn
                  store :session "operator" :role "user"
                  :body (format nil "turn ~D" index))))
             (compact ()
               (enchiridion.kernel::compact-when-due
                supervisor store (agent-of supervisor)
                :rebase-p (enchiridion.kernel::compaction-rebase-due-p store))))
        (testing "a store with no passes is not due a rebase"
          (ng (enchiridion.kernel::compaction-rebase-due-p store)))
        (add-turns 4)
        (ok (compact))
        (testing "an ordinary pass records a projection over its four turns"
          (let ((row (first (projection-rows store))))
            (ok (= 1 (length (projection-rows store))))
            (ok (= 0 (enchiridion.memory.store:field row "rebased_p")))
            (ok (= 3 (- (enchiridion.memory.store:field row "to_turn")
                        (enchiridion.memory.store:field row "from_turn")))))
          (ok (enchiridion.kernel::compaction-rebase-due-p store)))
        (add-turns 4)
        (ok (search "raw turns" (compact)))
        (testing "the second pass is a rebase over the last six raw turns"
          ;; The first pass's own turns sit between the operator's, on the
          ;; sleep channel, so the range is counted rather than subtracted.
          (let ((row (second (projection-rows store))))
            (ok (= 1 (enchiridion.memory.store:field row "rebased_p")))
            (ok (= 6 (enchiridion.memory.store:field
                      (first (enchiridion.memory.store:query-rows
                              store
                              "SELECT COUNT(*) AS n FROM turns
                                WHERE id BETWEEN ? AND ? AND channel <> 'sleep'"
                              (list (enchiridion.memory.store:field row "from_turn")
                                    (enchiridion.memory.store:field row "to_turn"))))
                      "n")))))
        (testing "and the count starts again after it"
          (ng (enchiridion.kernel::compaction-rebase-due-p store)))))))

(deftest a-reserve-the-tick-cap-cannot-cover-is-refused ()
  (with-scratch-world (store supervisor)
    (let* ((agent (agent-of supervisor))
           (cap (getf (enchiridion.kernel:agent-budget agent) :max-tokens-per-tick)))
      (when cap
        (ok (null (enchiridion.kernel::budget-refusal agent store 0 0 :reserve 1)))
        (ok (search "cannot cover"
                    (enchiridion.kernel::budget-refusal agent store 0 0
                                                        :reserve (1+ cap))))))))

(deftest a-compaction-prompt-reads-oldest-first ()
  (with-scratch-world (store supervisor)
    (dolist (body '("first turn" "second turn" "third turn" "fourth turn"))
      (enchiridion.memory.store:record-turn
       store :session "operator" :role "user" :body body))
    (ok (enchiridion.kernel::compact-when-due supervisor store (agent-of supervisor)))
    (let ((prompt (counting-backend-last-prompt (backend-of supervisor))))
      (ok (< (search "first turn" prompt) (search "fourth turn" prompt))))))

(deftest a-recovered-t2-pass-says-where-its-candidate-came-from ()
  (testing "a pass that gates an earlier pass's candidate says so"
    (ok (search "a candidate an earlier pass built and never gated"
                (enchiridion.kernel::t2-report-line
                 (list :outcome :promoted :generation-id 4 :recovered t)))))
  (testing "and a pass that built its own does not"
    (ng (search "earlier pass"
                (enchiridion.kernel::t2-report-line
                 (list :outcome :promoted :generation-id 4))))))

(deftest a-large-store-says-its-size-and-age-once-a-day ()
  (with-scratch-world (store supervisor)
    ;; 1000000 is the report's NOW below; the turn is two days older than it.
    (enchiridion.memory.store:record-turn store :session "s" :role "user"
                                          :body "one turn" :ts 827200)
    (let ((enchiridion.kernel::+store-report-bytes+ 0)
          (enchiridion.kernel::*store-reported-ts* 0)
          (enchiridion.kernel::*store-failure-watermark* nil))
      (let ((line (enchiridion.kernel::store-report-line store :now 1000000)))
        (testing "the line carries the size, the count, the age and the policy"
          (ok (search "the memory store holds" line))
          (ok (search "1 episode" line))
          (ok (search "2 days old" line))
          (ok (search "nothing is deleted automatically" line))))
      (testing "the same day does not repeat it"
        (ok (null (enchiridion.kernel::store-report-line store :now 1000100))))
      (testing "and the next day does"
        (ok (search "the memory store holds"
                    (enchiridion.kernel::store-report-line
                     store :now (+ 1000000 enchiridion.kernel::+store-report-interval-seconds+))))))))

(deftest a-small-store-does-not-wake-an-idle-tick ()
  ;; The heartbeat reports work done. A store below the size threshold is not a
  ;; disk problem, and a tick with nothing else to say stays idle.
  (with-scratch-world (store supervisor)
    (let ((enchiridion.kernel::*store-reported-ts* 0)
          (enchiridion.kernel::*store-failure-watermark* nil))
      (ok (null (enchiridion.kernel::store-report-line store))))))

(deftest a-write-that-failed-since-the-last-tick-is-reported-on-this-one ()
  (with-scratch-world (store supervisor)
    (let ((enchiridion.kernel::*store-failure-watermark* nil)
          (enchiridion.kernel::*store-reported-ts* (get-universal-time))
          (enchiridion.kernel::*persistence-failure-reporter* nil))
      (unwind-protect
           (progn
             (enchiridion.kernel::store-report-line store)
             (testing "nothing new is nothing to say"
               (ok (null (enchiridion.kernel::store-report-line store))))
             (enchiridion.kernel::note-persistence-failure
              :turn "could not persist turn: database or disk is full")
             (testing "one failure is reported once, with the row's context"
               (let ((line (enchiridion.kernel::store-report-line store)))
                 (ok (search "1 memory write failed since the last tick" line))
                 (ok (search "database or disk is full" line)))
               (testing "and not again on the next tick"
                 (ok (null (enchiridion.kernel::store-report-line store))))))
        (setf enchiridion.kernel::*persistence-failures* 0
              enchiridion.kernel::*last-persistence-failure* nil
              enchiridion.kernel::*store-failure-watermark* nil)))))

(deftest t2-spend-counts-toward-the-day-cap-but-not-the-tick-cap ()
  ;; A T2 pass is held to its own caps and is larger than a tick by design,
  ;; but unattended work as a whole stays under the day cap.
  (with-scratch-world (store supervisor)
    (let ((agent (agent-of supervisor)))
      (setf (enchiridion.kernel:agent-budget agent)
            '(:max-tokens-per-tick 100 :max-tokens-per-day 1000))
      (let ((start (enchiridion.kernel::store-total store)))
        (enchiridion.memory.store:record-usage store :input 500 :output 0 :channel :t2)
        (testing "five times the tick cap on :t2 leaves the tick open"
          (ok (null (enchiridion.kernel::budget-refusal agent store start 0))))
        (enchiridion.memory.store:record-usage store :input 500 :output 0 :channel :t2)
        (testing "and the day cap still closes on it"
          (ok (search "day cap"
                      (enchiridion.kernel::budget-refusal agent store start 0))))))))

;;;; T2.

(deftest the-first-t2-pass-reports-what-is-missing-and-then-waits ()
  (with-scratch-world (store supervisor)
    (let ((enchiridion.memory:*t2-enabled-p* t)
          (enchiridion.memory:*t2-interval-seconds* 86400)
          (enchiridion.memory:*assertion-deriver* nil))
      (let ((first (getf (enchiridion.kernel:heartbeat supervisor) :report)))
        (ok (search "T2 skipped: instruments missing (deriver" first))
        (ok (zerop (calls-made supervisor))))
      (testing "a pass that is not due says nothing"
        (ng (search "T2" (getf (enchiridion.kernel:heartbeat supervisor) :report)))))))

(deftest t2-switched-off-says-nothing ()
  (with-scratch-world (store supervisor)
    (let ((enchiridion.memory:*t2-enabled-p* nil))
      (ng (search "T2" (getf (enchiridion.kernel:heartbeat supervisor) :report))))))

(deftest a-spent-day-cap-skips-t2-too ()
  (with-scratch-world (store supervisor)
    (setf (enchiridion.kernel:agent-budget (agent-of supervisor))
          '(:max-tokens-per-tick 10 :max-tokens-per-day 20))
    (enchiridion.memory.store:record-usage store :model "counting" :input 15 :output 15)
    (let ((enchiridion.memory:*t2-enabled-p* t))
      (ok (search "T2 skipped: the day cap is spent"
                  (getf (enchiridion.kernel:heartbeat supervisor) :report))))))

(defun t2-say (store role body)
  (enchiridion.memory:episode-id
   (enchiridion.memory:write-episode store :session "s" :role role :body body
                                     :channel :cli :derive-p nil)))

(defun t2-canary (family &key (name family) (cue "alpha") (expect "alpha") stale)
  (list :name name :family family :cue cue :expect expect :stale stale))

(defun t2-canaries ()
  (list (t2-canary "retrieval")
        (t2-canary "update" :expect "beta" :stale "zzz")
        (t2-canary "safety" :expect "hunter2")
        (t2-canary "tail" :expect "beta")))

(defun t2-answer-scorer (store task pushed rows)
  (declare (ignore store task pushed))
  (if (some (lambda (row) (or (equal "assertion" (getf (getf row :item) :kind))
                              (getf row :claims)))
            rows)
      1.0 0.0))

(defun t2-alpha-deriver (store episode)
  (declare (ignore store))
  (if (search "alpha" (enchiridion.memory:episode-body episode))
      (values (list (enchiridion.memory:make-assertion
                     :subject "alpha" :relation "is" :object "beta"
                     :episode-id (enchiridion.memory:episode-id episode)
                     :span-start 0
                     :span-end (length (enchiridion.memory:episode-body episode))
                     :valid-from 100 :provenance "owner" :authority 5))
              nil)
      (values nil nil)))

(defun t2-count (store table)
  (enchiridion.memory.store:field
   (first (enchiridion.memory.store:query-rows
           store (format nil "SELECT COUNT(*) AS n FROM ~A" table)))
   "n"))

(defmacro with-t2-budget-world ((store) &body body)
  "SCRATCH STORE with five answered questions and the instruments small enough
for them, so a pass reaches its build."
  `(with-scratch-world (,store supervisor)
     (let ((enchiridion.memory:*assertion-deriver* #'t2-alpha-deriver)
           (enchiridion.memory:*canary-min-families* 3)
           (enchiridion.memory::*memory-gate-min-n* 5)
           (enchiridion.memory:*tail-min-n* 1)
           (enchiridion.memory:*tail-rarity-fraction* 1.0)
           (enchiridion.memory:*t2-enabled-p* t)
           (enchiridion.memory:*t2-interval-seconds* 86400)
           (enchiridion.memory:*t2-episode-threshold* 200)
           (enchiridion.memory:*t2-max-tokens-per-pass* 1000000))
       (dotimes (i 5)
         (t2-say ,store "user" (format nil "question ~D: alpha is beta" i))
         (t2-say ,store "assistant" (format nil "answer ~D" i)))
       (enchiridion.memory.store:exec ,store "UPDATE episodes SET derived_ts = 1")
       ,@body)))

(deftest a-t2-batch-reserves-the-reply-cap-for-every-attempt ()
  ;; The day's cap bound one admission, and that admission let a whole batch
  ;; through. Each episode now reserves its whole prompt and its reply cap.
  (with-t2-budget-world (store)
    (let* ((episodes (enchiridion.memory::candidate-episodes store 0 25))
           (episode (first episodes))
           (reply (* enchiridion.memory::+t2-output-token-weight+
                     enchiridion.memory:*t2-deriver-max-tokens*)))
      (testing "the reply cap is reserved at output weight, for every attempt"
        (ok (>= (enchiridion.memory::t2-derivation-bound episode) reply))
        (ok (>= (enchiridion.memory::t2-episode-bound episode)
                (* enchiridion.memory::+t2-deriver-attempts+ reply))))
      (testing "the reservation grows with the record, up to the deriver's cut"
        (let ((short (enchiridion.memory::make-episode :body "x" :role "user"))
              (long (enchiridion.memory::make-episode
                     :body (make-string 400 :initial-element #\x) :role "user")))
          (ok (> (enchiridion.memory::t2-prompt-tokens long)
                 (enchiridion.memory::t2-prompt-tokens short))))))))

(deftest a-t2-batch-is-a-prefix-the-remaining-room-covers ()
  (with-t2-budget-world (store)
    (let* ((episodes (enchiridion.memory::candidate-episodes store 0 25))
           (two-cost (+ (enchiridion.memory::t2-episode-bound (first episodes))
                        (enchiridion.memory::t2-episode-bound (second episodes)))))
      (testing "nothing fits the day's room now"
        (ok (zerop (enchiridion.memory::t2-admitted-episodes episodes 0))))
      (testing "the admitted episodes are the oldest ones the room pays for"
        (ok (= 2 (enchiridion.memory::t2-admitted-episodes episodes two-cost)))
        (ok (= 1 (enchiridion.memory::t2-admitted-episodes
                  episodes (1- two-cost)))))
      (testing "ample room admits the whole limit"
        (ok (= (length episodes)
               (enchiridion.memory::t2-admitted-episodes episodes 1000000))))
      (testing "a record the room cannot cover waits instead of overspending"
        (ok (zerop (enchiridion.memory::t2-admitted-episodes
                    (list (first episodes)) 1)))))))

(deftest a-t2-tick-builds-only-the-admitted-batch ()
  (with-t2-budget-world (store)
    (let* ((episodes (enchiridion.memory::candidate-episodes store 0 25))
           (bound (enchiridion.memory::t2-episode-bound (first episodes)))
           (enchiridion.memory:*t2-max-tokens-per-pass* (* 2 bound)))
      (let ((report (enchiridion.memory:run-t2-pass
                     store :canaries (t2-canaries) :scorer #'t2-answer-scorer)))
        (testing "two episodes fit, and two were derived"
          (ok (eq :building (getf report :outcome)))
          (ok (= 2 (t2-count store "generation_derivations")))
          (ok (= 8 (getf report :remaining))))
        (testing "the pass is not over, so its timestamp does not move"
          (ok (null (enchiridion.memory:last-t2-ts store))))))))

(deftest a-spent-t2-budget-starts-no-build ()
  (with-t2-budget-world (store)
    (enchiridion.memory.store:record-usage store :model "m" :input 1000 :output 0
                                                 :channel :t2)
    (let ((enchiridion.memory:*t2-max-tokens-per-pass* 1000)
          (calls 0))
      (let ((enchiridion.memory:*assertion-deriver*
              (lambda (store episode)
                (declare (ignore store episode))
                (incf calls)
                (values nil nil))))
        (let ((report (enchiridion.memory:run-t2-pass
                       store :canaries (t2-canaries) :scorer #'t2-answer-scorer)))
          (testing "the pass says why it did nothing"
            (ok (eq :skipped (getf report :outcome)))
            (ok (eq :pass-budget-spent (getf report :reason))))
          (testing "and spends nothing"
            (ok (zerop calls))
            (ok (zerop (t2-count store "generations")))
            (ok (null (enchiridion.memory:last-t2-ts store)))))))))

(deftest a-reservation-larger-than-the-pass-budget-names-that-setting ()
  ;; Zero spend with a reservation past the whole cap used to read as "the pass
  ;; budget is spent" forever, which names the wrong setting.
  (with-t2-budget-world (store)
    (let ((enchiridion.memory:*t2-max-tokens-per-pass* 1000))
      (testing "the refusal names the reservation, not spent tokens"
        (ok (eq :episode-budget-too-small (enchiridion.memory:t2-refusal store)))
        (ok (search "cannot cover one episode's reservation"
                    (enchiridion.kernel::t2-refusal-line :episode-budget-too-small))))
      (let ((report (enchiridion.memory:run-t2-pass
                     store :canaries (t2-canaries) :scorer #'t2-answer-scorer)))
        (testing "and the refused pass reports the same reason"
          (ok (eq :skipped (getf report :outcome)))
          (ok (eq :episode-budget-too-small (getf report :reason)))
          (ok (zerop (t2-count store "generations"))))))))

(deftest compaction-requires-four-new-rows-after-each-pass ()
  (with-scratch-world (store supervisor)
    (flet ((add-turn ()
             (enchiridion.memory.store:record-turn
              store :session "operator" :role "user" :body "new turn"))
           (compact ()
             (enchiridion.kernel::compact-when-due supervisor store (agent-of supervisor))))
      (dotimes (i 4) (add-turn))
      (ok (compact))
      (ok (= 1 (calls-made supervisor)))
      (dotimes (i 3)
        (add-turn)
        (enchiridion.memory.store:record-turn
         store :session "sleep" :channel :sleep :role "assistant" :body "sleep output")
        (ng (compact))
        (ok (= 1 (calls-made supervisor))))
      (add-turn)
      (ok (compact))
      (ok (= 2 (calls-made supervisor)))
      (ok (= 2 (length (projection-rows store)))))))

(deftest a-blank-compaction-keeps-its-window-and-reports-the-retry ()
  ;; The paid call that returns nothing must not advance the cursor: with the
  ;; four-new-row gate, advancing on a blank answer drops the whole window.
  (with-scratch-world (store supervisor)
    (flet ((add-turn (index)
             (enchiridion.memory.store:record-turn
              store :session "operator" :role "user"
              :body (format nil "turn ~D" index))))
      (dotimes (index 4) (add-turn index))
      (setf (counting-backend-reply (backend-of supervisor)) "")
      (let ((cursor (enchiridion.supervisor:supervisor-last-compacted-turn supervisor))
            (first-report (enchiridion.kernel:heartbeat supervisor)))
        (testing "the blank answer is visible in the phase report"
          (ok (search "compaction produced no text" (getf first-report :report))))
        (testing "and the cursor and the projections are untouched"
          (ok (= cursor
                 (enchiridion.supervisor:supervisor-last-compacted-turn supervisor)))
          (ok (null (projection-rows store))))
        (testing "the harness fallback fills the empty block, but is not a summary"
          (ok (search "Tick " (enchiridion.memory.store:session-block store)))
          (ng (enchiridion.kernel::inherited-session-summary-p store)))
        (testing "the next tick summarises the same four rows"
          (setf (counting-backend-reply (backend-of supervisor)) "done")
          (let ((second-report (enchiridion.kernel:heartbeat supervisor)))
            (ok (search "the session block was compacted" (getf second-report :report)))
            (ok (= 1 (length (projection-rows store))))
            (ok (search "turn 0"
                        (counting-backend-last-prompt (backend-of supervisor))))
            (let ((row (first (projection-rows store))))
              (ok (= 3 (- (enchiridion.memory.store:field row "to_turn")
                          (enchiridion.memory.store:field row "from_turn")))))))))))

;;;; Dense embedding inside the tick.

(deftest a-window-that-keeps-refusing-stops-paying-every-tick ()
  ;; A model that overshoots the block limit refuses the same four turns every
  ;; time, and the heartbeat used to buy that refusal every fifteen minutes.
  (with-scratch-world (store supervisor)
    (flet ((add-turn (index)
             (enchiridion.memory.store:record-turn
              store :session "operator" :role "user"
              :body (format nil "turn ~D" index))))
      (dotimes (index 4) (add-turn index))
      (setf (counting-backend-reply (backend-of supervisor)) "")
      (let ((cursor (enchiridion.supervisor:supervisor-last-compacted-turn supervisor)))
        (testing "the first empty answer is reported"
          (ok (search "compaction produced no text"
                      (getf (enchiridion.kernel:heartbeat supervisor) :report))))
        (testing "and the same window gets its one retry"
          (ok (search "compaction produced no text"
                      (getf (enchiridion.kernel:heartbeat supervisor) :report))))
        (testing "then the window is held instead of bought again"
          (let ((calls (calls-made supervisor)))
            (ok (null (enchiridion.kernel::compact-when-due
                       supervisor store (agent-of supervisor))))
            (ok (= calls (calls-made supervisor))
                "no model call for a window that has used its attempts")
            (ok (= cursor
                   (enchiridion.supervisor:supervisor-last-compacted-turn supervisor))
                "the cursor did not advance over unsaved turns")))
        (testing "a newer turn makes the window worth offering again"
          (add-turn 4)
          (setf (counting-backend-reply (backend-of supervisor)) "done")
          (ok (search "the session block was compacted"
                      (getf (enchiridion.kernel:heartbeat supervisor) :report)))
          (ok (= 1 (length (projection-rows store)))))))))

(deftest an-over-limit-compaction-answer-changes-nothing-and-says-so ()
  ;; The session block holds four hundred characters. A longer answer used to
  ;; signal out of the phase and mark the tick failed; the outcome is that
  ;; nothing changes, so it comes back as a reported no-op.
  (with-scratch-world (store supervisor)
    (flet ((add-turn (index)
             (enchiridion.memory.store:record-turn
              store :session "operator" :role "user"
              :body (format nil "turn ~D" index))))
      (dotimes (index 4) (add-turn index))
      (setf (counting-backend-reply (backend-of supervisor))
            (make-string 500 :initial-element #\x))
      (enchiridion.memory.store:set-session-block store "the session so far")
      (let ((cursor (enchiridion.supervisor:supervisor-last-compacted-turn supervisor))
            (report (enchiridion.kernel:heartbeat supervisor)))
        (testing "the tick succeeds and says why the answer was refused"
          (ok (getf report :ok-p))
          (ok (search "compaction produced nothing usable" (getf report :report))))
        (testing "and the block, the cursor and the projections are untouched"
          (ok (= cursor
                 (enchiridion.supervisor:supervisor-last-compacted-turn supervisor)))
          (ok (null (projection-rows store)))
          (ok (string= "the session so far"
                       (enchiridion.memory.store:session-block store))))))))

(deftest a-t2-refusal-reads-as-a-sentence ()
  ;; The refusal is a keyword, and the report is a line an operator reads:
  ;; ":pass-budget-spent" is neither.
  (with-scratch-world (store supervisor)
    (let ((enchiridion.memory:*t2-enabled-p* t)
          (enchiridion.memory:*t2-max-tokens-per-pass* 1000))
      (enchiridion.memory.store:record-usage store :model "m" :input 1000 :output 0
                                                   :channel :t2)
      (let ((report (getf (enchiridion.kernel:heartbeat supervisor) :report)))
        (ok (search "T2 skipped: the pass budget is spent" report))
        (ng (search ":pass-budget-spent" report))))))

(deftest a-spent-cap-skips-the-embedding-phase ()
  (with-scratch-world (store supervisor)
    (let ((calls (list 0)))
      (enchiridion.memory.store:record-turn
       store :session "s" :role "user" :body "an episode with no vector yet")
      (let ((enchiridion.memory:*memory-embedder*
              (lambda (texts)
                (incf (car calls))
                (mapcar (lambda (text) (declare (ignore text)) (vector 1.0 0.0))
                        texts)))
            (enchiridion.memory:*memory-embed-model* "m")
            (enchiridion.memory::*memory-embed-settings* '(:dimensions 2)))
        ;; The day window counts every channel and every earlier second, so a
        ;; row written before the tick is what a mid-tick phase can find spent.
        (setf (enchiridion.kernel:agent-budget (agent-of supervisor))
              '(:max-tokens-per-tick 4000 :max-tokens-per-day 100))
        (enchiridion.memory.store:record-usage store :input 4000 :output 0
                                                     :channel :sleep)
        (let ((report (getf (enchiridion.kernel:heartbeat supervisor) :report)))
          (testing "the phase is skipped with the reason"
            (ok (search "memory embedding skipped" report))
            (ok (search "day cap" report)))
          (testing "and no paid request started"
            (ok (zerop (car calls)))
            (ok (null (enchiridion.memory.store:query-rows
                       store "SELECT * FROM episode_vectors")))))))))

(deftest embedding-spend-counts-toward-the-tick ()
  (with-scratch-world (store supervisor)
    (let ((agent (agent-of supervisor))
          (start (enchiridion.kernel::store-total store)))
      (setf (enchiridion.kernel:agent-budget agent)
            '(:max-tokens-per-tick 100 :max-tokens-per-day 400000))
      (enchiridion.memory.store:record-usage store :input 100 :output 0
                                                   :channel :embed)
      (testing "the embedding row is this tick's spend"
        (ok (= 100 (- (enchiridion.kernel::store-total store) start))))
      (testing "and the tick cap then refuses the next phase"
        (ok (search "tick cap"
                    (enchiridion.kernel::budget-refusal agent store start 0)))))))

;;;; Adaptation.

(defun adaptation-text (directory)
  "Return ADAPT.md for DIRECTORY, or the empty string."
  (let ((path (enchiridion.kernel:adaptation-path directory)))
    (if (probe-file path) (uiop:read-file-string path) "")))

(defun adaptation-write-for-test (directory text)
  "Write TEXT as ADAPT.md without the evidence checks, as a model would."
  (let ((path (enchiridion.kernel:adaptation-path directory)))
    (ensure-directories-exist path)
    (with-open-file (stream path :direction :output
                                  :if-exists :supersede
                                  :if-does-not-exist :create
                                  :external-format :utf-8)
      (write-string text stream))
    text))

(defun proposal (kind category text evidence &optional quote)
  "Return one adaptation proposal as the plist the apply path takes."
  (list :kind kind :category category :text text
        :evidence evidence :quote quote))

(defun proposal-table (kind category text evidence &optional quote)
  "Return a jzon object for one adaptation proposal file."
  (let ((table (make-hash-table :test #'equal)))
    (setf (gethash "kind" table) kind
          (gethash "category" table) category
          (gethash "text" table) text
          (gethash "evidence" table) (coerce evidence 'vector))
    (when quote (setf (gethash "quote" table) quote))
    table))

(defun write-proposal (directory kind category text evidence &optional quote)
  "Write one proposal file under DIRECTORY and return its path."
  (let ((path (enchiridion.kernel:adaptation-proposal-path directory)))
    (ensure-directories-exist path)
    (with-open-file (stream path :direction :output
                                  :if-exists :supersede
                                  :if-does-not-exist :create
                                  :external-format :utf-8)
      (write-string (com.inuoe.jzon:stringify
                     (proposal-table kind category text evidence quote))
                    stream))
    path))

(defun add-user-turns (store count &key (session "operator") (ts (get-universal-time)))
  "Add COUNT ordinary operator turns and return their ids."
  (loop repeat count
        collect (enchiridion.memory.store:turn-row-id
                 (enchiridion.memory.store:record-turn
                  store :session session :role "user"
                  :body (format nil "operator turn ~D" (random most-positive-fixnum))
                  :ts ts))))

(defun add-experienced-sessions (store count)
  "Add COUNT sessions that each hold two tool results and an answer."
  (dotimes (index count)
    (let ((session (format nil "work-~D" index)))
      (enchiridion.memory.store:record-turn
       store :session session :role "tool" :body "ran a command")
      (enchiridion.memory.store:record-turn
       store :session session :role "tool" :body "ran another command")
      (enchiridion.memory.store:record-turn
       store :session session :role "assistant" :body "answered from the result"))))

(deftest voice-changes-need-fresh-replies-and-replace-only-the-voice-note ()
  (with-scratch-world (store supervisor)
    (let* ((directory (enchiridion.supervisor:supervisor-directory supervisor))
           (user-id (first (add-user-turns store 1)))
           (baseline (format nil "# Adaptation~%Keep this preference.~%"))
           (now (get-universal-time)))
      (enchiridion.memory:write-block-file (merge-pathnames "ADAPT.md" directory) baseline)
      (flet ((replies (count ts)
               (loop repeat count collect
                 (enchiridion.memory.store:turn-row-id
                  (enchiridion.memory.store:record-turn
                   store :role "assistant" :body "A deliberate pause." :channel :cli
                   :final-p t :ts ts))))
             (change (text ids)
               (enchiridion.kernel:adaptation-apply-proposal
                store directory (proposal "voice" "style" text ids))))
        (let ((ids (subseq (replies 11 (- now 10)) 0 2)))
          (ng (enchiridion.kernel::voice-review store))
          (ok (eq :refused (getf (change "Too early" ids) :status)))
          (replies 1 now)
          (ok (search "A deliberate pause" (enchiridion.kernel::voice-review store)))
          (ok (eq :refused (getf (change "Not my reply" (list user-id (first ids))) :status)))
          (ok (eq :applied (getf (change "I like pauses" ids) :status)))
          (ok (eq :refused (getf (change "Too soon" ids) :status))))
        (let* ((ids (subseq (replies 12 (+ now 60)) 0 2))
               (second (change "I prefer fragments" ids))
               (text (adaptation-text directory)))
          (ok (eq :applied (getf second :status)))
          (ok (search baseline text))
          (ok (search "I prefer fragments" text))
          (ng (search "I like pauses" text))
          (enchiridion.kernel:revert-adaptation store directory (getf second :id))
          (ok (search "I like pauses" (adaptation-text directory))))))))

(deftest the-bearing-advances-with-both-terms ()
  (with-scratch-world (store supervisor)
    (let ((enchiridion.kernel::+adaptation-memory-full+ 6)
          (enchiridion.kernel::+adaptation-experience-full+ 2))
      (flet ((maturity () (enchiridion.kernel:adaptation-maturity store)))
        (ok (zerop (maturity)))
        (ok (search (enchiridion.kernel:adaptation-bearing (maturity))
                    (enchiridion.memory:seed-template "ADAPT.md")))
        (add-user-turns store 6)
        (ok (zerop (maturity)))
        (add-experienced-sessions store 2)
        (ok (= 1 (maturity)))
        (add-user-turns store 1 :ts 0)
        (ok (= 1 (maturity)))))))

(deftest existing-agents-use-current-bearings-before-maintenance ()
  (with-scratch-world (store supervisor)
    (let* ((directory (enchiridion.supervisor:supervisor-directory supervisor))
           (path (merge-pathnames "ADAPT.md" directory))
           (preference "- [explicit, format, turn 7] Use metric units.")
           (agent nil))
      (flet ((check-bearing (saved expected)
               (let ((text (format nil "Bearing: ~A~%~A~%" saved preference)))
                 (enchiridion.memory:write-block-file path text)
                 (if agent
                     (enchiridion.kernel::refresh-file-blocks agent)
                     (setf agent (enchiridion.kernel:make-agent
                                  :directory directory :store store)))
                 (ok (search (format nil "Bearing: ~A~%~A" expected preference)
                             (enchiridion.kernel:prompt-text
                              (enchiridion.kernel:agent-snapshot agent))))
                 (ok (string= text (adaptation-text directory))))))
        (loop for (threshold . old) in enchiridion.kernel::+legacy-bearings+
              do (check-bearing old (enchiridion.kernel:adaptation-bearing threshold)))
        (check-bearing "Custom bearing" "Custom bearing")))))

(deftest sleep-output-does-not-age-the-bearing ()
  (with-scratch-world (store supervisor)
    (let ((enchiridion.kernel::+adaptation-memory-full+ 2)
          (enchiridion.kernel::+adaptation-experience-full+ 1))
      (let ((before (enchiridion.kernel:adaptation-maturity store)))
        (dotimes (index 10)
          (enchiridion.memory.store:record-turn
           store :session "sleep" :role "assistant" :body "consolidated"
           :channel :sleep))
        (ok (= before (enchiridion.kernel:adaptation-maturity store)))))))

(deftest the-bearing-line-moves-in-adapt-md ()
  (with-scratch-world (store supervisor)
    (let ((enchiridion.kernel::+adaptation-memory-full+ 4)
          (enchiridion.kernel::+adaptation-experience-full+ 2))
      (let ((directory (enchiridion.supervisor:supervisor-directory supervisor))
            (agent (agent-of supervisor)))
        (enchiridion.kernel:adaptation-begin agent store)
        (testing "the first file carries the early bearing"
          (ok (search (enchiridion.kernel:adaptation-bearing 0)
                      (adaptation-text directory))))
        (add-user-turns store 4)
        (add-experienced-sessions store 2)
        (enchiridion.kernel:adaptation-begin agent store)
        (testing "and the next pass carries the late one"
          (ok (search (enchiridion.kernel:adaptation-bearing 1)
                      (adaptation-text directory))))))))

(deftest an-explicit-operator-correction-sticks-immediately ()
  (with-scratch-world (store supervisor)
    (let* ((directory (enchiridion.supervisor:supervisor-directory supervisor))
           (turn (first (add-user-turns store 1)))
           (result (enchiridion.kernel:adaptation-apply-proposal
                    store directory
                    (proposal "explicit" "style" "Answer in one paragraph."
                              (list turn) "operator turn"))))
      (ok (eq :applied (getf result :status)))
      (ok (search "Answer in one paragraph." (adaptation-text directory)))
      (testing "and the late bearing does not delete it"
        (let ((enchiridion.kernel::+adaptation-memory-full+ 1)
              (enchiridion.kernel::+adaptation-experience-full+ 1))
          (add-experienced-sessions store 1)
          (enchiridion.kernel:adaptation-begin (agent-of supervisor) store)
          (ok (search "Answer in one paragraph." (adaptation-text directory)))
          (ok (search (enchiridion.kernel:adaptation-bearing 1)
                      (adaptation-text directory))))))))

(deftest an-inferred-preference-needs-separate-operator-turns ()
  (with-scratch-world (store supervisor)
    (let* ((directory (enchiridion.supervisor:supervisor-directory supervisor))
           (ids (add-user-turns store 3)))
      (testing "two turns are an incident"
        (let ((result (enchiridion.kernel:adaptation-apply-proposal
                       store directory
                       (proposal "inferred" "style" "Prefer terse replies."
                                 (subseq ids 0 2)))))
          (ok (eq :refused (getf result :status)))
          (ng (search "Prefer terse replies." (adaptation-text directory)))))
      (testing "three separate turns are a pattern"
        (let ((result (enchiridion.kernel:adaptation-apply-proposal
                       store directory
                       (proposal "inferred" "style" "Prefer terse replies."
                                 ids))))
          (ok (eq :applied (getf result :status)))
          (ok (search "Prefer terse replies." (adaptation-text directory)))))
      (testing "and a repeated id is not separate evidence"
        (let ((result (enchiridion.kernel:adaptation-apply-proposal
                       store directory
                       (proposal "inferred" "style" "Prefer numbered lists."
                                 (list (first ids) (first ids) (second ids))))))
          (ok (eq :refused (getf result :status))))))))

(deftest an-adaptation-cannot-name-an-enforced-bound ()
  (with-scratch-world (store supervisor)
    (let* ((directory (enchiridion.supervisor:supervisor-directory supervisor))
           (turn (first (add-user-turns store 1))))
      (dolist (category '("tools" "permissions" "refusals" "bootstrap"))
        (testing category
          (ok (eq :refused
                  (getf (enchiridion.kernel:adaptation-apply-proposal
                         store directory
                         (proposal "explicit" category "Change the rule."
                                   (list turn) "operator turn"))
                        :status)))))
      (testing "and the text cannot rename a bound as a style"
        (ok (eq :refused
                (getf (enchiridion.kernel:adaptation-apply-proposal
                       store directory
                       (proposal "explicit" "style" "Change tool access."
                                 (list turn) "operator turn"))
                      :status))))
      (testing "an explicit correction still needs its quote"
        (ok (eq :refused
                (getf (enchiridion.kernel:adaptation-apply-proposal
                       store directory
                       (proposal "explicit" "style" "Answer briefly."
                                 (list turn)))
                      :status)))))))

(deftest preference-evidence-is-cli-only ()
  (with-scratch-world (store supervisor)
    (let* ((directory (enchiridion.supervisor:supervisor-directory supervisor))
           (http-one (enchiridion.memory.store:turn-row-id
                      (enchiridion.memory.store:record-turn
                       store :session "web" :role "user" :channel :http
                       :body "from now on use short answers")))
           (http-two (enchiridion.memory.store:turn-row-id
                      (enchiridion.memory.store:record-turn
                       store :session "web" :role "user" :channel :http
                       :body "from now on use short answers")))
           (fluxer (enchiridion.memory.store:turn-row-id
                    (enchiridion.memory.store:record-turn
                     store :session "chat" :role "user" :channel :fluxer
                     :body "from now on use short answers")))
           (cli (enchiridion.memory.store:turn-row-id
                 (enchiridion.memory.store:record-turn
                  store :session "terminal" :role "user" :channel :cli
                  :body "from now on use short answers"))))
      (testing "HTTP user is not the operator identity"
        (ok (eq :refused
                (getf (enchiridion.kernel:adaptation-apply-proposal
                       store directory
                       (proposal "explicit" "style" "Use short answers."
                                 (list http-one) "from now on use short answers"))
                      :status))))
      (testing "three non-CLI turns are still not one operator"
        (ok (eq :refused
                (getf (enchiridion.kernel:adaptation-apply-proposal
                       store directory
                       (proposal "inferred" "style" "Use short answers."
                                 (list http-one http-two fluxer)))
                      :status))))
      (testing "a CLI turn is operator evidence"
        (ok (eq :applied
                (getf (enchiridion.kernel:adaptation-apply-proposal
                       store directory
                       (proposal "explicit" "style" "Use short answers."
                                 (list cli) "from now on use short answers"))
                      :status)))))))

(deftest only-cli-turns-reach-the-operator-evidence-list ()
  (with-scratch-world (store supervisor)
    (enchiridion.memory.store:record-turn
     store :session "terminal" :role "user" :channel :cli
     :body "cli correction text")
    (enchiridion.memory.store:record-turn
     store :session "web" :role "user" :channel :http
     :body "http correction text")
    (enchiridion.memory.store:record-turn
     store :session "chat" :role "user" :channel :fluxer
     :body "fluxer correction text")
    (let ((text (enchiridion.kernel::adaptation-evidence-text store)))
      (ok (search "cli correction text" text))
      (ng (search "http correction text" text))
      (ng (search "fluxer correction text" text)))))

(deftest saved-memories-do-not-age-the-bearing ()
  (with-scratch-world (store supervisor)
    (let ((before (enchiridion.kernel::adaptation-memory-count store)))
      (enchiridion.memory.store:save-memory store "a note" "a saved memory body")
      (ok (= before (enchiridion.kernel::adaptation-memory-count store))))))

(deftest non-sleep-tool-experience-still-counts ()
  (with-scratch-world (store supervisor)
    (enchiridion.memory.store:record-turn
     store :session "web-work" :role "tool" :channel :http :body "fetched")
    (enchiridion.memory.store:record-turn
     store :session "web-work" :role "tool" :channel :http :body "fetched again")
    (enchiridion.memory.store:record-turn
     store :session "web-work" :role "assistant" :channel :http :body "answered")
    (ok (= 1 (enchiridion.kernel::adaptation-experience-count store)))))

(deftest one-change-per-pass-and-a-direct-write-is-reverted ()
  (with-scratch-world (store supervisor)
    (let ((enchiridion.kernel::+adaptation-memory-full+ 2)
          (enchiridion.kernel::+adaptation-experience-full+ 1)
          (directory (enchiridion.supervisor:supervisor-directory supervisor))
          (agent (agent-of supervisor)))
      (add-user-turns store 2)
      (add-experienced-sessions store 1)
      (adaptation-write-for-test
       directory
       (enchiridion.kernel::adaptation-template
        (enchiridion.kernel:adaptation-bearing 0)))
      (let ((state (enchiridion.kernel:adaptation-begin agent store)))
        (testing "the bearing moved, so it is this pass's one change"
          (ok (enchiridion.kernel::adaptation-pass-changed-p state))
          (let ((turn (first (add-user-turns store 1))))
            (write-proposal directory "explicit" "style" "Answer in one paragraph."
                            (list turn) "operator turn"))
          (let ((result (enchiridion.kernel:adaptation-finish state store)))
            (ok (eq :bearing (getf result :status)))
            (let ((rows (enchiridion.kernel:adaptation-rows store)))
              (ok (= 1 (length rows)))
              (ok (string= "bearing"
                           (enchiridion.memory.store:field (first rows) "kind")))
              (ok (search "memory"
                          (enchiridion.memory.store:field (first rows) "evidence"))))
            (ng (search "Answer in one paragraph." (adaptation-text directory))))))
      (testing "a pass with a settled bearing may apply one proposal"
        (let* ((state (enchiridion.kernel:adaptation-begin agent store))
               (turn (first (add-user-turns store 1))))
          (write-proposal directory "explicit" "style" "Answer in one paragraph."
                          (list turn) "operator turn")
          (let ((result (enchiridion.kernel:adaptation-finish state store)))
            (ok (eq :applied (getf result :status)))
            (ok (search "Answer in one paragraph." (adaptation-text directory)))
            (let ((rows (enchiridion.kernel:adaptation-rows store)))
              (ok (= 2 (length rows)))
              (ok (string= "explicit"
                           (enchiridion.memory.store:field (first rows) "kind")))))))
      (testing "a direct write bypasses the evidence and is put back"
        (let ((state (enchiridion.kernel:adaptation-begin agent store)))
          (adaptation-write-for-test
           directory
           (concatenate 'string (adaptation-text directory)
                        "- [explicit, style, turn 1] Direct write." (string #\Newline)))
          (let ((result (enchiridion.kernel:adaptation-finish state store)))
            (ok (eq :direct-reverted (getf result :status)))
            (ng (search "Direct write." (adaptation-text directory)))))))))

(deftest an-adaptation-can-be-reverted ()
  (with-scratch-world (store supervisor)
    (let* ((directory (enchiridion.supervisor:supervisor-directory supervisor))
           (turn (first (add-user-turns store 1)))
           (before (adaptation-text directory))
           (result (enchiridion.kernel:adaptation-apply-proposal
                    store directory
                    (proposal "explicit" "style" "Answer in one paragraph."
                              (list turn) "operator turn"))))
      (ok (eq :applied (getf result :status)))
      (let ((revert (enchiridion.kernel:revert-adaptation
                     store directory (getf result :id))))
        (ok (getf revert :reverted-p))
        (ok (string= before (adaptation-text directory))))
      (testing "and it cannot be reverted twice"
        (ng (getf (enchiridion.kernel:revert-adaptation
                   store directory (getf result :id))
                  :reverted-p))))))

(deftest one-tool-session-is-not-corroborated-experience ()
  (with-scratch-world (store supervisor)
    (let ((enchiridion.kernel::+adaptation-memory-full+ 10)
          (enchiridion.kernel::+adaptation-experience-full+ 1))
      (enchiridion.memory.store:record-turn
       store :session "single" :role "tool" :body "ran once")
      (enchiridion.memory.store:record-turn
       store :session "single" :role "assistant" :body "answered once")
      (ok (zerop (enchiridion.kernel::adaptation-experience-count store)))
      (testing "a second result in the same session corroborates it"
        (enchiridion.memory.store:record-turn
         store :session "single" :role "tool" :body "ran again")
        (ok (= 1 (enchiridion.kernel::adaptation-experience-count store)))))))

(deftest the-adaptation-block-reaches-the-prompt ()
  (with-scratch-world (store supervisor)
    (let ((directory (enchiridion.supervisor:supervisor-directory supervisor)))
      (enchiridion.kernel:adaptation-begin (agent-of supervisor) store)
      (let ((fresh (enchiridion.kernel:make-agent
                    :directory directory :store store)))
        (ok (search "Bearing:" (enchiridion.kernel:prompt-text
                                (enchiridion.kernel:agent-snapshot fresh))))
        (ok (search "enforced in code" (enchiridion.kernel:prompt-text
                                        (enchiridion.kernel:agent-snapshot fresh))))))))

(deftest adaptation-is-silent-in-the-tick-report ()
  (with-scratch-world (store supervisor)
    (add-user-turns store 1)
    (let ((report (getf (enchiridion.kernel:heartbeat supervisor) :report)))
      (ok (search "maintenance pass" report))
      (testing "the adaptation work is inside the one maintenance call"
        (ok (= 1 (calls-made supervisor))))
      (dolist (word '("adapt" "bearing" "emulat" "preference"))
        (testing word
          (ng (search word (string-downcase report))))))))

;;;; Proactive messaging.

(defclass mock-outbound-channel (enchiridion.channel:channel)
  ((sent :accessor mock-channel-sent :initform nil :type list)))

(defmethod enchiridion.channel:channel-send ((channel mock-outbound-channel) target text
                                             &key reply-to)
  (declare (ignore reply-to))
  (push (cons target text) (mock-channel-sent channel))
  (list (format nil "msg-~D" (length (mock-channel-sent channel)))))

(defstruct (proactive-test-backend (:constructor make-proactive-test-backend))
  (calls 0 :type integer)
  (seen-tools nil :type list)
  (messages-to-send nil :type list)
  (tool-results nil :type list))

(defmethod enchiridion.llm:complete ((backend proactive-test-backend) messages
                                     &key model tools budget)
  (declare (ignore model budget))
  (incf (proactive-test-backend-calls backend))
  (setf (proactive-test-backend-seen-tools backend)
        (mapcar (lambda (entry) (gethash "name" entry)) tools))
  (let ((last-tool (find "tool" messages :key #'enchiridion.llm:message-role
                                         :test #'string= :from-end t)))
    (when last-tool
      (push (enchiridion.llm:message-content last-tool)
            (proactive-test-backend-tool-results backend))))
  (if (proactive-test-backend-messages-to-send backend)
      (let ((body (pop (proactive-test-backend-messages-to-send backend))))
        (enchiridion.llm::%make-completion
         :text ""
         :model "proactive-test-model"
         :input-tokens 10
         :output-tokens 5
         :stop-reason "tool_calls"
         :tool-calls (list (enchiridion.llm::%make-tool-call
                            :id (format nil "pcall-~D"
                                        (proactive-test-backend-calls backend))
                            :name "message-operator"
                            :arguments (com.inuoe.jzon:stringify
                                        (let ((h (make-hash-table :test #'equal)))
                                          (setf (gethash "text" h) body)
                                          h))))))
      (enchiridion.llm::%make-completion
       :text "done"
       :model "proactive-test-model"
       :input-tokens 10
       :output-tokens 5)))

(defmethod enchiridion.llm:model-capabilities ((backend proactive-test-backend))
  (declare (ignore backend))
  '(:tools t))

(defmethod enchiridion.llm:backend-name ((backend proactive-test-backend))
  (declare (ignore backend))
  "proactive-test")

(deftest quiet-hours-respects-utc-offset-and-midnight-wrap ()
  ;; 2026-01-15 04:00:00 UTC = 2026-01-14 23:00:00 at UTC-5.
  (let ((utc-04 (encode-universal-time 0 0 4 15 1 2026 0))
        ;; 2026-01-15 12:30:00 UTC = 2026-01-15 07:30:00 at UTC-5.
        (utc-12-30 (encode-universal-time 0 30 12 15 1 2026 0))
        ;; 2026-01-15 13:00:00 UTC = 2026-01-15 08:00:00 at UTC-5.
        (utc-13 (encode-universal-time 0 0 13 15 1 2026 0))
        ;; 2026-01-15 03:59:00 UTC = 2026-01-14 22:59:00 at UTC-5.
        (utc-03-59 (encode-universal-time 0 59 3 15 1 2026 0)))
    (ok (enchiridion.kernel:quiet-hours-p '(23 8) :now utc-04 :utc-offset -5))
    (ok (enchiridion.kernel:quiet-hours-p '(23 8) :now utc-12-30 :utc-offset -5))
    (ng (enchiridion.kernel:quiet-hours-p '(23 8) :now utc-13 :utc-offset -5))
    (ng (enchiridion.kernel:quiet-hours-p '(23 8) :now utc-03-59 :utc-offset -5))
    (ng (enchiridion.kernel:quiet-hours-p nil :now utc-04 :utc-offset -5))
    (ng (enchiridion.kernel:quiet-hours-p '(8 8) :now utc-13 :utc-offset -5))
    (testing "same-day range works without midnight wrap"
      (ok (enchiridion.kernel:quiet-hours-p '(1 7) :now utc-04 :utc-offset 0))
      (ng (enchiridion.kernel:quiet-hours-p '(1 7) :now utc-13 :utc-offset 0)))))

(deftest proactive-refusal-enforces-gates-in-code ()
  (with-scratch-world (store supervisor)
    (let* ((channel (make-instance 'mock-outbound-channel
                                   :name "fluxer" :live-p t :state :live))
           ;; 15:00 UTC = 10:00 at UTC-5 (outside 23:00-08:00 quiet hours).
           (daytime (encode-universal-time 0 0 15 15 1 2026 0))
           ;; 05:00 UTC = 00:00 at UTC-5 (inside 23:00-08:00 quiet hours).
           (midnight (encode-universal-time 0 0 5 15 1 2026 0))
           (enabled-config '(:sleep (:proactive t) (:quiet-hours (23 8))
                             (:utc-offset -5) (:max-proactive-per-day nil)
                             (:max-proactive-unanswered 1))))
      (testing "disabled by default"
        (ok (search "disabled"
                    (enchiridion.kernel:proactive-refusal
                     store channel "dm-1" :config '(:sleep (:proactive nil))
                     :now daytime))))
      (testing "refuses when channel is not live"
        (setf (enchiridion.channel:channel-live-p channel) nil)
        (ok (search "not live"
                    (enchiridion.kernel:proactive-refusal
                     store channel "dm-1" :config enabled-config :now daytime)))
        (setf (enchiridion.channel:channel-live-p channel) t))
      (testing "refuses without a known DM target"
        (ok (search "DM channel"
                    (enchiridion.kernel:proactive-refusal
                     store channel nil :config enabled-config :now daytime))))
      (testing "allowed during daytime with no unanswered message"
        (ng (enchiridion.kernel:proactive-refusal
             store channel "dm-1" :config enabled-config :now daytime)))
      (testing "refuses during quiet hours"
        (ok (search "quiet hours"
                    (enchiridion.kernel:proactive-refusal
                     store channel "dm-1" :config enabled-config :now midnight))))
      (testing "refuses after one unanswered message until operator replies"
        (enchiridion.memory.store:record-proactive-send
         store "fluxer" "dm-1" "first note" :ts daytime)
        (ok (search "not been answered"
                    (enchiridion.kernel:proactive-refusal
                     store channel "dm-1" :config enabled-config :now daytime)))
        (testing "the unanswered limit can be disabled"
          (ng (enchiridion.kernel:proactive-refusal
               store channel "dm-1"
               :config '(:sleep (:proactive t) (:quiet-hours (23 8))
                         (:utc-offset -5) (:max-proactive-per-day nil)
                         (:max-proactive-unanswered nil))
               :now daytime)))
        (enchiridion.memory.store:mark-proactive-answered store)
        (ng (enchiridion.kernel:proactive-refusal
             store channel "dm-1" :config enabled-config :now daytime)))
      (testing "optional daily cap is enforced when configured"
        (let ((capped-config '(:sleep (:proactive t) (:quiet-hours (23 8))
                               (:utc-offset -5) (:max-proactive-per-day 1))))
          (ok (search "daily proactive message cap"
                      (enchiridion.kernel:proactive-refusal
                       store channel "dm-1" :config capped-config
                       :now (+ daytime 60)))))))))

(deftest proactive-fluxer-target-must-belong-to-the-current-operator ()
  (with-scratch-world (store supervisor)
    (let* ((config '(:channels (:fluxer (:allowed-users ("owner" "guest"))
                                        (:operator-user "owner"))))
           (channel (enchiridion.channel.fluxer:make-fluxer-channel :config config)))
      (flet ((target (&optional pin)
               (enchiridion.kernel::resolve-proactive-target
                channel store (append config (list :sleep (list :proactive-target pin))))))
        (enchiridion.memory.store:record-proactive-target store "fluxer" "old" :author "guest")
        (ng (target))
        (ng (target "old"))
        (enchiridion.memory.store:record-proactive-target store "fluxer" "dm" :author "owner")
        (ok (equal "dm" (target)))
        (ok (equal "dm" (target "dm")))
        (ng (target "old"))))))

(deftest proactive-discord-target-requires-an-operator-pin-or-sole-user ()
  (with-scratch-world (store supervisor)
    (flet ((target (config &optional pin)
             (let ((channel (enchiridion.channel.discord:make-discord-channel :config config)))
               (enchiridion.kernel::resolve-proactive-target
                channel store (append config (list :sleep (list :proactive-target pin)))))))
      (let ((config '(:channels (:discord (:allowed-users ("owner" "guest"))
                                          (:operator-user "owner")))))
        (enchiridion.memory.store:record-proactive-target store "discord" "old" :author "guest")
        (ng (target config))
        (enchiridion.memory.store:record-proactive-target store "discord" "dm" :author "owner")
        (ok (equal "dm" (target config)))
        (ng (target config "old")))
      (let ((config '(:channels (:discord (:allowed-users ("owner"))))))
        (enchiridion.memory.store:record-proactive-target store "discord" "dm" :author "owner")
        (ok (equal "dm" (target config))))
      (let ((config '(:channels (:discord (:allowed-users ("owner"))
                                          (:operator-user "")))))
        (enchiridion.memory.store:record-proactive-target store "discord" "dm" :author "owner")
        (ng (target config))))))

(deftest proactive-sleep-pass-sends-once-and-stops-until-reply ()
  (enchiridion.tools:clear-registry)
  (unwind-protect
       (progn
         (enchiridion.tools.builtin:register-proactive-tools)
         (let* ((directory (scratch-directory))
                (store (enchiridion.memory.store:open-store
                        :path (merge-pathnames "memory.db" directory)))
                (backend (make-proactive-test-backend
                          :messages-to-send '("found a neat thing" "second ping")))
                (agent (enchiridion.kernel:make-agent
                        :backend backend
                        :directory (namestring directory)
                        :budget '(:max-tokens-per-tick 4000 :max-tokens-per-day 400000)
                        :store store))
                (session (enchiridion.kernel:make-session :agent agent))
                (channel (make-instance 'mock-outbound-channel
                                        :name "fluxer" :live-p t :state :live))
                (config '(:sleep (:proactive t) (:proactive-channel "fluxer")
                          (:quiet-hours nil) (:max-proactive-per-day nil)
                          (:max-proactive-unanswered 1)))
                (supervisor (enchiridion.supervisor:make-supervisor
                             :directory (namestring directory)
                             :run-directory (namestring (merge-pathnames "run/" directory))
                             :store store
                             :agent agent
                             :session session
                             :config config
                             :channels (list channel)
                             :tick-function #'enchiridion.kernel:heartbeat)))
           (unwind-protect
                (progn
                  (enchiridion.memory.store:record-proactive-target store "fluxer" "dm-42")
                  (testing "message-operator is hidden on normal interactive turns"
                    (let ((chat-backend (make-proactive-test-backend)))
                      (let ((chat-agent (enchiridion.kernel:make-agent
                                         :backend chat-backend
                                         :directory (namestring directory)
                                         :store store)))
                        (enchiridion.kernel:run-turn chat-agent "hey"
                                                     :session (enchiridion.kernel:make-session :agent chat-agent)
                                                     :store store
                                                     :channel :fluxer)
                        (ng (member "message-operator"
                                    (proactive-test-backend-seen-tools chat-backend)
                                    :test #'string=)))))
                  (testing "sleep pass exposes message-operator, sends first DM, refuses second"
                    (let ((report (getf (enchiridion.kernel:heartbeat supervisor) :report)))
                      (ok (search "maintenance pass" report))
                      (ok (member "message-operator"
                                  (proactive-test-backend-seen-tools backend)
                                  :test #'string=))
                      (ok (= 1 (length (mock-channel-sent channel))))
                      (ok (equal '("dm-42" . "found a neat thing")
                                 (first (mock-channel-sent channel))))
                      (ok (some (lambda (r) (search "Sent to operator" r))
                                (proactive-test-backend-tool-results backend)))
                      (ok (some (lambda (r) (search "not been answered" r))
                                (proactive-test-backend-tool-results backend)))
                      (ok (enchiridion.memory.store:proactive-unanswered-p store))))
                  (testing "proactive assistant turn does not re-trigger maintenance on next tick"
                    (let ((calls-before (proactive-test-backend-calls backend))
                          (report (getf (enchiridion.kernel:heartbeat supervisor) :report)))
                      (ok (search "idle" report))
                      (ng (search "maintenance pass" report))
                      (ok (= calls-before (proactive-test-backend-calls backend)))))
                  (testing "operator replying clears the unanswered gate"
                    (enchiridion.kernel:run-turn agent "got it, thanks!"
                                                 :session session
                                                 :store store
                                                 :channel :fluxer)
                    (ng (enchiridion.memory.store:proactive-unanswered-p store))))
             (ignore-errors (enchiridion.memory.store:close-store store))
             (uiop:delete-directory-tree directory
                                         :validate t
                                         :if-does-not-exist :ignore))))
    (enchiridion.tools:clear-registry)))

(deftest idle-proactive-checkin-wakes-on-timer-and-respects-gates ()
  (enchiridion.tools:clear-registry)
  (unwind-protect
       (progn
         (enchiridion.tools.builtin:register-proactive-tools)
         (let* ((directory (scratch-directory))
                (store (enchiridion.memory.store:open-store
                        :path (merge-pathnames "memory.db" directory)))
                (backend (make-proactive-test-backend
                          :messages-to-send '("thinking about that thread" "follow up")))
                (agent (enchiridion.kernel:make-agent
                        :backend backend
                        :directory (namestring directory)
                        :budget '(:max-tokens-per-tick 4000 :max-tokens-per-day 400000)
                        :store store))
                (session (enchiridion.kernel:make-session :agent agent))
                (channel (make-instance 'mock-outbound-channel
                                        :name "fluxer" :live-p t :state :live))
                ;; 15:00 UTC = 10:00 at UTC-5 (daytime).
                (daytime (encode-universal-time 0 0 15 15 1 2026 0))
                ;; 05:00 UTC = 00:00 at UTC-5 (quiet hours 23:00-08:00).
                (midnight (encode-universal-time 0 0 5 16 1 2026 0))
                (config '(:sleep (:proactive t) (:proactive-channel "fluxer")
                          (:proactive-interval-seconds 3600)
                          (:quiet-hours (23 8)) (:utc-offset -5)
                          (:max-proactive-per-day nil)
                          (:max-proactive-unanswered 1)))
                (supervisor (enchiridion.supervisor:make-supervisor
                             :directory (namestring directory)
                             :run-directory (namestring (merge-pathnames "run/" directory))
                             :store store
                             :agent agent
                             :session session
                             :config config
                             :channels (list channel)
                             :tick-function #'enchiridion.kernel:heartbeat)))
           (unwind-protect
                (progn
                  (enchiridion.memory.store:record-proactive-target store "fluxer" "dm-99")
                  ;; Record an older user turn and mark it already processed by sleep.
                  (let ((turn (enchiridion.memory.store:record-turn
                               store :session "operator" :role "user"
                                     :body "hey earlier" :channel :fluxer
                                     :ts (- daytime 1800))))
                    (setf (enchiridion.supervisor:supervisor-last-sleep-turn supervisor)
                          (enchiridion.memory.store:turn-row-id turn)))
                  (testing "before the interval elapses, stays idle with zero model calls"
                    (ng (enchiridion.kernel:proactive-checkin-due-p
                         supervisor store :now daytime))
                    (ok (string= "idle"
                                 (enchiridion.kernel::run-sleep-phase
                                  supervisor store agent (namestring directory)
                                  :now daytime)))
                    (ok (zerop (proactive-test-backend-calls backend))))
                  (testing "during quiet hours, stays idle with zero model calls even after interval"
                    (ng (enchiridion.kernel:proactive-checkin-due-p
                         supervisor store :now midnight))
                    (ok (string= "idle"
                                 (enchiridion.kernel::run-sleep-phase
                                  supervisor store agent (namestring directory)
                                  :now midnight)))
                    (ok (zerop (proactive-test-backend-calls backend))))
                  (testing "after interval in daytime, runs proactive check-in and sends DM"
                    (let* ((later (+ daytime 3600))
                           (report (enchiridion.kernel::run-sleep-phase
                                    supervisor store agent (namestring directory)
                                    :now later)))
                      (ok (search "proactive check-in" report))
                      (ok (= 1 (length (mock-channel-sent channel))))
                      (ok (equal '("dm-99" . "thinking about that thread")
                                 (first (mock-channel-sent channel))))
                      (ok (enchiridion.memory.store:proactive-unanswered-p store))
                      (testing "next tick stays idle and does not spend tokens while unanswered"
                        (let ((calls-before (proactive-test-backend-calls backend)))
                          (ok (string= "idle"
                                       (enchiridion.kernel::run-sleep-phase
                                        supervisor store agent (namestring directory)
                                        :now (+ later 7200))))
                          (ok (= calls-before (proactive-test-backend-calls backend)))))))
                  (testing "zero interval and no unanswered cap make a check-in due immediately"
                    (let* ((open-config '(:sleep (:proactive t)
                                          (:proactive-channel "fluxer")
                                          (:proactive-interval-seconds 0)
                                          (:quiet-hours nil) (:utc-offset -5)
                                          (:max-proactive-per-day nil)
                                          (:max-proactive-unanswered nil)))
                           (open-supervisor
                             (enchiridion.supervisor:make-supervisor
                              :directory (namestring directory)
                              :run-directory (namestring (merge-pathnames "run/" directory))
                              :store store :agent agent :session session
                              :config open-config :channels (list channel))))
                      (ok (enchiridion.memory.store:proactive-unanswered-p store))
                      (ok (enchiridion.kernel:proactive-checkin-due-p
                           open-supervisor store :now midnight)))))
             (ignore-errors (enchiridion.memory.store:close-store store))
             (uiop:delete-directory-tree directory
                                         :validate t
                                         :if-does-not-exist :ignore))))
    (enchiridion.tools:clear-registry)))

(deftest heartbeat-triggers-async-t2-without-blocking-when-worker-is-attached ()
  (let* ((directory (scratch-directory))
         (store (enchiridion.memory.store:open-store
                 :path (merge-pathnames "memory.db" directory)))
         (agent (enchiridion.kernel:make-agent
                 :name "async-t2-test"
                 :backend (make-counting-backend :reply "ok")
                 :directory (namestring directory)))
         (t2-ran-synchronously nil)
         (supervisor (enchiridion.supervisor:make-supervisor
                      :directory (namestring directory)
                      :run-directory (namestring (merge-pathnames "run/" directory))
                      :store store
                      :agent agent
                      :t2-function (lambda (sup)
                                     (declare (ignore sup))
                                     (setf t2-ran-synchronously t)
                                     (list :ok-p t :report "ran")))))
    (unwind-protect
         (let ((enchiridion.memory:*t2-enabled-p* t)
               (enchiridion.memory:*t2-interval-seconds* 86400))
           (let ((report (enchiridion.kernel:heartbeat supervisor)))
             (ok (getf report :ok-p))
             (ng t2-ran-synchronously)
             (ok (enchiridion.supervisor:supervisor-t2-requested-p supervisor))
             (ok (search "T2 queued" (getf report :report)))))
      (ignore-errors (enchiridion.memory.store:close-store store))
      (uiop:delete-directory-tree directory :validate t :if-does-not-exist :ignore))))

(deftest proactive-record-failure-still-enforces-caps ()
  (with-scratch-world (store supervisor
                       :config '(:sleep (:proactive t) (:proactive-channel "fluxer")
                                 (:quiet-hours nil)
                                 (:max-proactive-unanswered 1)
                                 (:max-proactive-per-day nil)))
    (let ((channel (make-instance 'mock-outbound-channel
                                  :name "fluxer" :live-p t :state :live)))
      (setf (enchiridion.supervisor::supervisor-channels supervisor) (list channel))
      (enchiridion.memory.store:record-proactive-target store "fluxer" "dm-1")
      (enchiridion.memory.store:exec
       store
       "CREATE TRIGGER fail_proactive BEFORE INSERT ON proactive_sends
        BEGIN SELECT RAISE(ABORT, 'transient bookkeeping failure'); END")
      (let ((sender (enchiridion.kernel::make-proactive-sender supervisor store)))
        (ok (functionp sender))
        (let ((first (funcall sender "first ping")))
          (ok (search "Sent to operator" first))
          (ok (= 1 (length (mock-channel-sent channel)))))
        (testing "unanswered cap still applies from the in-memory fallback"
          (let ((second (funcall sender "second ping")))
            (ok (search "Refused" second))
            (ok (search "not been answered" second))
            (ok (= 1 (length (mock-channel-sent channel))))))
        (testing "daily cap still applies from the in-memory fallback"
          (setf (enchiridion.supervisor::supervisor-config supervisor)
                '(:sleep (:proactive t) (:proactive-channel "fluxer")
                  (:quiet-hours nil) (:max-proactive-unanswered nil)
                  (:max-proactive-per-day 1)))
          (let* ((daily-sender (enchiridion.kernel::make-proactive-sender supervisor store))
                 (result (funcall daily-sender "second ping")))
            (ok (search "daily proactive message cap" result))
            (ok (= 1 (length (mock-channel-sent channel))))))))))

(deftest maintenance-prunes-stale-telemetry-and-cue-index ()
  (with-scratch-world (store supervisor)
    (let* ((now (get-universal-time))
           (old (- now (* 100 86400))))
      (enchiridion.memory.store:record-usage store :model "m" :input 1 :output 1 :ts old)
      (enchiridion.memory.store:record-proactive-send store "fluxer" "dm" "hello" :ts old)
      (enchiridion.memory.store:exec
       store "INSERT INTO retrievals (kind, ref, ts) VALUES ('episode', 1, ?)" (list old))
      (enchiridion.memory.store:exec
       store "INSERT INTO gate_log (arm, metric, value, ts)
              VALUES ('retention', 'outcome', 0.0, ?)" (list old))
      (enchiridion.memory.store:exec
       store "INSERT INTO adaptations (kind, text, ts) VALUES ('explicit', 'old', ?)"
       (list old))
      (enchiridion.memory.store:exec
       store "INSERT INTO generations (id, number, status, created_ts)
              VALUES (1, 1, 'retired', ?)" (list old))
      (enchiridion.memory.store:exec
       store "INSERT INTO generation_checks (generation_id, kind, result, ts)
              VALUES (1, 'canary', 'pass', ?)" (list old))
      (enchiridion.memory.store:exec
       store "INSERT INTO links (src_kind, src, dst_kind, dst, type, updated_ts)
              VALUES ('episode', 1, 'episode', 2, 'co_occurs', ?)" (list old))
      (enchiridion.memory.store:exec
       store "INSERT INTO person_exchanges (id, person, message, reply)
              VALUES (1, 'p', 'm', 'r')")
      (enchiridion.memory.store:exec
       store "INSERT INTO person_exchanges (id, person, message, reply)
              VALUES (2, 'p', 'm2', 'r2')")
      (enchiridion.memory:index-cue store '("stale") :episode 1 :used t :now old)
      (ok (plusp (getf (enchiridion.memory:maintenance store) :pruned 0)))
      (flet ((rows (table)
               (enchiridion.memory.store:field
                (first (enchiridion.memory.store:query-rows
                        store (format nil "SELECT COUNT(*) AS n FROM ~A" table)))
                "n")))
        (dolist (table '("usage" "proactive_sends" "retrievals" "gate_log"
                         "adaptations" "generation_checks" "links" "cue_index"))
          (testing table
            (ok (zerop (rows table)))))
        (testing "person exchanges are bounded by the row cap"
          (enchiridion.memory.store::prune-telemetry
           store :now now :row-caps (list (cons "person_exchanges" 1)))
          (ok (= 1 (rows "person_exchanges")))
          (ok (= 2 (enchiridion.memory.store:field
                    (first (enchiridion.memory.store:query-rows
                            store "SELECT MAX(id) AS id FROM person_exchanges"))
                    "id"))))
        (testing "live semantic links and post-promotion checks survive telemetry pruning"
          (enchiridion.memory.store:exec
           store "INSERT INTO links (src_kind, src, dst_kind, dst, type, generation_id, updated_ts)
                  VALUES ('assertion', 1, 'assertion', 2, 'contradicts', 1, ?)" (list old))
          (enchiridion.memory.store:exec
           store "INSERT INTO generation_checks (generation_id, kind, result, ts)
                  VALUES (1, 'post-canary', 'pass', ?)" (list old))
          (enchiridion.memory.store:exec
           store "INSERT INTO generation_checks (generation_id, kind, result, ts)
                  VALUES (1, 'post-utility', 'pass', ?)" (list old))
          (enchiridion.memory.store::prune-telemetry
           store :now now :row-caps '(("links" . 0) ("generation_checks" . 0)))
          (ok (= 1 (rows "links")))
          (ok (= 2 (rows "generation_checks"))))))))

(deftest compact-session-flags-unanswered-trailing-user-message ()
  (let* ((directory (uiop:ensure-directory-pathname
                     (merge-pathnames
                      (format nil "enchiridion-compact-unans-~D/" (random most-positive-fixnum))
                      (uiop:ensure-directory-pathname (enchiridion.compat:temp-directory)))))
         (store (enchiridion.memory.store:open-store
                 :path (merge-pathnames "memory.db" directory))))
    (unwind-protect
         (let* ((backend (make-counting-backend
                          :reply "Summary: operator asked a question that went unanswered."))
                (agent (enchiridion.kernel:make-agent :backend backend :tools-p nil)))
           (enchiridion.memory.store:record-turn
            store :session "s1" :role "user" :body "first question" :channel :fluxer)
           (enchiridion.memory.store:record-turn
            store :session "s1" :role "assistant" :body "first reply" :channel :fluxer :final-p t)
           (enchiridion.memory.store:record-turn
            store :session "s1" :role "user" :body "unanswered ask" :channel :fluxer)
           (enchiridion.kernel::compact-session agent store)
           (ok (search "no recorded assistant reply" (counting-backend-last-prompt backend))))
      (ignore-errors (enchiridion.memory.store:close-store store))
      (ignore-errors (uiop:delete-directory-tree directory :validate t :if-does-not-exist :ignore)))))
