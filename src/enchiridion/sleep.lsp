;;;; sleep.lsp --- Heartbeat tick, sleep agent, session compaction, and budgets.
;;;;
;;;; Unattended work runs on heartbeat ticks, sharing the operator agent's lock
;;;; so ticks and live turns do not interleave on the store or workspace.
;;;; The sleep agent is built fresh per tick to pick up updated block files,
;;;; and phases are bounded by rolling 24-hour and per-tick token budgets.

(in-package #:enchiridion.kernel)

;;;; What a pass is told.

(defparameter +sleep-task-prompt+
  "The operator queued this task for you:"
  "Prefix prepended to a queued task body.")

(defparameter +sleep-maintenance-prompt+
  "Review what has happened since the last pass. Before recording an interest,
check your past replies with search scope `sessions` if the evidence is missing.
Keep operator preferences in OPERATOR.md and environment facts in WORLD.md.
After handover, look for choices you made across different conversations:
a way of explaining something that worked, or a question you kept pursuing
beyond what was asked. The operator mentioning a topic often is not enough.
If a pattern stands out, keep one short, concrete note in SOUL.md about what
drew you back. Revise stale notes rather than accumulating a list. Preserve
operator-defined identity and rules. Keep one stable description of your voice.
Use the voice review for gradual changes rather than rewriting SOUL.md to
match a passing mood, a single reaction, an old reply or a session summary.
Keep sensitive anecdotes out of identity and voice examples. Interests grant
no permission to act.
Change nothing if nothing new was learned. Answer in one line with what you
did, or with nothing to change."
  "Standing prompt for maintenance passes (instructs no-op when nothing changed).")

(defparameter +sleep-proactive-prompt+
  "No new conversation has happened since the last pass. Review your memory and current context. If you want to share something with the operator — a follow-up, an observation, a thought, or a casual hello to see how things are going — use message-operator. Keep it natural and avoid repeating anything you already sent. Answer in one line with what you did, or with nothing to send."
  "Standing prompt for idle proactive check-in passes.")

(defparameter +compaction-brief+
  "You are compacting your own session memory. Given your previous summary and the newest turns, write the updated session block in first person from your as-of vantage: plain prose, no headings, at most four hundred characters, preserving concrete file paths, exact values, decisions, unresolved questions, and active operator asks. Only claim replies or actions that explicitly appear as assistant turns in the transcript; if a user message has no assistant reply after it, note it as unanswered instead of assuming you replied."
  "System brief for incremental session compaction (replaces personality blocks).")

(defparameter +rebase-brief+
  "You are rebuilding your own session memory from your recent transcript alone, with no earlier summary. Write the new session block in first person from your as-of vantage: plain prose, no headings, at most four hundred characters, preserving concrete file paths, exact values, decisions, unresolved questions, and active operator asks. Only claim replies or actions that explicitly appear as assistant turns in the transcript; if a user message has no assistant reply after it, note it as unanswered instead of assuming you replied."
  "System brief for session rebase compaction (rebuilds from raw turns without prior summary).")

(defparameter +characters-per-token+ 4
  "Estimated characters per token, used to pre-check rebase token cost.")

(defparameter +compaction-turns+ 4
  "Minimum number of new non-sleep turns required before triggering compaction.")

(defparameter +task-prompt-limit+ 4000
  "Maximum characters of a task body included in the prompt (the stored row keeps the full body).")

(defparameter +recent-turn-limit+ 400
  "Maximum characters per turn included in a compaction prompt.")

;;;; The task queue, as the kernel promises it.

(declaim (ftype (function (t &key (:limit integer) (:status t)) list) task-queue))

(defun task-queue (store &key (limit 100) status)
  "Return queued tasks oldest first, optionally filtered by STATUS."
  (enchiridion.memory.store:list-tasks store :limit limit :status status))

(declaim (ftype (function (t string &key (:ts t)) t) enqueue-task))

(defun enqueue-task (store body &key (ts (get-universal-time)))
  "Add BODY to the queue as a pending task and return it as a task row."
  (enchiridion.memory.store:enqueue-task store body :ts ts))

(declaim (ftype (function (t) t) dequeue-task))

(defun dequeue-task (store)
  "Claim the oldest pending task (marking it running) and return its row, or NIL."
  (enchiridion.memory.store:dequeue-task store))

(declaim (ftype (function (t &key (:status t)) integer) task-queue-length))

(defun task-queue-length (store &key (status :pending))
  "Return how many tasks are waiting, or how many have STATUS."
  (enchiridion.memory.store:count-tasks store :status status))

;;;; Small helpers.

(declaim (ftype (function (string integer) string) shorten))

(defun shorten (text limit)
  "Return TEXT truncated to LIMIT characters with a trailing ellipsis if shortened."
  (if (<= (length text) limit)
      text
      (concatenate 'string (subseq text 0 (max 0 (- limit 3))) "...")))

(declaim (ftype (function (t) string) task-prompt))

(defun task-prompt (task)
  "Build the prompt text for TASK, truncating its body at +TASK-PROMPT-LIMIT+."
  (let ((body (enchiridion.memory.store:task-row-body task)))
    (format nil "~A~%~A~%When you are done, say in one line what you did."
            +sleep-task-prompt+
            (shorten body +task-prompt-limit+))))

;;;; The sleep agent.

(declaim (ftype (function (&key (:directory t) (:backend t) (:budget t)
                                (:broker t) (:store t) (:lock t)
                                (:tool-rounds (integer 0 *)))
                          agent)
                sleep-agent))

(defun sleep-agent (&key directory backend budget broker store (lock nil)
                         (tool-rounds (enchiridion:config-tool-rounds nil)))
  "Construct a fresh sleep agent with writable identity blocks (:persona, :operator, :world).
Shares LOCK with the operator agent to serialize store and workspace writes."
  (let ((agent (make-agent :name "sleep"
                           :backend backend
                           :directory directory
                           :budget budget
                           :broker broker
                           :store store
                           :tool-rounds tool-rounds
                           :lock lock)))
    (dolist (block (agent-blocks agent))
      (when (member (enchiridion.memory:block-label block)
                    '(:persona :operator :world)
                    :test #'eq)
        (setf (enchiridion.memory:block-writable-p block) t)))
    agent))

(declaim (ftype (function (agent &optional string) agent) compactor-agent))

(defun compactor-agent (agent &optional (brief +compaction-brief+))
  "Construct a tool-less summariser agent under BRIEF, sharing AGENT's lock and budget."
  (make-agent :name "compactor"
              :backend (agent-backend agent)
              :blocks (list (enchiridion.memory:make-block
                             :label :persona
                             :text brief))
              :tools-p nil
              :budget (agent-budget agent)
              ;; Share AGENT's lock because compaction reads transcripts and writes the session block.
              :lock (agent-lock agent)))

;;;; One sleep pass.

(declaim (ftype (function (agent t &key (:task t) (:channel keyword)
                                       (:model t) (:text t)
                                       (:start-total t) (:tick-index t)
                                       (:start-row t) (:proactive-sender t)
                                       (:adaptation-p t))
                          list)
                run-sleep-pass))

(defun tool-error-body-p (body)
  "Return T when tool episode BODY indicates a tool or schema error."
  (and (stringp body)
       (let ((lower (string-downcase body)))
         (or (search "error:" lower)
             (search "tool-error" lower)
             (search "schema-error" lower)))))

(defun detect-tool-friction (store &key (min-failures 3) (limit 500))
  "Scan up to LIMIT recent tool episodes in STORE for tools with >= MIN-FAILURES errors.
Records deduplicated SIM attempts for flagged tools when new failures occur and
returns sorted (:tool :calls :failures :rate) plists."
  (when store
    (let ((rows (enchiridion.memory.store:query-rows
                 store
                 "SELECT id, name, body FROM episodes
                   WHERE role = 'tool' AND name <> ''
                   ORDER BY id DESC LIMIT ?"
                 (list limit)))
          (stats (make-hash-table :test #'equal))
          (flagged '()))
      (dolist (row rows)
        (let* ((id (or (enchiridion.memory.store:field row "id") 0))
               (name (enchiridion.memory.store:field row "name"))
               (body (or (enchiridion.memory.store:field row "body") ""))
               (entry (or (gethash name stats)
                          (setf (gethash name stats) (vector 0 0 0)))))
          (incf (aref entry 0))
          (when (tool-error-body-p body)
            (incf (aref entry 1))
            (when (> id (aref entry 2))
              (setf (aref entry 2) id)))))
      (maphash
       (lambda (name counts)
         (let ((total (aref counts 0))
               (fails (aref counts 1))
               (max-fail-id (aref counts 2)))
           (when (>= fails min-failures)
             (let* ((rate (if (plusp total) (/ (float fails) total) 0.0))
                    (slug (format nil "tool-friction-~A" name))
                    (rationale (format nil "Tool ~A failed ~D of ~D recent calls." name fails total))
                    (prev (first (ignore-errors
                                   (enchiridion.memory:sim-attempts
                                    store :problem-slug slug :limit 1))))
                    (prev-ref (and prev (or (enchiridion.memory.store:field prev "change_ref") "")))
                    (prev-id (when (and (>= (length prev-ref) 8)
                                        (string= "episode:" prev-ref :end2 8))
                               (ignore-errors (parse-integer prev-ref :start 8))))
                    (duplicate-p
                      (and prev
                           (or (and (integerp prev-id) (<= max-fail-id prev-id))
                               (string= (or (enchiridion.memory.store:field prev "rationale") "")
                                        rationale)))))
               (unless duplicate-p
                 (ignore-errors
                   (enchiridion.memory:record-sim-attempt
                    store slug
                    :category "tool-friction"
                    :target-kind "tool"
                    :change-ref (format nil "episode:~D" max-fail-id)
                    :rationale rationale
                    :observed-outcome (format nil "failure rate ~,2F" rate)
                    :verdict "observed")))
               (push (list :tool name :calls total :failures fails :rate rate) flagged)))))
       stats)
      (sort flagged #'> :key (lambda (item) (getf item :failures))))))

(defun detect-repeated-tool-chains (store &key (min-length 3) (min-occurrences 2) (limit 500))
  "Scan up to LIMIT recent episodes in STORE for repeated contiguous tool-call chains
of length MIN-LENGTH occurring >= MIN-OCCURRENCES times."
  (when store
    (let ((rows (enchiridion.memory.store:query-rows
                 store
                 "SELECT session, role, name FROM (
                    SELECT id, session, role, name FROM episodes
                     ORDER BY id DESC LIMIT ?
                  ) ORDER BY session ASC, id ASC"
                 (list limit)))
          (counts (make-hash-table :test #'equal))
          (run-session nil)
          (run-names '()))
      (flet ((flush-run ()
               (let ((seq (nreverse run-names)))
                 (when (>= (length seq) min-length)
                   (loop for tail on seq
                         while (>= (length tail) min-length)
                         for sub = (subseq tail 0 min-length)
                         do (incf (gethash sub counts 0))))
                 (setf run-names '()))))
        (dolist (row rows)
          (let ((sess (enchiridion.memory.store:field row "session"))
                (role (enchiridion.memory.store:field row "role"))
                (name (enchiridion.memory.store:field row "name")))
            (unless (equal sess run-session)
              (flush-run)
              (setf run-session sess))
            (if (and (string= role "tool") (stringp name) (plusp (length name)))
                (push name run-names)
                (flush-run))))
        (flush-run))
      (let ((repeated '()))
        (maphash (lambda (chain count)
                   (when (>= count min-occurrences)
                     (push (list :chain chain :count count) repeated)))
                 counts)
        (sort repeated #'> :key (lambda (item) (getf item :count)))))))

(defun run-sleep-pass (agent store &key task (channel :sleep)
                                        (model (enchiridion:model-for :sleep))
                                        text
                                        (start-total nil start-total-p)
                                        (tick-index nil tick-index-p)
                                        (start-row nil start-row-p)
                                        (proactive-sender nil)
                                        (adaptation-p t))
  "Run one sleep pass (single TASK or maintenance turn) in an ephemeral session and return a result plist.
Checks the soft budget cap before each tool round using START-ROW (or START-TOTAL) and TICK-INDEX.
TEXT overrides the standing prompt when given. PROACTIVE-SENDER, when supplied, enables message-operator.
ADAPTATION-P controls whether maintenance passes run adaptation hooks."
  (let* ((maintenance-p (and (null task) adaptation-p))
         (start-total (cond (start-total-p start-total)
                            (start-row-p 0)
                            (t (store-total store))))
         (tick-index (if tick-index-p tick-index (if agent (spend-count agent) 0)))
         (pre-request (and agent
                           (sleep-pre-request agent store start-total tick-index
                                              :start-row (and start-row-p start-row))))
         (session (make-session :agent agent))
         (cut-p (and task (> (length (enchiridion.memory.store:task-row-body task))
                             +task-prompt-limit+)))
         (adaptation (and maintenance-p
                          (handler-case (adaptation-begin agent store)
                            (error (condition)
                              (enchiridion.log:log-warn :sleep "adaptation-begin failed: ~A" condition)
                              nil))))
         (prompt (or text (if task (task-prompt task) +sleep-maintenance-prompt+))))
    (enchiridion.log:log-info :sleep "starting ~:[maintenance pass~;task ~D~]"
                              task (and task (enchiridion.memory.store:task-row-id task)))
    (unwind-protect
         (handler-case
             (let* ((*proactive-sender* proactive-sender)
                    (completion (run-turn agent prompt
                                          :model model
                                          :session session
                                          :store store
                                          :channel channel
                                          :pre-request pre-request)))
               (when task
                 (enchiridion.memory.store:complete-task store (enchiridion.memory.store:task-row-id task))
                 (enchiridion.log:log-info :sleep "task ~D completed"
                                           (enchiridion.memory.store:task-row-id task)))
               (when maintenance-p
                 (ignore-errors (enchiridion.memory:mine-failure-canaries store))
                 (ignore-errors (detect-tool-friction store)))
               (list :ran-p t
                     :task-id (and task (enchiridion.memory.store:task-row-id task))
                     :status (if task :done :idle)
                     :cut-p cut-p
                     :adaptation (and maintenance-p
                                      (handler-case
                                          (adaptation-finish adaptation store
                                                             :success-p t)
                                        (error (condition)
                                          (enchiridion.log:log-warn :sleep "adaptation-finish failed: ~A" condition)
                                          nil)))
                     :reply (enchiridion.llm:completion-text completion)))
           (enchiridion.errors:budget-exceeded (condition)
             (enchiridion.log:log-warn :sleep "~:[maintenance pass~;task ~D~] stopped by budget: ~A"
                                       task (and task (enchiridion.memory.store:task-row-id task))
                                       (enchiridion.errors:condition-report-line condition))
             (when maintenance-p
               (handler-case (adaptation-finish adaptation store :success-p nil)
                 (error (err)
                   (enchiridion.log:log-warn :sleep "adaptation rollback failed: ~A" err))))
             (when task
               ;; Fail rather than requeue: earlier tool rounds may have already had side effects.
               (enchiridion.memory.store:fail-task store (enchiridion.memory.store:task-row-id task)))
             (list :ran-p t
                   :task-id (and task (enchiridion.memory.store:task-row-id task))
                   :status :failed
                   :budget-stopped-p t
                   :cut-p cut-p
                   :note (format nil "~A The task was failed and not retried."
                                 (enchiridion.errors:condition-report-line condition))
                   :reply ""))
           (error (condition)
             (enchiridion.log:log-warn :sleep "~:[maintenance pass~;task ~D~] failed: ~A"
                                       task (and task (enchiridion.memory.store:task-row-id task))
                                       (enchiridion.errors:condition-report-line condition))
             (when maintenance-p
               (handler-case (adaptation-finish adaptation store :success-p nil)
                 (error (err)
                   (enchiridion.log:log-warn :sleep "adaptation rollback failed: ~A" err))))
             (when task
               (enchiridion.memory.store:fail-task store (enchiridion.memory.store:task-row-id task)))
             (list :ran-p t
                   :task-id (and task (enchiridion.memory.store:task-row-id task))
                   :status :failed
                   :cut-p cut-p
                   :note (enchiridion.errors:condition-report-line condition)
                   :reply "")))
      (ignore-errors (end-session session)))))

;;;; Compaction.

(declaim (ftype (function (agent t &key (:model t) (:rebase-p t))
                          (values (or null string) (or null string)))
                compact-session))

(defparameter +constraint-prefixes+
  '("always " "never " "do not " "don't " "format:" "prefer " "constraint:" "rule:")
  "Line-start markers identifying imperative operator constraints.")

(defparameter +constraint-phrases+
  '("you must " "must not " "must never " "must always " "please always "
    "please never " "please do not " "please don't " "i prefer ")
  "Mid-line imperative phrases identifying persistent operator constraints.")

(defun constraint-line-p (trimmed)
  "Return T when TRIMMED looks like an imperative operator constraint."
  (let* ((lower (string-downcase trimmed))
         (body (cond
                 ((and (>= (length lower) 2)
                       (or (string= "- " (subseq lower 0 2))
                           (string= "* " (subseq lower 0 2))))
                  (string-left-trim '(#\Space #\Tab) (subseq lower 2)))
                 ((and (>= (length lower) 7)
                       (string= "please " (subseq lower 0 7)))
                  (string-left-trim '(#\Space #\Tab) (subseq lower 7)))
                 (t lower))))
    (or (some (lambda (prefix)
                (and (>= (length body) (length prefix))
                     (string= prefix body :end2 (length prefix))))
              +constraint-prefixes+)
        (some (lambda (phrase) (search phrase lower))
              +constraint-phrases+))))

(defun extract-pinned-constraints (rows &key (existing "") (limit 600))
  "Extract explicit constraint lines from user ROWS, merge with EXISTING in
chronological order, and cap at LIMIT."
  (let ((lines (remove-if (lambda (s) (zerop (length s)))
                          (uiop:split-string (or existing "") :separator '(#\Newline))))
        (added '())
        (seen (make-hash-table :test #'equalp)))
    (dolist (line lines)
      (setf (gethash (string-trim '(#\Space #\Tab) line) seen) t))
    (dolist (row (reverse rows))
      (when (string-equal "user" (enchiridion.memory.store:turn-row-role row))
        (dolist (raw-line (uiop:split-string (or (enchiridion.memory.store:turn-row-body row) "")
                                             :separator '(#\Newline)))
          (let ((trimmed (string-trim '(#\Space #\Tab #\Return) raw-line)))
            (when (and (plusp (length trimmed))
                       (<= (length trimmed) 180)
                       (constraint-line-p trimmed)
                       (not (gethash trimmed seen)))
              (setf (gethash trimmed seen) t)
              (push trimmed added))))))
    (setf lines (append lines (nreverse added)))
    (let ((kept '())
          (used 0))
      (dolist (line lines)
        (let ((cost (+ (length line) (if kept 1 0))))
          (when (<= (+ used cost) limit)
            (push line kept)
            (incf used cost))))
      (format nil "~{~A~^~%~}" (nreverse kept)))))

(defun record-summary-node (store body source-ids &key (intent "") (now (get-universal-time)))
  "Insert a summary tree node under the live generation (when one exists) and return its id, or NIL."
  (let ((gen-id (enchiridion.memory:live-generation-id store)))
    (when (plusp gen-id)
      (enchiridion.memory.store:with-store-lock (store)
        (let* ((parent (first (enchiridion.memory.store:query-rows
                               store
                               "SELECT id, depth FROM summaries
                                 WHERE generation_id = ? AND retired_ts IS NULL
                                 ORDER BY id DESC LIMIT 1"
                               (list gen-id))))
               (parent-id (and parent (enchiridion.memory.store:field parent "id")))
               (depth (if parent (1+ (or (enchiridion.memory.store:field parent "depth") 0)) 0)))
          (enchiridion.memory.store:exec
           store
           "INSERT INTO summaries
              (generation_id, body, source_episode_ids, source_spans, created_ts,
               retired_ts, run_id, parent_id, depth, intent, use_count, last_used_ts)
              VALUES (?, ?, ?, '[]', ?, NULL, ?, ?, ?, ?, 0, NULL)"
           (list gen-id
                 (enchiridion.memory.store:scrubbed body)
                 (format nil "~{~D~^,~}" source-ids)
                 now gen-id parent-id depth
                 (enchiridion.memory.store:scrubbed (or intent ""))))
          (enchiridion.memory.store:last-row-id store))))))

(defun compact-session (agent store &key (model (enchiridion:model-for :cheap))
                                         (rebase-p nil))
  "Rewrite the session block from recent non-sleep turns and return (values text refusal).
When REBASE-P is true, rebuilds from *COMPACTION-REBASE-TURNS* raw turns without the prior summary.
Preserves pinned operator constraints and records a projection (and summary tree node) on success."
  (let* ((previous (if rebase-p "" (enchiridion.memory.store:session-block store)))
         (recent (enchiridion.memory.store:recent-turns
                  store
                  :limit (if rebase-p
                             enchiridion.memory:*compaction-rebase-turns*
                             +compaction-turns+)
                  :not-channel :sleep
                  ;; Fetch 1 char past limit so SHORTEN detects truncation without reading huge bodies.
                  :body-chars (1+ +recent-turn-limit+)))
         (existing-constraints (ignore-errors (enchiridion.memory.store:constraints-block store)))
         (pinned (extract-pinned-constraints recent :existing (or existing-constraints "")))
         (chronological (reverse recent))
         (unanswered-p (let ((saw-user nil))
                         (dolist (row chronological saw-user)
                           (let ((role (enchiridion.memory.store:turn-row-role row)))
                             (cond ((string= role "user") (setf saw-user t))
                                   ((string= role "assistant") (setf saw-user nil)))))))
         (user (format nil "~:[Previous summary:~%~A~%~%~;~*~]~@[Pinned constraints (preserve):~%~A~%~%~]Recent turns:~%~{~A~%~}~@[~%~A~%~]"
                       rebase-p
                       (if (plusp (length previous)) previous "(none)")
                       (when (plusp (length pinned)) pinned)
                       (mapcar (lambda (row)
                                 (format nil "~A: ~A"
                                         (enchiridion.memory.store:turn-row-role row)
                                         (shorten (enchiridion.memory.store:turn-row-body row)
                                                  +recent-turn-limit+)))
                               chronological)
                       (when unanswered-p
                         "[Note: the latest user message above has no recorded assistant reply.]")))
         (session (make-session :agent agent)))
    (when (and (plusp (length pinned))
               (not (string= pinned (or existing-constraints ""))))
      (ignore-errors (enchiridion.memory.store:set-constraints-block store pinned)))
    (unwind-protect
         (let* ((completion (run-turn agent user
                                      :model model
                                      :session session
                                      :store store
                                      :channel :sleep))
                (hooked (enchiridion.hooks:run-hooks
                         :compaction
                         (list :text (enchiridion.llm.secrets:scrub
                                      (enchiridion.llm:completion-text completion))
                               :rebase-p rebase-p
                               :previous previous
                               :pinned-constraints pinned
                               :recent recent)))
                (text (or (getf hooked :text) "")))
           (when (plusp (length text))
             ;; Rejected summaries (overflow or scan failure) are no-ops and record no projection.
             (multiple-value-bind (stored refusal)
                 (handler-case (enchiridion.memory.store:set-session-block store text)
                   (enchiridion.errors:block-overflow (condition)
                     (values nil (enchiridion.errors:condition-report-line condition)))
                   (enchiridion.errors:configuration-error (condition)
                     (values nil (enchiridion.errors:condition-report-line condition))))
               (if stored
                   (progn
                     (when recent
                       (let ((source-ids (mapcar #'enchiridion.memory.store:turn-row-id
                                                 (reverse recent))))
                         (ignore-errors (record-summary-node store text source-ids))
                         (record-projection store
                                            :from-turn (enchiridion.memory.store:turn-row-id
                                                        (car (last recent)))
                                            :to-turn (enchiridion.memory.store:turn-row-id
                                                      (first recent))
                                            :rebase-p rebase-p
                                            :model (enchiridion.llm:completion-model completion)
                                            :text text)))
                     (values text nil))
                   (values nil refusal)))))
      (ignore-errors (progn (end-session session) nil)))))

(defun record-projection (store &key from-turn to-turn rebase-p model text
                                     (now (get-universal-time)))
  "Record a session projection row for FROM-TURN..TO-TURN to track compaction cadence across restarts."
  (enchiridion.memory.store:exec
   store
   "INSERT INTO projections (block, from_turn, to_turn, rebased_p, model, hash, ts)
      VALUES ('session', ?, ?, ?, ?, ?, ?)"
   (list from-turn to-turn (if rebase-p 1 0) model
         (enchiridion.memory:content-hash text) now)))

(defparameter +session-fallback-block+ "session-fallback"
  "Block name storing the hash of the harness fallback line to distinguish it from real summaries.")

(defun session-projection-count (store)
  "Return how many session-block projections have landed in STORE."
  (or (enchiridion.memory.store:field
       (first (enchiridion.memory.store:query-rows
               store "SELECT COUNT(*) AS n FROM projections
                       WHERE block = 'session'"))
       "n")
      0))

(defun fallback-session-block-p (store text)
  "Return T when TEXT is the harness's own fallback line, not a summary."
  (let ((row (first (enchiridion.memory.store:query-rows
                     store "SELECT body FROM blocks WHERE name = ?"
                     (list +session-fallback-block+)))))
    (and row
         (string= (enchiridion.memory.store:field row "body")
                  (enchiridion.memory:content-hash text)))))

(defun inherited-session-summary-p (store)
  "Return T when the session block is non-empty, not a fallback line, and has no projection rows."
  (let ((text (enchiridion.memory.store:session-block store)))
    (and (plusp (length text))
         (zerop (session-projection-count store))
         (not (fallback-session-block-p store text)))))

(defun compaction-rebase-due-p (store)
  "Return T when the next compaction should rebase from raw turns.
True for inherited summaries with no projections, or every *COMPACTION-REBASE-EVERY* passes."
  (or (inherited-session-summary-p store)
      (let* ((every enchiridion.memory:*compaction-rebase-every*)
             (row (first (enchiridion.memory.store:query-rows
                          store
                          "SELECT COUNT(*) AS n FROM projections
                            WHERE block = 'session'
                              AND id > COALESCE((SELECT MAX(id) FROM projections
                                                  WHERE block = 'session'
                                                    AND rebased_p = 1), 0)"))))
        (and (integerp every) (plusp every)
             (>= (or (enchiridion.memory.store:field row "n") 0)
                 (1- every))))))

(defun rebase-token-estimate ()
  "Estimate token cost for a rebase pass from turn limits, brief length, and session block limit."
  (ceiling (+ (* enchiridion.memory:*compaction-rebase-turns* +recent-turn-limit+)
              (length +rebase-brief+)
              (enchiridion.memory:default-block-limit :session))
           +characters-per-token+))

;;;; The two harness blocks.

(declaim (ftype (function (t t) string) ledger-line))

(defun ledger-line (store session)
  "Format the compact one-line ledger block summarizing session and 24-hour token usage."
  (let ((mine (enchiridion.memory.store:usage-session-total
               store (and session (session-id session))))
        (day (enchiridion.memory.store:usage-total-since
              store (- (get-universal-time) 86400))))
    (format nil "session in ~D out ~D cache r ~D w ~D calls ~D · day ~D"
            (getf mine :input) (getf mine :output)
            (getf mine :cache-read) (getf mine :cache-write)
            (getf mine :calls) (getf day :total))))

(declaim (ftype (function (enchiridion.supervisor:supervisor t) string)
                write-ledger-block))

(defun write-ledger-block (supervisor store)
  "Write the ledger block for this session and return it."
  (enchiridion.memory.store:set-ledger-block
   store (ledger-line store (enchiridion.supervisor:supervisor-session supervisor))))

(declaim (ftype (function (enchiridion.supervisor:supervisor t) (or null string))
                write-session-fallback))

(defun write-session-fallback (supervisor store)
  "Populate an empty session block with a fallback queue summary and record its hash."
  (when (zerop (length (enchiridion.memory.store:session-block store)))
    (let ((text (format nil "Tick ~D. ~D task~:P waiting, ~D failed."
                        (enchiridion.supervisor:supervisor-ticks supervisor)
                        (enchiridion.memory.store:count-tasks store :status :pending)
                        (enchiridion.memory.store:count-tasks store :status :failed))))
      (enchiridion.memory.store:set-session-block store text)
      (enchiridion.memory.store:exec
       store
       "INSERT OR REPLACE INTO blocks (name, body, ts) VALUES (?, ?, ?)"
       (list +session-fallback-block+
             (enchiridion.memory:content-hash text)
             (get-universal-time)))
      nil)))

;;;; The budget.

(declaim (ftype (function (t) integer) store-total))

(defun store-total (store)
  "Return lifetime unattended (:sleep and :embed) tokens in STORE, or 0."
  (if store
      (handler-case (getf (enchiridion.memory.store:usage-total-since
                           store 0 :channels '(:sleep :embed))
                          :total)
        (error () 0))
      0))

(declaim (ftype (function (t) integer) usage-watermark))

(defun usage-watermark (store)
  "Return the newest usage row id, or 0 if empty (enables primary-key range checks)."
  (or (enchiridion.memory.store:field
       (first (enchiridion.memory.store:query-rows
               store "SELECT COALESCE(MAX(id), 0) AS n FROM usage"))
       "n")
      0))

(declaim (ftype (function (t integer) integer) store-tick-spend))

(defun store-tick-spend (store start-row)
  "Return unattended (:sleep, :embed) tokens in usage rows newer than START-ROW."
  (let ((row (first (enchiridion.memory.store:query-rows
                     store
                     "SELECT SUM(input) AS input, SUM(output) AS output
                        FROM usage
                       WHERE id > ? AND channel IN ('sleep', 'embed')"
                     (list start-row)))))
    (+ (or (enchiridion.memory.store:field row "input") 0)
       (or (enchiridion.memory.store:field row "output") 0))))

(declaim (ftype (function (agent t integer integer &key (:start-row t)) integer)
                unattended-tick-spend))

(defun unattended-tick-spend (agent store start-total tick-index &key start-row)
  "Return unattended (:sleep, :embed) tokens spent since this tick started.
Takes the max of store usage (via START-ROW range or START-TOTAL delta) and the
in-memory ledger since TICK-INDEX so failed store writes cannot hide spend."
  (let ((stored (if store
                    (if start-row
                        (store-tick-spend store start-row)
                        (max 0 (- (store-total store) start-total)))
                    0))
        (remembered 0))
    (dolist (row (spend-since agent tick-index))
      (when (member (spend-row-channel row) '(:sleep :embed) :test #'eq)
        (incf remembered (+ (spend-row-input row) (spend-row-output row)))))
    (max stored remembered)))

(declaim (ftype (function (agent t) integer) day-spend))

(defun day-spend (agent store)
  "Return total tokens spent across all channels in the rolling 24-hour window
(max of store and in-memory ledger)."
  (let ((stored (if store
                    (handler-case
                        (getf (enchiridion.memory.store:usage-total-since
                               store (- (get-universal-time) 86400))
                              :total)
                      (error () 0))
                    0)))
    (max stored (spend-total agent :window :day))))

(declaim (ftype (function (agent t integer integer &key (:start-row t))
                          (values integer integer))
                spend-pair))

(defun spend-pair (agent store start-total tick-index &key start-row)
  "Return (values unattended-tick-spend rolling-24h-all-channel-spend)."
  (values (unattended-tick-spend agent store start-total tick-index
                                 :start-row start-row)
          (day-spend agent store)))

(declaim (ftype (function (agent t integer integer &key (:day-only t) (:start-row t))
                          (or null integer))
                budget-remaining))

(defun budget-remaining (agent store start-total tick-index &key (day-only nil)
                                                          start-row)
  "Return remaining token allowance for this tick (or day cap alone if DAY-ONLY), or NIL if uncapped."
  (multiple-value-bind (tick-spend day-spend)
      (spend-pair agent store start-total tick-index :start-row start-row)
    (let* ((tick-cap (and (not day-only)
                          (getf (agent-budget agent) :max-tokens-per-tick)))
           (day-cap (getf (agent-budget agent) :max-tokens-per-day))
           (tick-room (and tick-cap (max 0 (- tick-cap tick-spend))))
           (day-room (and day-cap (max 0 (- day-cap day-spend)))))
      (cond ((and tick-room day-room) (min tick-room day-room))
            (tick-room tick-room)
            (day-room day-room)
            (t nil)))))

(declaim (ftype (function (agent t integer integer &key (:reserve integer)
                                                         (:day-only t) (:start-row t))
                          (or null string))
                budget-refusal))

(defun budget-refusal (agent store start-total tick-index &key (reserve 0) (day-only nil)
                                                          start-row)
  "Return a refusal reason if a model call would exceed tick or rolling 24h caps, else NIL.
RESERVE pre-checks expected pass cost against the tick cap; DAY-ONLY checks only the day cap (used by T2)."
  (let ((tick-cap (and (not day-only) (getf (agent-budget agent) :max-tokens-per-tick)))
        (day-cap (getf (agent-budget agent) :max-tokens-per-day)))
    (multiple-value-bind (tick-spend day-spend)
        (spend-pair agent store start-total tick-index :start-row start-row)
      (cond
        ((and tick-cap (>= tick-spend tick-cap)) "the tick cap is spent")
        ((and tick-cap (plusp reserve) (> (+ tick-spend reserve) tick-cap))
         (format nil "the tick cap cannot cover a ~D token pass" reserve))
        ((and day-cap (>= day-spend day-cap)) "the day cap is spent")
        (t nil)))))

(declaim (ftype (function (agent t integer integer &key (:start-row t))
                          (or null condition))
                budget-stop-condition))

(defun budget-stop-condition (agent store start-total tick-index &key start-row)
  "Return a BUDGET-EXCEEDED condition if recorded tick or day spend has reached its soft cap, else NIL."
  (multiple-value-bind (tick-spend day-spend)
      (spend-pair agent store start-total tick-index :start-row start-row)
    (let ((tick-cap (getf (agent-budget agent) :max-tokens-per-tick))
          (day-cap (getf (agent-budget agent) :max-tokens-per-day)))
      (cond
        ((and tick-cap (>= tick-spend tick-cap))
         (make-condition 'enchiridion.errors:budget-exceeded
                         :spent tick-spend :cap tick-cap :window :tick))
        ((and day-cap (>= day-spend day-cap))
         (make-condition 'enchiridion.errors:budget-exceeded
                         :spent day-spend :cap day-cap :window :day))
        (t nil)))))

(defun sleep-pre-request (agent store start-total tick-index &key start-row)
  "Return a pre-request callback for RUN-TURN that signals BUDGET-EXCEEDED between rounds when capped."
  (lambda (round)
    (declare (ignore round))
    (let ((condition (budget-stop-condition agent store start-total tick-index
                                            :start-row start-row)))
      (when condition
        (error condition)))))

(declaim (ftype (function (t t t) (or null string)) sleep-refusal))

(defun sleep-refusal (agent store directory)
  "Return a human-readable refusal reason if the sleep agent cannot run, else NIL."
  (cond
    ((null store) "no memory store is open")
    ((null agent) "no agent is attached")
    ((null (agent-backend agent)) "no model backend is configured")
    ((and directory (enchiridion.memory:bootstrap-refuse-writes-p directory))
     "bootstrap has not handed over, so the identity files are still the operator's")
    (t nil)))

;;;; Proactive messaging (code-enforced quiet hours, unanswered gate, and optional daily cap).

(declaim (ftype (function (t &key (:now integer) (:utc-offset t)) boolean)
                quiet-hours-p))

(defun quiet-hours-p (quiet-hours &key (now (get-universal-time)) utc-offset)
  "Return T when NOW falls inside QUIET-HOURS (START-HOUR END-HOUR) on the operator's clock.
UTC-OFFSET is hours east of UTC (e.g. -5 for EST, -4 for EDT); NIL uses the local clock."
  (when (and (consp quiet-hours)
             (= (length quiet-hours) 2)
             (integerp (first quiet-hours))
             (integerp (second quiet-hours))
             (<= 0 (first quiet-hours) 23)
             (<= 0 (second quiet-hours) 23))
    (let* ((start (first quiet-hours))
           (end (second quiet-hours))
           (hour (if (realp utc-offset)
                     (multiple-value-bind (s m h)
                         (decode-universal-time now (- (rational utc-offset)))
                       (declare (ignore s m))
                       h)
                     (multiple-value-bind (s m h)
                         (decode-universal-time now)
                       (declare (ignore s m))
                       h))))
      (cond
        ((= start end) nil)
        ((< start end) (and (>= hour start) (< hour end)))
        (t (or (>= hour start) (< hour end)))))))

(defvar *quiet-hours-override* nil
  "Temporary operator override: :ON forces quiet hours, :OFF ignores them, and NIL follows config.")

(defun quiet-hours-override ()
  "Return the current quiet-hours override: :ON, :OFF, or NIL."
  *quiet-hours-override*)

(defun (setf quiet-hours-override) (value)
  "Set the quiet-hours override to VALUE and return it."
  (unless (member value '(nil :on :off))
    (error 'enchiridion.errors:configuration-error
           :key :quiet-hours-override
           :detail "Use :ON, :OFF, or NIL."))
  (setf *quiet-hours-override* value))

(declaim (ftype (function (t &key (:now integer) (:utc-offset t)) boolean)
                quiet-hours-active-p))

(defun quiet-hours-active-p (quiet-hours &key (now (get-universal-time)) utc-offset)
  "Return T when quiet hours apply at NOW, honoring QUIET-HOURS-OVERRIDE."
  (case *quiet-hours-override*
    (:on t)
    (:off nil)
    (t (quiet-hours-p quiet-hours :now now :utc-offset utc-offset))))

(declaim (ftype (function (t t t &key (:config t) (:now integer)) (or null string))
                proactive-refusal))

(defun proactive-refusal (store channel target &key config (now (get-universal-time)))
  "Return a human-readable refusal reason if a proactive message cannot be sent, else NIL.
Caps consider both SQLite rows and the in-memory fallback log so a failed store
write cannot let later ticks bypass unanswered or daily limits."
  (let* ((config (or config (enchiridion:config)))
         (enabled (enchiridion:config-setting config :sleep :proactive))
         (quiet (enchiridion:config-setting config :sleep :quiet-hours))
         (offset (enchiridion:config-setting config :sleep :utc-offset))
         (cap (enchiridion:config-setting config :sleep :max-proactive-per-day))
         (unanswered-limit (enchiridion:config-setting config :sleep :max-proactive-unanswered))
         (unanswered-count
           (when store
             (max (handler-case
                      (enchiridion.memory.store:proactive-unanswered-count store)
                    (error () 0))
                  (proactive-fallback-unanswered-count store))))
         (sent-today
           (when store
             (max (handler-case
                      (enchiridion.memory.store:proactive-send-count-since
                       store (- now 86400))
                    (error () 0))
                  (proactive-fallback-count-since store (- now 86400))))))
    (cond
      ((not enabled)
       "Proactive messaging is disabled in config.")
      ((or (null channel) (not (enchiridion.channel:channel-live-p channel)))
       "The outbound channel is not live.")
      ((or (not (stringp target)) (blank-text-p target))
       "No operator DM channel is known yet. Wait for the operator to message first and check the configured target.")
      ((and store (integerp unanswered-limit)
            (not (minusp unanswered-limit))
            (>= unanswered-count unanswered-limit))
       "Your previous proactive message has not been answered yet. Wait until the operator writes back.")
      ((quiet-hours-active-p quiet :now now :utc-offset offset)
       (if (eq *quiet-hours-override* :on)
           "Quiet hours are forced on by an operator override."
           (format nil "It is currently quiet hours (~2,'0D:00-~2,'0D:00 local time). Wait until quiet hours end."
                   (first quiet) (second quiet))))
      ((and store (integerp cap) (not (minusp cap))
            (>= sent-today cap))
       (format nil "The daily proactive message cap (~D/~D) has been reached." cap cap))
      (t nil))))

(defparameter +proactive-record-attempts+ 3
  "Attempts to record a proactive send in SQLite before logging and relying on memory.")

(defun record-proactive-send-retrying (store channel target body message-id now)
  "Record a proactive send with bounded retries, logging a persistent store failure."
  (loop for attempt from 1 to +proactive-record-attempts+
        do (handler-case
               (progn
                 (enchiridion.memory.store:record-proactive-send
                  store channel target body :message-id message-id :ts now)
                 (return t))
             (error (condition)
               (if (>= attempt +proactive-record-attempts+)
                   (progn
                     (enchiridion.log:log-warn
                      :sleep "could not record proactive send on ~A after ~D attempts: ~A"
                      channel attempt condition)
                     (return nil))
                   (sleep 0.05))))))

(defun resolve-proactive-channel (supervisor config)
  "Return the configured outbound channel from SUPERVISOR, or NIL."
  (let ((name (enchiridion:config-setting config :sleep :proactive-channel)))
    (and (stringp name)
         (not (blank-text-p name))
         (enchiridion.supervisor:find-channel supervisor name))))

(defun resolve-proactive-target (channel store config)
  "Resolve a Fluxer or Discord DM only when its stored author matches the operator."
  (let* ((configured (enchiridion:config-setting config :sleep :proactive-target))
         (pin (and (stringp configured) (not (blank-text-p configured)) configured))
         (name (and channel (enchiridion.channel:channel-name channel))))
    (if (typep channel 'enchiridion.channel.fluxer:fluxer-channel)
        (let* ((channel-key (enchiridion.channel.fluxer::service channel))
               (options (enchiridion:channel-config channel-key config))
               (operator (enchiridion.channel::channel-operator-user channel-key options))
               (target (and operator store name
                            (enchiridion.memory.store:proactive-target
                             store name :author operator))))
          (and (or (null pin) (equal pin target)) target))
        (or pin (and store name (enchiridion.memory.store:proactive-target store name))))))

(declaim (ftype (function (enchiridion.supervisor:supervisor t &key (:now-fn function))
                          (or null function))
                make-proactive-sender))

(defun make-proactive-sender (supervisor store &key (now-fn #'get-universal-time))
  "Return a closure (text) -> result-string for message-operator when proactive DMs are enabled
and a matching channel exists on SUPERVISOR, else NIL."
  (let* ((config (or (enchiridion.supervisor:supervisor-config supervisor)
                     (enchiridion:config)))
         (enabled (enchiridion:config-setting config :sleep :proactive))
         (channel (and enabled (resolve-proactive-channel supervisor config))))
    (when channel
      (lambda (text)
        (let* ((now (funcall now-fn))
               (live-channel (resolve-proactive-channel supervisor config))
               (target (resolve-proactive-target live-channel store config))
               (refusal (proactive-refusal store live-channel target
                                           :config config :now now)))
          (if refusal
              (format nil "Refused: ~A" refusal)
              (let* ((scrubbed (enchiridion.llm.secrets:scrub text))
                     (channel-name (enchiridion.channel:channel-name live-channel))
                     (channel-key (intern (string-upcase channel-name) :keyword))
                     (ids (enchiridion.channel:channel-send live-channel target scrubbed))
                     (first-id (if (and (consp ids) (stringp (first ids)))
                                   (first ids)
                                   "")))
                (when store
                  (record-proactive-fallback store channel-name :ts now)
                  (record-proactive-send-retrying store channel-name target scrubbed
                                                 first-id now)
                  (persist-turn store
                                (enchiridion.supervisor:supervisor-session supervisor)
                                "assistant" scrubbed
                                :name "proactive"
                                :channel channel-key
                                :final-p nil))
                (enchiridion.log:log-info :sleep "sent proactive message via ~A (~D chars)"
                                          channel-name (length scrubbed))
                "Sent to operator.")))))))

;;;; The tick.

(declaim (ftype (function (agent t t) agent) sleep-pass-agent))

(defun sleep-pass-agent (agent directory store)
  "Construct the per-tick sleep agent inheriting AGENT's turn lock and config."
  (sleep-agent :directory directory
               :backend (agent-backend agent)
               :budget (agent-budget agent)
               :broker (agent-broker agent)
               :store store
               :tool-rounds (agent-tool-rounds agent)
               :lock (agent-lock agent)))

(defparameter +proactive-check-block+ "proactive-check-ts"
  "Block name storing the universal time of the last sleep pass or proactive check-in.")

(declaim (ftype (function (t) integer) last-proactive-check-ts))

(defun last-proactive-check-ts (store)
  "Return the universal time of the last sleep pass or proactive check-in in STORE, or 0."
  (if store
      (let ((row (first (enchiridion.memory.store:query-rows
                         store "SELECT ts FROM blocks WHERE name = ?"
                         (list +proactive-check-block+)))))
        (or (and row (enchiridion.memory.store:field row "ts")) 0))
      0))

(declaim (ftype (function (t &optional integer) integer) mark-proactive-check))

(defun mark-proactive-check (store &optional (now (get-universal-time)))
  "Record NOW as the last sleep pass or proactive check-in timestamp in STORE."
  (when store
    (enchiridion.memory.store:exec
     store
     "INSERT OR REPLACE INTO blocks (name, body, ts) VALUES (?, '', ?)"
     (list +proactive-check-block+ now)))
  now)

(defun newest-non-sleep-turn-id (store)
  "Return the newest non-sleep turn row ID in STORE, or NIL."
  (let ((recent (enchiridion.memory.store:recent-turns store :limit 1
                                                             :not-channel :sleep)))
    (and recent (enchiridion.memory.store:turn-row-id (first recent)))))

(defun newest-non-sleep-turn-ts (store)
  "Return the universal time of the newest non-sleep turn in STORE, or 0."
  (let ((recent (enchiridion.memory.store:recent-turns store :limit 1
                                                             :not-channel :sleep)))
    (if recent (enchiridion.memory.store:turn-row-ts (first recent)) 0)))

(declaim (ftype (function (enchiridion.supervisor:supervisor t &key (:config t) (:now integer))
                          boolean)
                proactive-checkin-due-p))

(defun proactive-checkin-due-p (supervisor store &key config (now (get-universal-time)))
  "Return T when an idle proactive check-in should run now.
Checks all code-enforced proactive gates before returning T so quiet hours,
unanswered messages, daily caps, or missing targets never spend tokens."
  (let* ((config (or config
                     (enchiridion.supervisor:supervisor-config supervisor)
                     (enchiridion:config)))
         (interval (enchiridion:config-setting config :sleep :proactive-interval-seconds)))
    (when (and (integerp interval) (not (minusp interval)))
      (let* ((live-channel (resolve-proactive-channel supervisor config))
             (target (resolve-proactive-target live-channel store config)))
        (when (null (proactive-refusal store live-channel target
                                       :config config :now now))
          (let ((last-ts (max (last-proactive-check-ts store)
                              (newest-non-sleep-turn-ts store))))
            (or (zerop interval)
                (>= (- now last-ts) interval))))))))

(declaim (ftype (function (enchiridion.supervisor:supervisor t agent t
                                           &key (:start-row t) (:now integer))
                          (values string boolean))
                run-sleep-phase))

(defun run-sleep-phase (supervisor store agent directory &key start-row (now (get-universal-time) now-p))
  "Claim and run one queued task, run a maintenance pass if new turns exist,
run an idle proactive check-in if due, or return \"idle\". The second value is true if the pass failed."
  (let* ((task (dequeue-task store))
         (cursor (enchiridion.supervisor:supervisor-last-sleep-turn supervisor))
         (newest (newest-non-sleep-turn-id store))
         (proactive-sender (make-proactive-sender
                            supervisor store
                            :now-fn (if now-p
                                        (constantly now)
                                        #'get-universal-time))))
    (flet ((pass (&key task text (adaptation-p t))
             (run-sleep-pass (sleep-pass-agent agent directory store)
                             store :task task :text text
                                   :start-row start-row
                                   :proactive-sender proactive-sender
                                   :adaptation-p adaptation-p))
           (report (result control &rest arguments)
             (values (apply #'format nil control arguments)
                     (eq :failed (getf result :status)))))
      (cond
        (task
         (mark-proactive-check store now)
         (let ((result (pass :task task)))
           ;; Advance cursor past any proactive assistant turn recorded during this task
           ;; when no prior user turns were waiting for a maintenance pass.
           (when (or (null newest) (<= newest cursor))
             (let ((after (newest-non-sleep-turn-id store)))
               (when (and after (> after cursor))
                 (setf (enchiridion.supervisor:supervisor-last-sleep-turn supervisor) after))))
           ;; Pre-format optional suffixes so ~A arguments align unconditionally.
           (report result "task ~D ~(~A~)~A~A"
                   (getf result :task-id) (getf result :status)
                   (if (getf result :cut-p)
                       (format nil " (body cut to ~D characters)" +task-prompt-limit+)
                       "")
                   (if (getf result :note)
                       (format nil ": ~A" (getf result :note))
                       ""))))
        ((and newest (> newest cursor))
         (mark-proactive-check store now)
         (let* ((prompt (adaptation-maintenance-prompt
                         +sleep-maintenance-prompt+ directory store))
                (result (pass :text prompt))
                (after (or (newest-non-sleep-turn-id store) newest)))
           (setf (enchiridion.supervisor:supervisor-last-sleep-turn supervisor) after)
           (report result "maintenance pass~@[ (~A)~]" (getf result :note))))
        ((and proactive-sender
              (proactive-checkin-due-p supervisor store :now now))
         (mark-proactive-check store now)
         (let ((result (pass :text +sleep-proactive-prompt+ :adaptation-p nil)))
           ;; Advance cursor past any proactive assistant turn recorded during this pass
           ;; so it does not trigger a maintenance pass on the next tick.
           (let ((after (newest-non-sleep-turn-id store)))
             (when (and after (> after cursor))
               (setf (enchiridion.supervisor:supervisor-last-sleep-turn supervisor) after)))
           (report result "proactive check-in~@[ (~A)~]" (getf result :note))))
        (t (values "idle" nil))))))

(declaim (ftype (function (enchiridion.supervisor:supervisor t agent &key (:rebase-p t))
                          (or null string))
                compact-when-due))

(defparameter +compaction-attempts-per-window+ 2
  "Maximum compaction attempts for the same newest-turn window before waiting for new turns.")

(defvar *compaction-window* nil
  "Process-local retry tracker (STORE-PATH NEWEST-TURN ATTEMPTS), or NIL.")

(defun compaction-window-key (store)
  "Return the store path string used as the compaction window cache key."
  (let ((path (ignore-errors (enchiridion.memory.store:store-path store))))
    (if (pathnamep path) (namestring path) "")))

(defun compaction-window-attempts (store newest)
  "Return how many times the window ending at NEWEST has been offered."
  (let ((remembered *compaction-window*))
    (if (and remembered
             (equal (first remembered) (compaction-window-key store))
             (= (second remembered) newest))
        (third remembered)
        0)))

(defun note-compaction-attempt (store newest)
  "Record one attempt at the window ending at NEWEST and return the count."
  (let ((attempts (1+ (compaction-window-attempts store newest))))
    (setf *compaction-window* (list (compaction-window-key store) newest attempts))
    attempts))

(defun compaction-window-exhausted-p (store newest)
  "Return T when the window ending at NEWEST has used its attempts."
  (>= (compaction-window-attempts store newest) +compaction-attempts-per-window+))

(defun compact-when-due (supervisor store agent &key (rebase-p nil))
  "Compact or rebase the session block when at least +COMPACTION-TURNS+ new turns exist, else NIL.
Limits retries per turn window to +COMPACTION-ATTEMPTS-PER-WINDOW+ without advancing the cursor on failure."
  (let* ((cursor (enchiridion.supervisor:supervisor-last-compacted-turn supervisor))
         (recent (enchiridion.memory.store:recent-turns store
                                                        :limit +compaction-turns+
                                                        :not-channel :sleep))
         (newest (if recent (enchiridion.memory.store:turn-row-id (first recent)) 0)))
    (when (and (= (length recent) +compaction-turns+)
               (> (enchiridion.memory.store:turn-row-id (car (last recent))) cursor)
               (not (compaction-window-exhausted-p store newest)))
      (note-compaction-attempt store newest)
      (multiple-value-bind (compacted refusal)
          (compact-session (compactor-agent agent (if rebase-p
                                                      +rebase-brief+
                                                      +compaction-brief+))
                           store
                           :rebase-p rebase-p)
        (cond
          ;; Keep cursor unchanged on blank/refused output so turns are not dropped.
          ((null compacted)
           (enchiridion.log:log-warn :sleep "session ~:[compaction~;rebase~] produced no usable block (turn ~D): ~A"
                                     rebase-p newest (or refusal "empty output"))
           (if refusal
               (format nil "compaction produced nothing usable: ~A" refusal)
               "compaction produced no text"))
          (t
           (setf (enchiridion.supervisor:supervisor-last-compacted-turn supervisor)
                 (enchiridion.memory.store:turn-row-id (first recent)))
           (setf *compaction-window* nil)
           (enchiridion.log:log-info :sleep "session block ~:[compacted~;rebased~] through turn ~D (~D chars)"
                                     rebase-p newest (length compacted))
           (if rebase-p
               "the session block was rebuilt from raw turns"
               "the session block was compacted")))))))

(defun t2-refusal-line (refusal)
  "Format a T2 refusal keyword as a human-readable phrase."
  (case refusal
    (:not-due "not due")
    (:disabled "memory is switched off")
    (:frozen-precision "promotion precision is frozen; reset it to lift the freeze")
    (:pass-budget-spent "the pass budget is spent")
    (:episode-budget-too-small "the pass budget cannot cover one episode's reservation")
    (:no-store "no memory store is open")
    (:no-deriver "no assertion deriver is installed")
    (t (string-downcase (string refusal)))))

(defun t2-report-line (report)
  "Return the heartbeat's sentence for one T2 pass REPORT."
  (let ((id (getf report :generation-id)))
    (let ((line
            (ecase (getf report :outcome)
              (:building (format nil "T2 building generation ~D (~D episode~:P remaining~@[; ~D skipped after deriver failures~]~@[; a deriver call failed: ~A~]~:[~;; another builder holds it~]~:[~;; paused cleanly~])"
                                 id (getf report :remaining)
                                 (let ((skipped (getf report :skipped)))
                                   (and skipped (plusp skipped) skipped))
                                 (getf report :failed)
                                 (getf report :claimed)
                                 (getf report :cancelled)))
              (:promoted (format nil "T2 generation ~D promoted" id))
              (:quarantined (format nil "T2 generation ~D quarantined at the ~A gate"
                                    id (getf report :failed)))
              (:held (format nil "T2 generation ~D held: promotion is frozen (~(~A~))"
                             id (getf report :freeze)))
              (:unavailable (format nil "T2 generation ~D could not be scored; leaving it a candidate to retry"
                                    id))
              (:rolled-back (format nil "T2 rolled back generation ~D: its ~A check failed"
                                    id (getf report :failed)))
              (:instrument-missing
               (format nil "T2 skipped: instruments missing (~{~(~A~)~^, ~}); utility pairs ~D/~D, tail pairs ~D/~D (~D answers awaiting rarity)"
                       (getf report :missing)
                       (getf report :utility-tasks) enchiridion.memory:*memory-gate-min-n*
                       (getf report :tail-tasks) enchiridion.memory:*tail-min-n*
                       (getf report :tail-pending)))
              (:maintenance-pending
               (format nil "T2 deferred: ~D eligible answer~:P still awaiting rarity"
                       (getf report :tail-pending)))
              (:skipped (format nil "T2 skipped: ~A"
                                (t2-refusal-line (getf report :reason)))))))
      (if (getf report :recovered)
          (format nil "~A (a candidate an earlier pass built and never gated)" line)
          line))))

(defun run-t2-phase (store agent start-total tick-index &key start-row
                                                             cancel-p yield-p on-progress
                                                             wave-size)
  "Run one T2 pass when due and within day budget, returning a report line or NIL when disabled/not due."
  (let ((refusal (or (enchiridion.memory:t2-refusal store)
                     (let ((budget (budget-refusal agent store start-total tick-index
                                                   :day-only t
                                                   :start-row start-row)))
                       (and budget (list budget))))))
    (cond
      ((member refusal '(:not-due :disabled)) nil)
      ((consp refusal) (format nil "T2 skipped: ~A" (first refusal)))
      (refusal (format nil "T2 skipped: ~A" (t2-refusal-line refusal)))
      (t (t2-report-line
          (enchiridion.memory:run-t2-pass store
                                          :cancel-p cancel-p
                                          :yield-p yield-p
                                          :on-progress on-progress
                                          :wave-size wave-size))))))

(declaim (ftype (function (enchiridion.supervisor:supervisor) list) run-t2-worker))

(defun run-t2-worker (supervisor)
  "Run one asynchronous T2 derivation/gating pass for SUPERVISOR. Never signals."
  (let* ((store (enchiridion.supervisor:supervisor-store supervisor))
         (agent (enchiridion.supervisor:supervisor-agent supervisor))
         (tick-index (if agent (spend-count agent) 0))
         (start-row (and store
                         (handler-case (usage-watermark store)
                           (error () nil))))
         (start-total (if (and store (null start-row))
                          (store-total store)
                          0)))
    (if (and store agent)
        (handler-case
            (let ((line (run-t2-phase
                         store agent start-total tick-index
                         :start-row start-row
                         :cancel-p (lambda ()
                                     (enchiridion.supervisor:supervisor-t2-cancel-p supervisor))
                         :yield-p (lambda ()
                                    (enchiridion.supervisor:supervisor-t2-yield-p supervisor))
                         :on-progress (lambda (progress)
                                        (enchiridion.supervisor:supervisor-set-t2-progress
                                         supervisor progress))
                         :wave-size (max 1 (* (max 1 enchiridion.memory:*t2-deriver-concurrency*)
                                              (max 1 enchiridion.memory:*t2-deriver-batch-size*))))))
              (list :ok-p t :report (or line "")))
          (error (condition)
            (list :ok-p nil
                  :report (format nil "memory T2 failed: ~A"
                                  (enchiridion.errors:condition-report-line condition)))))
        (list :ok-p t :report ""))))

;;;; The store's own health and size.

(defparameter +store-report-interval-seconds+ 86400
  "Minimum interval in seconds between periodic store size reports.")

(defparameter +store-report-bytes+ (* 256 1024 1024)
  "Minimum store size in bytes before a tick includes size reporting.")

(defvar *store-reported-ts* 0
  "When this process last reported the store's size, or 0 for not yet.")

(defvar *store-failure-watermark* nil
  "Last reported persistence-failure count, or NIL before the first tick.")

(defun byte-count-line (bytes)
  "Return BYTES as a short decimal with its unit, or a phrase when unknown."
  (cond ((null bytes) "an unknown size")
        ((< bytes 1024) (format nil "~D B" bytes))
        ((< bytes (* 1024 1024)) (format nil "~D KB" (round bytes 1024)))
        ((< bytes (* 1024 1024 1024))
         (format nil "~,1F MB" (/ bytes (* 1024.0 1024))))
        (t (format nil "~,2F GB" (/ bytes (* 1024.0 1024 1024))))))

(defun age-line (seconds)
  "Return SECONDS as a short age, or a phrase when unknown."
  (cond ((null seconds) "of unknown age")
        ((>= seconds 172800) (format nil "~D days old" (floor seconds 86400)))
        ((>= seconds 86400) "a day old")
        ((>= seconds 7200) (format nil "~D hours old" (floor seconds 3600)))
        ((>= seconds 3600) "an hour old")
        (t "under an hour old")))

(defun store-report-line (store &key (now (get-universal-time)))
  "Return a health/size summary line for STORE (new write failures, or daily size above +STORE-REPORT-BYTES+), else NIL."
  (when store
    (let* ((failures (persistence-failures))
           (previous (or *store-failure-watermark* failures))
           (fresh (- failures previous))
           (latest (last-persistence-failure))
           (lines '()))
      (setf *store-failure-watermark* failures)
      (when (and (plusp fresh) latest)
        (push (format nil "~D memory write~:P failed since the last tick; last: could not persist ~(~A~): ~A"
                      fresh (car latest) (cdr latest))
              lines))
      (let ((usage (ignore-errors (enchiridion.memory.store::store-usage store :now now))))
        (when (and usage
                   (let ((bytes (getf usage :bytes)))
                     (and bytes (>= bytes +store-report-bytes+)))
                   (or (zerop *store-reported-ts*)
                       (>= (- now *store-reported-ts*)
                           +store-report-interval-seconds+)))
          (setf *store-reported-ts* now)
          (push (format nil "the memory store holds ~A over ~D episode~:P~@[, oldest ~A~]~@[; ~A is reclaimable~]; nothing is deleted automatically"
                        (byte-count-line (getf usage :bytes))
                        (getf usage :episodes)
                        (and (plusp (getf usage :episodes))
                             (age-line (getf usage :oldest-age)))
                        (let ((reclaimable (getf usage :reclaimable-bytes)))
                          (and reclaimable (plusp reclaimable)
                               (byte-count-line reclaimable))))
                lines)))
      (when lines (format nil "~{~A~^; ~}" (nreverse lines))))))

(declaim (ftype (function (enchiridion.supervisor:supervisor) list) heartbeat))

(defun heartbeat (supervisor)
  "Run one heartbeat tick and return (:ok-p bool :report string). Never signals.
Phases run independently in order: store health, task recovery, T1a maintenance,
compaction (first claim on tick cap), T2 (day cap only), embeddings, harness blocks, sleep agent."
  (let* ((store (enchiridion.supervisor:supervisor-store supervisor))
         (agent (enchiridion.supervisor:supervisor-agent supervisor))
         (directory (enchiridion.supervisor:supervisor-directory supervisor))
         (tick-index (if agent (spend-count agent) 0))
         ;; Row watermark lets per-request checks use a primary-key range; fall back to lifetime total on error.
         (start-row (and store
                         (handler-case (usage-watermark store)
                           (error () nil))))
         (start-total (if (and store (null start-row))
                          (store-total store)
                          0))
         (notes '())
         (ok-p t))
    ;; Each heartbeat tick starts a fresh per-tick budget boundary.
    (when agent
      (mark-tick-start agent))
    (labels ((say (control &rest arguments)
               (push (apply #'format nil control arguments) notes))
             (attempt (name thunk)
               (handler-case (let ((line (funcall thunk)))
                               (when (and line (plusp (length line)))
                                 (say "~A" line)))
                 (error (condition)
                   (setf ok-p nil)
                   (say "~A failed: ~A" name
                        (enchiridion.errors:condition-report-line condition))))))
      (when store
        (attempt "the memory store" (lambda () (store-report-line store))))
      (when store
        (attempt "task recovery"
                 (lambda ()
                   (let ((recovered (enchiridion.memory.store:recover-tasks store)))
                     (if (plusp recovered)
                         (format nil "~D interrupted task~:P failed" recovered)
                         nil)))))
      (when store
        ;; T1a: model-free maintenance before compaction and sleep so both see fresh state.
        (attempt "memory maintenance"
                 (lambda ()
                   (let ((report (enchiridion.memory:maintenance store)))
                     (cond
                       ((null report) nil)
                       ((getf report :failed)
                        (setf ok-p nil)
                        (format nil "memory maintenance failed: ~A"
                                (getf report :failed)))
                       ((plusp (getf report :derived 0))
                        (format nil "Rarity scored for ~D episode~:P"
                                (getf report :derived)))
                       ((plusp (getf report :pruned 0))
                        (format nil "Pruned ~D stale memory log row~:P"
                                (getf report :pruned)))
                       (t nil))))))
      (when (and store agent)
        ;; Compaction runs before T2/embeddings/sleep so it gets first claim on the tick cap.
        (let* ((rebase-p (handler-case (compaction-rebase-due-p store)
                           (error () nil)))
               (refusal (handler-case (budget-refusal agent store start-total
                                                      tick-index
                                                      :start-row start-row
                                                      :reserve (if rebase-p
                                                                   (rebase-token-estimate)
                                                                   0))
                          (error (condition)
                            (format nil "the budget is unreadable: ~A"
                                    (enchiridion.errors:condition-report-line
                                     condition))))))
          (if refusal
              (say "compaction skipped: ~A" refusal)
              (attempt "compaction"
                       (lambda () (compact-when-due supervisor store agent
                                                    :rebase-p rebase-p))))))
      (when (and store agent)
        ;; T2 runs asynchronously on its own worker thread when attached so it
        ;; never stalls heartbeat ticks or channel interactions; fall back to
        ;; inline execution only when no async T2 hook is wired.
        (if (enchiridion.supervisor:supervisor-t2-function supervisor)
            (attempt "memory T2"
                     (lambda ()
                       (unless (or (enchiridion.supervisor:supervisor-t2-running-p supervisor)
                                   (member (enchiridion.memory:t2-refusal store)
                                           '(:not-due :disabled)))
                         (enchiridion.supervisor:supervisor-trigger-t2 supervisor)
                         "T2 queued")))
            (attempt "memory T2"
                     (lambda () (run-t2-phase store agent start-total tick-index
                                              :start-row start-row)))))
      (when (and store enchiridion.memory:*memory-embedder*)
        ;; Dense embeddings: bounded by remaining tick/day token allowance.
        (let* ((refusal (and agent
                             (handler-case
                                 (budget-refusal agent store start-total tick-index
                                                 :start-row start-row)
                               (error (condition)
                                 (setf ok-p nil)
                                 (format nil "the budget is unreadable: ~A"
                                         (enchiridion.errors:condition-report-line
                                          condition))))))
               (room (and agent (null refusal)
                          (handler-case
                              (budget-remaining agent store start-total tick-index
                                                :start-row start-row)
                            (error () 0)))))
          (if refusal
              (say "memory embedding skipped: ~A" refusal)
              (attempt "memory embedding"
                       (lambda ()
                         (let ((written (enchiridion.memory:embed-pending
                                         store :max-tokens room)))
                           (when (plusp written)
                             (format nil "~D episode~:P embedded" written))))))))
      (when store
        (attempt "the harness blocks"
                 (lambda ()
                   (write-ledger-block supervisor store)
                   (write-session-fallback supervisor store)
                   nil)))
      (let ((refusal (or (sleep-refusal agent store directory)
                         ;; Skip sleep rather than aborting the tick if the budget check fails.
                         (handler-case
                             (and store (budget-refusal agent store start-total
                                                        tick-index
                                                        :start-row start-row))
                           (error (condition)
                             (setf ok-p nil)
                             (format nil "the budget is unreadable: ~A"
                                     (enchiridion.errors:condition-report-line
                                      condition)))))))
        (if refusal
            (say "sleep skipped: ~A" refusal)
            (attempt "the sleep agent"
                     (lambda ()
                       (multiple-value-bind (line failed-p)
                           (run-sleep-phase supervisor store agent directory :start-row start-row)
                         (when failed-p (setf ok-p nil))
                         line)))))
      (list :ok-p ok-p
            :report (if notes (format nil "~{~A~^; ~}" (nreverse notes)) "idle")))))
