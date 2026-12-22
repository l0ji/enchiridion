;;;; acp.lsp --- Google Antigravity ACP (Agent Client Protocol v1) backend.
;;;;
;;;; Runs `agy acp --stdio` as a stateful JSON-RPC 2.0 subprocess and bridges
;;;; enchiridion's tools via a suspended loopback Streamable HTTP MCP server
;;;; (src/enchiridion/mcp/server.lsp) so kernel.lsp retains full round-by-round
;;;; control (broker sandboxing, budget caps, steering, mid-turn failover) while
;;;; preserving native Gemini tool calling and ACP session/thought state.
;;;; Registered as :ANTIGRAVITY-ACP at EOF.

(in-package #:enchiridion.llm)

;;;; RFC3339 timestamp & `agy usage --json` proactive quota check.

(defun parse-rfc3339-utc (text)
  "Parse an RFC3339 UTC timestamp string (YYYY-MM-DDTHH:MM:SS[...][Z]) into universal time, or NIL."
  (when (and (stringp text) (>= (length text) 19))
    (handler-case
        (let ((year (parse-integer text :start 0 :end 4))
              (month (parse-integer text :start 5 :end 7))
              (day (parse-integer text :start 8 :end 10))
              (hour (parse-integer text :start 11 :end 13))
              (minute (parse-integer text :start 14 :end 16))
              (second (parse-integer text :start 17 :end 19)))
          (encode-universal-time second minute hour day month year 0))
      (error () nil))))

(defun parse-agy-usage-json (json-text)
  "Parse `agy usage --json` output into a list of plists (:group :remaining :reset-at)."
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
    (multiple-value-bind (out err code)
        (uiop:run-program (list command "usage" "--json")
                          :output :string :error-output :string :ignore-error-status t)
      (declare (ignore err))
      (when (eql code 0) out)))
  "Function (COMMAND) -> JSON string or NIL for `agy usage --json`. Overridable in tests.")

(defparameter *agy-usage-cache* nil
  "Cached (FETCHED-AT . ROWS) from `agy usage --json`.")

(defparameter *agy-usage-cache-ttl* 60
  "Seconds to cache `agy usage --json` results for proactive quota checks.")

(defparameter *agy-usage-lock* (bordeaux-threads:make-lock "enchiridion-agy-usage"))

(defun model-matches-agy-group-p (model group-name)
  "Return T when MODEL name plausibly belongs to Antigravity usage GROUP-NAME."
  (let ((m (string-downcase (or model "")))
        (g (string-downcase (or group-name ""))))
    (cond
      ((zerop (length m)) t)
      ((search "flash" m) (not (null (search "flash" g))))
      ((search "pro" m) (not (null (search "pro" g))))
      ((search "gemini" m) (not (null (search "gemini" g))))
      (t t))))

(defun antigravity-proactive-quota-check (model now &key (command "agy"))
  "Return a universal-time reset deadline if `agy usage --json` reports MODEL's group exhausted."
  (let ((rows
          (bordeaux-threads:with-lock-held (*agy-usage-lock*)
            (if (and (consp *agy-usage-cache*)
                     (< (- now (car *agy-usage-cache*)) *agy-usage-cache-ttl*))
                (cdr *agy-usage-cache*)
                (let* ((json (ignore-errors (funcall *agy-usage-runner* command)))
                       (parsed (and (stringp json) (parse-agy-usage-json json))))
                  (setf *agy-usage-cache* (cons now parsed))
                  parsed)))))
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
                       (search "quota" low)
                       (search "rate limit" low)
                       (search "rate_limit" low)
                       (search "too many requests" low)
                       (search "429" low)))))))

;;;; Prompt / turn state for one active ACP session/prompt.

(defstruct (acp-prompt-run (:constructor make-acp-prompt-run))
  (rpc-id 0 :type integer)
  (text-stream (make-string-output-stream))
  (reasoning-stream (make-string-output-stream))
  (input-tokens 0 :type (integer 0 *))
  (output-tokens 0 :type (integer 0 *))
  (stop-reason "" :type string)
  (done-p nil :type boolean)
  (error-message nil :type (or null string))
  (error-code nil :type (or null integer))
  (lock (bordeaux-threads:make-lock "acp-prompt-run"))
  (cv (bordeaux-threads:make-condition-variable :name "acp-prompt-run-cv")))

