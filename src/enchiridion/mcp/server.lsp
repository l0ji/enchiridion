;;;; server.lsp --- Generic Streamable HTTP MCP server (direct + suspended/yielding modes).
;;;;
;;;; Listens on 127.0.0.1:<ephemeral-port> at POST /mcp with a per-session random
;;;; Bearer token. In :DIRECT mode it executes tools immediately via DIRECT-HANDLER.
;;;; In :SUSPENDED mode (used by the Antigravity ACP bridge), incoming tools/call
;;;; requests park on a condition variable so the host kernel loop can execute
;;;; tools through its sandboxed broker and resume the live ACP turn.

(in-package #:enchiridion.mcp)

(defparameter +mcp-protocol-version+ "2025-03-26"
  "MCP protocol version advertised during initialize.")

(defparameter *mcp-parked-call-timeout-seconds* 300
  "Maximum seconds a suspended MCP tools/call HTTP thread waits before timing out.")

;;;; Parked tool calls (suspended mode).

(defstruct (parked-tool-call (:constructor make-parked-tool-call))
  (id "" :type string)
  (name "" :type string)
  (arguments "{}" :type string)
  (resolved-p nil :type boolean)
  (aborted-p nil :type boolean)
  (result-text "" :type string)
  (is-error-p nil :type boolean)
  (cv (bordeaux-threads:make-condition-variable :name "mcp-parked-call")))

;;;; Server record.

(defstruct (mcp-server (:constructor %make-mcp-server))
  (name "enchiridion-bridge" :type string)
  (mode :suspended :type keyword)     ; :DIRECT or :SUSPENDED
  (tool-prefix "enchiridion_" :type string)
  (tools '() :type list)              ; list of plists (:name :description :parameters)
  (direct-handler nil :type (or null function))
  (host "127.0.0.1" :type string)
  (port 0 :type (integer 0 65535))
  (token "" :type string)
  (acceptor nil :type t)
  (lock (bordeaux-threads:make-lock "enchiridion-mcp-server"))
  (call-cv (bordeaux-threads:make-condition-variable :name "mcp-server-call-cv"))
  (pending-calls '() :type list)      ; calls waiting to be yielded to kernel
  (parked-map (make-hash-table :test #'equal) :type hash-table) ; id -> parked-tool-call
  (parked-call-timeout nil :type (or null real))
  (call-counter 0 :type (integer 0 *))
  (stopped-p nil :type boolean))

(defun pick-free-loopback-port ()
  "Bind an ephemeral TCP socket on 127.0.0.1:0, read its assigned port, and close it."
  (let ((sock (usocket:socket-listen "127.0.0.1" 0 :reuse-address t)))
    (unwind-protect
         (usocket:get-local-port sock)
      (usocket:socket-close sock))))

(defun random-bearer-token ()
  "Generate a 32-byte CSPRNG hex bearer token for loopback MCP authentication."
  (let ((octets (ironclad:random-data 32)))
    (with-output-to-string (out)
      (loop for b across octets do (format out "~2,'0x" b)))))

(defun mcp-server-url (server)
  "Return the Streamable HTTP endpoint URL for SERVER."
  (format nil "http://~A:~D/mcp" (mcp-server-host server) (mcp-server-port server)))

(defun strip-tool-prefix (prefix name)
  "Strip PREFIX from tool NAME when present."
  (if (and (stringp prefix) (plusp (length prefix))
           (uiop:string-prefix-p prefix name))
      (subseq name (length prefix))
      name))

(defun mcp-json-object (value)
  "Convert Lisp plists/lists in tool parameter schemas into jzon-compatible hash-tables/vectors."
  (cond
    ((hash-table-p value) value)
    ((null value) nil)
    ((and (consp value) (keywordp (first value)))
     (let ((ht (make-hash-table :test #'equal)))
       (loop for (k v) on value by #'cddr
             do (setf (gethash (string-downcase (symbol-name k)) ht)
                      (mcp-json-object v)))
       ht))
    ((listp value) (coerce (mapcar #'mcp-json-object value) 'vector))
    (t value)))

(defun extract-tool-def-fields (tool)
  "Return (VALUES NAME DESCRIPTION PARAMETERS) from a registry hash-table or plist TOOL."
  (cond
    ((hash-table-p tool)
     (let ((fn (gethash "function" tool)))
       (if (hash-table-p fn)
           (values (or (gethash "name" fn) "")
                   (or (gethash "description" fn) "")
                   (or (gethash "parameters" fn) (gethash "inputSchema" fn)))
           (values (or (gethash "name" tool) "")
                   (or (gethash "description" tool) "")
                   (or (gethash "parameters" tool) (gethash "inputSchema" tool))))))
    ((listp tool)
     (let ((fn (or (getf tool :function) tool)))
       (values (or (getf fn :name) "")
               (or (getf fn :description) "")
               (or (getf fn :parameters) (getf fn :input-schema)))))
    (t (values "" "" nil))))

(defun mcp-tools-list-payload (server)
  "Build the MCP tools/list result hash-table for SERVER."
  (let ((prefix (mcp-server-tool-prefix server))
        (items '()))
    (dolist (tool (mcp-server-tools server))
      (multiple-value-bind (raw-name desc params) (extract-tool-def-fields tool)
        (let ((entry (make-hash-table :test #'equal))
              (schema (if params
                          (mcp-json-object params)
                          (mcp-json-object '(:type "object")))))
          (setf (gethash "name" entry) (concatenate 'string prefix raw-name)
                (gethash "description" entry) desc
                (gethash "inputSchema" entry) schema)
          (push entry items))))
    (let ((res (make-hash-table :test #'equal)))
      (setf (gethash "tools" res) (coerce (nreverse items) 'vector))
      res)))

(defun mcp-initialize-payload (server)
  "Build the MCP initialize result hash-table for SERVER."
  (let ((res (make-hash-table :test #'equal))
        (caps (make-hash-table :test #'equal))
        (tools-cap (make-hash-table :test #'equal))
        (info (make-hash-table :test #'equal)))
    (setf (gethash "listChanged" tools-cap) nil
          (gethash "tools" caps) tools-cap
          (gethash "name" info) (mcp-server-name server)
          (gethash "version" info) "0.1.0"
          (gethash "protocolVersion" res) +mcp-protocol-version+
          (gethash "capabilities" res) caps
          (gethash "serverInfo" res) info)
    res))

(defun mcp-tool-result-payload (text &optional is-error-p)
  "Build an MCP tools/call result hash-table carrying TEXT."
  (let ((res (make-hash-table :test #'equal))
        (item (make-hash-table :test #'equal)))
    (setf (gethash "type" item) "text"
          (gethash "text" item) (or text "")
          (gethash "content" res) (vector item)
          (gethash "isError" res) (if is-error-p t nil))
    res))

(defun handle-mcp-tools-call (server params)
  "Handle one MCP tools/call request in :DIRECT or :SUSPENDED mode."
  (let* ((raw-name (or (and (hash-table-p params) (gethash "name" params)) ""))
         (name (strip-tool-prefix (mcp-server-tool-prefix server) raw-name))
         (args-obj (and (hash-table-p params) (gethash "arguments" params)))
         (args-json (cond
                      ((stringp args-obj) args-obj)
                      ((hash-table-p args-obj) (com.inuoe.jzon:stringify args-obj))
                      (t "{}"))))
    (ecase (mcp-server-mode server)
      (:direct
       (if (mcp-server-direct-handler server)
           (multiple-value-bind (text err-p)
               (handler-case (funcall (mcp-server-direct-handler server) name args-json)
                 (error (c) (values (princ-to-string c) t)))
             (mcp-tool-result-payload text err-p))
           (mcp-tool-result-payload "No MCP tool handler installed." t)))
      (:suspended
       (let ((call nil)
             (timed-out-p nil))
         (bordeaux-threads:with-lock-held ((mcp-server-lock server))
           (when (mcp-server-stopped-p server)
             (return-from handle-mcp-tools-call
               (mcp-tool-result-payload "Tool call aborted by host." t)))
           (incf (mcp-server-call-counter server))
           (let* ((cid (format nil "mcp_call_~D" (mcp-server-call-counter server)))
                  (timeout (or (mcp-server-parked-call-timeout server)
                               *mcp-parked-call-timeout-seconds*))
                  (deadline (when (and (realp timeout) (plusp timeout))
                              (+ (get-internal-real-time)
                                 (* timeout internal-time-units-per-second)))))
             (setf call (make-parked-tool-call :id cid :name name :arguments args-json))
             (setf (gethash cid (mcp-server-parked-map server)) call)
             (setf (mcp-server-pending-calls server)
                   (append (mcp-server-pending-calls server) (list call)))
             (bordeaux-threads:condition-notify (mcp-server-call-cv server))
             ;; Park until kernel resolves CALL, server stops/aborts, or deadline expires.
             (unwind-protect
                  (loop until (or (parked-tool-call-resolved-p call)
                                  (parked-tool-call-aborted-p call)
                                  (mcp-server-stopped-p server))
                        do (let ((wait-seconds 15))
                             (when deadline
                               (let ((rem (/ (- deadline (get-internal-real-time))
                                             internal-time-units-per-second)))
                                 (when (<= rem 0)
                                   (setf timed-out-p t
                                         (parked-tool-call-aborted-p call) t)
                                   (return))
                                 (setf wait-seconds (min 15 rem))))
                             (bordeaux-threads:condition-wait
                              (parked-tool-call-cv call) (mcp-server-lock server)
                              :timeout wait-seconds)))
               (remhash cid (mcp-server-parked-map server))
               (setf (mcp-server-pending-calls server)
                     (delete call (mcp-server-pending-calls server) :test #'eq)))))
         (cond
           (timed-out-p
            (mcp-tool-result-payload "Tool call timed out waiting for host." t))
           ((or (parked-tool-call-aborted-p call) (mcp-server-stopped-p server))
            (mcp-tool-result-payload "Tool call aborted by host." t))
           (t
            (mcp-tool-result-payload (parked-tool-call-result-text call)
                                     (parked-tool-call-is-error-p call)))))))))

(defun handle-mcp-jsonrpc-body (server body-text)
  "Dispatch one JSON-RPC request body for SERVER and return a JSON reply string (or NIL for notifications)."
  (handler-case
      (let ((msg (parse-jsonrpc-message body-text)))
    (unless msg
      (return-from handle-mcp-jsonrpc-body
        (make-jsonrpc-error nil -32700 "Parse error")))
    (let ((id (gethash "id" msg))
          (method (gethash "method" msg))
          (params (gethash "params" msg)))
      (when (eq (jsonrpc-message-kind msg) :notification)
        (when (string= (or method "") "notifications/cancelled")
          (abort-all-parked-calls server))
        (return-from handle-mcp-jsonrpc-body nil))
      (cond
        ((string= method "initialize")
         (make-jsonrpc-result id (mcp-initialize-payload server)))
        ((string= method "ping")
         (make-jsonrpc-result id (make-hash-table :test #'equal)))
        ((string= method "tools/list")
         (make-jsonrpc-result id (mcp-tools-list-payload server)))
        ((string= method "tools/call")
         (make-jsonrpc-result id (handle-mcp-tools-call server params)))
        (t
         (make-jsonrpc-error id -32601 (format nil "Method not found: ~A" method))))))
    (error (c)
      (make-jsonrpc-error nil -32603 (format nil "MCP internal error: ~A" c)))))

(defclass mcp-acceptor (hunchentoot:acceptor)
  ((server :initarg :server :reader mcp-acceptor-server)))

(defmethod hunchentoot:acceptor-dispatch-request ((acceptor mcp-acceptor) request)
  (let* ((server (mcp-acceptor-server acceptor))
         (path (hunchentoot:script-name request))
         (method (hunchentoot:request-method request))
         (auth (hunchentoot:header-in :authorization request))
         (expected (format nil "Bearer ~A" (mcp-server-token server))))
    (cond
      ((not (string= path "/mcp"))
       (setf (hunchentoot:return-code*) 404)
       "Not found")
      ((not (and (stringp auth) (string= auth expected)))
       (setf (hunchentoot:return-code*) 401)
       "Unauthorized")
      ((not (eq method :post))
       (setf (hunchentoot:return-code*) 405)
       "Method not allowed")
      (t
       (let* ((raw (hunchentoot:raw-post-data :request request :force-text t))
              (reply (handle-mcp-jsonrpc-body server (or raw ""))))
         (if (null reply)
             (progn
               (setf (hunchentoot:return-code*) 202)
               "")
             (progn
               (setf (hunchentoot:content-type*) "application/json; charset=utf-8")
               reply)))))))

(defun start-mcp-server (&key (name "enchiridion-bridge") (mode :suspended)
                              (tool-prefix "enchiridion_") (tools '())
                              direct-handler parked-call-timeout)
  "Start a loopback Streamable HTTP MCP server on 127.0.0.1 and return MCP-SERVER."
  (let* ((port (pick-free-loopback-port))
         (server (%make-mcp-server
                  :name name
                  :mode mode
                  :tool-prefix tool-prefix
                  :tools tools
                  :direct-handler direct-handler
                  :parked-call-timeout parked-call-timeout
                  :port port
                  :token (random-bearer-token)))
         (acceptor (make-instance 'mcp-acceptor
                                  :server server
                                  :address "127.0.0.1"
                                  :port port
                                  :access-log-destination nil
                                  :message-log-destination nil)))
    (setf (mcp-server-acceptor server) acceptor)
    (hunchentoot:start acceptor)
    server))

(defun stop-mcp-server (server)
  "Abort any parked tool calls and stop SERVER's loopback HTTP listener."
  (when server
    (bordeaux-threads:with-lock-held ((mcp-server-lock server))
      (setf (mcp-server-stopped-p server) t)
      (maphash (lambda (k call)
                 (declare (ignore k))
                 (setf (parked-tool-call-aborted-p call) t)
                 (bordeaux-threads:condition-notify (parked-tool-call-cv call)))
               (mcp-server-parked-map server))
      (bordeaux-threads:condition-notify (mcp-server-call-cv server)))
    (when (mcp-server-acceptor server)
      (ignore-errors (hunchentoot:stop (mcp-server-acceptor server) :soft t)))
    t))

(defun take-pending-tool-calls (server)
  "Pop and return all pending PARKED-TOOL-CALLs waiting to be yielded to the host kernel."
  (bordeaux-threads:with-lock-held ((mcp-server-lock server))
    (prog1 (mcp-server-pending-calls server)
      (setf (mcp-server-pending-calls server) '()))))

(defun has-parked-tool-call-p (server call-id)
  "Return T when SERVER has a parked call with CALL-ID."
  (bordeaux-threads:with-lock-held ((mcp-server-lock server))
    (not (null (gethash call-id (mcp-server-parked-map server))))))

(defun resolve-parked-tool-call (server call-id result-text &key (is-error-p nil))
  "Deliver RESULT-TEXT to the parked MCP tools/call with CALL-ID and wake its HTTP thread."
  (bordeaux-threads:with-lock-held ((mcp-server-lock server))
    (let ((call (gethash call-id (mcp-server-parked-map server))))
      (when call
        (remhash call-id (mcp-server-parked-map server))
        (setf (parked-tool-call-result-text call) (or result-text "")
              (parked-tool-call-is-error-p call) (if is-error-p t nil)
              (parked-tool-call-resolved-p call) t)
        (bordeaux-threads:condition-notify (parked-tool-call-cv call))
        t))))

(defun abort-all-parked-calls (server)
  "Abort every parked tool call on SERVER (used on cancellation or mid-turn failover)."
  (bordeaux-threads:with-lock-held ((mcp-server-lock server))
    (setf (mcp-server-pending-calls server) '())
    (maphash (lambda (k call)
               (declare (ignore k))
               (setf (parked-tool-call-aborted-p call) t)
               (bordeaux-threads:condition-notify (parked-tool-call-cv call)))
             (mcp-server-parked-map server))
    (clrhash (mcp-server-parked-map server))
    t))
