;;;; sim.lsp --- Self-Improvement Memory (SIM) for harness evolution.
;;;;
;;;; Groups harness, adaptation, and T2 adjustments by recurring root-cause
;;;; problem, storing rationale, predicted vs. observed outcomes, and provenance.

(in-package #:enchiridion.memory)

(defun ensure-sim-problem (store slug &key (category "") (summary "") (status "open")
                                           (now (get-universal-time)))
  "Return the id of SIM problem SLUG, creating or updating it in STORE."
  (check-type slug string)
  (let* ((clean-slug (enchiridion.memory.store:scrubbed slug))
         (clean-cat (enchiridion.memory.store:scrubbed (or category "")))
         (clean-sum (enchiridion.memory.store:scrubbed (or summary "")))
         (clean-status (enchiridion.memory.store:scrubbed (or status "open"))))
    (enchiridion.memory.store:with-store-transaction (store)
      (let ((existing (first (enchiridion.memory.store:query-rows
                              store
                              "SELECT id, category, summary FROM sim_problems WHERE slug = ?"
                              (list clean-slug)))))
        (if existing
            (let ((id (enchiridion.memory.store:field existing "id")))
              (enchiridion.memory.store:exec
               store
               "UPDATE sim_problems
                   SET category = CASE WHEN ? <> '' THEN ? ELSE category END,
                       summary = CASE WHEN ? <> '' THEN ? ELSE summary END,
                       updated_ts = ?
                 WHERE id = ?"
               (list clean-cat clean-cat clean-sum clean-sum now id))
              id)
            (progn
              (enchiridion.memory.store:exec
               store
               "INSERT INTO sim_problems (slug, category, summary, status, created_ts, updated_ts)
                  VALUES (?, ?, ?, ?, ?, ?)"
               (list clean-slug clean-cat clean-sum clean-status now now))
              (enchiridion.memory.store:last-row-id store)))))))

(defun record-sim-attempt (store problem-slug
                           &key (category "") (summary "") (target-kind "harness")
                                (change-ref "") (rationale "")
                                (predicted-outcome "") (observed-outcome "")
                                (verdict "pending") (model "") (channel "")
                                (config-hash "") (now (get-universal-time)))
  "Record one improvement attempt under PROBLEM-SLUG in STORE and return its id."
  (when store
    (let* ((verdict (or verdict "pending"))
           (problem-id (ensure-sim-problem store problem-slug
                                           :category category
                                           :summary summary
                                           :now now))
           (evaluated-ts (unless (string-equal verdict "pending") now)))
      (enchiridion.memory.store:with-store-lock (store)
        (enchiridion.memory.store:exec
         store
         "INSERT INTO sim_attempts
            (problem_id, target_kind, change_ref, rationale, predicted_outcome,
             observed_outcome, verdict, model, channel, config_hash, created_ts, evaluated_ts)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)"
         (list problem-id
               (enchiridion.memory.store:scrubbed (or target-kind "harness"))
               (enchiridion.memory.store:scrubbed (or change-ref ""))
               (enchiridion.memory.store:scrubbed (or rationale ""))
               (enchiridion.memory.store:scrubbed (or predicted-outcome ""))
               (enchiridion.memory.store:scrubbed (or observed-outcome ""))
               (enchiridion.memory.store:scrubbed verdict)
               (enchiridion.memory.store:scrubbed (or model ""))
               (enchiridion.memory.store:scrubbed (or channel ""))
               (enchiridion.memory.store:scrubbed (or config-hash ""))
               now
               evaluated-ts))
        (enchiridion.memory.store:last-row-id store)))))

