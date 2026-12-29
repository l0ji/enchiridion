;;;; derive.lsp --- Model-dependent assertion deriver and reranker.
;;;; Implements *ASSERTION-DERIVER* (JSON extraction with span checks) and optional reranking.

(in-package #:enchiridion.memory)

(defparameter +assertion-parser-brief-format+
  "You extract durable facts from one record. Reply with a JSON array only, at most ~D tuples. Each tuple is [subject,relation,object,span_start,span_end,polarity,valid_from,valid_to,belief_status,retracted]. polarity is 1 or 0; polarity, valid_from, valid_to, belief_status (\"supported\" or \"hypothesized\"), and retracted (0 or 1) are optional and may be null. span_start and span_end are a character range in the record that proves the tuple. A turn before the record is context only: it may name the subject, but every span points into the record. Keep facts that stay true, not chatter or one-off commands. If nothing durable, reply [].")

(defparameter +batch-assertion-parser-brief-format+
  "You extract durable facts from numbered records. Reply with a JSON array only, at most ~D tuples per record. Each tuple is [record_id,subject,relation,object,span_start,span_end,polarity,valid_from,valid_to,belief_status,retracted]. record_id is the integer ID shown in each record header. polarity is 1 or 0; polarity, valid_from, valid_to, belief_status (\"supported\" or \"hypothesized\"), and retracted (0 or 1) are optional and may be null. span_start and span_end are a character range inside that record's body (0-indexed from the start of the body text) that proves the tuple. A turn before the first record is context only: it may name a subject, but every span points into a record. Keep facts that stay true, not chatter or one-off commands. If nothing durable in any record, reply [].")

(defun max-assertions-per-record ()
  "Return the per-record assertion limit from the volume gate's write allowance."
  (max 1 (or *memory-writes-per-episode* 8)))

(defun assertion-parser-brief (&optional (limit (max-assertions-per-record)))
  "Return the parser brief asking for at most LIMIT tuples."
  (format nil +assertion-parser-brief-format+ limit))

(defun batch-assertion-parser-brief (&optional (limit (max-assertions-per-record)))
  "Return the batched parser brief asking for at most LIMIT tuples per record."
  (format nil +batch-assertion-parser-brief-format+ limit))

(defun json-object-field (object key &optional default)
  "Return KEY from a parsed JSON OBJECT, or DEFAULT.
PARSE-JSON normalises objects to plists with keyword keys; the hash-table
branch covers a caller that hands over jzon's own shape."
  (cond
    ((hash-table-p object) (gethash key object default))
    ((listp object)
     (getf object (intern (string-upcase key) :keyword) default))
    (t default)))

(defun json-array-as-list (value)
  "Return a parsed JSON array as a list, or NIL for anything else."
  (cond
    ((null value) nil)
    ((vectorp value) (coerce value 'list))
    ((listp value) value)
    (t nil)))

(defun json-index (sequence index &optional default)
  "Return element INDEX of SEQUENCE, or DEFAULT when INDEX is out of range."
  (if (and (integerp index) (< -1 index (length sequence)))
      (elt sequence index)
      default))

(defun json-tuple-p (value)
  "Return T when VALUE is a parsed JSON array, not an object plist."
  (or (vectorp value)
      (and (listp value) (not (keywordp (first value))))))

(defun strip-json-fence (text)
  "Return TEXT with a markdown code fence removed when one is present."
  (let* ((trimmed (string-trim '(#\Space #\Tab #\Newline #\Return) text))
         (open (search "```" trimmed)))
    (if open
        (let* ((after (subseq trimmed (+ open 3)))
               (newline (position #\Newline after))
               (body (if newline (subseq after (1+ newline)) after))
               (close (search "```" body)))
          (string-trim '(#\Space #\Tab #\Newline #\Return)
                       (if close (subseq body 0 close) body)))
        trimmed)))

(defun json-array-text-p (text)
  "Return T when TEXT looks like a JSON array after fence removal."
  (let ((trimmed (strip-json-fence text)))
    (and (plusp (length trimmed))
         (char= (char trimmed 0) #\[))))

(defun parse-assertion-json (text)
  "Parse TEXT as a JSON array of assertion objects, returning NIL on malformed
output instead of signalling."
  (handler-case
      (let ((start (position #\[ text))
            (end (position #\] text :from-end t)))
        (when (and start end (< start end))
          (json-array-as-list
           (enchiridion.llm:parse-json (subseq text start (1+ end))))))
    (error () nil)))

(defun json-integer (value)
  (cond ((integerp value) value)
        ((and (realp value) (= value (floor value))) (floor value))
        (t nil)))

(defun assertion-from-json (object episode)
  "Return one ASSERTION from OBJECT, or NIL when a required field is missing.
OBJECT is a legacy keyword plist or the compact tuple
[subject,relation,object,span_start,span_end,polarity,valid_from,valid_to],
whose last three entries may be absent. The span is required and is validated
later; a row with no span is not an assertion."
  (let* ((tuple-p (json-tuple-p object))
         (field (lambda (name index &optional default)
                  (if tuple-p
                      (json-index object index default)
                      (json-object-field object name default))))
         (subject (funcall field "subject" 0))
         (relation (funcall field "relation" 1))
         (object-value (funcall field "object" 2))
         (polarity (json-integer (funcall field "polarity" 5 1)))
         (span-start (json-integer (funcall field "span_start" 3)))
         (span-end (json-integer (funcall field "span_end" 4)))
         (valid-from (json-integer (funcall field "valid_from" 6)))
         (valid-to (json-integer (funcall field "valid_to" 7)))
         (raw-status (funcall field "belief_status" 8 "supported"))
         (belief-status (if (and (stringp raw-status)
                                 (member (string-downcase raw-status)
                                         '("hypothesized" "supported" "contradicted" "stale")
                                         :test #'string=))
                            (string-downcase raw-status)
                            "supported"))
         (raw-retracted (funcall field "retracted" 9 0))
         (retracted-p (if (or (eq raw-retracted t)
                              (eql (json-integer raw-retracted) 1))
                          1
                          0)))
    (when (and (stringp subject) (plusp (length subject))
               (stringp relation) (plusp (length relation))
               (stringp object-value) (plusp (length object-value))
               (integerp span-start) (integerp span-end)
               (< span-start span-end))
      (make-assertion
       :subject subject
       :relation relation
       :object object-value
       :polarity (if (member polarity '(0 1)) polarity 1)
       :episode-id (episode-id episode)
       :span-start span-start
       :span-end span-end
       :valid-from valid-from
       :valid-to valid-to
       :tx-from (get-universal-time)
       :authority (episode-authority episode)
       :authority-basis "parser"
       :provenance (episode-provenance episode)
       :cue-type "semantic"
       :run-id 0
       :belief-status belief-status
       :retracted-p retracted-p))))

(defun json-element-spans (text)
  "Return the character spans of the complete elements of TEXT, a JSON array.
An element is an object or a compact tuple. Strings and escapes are skipped, so
a bracket inside one does not open or close anything, and a last element cut
off at the reply cap is not included."
  (let ((start (position #\[ text))
        (depth 0) (in-string nil) (escaped nil)
        (element-start nil) (spans '()))
    (when start
      (loop for index from (1+ start) below (length text)
            for character = (char text index)
            do (cond
                 (escaped (setf escaped nil))
                 ((and in-string (char= character #\\))
                  (setf escaped t))
                 ((char= character #\")
                  (setf in-string (not in-string)))
                 (in-string)
                 ((or (char= character #\{) (char= character #\[))
                  (when (zerop depth) (setf element-start index))
                  (incf depth))
                 ((or (char= character #\}) (char= character #\]))
                  (cond
                    ((plusp depth)
                     (decf depth)
                     (when (zerop depth)
                       (when element-start
                         (push (cons element-start (1+ index)) spans)
                         (setf element-start nil))))
                    ((char= character #\]) (return)))))))
    (nreverse spans)))

(defun parse-truncated-assertion-json (text)
  "Return the complete elements of TEXT, an array cut off at the reply cap."
  (loop for (start . end) in (json-element-spans text)
        for object = (handler-case
                         (enchiridion.llm:parse-json (subseq text start end))
                       (error () nil))
        when object collect object))

(defun assertions-from-model-text (text episode &key truncated-p
                                                  (limit (max-assertions-per-record)))
  "Return the assertions in TEXT that describe EPISODE, at most LIMIT.
When TRUNCATED-P and TEXT is not a complete array, the complete elements before
the cut are parsed rather than losing the whole reply."
  (let ((objects (or (parse-assertion-json text)
                     (and truncated-p (parse-truncated-assertion-json text))))
        (kept '())
        (count 0))
    (dolist (object objects (nreverse kept))
      (when (>= count limit)
        (return (nreverse kept)))
      (let ((assertion (assertion-from-json object episode)))
        (when assertion
          (push assertion kept)
          (incf count))))))

(defparameter +derivation-cache-seconds+ 86400
  "How long a derivation reply is reused for the same prompt and model.
A failed candidate is retried by building a new generation, which would
otherwise call the model over the same episodes again. Reuse makes a retry
inside the horizon free; the horizon lets a later retry sample afresh.")

(defparameter +incomplete-derivation-reply+ "T2_INCOMPLETE_REPLY"
  "Cache marker for a capped reply without a complete assertion.")

(defun derivation-cache-key (backend model messages)
  "Return the cache key for MODEL and MESSAGES on BACKEND: a digest of the whole
prompt, reply cap, and reasoning effort so changed settings use a different key."
  (content-hash
   (format nil "~A/~A/~A/~A~%~{~A~^~%~}"
           (enchiridion.llm:backend-name backend)
           (or model "") *t2-deriver-max-tokens*
           (or *t2-deriver-reasoning-effort* "")
           (mapcar #'enchiridion.llm:message-content messages))))

(defun cached-derivation-reply (store key now)
  "Return the reply cached under KEY and still fresh at NOW, or NIL."
  (when (and store key)
    (let ((row (first (enchiridion.memory.store:query-rows
                       store
                       "SELECT response, created_ts FROM derivation_cache
                         WHERE key = ?"
                       (list key)))))
      (when (and row
                 (let ((created (enchiridion.memory.store:field row "created_ts")))
                   (and (integerp created)
                        (> (+ created +derivation-cache-seconds+) now))))
        (enchiridion.memory.store:field row "response")))))

(defun cache-derivation-reply (store key model reply now)
  "Remember REPLY under KEY and drop entries past the horizon at NOW."
  (when (and store key reply)
    (enchiridion.memory.store:with-store-transaction (store)
      (enchiridion.memory.store:exec
       store
       "INSERT OR REPLACE INTO derivation_cache
          (key, model, response, created_ts) VALUES (?, ?, ?, ?)"
       (list key (if model (enchiridion.llm:model-spec-label model) "") reply now))
      (enchiridion.memory.store:exec
       store
       "DELETE FROM derivation_cache WHERE created_ts < ?"
       (list (- now +derivation-cache-seconds+))))))

(defun list-quarantined-derivations (store)
  "Return plists of capped/incomplete derivation_cache entries in STORE."
  (when store
    (mapcar (lambda (row)
              (list :key (enchiridion.memory.store:field row "key")
                    :model (enchiridion.memory.store:field row "model")
                    :response (enchiridion.memory.store:field row "response")
                    :created-ts (enchiridion.memory.store:field row "created_ts")))
            (enchiridion.memory.store:query-rows
             store
             "SELECT key, model, response, created_ts FROM derivation_cache
               WHERE response = ? ORDER BY created_ts DESC"
             (list +incomplete-derivation-reply+)))))

(defun release-quarantined-derivation (store &key key)
  "Delete quarantined derivation_cache row matching KEY, or all quarantined rows when KEY is NIL.
Return the number of rows released."
  (if (null store)
      0
      (enchiridion.memory.store:with-store-transaction (store)
        (if key
            (enchiridion.memory.store:exec
             store
             "DELETE FROM derivation_cache WHERE key = ? AND response = ?"
             (list key +incomplete-derivation-reply+))
            (enchiridion.memory.store:exec
             store
             "DELETE FROM derivation_cache WHERE response = ?"
             (list +incomplete-derivation-reply+))))))

(defparameter +deriver-context-limit+ 600
  "How much of the turn before a record reaches the deriver's prompt.")

(defparameter +deriver-body-limit+ 20000
  "How much of a conversation record reaches the deriver's prompt.
The cut is a prefix of the body, and a span is validated against the whole
record.")

(defparameter +deriver-tool-body-limit+ 4000
  "How much of a tool result reaches the deriver's prompt.
Tool output is the longest, lowest-yield text in the log: a file dump or a test
log states few facts about the world. Conversation keeps the larger limit.")

(defun deriver-body-limit (role)
  "Return the character budget for one record of ROLE."
  (if (member (string-downcase (or role "")) +tool-result-roles+ :test #'string=)
      +deriver-tool-body-limit+
      +deriver-body-limit+))

(defun deriver-record-text (body role)
  "Return BODY cut to the characters the deriver's prompt carries for ROLE."
  (let ((limit (deriver-body-limit role)))
    (if (> (length body) limit)
        (subseq body 0 limit)
        body)))

(defun previous-episode-body (store episode)
  "Return the body of the preceding non-sleep, non-memory episode in EPISODE's
session (truncated to +DERIVER-CONTEXT-LIMIT+), or NIL."
  (when store
    (let ((row (first (enchiridion.memory.store:query-rows
                       store
                       "SELECT body FROM episodes
                         WHERE session = ? AND id < ?
                           AND channel <> 'sleep' AND role <> 'memory'
                         ORDER BY id DESC LIMIT 1"
                       (list (episode-session episode) (episode-id episode))))))
      (when row
        (let ((body (enchiridion.memory.store:field row "body")))
          (if (> (length body) +deriver-context-limit+)
              (subseq body 0 +deriver-context-limit+)
              body))))))

(defun deriver-context-body (store episode)
  "Return the earlier turn to show the deriver for EPISODE, or NIL.
A user turn states its own subject; the turn before it is the agent's answer,
so only an answer or a tool result needs the extra text."
  (unless (string-equal (episode-role episode) "user")
    (previous-episode-body store episode)))

(defun deriver-reasoning-cap (base-cap)
  "Return the bumped reply cap for a reasoning model above BASE-CAP, or NIL."
  (let ((cap *t2-deriver-reasoning-max-tokens*))
    (when (and (integerp cap) (plusp cap) (> cap (or base-cap 0)))
      cap)))

(defun deriver-complete-and-bill (store backend messages model session
                                  &key deadline-seconds max-tokens)
  "Call BACKEND with per-call deadline, optional max-tokens override, and
configured reasoning effort, billing tokens to *DERIVATION-TOKENS*,
*DERIVATION-COST*, and STORE's :t2 usage ledger."
  (let* ((completion
           (let ((enchiridion.llm:*http-deadline-limit-seconds* deadline-seconds)
                 (enchiridion.llm:*completion-max-tokens* max-tokens)
                 (enchiridion.llm:*completion-reasoning-effort* *t2-deriver-reasoning-effort*)
                 (enchiridion.llm:*completion-session-id*
                   (or enchiridion.llm:*completion-session-id*
                       (enchiridion.llm:derive-session-id
                        (format nil "t2:~A" (or session "default"))))))
             (enchiridion.llm:complete backend messages :model model)))
         (input (enchiridion.llm:completion-input-tokens completion))
         (output (enchiridion.llm:completion-output-tokens completion)))
    (when *derivation-tokens*
      (incf *derivation-tokens*
            (enchiridion.llm:completion-total-tokens completion)))
    (when *derivation-cost*
      (incf *derivation-cost*
            (+ (or input 0) (* +t2-output-token-weight+ (or output 0)))))
    (when store
      (handler-case
          (enchiridion.memory.store:record-usage
           store
           :session session
           :model (enchiridion.llm:completion-model completion)
           :input input
           :output output
           :cache-read (enchiridion.llm:completion-cache-read-tokens completion)
           :cache-write (enchiridion.llm:completion-cache-write-tokens completion)
           :cache-read-reported-p (enchiridion.llm:completion-cache-read-reported-p completion)
           :cache-write-reported-p (enchiridion.llm:completion-cache-write-reported-p completion)
           :channel :t2)
        (error (condition)
          (format *error-output* "~&enchiridion: could not write the T2 usage row: ~A~%"
                  condition))))
    completion))

(defun make-model-assertion-deriver (backend &key model
                                         (deadline-seconds *t2-deriver-deadline-seconds*))
  "Return an assertion deriver calling BACKEND with a per-request HTTP deadline.
Records usage to STORE on :t2, *DERIVATION-TOKENS*, and *DERIVATION-COST*;
malformed model output returns NIL rather than signalling. When a reasoning
model exhausts *T2-DERIVER-MAX-TOKENS* mid-thought (non-empty reasoning-text
with no complete assertion), retries once with *T2-DERIVER-REASONING-MAX-TOKENS*
and keeps that headroom on subsequent calls. Returns
(values ASSERTIONS NIL TRUNCATED-P CACHED-P)."
  (let ((reasoning-observed-p nil))
    (lambda (store episode)
      (let* ((role (episode-role episode))
             (body (episode-body episode))
             (messages (list (enchiridion.llm:system-message
                              (assertion-parser-brief))
                             (enchiridion.llm:user-message
                              (format nil "~@[Earlier turn, for context only:~%~A~%~%~]Record. Session ~A, role ~A, channel ~A.~%~A"
                                      (deriver-context-body store episode)
                                      (episode-session episode)
                                      role
                                      (episode-channel episode)
                                      (deriver-record-text body role)))))
             (key (and store (derivation-cache-key backend model messages)))
             (now (get-universal-time))
             (cached (cached-derivation-reply store key now)))
        (if cached
            (if (string= cached +incomplete-derivation-reply+)
                (values nil nil t t)
                (values (assertions-from-model-text cached episode) nil nil t))
            (let* ((reasoning-cap (deriver-reasoning-cap *t2-deriver-max-tokens*))
                   (initial-cap (and reasoning-observed-p reasoning-cap))
                   (completion (deriver-complete-and-bill
                                store backend messages model (episode-session episode)
                                :deadline-seconds deadline-seconds
                                :max-tokens initial-cap))
                   (reply (enchiridion.llm:completion-text completion))
                   (truncated-p (string= "length"
                                         (enchiridion.llm:completion-stop-reason completion)))
                   (reasoned-p (plusp (length (enchiridion.llm:completion-reasoning-text completion))))
                   (assertions (assertions-from-model-text
                                reply episode :truncated-p truncated-p)))
              (when reasoned-p
                (setf reasoning-observed-p t))
              (when (and truncated-p (null assertions) reasoned-p
                         (null initial-cap) reasoning-cap)
                (setf completion (deriver-complete-and-bill
                                  store backend messages model (episode-session episode)
                                  :deadline-seconds deadline-seconds
                                  :max-tokens reasoning-cap)
                      reply (enchiridion.llm:completion-text completion)
                      truncated-p (string= "length"
                                           (enchiridion.llm:completion-stop-reason completion))
                      assertions (assertions-from-model-text
                                  reply episode :truncated-p truncated-p)))
              (cond
                ((and truncated-p (null assertions))
                 (cache-derivation-reply store key model +incomplete-derivation-reply+ now))
                ((not truncated-p)
                 (cache-derivation-reply store key model reply now)))
              (values assertions nil truncated-p nil)))))))

(defun batch-assertion-from-json (object episodes-by-id)
  "Return (values EPISODE-ID ASSERTION) from one batched JSON tuple or object,
or (values NIL NIL) when record_id or a required field is invalid."
  (let* ((tuple-p (json-tuple-p object))
         (record-id (json-integer
                     (if tuple-p
                         (json-index object 0)
                         (or (json-object-field object "record_id")
                             (json-object-field object "episode_id")))))
         (episode (and record-id (gethash record-id episodes-by-id))))
    (when episode
      (let ((assertion
              (if tuple-p
                  (let ((shifted (if (vectorp object)
                                     (subseq object 1)
                                     (rest object))))
                    (assertion-from-json shifted episode))
                  (assertion-from-json object episode))))
        (when assertion
          (values record-id assertion))))))

(defun batch-assertions-from-model-text (text episodes &key truncated-p
                                                         (limit (max-assertions-per-record)))
  "Return a hash table mapping EPISODE-ID -> list of assertions (at most LIMIT
per episode) parsed from batched model reply TEXT."
  (let ((episodes-by-id (make-hash-table :test #'eql))
        (kept (make-hash-table :test #'eql))
        (counts (make-hash-table :test #'eql))
        (objects (or (parse-assertion-json text)
                     (and truncated-p (parse-truncated-assertion-json text)))))
    (dolist (episode episodes)
      (setf (gethash (episode-id episode) episodes-by-id) episode))
    (dolist (object objects)
      (multiple-value-bind (record-id assertion)
          (batch-assertion-from-json object episodes-by-id)
        (when (and record-id assertion
                   (< (gethash record-id counts 0) limit))
          (push assertion (gethash record-id kept))
          (incf (gethash record-id counts 0)))))
    (maphash (lambda (id list) (setf (gethash id kept) (nreverse list))) kept)
    kept))

(defun batch-deriver-prompt (store episodes)
  "Build the user message for a multi-episode batched derivation call."
  (with-output-to-string (out)
    (let ((context (and episodes (deriver-context-body store (first episodes)))))
      (when context
        (format out "Earlier turn before the first record, for context only:~%~A~%~%" context)))
    (loop for episode in episodes
          for first-p = t then nil
          do (unless first-p (format out "~%---~%~%"))
             (format out "Record ~D (session ~A, role ~A, channel ~A):~%~A~%"
                     (episode-id episode)
                     (episode-session episode)
                     (episode-role episode)
                     (episode-channel episode)
                     (deriver-record-text (episode-body episode)
                                          (episode-role episode))))))

(defun make-model-batch-assertion-deriver (backend &key model
                                                   (deadline-seconds *t2-deriver-deadline-seconds*))
  "Return a batched assertion deriver (STORE EPISODES) -> (values ASSERTIONS-BY-ID
TRUNCATED-P CACHED-P) that packs multiple episodes into one model call to amortize
prompt and reasoning overhead. Applies the same reasoning headroom and adaptive
retry as MAKE-MODEL-ASSERTION-DERIVER."
  (let ((reasoning-observed-p nil))
    (lambda (store episodes)
      (let* ((messages (list (enchiridion.llm:system-message
                              (batch-assertion-parser-brief))
                             (enchiridion.llm:user-message
                              (batch-deriver-prompt store episodes))))
             (key (and store (derivation-cache-key backend model messages)))
             (now (get-universal-time))
             (cached (cached-derivation-reply store key now))
             (session (episode-session (first episodes)))
             (batch-deadline (max deadline-seconds
                                  (min 120 (+ deadline-seconds
                                              (* 5 (max 0 (1- (length episodes)))))))))
        (if cached
            (if (string= cached +incomplete-derivation-reply+)
                (values (make-hash-table :test #'eql) t t)
                (values (batch-assertions-from-model-text cached episodes) nil t))
            (let* ((base-cap (min 8192 (* (max 1 (length episodes))
                                          (or *t2-deriver-max-tokens* 1280))))
                   (reasoning-cap (deriver-reasoning-cap *t2-deriver-max-tokens*))
                   (bumped-cap (and reasoning-cap (max reasoning-cap base-cap)))
                   (initial-cap (if (and reasoning-observed-p bumped-cap)
                                    bumped-cap
                                    (and (> (length episodes) 1) base-cap)))
                   (completion (deriver-complete-and-bill
                                store backend messages model session
                                :deadline-seconds batch-deadline
                                :max-tokens initial-cap))
                   (reply (enchiridion.llm:completion-text completion))
                   (truncated-p (string= "length"
                                         (enchiridion.llm:completion-stop-reason completion)))
                   (reasoned-p (plusp (length (enchiridion.llm:completion-reasoning-text completion))))
                   (by-id (batch-assertions-from-model-text
                           reply episodes :truncated-p truncated-p)))
              (when reasoned-p
                (setf reasoning-observed-p t))
              (when (and truncated-p (zerop (hash-table-count by-id)) reasoned-p
                         bumped-cap (or (null initial-cap) (< initial-cap bumped-cap)))
                (setf completion (deriver-complete-and-bill
                                  store backend messages model session
                                  :deadline-seconds batch-deadline
                                  :max-tokens bumped-cap)
                      reply (enchiridion.llm:completion-text completion)
                      truncated-p (string= "length"
                                           (enchiridion.llm:completion-stop-reason completion))
                      by-id (batch-assertions-from-model-text
                             reply episodes :truncated-p truncated-p)))
              (cond
                ((and truncated-p (zerop (hash-table-count by-id)))
                 (cache-derivation-reply store key model +incomplete-derivation-reply+ now))
                ((not truncated-p)
                 (cache-derivation-reply store key model reply now)))
              (values by-id truncated-p nil)))))))

;;;; Optional cheap-model reranking (falls back to score order on error).

(defparameter +rerank-brief+
  "You rank retrieved records for a question. Each record is numbered. Reply
with the numbers of the records that help answer the question, most helpful
first, separated by commas. Leave out records that do not help. Reply with
numbers only, or with the word none.")

(defun parse-rerank-reply (text count)
  "Return the distinct indices 0..COUNT-1 named in TEXT, in the order given.
The model numbers records from 1."
  (let ((seen '()))
    (dolist (match (cl-ppcre:all-matches-as-strings "\\d+" (or text "")))
      (let ((index (1- (parse-integer match))))
        (when (and (< -1 index count) (not (member index seen)))
          (push index seen))))
    (nreverse seen)))

(defun make-model-reranker (backend &key model (chars 300))
  "Return a reranker calling BACKEND over CHARS-sized cue windows of each body.
Bills token usage to the active retrieval ledger on the :RERANK channel."
  (lambda (cue bodies)
    (let* ((tokens (remove-duplicates (tokenise cue) :test #'string=))
           (listing (with-output-to-string (out)
                      (loop for body in bodies
                            for n from 1
                            do (multiple-value-bind (start end)
                                   (cue-window body tokens chars)
                                 (format out "~D. ~A~%" n
                                         (substitute #\Space #\Newline
                                                     (subseq body start end)))))))
           (completion (enchiridion.llm:complete
                        backend
                        (list (enchiridion.llm:system-message +rerank-brief+)
                              (enchiridion.llm:user-message
                               (format nil "Question: ~A~%~%~A" cue listing)))
                        :model model)))
      (record-memory-usage
       :model (enchiridion.llm:completion-model completion)
       :input (enchiridion.llm:completion-input-tokens completion)
       :output (enchiridion.llm:completion-output-tokens completion)
       :cache-read (enchiridion.llm:completion-cache-read-tokens completion)
       :cache-write (enchiridion.llm:completion-cache-write-tokens completion)
       :cache-read-reported-p (enchiridion.llm:completion-cache-read-reported-p completion)
       :cache-write-reported-p (enchiridion.llm:completion-cache-write-reported-p completion)
       :channel :rerank)
      (parse-rerank-reply (enchiridion.llm:completion-text completion)
                          (length bodies)))))
