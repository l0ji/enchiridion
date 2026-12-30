;;;; client.lsp --- Generic MCP client (stdio and Streamable HTTP) + ACP server formatting.

(in-package #:enchiridion.mcp)

(defparameter *mcp-stdio-timeout-seconds* 120
  "Default per-request read deadline in seconds for stdio MCP RPC calls.")

(defstruct (mcp-client (:constructor %make-mcp-client))
  (name "" :type string)
  (transport :http :type keyword)     ; :HTTP or :STDIO
  (url nil :type (or null string))
  (headers '() :type list)
  (token-command nil :type list)
  (cached-token nil :type (or null string))
  (command nil :type (or null string))
  (args '() :type list)
  (env '() :type list)
  (timeout nil :type (or null real))
  (process nil :type t)
  (session-id nil :type (or null string))
  (next-id 0 :type (integer 0 *))
  (lock (bordeaux-threads:make-lock "enchiridion-mcp-client")))

(defun make-mcp-client (&key name (transport :http) url headers token-command command args env timeout)
  "Construct an MCP-CLIENT for either :HTTP (Streamable HTTP) or :STDIO."
  (%make-mcp-client :name (or name "mcp")
                    :transport transport
                    :url url
                    :headers headers
                    :token-command token-command
                    :command command
                    :args args
                    :env env
                    :timeout timeout))

(defun mcp-client-fetch-token (client)
  "Execute CLIENT's :TOKEN-COMMAND argv list (no shell) and cache the trimmed token."
  (let ((cmd (mcp-client-token-command client)))
    (unless (and (consp cmd) (every #'stringp cmd))
      (error 'enchiridion.errors:backend-error
             :backend (mcp-client-name client)
             :detail "MCP token-command must be a non-empty list of strings."))
    (multiple-value-bind (output err-output code)
        (uiop:run-program cmd
                          :output :string
                          :error-output :string
                          :ignore-error-status t)
      (declare (ignore err-output))
      (unless (eql code 0)
        (error 'enchiridion.errors:backend-error
               :backend (mcp-client-name client)
               :detail (format nil "MCP token-command exited with status ~D." code)))
      (let ((token (string-trim '(#\Space #\Tab #\Newline #\Return) (or output ""))))
        (when (zerop (length token))
          (error 'enchiridion.errors:backend-error
                 :backend (mcp-client-name client)
                 :detail "MCP token-command produced an empty token."))
        (setf (mcp-client-cached-token client) token)
        token))))

(defun mcp-client-auth-headers (client &key refresh-p)
  "Return dynamic Authorization header alist when CLIENT has :TOKEN-COMMAND."
  (when (mcp-client-token-command client)
    (let ((token (if (or refresh-p (null (mcp-client-cached-token client)))
                     (mcp-client-fetch-token client)
                     (mcp-client-cached-token client))))
      (list (cons "Authorization" (format nil "Bearer ~A" token))))))

(defun next-mcp-rpc-id (client)
  (incf (mcp-client-next-id client)))

(defun mcp-header-lookup (headers name)
  "Look up HTTP header NAME case-insensitively in hash-table or alist HEADERS."
  (cond
    ((hash-table-p headers)
     (or (gethash name headers)
         (gethash (string-downcase name) headers)
         (loop for key being the hash-keys of headers using (hash-value val)
               when (string-equal (string key) name)
                 return val)))
    ((listp headers)
     (cdr (assoc name headers :test #'string-equal)))
    (t nil)))

(defun mcp-body-string (body)
  "Convert an HTTP response BODY (string or octet vector) to a string."
  (typecase body
    (string body)
    ((vector (unsigned-byte 8)) (enchiridion.compat:decode-utf8 body))
    (null "")
    (t (princ-to-string body))))

(defun mcp-sse-content-type-p (content-type)
  "Return T when CONTENT-TYPE names text/event-stream."
  (and (stringp content-type)
       (not (null (search "text/event-stream" (string-downcase content-type))))))

(defun parse-mcp-sse-response (text expected-id)
  "Extract the JSON-RPC response message matching EXPECTED-ID from an SSE TEXT payload."
  (let ((data-lines '())
        (matched nil)
        (fallback nil))
    (flet ((flush ()
             (when data-lines
               (let ((payload (format nil "~{~A~^~%~}" (nreverse data-lines))))
                 (setf data-lines '())
                 (unless (or (zerop (length payload)) (string= payload "[DONE]"))
                   (let ((msg (parse-jsonrpc-message payload)))
                     (when (and msg (member (jsonrpc-message-kind msg) '(:response :error)))
                       (if (equal (gethash "id" msg) expected-id)
                           (setf matched msg)
                           (setf fallback msg)))))))))
      (with-input-from-string (in text)
        (loop for raw-line = (read-line in nil nil)
              while raw-line
              for line = (string-right-trim '(#\Return) raw-line)
              do (cond
                   ((zerop (length line)) (flush))
                   ((char= (char line 0) #\:) nil)
                   ((uiop:string-prefix-p "data:" line)
                    (let ((rest (subseq line 5)))
                      (push (if (and (plusp (length rest)) (char= (char rest 0) #\Space))
                                (subseq rest 1)
                                rest)
                            data-lines))))))
      (flush)
      (or matched fallback))))

(defun mcp-http-status-error (client status body)
  "Signal BACKEND-ERROR for a non-2xx MCP HTTP STATUS with a bounded BODY snippet."
  (let ((text (mcp-body-string body)))
    (error 'enchiridion.errors:backend-error
           :backend (mcp-client-name client)
           :detail (format nil "MCP HTTP server returned HTTP ~A~@[: ~A~]."
                           status
                           (when (plusp (length text))
                             (subseq text 0 (min 200 (length text))))))))

(defun mcp-client-http-post (client body &key refresh-token-p)
  "Execute one HTTP POST for CLIENT, checking status, capturing Mcp-Session-Id,
and returning (VALUES BODY-STRING CONTENT-TYPE)."
  (let ((headers (append (list (cons :content-type "application/json")
                               (cons :accept "application/json, text/event-stream")
                               (cons "MCP-Protocol-Version" +mcp-protocol-version+))
                         (when (mcp-client-session-id client)
                           (list (cons "Mcp-Session-Id" (mcp-client-session-id client))))
                         (mcp-client-auth-headers client :refresh-p refresh-token-p)
                         (mcp-client-headers client))))
    (multiple-value-bind (rbody status rheaders)
        (dexador:request (mcp-client-url client)
                         :method :post
                         :headers headers
                         :content body
                         :read-timeout 180
                         :connect-timeout 15
                         :max-redirects 0)
      (when (and (eql status 401)
                 (not refresh-token-p)
                 (mcp-client-token-command client))
        (return-from mcp-client-http-post
          (mcp-client-http-post client body :refresh-token-p t)))
      (when (and status (not (and (integerp status) (<= 200 status 299))))
        (mcp-http-status-error client status rbody))
      (let ((sid (mcp-header-lookup rheaders "mcp-session-id")))
        (when (and (stringp sid) (plusp (length sid)))
          (setf (mcp-client-session-id client) sid)))
      (values (mcp-body-string rbody)
              (mcp-header-lookup rheaders "content-type")))))

(defun mcp-client-rpc-http (client method &optional params)
  "Send one JSON-RPC request to CLIENT's Streamable HTTP endpoint and return its result.
When :TOKEN-COMMAND is configured and the server answers HTTP 401, refreshes the token once and retries."
  (let* ((id (next-mcp-rpc-id client))
         (body (make-jsonrpc-request id method params)))
    (multiple-value-bind (reply content-type)
        (handler-case
            (mcp-client-http-post client body)
          (dexador.error:http-request-failed (err)
            (let ((status (dexador.error:response-status err)))
              (if (and (eql status 401)
                       (mcp-client-token-command client))
                  (handler-case
                      (mcp-client-http-post client body :refresh-token-p t)
                    (dexador.error:http-request-failed (retry-err)
                      (mcp-http-status-error client
                                             (dexador.error:response-status retry-err)
                                             (dexador.error:response-body retry-err))))
                  (mcp-http-status-error client status
                                         (dexador.error:response-body err))))))
      (let ((msg (if (mcp-sse-content-type-p content-type)
                     (parse-mcp-sse-response reply id)
                     (parse-jsonrpc-message reply))))
        (unless msg
          (error 'enchiridion.errors:backend-error
                 :backend (mcp-client-name client)
                 :detail "MCP HTTP server returned invalid JSON-RPC response."))
        (when (eq (jsonrpc-message-kind msg) :error)
          (let ((err (gethash "error" msg)))
            (error 'enchiridion.errors:backend-error
                   :backend (mcp-client-name client)
                   :detail (or (and (hash-table-p err) (gethash "message" err))
                               "MCP tool error"))))
        (gethash "result" msg)))))

(defun mcp-client-ensure-stdio (client)
  "Start CLIENT's stdio MCP subprocess if not already running."
  (unless (and (mcp-client-process client)
               (uiop:process-alive-p (mcp-client-process client)))
    (setf (mcp-client-process client)
          (uiop:launch-program (cons (mcp-client-command client) (mcp-client-args client))
                               :input :stream
                               :output :stream
                               :error-output nil)))
  (mcp-client-process client))

(defun mcp-client-stdio-timeout (client)
  "Return the per-request stdio deadline in seconds for CLIENT, or NIL when disabled."
  (let ((timeout (or (mcp-client-timeout client) *mcp-stdio-timeout-seconds*)))
    (when (and (realp timeout) (plusp timeout))
      timeout)))

(defun mcp-client-rpc-stdio (client method &optional params)
  "Send one newline-delimited JSON-RPC request over stdio and wait for a matching
response within CLIENT's deadline. Tears down the subprocess on timeout or EOF."
  (let* ((proc (mcp-client-ensure-stdio client))
         (in (uiop:process-info-input proc))
         (out (uiop:process-info-output proc))
         (id (next-mcp-rpc-id client))
         (timeout (mcp-client-stdio-timeout client))
         (deadline (when timeout
                     (+ (get-internal-real-time)
                        (* timeout internal-time-units-per-second)))))
    (flet ((remaining-seconds ()
             (when deadline
               (/ (- deadline (get-internal-real-time))
                  internal-time-units-per-second)))
           (fail-timeout ()
             (mcp-client-close client)
             (error 'enchiridion.errors:transport-error
                    :detail (format nil "MCP stdio server ~A timed out after ~As."
                                    (mcp-client-name client) timeout))))
      (handler-case
          (let ((rem (remaining-seconds)))
            (when (and rem (<= rem 0)) (fail-timeout))
            (when (eq :timeout
                      (enchiridion.compat:with-deadline (rem :on-timeout :timeout)
                        (write-line (make-jsonrpc-request id method params) in)
                        (finish-output in)
                        :ok))
              (fail-timeout)))
        (enchiridion.errors:transport-error (err) (error err))
        (error (err)
          (mcp-client-close client)
          (error 'enchiridion.errors:transport-error
                 :detail (format nil "MCP stdio write to ~A failed: ~A"
                                 (mcp-client-name client) err))))
      (loop
        (let ((rem (remaining-seconds)))
          (when (and rem (<= rem 0))
            (fail-timeout))
          (let ((line (enchiridion.compat:with-deadline (rem :on-timeout :timeout)
                        (read-line out nil nil))))
            (when (eq line :timeout)
              (fail-timeout))
            (unless line
              (mcp-client-close client)
              (error 'enchiridion.errors:transport-error
                     :detail (format nil "MCP stdio server ~A closed stdout."
                                     (mcp-client-name client))))
            (let ((msg (parse-jsonrpc-message line)))
              (when (and msg
                         (member (jsonrpc-message-kind msg) '(:response :error))
                         (equal (gethash "id" msg) id))
                (when (eq (jsonrpc-message-kind msg) :error)
                  (let ((err (gethash "error" msg)))
                    (error 'enchiridion.errors:backend-error
                           :backend (mcp-client-name client)
                           :detail (or (and (hash-table-p err) (gethash "message" err))
                                       "MCP stdio error"))))
                (return (gethash "result" msg))))))))))

(defun mcp-client-rpc (client method &optional params)
  "Execute one JSON-RPC call against CLIENT under its lock."
  (bordeaux-threads:with-lock-held ((mcp-client-lock client))
    (ecase (mcp-client-transport client)
      (:http (mcp-client-rpc-http client method params))
      (:stdio (mcp-client-rpc-stdio client method params)))))

(defun mcp-client-initialize (client)
  "Perform the MCP initialize handshake on CLIENT."
  (let ((params (make-hash-table :test #'equal))
        (caps (make-hash-table :test #'equal))
        (info (make-hash-table :test #'equal)))
    (setf (gethash "name" info) "enchiridion"
          (gethash "version" info) "0.1.0"
          (gethash "protocolVersion" params) +mcp-protocol-version+
          (gethash "capabilities" params) caps
          (gethash "clientInfo" params) info)
    (prog1 (mcp-client-rpc client "initialize" params)
      (ignore-errors
        (bordeaux-threads:with-lock-held ((mcp-client-lock client))
          (ecase (mcp-client-transport client)
            (:http
             (dexador:post (mcp-client-url client)
                           :headers (append (list (cons :content-type "application/json")
                                                  (cons "MCP-Protocol-Version" +mcp-protocol-version+))
                                            (when (mcp-client-session-id client)
                                              (list (cons "Mcp-Session-Id" (mcp-client-session-id client))))
                                            (mcp-client-headers client))
                           :content (make-jsonrpc-notification "notifications/initialized")
                           :read-timeout 15 :connect-timeout 10))
            (:stdio
             (let ((in (uiop:process-info-input (mcp-client-ensure-stdio client))))
               (write-line (make-jsonrpc-notification "notifications/initialized") in)
               (finish-output in)))))))))

(defun mcp-client-list-tools (client)
  "Return a list of tool hash-tables from CLIENT via tools/list."
  (let* ((res (mcp-client-rpc client "tools/list" (make-hash-table :test #'equal)))
         (tools (and (hash-table-p res) (gethash "tools" res))))
    (if (vectorp tools) (coerce tools 'list) '())))

(defun mcp-client-call-tool (client tool-name arguments)
  "Invoke TOOL-NAME on CLIENT with ARGUMENTS (hash-table or JSON string) and return (VALUES TEXT IS-ERROR-P)."
  (let ((params (make-hash-table :test #'equal))
        (args (cond
                ((hash-table-p arguments) arguments)
                ((and (stringp arguments) (plusp (length arguments)))
                 (handler-case (com.inuoe.jzon:parse arguments)
                   (error () (make-hash-table :test #'equal))))
                (t (make-hash-table :test #'equal)))))
    (setf (gethash "name" params) tool-name
          (gethash "arguments" params) args)
    (let* ((res (mcp-client-rpc client "tools/call" params))
           (content (and (hash-table-p res) (gethash "content" res)))
           (err-p (and (hash-table-p res) (gethash "isError" res)))
           (parts (when (vectorp content)
                    (loop for item across content
                          when (and (hash-table-p item) (stringp (gethash "text" item)))
                            collect (gethash "text" item)))))
      (values (format nil "~{~A~^~%~}" parts) (not (null err-p))))))

(defun mcp-client-close (client)
  "Terminate and reap CLIENT's stdio subprocess if running, escalating to SIGKILL if needed."
  (when (and client (mcp-client-process client))
    (let ((proc (mcp-client-process client)))
      (setf (mcp-client-process client) nil)
      (ignore-errors (uiop:close-streams proc))
      (ignore-errors (uiop:terminate-process proc))
      (loop repeat 10
            while (ignore-errors (uiop:process-alive-p proc))
            do (sleep 0.05))
      (when (ignore-errors (uiop:process-alive-p proc))
        (ignore-errors (uiop:terminate-process proc :urgent t)))
      (ignore-errors
        (enchiridion.compat:with-deadline (2 :on-timeout nil)
          (uiop:wait-process proc)))))
  t)

;;;; Formatting MCP server specs for ACP session/new.params.mcpServers.

(defun mcp-server-spec->acp-entry (spec)
  "Convert a config :mcp-servers plist or MCP-SERVER struct into an ACP mcpServers hash-table."
  (let ((entry (make-hash-table :test #'equal)))
    (cond
      ((mcp-server-p spec)
       (let ((hdr (make-hash-table :test #'equal)))
         (setf (gethash "name" hdr) "Authorization"
               (gethash "value" hdr) (format nil "Bearer ~A" (mcp-server-token spec))
               (gethash "type" entry) "http"
               (gethash "name" entry) (mcp-server-name spec)
               (gethash "url" entry) (mcp-server-url spec)
               (gethash "headers" entry) (vector hdr))))
      ((listp spec)
       (let ((name (or (getf spec :name) "mcp"))
             (url (getf spec :url))
             (command (getf spec :command)))
         (setf (gethash "name" entry) name)
         (cond
           (url
            (setf (gethash "type" entry) "http"
                  (gethash "url" entry) url)
            (let ((hdrs (loop for pair in (getf spec :headers)
                              for k = (car pair)
                              for v = (if (consp (cdr pair)) (cadr pair) (cdr pair))
                              collect (let ((h (make-hash-table :test #'equal)))
                                        (setf (gethash "name" h) (if (stringp k) k (string-downcase (string k)))
                                              (gethash "value" h) (princ-to-string v))
                                        h))))
              (setf (gethash "headers" entry) (coerce hdrs 'vector))))
           (command
            (setf (gethash "command" entry) command
                  (gethash "args" entry) (coerce (or (getf spec :args) '()) 'vector)
                  (gethash "env" entry)
                  (coerce (loop for pair in (getf spec :env)
                                for k = (car pair)
                                for v = (if (consp (cdr pair)) (cadr pair) (cdr pair))
                                collect (let ((e (make-hash-table :test #'equal)))
                                          (setf (gethash "name" e) (princ-to-string k)
                                                (gethash "value" e) (princ-to-string v))
                                          e))
                          'vector)))))))
    entry))