(defun resolve-sim-attempt (store attempt-id &key observed-outcome verdict problem-status
                                                  (now (get-universal-time)))
  "Update ATTEMPT-ID's observed outcome, verdict, and optional parent problem status."
  (when store
    (let ((row (first (enchiridion.memory.store:query-rows
                       store "SELECT id, problem_id FROM sim_attempts WHERE id = ?"
                       (list attempt-id)))))
      (when row
        (enchiridion.memory.store:with-store-transaction (store)
          (enchiridion.memory.store:exec
           store
           "UPDATE sim_attempts
               SET observed_outcome = COALESCE(?, observed_outcome),
                   verdict = COALESCE(?, verdict),
                   evaluated_ts = ?
             WHERE id = ?"
           (list (and observed-outcome
                      (enchiridion.memory.store:scrubbed observed-outcome))
                 (and verdict (enchiridion.memory.store:scrubbed verdict))
                 now
                 attempt-id))
          (when problem-status
            (enchiridion.memory.store:exec
             store
             "UPDATE sim_problems SET status = ?, updated_ts = ? WHERE id = ?"
             (list (enchiridion.memory.store:scrubbed problem-status)
                   now
                   (enchiridion.memory.store:field row "problem_id")))))
        t))))

(defun sim-problems (store &key status (limit 20))
  "Return recent SIM problem rows from STORE, newest updated first."
  (when store
    (if status
        (enchiridion.memory.store:query-rows
         store
         "SELECT id, slug, category, summary, status, created_ts, updated_ts
            FROM sim_problems WHERE status = ? ORDER BY updated_ts DESC, id DESC LIMIT ?"
         (list status limit))
        (enchiridion.memory.store:query-rows
         store
         "SELECT id, slug, category, summary, status, created_ts, updated_ts
            FROM sim_problems ORDER BY updated_ts DESC, id DESC LIMIT ?"
         (list limit)))))

(defun sim-attempts (store &key problem-slug problem-id (limit 20))
  "Return recent SIM attempt rows from STORE, optionally filtered by problem."
  (when store
    (cond
      (problem-id
       (enchiridion.memory.store:query-rows
        store
        "SELECT a.*, p.slug AS problem_slug
           FROM sim_attempts a
           JOIN sim_problems p ON p.id = a.problem_id
          WHERE a.problem_id = ?
          ORDER BY a.id DESC LIMIT ?"
        (list problem-id limit)))
      (problem-slug
       (enchiridion.memory.store:query-rows
        store
        "SELECT a.*, p.slug AS problem_slug
           FROM sim_attempts a
           JOIN sim_problems p ON p.id = a.problem_id
          WHERE p.slug = ?
          ORDER BY a.id DESC LIMIT ?"
        (list problem-slug limit)))
      (t
       (enchiridion.memory.store:query-rows
        store
        "SELECT a.*, p.slug AS problem_slug
           FROM sim_attempts a
           JOIN sim_problems p ON p.id = a.problem_id
          ORDER BY a.id DESC LIMIT ?"
        (list limit))))))

(defun format-sim-context (store &key (limit 8) (max-chars 1800))
  "Format a bounded summary of recent SIM problems and attempt verdicts for prompts."
  (when store
    (let ((rows (handler-case (sim-attempts store :limit limit)
                  (error () nil))))
      (when rows
        (let ((used 0)
              (lines '()))
          (dolist (row rows)
            (let* ((slug (enchiridion.memory.store:field row "problem_slug"))
                   (kind (enchiridion.memory.store:field row "target_kind"))
                   (verdict (enchiridion.memory.store:field row "verdict"))
                   (rationale (enchiridion.memory.store:field row "rationale"))
                   (observed (enchiridion.memory.store:field row "observed_outcome"))
                   (line (format nil "- [~A | ~A | ~A] ~A~@[ -> ~A~]"
                                 slug kind verdict
                                 (if (plusp (length rationale))
                                     (subseq rationale 0 (min 100 (length rationale)))
                                     "(no rationale)")
                                 (when (and observed (plusp (length observed)))
                                   (subseq observed 0 (min 100 (length observed)))))))
              (when (> (+ used (length line) 1) max-chars)
                (return))
              (push line lines)
              (incf used (1+ (length line)))))
          (when lines
            (format nil "~%~%Self-improvement memory (recent harness/adaptation outcomes):~%~{~A~%~}"
                    (nreverse lines))))))))