;;;; ACP connection backend.

(defstruct (acp-connection (:constructor %make-acp-connection))
  (command "agy" :type string)
  (args '("acp" "--stdio" "--disable-telemetry") :type list)
  (model "gemini-3-pro" :type string)
  (provider-id :antigravity :type t)
  (cwd nil :type (or null string))
  (timeout 120 :type (integer 1 *))
  (mcp-servers '() :type list)
  (lock (bordeaux-threads:make-lock "enchiridion-acp-connection"))
  (process nil :type t)
  (next-id 0 :type (integer 0 *))
  (initialized-p nil :type boolean)
  (supports-system-prompt-meta-p nil :type boolean)
  (session-id nil :type (or null string))
  (session-system-prompt "" :type string)
  (session-tools-key "" :type string)
  (session-model nil :type (or null string))
  (session-effort nil :type (or null string))
  (seen-message-count 0 :type (integer 0 *))
  (mcp-bridge nil :type t)
  (active-run nil :type (or null acp-prompt-run)))

(defun acp-backend (&key (command "agy")
                         (args '("acp" "--stdio" "--disable-telemetry"))
                         (model "gemini-3-pro")
                         (provider-id :antigravity)
                         cwd (timeout 120) (mcp-servers '()))
  "Return a BACKEND speaking Agent Client Protocol v1 over stdio (e.g. `agy acp`)."
  (%make-acp-connection :command (or command "agy")
                        :args (or args '("acp" "--stdio" "--disable-telemetry"))
                        :model (or model "gemini-3-pro")
                        :provider-id provider-id
                        :cwd cwd
                        :timeout (max 1 (or timeout 120))
                        :mcp-servers mcp-servers))

(defun acp-next-id (conn)
  (incf (acp-connection-next-id conn)))

(defun acp-write-line (conn json-line)
  (let ((in (uiop:process-info-input (acp-connection-process conn))))
    (write-line json-line in)
    (finish-output in)))

(defun acp-close (conn)
  "Shut down CONN's MCP bridge and ACP subprocess cleanly."
  (when conn
    (when (acp-connection-mcp-bridge conn)
      (enchiridion.mcp:stop-mcp-server (acp-connection-mcp-bridge conn))
      (setf (acp-connection-mcp-bridge conn) nil))
    (when (acp-connection-process conn)
      (ignore-errors (uiop:terminate-process (acp-connection-process conn)))
      (setf (acp-connection-process conn) nil))
    (setf (acp-connection-initialized-p conn) nil
          (acp-connection-session-id conn) nil
          (acp-connection-active-run conn) nil
          (acp-connection-seen-message-count conn) 0))
  t)

(defun acp-ensure-process (conn)
  "Start `agy acp --stdio` and perform ACP initialize if not already running."
  (unless (and (acp-connection-process conn)
               (uiop:process-alive-p (acp-connection-process conn)))
    (setf (acp-connection-initialized-p conn) nil
          (acp-connection-session-id conn) nil
          (acp-connection-active-run conn) nil)
    ;; Ensure loopback bypasses proxies so agy can reach our 127.0.0.1 MCP bridge.
    (let* ((existing-no-proxy (enchiridion.compat:environment-value "NO_PROXY"))
           (no-proxy (if (and (stringp existing-no-proxy) (plusp (length existing-no-proxy)))
                         (format nil "~A,127.0.0.1,localhost" existing-no-proxy)
                         "127.0.0.1,localhost")))
      (enchiridion.compat:set-environment-variable "NO_PROXY" no-proxy)
      (setf (acp-connection-process conn)
            (uiop:launch-program (cons (acp-connection-command conn) (acp-connection-args conn))
                                 :input :stream
                                 :output :stream
                                 :error-output :stream))))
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
      (setf res (acp-rpc-sync conn "initialize" params))
      (let* ((agent-caps (and (hash-table-p res) (gethash "agentCapabilities" res)))
             (meta (and (hash-table-p agent-caps) (gethash "_meta" agent-caps)))
             (agy (and (hash-table-p meta) (gethash "antigravity" meta)))
             (sp (and (hash-table-p agy) (gethash "systemPrompt" agy))))
        (setf (acp-connection-supports-system-prompt-meta-p conn)
              (not (null (and (hash-table-p sp) (gethash "append" sp))))))
      (let ((methods (and (hash-table-p res) (gethash "authMethods" res))))
        (when (and (vectorp methods)
                   (some (lambda (m)
                           (and (hash-table-p m)
                                (string= (or (gethash "id" m) "") "oauth-personal")))
                         methods))
          (let ((auth-params (make-hash-table :test #'equal)))
            (setf (gethash "methodId" auth-params) "oauth-personal")
            (acp-rpc-sync conn "authenticate" auth-params))))
      (setf (acp-connection-initialized-p conn) t))))

(defun acp-handle-incoming-request (conn msg)
  "Handle a JSON-RPC request initiated by the ACP agent (permissions or unsupported methods)."
  (let ((id (gethash "id" msg))
        (method (gethash "method" msg))
        (params (gethash "params" msg)))
    (cond
      ((string= method "session/request_permission")
       ;; Approve only our own MCP bridge tools (or configured MCP servers); deny built-ins.
       (let* ((tool-call (and (hash-table-p params) (gethash "toolCall" params)))
              (title (or (and (hash-table-p tool-call) (gethash "title" tool-call)) ""))
              (options (and (hash-table-p params) (gethash "options" params)))
              (allow-p (or (search "enchiridion_" title)
                           (search "enchiridion-bridge" title)))
              (chosen-id nil))
         (when (vectorp options)
           (loop for opt across options
                 when (hash-table-p opt)
                   do (let ((kind (or (gethash "kind" opt) ""))
                            (oid (gethash "optionId" opt)))
                        (when (and (null chosen-id)
                                   (if allow-p
                                       (search "allow" kind)
                                       (search "reject" kind)))
                          (setf chosen-id oid)))))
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

(defun acp-rpc-sync (conn method &optional params)
  "Send one synchronous JSON-RPC request to CONN and return its result hash-table."
  (let* ((id (acp-next-id conn))
         (out (uiop:process-info-output (acp-connection-process conn))))
    (acp-write-line conn (enchiridion.mcp:make-jsonrpc-request id method params))
    (loop for line = (read-line out nil nil)
          while line
          for msg = (enchiridion.mcp:parse-jsonrpc-message line)
          when msg
            do (case (enchiridion.mcp:jsonrpc-message-kind msg)
                 (:request (acp-handle-incoming-request conn msg))
                 (:response
                  (when (equal (gethash "id" msg) id)
                    (return (gethash "result" msg))))
                 (:error
                  (when (equal (gethash "id" msg) id)
                    (let* ((err (gethash "error" msg))
                           (emsg (or (and (hash-table-p err) (gethash "message" err))
                                     "ACP JSON-RPC error")))
                      (if (acp-quota-error-p emsg)
                          (error 'enchiridion.errors:rate-limit-error
                                 :status 429 :quota-exhausted-p t :detail emsg)
                          (error 'enchiridion.errors:backend-error
                                 :backend "antigravity-acp" :detail emsg))))))
          finally (error 'enchiridion.errors:transport-error
                         :detail "Antigravity ACP server closed stdout unexpectedly."))))

;;;; Session & prompt helpers.

(defun extract-system-prompt (messages)
  "Concatenate all system messages in MESSAGES."
  (let ((parts (loop for m in messages
                     when (string= (message-role m) "system")
                       collect (message-content m))))
    (format nil "~{~A~^~%~%~}" parts)))

(defun tools-signature (tools)
  "Return a deterministic string key representing the visible TOOLS list."
  (format nil "~{~A~^,~}"
          (loop for tool in tools
                for fn = (or (getf tool :function) tool)
                collect (or (getf fn :name) ""))))

(defun format-history-for-acp (messages include-system-p)
  "Render prior conversation MESSAGES into a prompt text block for a fresh ACP session."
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
             (format out "User: ~A~%" (message-content m)))
            ((string= role "assistant")
             (when (plusp (length (message-content m)))
               (format out "Assistant: ~A~%" (message-content m)))
             (dolist (tc (message-tool-calls m))
               (format out "Assistant called tool ~A(~A)~%"
                       (tool-call-name tc) (tool-call-arguments tc))))
            ((string= role "tool")
             (format out "Tool result (~A): ~A~%"
                     (message-tool-call-id m) (message-content m)))))))))

(defun acp-ensure-session (conn system-prompt tools model effort)
  "Ensure CONN has a valid ACP session matching SYSTEM-PROMPT, TOOLS, MODEL, and EFFORT."
  (let* ((tkey (tools-signature tools))
         (need-new-p (or (null (acp-connection-session-id conn))
                         (not (string= system-prompt (acp-connection-session-system-prompt conn)))
                         (not (string= tkey (acp-connection-session-tools-key conn))))))
    (when need-new-p
      (when (acp-connection-mcp-bridge conn)
        (enchiridion.mcp:stop-mcp-server (acp-connection-mcp-bridge conn))
        (setf (acp-connection-mcp-bridge conn) nil))
      (when tools
        (setf (acp-connection-mcp-bridge conn)
              (enchiridion.mcp:start-mcp-server
               :name "enchiridion-bridge"
               :mode :suspended
               :tool-prefix "enchiridion_"
               :tools tools)))
      (let ((params (make-hash-table :test #'equal))
            (mcp-list '())
            (meta (make-hash-table :test #'equal))
            (agy-meta (make-hash-table :test #'equal)))
        (when (acp-connection-mcp-bridge conn)
          (push (enchiridion.mcp:mcp-server-spec->acp-entry (acp-connection-mcp-bridge conn))
                mcp-list))
        (dolist (srv (acp-connection-mcp-servers conn))
          (push (enchiridion.mcp:mcp-server-spec->acp-entry srv) mcp-list))
        (setf (gethash "enabledTools" agy-meta) #()
              (gethash "eagerMcpServers" agy-meta)
              (if (acp-connection-mcp-bridge conn) #("enchiridion-bridge") #()))
        (when (and (plusp (length system-prompt))
                   (acp-connection-supports-system-prompt-meta-p conn))
          (let ((sp (make-hash-table :test #'equal)))
            (setf (gethash "append" sp) system-prompt
                  (gethash "systemPrompt" agy-meta) sp)))
        (setf (gethash "antigravity" meta) agy-meta
              (gethash "cwd" params) (or (acp-connection-cwd conn)
                                         (namestring (uiop:ensure-directory-pathname
                                                      (enchiridion.compat:temp-directory))))
              (gethash "mcpServers" params) (coerce (nreverse mcp-list) 'vector)
              (gethash "_meta" params) meta)
        (let* ((res (acp-rpc-sync conn "session/new" params))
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
                (acp-connection-seen-message-count conn) 0))))
    ;; Apply model selection when changed.
    (when (and (stringp model) (plusp (length model))
               (not (equal model (acp-connection-session-model conn))))
      (let ((params (make-hash-table :test #'equal)))
        (setf (gethash "sessionId" params) (acp-connection-session-id conn)
              (gethash "configId" params) "model"
              (gethash "value" params) model)
        (handler-case (acp-rpc-sync conn "session/set_config_option" params)
          (enchiridion.errors:backend-error ()
            (let ((fallback (make-hash-table :test #'equal)))
              (setf (gethash "sessionId" fallback) (acp-connection-session-id conn)
                    (gethash "modelId" fallback) model)
              (acp-rpc-sync conn "session/set_model" fallback))))
        (setf (acp-connection-session-model conn) model)))
    ;; Apply thought_level when effort is requested.
    (when (and (stringp effort) (plusp (length effort))
               (not (equal effort (acp-connection-session-effort conn))))
      (let ((params (make-hash-table :test #'equal)))
        (setf (gethash "sessionId" params) (acp-connection-session-id conn)
              (gethash "configId" params) "thought_level"
              (gethash "value" params) (if (string-equal effort "xhigh") "extra_high" effort))
        (ignore-errors (acp-rpc-sync conn "session/set_config_option" params))
        (setf (acp-connection-session-effort conn) effort)))))

(defun acp-apply-update (run update)
  "Fold one ACP session/update notification payload into RUN."
  (when (hash-table-p update)
    (let ((kind (or (gethash "sessionUpdate" update) "")))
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
               (setf (acp-prompt-run-input-tokens run) used)))))))))

(defun acp-start-prompt-worker (conn prompt-text)
  "Send session/prompt on CONN and start a background reader thread updating ACP-PROMPT-RUN."
  (let* ((id (acp-next-id conn))
         (run (make-acp-prompt-run :rpc-id id))
         (params (make-hash-table :test #'equal))
         (block (make-hash-table :test #'equal))
         (out (uiop:process-info-output (acp-connection-process conn))))
    (setf (gethash "type" block) "text"
          (gethash "text" block) prompt-text
          (gethash "sessionId" params) (acp-connection-session-id conn)
          (gethash "prompt" params) (vector block)
          (acp-connection-active-run conn) run)
    (acp-write-line conn (enchiridion.mcp:make-jsonrpc-request id "session/prompt" params))
    (bordeaux-threads:make-thread
     (lambda ()
       (handler-case
           (loop for line = (read-line out nil nil)
                 while line
                 for msg = (enchiridion.mcp:parse-jsonrpc-message line)
                 when msg
                   do (case (enchiridion.mcp:jsonrpc-message-kind msg)
                        (:request (acp-handle-incoming-request conn msg))
                        (:notification
                         (when (string= (or (gethash "method" msg) "") "session/update")
                           (let* ((p (gethash "params" msg))
                                  (u (and (hash-table-p p) (gethash "update" p))))
                             (acp-apply-update run u))))
                        (:response
                         (when (equal (gethash "id" msg) id)
                           (let* ((res (gethash "result" msg))
                                  (sr (and (hash-table-p res) (gethash "stopReason" res))))
                             (bordeaux-threads:with-lock-held ((acp-prompt-run-lock run))
                               (setf (acp-prompt-run-stop-reason run) (or sr "end_turn")
                                     (acp-prompt-run-done-p run) t)
                               (bordeaux-threads:condition-notify (acp-prompt-run-cv run))))
                           (return)))
                        (:error
                         (when (equal (gethash "id" msg) id)
                           (let* ((err (gethash "error" msg))
                                  (emsg (or (and (hash-table-p err) (gethash "message" err))
                                            "ACP session/prompt failed"))
                                  (ecode (and (hash-table-p err) (gethash "code" err))))
                             (bordeaux-threads:with-lock-held ((acp-prompt-run-lock run))
                               (setf (acp-prompt-run-error-message run) emsg
                                     (acp-prompt-run-error-code run) (and (integerp ecode) ecode)
                                     (acp-prompt-run-done-p run) t)
                               (bordeaux-threads:condition-notify (acp-prompt-run-cv run))))
                           (return))))
                 finally
                    (bordeaux-threads:with-lock-held ((acp-prompt-run-lock run))
                      (unless (acp-prompt-run-done-p run)
                        (setf (acp-prompt-run-error-message run) "ACP stdout closed mid-prompt"
                              (acp-prompt-run-done-p run) t)
                        (bordeaux-threads:condition-notify (acp-prompt-run-cv run)))))
         (error (c)
           (bordeaux-threads:with-lock-held ((acp-prompt-run-lock run))
             (setf (acp-prompt-run-error-message run) (princ-to-string c)
                   (acp-prompt-run-done-p run) t)
             (bordeaux-threads:condition-notify (acp-prompt-run-cv run))))))
     :name "enchiridion-acp-reader")
    run))

(defun acp-wait-for-yield-or-done (conn run chosen-model)
  "Wait until RUN finishes OR the suspended MCP bridge receives tool call(s), returning a COMPLETION."
  (let* ((bridge (acp-connection-mcp-bridge conn))
         (limit (or *http-deadline-limit-seconds* (acp-connection-timeout conn)))
         (deadline (+ (get-universal-time) limit)))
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
      ;; 2. Check if session/prompt finished or failed.
      (bordeaux-threads:with-lock-held ((acp-prompt-run-lock run))
        (when (acp-prompt-run-done-p run)
          (setf (acp-connection-active-run conn) nil)
          (let ((emsg (acp-prompt-run-error-message run)))
            (when emsg
              (when bridge (enchiridion.mcp:abort-all-parked-calls bridge))
              (if (acp-quota-error-p emsg)
                  (error 'enchiridion.errors:rate-limit-error
                         :status 429 :quota-exhausted-p t :detail emsg)
                  (error 'enchiridion.errors:backend-error
                         :backend "antigravity-acp" :detail emsg)))
            (return-from acp-wait-for-yield-or-done
              (%make-completion
               :text (get-output-stream-string (acp-prompt-run-text-stream run))
               :reasoning-text (get-output-stream-string (acp-prompt-run-reasoning-stream run))
               :tool-calls '()
               :model chosen-model
               :stop-reason (acp-prompt-run-stop-reason run)
               :input-tokens (acp-prompt-run-input-tokens run)
               :output-tokens (acp-prompt-run-output-tokens run)))))
        ;; 3. Deadline check.
        (when (>= (get-universal-time) deadline)
          (when bridge (enchiridion.mcp:abort-all-parked-calls bridge))
          (setf (acp-connection-active-run conn) nil)
          (let ((cancel-params (make-hash-table :test #'equal)))
            (setf (gethash "sessionId" cancel-params) (acp-connection-session-id conn))
            (ignore-errors
              (acp-write-line conn (enchiridion.mcp:make-jsonrpc-notification
                                    "session/cancel" cancel-params))))
          (error 'enchiridion.errors:http-deadline-exceeded
                 :detail (format nil "ACP prompt timed out after ~Ds" limit)))
        (bordeaux-threads:condition-wait (acp-prompt-run-cv run)
                                         (acp-prompt-run-lock run)
                                         :timeout 0.05)))))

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
  (bordeaux-threads:with-lock-held ((acp-connection-lock conn))
    (let* ((chosen-model (or model (acp-connection-model conn)))
           (bridge (acp-connection-mcp-bridge conn))
           (active-run (acp-connection-active-run conn))
           (trailing-tools (trailing-tool-messages messages)))
      ;; Resume path: kernel.lsp executed our yielded tool-calls and returned tool-messages.
      (when (and active-run bridge trailing-tools
                 (some (lambda (tm)
                         (enchiridion.mcp:has-parked-tool-call-p
                          bridge (message-tool-call-id tm)))
                       trailing-tools))
        (dolist (tm trailing-tools)
          (enchiridion.mcp:resolve-parked-tool-call
           bridge (message-tool-call-id tm) (message-content tm)))
        (return-from complete (acp-wait-for-yield-or-done conn active-run chosen-model)))
      ;; Fresh prompt path: abort any orphaned parked calls from a cancelled/rotated turn.
      (when bridge (enchiridion.mcp:abort-all-parked-calls bridge))
      (setf (acp-connection-active-run conn) nil)
      (acp-ensure-process conn)
      (let* ((sys (extract-system-prompt messages))
             (prior-seen (acp-connection-seen-message-count conn)))
        (acp-ensure-session conn sys tools chosen-model *completion-reasoning-effort*)
        (let* ((fresh-session-p (zerop (acp-connection-seen-message-count conn)))
               (prompt-text
                 (if fresh-session-p
                     (format-history-for-acp
                      messages (not (acp-connection-supports-system-prompt-meta-p conn)))
                     (let ((unseen (nthcdr (min prior-seen (length messages)) messages)))
                       (format-history-for-acp unseen nil))))
               (run (acp-start-prompt-worker conn prompt-text)))
          (setf (acp-connection-seen-message-count conn) (length messages))
          (acp-wait-for-yield-or-done conn run chosen-model))))))

;;;; Model listing, handler registration, OAuth CLI registration, and proactive quota hook.

(defun antigravity-acp-list-models (provider)
  "Query available models from `agy acp` via a temporary session/new."
  (let* ((cmd (or (provider-option provider :command) "agy"))
         (conn (acp-backend :command cmd)))
    (unwind-protect
         (progn
           (acp-ensure-process conn)
           (let* ((params (make-hash-table :test #'equal))
                  (res nil))
             (setf (gethash "cwd" params)
                   (namestring (uiop:ensure-directory-pathname (enchiridion.compat:temp-directory)))
                   (gethash "mcpServers" params) #())
             (setf res (acp-rpc-sync conn "session/new" params))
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
   :model (or (provider-model provider) (provider-default-model provider) "gemini-3-pro")
   :provider-id (provider-id provider)
   :cwd (provider-option provider :cwd)
   :timeout (provider-option provider :timeout 120)
   :mcp-servers (provider-option provider :mcp-servers)))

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
