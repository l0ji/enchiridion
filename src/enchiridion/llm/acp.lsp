;;;; acp.lsp --- Google Antigravity ACP (Agent Client Protocol v1) backend.
;;;;
;;;; Runs `agy acp --stdio` as a stateful JSON-RPC 2.0 subprocess with one
;;;; dedicated stdout reader thread, serialized stdin writes, and bounded RPC
;;;; deadlines. Bridges enchiridion's tools via a suspended loopback Streamable
;;;; HTTP MCP server (src/enchiridion/mcp/server.lsp) so kernel.lsp retains full
;;;; round-by-round control while preserving native Gemini tool calling.
;;;; Registered as :ANTIGRAVITY-ACP at EOF.

(in-package #:enchiridion.llm)

;;;; RFC3339 timestamp & `agy usage --json` proactive quota check.

(defun parse-rfc3339-utc (text)
  "Parse an RFC3339 timestamp (UTC Z or ±HH:MM offset, optional fractional seconds) into universal time, or NIL."
  (when (and (stringp text) (>= (length text) 19))
    (handler-case
        (let* ((year (parse-integer text :start 0 :end 4))
               (month (parse-integer text :start 5 :end 7))
               (day (parse-integer text :start 8 :end 10))
               (hour (parse-integer text :start 11 :end 13))
               (minute (parse-integer text :start 14 :end 16))
               (second (parse-integer text :start 17 :end 19))
               (base (encode-universal-time second minute hour day month year 0))
               (rest (subseq text 19))
               (plus-pos (position #\+ rest))
               (minus-pos (position #\- rest))
               (off-pos (or plus-pos minus-pos)))
          (if (and off-pos (>= (length rest) (+ off-pos 6)))
              (let* ((sign (if (char= (char rest off-pos) #\+) 1 -1))
                     (oh (parse-integer rest :start (1+ off-pos) :end (+ off-pos 3)))
                     (om (parse-integer rest :start (+ off-pos 4) :end (+ off-pos 6)))
                     (offset-secs (* sign (+ (* oh 3600) (* om 60)))))
                (- base offset-secs))
              base))
      (error () nil))))

(defun parse-agy-usage-json (json-text)
  "Parse `agy usage --json` output into a list of plists (:group :window :remaining :reset-at)."
  (let ((parsed (handler-case (com.inuoe.jzon:parse json-text) (error () nil)))
        (rows '()))
    (when (hash-table-p parsed)
      (let* ((cmd (gethash "command" parsed))
             (data (and (hash-table-p cmd) (gethash "data" cmd)))
             (groups (and (hash-table-p data) (gethash "groups" data))))
        (when (vectorp groups)
          (loop for grp across groups
                when (hash-table-p grp)
                  do (let ((gname (or (gethash "name" grp) ""))
                           (buckets (gethash "buckets" grp)))
                       (when (vectorp buckets)
                         (loop for b across buckets
                               when (hash-table-p b)
                                 do (let ((rem (gethash "remaining_fraction" b))
                                          (rst (gethash "reset_time" b)))
                                      (when (numberp rem)
                                        (push (list :group gname
                                                    :window (gethash "window" b)
                                                    :remaining rem
                                                    :reset-at (parse-rfc3339-utc rst))
                                              rows))))))))))
    (nreverse rows)))

(defparameter *agy-usage-runner*
  (lambda (command)
    (enchiridion.compat:with-deadline
        (10 :on-timeout nil)
      (multiple-value-bind (out err code)
          (uiop:run-program (list command "usage" "--json")
                            :output :string :error-output :string :ignore-error-status t)
        (declare (ignore err))
        (when (eql code 0) out))))
  "Function (COMMAND) -> JSON string or NIL for `agy usage --json`. Overridable in tests.")

(defparameter *agy-usage-cache* (make-hash-table :test #'equal)
  "Map of command string -> (FETCHED-AT . ROWS) from `agy usage --json`.")

(defparameter *agy-usage-cache-ttl* 60
  "Seconds to cache `agy usage --json` results for proactive quota checks.")

(defparameter *agy-usage-lock* (bordeaux-threads:make-lock "enchiridion-agy-usage"))

(defun model-matches-agy-group-p (model group-name)
  "Return T when MODEL specifically belongs to Antigravity usage GROUP-NAME."
  (let ((m (string-downcase (or model "")))
        (g (string-downcase (or group-name ""))))
    (cond
      ((zerop (length m)) nil)
      ((search "neon" m) (not (null (search "neon" g))))
      ((search "carbon" m) (not (null (search "carbon" g))))
      ((search "helium" m) (not (null (search "helium" g))))
      ((search "hydrogen" m) (not (null (search "hydrogen" g))))
      ((search "flash" m) (not (null (search "flash" g))))
      ((search "pro" m) (not (null (search "pro" g))))
      ((search "claude" m) (not (null (search "claude" g))))
      ((search "gpt" m) (not (null (search "gpt" g))))
      (t nil))))

(defun antigravity-proactive-quota-check (model now &key (command "agy"))
  "Return a universal-time reset deadline if `agy usage --json` reports MODEL's group exhausted."
  (let* ((cmd (or command "agy"))
         (cache-hit-p nil)
         (rows
           (bordeaux-threads:with-lock-held (*agy-usage-lock*)
             (unless (hash-table-p *agy-usage-cache*)
               (setf *agy-usage-cache* (make-hash-table :test #'equal)))
             (let ((cached (gethash cmd *agy-usage-cache*)))
               (when (and (consp cached)
                          (< (- now (car cached)) *agy-usage-cache-ttl*))
                 (setf cache-hit-p t)
                 (cdr cached))))))
    (unless cache-hit-p
      (let* ((json (ignore-errors (funcall *agy-usage-runner* cmd)))
             (parsed (and (stringp json) (parse-agy-usage-json json))))
        (bordeaux-threads:with-lock-held (*agy-usage-lock*)
          (unless (hash-table-p *agy-usage-cache*)
            (setf *agy-usage-cache* (make-hash-table :test #'equal)))
          (setf (gethash cmd *agy-usage-cache*) (cons now parsed)))
        (setf rows parsed)))
    (when rows
      (let ((matching (remove-if-not (lambda (r)
                                       (model-matches-agy-group-p model (getf r :group)))
                                     rows)))
        (loop for row in matching
              when (<= (getf row :remaining) 0)
                return (or (getf row :reset-at) (+ now 300)))))))

;;;; ACP quota error classification.

(declaim (ftype (function (t) boolean) acp-quota-error-p))

(defun acp-quota-error-p (text)
  "Return T when an ACP error message indicates quota exhaustion or rate limiting."
  (if (not (stringp text))
      nil
      (let ((low (string-downcase text)))
        (not (null (or (search "resource_exhausted" low)
                       (search "quota exceeded" low)
                       (search "quota_exceeded" low)
                       (search "usage limit" low)
                       (search "rate limit" low)
                       (search "rate_limit" low)
                       (search "too many requests" low)
                       (search "http 429" low)
                       (search "(429)" low)))))))

;;;; Pending RPC waiter and active prompt run structs.

(defstruct (acp-rpc-waiter (:constructor make-acp-rpc-waiter))
  (done-p nil :type boolean)
  (result nil :type t)
  (error-message nil :type (or null string))
  (error-code nil :type (or null integer))
  (cv (bordeaux-threads:make-condition-variable :name "acp-rpc-waiter")))

(defstruct (acp-prompt-run (:constructor make-acp-prompt-run))
  (rpc-id 0 :type integer)
  (session-id "" :type string)
  (text-stream (make-string-output-stream))
  (reasoning-stream (make-string-output-stream))
  (input-tokens 0 :type (integer 0 *))
  (output-tokens 0 :type (integer 0 *))
  (stop-reason "" :type string)
  (done-p nil :type boolean)
  (cancelled-p nil :type boolean)
  (denied-permissions '() :type list)
  (error-message nil :type (or null string))
  (error-code nil :type (or null integer))
  (lock (bordeaux-threads:make-lock "acp-prompt-run"))
  (cv (bordeaux-threads:make-condition-variable :name "acp-prompt-run-cv")))

;;;; ACP connection backend.

(defstruct (acp-connection (:constructor %make-acp-connection))
  (command "agy" :type string)
  (args '("acp" "--stdio" "--disable-telemetry") :type list)
  (model "gemini-4-neon" :type string)
  (provider-id :antigravity :type t)
  (cwd nil :type (or null string))
  (timeout 120 :type (integer 1 *))
  (mcp-servers '() :type list)
  (auto-approve-permissions-p nil :type boolean)
  (allowed-permissions '() :type list)
  (turn-lock (bordeaux-threads:make-lock "enchiridion-acp-turn"))
  (lock (bordeaux-threads:make-lock "enchiridion-acp-connection"))
  (write-lock (bordeaux-threads:make-lock "enchiridion-acp-write"))
  (rpc-lock (bordeaux-threads:make-lock "enchiridion-acp-rpc"))
  (pending-rpcs (make-hash-table :test #'equal) :type hash-table)
  (process nil :type t)
  (reader-thread nil :type t)
  (next-id 0 :type (integer 0 *))
  (initialized-p nil :type boolean)
  (supports-system-prompt-meta-p nil :type boolean)
  (supports-image-p nil :type boolean)
  (supports-audio-p nil :type boolean)
  (supports-http-mcp-p t :type boolean)
  (auth-methods '() :type list)
  (session-id nil :type (or null string))
  (session-system-prompt "" :type string)
  (session-tools-key "" :type string)
  (session-allowed-tools (make-hash-table :test #'equal) :type hash-table)
  (session-model nil :type (or null string))
  (session-effort nil :type (or null string))
  (sent-messages '() :type list)
  (mcp-bridge nil :type t)
  (active-run nil :type (or null acp-prompt-run)))

(defun acp-backend (&key (command "agy")
                         (args '("acp" "--stdio" "--disable-telemetry"))
                         (model "gemini-4-neon")
                         (provider-id :antigravity)
                         cwd (timeout 120) (mcp-servers '())
                         (auto-approve-permissions-p nil)
                         (allowed-permissions '()))
  "Return a BACKEND speaking Agent Client Protocol v1 over stdio (e.g. `agy acp`)."
  (%make-acp-connection :command (or command "agy")
                        :args (or args '("acp" "--stdio" "--disable-telemetry"))
                        :model (or model "gemini-4-neon")
                        :provider-id provider-id
                        :cwd cwd
                        :timeout (max 1 (or timeout 120))
                        :mcp-servers mcp-servers
                        :auto-approve-permissions-p (not (null auto-approve-permissions-p))
                        :allowed-permissions (remove-if-not #'stringp
                                                            (if (listp allowed-permissions)
                                                                allowed-permissions
                                                                '()))))

(defun acp-next-id (conn)
  (bordeaux-threads:with-lock-held ((acp-connection-rpc-lock conn))
    (incf (acp-connection-next-id conn))))

(defun acp-write-line (conn json-line)
  (bordeaux-threads:with-lock-held ((acp-connection-write-lock conn))
    (let ((proc (acp-connection-process conn)))
      (unless proc
        (error 'enchiridion.errors:transport-error :detail "ACP process is not running."))
      (let ((in (uiop:process-info-input proc)))
        (write-line json-line in)
        (finish-output in)))))

(defun acp-fail-all-waiters (conn message)
  "Wake every pending RPC waiter and active prompt run on CONN with MESSAGE."
  (bordeaux-threads:with-lock-held ((acp-connection-rpc-lock conn))
    (maphash (lambda (id waiter)
               (declare (ignore id))
               (unless (acp-rpc-waiter-done-p waiter)
                 (setf (acp-rpc-waiter-error-message waiter) message
                       (acp-rpc-waiter-done-p waiter) t)
                 (bordeaux-threads:condition-notify (acp-rpc-waiter-cv waiter))))
             (acp-connection-pending-rpcs conn))
    (clrhash (acp-connection-pending-rpcs conn)))
  (let ((run (acp-connection-active-run conn)))
    (when run
      (bordeaux-threads:with-lock-held ((acp-prompt-run-lock run))
        (unless (acp-prompt-run-done-p run)
          (setf (acp-prompt-run-error-message run) message
                (acp-prompt-run-done-p run) t)
          (bordeaux-threads:condition-notify (acp-prompt-run-cv run)))))))

(defun acp-reset-process-unlocked (conn)
  "Shut down CONN's MCP bridge and ACP subprocess (caller holds or owns teardown)."
  (when (acp-connection-mcp-bridge conn)
    (enchiridion.mcp:stop-mcp-server (acp-connection-mcp-bridge conn))
    (setf (acp-connection-mcp-bridge conn) nil))
  (let ((proc (acp-connection-process conn)))
    (setf (acp-connection-process conn) nil)
    (when proc
      (ignore-errors (uiop:close-streams proc))
      (ignore-errors (uiop:terminate-process proc))
      (ignore-errors (uiop:wait-process proc))))
  (acp-fail-all-waiters conn "ACP process closed.")
  (setf (acp-connection-reader-thread conn) nil
        (acp-connection-initialized-p conn) nil
        (acp-connection-session-id conn) nil
        (acp-connection-active-run conn) nil
        (acp-connection-sent-messages conn) '())
  t)

(defun acp-close (conn)
  "Shut down CONN's MCP bridge and ACP subprocess cleanly under lock."
  (when conn
    (bordeaux-threads:with-lock-held ((acp-connection-lock conn))
      (acp-reset-process-unlocked conn)))
  t)

;;;; Incoming agent requests & dedicated single stdout reader thread.

(defun acp-permission-tool-name (params)
  "Extract the requested tool name from ACP session/request_permission PARAMS, or NIL."
  (when (hash-table-p params)
    (let* ((tc (gethash "toolCall" params))
           (candidate (or (and (hash-table-p tc) (gethash "name" tc))
                          (and (hash-table-p tc) (gethash "toolName" tc))
                          (and (hash-table-p tc) (gethash "title" tc))
                          (gethash "name" params)
                          (gethash "toolName" params))))
      (when (and (stringp candidate) (plusp (length candidate)))
        candidate))))

(defun acp-bridged-tool-allowed-p (conn tool-name)
  "Return T when TOOL-NAME matches a bridged session tool, including AGY's
disambiguated server-name form mcp_enchiridion-bridge_<hash>_enchiridion_<tool>."
  (let ((allowed (acp-connection-session-allowed-tools conn)))
    (or (gethash tool-name allowed)
        (let ((prefix "mcp_enchiridion-bridge_"))
          (when (and (> (length tool-name) (length prefix))
                     (string= tool-name prefix :end1 (length prefix)))
            (let* ((tail (subseq tool-name (length prefix)))
                   (sep (position #\_ tail)))
              (when (and sep (plusp sep) (< (1+ sep) (length tail)))
                (let ((tag (subseq tail 0 sep))
                      (rest (subseq tail (1+ sep))))
                  (and (every #'alphanumericp tag)
                       (>= (length rest) 12)
                       (string= rest "enchiridion_" :end1 12)
                       (gethash rest allowed))))))))))

(defun acp-permission-allowed-p (conn params)
  "Return T only when the active run is not cancelled and PARAMS is permitted via
explicit :AUTO-APPROVE-PERMISSIONS-P, :ALLOWED-PERMISSIONS, or bridged session tools.
Unknown permission requests are denied by default."
  (let ((run (acp-connection-active-run conn)))
    (cond
      ((and run (acp-prompt-run-cancelled-p run)) nil)
      ((acp-connection-auto-approve-permissions-p conn) t)
      (t
       (let ((tool-name (acp-permission-tool-name params)))
         (when tool-name
           (not (null (or (acp-bridged-tool-allowed-p conn tool-name)
                          (member tool-name (acp-connection-allowed-permissions conn)
                                  :test #'string=))))))))))

(defun acp-handle-incoming-request (conn msg)
  "Handle a JSON-RPC request initiated by the ACP agent (permissions or unsupported methods)."
  (let ((id (gethash "id" msg))
        (method (gethash "method" msg))
        (params (gethash "params" msg)))
    (cond
      ((and (stringp method) (string= method "session/request_permission"))
       (let* ((run (acp-connection-active-run conn))
              (cancelled-p (and run (acp-prompt-run-cancelled-p run)))
              (options (and (hash-table-p params) (gethash "options" params)))
              (allow-p (and (not cancelled-p) (acp-permission-allowed-p conn params)))
              (chosen-id nil))
         (when (and (not cancelled-p) (vectorp options))
           (loop for opt across options
                 when (hash-table-p opt)
                   do (let ((kind (gethash "kind" opt))
                            (oid (gethash "optionId" opt)))
                        (when (and (null chosen-id)
                                   (stringp kind)
                                   (if allow-p
                                       (search "allow" kind)
                                       (search "reject" kind)))
                          (setf chosen-id oid)))))
         (let ((tc (and (hash-table-p params) (gethash "toolCall" params)))
               (approved-p (and allow-p chosen-id)))
           (when (and run (not cancelled-p) (not approved-p))
             (let ((denied-name (or (acp-permission-tool-name params) "unknown")))
               (bordeaux-threads:with-lock-held ((acp-prompt-run-lock run))
                 (pushnew denied-name (acp-prompt-run-denied-permissions run) :test #'string=))))
           (enchiridion.log:log-info
            :llm "ACP permission ~A: name=~A title=~A"
            (if approved-p "approved" "denied")
            (or (and (hash-table-p tc) (gethash "name" tc)) "?")
            (or (and (hash-table-p tc) (gethash "title" tc)) "?")))
         (let ((res (make-hash-table :test #'equal))
               (outcome (make-hash-table :test #'equal)))
           (if chosen-id
               (setf (gethash "outcome" outcome) "selected"
                     (gethash "optionId" outcome) chosen-id)
               (setf (gethash "outcome" outcome) "cancelled"))
           (setf (gethash "outcome" res) outcome)
           (acp-write-line conn (enchiridion.mcp:make-jsonrpc-result id res)))))
      (t
       (acp-write-line
        conn (enchiridion.mcp:make-jsonrpc-error
              id -32601 (format nil "Unsupported client method: ~A" method)))))))

(defun acp-apply-update (run update)
  "Fold one ACP session/update notification payload into RUN."
  (when (and run (hash-table-p update))
    (let ((kind (gethash "sessionUpdate" update)))
      (when (stringp kind)
        (cond
          ((string= kind "agent_message_chunk")
           (let* ((content (gethash "content" update))
                  (text (and (hash-table-p content) (gethash "text" content))))
             (when (stringp text)
               (bordeaux-threads:with-lock-held ((acp-prompt-run-lock run))
                 (write-string text (acp-prompt-run-text-stream run))))))
          ((string= kind "agent_thought_chunk")
           (let* ((content (gethash "content" update))
                  (text (and (hash-table-p content) (gethash "text" content))))
             (when (stringp text)
               (bordeaux-threads:with-lock-held ((acp-prompt-run-lock run))
                 (write-string text (acp-prompt-run-reasoning-stream run))))))
          ((string= kind "usage_update")
           (let ((used (gethash "used" update)))
             (when (and (integerp used) (>= used 0))
               (bordeaux-threads:with-lock-held ((acp-prompt-run-lock run))
                 (setf (acp-prompt-run-input-tokens run) used))))))))))

(defun acp-dispatch-incoming-message (conn msg)
  "Dispatch one parsed JSON-RPC message MSG from CONN's reader thread."
  (case (enchiridion.mcp:jsonrpc-message-kind msg)
    (:request (acp-handle-incoming-request conn msg))
    (:notification
     (let ((method (gethash "method" msg)))
       (when (and (stringp method) (string= method "session/update"))
         (let* ((p (gethash "params" msg))
                (sid (and (hash-table-p p) (gethash "sessionId" p)))
                (u (and (hash-table-p p) (gethash "update" p)))
                (run (acp-connection-active-run conn))
                (run-sid (and run (acp-prompt-run-session-id run))))
           (when (and run (or (null sid)
                              (and (stringp sid) (stringp run-sid)
                                   (string= sid run-sid))))
             (acp-apply-update run u))))))
    ((:response :error)
     (let* ((id (gethash "id" msg))
            (is-err (eq (enchiridion.mcp:jsonrpc-message-kind msg) :error))
            (err (and is-err (gethash "error" msg)))
            (emsg (when is-err
                    (let* ((m (or (and (hash-table-p err) (gethash "message" err))
                                  "ACP JSON-RPC error"))
                           (d (and (hash-table-p err) (gethash "data" err))))
                      (if (stringp d) (format nil "~A (~A)" m d) m))))
            (ecode (and is-err (hash-table-p err) (gethash "code" err)))
            (res (and (not is-err) (gethash "result" msg)))
            (run (acp-connection-active-run conn)))
       (cond
         ((and run (equal id (acp-prompt-run-rpc-id run)))
          (bordeaux-threads:with-lock-held ((acp-prompt-run-lock run))
            (if is-err
                (setf (acp-prompt-run-error-message run) emsg
                      (acp-prompt-run-error-code run) (and (integerp ecode) ecode))
                (progn
                  (setf (acp-prompt-run-stop-reason run)
                        (or (and (hash-table-p res) (gethash "stopReason" res))
                            "end_turn"))
                  (let ((usage (and (hash-table-p res) (gethash "usage" res))))
                    (when (hash-table-p usage)
                      (let ((in-tok (gethash "inputTokens" usage))
                            (out-tok (gethash "outputTokens" usage)))
                        (when (and (integerp in-tok) (>= in-tok 0))
                          (setf (acp-prompt-run-input-tokens run) in-tok))
                        (when (and (integerp out-tok) (>= out-tok 0))
                          (setf (acp-prompt-run-output-tokens run) out-tok)))))))
            (setf (acp-prompt-run-done-p run) t)
            (bordeaux-threads:condition-notify (acp-prompt-run-cv run))))
         (t
          (bordeaux-threads:with-lock-held ((acp-connection-rpc-lock conn))
            (let ((waiter (gethash id (acp-connection-pending-rpcs conn))))
              (when waiter
                (remhash id (acp-connection-pending-rpcs conn))
                (if is-err
                    (setf (acp-rpc-waiter-error-message waiter) emsg
                          (acp-rpc-waiter-error-code waiter)
                          (and (integerp ecode) ecode))
                    (setf (acp-rpc-waiter-result waiter) res))
                (setf (acp-rpc-waiter-done-p waiter) t)
                (bordeaux-threads:condition-notify
                 (acp-rpc-waiter-cv waiter)))))))))))

(defun acp-start-reader-thread (conn proc)
  "Start the single dedicated stdout reader thread for PROC on CONN."
  (let ((out (uiop:process-info-output proc)))
    (setf (acp-connection-reader-thread conn)
          (bordeaux-threads:make-thread
           (lambda ()
             (handler-case
                 (loop for line = (read-line out nil nil)
                       while line
                       for msg = (enchiridion.mcp:parse-jsonrpc-message line)
                       when msg
                         do (handler-case (acp-dispatch-incoming-message conn msg)
                              (error (c)
                                (enchiridion.log:log-warn
                                 :llm "ACP ignoring malformed incoming frame: ~A" c)))
                       finally (acp-fail-all-waiters conn "Antigravity ACP server closed stdout."))
               (error (c)
                 (acp-fail-all-waiters conn (princ-to-string c)))))
           :name "enchiridion-acp-reader"))))

(defun acp-rpc-sync (conn method params &key (timeout 30))
  "Send one JSON-RPC request to CONN and wait up to TIMEOUT seconds for its response."
  (let* ((id (acp-next-id conn))
         (waiter (make-acp-rpc-waiter))
         (deadline (+ (get-internal-real-time)
                      (round (* (max 1 timeout) internal-time-units-per-second)))))
    (bordeaux-threads:with-lock-held ((acp-connection-rpc-lock conn))
      (setf (gethash id (acp-connection-pending-rpcs conn)) waiter))
    (handler-case
        (acp-write-line conn (enchiridion.mcp:make-jsonrpc-request id method params))
      (error (c)
        (bordeaux-threads:with-lock-held ((acp-connection-rpc-lock conn))
          (remhash id (acp-connection-pending-rpcs conn)))
        (acp-reset-process-unlocked conn)
        (error c)))
    (bordeaux-threads:with-lock-held ((acp-connection-rpc-lock conn))
      (loop until (or (acp-rpc-waiter-done-p waiter)
                      (>= (get-internal-real-time) deadline))
            do (bordeaux-threads:condition-wait (acp-rpc-waiter-cv waiter)
                                                (acp-connection-rpc-lock conn)
                                                :timeout 0.2))
      (remhash id (acp-connection-pending-rpcs conn)))
    (unless (acp-rpc-waiter-done-p waiter)
      (acp-reset-process-unlocked conn)
      (error 'enchiridion.errors:http-deadline-exceeded
             :detail (format nil "ACP ~A timed out after ~Ds" method timeout)))
    (when (acp-rpc-waiter-error-message waiter)
      (let ((emsg (acp-rpc-waiter-error-message waiter))
            (ecode (acp-rpc-waiter-error-code waiter)))
        (cond
          ((acp-quota-error-p emsg)
           (error 'enchiridion.errors:rate-limit-error
                  :status 429 :quota-exhausted-p t :detail emsg))
          ((or (eql ecode -32000) (search "authentication required" (string-downcase emsg)))
           (error 'enchiridion.errors:configuration-error
                  :key :antigravity-auth :detail emsg))
          (t
           (error 'enchiridion.errors:backend-error
                  :backend "antigravity-acp" :detail emsg)))))
    (acp-rpc-waiter-result waiter)))

(defun ensure-no-proxy-loopback ()
  "Ensure NO_PROXY includes 127.0.0.1 and localhost without duplicating entries."
  (let ((cur (or (enchiridion.compat:environment-value "NO_PROXY") "")))
    (unless (and (search "127.0.0.1" cur) (search "localhost" cur))
      (enchiridion.compat:set-environment-variable
       "NO_PROXY"
       (if (plusp (length cur))
           (format nil "~A,127.0.0.1,localhost" cur)
           "127.0.0.1,localhost")))))

(defun acp-ensure-process (conn)
  "Start `agy acp --stdio` and perform ACP initialize if not already running."
  (unless (and (acp-connection-process conn)
               (uiop:process-alive-p (acp-connection-process conn))
               (acp-connection-reader-thread conn)
               (bordeaux-threads:thread-alive-p (acp-connection-reader-thread conn)))
    (acp-reset-process-unlocked conn)
    (ensure-no-proxy-loopback)
    (let ((proc (uiop:launch-program (cons (acp-connection-command conn) (acp-connection-args conn))
                                     :input :stream
                                     :output :stream
                                     :error-output nil)))
      (setf (acp-connection-process conn) proc)
      (acp-start-reader-thread conn proc)))
  (unless (acp-connection-initialized-p conn)
    (let* ((params (make-hash-table :test #'equal))
           (caps (make-hash-table :test #'equal))
           (info (make-hash-table :test #'equal))
           (res nil))
      (setf (gethash "name" info) "enchiridion"
            (gethash "version" info) "0.1.0"
            (gethash "protocolVersion" params) 1
            (gethash "clientCapabilities" params) caps
            (gethash "clientInfo" params) info)
      (setf res (acp-rpc-sync conn "initialize" params :timeout 20))
      (let* ((agent-caps (and (hash-table-p res) (gethash "agentCapabilities" res)))
             (prompt-caps (and (hash-table-p agent-caps) (gethash "promptCapabilities" agent-caps)))
             (mcp-caps (and (hash-table-p agent-caps) (gethash "mcpCapabilities" agent-caps)))
             (meta (and (hash-table-p agent-caps) (gethash "_meta" agent-caps)))
             (agy (and (hash-table-p meta) (gethash "antigravity" meta)))
             (sp (and (hash-table-p agy) (gethash "systemPrompt" agy)))
             (methods (and (hash-table-p res) (gethash "authMethods" res))))
        (setf (acp-connection-supports-system-prompt-meta-p conn)
              (not (null (and (hash-table-p sp) (gethash "append" sp))))
              (acp-connection-supports-image-p conn)
              (not (null (and (hash-table-p prompt-caps) (gethash "image" prompt-caps))))
              (acp-connection-supports-audio-p conn)
              (not (null (and (hash-table-p prompt-caps) (gethash "audio" prompt-caps))))
              (acp-connection-supports-http-mcp-p conn)
              (if (hash-table-p mcp-caps) (not (null (gethash "http" mcp-caps))) t)
              (acp-connection-auth-methods conn)
              (if (vectorp methods)
                  (loop for m across methods
                        when (and (hash-table-p m) (stringp (gethash "id" m)))
                          collect (gethash "id" m))
                  '())))
      (setf (acp-connection-initialized-p conn) t))))

;;;; Tool inspection, message fingerprinting, and prompt encoding.

(defun acp-tool-name (tool)
  "Extract the tool name string from a real registry hash-table or plist TOOL."
  (cond
    ((hash-table-p tool)
     (let ((fn (gethash "function" tool)))
       (if (hash-table-p fn)
           (or (gethash "name" fn) "")
           (or (gethash "name" tool) ""))))
    ((listp tool)
     (let ((fn (or (getf tool :function) tool)))
       (or (getf fn :name) "")))
    (t "")))

(defun extract-system-prompt (messages)
  "Concatenate all system messages in MESSAGES."
  (let ((parts (loop for m in messages
                     when (string= (message-role m) "system")
                       collect (message-content m))))
    (format nil "~{~A~^~%~%~}" parts)))

(defun tools-signature (tools)
  "Return a deterministic string key representing the visible TOOLS list."
  (format nil "~{~A~^,~}" (mapcar #'acp-tool-name tools)))

(defun message-fingerprint (msg)
  "Return a compact comparable fingerprint for non-system MSG."
  (list (message-role msg)
        (message-content msg)
        (message-tool-call-id msg)
        (length (message-tool-calls msg))
        (length (message-parts msg))))

(defun strict-prefix-extension-p (prior current)
  "Return T when CURRENT starts with every element of PRIOR and is strictly longer."
  (and prior
       (> (length current) (length prior))
       (loop for a in prior
             for b in current
             always (equal a b))))

(defun format-history-for-acp (messages include-system-p)
  "Render conversation MESSAGES into a prompt text block for ACP."
  (with-output-to-string (out)
    (when include-system-p
      (let ((sys (extract-system-prompt messages)))
        (when (plusp (length sys))
          (format out "System instructions:~%~A~%~%" sys))))
    (dolist (m messages)
      (let ((role (message-role m)))
        (unless (string= role "system")
          (cond
            ((string= role "user")
             (format out "User: ~A~%" (message-content m))
             (dolist (part (message-parts m))
               (when (eq (enchiridion.media:part-kind part) :text)
                 (format out "~A~%" (text-part-content part)))))
            ((string= role "assistant")
             (when (plusp (length (message-content m)))
               (format out "Assistant: ~A~%" (message-content m)))
             (dolist (tc (message-tool-calls m))
               (format out "Assistant called tool ~A(~A)~%"
                       (tool-call-name tc) (tool-call-arguments tc))))
            ((string= role "tool")
             (format out "Tool result (~A): ~A~%"
                     (message-tool-call-id m) (message-content m)))))))))

(defun build-acp-prompt-blocks (conn messages include-system-p)
  "Build the ACP session/prompt content block vector including supported media attachments."
  (let ((blocks '())
        (text (format-history-for-acp messages include-system-p)))
    (let ((tb (make-hash-table :test #'equal)))
      (setf (gethash "type" tb) "text"
            (gethash "text" tb) text)
      (push tb blocks))
    ;; Attach binary media parts from all trailing consecutive user messages when supported.
    (let ((trailing-users '()))
      (dolist (m (reverse messages))
        (if (string= (message-role m) "user")
            (push m trailing-users)
            (when trailing-users (return))))
      (dolist (user-msg trailing-users)
        (dolist (part (message-parts user-msg))
          (case (enchiridion.media:part-kind part)
            (:image
             (when (acp-connection-supports-image-p conn)
               (let ((ib (make-hash-table :test #'equal)))
                 (setf (gethash "type" ib) "image"
                       (gethash "mimeType" ib) (enchiridion.media:part-mime part)
                       (gethash "data" ib) (cl-base64:usb8-array-to-base64-string
                                            (enchiridion.media:part-bytes part)))
                 (push ib blocks))))
            (:audio
             (when (acp-connection-supports-audio-p conn)
               (let ((ab (make-hash-table :test #'equal)))
                 (setf (gethash "type" ab) "audio"
                       (gethash "mimeType" ab) (enchiridion.media:part-mime part)
                       (gethash "data" ab) (cl-base64:usb8-array-to-base64-string
                                            (enchiridion.media:part-bytes part)))
                 (push ab blocks))))))))
    (coerce (nreverse blocks) 'vector)))

;;;; Session creation (lazy authenticate on -32000) & model/effort selection.

(defun acp-create-session-rpc (conn params)
  "Call session/new, authenticating with oauth-personal once if the server requires it."
  (handler-case (acp-rpc-sync conn "session/new" params :timeout 30)
    (enchiridion.errors:configuration-error (err)
      (if (and (eq (enchiridion.errors::configuration-key err) :antigravity-auth)
               (member "oauth-personal" (acp-connection-auth-methods conn) :test #'string=))
          (let ((auth-params (make-hash-table :test #'equal)))
            (setf (gethash "methodId" auth-params) "oauth-personal")
            (acp-rpc-sync conn "authenticate" auth-params :timeout 20)
            (acp-rpc-sync conn "session/new" params :timeout 30))
          (error err)))))

(defun acp-ensure-session (conn system-prompt tools model effort &key force-new-p)
  "Ensure CONN has a valid ACP session matching SYSTEM-PROMPT, TOOLS, MODEL, and EFFORT."
  (let* ((tkey (tools-signature tools))
         (need-new-p (or force-new-p
                         (null (acp-connection-session-id conn))
                         (not (string= system-prompt (acp-connection-session-system-prompt conn)))
                         (not (string= tkey (acp-connection-session-tools-key conn))))))
    (when need-new-p
      (when (acp-connection-mcp-bridge conn)
        (enchiridion.mcp:stop-mcp-server (acp-connection-mcp-bridge conn))
        (setf (acp-connection-mcp-bridge conn) nil))
      (clrhash (acp-connection-session-allowed-tools conn))
      (when (and tools (acp-connection-supports-http-mcp-p conn))
        (setf (acp-connection-mcp-bridge conn)
              (enchiridion.mcp:start-mcp-server
               :name "enchiridion-bridge"
               :mode :suspended
               :tool-prefix "enchiridion_"
               :tools tools))
        (dolist (tool tools)
          (let ((tname (acp-tool-name tool)))
            (when (plusp (length tname))
              (let ((prefixed (concatenate 'string "enchiridion_" tname)))
                (setf (gethash prefixed (acp-connection-session-allowed-tools conn)) t
                      (gethash (concatenate 'string "mcp_enchiridion-bridge_" prefixed)
                               (acp-connection-session-allowed-tools conn))
                      t))))))
      (let ((params (make-hash-table :test #'equal))
            (mcp-list '())
            (eager-names '())
            (meta (make-hash-table :test #'equal))
            (agy-meta (make-hash-table :test #'equal)))
        (when (acp-connection-mcp-bridge conn)
          (push (enchiridion.mcp:mcp-server-spec->acp-entry (acp-connection-mcp-bridge conn))
                mcp-list)
          (push "enchiridion-bridge" eager-names))
        (dolist (srv (acp-connection-mcp-servers conn))
          (push (enchiridion.mcp:mcp-server-spec->acp-entry srv) mcp-list)
          (let ((sname (and (listp srv) (getf srv :name))))
            (when (and (stringp sname) (plusp (length sname)))
              (pushnew sname eager-names :test #'string=))))
        (setf (gethash "enabledTools" agy-meta) #()
              (gethash "eagerMcpServers" agy-meta) (coerce (nreverse eager-names) 'vector))
        (let ((effective-system
                (if (acp-connection-mcp-bridge conn)
                    (if (plusp (length system-prompt))
                        (format nil "~A~%~%Host note: built-in ACP tools (such as run_command) are blocked by the host sandbox; use the enchiridion_* MCP tools instead."
                                system-prompt)
                        "Host note: built-in ACP tools (such as run_command) are blocked by the host sandbox; use the enchiridion_* MCP tools instead.")
                    system-prompt)))
          (when (and (plusp (length effective-system))
                     (acp-connection-supports-system-prompt-meta-p conn))
            (let ((sp (make-hash-table :test #'equal)))
              (setf (gethash "append" sp) effective-system
                    (gethash "systemPrompt" agy-meta) sp))))
        (setf (gethash "antigravity" meta) agy-meta
              (gethash "cwd" params) (or (acp-connection-cwd conn)
                                         (namestring (uiop:ensure-directory-pathname
                                                      (enchiridion.compat:temp-directory))))
              (gethash "mcpServers" params) (coerce (nreverse mcp-list) 'vector)
              (gethash "_meta" params) meta)
        (let* ((res (acp-create-session-rpc conn params))
               (sid (and (hash-table-p res) (gethash "sessionId" res))))
          (unless (and (stringp sid) (plusp (length sid)))
            (error 'enchiridion.errors:backend-error
                   :backend "antigravity-acp"
                   :detail "ACP session/new returned no sessionId."))
          (setf (acp-connection-session-id conn) sid
                (acp-connection-session-system-prompt conn) system-prompt
                (acp-connection-session-tools-key conn) tkey
                (acp-connection-session-model conn) nil
                (acp-connection-session-effort conn) nil
                (acp-connection-sent-messages conn) '()))))
    ;; Apply model selection when changed.
    (when (and (stringp model) (plusp (length model))
               (not (equal model (acp-connection-session-model conn))))
      (let ((params (make-hash-table :test #'equal)))
        (setf (gethash "sessionId" params) (acp-connection-session-id conn)
              (gethash "configId" params) "model"
              (gethash "value" params) model)
        (handler-case (acp-rpc-sync conn "session/set_config_option" params :timeout 15)
          (enchiridion.errors:backend-error ()
            (let ((fallback (make-hash-table :test #'equal)))
              (setf (gethash "sessionId" fallback) (acp-connection-session-id conn)
                    (gethash "modelId" fallback) model)
              (acp-rpc-sync conn "session/set_model" fallback :timeout 15))))
        (setf (acp-connection-session-model conn) model)))
    ;; Apply thought_level when effort is requested (valid wire values: low|medium|high|xhigh).
    (when (and (stringp effort) (plusp (length effort))
               (not (equal effort (acp-connection-session-effort conn))))
      (let ((params (make-hash-table :test #'equal))
            (wire-val (if (string-equal effort "extra_high") "xhigh" (string-downcase effort))))
        (setf (gethash "sessionId" params) (acp-connection-session-id conn)
              (gethash "configId" params) "thought_level"
              (gethash "value" params) wire-val)
        (handler-case
            (progn
              (acp-rpc-sync conn "session/set_config_option" params :timeout 15)
              (setf (acp-connection-session-effort conn) effort))
          (error (c)
            (enchiridion.log:log-warn :llm "ACP thought_level ~A rejected: ~A" wire-val c)))))))

(defun acp-start-prompt (conn prompt-blocks)
  "Send session/prompt on CONN and return the live ACP-PROMPT-RUN tracked by the dedicated reader."
  (let* ((id (acp-next-id conn))
         (sid (acp-connection-session-id conn))
         (run (make-acp-prompt-run :rpc-id id :session-id sid))
         (params (make-hash-table :test #'equal)))
    (setf (gethash "sessionId" params) sid
          (gethash "prompt" params) prompt-blocks
          (acp-connection-active-run conn) run)
    (acp-write-line conn (enchiridion.mcp:make-jsonrpc-request id "session/prompt" params))
    run))

(defun acp-wait-for-yield-or-done (conn run chosen-model)
  "Wait until RUN finishes OR the suspended MCP bridge receives tool call(s), returning a COMPLETION."
  (let* ((bridge (acp-connection-mcp-bridge conn))
         (limit (or *http-deadline-limit-seconds* (acp-connection-timeout conn)))
         (deadline (+ (get-internal-real-time)
                      (round (* (max 0 limit) internal-time-units-per-second)))))
    (loop
      ;; 1. Check for suspended MCP tool calls to yield back to kernel.lsp.
      (when bridge
        (let ((pending (enchiridion.mcp:take-pending-tool-calls bridge)))
          (when pending
            (let ((text "")
                  (reasoning ""))
              (bordeaux-threads:with-lock-held ((acp-prompt-run-lock run))
                (setf text (get-output-stream-string (acp-prompt-run-text-stream run))
                      reasoning (get-output-stream-string (acp-prompt-run-reasoning-stream run))))
              (return-from acp-wait-for-yield-or-done
                (%make-completion
                 :text text
                 :reasoning-text reasoning
                 :tool-calls (mapcar (lambda (c)
                                       (make-tool-call
                                        :id (enchiridion.mcp:parked-tool-call-id c)
                                        :name (enchiridion.mcp:parked-tool-call-name c)
                                        :arguments (enchiridion.mcp:parked-tool-call-arguments c)))
                                     pending)
                 :model chosen-model
                 :stop-reason "tool_calls"))))))
      ;; 2. Check if session/prompt finished, failed, or timed out (release run lock before I/O or reset).
      (let ((done-p nil)
            (timed-out-p nil)
            (emsg nil)
            (text "")
            (reasoning "")
            (stop "end_turn")
            (in-tok 0)
            (out-tok 0))
        (bordeaux-threads:with-lock-held ((acp-prompt-run-lock run))
          (cond
            ((acp-prompt-run-done-p run)
             (setf done-p t
                   emsg (acp-prompt-run-error-message run)
                   text (get-output-stream-string (acp-prompt-run-text-stream run))
                   reasoning (get-output-stream-string (acp-prompt-run-reasoning-stream run))
                   stop (acp-prompt-run-stop-reason run)
                   in-tok (acp-prompt-run-input-tokens run)
                   out-tok (acp-prompt-run-output-tokens run)))
            ((>= (get-internal-real-time) deadline)
             (setf (acp-prompt-run-cancelled-p run) t
                   timed-out-p t))
            (t
             (bordeaux-threads:condition-wait (acp-prompt-run-cv run)
                                              (acp-prompt-run-lock run)
                                              :timeout 0.05))))
        (when done-p
          (bordeaux-threads:with-lock-held ((acp-connection-lock conn))
            (when (eq (acp-connection-active-run conn) run)
              (setf (acp-connection-active-run conn) nil)))
          (when bridge (enchiridion.mcp:abort-all-parked-calls bridge))
          (when emsg
            (bordeaux-threads:with-lock-held ((acp-connection-lock conn))
              (setf (acp-connection-session-id conn) nil
                    (acp-connection-sent-messages conn) '()))
            (if (acp-quota-error-p emsg)
                (error 'enchiridion.errors:rate-limit-error
                       :status 429 :quota-exhausted-p t :detail emsg)
                (error 'enchiridion.errors:backend-error
                       :backend "antigravity-acp" :detail emsg)))
          ;; Detect quota exhaustion returned as plain warning text with end_turn.
          (when (and (plusp (length text))
                     (< (length text) 500)
                     (or (search "RESOURCE_EXHAUSTED" text)
                         (search "quota exceeded" (string-downcase text))))
            (bordeaux-threads:with-lock-held ((acp-connection-lock conn))
              (setf (acp-connection-session-id conn) nil
                    (acp-connection-sent-messages conn) '()))
            (error 'enchiridion.errors:rate-limit-error
                   :status 429 :quota-exhausted-p t :detail text))
          (if (zerop (length text))
              (enchiridion.log:log-warn
               :llm "ACP prompt returned empty text: model=~A stop=~A in=~D out=~D reasoning-chars=~D"
               chosen-model stop in-tok out-tok (length reasoning))
              (enchiridion.log:log-info
               :llm "ACP prompt done: model=~A stop=~A in=~D out=~D chars=~D"
               chosen-model stop in-tok out-tok (length text)))
          (return-from acp-wait-for-yield-or-done
            (%make-completion
             :text text
             :reasoning-text reasoning
             :tool-calls '()
             :model chosen-model
             :stop-reason stop
             :input-tokens in-tok
             :output-tokens out-tok)))
        (when timed-out-p
          (when bridge (enchiridion.mcp:abort-all-parked-calls bridge))
          (let ((cancel-params (make-hash-table :test #'equal)))
            (setf (gethash "sessionId" cancel-params) (acp-connection-session-id conn))
            (ignore-errors
              (acp-write-line conn (enchiridion.mcp:make-jsonrpc-notification
                                    "session/cancel" cancel-params))))
          (bordeaux-threads:with-lock-held ((acp-connection-lock conn))
            (acp-reset-process-unlocked conn))
          (error 'enchiridion.errors:http-deadline-exceeded
                 :detail (format nil "ACP prompt timed out after ~As" limit)))))))

(defun trailing-tool-messages (messages)
  "Return trailing role=\"tool\" messages at the end of MESSAGES (in order)."
  (let ((acc '()))
    (dolist (m (reverse messages))
      (if (string= (message-role m) "tool")
          (push m acc)
          (return)))
    acc))

;;;; Protocol methods.

(defmethod backend-name ((conn acp-connection))
  (format nil "antigravity-acp (~A)" (acp-connection-command conn)))

(defmethod model-capabilities ((conn acp-connection))
  (declare (ignore conn))
  '(:tools t :streaming t :cache t :cache-breakpoints nil))

(defmethod complete ((conn acp-connection) messages &key model tools budget)
  "Run one turn (or resume a suspended MCP tool round) against `agy acp`."
  (declare (ignore budget))
  ;; Perform message preprocessing outside locks.
  (let* ((chosen-model (or model (acp-connection-model conn)))
         (trailing-tools (trailing-tool-messages messages))
         (non-system (remove "system" messages :key #'message-role :test #'string=))
         (fingerprints (mapcar #'message-fingerprint non-system))
         (sys (extract-system-prompt messages)))
    (bordeaux-threads:with-lock-held ((acp-connection-turn-lock conn))
      (let ((resume-run nil))
        (bordeaux-threads:with-lock-held ((acp-connection-lock conn))
          (let ((bridge (acp-connection-mcp-bridge conn))
                (active-run (acp-connection-active-run conn)))
            (cond
              ;; Resume path: kernel.lsp executed our yielded tool-calls and returned tool-messages.
              ((and active-run bridge trailing-tools
                    (some (lambda (tm)
                            (enchiridion.mcp:has-parked-tool-call-p
                             bridge (message-tool-call-id tm)))
                          trailing-tools))
               (dolist (tm trailing-tools)
                 (enchiridion.mcp:resolve-parked-tool-call
                  bridge (message-tool-call-id tm) (message-content tm)))
               (setf resume-run active-run))
              ;; Fresh prompt path: if an orphaned run is still active, reset process cleanly.
              (t
               (when active-run
                 (setf (acp-prompt-run-cancelled-p active-run) t)
                 (acp-reset-process-unlocked conn))
               (acp-ensure-process conn)
               (let* ((prior (acp-connection-sent-messages conn))
                      (can-delta-p (strict-prefix-extension-p prior fingerprints)))
                 (acp-ensure-session conn sys tools chosen-model *completion-reasoning-effort*
                                     :force-new-p (and (not (null prior)) (not can-delta-p)))
                 (let* ((fresh-session-p (null (acp-connection-sent-messages conn)))
                        (to-send (if fresh-session-p
                                     messages
                                     (nthcdr (length prior) non-system)))
                        (blocks (build-acp-prompt-blocks
                                 conn to-send
                                 (and fresh-session-p
                                      (not (acp-connection-supports-system-prompt-meta-p conn))))))
                   (setf resume-run (acp-start-prompt conn blocks))))))))
        ;; Wait outside ACP-CONNECTION-LOCK so ACP-CLOSE can interrupt promptly.
        ;; If a blocked permission caused an empty reply, inform the model and retry once.
        (let ((res (acp-wait-for-yield-or-done conn resume-run chosen-model))
              (active-run resume-run))
          (loop for attempt from 0 below 2
                while (and (null (completion-tool-calls res))
                           (zerop (length (string-trim '(#\Space #\Tab #\Newline #\Return)
                                                       (or (completion-text res) "")))))
                do (let ((denied (bordeaux-threads:with-lock-held ((acp-prompt-run-lock active-run))
                                   (reverse (acp-prompt-run-denied-permissions active-run)))))
                     (unless denied (return))
                     (enchiridion.log:log-info
                      :llm "ACP prompt empty after denied tool(s) (~{~A~^, ~}); sending feedback to model (attempt ~D)"
                      denied (1+ attempt))
                     (let* ((feedback
                              (format nil "The host blocked your tool permission request (~{~A~^, ~}). Built-in ACP tools are unavailable here; use the enchiridion_* MCP tools instead (for example enchiridion_shell, enchiridion_read-file, enchiridion_search, enchiridion_memory) or answer the user directly."
                                      denied))
                            (tb (make-hash-table :test #'equal)))
                       (setf (gethash "type" tb) "text"
                             (gethash "text" tb) feedback)
                       (let ((next-run
                               (bordeaux-threads:with-lock-held ((acp-connection-lock conn))
                                 (when (and (acp-connection-session-id conn)
                                            (null (acp-connection-active-run conn)))
                                   (acp-start-prompt conn (vector tb))))))
                         (unless next-run (return))
                         (setf active-run next-run)
                         (let* ((next-res (acp-wait-for-yield-or-done conn active-run chosen-model))
                                (merged (copy-completion next-res)))
                           (setf (completion-input-tokens merged)
                                 (+ (completion-input-tokens res)
                                    (completion-input-tokens next-res))
                                 (completion-output-tokens merged)
                                 (+ (completion-output-tokens res)
                                    (completion-output-tokens next-res))
                                 res merged))))))
          (when (null (completion-tool-calls res))
            (bordeaux-threads:with-lock-held ((acp-connection-lock conn))
              (setf (acp-connection-sent-messages conn) fingerprints)))
          res)))))

;;;; Model listing, handler registration, OAuth CLI registration, and proactive quota hook.

(defun antigravity-acp-list-models (provider)
  "Query available models from `agy acp` via a temporary session/new."
  (let* ((cmd (or (provider-option provider :command) "agy"))
         (args (or (provider-option provider :args) '("acp" "--stdio" "--disable-telemetry")))
         (conn (acp-backend :command cmd :args args :timeout (or (provider-option provider :timeout) 30))))
    (unwind-protect
         (progn
           (acp-ensure-process conn)
           (let* ((params (make-hash-table :test #'equal))
                  (res nil))
             (setf (gethash "cwd" params)
                   (namestring (uiop:ensure-directory-pathname (enchiridion.compat:temp-directory)))
                   (gethash "mcpServers" params) #())
             (setf res (acp-create-session-rpc conn params))
             (let ((models '())
                   (opts (and (hash-table-p res) (gethash "configOptions" res))))
               (when (vectorp opts)
                 (loop for opt across opts
                       when (and (hash-table-p opt) (string= (or (gethash "id" opt) "") "model"))
                         do (let ((choices (gethash "options" opt)))
                              (when (vectorp choices)
                                (loop for c across choices
                                      when (hash-table-p c)
                                        do (let* ((val (gethash "value" c))
                                                  (name (or (gethash "name" c) val)))
                                             (when (stringp val)
                                               (push (%make-model-info
                                                      :id val :name name
                                                      :tool-call-p t :reasoning-p t
                                                      :source :provider)
                                                     models))))))))
               (nreverse models))))
      (acp-close conn))))

(defun antigravity-acp-build (provider)
  "Return the Antigravity ACP backend PROVIDER describes."
  (acp-backend
   :command (or (provider-option provider :command) "agy")
   :args (or (provider-option provider :args) '("acp" "--stdio" "--disable-telemetry"))
   :model (or (provider-model provider) (provider-default-model provider) "gemini-4-neon")
   :provider-id (provider-id provider)
   :cwd (provider-option provider :cwd)
   :timeout (provider-option provider :timeout 120)
   :mcp-servers (provider-option provider :mcp-servers)
   :auto-approve-permissions-p (provider-option provider :auto-approve-permissions)
   :allowed-permissions (provider-option provider :allowed-permissions)))

(register-api-handler
 :antigravity-acp
 :schema :acp
 :build #'antigravity-acp-build
 :list-models #'antigravity-acp-list-models
 :documentation "Google Antigravity ACP v1 stdio backend (`agy acp`) with suspended MCP tool bridge.")

(register-oauth-provider
 :antigravity
 :name "Google Antigravity (agy CLI)"
 :flow :external-cli
 :login-hook (lambda ()
               (uiop:run-program '("agy" "acp" "--login")
                                 :input :interactive :output :interactive :error-output :interactive))
 :status-hook (lambda ()
                (not (null (ignore-errors (funcall *agy-usage-runner* "agy")))))
 :documentation "Delegates Google AI Pro/Ultra subscription sign-in to `agy acp --login`.")

(router-register-proactive-check :antigravity #'antigravity-proactive-quota-check)
