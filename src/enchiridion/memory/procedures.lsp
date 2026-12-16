;;;; procedures.lsp --- Procedural skill storage and compilation (SkillCompiler).
;;;;
;;;; Manages generation-scoped rows in `procedures`, supporting progression from
;;;; textual procedures (`form = 'text'`) to validated compiled assets (`'compiled'`).

(in-package #:enchiridion.memory)

(defun record-procedure (store &key name (granularity "subtask")
                                    (applicable-when "")
                                    (requires '()) (produces '())
                                    (body "") (form "text")
                                    (trigger-l0 "") (source-episodes "")
                                    (generation-id (live-generation-id store))
                                    (now (get-universal-time)))
  "Insert a procedure row under GENERATION-ID and return its row id, or NIL if no generation."
  (when (and store (integerp generation-id) (plusp generation-id))
    (check-type name string)
    (enchiridion.memory.store:with-store-lock (store)
      (enchiridion.memory.store:exec
       store
       "INSERT INTO procedures
          (generation_id, name, granularity, applicable_when, requires_json,
           produces_json, body, form, trigger_l0, evidence_count, distinct_tasks,
           failures, admitted_ts, retired_ts, source_episodes, source_spans, run_id)
          VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, 1, 1, 0, ?, NULL, ?, '[]', ?)"
       (list generation-id
             (enchiridion.memory.store:scrubbed name)
             (enchiridion.memory.store:scrubbed (or granularity "subtask"))
             (enchiridion.memory.store:scrubbed (or applicable-when ""))
             (com.inuoe.jzon:stringify (coerce (or requires '()) 'vector))
             (com.inuoe.jzon:stringify (coerce (or produces '()) 'vector))
             (enchiridion.memory.store:scrubbed (or body ""))
             (enchiridion.memory.store:scrubbed (or form "text"))
             (enchiridion.memory.store:scrubbed (or trigger-l0 ""))
             (when (string= form "compiled") now)
             (enchiridion.memory.store:scrubbed (or source-episodes ""))
             generation-id))
      (enchiridion.memory.store:last-row-id store))))

(defun compile-procedure (store procedure-id &key body (form "compiled")
                                                  (now (get-universal-time)))
  "Promote PROCEDURE-ID to compiled form with optional updated BODY."
  (when (and store (integerp procedure-id) (plusp procedure-id))
    (plusp
     (enchiridion.memory.store:exec
      store
      "UPDATE procedures
          SET form = ?,
              body = COALESCE(?, body),
              admitted_ts = COALESCE(admitted_ts, ?)
        WHERE id = ?"
      (list (enchiridion.memory.store:scrubbed form)
            (and body (enchiridion.memory.store:scrubbed body))
            now
            procedure-id)))))

(defun matching-procedures (store cue &key form
                                           (generation-id (live-generation-id store))
                                           (limit 5))
  "Return up to LIMIT unretired procedures in GENERATION-ID whose applicable_when
tokens match CUE, ordered by (evidence_count - failures) descending."
  (when (and store (integerp generation-id) (plusp generation-id))
    (let* ((cue-tokens (remove-duplicates (tokenise (or cue "")) :test #'string=))
           (rows (if form
                     (enchiridion.memory.store:query-rows
                      store
                      "SELECT * FROM procedures
                        WHERE generation_id = ? AND retired_ts IS NULL AND form = ?
                        ORDER BY (evidence_count - failures) DESC, id DESC"
                      (list generation-id form))
                     (enchiridion.memory.store:query-rows
                      store
                      "SELECT * FROM procedures
                        WHERE generation_id = ? AND retired_ts IS NULL
                        ORDER BY (evidence_count - failures) DESC, id DESC"
                      (list generation-id))))
           (matched
             (remove-if-not
              (lambda (row)
                (let ((when-tokens (tokenise (or (enchiridion.memory.store:field
                                                  row "applicable_when")
                                                 ""))))
                  (or (null cue-tokens)
                      (null when-tokens)
                      (some (lambda (tok) (member tok cue-tokens :test #'string=))
                            when-tokens))))
              rows)))
      (subseq matched 0 (min limit (length matched))))))

(defun record-procedure-outcome (store procedure-id success-p)
  "Increment evidence_count (if SUCCESS-P) or failures on PROCEDURE-ID."
  (when (and store (integerp procedure-id) (plusp procedure-id))
    (plusp
     (enchiridion.memory.store:exec
      store
      (if success-p
          "UPDATE procedures SET evidence_count = evidence_count + 1 WHERE id = ?"
          "UPDATE procedures SET failures = failures + 1 WHERE id = ?")
      (list procedure-id)))))
