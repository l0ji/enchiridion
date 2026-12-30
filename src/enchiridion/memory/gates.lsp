;;;; gates.lsp --- Checks for promoting a memory generation.

(in-package #:enchiridion.memory)

;;;; ------------------------------------------------------------------
;;;; 5. The gates
;;;; ------------------------------------------------------------------

(defun binomial (n k)
  "Return N choose K, exactly."
  (if (or (< k 0) (> k n))
      0
      (let ((k (min k (- n k))) (result 1))
        (loop for i from 1 to k
              do (setf result (/ (* result (- n (- k i))) i)))
        result)))

(defun sign-test-p (wins n)
  "Return the one-sided sign test's p for WINS of N non-tied pairs: the chance
of at least WINS heads in N fair coin flips, as an exact rational."
  (if (zerop n)
      1
      (/ (loop for i from wins to n sum (binomial n i))
         (expt 2 n))))

(defun paired-outcomes (store generation-id &key (task-hashes :all)
                                             (baseline "retention"))
  "Return GENERATION-ID's latest (BASELINE . CANDIDATE) outcome pairs per task.
TASK-HASHES is :ALL or a list of task hashes to include; NIL matches nothing."
  (when (null task-hashes)
    (return-from paired-outcomes nil))
  (let ((by-task (make-hash-table :test #'equal)))
    (dolist (row (enchiridion.memory.store:query-rows
                  store
                  "SELECT g.task_hash, g.arm, g.value
                     FROM gate_log g
                     JOIN (SELECT MAX(id) AS id FROM gate_log
                            WHERE generation_id = ? AND metric = 'outcome'
                              AND arm IN (?, 'candidate')
                              AND task_hash <> ''
                            GROUP BY task_hash, arm) latest
                       ON latest.id = g.id"
                  (list generation-id baseline)))
      (let ((hash (enchiridion.memory.store:field row "task_hash")))
        (when (or (eq task-hashes :all)
                  (member hash task-hashes :test #'string=))
          (let ((pair (or (gethash hash by-task) (cons nil nil)))
                (value (enchiridion.memory.store:field row "value")))
            (if (string= (enchiridion.memory.store:field row "arm") baseline)
                (setf (car pair) value)
                (setf (cdr pair) value))
            (setf (gethash hash by-task) pair)))))
    (loop for pair being the hash-values of by-task
          when (and (car pair) (cdr pair)) collect pair)))

(defun utility-gate (store generation-id &key (margin *memory-gate-margin*)
                                              (min-n *memory-gate-min-n*)
                                              (alpha *memory-gate-alpha*)
                                              (task-hashes :all)
                                              (baseline "retention"))
  "Return (values PASS-P REPORT) when GENERATION-ID beats BASELINE on
paired tasks: >= MIN-N non-tied pairs, mean delta >= MARGIN, sign-test p < ALPHA."
  (let* ((pairs (paired-outcomes store generation-id :task-hashes task-hashes
                                 :baseline baseline))
         ;; Use exact rationals so decimal margins (e.g., 0.05) match without float drift.
         (deltas (mapcar (lambda (pair) (- (rational (cdr pair)) (rational (car pair))))
                         pairs))
         (non-tied (count-if-not #'zerop deltas))
         (wins (count-if #'plusp deltas))
         (mean (if deltas (/ (reduce #'+ deltas) (length deltas)) 0.0))
         (p (sign-test-p wins non-tied)))
    (values (and (>= non-tied min-n) (>= mean (rationalize margin)) (< p (rationalize alpha)))
            (list :pairs (length pairs) :non-tied non-tied :wins wins
                  :mean-delta (float mean) :p (float p)))))

(defun tail-gate (store generation-id task-hashes &key (margin *memory-tail-margin*)
                                                       (min-n *tail-min-n*))
  "Return (values PASS-P REPORT) when GENERATION-ID's recall on TASK-HASHES is
within MARGIN of retention-only with at least MIN-N scored pairs (any positive
score counts as recall)."
  (flet ((recall (outcome) (if (plusp outcome) 1 0)))
    (let* ((pairs (paired-outcomes store generation-id :task-hashes task-hashes))
           (n (length pairs))
           (retention (if pairs (/ (reduce #'+ pairs :key (lambda (p) (recall (car p)))) n) 0))
           (candidate (if pairs (/ (reduce #'+ pairs :key (lambda (p) (recall (cdr p)))) n) 0)))
      (values (and (>= n min-n) (>= candidate (- retention (rationalize margin))))
              (list :n n :retention (float retention) :candidate (float candidate))))))

(defun provenance-gate (store generation-id)
  "Return (values PASS-P REPORT) when every assertion in GENERATION-ID has a
valid non-empty span within an existing episode body."
  (let ((bad (or (enchiridion.memory.store:field
                  (first (enchiridion.memory.store:query-rows
                          store
                          "SELECT COUNT(*) AS n FROM assertions a
                             LEFT JOIN episodes e ON e.id = a.episode_id
                            WHERE a.generation_id = ?
                              AND (e.id IS NULL OR a.span_start < 0
                                   OR a.span_end <= a.span_start
                                   OR a.span_end > length(e.body))"
                          (list generation-id)))
                  "n")
                 0)))
    (values (zerop bad) (list :unsourced bad))))

(defun build-assertion-count (store generation-id)
  "Return the assertions GENERATION-ID's own build wrote: its rows whose run is
itself, so the rows it copied from its parent are not counted."
  (or (enchiridion.memory.store:field
       (first (enchiridion.memory.store:query-rows
               store "SELECT COUNT(*) AS n FROM assertions WHERE generation_id = ? AND run_id = ?"
               (list generation-id generation-id)))
       "n")
      0))

(defun volume-gate (store generation-id &key (per-episode *memory-writes-per-episode*))
  "Return T when GENERATION-ID wrote at most PER-EPISODE own assertions per
episode derived (excluding copied parent rows, conflicts, and closed intervals)."
  (let ((row (first (enchiridion.memory.store:query-rows
                     store "SELECT episodes_derived FROM generations WHERE id = ?"
                     (list generation-id)))))
    (and row
         (<= (build-assertion-count store generation-id)
             (* per-episode (or (enchiridion.memory.store:field row "episodes_derived") 0))))))

(defun record-gate-row (store arm metric value &key (n 0) (detail "")
                                                 (generation-id 0) (task-hash "")
                                                 (now (get-universal-time)))
  "Append one measurement to gate_log.  GENERATION-ID is the candidate the row
was measured for, on both arms, and TASK-HASH names the task, so the utility
gate can pair the two arms task by task."
  (enchiridion.memory.store:exec
   store
   "INSERT INTO gate_log (arm, metric, value, n, detail, ts, generation_id, task_hash)
      VALUES (?, ?, ?, ?, ?, ?, ?, ?)"
   (list arm metric (coerce value 'double-float) n detail now
         generation-id task-hash)))

(defun task-cue-text (cue)
  "Return CUE as retrieval text: a task's cue is a string or a list of terms."
  (if (listp cue) (format nil "~{~A~^ ~}" cue) cue))

(defun task-hash (task)
  "Return the stable name of TASK that pairs its rows across the two arms."
  (content-hash (or (getf task :name) (task-cue-text (getf task :cue)))))

(defun run-arm (store arm tasks scorer &key (push nil) (generation :live)
                                            (generation-id 0))
  "Run TASKS under ARM, recording one gate_log outcome row per task under
GENERATION-ID and task hash. SCORER takes (STORE TASK PUSHED ROWS) and
returns a number; failures are excluded from outcomes and reported in :ERRORS
instead of scoring 0. GENERATION is :LIVE, an id, or NIL."
  (let ((outcomes '())
        (errors '()))
    (dolist (task tasks)
      (let* ((cue (getf task :cue))
             (pushed (if push (push-pack store cue :state (getf task :state)) ""))
             (name (or (getf task :name) "")))
        (multiple-value-bind (value error-detail)
            (handler-case
                (let ((rows (retrieve-rows-for-turn
                             store (task-cue-text cue)
                             :session (getf task :session "default")
                             :channel (getf task :channel :cli)
                             :generation generation)))
                  (handler-case
                      (let ((value (funcall scorer store task pushed rows)))
                        (if (realp value)
                            (values value nil)
                            (values nil (format nil "scorer returned ~S" value))))
                    (error (condition)
                      (values nil (format nil "scorer error: ~A" condition)))))
              (error (condition)
                (values nil (format nil "retrieval error: ~A" condition))))
          (if error-detail
              (push error-detail errors)
              (progn
                (push value outcomes)
                (record-gate-row store arm "outcome" value :n 1
                                 :detail name
                                 :generation-id generation-id
                                 :task-hash (task-hash task)))))))
    (let ((ordered (nreverse outcomes)))
      (list :arm arm :n (length ordered)
            :mean (if ordered (/ (reduce #'+ ordered) (length ordered)) 0.0)
            :outcomes ordered
            :errors (length errors)
            :error-count (length errors)
            :error-details (nreverse errors)
            :unavailable-p (plusp (length errors))))))

(defun compare-arms (store generation-id tasks scorer &key (margin *memory-gate-margin*))
  "Run retention-only (log alone) and candidate (GENERATION-ID) arms over TASKS,
recording both under GENERATION-ID, and return the comparison plist."
  (let* ((ret (run-arm store "retention" tasks scorer
                       :generation nil :generation-id generation-id))
         (con (run-arm store "candidate" tasks scorer
                       :generation generation-id :generation-id generation-id))
         (errors (+ (getf ret :errors) (getf con :errors))))
    (list :retention ret :candidate con
          :delta (- (getf con :mean) (getf ret :mean))
          :passes (and (zerop errors)
                       (>= (- (getf con :mean) (getf ret :mean)) margin))
          :errors errors
          :unavailable-p (plusp errors)
          :margin margin)))

(defun push-ab (store tasks scorer &key (margin 0.0))
  "Run push-disabled and push-enabled arms over TASKS on the live layer and
return the outcome comparison plist."
  (let* ((off (run-arm store "push-off" tasks scorer :push nil))
         (on (run-arm store "push-on" tasks scorer :push t))
         (errors (+ (getf off :errors) (getf on :errors))))
    (list :off off :on on
          :delta (- (getf on :mean) (getf off :mean))
          :passes (and (zerop errors)
                       (> (- (getf on :mean) (getf off :mean)) margin))
          :errors errors
          :unavailable-p (plusp errors)
          :margin margin)))

;;;; ------------------------------------------------------------------
;;;; 7. The utility task set and the tail sampler
;;;; ------------------------------------------------------------------

(defparameter +tool-result-roles+ '("tool" "function" "tool_result")
  "Episode roles marking tool results; answers must follow the last tool result in a turn.")

(defparameter +tail-max-tasks+ 400
  "Maximum number of rare answers scored in one tail sample.")

(defun pair-scope-sql ()
  "Return the CTE pairing each user turn with its final answer in one scan.
Explicit FINAL_P=1 wins (FINAL_P=0 marks an interim round); legacy turns
fall back to the last assistant episode after the turn's last tool result."
  (format nil "WITH scoped AS (
     SELECT e.id, e.session, e.role, e.final_p,
            MAX(CASE WHEN e.role = 'user' THEN e.id END)
              OVER (PARTITION BY e.session ORDER BY e.id
                    ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW) AS turn_key
       FROM episodes e
      WHERE e.role <> 'memory' AND e.channel <> 'sleep'
        AND NOT (e.role = 'assistant'
                 AND (e.name = 'proactive'
                      OR EXISTS (SELECT 1 FROM proactive_sends p
                                  WHERE p.channel = e.channel
                                    AND p.body = e.body
                                    AND ABS(p.ts - e.ts) <= 60)))),
   turn_facts AS (
     SELECT turn_key,
            MAX(CASE WHEN role = 'assistant' AND final_p = 1 THEN id END) AS exact_id,
            MAX(CASE WHEN role = 'assistant' AND final_p = 0 THEN id END) AS interim_id,
            MAX(CASE WHEN role IN (~{'~A'~^, ~}) THEN id END) AS tool_id,
            MAX(CASE WHEN role = 'assistant' THEN id END) AS last_assistant_id
       FROM scoped
      WHERE turn_key IS NOT NULL
      GROUP BY turn_key),
   answers AS (
     SELECT turn_key, exact_id, interim_id, last_assistant_id, tool_id,
            CASE WHEN exact_id IS NOT NULL THEN exact_id
                 WHEN interim_id IS NOT NULL THEN NULL
                 WHEN last_assistant_id IS NOT NULL
                  AND last_assistant_id > COALESCE(tool_id, 0)
                 THEN last_assistant_id
                 ELSE NULL END AS answer_id
       FROM turn_facts)"
          +tool-result-roles+))

(defun pair-row-task (row)
  "Return ROW, one paired turn, as a utility task."
  (let ((cue-id (enchiridion.memory.store:field row "cue_id")))
    (list :name (format nil "answer-~D" cue-id)
          :cue (enchiridion.memory.store:field row "cue")
          :session (enchiridion.memory.store:field row "session")
          :channel (enchiridion.memory.store:field row "channel")
          :cue-episode cue-id
          :expect-episode (enchiridion.memory.store:field row "answer_id"))))

(defun utility-tasks (store &key (limit *utility-max-tasks*))
  "Return up to LIMIT question/answer utility tasks from the log, newest first,
excluding sleep-channel and memory-role episodes."
  (mapcar #'pair-row-task
          (enchiridion.memory.store:query-rows
           store
           (format nil "~A
             SELECT a.turn_key AS cue_id, u.body AS cue, u.session, u.channel, a.answer_id
               FROM answers a
               JOIN episodes u ON u.id = a.turn_key
              WHERE a.answer_id IS NOT NULL
              ORDER BY a.turn_key DESC
              LIMIT ?"
                   (pair-scope-sql))
           (list limit))))

(defun answer-hit-p (rows episode-id)
  "Return T when ROWS bring back EPISODE-ID itself or an assertion derived
from it: either way the answer reached the pack."
  (some (lambda (row)
          (let ((item (getf row :item)))
            (if (equal (getf item :kind) "assertion")
                (eql (getf item :episode-id) episode-id)
                (eql (getf item :id) episode-id))))
        rows))

(defun pack-position (store rows cue episode-id &key (budget *gate-pack-chars*)
                                                      skip-episode)
  "Return the 0-based position of EPISODE-ID's answer in the pack rendered at
BUDGET chars via SELECT-PACK-ROWS and RENDER-PACK, or NIL if omitted.
SKIP-EPISODE still consumes budget but is excluded from rank counting."
  (let ((included (remove-if (lambda (row)
                               (let ((item (getf row :item)))
                                 (and skip-episode
                                      (equal (getf item :kind) "episode")
                                      (eql (getf item :id) skip-episode))))
                             (nth-value 1 (render-pack (select-pack-rows store cue rows)
                                                       :budget budget :cue cue)))))
    (position-if (lambda (row) (answer-hit-p (list row) episode-id)) included)))

(defun answer-scorer (store task pushed rows)
  "Score TASK by reciprocal rank (1/(pos+1)) of its answer in *GATE-PACK-CHARS*,
or 0.0 if omitted; the cue episode is excluded from rank counting."
  (declare (ignore pushed))
  (let ((position (pack-position store rows (task-cue-text (getf task :cue))
                                 (getf task :expect-episode)
                                 :skip-episode (getf task :cue-episode))))
    (if position (/ 1.0 (+ 1 position)) 0.0)))

(defun rare-episode-ids (store &key (fraction *tail-rarity-fraction*))
  "Return the ids of the rarest FRACTION of the derived episodes, as a hash
set. Rarity is maintenance's RARITY_RAW, so an episode maintenance has not
reached yet is neither rare nor common."
  (let* ((total (or (enchiridion.memory.store:field
                     (first (enchiridion.memory.store:query-rows
                             store
                             "SELECT COUNT(*) AS n FROM episodes
                               WHERE derived_ts IS NOT NULL
                                 AND channel <> 'sleep' AND role <> 'memory'"))
                     "n")
                    0))
         (count (ceiling (* fraction total)))
         (ids (make-hash-table)))
    (when (plusp count)
      (dolist (row (enchiridion.memory.store:query-rows
                    store
                    "SELECT id FROM episodes
                      WHERE derived_ts IS NOT NULL
                        AND channel <> 'sleep' AND role <> 'memory'
                      ORDER BY rarity_raw DESC, id
                      LIMIT ?"
                    (list count)))
        (setf (gethash (enchiridion.memory.store:field row "id") ids) t)))
    ids))

(defun tail-tasks (store tasks &key (fraction *tail-rarity-fraction*))
  "Return the subset of TASKS whose derived answer is in the rarest FRACTION
by rarity_raw (unlike TAIL-SAMPLE, restricted to TASKS)."
  (let ((ids (remove-duplicates
              (remove nil (mapcar (lambda (task) (getf task :expect-episode)) tasks))))
        (rare (make-hash-table)))
    (when ids
      (let* ((rows (enchiridion.memory.store:query-rows
                    store
                    (format nil "SELECT id FROM episodes
                                  WHERE id IN (~{~A~^,~}) AND derived_ts IS NOT NULL
                                  ORDER BY rarity_raw DESC, id"
                            (make-list (length ids) :initial-element "?"))
                    ids))
             (count (ceiling (* fraction (length rows)))))
        (dolist (row (subseq rows 0 (min count (length rows))))
          (setf (gethash (enchiridion.memory.store:field row "id") rare) t))))
    (remove-if-not (lambda (task) (gethash (getf task :expect-episode) rare))
                   tasks)))

(defun tail-pair-rows (store)
  "Return the rarest eligible answer pairs and their rarity coverage."
  (enchiridion.memory.store:query-rows
   store
   (format nil "~A, sample AS (
     SELECT a.turn_key AS cue_id, a.answer_id, ans.rarity_raw AS rarity,
            ans.derived_ts IS NULL AS unscored,
            COUNT(*) OVER () AS eligible, COUNT(ans.derived_ts) OVER () AS ranked
       FROM answers a JOIN episodes ans ON ans.id = a.answer_id
      ORDER BY unscored, rarity DESC, a.answer_id
      LIMIT ?)
     SELECT s.cue_id, u.body AS cue, u.session, u.channel,
            s.answer_id, s.eligible, s.ranked
       FROM sample s JOIN episodes u ON u.id = s.cue_id
      ORDER BY s.unscored, s.rarity DESC, s.answer_id"
           (pair-scope-sql))
   (list +tail-max-tasks+)))

(defun tail-sample (store)
  "Return the rarest scored answer pairs, unscored count, and eligible count."
  (let* ((rows (tail-pair-rows store))
         (eligible (or (enchiridion.memory.store:field (first rows) "eligible") 0))
         (ranked (or (enchiridion.memory.store:field (first rows) "ranked") 0))
         (wanted (max *tail-min-n* (ceiling (* *tail-rarity-fraction* ranked))))
         (size (min (length rows) ranked wanted)))
    (values (mapcar #'pair-row-task (subseq rows 0 size)) (- eligible ranked) eligible)))

(defun score-pending-tail-answers (store)
  "Score at most one maintenance batch of eligible answers."
  (score-rarity-rows
   store
   (enchiridion.memory.store:query-rows
    store
    (format nil "~A
      SELECT e.id, e.body, e.ts FROM answers a JOIN episodes e ON e.id = a.answer_id
       WHERE e.derived_ts IS NULL ORDER BY e.id LIMIT ?"
            (pair-scope-sql))
    (list (max 1 *memory-maintenance-batch*)))))

;;;; ------------------------------------------------------------------
;;;; 8. The T2 preflight
;;;; ------------------------------------------------------------------

(defun t2-preflight (store &key (canaries *memory-canaries*))
  "Return readiness counts and the current tail sample without writing or calling a model."
  (multiple-value-bind (tail pending eligible) (tail-sample store)
    (multiple-value-bind (families covered-p) (canary-coverage (append canaries (approved-canaries)))
      (let* ((utility (if (minusp *utility-max-tasks*) eligible (min eligible *utility-max-tasks*)))
             (missing (append
                       (unless *assertion-deriver* (list :deriver))
                       (unless covered-p (list :canary-coverage))
                       (when (< utility *memory-gate-min-n*) (list :utility-task-set))
                       (when (< (min eligible +tail-max-tasks+) *tail-min-n*) (list :tail-sampler)))))
        (values (list :ready-p (and (null missing) (zerop pending))
                      :reason (cond (missing :instrument-missing)
                                    ((plusp pending) :maintenance-pending))
                      :missing missing
                      :families families
                      :utility-tasks utility
                      :tail-tasks (length tail)
                      :tail-pending pending)
                tail)))))

;;;; ------------------------------------------------------------------
;;;; 9. The gate pipeline
;;;; ------------------------------------------------------------------

(defun promotion-sum (store generation-id column)
  "Return COLUMN summed over every generation built since the live one, up to
and including GENERATION-ID: what reaching this promotion took, quarantined
attempts included."
  (or (enchiridion.memory.store:field
       (first (enchiridion.memory.store:query-rows
               store
               (format nil "SELECT COALESCE(SUM(~A), 0) AS n FROM generations
                             WHERE id > ? AND id <= ?" column)
               (list (live-generation-id store) generation-id)))
       "n")
      0))

(defparameter +t2-output-token-weight+ 4
  "How many input tokens one output token represents in T2's budgets.
Providers price output about four times input, and a deriver's thinking is
output. Counting both at one made the caps bind on volume, not money.")

(defun promotion-tokens (store generation-id)
  "Return the raw tokens the generations since the live one have cost, up to and
including GENERATION-ID."
  (promotion-sum store generation-id "tokens_used"))

(defun promotion-cost (store generation-id)
  "Return the cost-weighted tokens the generations since the live one have cost,
up to and including GENERATION-ID. Rows written before cost was recorded count
their raw tokens instead, so an old attempt is never free."
  (max (promotion-sum store generation-id "cost_used")
       (promotion-tokens store generation-id)))

(defun promotion-episodes (store generation-id)
  "Return the episodes the generations since the live one derived themselves,
up to and including GENERATION-ID."
  (promotion-sum store generation-id "episodes_derived"))

(defun cost-gate (store generation-id &key (per-episode *memory-writes-per-episode*)
                                           (tokens-per-episode *t2-max-tokens-per-episode*))
  "Return (values PASS-P REPORT) when VOLUME-GATE passes and the cost-weighted
tokens since the live generation are at most TOKENS-PER-EPISODE per derived
episode."
  (let ((tokens (promotion-tokens store generation-id))
        (cost (promotion-cost store generation-id))
        (episodes (promotion-episodes store generation-id)))
    (values (and (volume-gate store generation-id :per-episode per-episode)
                 (<= cost (* tokens-per-episode episodes)))
            (let ((row (generation-row store generation-id)))
              (list :tokens tokens
                    :cost cost
                    :episodes-since-promotion episodes
                    :writes (enchiridion.memory.store:field row "writes")
                    :assertions (build-assertion-count store generation-id)
                    :episodes (enchiridion.memory.store:field row "episodes_derived"))))))

(defun record-check (store generation-id kind pass-p report &key (now (get-universal-time)))
  "Write one generation_checks row for KIND and return PASS-P.
PASS-P :UNAVAILABLE records an error result rather than pass or fail."
  (enchiridion.memory.store:exec
   store
   "INSERT INTO generation_checks (generation_id, kind, result, value, detail, ts)
      VALUES (?, ?, ?, ?, ?, ?)"
   (list generation-id kind
         (cond ((eq pass-p :unavailable) "error")
               (pass-p "pass")
               (t "fail"))
         (let ((value (or (getf report :p) (getf report :candidate)
                          (getf report :cost) (getf report :tokens)
                          (getf report :passed))))
           (and (realp value) (coerce value 'double-float)))
         (prin1-to-string report) now))
  pass-p)

(defun record-shadow-canaries (store generation-id approvals)
  "Report candidate and live results without affecting promotion."
  (handler-case
      (dolist (check (canary-proposals store))
        (let ((id (getf check :name)))
          (unless (find id approvals :test #'equal :key (lambda (row) (getf row :name)))
            (flet ((outcome (target)
                     (handler-case (if (proposal-check-p store check target) :pass :fail)
                       (error () :error))))
              (let ((live (outcome :live))
                    (candidate (outcome generation-id)))
                (record-check store generation-id "shadow-canary" (eq candidate :pass)
                              (list :id id :live live :candidate candidate)))))))
    (error () nil)))

(defun canary-step (store generation-id canaries &optional (approvals (approved-canaries)))
  "Run the canary check for GENERATION-ID and return two values: whether the
suite covered its families and every canary held, and a report.  An unchecked
or uncovered suite fails, because it freezes promotion."
  (let* ((checks (append canaries approvals))
         (blocking (canary-predicate store checks generation-id)))
    (sync-canaries store checks)
    (multiple-value-bind (families covered-p) (canary-coverage checks)
      (let ((result (canary-check store :predicate blocking :checks checks)))
        (values (and covered-p (getf result :ok-p) (plusp (getf result :total)))
                (list :families families :passed (getf result :passed)
                      :failed (getf result :failed) :failures (getf result :failures)))))))

(defun generation-parent (store generation-id)
  (enchiridion.memory.store:field (generation-row store generation-id) "parent_id"))

(defun measure-candidate (store generation-id scorer tail parent)
  "Score the utility tasks and the tail sample under both arms for
GENERATION-ID, and return three values: the tail tasks' hashes, the utility
tasks' hashes, and how many scorer calls were unavailable."
  (let* ((tasks (utility-tasks store))
         (tail (if (eq tail :current) (tail-sample store) tail))
         (utility-hashes (mapcar #'task-hash tasks))
         (scored (append tasks (remove-if (lambda (task)
                                            (member (task-hash task) utility-hashes
                                                    :test #'string=))
                                          tail)))
         (errors 0))
    (incf errors (getf (compare-arms store generation-id scored scorer) :errors))
    (when parent
      (incf errors
            (getf (run-arm store "parent" tasks scorer :generation parent
                           :generation-id generation-id)
                  :errors)))
    (values (mapcar #'task-hash tail) utility-hashes errors)))

(defun set-promotion-result (store generation-id result &key (reason "")
                                                            (now (get-universal-time)))
  "Record what the gates decided for GENERATION-ID."
  (enchiridion.memory.store:exec
   store
   "UPDATE generations
       SET promotion_result = ?, promotion_checked_ts = ?,
           quarantine_reason = ?,
           status = CASE WHEN ? IN ('quarantined', 'held') THEN ? ELSE status END
     WHERE id = ?"
   (list result now reason result result generation-id)))

(defun adopt-generation (store generation-id &key (now (get-universal-time)))
  "Make a completed non-live GENERATION-ID live without running the gates.
The operator override is recorded as a generation check. A building generation
is refused because its assertions are incomplete; a retired or rolled-back one
is refused because it is not a candidate. An existing quarantine reason is
preserved and suffixed with \"(operator override)\"."
  (let ((row (generation-row store generation-id)))
    (cond
      ((null row)
       (list :promoted nil :reason :no-such-generation))
      ((string= (enchiridion.memory.store:field row "status") "live")
       (list :promoted t :generation-id generation-id :already-live t))
      ((string= (enchiridion.memory.store:field row "status") "building")
       (list :promoted nil :reason :still-building :status "building"))
      ((not (member (enchiridion.memory.store:field row "status")
                    '("candidate" "quarantined" "held") :test #'string=))
       (list :promoted nil :reason :not-adoptable
             :status (enchiridion.memory.store:field row "status")))
      (t
       (let* ((status (enchiridion.memory.store:field row "status"))
              (existing (or (enchiridion.memory.store:field row "quarantine_reason") ""))
              (override-reason (if (plusp (length existing))
                                   (format nil "~A (operator override)" existing)
                                   "operator override")))
         (cond ((string= status "quarantined")
                (let ((requeue (requeue-generation store generation-id)))
                  (unless (getf requeue :requeued)
                    (return-from adopt-generation
                      (list :promoted nil :reason (getf requeue :reason)
                            :status (getf requeue :status))))))
               ((string= status "held")
                (set-generation-status store generation-id "candidate"
                                       :detail "operator override")
                (enchiridion.memory.store:exec
                 store "UPDATE generations
                           SET promotion_result = '', promotion_checked_ts = NULL,
                               quarantine_reason = ''
                         WHERE id = ?"
                 (list generation-id))))
         (let ((promotion (promote-generation store generation-id)))
           (when (getf promotion :promoted)
             (record-check store generation-id "operator-override" t
                           (list :reason override-reason :now now))
             (set-promotion-result store generation-id "adopted"
                                   :reason override-reason :now now))
           promotion))))))

(defun gate-candidate (store generation-id &key (canaries *memory-canaries*)
                                               (scorer #'answer-scorer) (tail :current))
  "Run GENERATION-ID through promotion gates in order: provenance, canary,
utility, tail, cost. Logs each check; first failure quarantines the candidate,
and passing all five promotes it (unless frozen, which marks it held)."
  (let ((row (generation-row store generation-id)))
    (unless (and row (string= (enchiridion.memory.store:field row "status") "candidate"))
      (return-from gate-candidate
        (list :promoted nil :reason :not-a-candidate
              :status (and row (enchiridion.memory.store:field row "status"))))))
  (let* ((parent (generation-parent store generation-id))
         (baseline (if parent "parent" "retention"))
         (tail-hashes nil)
         (utility-hashes nil)
         (approvals (approved-canaries)))
    (flet ((gate (kind thunk)
             (multiple-value-bind (pass-p report) (funcall thunk)
               (record-check store generation-id kind pass-p report)
               (cond
                 ((eq pass-p :unavailable)
                  (return-from gate-candidate
                    (list :promoted nil :reason :unavailable :failed kind
                          :report report)))
                 ((not pass-p)
                  (set-promotion-result store generation-id "quarantined" :reason kind)
                  (ignore-errors
                    (record-sim-attempt
                     store "t2-generation-gating"
                     :category "t2"
                     :target-kind "t2-generation"
                     :change-ref (format nil "gen-~D" generation-id)
                     :rationale (format nil "T2 candidate generation ~D gating" generation-id)
                     :predicted-outcome "pass all 5 promotion gates"
                     :observed-outcome (format nil "quarantined at ~A: ~S" kind report)
                     :verdict "quarantined"))
                  (return-from gate-candidate
                    (list :promoted nil :reason :quarantined :failed kind
                          :report report)))))))
      (gate "provenance" (lambda () (provenance-gate store generation-id)))
      (record-shadow-canaries store generation-id approvals)
      (gate "canary" (lambda () (canary-step store generation-id canaries approvals)))
      (gate "utility" (lambda ()
                        (multiple-value-bind (tail-h utility-h scoring-errors)
                            (measure-candidate store generation-id scorer tail parent)
                          (setf tail-hashes tail-h utility-hashes utility-h)
                          (if (plusp scoring-errors)
                              (values :unavailable
                                      (list :scorer-errors scoring-errors))
                              (utility-gate store generation-id
                                            :task-hashes utility-hashes
                                            :baseline baseline)))))
      (gate "tail" (lambda () (tail-gate store generation-id tail-hashes)))
      (gate "cost" (lambda () (cost-gate store generation-id)))
      ;; A held candidate passed all gates and lowers the quarantine rate.
      (let ((freeze (promotion-freeze store)))
        (if freeze
            (progn
              (set-promotion-result store generation-id "held"
                                    :reason (string-downcase (symbol-name freeze)))
              (ignore-errors
                (record-sim-attempt
                 store "t2-generation-gating"
                 :category "t2"
                 :target-kind "t2-generation"
                 :change-ref (format nil "gen-~D" generation-id)
                 :rationale (format nil "T2 candidate generation ~D gating" generation-id)
                 :predicted-outcome "pass all 5 promotion gates"
                 :observed-outcome (format nil "held by ~(~A~) freeze" freeze)
                 :verdict "held"))
              (list :promoted nil :reason :held :freeze freeze))
            (progn
              (promote-generation store generation-id)
              (set-promotion-result store generation-id "promoted")
              (ignore-errors
                (record-sim-attempt
                 store "t2-generation-gating"
                 :category "t2"
                 :target-kind "t2-generation"
                 :change-ref (format nil "gen-~D" generation-id)
                 :rationale (format nil "T2 candidate generation ~D gating" generation-id)
                 :predicted-outcome "pass all 5 promotion gates"
                 :observed-outcome "all 5 gates passed; promoted"
                 :verdict "promoted"))
              (list :promoted t :generation-id generation-id)))))))

(defun check-promoted (store generation-id &key (canaries *memory-canaries*)
                                               (scorer #'answer-scorer))
  "Re-run the canary and utility checks on GENERATION-ID, now live, and return
a report. A failure rolls back to the parent and freezes the next pass. The
post-check rows are what the freeze and promotion precision read."
  (let ((row (generation-row store generation-id)))
    (unless (and row (string= (enchiridion.memory.store:field row "status") "live"))
      (return-from check-promoted (list :held nil :reason :not-live))))
  (multiple-value-bind (canary-ok canary-report) (canary-step store generation-id canaries)
    (record-check store generation-id "post-canary" canary-ok canary-report)
    (let ((utility-ok
            (and canary-ok
                 (let ((parent (generation-parent store generation-id)))
                   (multiple-value-bind (tail-h utility-h scoring-errors)
                       (measure-candidate store generation-id scorer nil parent)
                     (declare (ignore tail-h))
                     (if (plusp scoring-errors)
                         (progn
                           (record-check store generation-id "post-utility"
                                         :unavailable (list :scorer-errors scoring-errors))
                           :unavailable)
                         (multiple-value-bind (ok report)
                             (utility-gate store generation-id :task-hashes utility-h
                                           :baseline (if parent "parent" "retention"))
                           (record-check store generation-id "post-utility" ok report)
                           ok)))))))
      (cond
        ((eq utility-ok :unavailable)
         (list :held t :deferred t :reason :unavailable :failed "post-utility"))
        ((and canary-ok utility-ok)
         (list :held t :generation-id generation-id))
        (t
         (rollback-generation store generation-id)
         (list :held nil :reason :rolled-back
               :failed (if canary-ok "post-utility" "post-canary")))))))

;;;; ------------------------------------------------------------------
;;;; 10. The autonomy controls
;;;; ------------------------------------------------------------------

(defun first-check-result (store generation-id kind)
  "Return the result of GENERATION-ID's first KIND check, or NIL."
  (enchiridion.memory.store:field
   (first (enchiridion.memory.store:query-rows
           store "SELECT result FROM generation_checks
                   WHERE generation_id = ? AND kind = ? ORDER BY id LIMIT 1"
           (list generation-id kind)))
   "result"))

(defun first-decisive-check-result (store generation-id kind)
  "Return GENERATION-ID's first decisive ('pass' or 'fail') KIND check, or NIL."
  (enchiridion.memory.store:field
   (first (enchiridion.memory.store:query-rows
           store "SELECT result FROM generation_checks
                   WHERE generation_id = ? AND kind = ? AND result IN ('pass', 'fail')
                   ORDER BY id LIMIT 1"
           (list generation-id kind)))
   "result"))

(defun precision-reset-generation (store)
  "Return the generation id the operator last reset promotion precision at."
  (ensure-generation-state store)
  (or (enchiridion.memory.store:field
       (first (enchiridion.memory.store:query-rows
               store "SELECT precision_reset_generation AS g FROM memory_state WHERE id = 1"))
       "g")
      0))

(defun promotion-precision (store &key (window *precision-window*))
  "Return (:CHECKED :PASSED :PRECISION) over the last WINDOW promotions since
the precision reset, counting each promotion's first decisive post-canary and post-utility checks."
  (let ((checked 0) (passed 0))
    (dolist (row (enchiridion.memory.store:query-rows
                  store
                  "SELECT id FROM generations
                    WHERE promoted_ts IS NOT NULL AND id > ?
                    ORDER BY id DESC LIMIT ?"
                  (list (precision-reset-generation store) window)))
      (let* ((id (enchiridion.memory.store:field row "id"))
             (canary (first-decisive-check-result store id "post-canary"))
             (utility (first-decisive-check-result store id "post-utility")))
        (cond
          ((equal canary "fail")
           (incf checked))
          ((and (equal canary "pass") utility)
           (incf checked)
           (when (string= utility "pass")
             (incf passed))))))
    (list :checked checked :passed passed
          :precision (and (plusp checked) (/ passed checked)))))

(defun quarantine-rate (store &key (window *quarantine-window*))
  "Return a plist of the last WINDOW candidates the gates decided on: :N, how
many, :QUARANTINED, how many were, and :RATE, or NIL when none was gated.
A held candidate passed every gate, so it counts as gated and not quarantined."
  (let* ((rows (enchiridion.memory.store:query-rows
                store
                "SELECT promotion_result FROM generations
                  WHERE promotion_result IN ('promoted', 'quarantined', 'held')
                  ORDER BY promotion_checked_ts DESC, id DESC LIMIT ?"
                (list window)))
         (n (length rows))
         (quarantined (count "quarantined" rows
                             :key (lambda (r) (enchiridion.memory.store:field
                                               r "promotion_result"))
                             :test #'string=)))
    (list :n n :quarantined quarantined :rate (and (plusp n) (/ quarantined n)))))

(defun precision-frozen-p (store)
  "Return T when enough promotions have been checked and too few held up."
  (let ((report (promotion-precision store)))
    (and (>= (getf report :checked) *precision-min-checked*)
         (< (getf report :precision) (rationalize *precision-min*)))))

(defun quarantine-frozen-p (store)
  "Return T when enough candidates have been gated and too many quarantined."
  (let ((report (quarantine-rate store)))
    (and (>= (getf report :n) *quarantine-min-candidates*)
         (> (getf report :rate) (rationalize *quarantine-max*)))))

(defun promotion-freeze (store)
  "Return why promotion is frozen, :PRECISION or :QUARANTINE-RATE, or NIL.
A precision freeze holds until the operator resets it; a quarantine-rate
freeze lifts once held candidates bring the rate back under its ceiling."
  (cond ((precision-frozen-p store) :precision)
        ((quarantine-frozen-p store) :quarantine-rate)))

(defun reset-promotion-precision (store)
  "Start promotion precision afresh from the generations that come next, which
is how the operator lifts a precision freeze, and return the watermark."
  (ensure-generation-state store)
  (let ((watermark (or (enchiridion.memory.store:field
                        (first (enchiridion.memory.store:query-rows
                                store "SELECT COALESCE(MAX(id), 0) AS g FROM generations"))
                        "g")
                       0)))
    (enchiridion.memory.store:exec
     store "UPDATE memory_state SET precision_reset_generation = ? WHERE id = 1"
     (list watermark))
    watermark))

(defun t2-interval (store)
  "Return the seconds between T2 passes: the frozen interval while the
quarantine rate is over its ceiling, the ordinary one otherwise."
  (if (quarantine-frozen-p store) *t2-frozen-interval-seconds* *t2-interval-seconds*))

;;;; ------------------------------------------------------------------
;;;; 11. The T2 schedule and the pass
;;;; ------------------------------------------------------------------

(defun last-t2-ts (store)
  "Return the universal time the last T2 pass ended, or NIL before the first."
  (ensure-generation-state store)
  (enchiridion.memory.store:field
   (first (enchiridion.memory.store:query-rows
           store "SELECT last_t2_ts AS ts FROM memory_state WHERE id = 1"))
   "ts"))

(defconstant +t2-preflight-retry-seconds+ 300)

(defun t2-preflight-signature (canaries)
  "Return the settings key for a missing-instrument retry."
  (content-hash
   (with-standard-io-syntax
     (prin1-to-string
      (list canaries *canary-min-families* (not (null *assertion-deriver*))
            *memory-gate-min-n* *utility-max-tasks*
            *tail-min-n* *tail-rarity-fraction*)))))

(defun mark-t2-preflight-retry (store canaries now)
  "Throttle the next missing-instrument check with unchanged settings."
  (enchiridion.memory.store:exec
   store "INSERT OR REPLACE INTO t2_preflight_retry (id, ts, signature) VALUES (1, ?, ?)"
   (list now (t2-preflight-signature canaries))))

(defun t2-preflight-wait-p (store canaries now)
  "Return whether a recent preflight with the same settings found missing instruments."
  (let ((row (first (enchiridion.memory.store:query-rows
                     store "SELECT ts, signature FROM t2_preflight_retry WHERE id = 1"))))
    (and row
         (< (- now (enchiridion.memory.store:field row "ts"))
            +t2-preflight-retry-seconds+)
         (equal (enchiridion.memory.store:field row "signature")
                (t2-preflight-signature canaries)))))

(defun mark-t2-pass (store &key (now (get-universal-time)))
  "Record that a T2 pass ended at NOW, whatever it decided, with the newest
episode it ended at, and return NOW."
  (enchiridion.memory.store:with-store-transaction (store)
    (ensure-generation-state store)
    (enchiridion.memory.store:exec
     store "UPDATE memory_state
               SET last_t2_ts = ?,
                   last_t2_episode = (SELECT COALESCE(MAX(id), 0) FROM episodes)
             WHERE id = 1"
     (list now))
    (enchiridion.memory.store:exec store "DELETE FROM t2_preflight_retry WHERE id = 1"))
  now)

(defun new-episode-count (store)
  "Return how many derivable episodes arrived after the last T2 pass ended.
Sleep turns and saved memories do not make a pass due; see
+DERIVATION-SCOPE-SQL+."
  (ensure-generation-state store)
  (or (enchiridion.memory.store:field
       (first (enchiridion.memory.store:query-rows
               store
               (format nil "SELECT COUNT(*) AS n FROM episodes e
                             WHERE ~A
                               AND e.id > (SELECT COALESCE(last_t2_episode, 0)
                                             FROM memory_state WHERE id = 1)"
                       +derivation-scope-sql+)))
       "n")
      0))

(defun t2-due-p (store &key (now (get-universal-time)) (canaries *memory-canaries*))
  "Return T when a T2 pass should run: always if a candidate is building, else
on interval or *T2-EPISODE-THRESHOLD* new episodes (threshold disabled while
quarantine-frozen), unless throttled by a recent missing-instrument preflight."
  (or (and (current-building-generation store) t)
      (let ((last (last-t2-ts store)))
        (and (or (null last)
                 (>= (- now last) (t2-interval store))
                 (and (not (quarantine-frozen-p store))
                      (>= (new-episode-count store) *t2-episode-threshold*)))
             (not (t2-preflight-wait-p store canaries now))))))

(defun t2-pass-spend (store &key (now (get-universal-time)))
  "Return the cost-weighted tokens T2 spent in the rolling twenty-four hours
before NOW: input plus output at +T2-OUTPUT-TOKEN-WEIGHT+."
  (let ((usage (enchiridion.memory.store:usage-total-since
                store (- now 86400) :channel :t2)))
    (+ (getf usage :input)
       (* +t2-output-token-weight+ (getf usage :output)))))

;;;; ------------------------------------------------------------------
;;;; 12. What one tick may spend
;;;; ------------------------------------------------------------------
;;
;; *T2-MAX-TOKENS-PER-PASS* bounds a rolling day, but the check above it ran once
;; per tick and then let a whole batch through. The reservation below charges
;; each episode's worst case first, for the scheduled build only: a direct
;; BUILD-CANDIDATE call passes its own limit.

;; derive.lsp loads after this file; the reservation reads its text at runtime.
(declaim (ftype (function (&optional t) string) assertion-parser-brief))
(declaim (ftype (function (string t) string) deriver-record-text))
(declaim (special +deriver-context-limit+))

(defparameter +octets-per-token+ 4
  "The UTF-8 octets one input token averages. Prose tokenises near it, code and
dense scripts use fewer, so it estimates the prompt rather than bounding it.")

(defparameter +t2-message-chars+ 160
  "Characters one deriver message spends on its header, apart from the brief and
the record.")

(defun t2-prompt-tokens (episode)
  "Estimate the input tokens one deriver prompt about EPISODE carries: the brief
and the cut record in octets, the character-bounded earlier turn and header at
one token each. Prose tokenises near the octet rate and code below it, so this
estimates the prompt rather than bounding it."
  (let ((text (deriver-record-text (episode-body episode) (episode-role episode))))
    (+ (ceiling (+ (length (enchiridion.compat:encode-utf8 (assertion-parser-brief)))
                   (length (enchiridion.compat:encode-utf8 text)))
                +octets-per-token+)
       +deriver-context-limit+
       +t2-message-chars+)))

(defun t2-derivation-bound (episode)
  "Return the cost-weighted tokens one deriver call about EPISODE reserves: the
prompt estimate plus the reply, capped by *T2-DERIVER-MAX-TOKENS*."
  (+ (t2-prompt-tokens episode)
     (* +t2-output-token-weight+ (or *t2-deriver-max-tokens* 0))))

(defun t2-episode-bound (episode)
  "Return T2-DERIVATION-BOUND for every attempt a retry may cost."
  (* +t2-deriver-attempts+ (t2-derivation-bound episode)))

(defun t2-budget-room (store &key (now (get-universal-time)))
  "Return the pass budget's remaining cost-weighted tokens before NOW."
  (max 0 (- *t2-max-tokens-per-pass* (t2-pass-spend store :now now))))

(defparameter +t2-observed-cost-min-episodes+ 10
  "Minimum derived episodes (or recent :t2 calls) before admission uses
observed per-episode spend instead of the static worst-case bound.")

(defun t2-observed-episode-cost (store)
  "Return an observed cost-weighted token estimate per episode (with 25%
headroom) from the active generation or recent :t2 usage rows, or NIL when
fewer than +T2-OBSERVED-COST-MIN-EPISODES+ samples exist."
  (when store
    (let* ((building (current-building-generation store))
           (gen-row (and building (generation-row store building)))
           (derived (and gen-row (enchiridion.memory.store:field gen-row "episodes_derived")))
           (cost (and gen-row (enchiridion.memory.store:field gen-row "cost_used"))))
      (cond
        ((and (integerp derived) (>= derived +t2-observed-cost-min-episodes+)
              (integerp cost) (plusp cost))
         (ceiling (* cost 5) (* derived 4)))
        (t
         (let* ((row (first (enchiridion.memory.store:query-rows
                             store
                             "SELECT COUNT(*) AS calls,
                                     COALESCE(SUM(input), 0) AS input,
                                     COALESCE(SUM(output), 0) AS output
                                FROM (SELECT input, output FROM usage
                                       WHERE channel = 't2'
                                       ORDER BY id DESC LIMIT 50)")))
                (calls (and row (enchiridion.memory.store:field row "calls")))
                (input (and row (enchiridion.memory.store:field row "input")))
                (output (and row (enchiridion.memory.store:field row "output"))))
           (when (and (integerp calls) (>= calls +t2-observed-cost-min-episodes+))
             (let ((total (+ (or input 0) (* +t2-output-token-weight+ (or output 0))))
                   (episodes (max 1 (* calls (max 1 *t2-deriver-batch-size*)))))
               (when (plusp total)
                 (ceiling (* total 5) (* episodes 4)))))))))))

(defun t2-episode-reservation (episode &key observed)
  "Return the cost-weighted tokens reserved for EPISODE: OBSERVED (floored at
T2-PROMPT-TOKENS) when recent spend is known, else the static T2-EPISODE-BOUND."
  (if (and (integerp observed) (plusp observed))
      (max (t2-prompt-tokens episode) observed)
      (t2-episode-bound episode)))

(defun t2-admitted-episodes (episodes room &key observed)
  "Return how many of EPISODES a build may derive under ROOM, each charged
T2-EPISODE-RESERVATION. The admitted episodes are a prefix of the batch order
that ends at the first one the room cannot cover, so a day cap below one call's
reservation derives nothing until it has room again."
  (let ((left room)
        (admitted 0))
    (loop for episode in episodes
          for bound = (t2-episode-reservation episode :observed observed)
          while (<= bound left)
          do (decf left bound)
             (incf admitted))
    admitted))

(defun t2-reservation-too-large-p (episode &key observed)
  "Return T when one derivation of EPISODE reserves more than the whole pass
budget, so no tick can admit it while these settings hold."
  (and episode (> (t2-episode-reservation episode :observed observed)
                  *t2-max-tokens-per-pass*)))

(defun t2-episode-budget-too-small-p (store)
  "Return T when the next episode the build would derive reserves more than the
whole pass budget. A candidate waiting for its verdict is gated first, so it
does not count."
  (and (null (complete-candidate-generation store))
       (t2-reservation-too-large-p
        (first (candidate-episodes store (or (current-building-generation store) 0) 1))
        :observed (t2-observed-episode-cost store))))

(defun t2-refusal (store &key (now (get-universal-time)))
  "Return why no T2 pass may run on this tick, or NIL."
  (cond
    ((or (not (enabled-p)) (not *t2-enabled-p*)) :disabled)
    ((not (t2-due-p store :now now)) :not-due)
    ;; Held candidates can lift a quarantine freeze, but only the operator lifts a precision freeze
    ((precision-frozen-p store) :frozen-precision)
    ((>= (t2-pass-spend store :now now) *t2-max-tokens-per-pass*) :pass-budget-spent)
    ((t2-episode-budget-too-small-p store) :episode-budget-too-small)
    (t nil)))

(defun live-unchecked-p (store generation-id)
  "Return T when GENERATION-ID is live and has not yet completed a decisive post-promotion check."
  (when (plusp generation-id)
    (let ((canary (first-decisive-check-result store generation-id "post-canary")))
      (or (null canary)
          (and (string= canary "pass")
               (null (first-decisive-check-result store generation-id "post-utility")))))))

(defun gate-t2-candidate (store generation-id &key canaries scorer now tail (recovered nil))
  "Gate GENERATION-ID, end the pass, and return the plist RUN-T2-PASS returns.
RECOVERED says the candidate was built by an earlier pass and never gated."
  (let ((gate (gate-candidate store generation-id :canaries canaries :scorer scorer :tail tail)))
    (mark-t2-pass store :now (or now (get-universal-time)))
    (list :outcome (cond ((getf gate :promoted) :promoted)
                         ((eq (getf gate :reason) :held) :held)
                         ((eq (getf gate :reason) :quarantined) :quarantined)
                         ((eq (getf gate :reason) :unavailable) :unavailable)
                         (t :skipped))
          :generation-id generation-id
          :failed (getf gate :failed)
          :freeze (getf gate :freeze)
          :reason (getf gate :reason)
          :recovered recovered)))

(defun run-t2-pass (store &key (canaries *memory-canaries*)
                               (scorer #'answer-scorer)
                               (limit *memory-t2-episodes-per-tick*)
                               now
                               (cancel-p nil)
                               (yield-p nil)
                               (on-progress nil)
                               (wave-size nil))
  "Run one tick of a T2 pass and return a status plist. Order: post-check an
unchecked live generation (rolling back on failure), run preflight and gate
any stranded candidate before starting a new build, and mark LAST_T2_TS only when a pass ends.
The build admits what the pass budget's remaining room reserves (section 12) and
takes nothing once the room is gone; T2-REFUSAL still refuses the whole pass at
the cap, so a spent budget can hold a complete candidate back until next tick."
  (let* ((live (live-generation-id store))
         (building (current-building-generation store))
         (unchecked (and (null building) (live-unchecked-p store live)))
         (caught-up nil))
    (labels ((report-progress (phase &key generation-id tail-pending)
             (when on-progress
               (ignore-errors
                 (funcall on-progress
                          (list :phase phase
                                :generation-id generation-id
                                :tail-pending tail-pending)))))
           (prepare-tail (sample pending &optional generation-id)
             (when (and (plusp pending) (not caught-up))
               (setf caught-up t)
               (report-progress :scoring-rarity
                                :generation-id generation-id
                                :tail-pending pending)
               (score-pending-tail-answers store)
               (setf (values sample pending) (tail-sample store)))
             (when (plusp pending)
               (return-from run-t2-pass
                 (list :outcome :maintenance-pending :tail-pending pending)))
             sample))
      (when unchecked
        (let ((check (check-promoted store live :canaries canaries :scorer scorer)))
          (unless (getf check :held)
            (mark-t2-pass store :now (or now (get-universal-time)))
            (return-from run-t2-pass
              (list :outcome :rolled-back :generation-id live :failed (getf check :failed))))))
      (unless building
        (multiple-value-bind (preflight sample) (t2-preflight store :canaries canaries)
          (when (getf preflight :missing)
            (mark-t2-preflight-retry store canaries (or now (get-universal-time)))
            (return-from run-t2-pass (list* :outcome :instrument-missing preflight)))
          (let ((tail (prepare-tail sample (getf preflight :tail-pending)))
                (stranded (complete-candidate-generation store)))
            (when stranded
              (report-progress :gating :generation-id stranded)
              (return-from run-t2-pass
                (gate-t2-candidate store stranded :canaries canaries :scorer scorer
                                   :now now :tail tail :recovered t))))))
      (let* ((queued (candidate-episodes store (or building 0) limit))
             (room (t2-budget-room store :now (or now (get-universal-time))))
             (observed (t2-observed-episode-cost store))
             (admitted (t2-admitted-episodes queued room :observed observed)))
        (when (and queued (zerop admitted))
          (return-from run-t2-pass
            (list :outcome :skipped
                  :reason (if (and (plusp room)
                                   (t2-reservation-too-large-p (first queued)
                                                               :observed observed))
                              :episode-budget-too-small
                              :pass-budget-spent))))
        (let ((build (build-candidate store
                                      :limit admitted
                                      :cancel-p cancel-p
                                      :yield-p yield-p
                                      :on-progress on-progress
                                      :wave-size wave-size)))
          (cond
            ((eq (getf build :reason) :claimed)
             (list :outcome :building
                   :generation-id (getf build :generation-id)
                   :remaining (getf build :remaining)
                   :claimed t))
            ((not (getf build :built))
             (list :outcome :skipped :reason (getf build :reason)))
            ((eq (getf build :status) :building)
             (list :outcome :building
                   :generation-id (getf build :generation-id)
                   :remaining (getf build :remaining)
                   :skipped (getf build :skipped)
                   :failed (getf build :failed)
                   :cancelled (getf build :cancelled)))
            (t
             (let ((gen-id (getf build :generation-id)))
               (multiple-value-bind (sample pending) (tail-sample store)
                 (let ((tail (prepare-tail sample pending gen-id)))
                   (report-progress :gating :generation-id gen-id)
                   (gate-t2-candidate store gen-id
                                      :canaries canaries :scorer scorer :now now
                                      :tail tail)))))))))))

(defun read-replay-probes (path)
  "Read session, channel, cue, and expected evidence from a TSV file at PATH.
Blank lines and lines starting with # are skipped."
  (with-open-file (stream path :external-format :utf-8)
    (loop for line = (read-line stream nil)
          for number from 1
          while line
          unless (or (zerop (length line)) (char= (char line 0) #\#))
            collect (let ((fields (uiop:split-string line :separator '(#\Tab))))
                      (unless (and (= (length fields) 4)
                                   (every (lambda (field)
                                            (plusp (length (string-trim " " field))))
                                          fields))
                        (error 'enchiridion.errors:configuration-error
                               :key :replay
                               :detail (format nil "Expected four nonempty TSV fields on line ~D."
                                               number)))
                      (destructuring-bind (session channel cue evidence) fields
                        (list :session session :channel channel :cue cue
                              :evidence evidence))))))

(defun replay-task-score (store task generation now budget)
  (let* ((cue (task-cue-text (getf task :cue)))
         (rows (retrieve-rows-for-turn store cue :session (getf task :session)
                                       :channel (getf task :channel)
                                       :generation generation :now now)))
    (if (getf task :evidence)
        (let ((pack (render-pack (select-pack-rows store cue rows)
                                 :cue cue :budget budget)))
          (if (and pack (search (getf task :evidence) pack :test #'char-equal))
              1 0))
        (answer-scorer store task nil rows))))

(defun replay-arm-comparison (scores arm baseline)
  (let ((wins 0) (losses 0) (total 0.0) (count (length scores)))
    (dolist (row scores)
      (let ((delta (- (nth arm row) (nth baseline row))))
        (incf total delta)
        (cond ((plusp delta) (incf wins))
              ((minusp delta) (incf losses)))))
    (list :delta (/ total count)
          :wins wins
          :losses losses
          :ties (- count wins losses))))

(defun replay-generation (store candidate &key (budget *memory-pack-chars*)
                                            probes (now (get-universal-time)))
  "Replay retrieval for CANDIDATE against raw history and live generation on STORE.
Uses PROBES (from READ-REPLAY-PROBES) when supplied, or log-derived UTILITY-TASKS.
Disables embedding and model reranking; never writes gate results or promotes."
  (unless (and (integerp budget) (plusp budget)
               (integerp candidate) (plusp candidate)
               (generation-row store candidate))
    (error 'enchiridion.errors:configuration-error
           :key :replay
           :detail "Expected a positive budget and an existing candidate generation."))
  (let ((live (live-generation-id store)))
    (when (= live candidate)
      (error 'enchiridion.errors:configuration-error
             :key :replay
             :detail (format nil "Candidate must differ from live generation ~D." live)))
    (let* ((*memory-embedder* nil)
           (*memory-reranker* nil)
           (*gate-pack-chars* budget)
           (arms (list nil live candidate))
           (tasks (if probes probes (utility-tasks store))))
      (if (null tasks)
          (list :replayed nil :reason :no-tasks
                :budget budget :live live :candidate candidate)
          (let* ((scores (loop for task in tasks
                               collect (loop for arm in arms
                                             collect (replay-task-score store task arm now budget))))
                 (count (length scores)))
            (list :replayed t
                  :tasks count
                  :budget budget
                  :live live
                  :candidate candidate
                  :metric (if probes :evidence :source-rank)
                  :raw (/ (reduce #'+ scores :key #'first) count)
                  :live-score (/ (reduce #'+ scores :key #'second) count)
                  :candidate-score (/ (reduce #'+ scores :key #'third) count)
                  :vs-live (replay-arm-comparison scores 2 1)
                  :vs-raw (replay-arm-comparison scores 2 0)
                  :live-vs-raw (replay-arm-comparison scores 1 0)))))))
