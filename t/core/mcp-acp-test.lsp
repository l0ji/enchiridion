;;;; mcp-acp-test.lsp --- Unit tests for generic MCP server/client and Antigravity ACP backend.

(defpackage #:enchiridion-mcp-acp-test
  (:use #:cl)
  (:import-from #:rove #:deftest #:ok #:ng #:testing))

(in-package #:enchiridion-mcp-acp-test)

(deftest mcp-direct-server-and-http-client-roundtrip
  (testing "MCP HTTP server authenticates bearer token, lists tools, and executes tools/call"
    (let* ((server (enchiridion.mcp:start-mcp-server
                    :name "test-mcp"
                    :mode :direct
                    :tool-prefix "p_"
                    :tools (list '(:type "function"
                                   :function (:name "echo" :description "Echo text"
                                              :parameters (:type "object"))))
                    :direct-handler (lambda (name args)
                                      (values (format nil "~A:~A" name args) nil))))
           (client (enchiridion.mcp:make-mcp-client
                    :name "test-client"
                    :transport :http
                    :url (enchiridion.mcp:mcp-server-url server)
                    :headers (list (cons :authorization
                                         (format nil "Bearer ~A"
                                                 (enchiridion.mcp:mcp-server-token server)))))))
      (unwind-protect
           (progn
             (let ((init (enchiridion.mcp:mcp-client-initialize client)))
               (ok (hash-table-p init))
               (ok (string= "2025-03-26" (gethash "protocolVersion" init))))
             (let ((tools (enchiridion.mcp:mcp-client-list-tools client)))
               (ok (= 1 (length tools)))
               (ok (string= "p_echo" (gethash "name" (first tools)))))
             (multiple-value-bind (text err-p)
                 (enchiridion.mcp:mcp-client-call-tool client "p_echo" "{\"msg\":\"hi\"}")
               (ng err-p)
               (ok (search "echo:" text))
               (ok (search "hi" text))))
        (enchiridion.mcp:stop-mcp-server server)))))

(deftest mcp-suspended-bridge-parks-and-resumes-tool-call
  (testing "suspended MCP mode yields tools/call to host and resumes when resolved"
    (let* ((server (enchiridion.mcp:start-mcp-server
                    :name "suspended-mcp"
                    :mode :suspended
                    :tool-prefix "enchiridion_"
                    :tools (list '(:type "function"
                                   :function (:name "read_file" :description "Read a file"
                                              :parameters (:type "object"))))))
           (client (enchiridion.mcp:make-mcp-client
                    :name "agent-side"
                    :transport :http
                    :url (enchiridion.mcp:mcp-server-url server)
                    :headers (list (cons :authorization
                                         (format nil "Bearer ~A"
                                                 (enchiridion.mcp:mcp-server-token server))))))
           (caller-result nil)
           (caller-thread
             (bordeaux-threads:make-thread
              (lambda ()
                (multiple-value-bind (text err-p)
                    (enchiridion.mcp:mcp-client-call-tool
                     client "enchiridion_read_file" "{\"path\":\"a.txt\"}")
                  (setf caller-result (list text err-p))))
              :name "test-mcp-caller")))
      (unwind-protect
           (let ((yielded nil))
             (loop repeat 100
                   do (setf yielded (enchiridion.mcp:take-pending-tool-calls server))
                   when yielded return nil
                   do (sleep 0.02))
             (ok (= 1 (length yielded)))
             (let ((call (first yielded)))
               (ok (string= "read_file" (enchiridion.mcp:parked-tool-call-name call)))
               (ok (enchiridion.mcp:has-parked-tool-call-p
                    server (enchiridion.mcp:parked-tool-call-id call)))
               (enchiridion.mcp:resolve-parked-tool-call
                server (enchiridion.mcp:parked-tool-call-id call) "file-contents-42")
               (bordeaux-threads:join-thread caller-thread)
               (ok (equal '("file-contents-42" nil) caller-result))))
        (enchiridion.mcp:stop-mcp-server server)))))

(deftest agy-usage-proactive-quota-check
  (testing "parses agy usage --json and returns reset universal time when remaining_fraction is 0"
    (let* ((sample "{\"command\":{\"data\":{\"groups\":[{\"name\":\"Gemini Pro\",\"buckets\":[{\"window\":\"5h\",\"remaining_fraction\":0.0,\"reset_time\":\"2026-12-22T12:00:00Z\"}]},{\"name\":\"Gemini Flash\",\"buckets\":[{\"window\":\"5h\",\"remaining_fraction\":0.75,\"reset_time\":\"2026-12-22T12:00:00Z\"}]}]}}}")
           (enchiridion.llm:*agy-usage-cache* nil)
           (enchiridion.llm:*agy-usage-runner* (lambda (cmd) (declare (ignore cmd)) sample))
           (now (enchiridion.llm:parse-rfc3339-utc "2026-12-22T08:00:00Z"))
           (expected-reset (enchiridion.llm:parse-rfc3339-utc "2026-12-22T12:00:00Z")))
      (ok (= expected-reset
             (enchiridion.llm:antigravity-proactive-quota-check "gemini-3-pro" now)))
      (ok (null (enchiridion.llm:antigravity-proactive-quota-check "gemini-3-flash" now)))
      ;; Exhausted Gemini Pro must NOT block Gemini Neon.
      (ok (null (enchiridion.llm:antigravity-proactive-quota-check "gemini-4-neon" now))))))

(deftest acp-backend-suspended-tool-roundtrip-and-quota-error
  (testing "mock ACP server exercises initialize, session/new, suspended MCP tool call, and quota error"
    (let* ((script-path (merge-pathnames
                         (format nil "mock-acp-~D.py" (random 1000000))
                         (uiop:ensure-directory-pathname (enchiridion.compat:temp-directory))))
           (script-body
             (format nil "~{~A~%~}"
                     '("import sys, json, urllib.request"
                       "mcp_url = None"
                       "mcp_auth = None"
                       "for line in sys.stdin:"
                       "    line = line.strip()"
                       "    if not line: continue"
                       "    msg = json.loads(line)"
                       "    mid = msg.get('id')"
                       "    method = msg.get('method')"
                       "    params = msg.get('params') or {}"
                       "    if method == 'initialize':"
                       "        print(json.dumps({'jsonrpc':'2.0','id':mid,'result':{'protocolVersion':1,'agentCapabilities':{'_meta':{'antigravity':{'systemPrompt':{'append':True}}}}}}), flush=True)"
                       "    elif method == 'session/new':"
                       "        for s in params.get('mcpServers', []):"
                       "            if s.get('type') == 'http':"
                       "                mcp_url = s['url']"
                       "                for h in s.get('headers', []):"
                       "                    if h['name'].lower() == 'authorization': mcp_auth = h['value']"
                       "        print(json.dumps({'jsonrpc':'2.0','id':mid,'result':{'sessionId':'sess-1'}}), flush=True)"
                       "    elif method in ('session/set_config_option', 'session/set_model'):"
                       "        print(json.dumps({'jsonrpc':'2.0','id':mid,'result':{}}), flush=True)"
                       "    elif method == 'session/prompt':"
                       "        text = params['prompt'][0]['text']"
                       "        if 'QUOTA' in text:"
                       "            print(json.dumps({'jsonrpc':'2.0','id':mid,'error':{'code':-32000,'message':'RESOURCE_EXHAUSTED: quota exceeded'}}), flush=True)"
                       "            continue"
                       "        if mcp_url:"
                       "            req_body = json.dumps({'jsonrpc':'2.0','id':99,'method':'tools/call','params':{'name':'enchiridion_ping','arguments':{'v':1}}}).encode()"
                       "            req = urllib.request.Request(mcp_url, data=req_body, headers={'Content-Type':'application/json','Authorization':mcp_auth})"
                       "            with urllib.request.urlopen(req, timeout=10) as resp:"
                       "                res = json.loads(resp.read().decode())"
                       "            tool_out = res['result']['content'][0]['text']"
                       "        else:"
                       "            tool_out = 'no-tool'"
                       "        print(json.dumps({'jsonrpc':'2.0','method':'session/update','params':{'sessionId':'sess-1','update':{'sessionUpdate':'agent_message_chunk','content':{'type':'text','text':'Got: ' + tool_out}}}}), flush=True)"
                       "        print(json.dumps({'jsonrpc':'2.0','id':mid,'result':{'stopReason':'end_turn'}}), flush=True)"))))
      (with-open-file (out script-path :direction :output :if-exists :supersede)
        (write-string script-body out))
      (let ((conn (enchiridion.llm:acp-backend
                   :command "python3"
                   :args (list (namestring script-path))
                   :model "gemini-3-pro"
                   :timeout 15)))
        (unwind-protect
             (let* ((tools (list (let ((ht (make-hash-table :test #'equal))
                                       (schema (make-hash-table :test #'equal)))
                                   (setf (gethash "type" schema) "object"
                                         (gethash "name" ht) "ping"
                                         (gethash "description" ht) "Ping"
                                         (gethash "parameters" ht) schema)
                                   ht)))
                    (m1 (list (enchiridion.llm:system-message "Be brief.")
                              (enchiridion.llm:user-message "Call ping")))
                    (c1 (enchiridion.llm:complete conn m1 :model "gemini-3-pro" :tools tools)))
               ;; First complete yields the suspended MCP tool call back to kernel.lsp.
               (ok (= 1 (length (enchiridion.llm:completion-tool-calls c1))))
               (let* ((tc (first (enchiridion.llm:completion-tool-calls c1)))
                      (m2 (append m1
                                  (list (enchiridion.llm:assistant-message "" (list tc))
                                        (enchiridion.llm:tool-message "pong-77" (enchiridion.llm:tool-call-id tc)))))
                      (c2 (enchiridion.llm:complete conn m2 :model "gemini-3-pro" :tools tools)))
                 (ok (string= "ping" (enchiridion.llm:tool-call-name tc)))
                 (ok (null (enchiridion.llm:completion-tool-calls c2)))
                 (ok (string= "Got: pong-77" (enchiridion.llm:completion-text c2))))
               ;; Quota error from ACP maps to RATE-LIMIT-ERROR for router failover.
               (let ((caught (handler-case
                                 (progn
                                   (enchiridion.llm:complete
                                    conn (list (enchiridion.llm:user-message "QUOTA"))
                                    :model "gemini-3-pro")
                                   nil)
                               (enchiridion.errors:rate-limit-error (c) c))))
                 (ok caught)
                 (ok (enchiridion.errors:rate-limit-quota-exhausted-p caught))))
          (enchiridion.llm:acp-close conn)
          (ignore-errors (delete-file script-path)))))))

(deftest acp-permission-denies-by-default-and-honors-allowlist-and-opt-in
  (testing "denies unknown permissions by default, allows bridged or allowlisted tools, and rejects when cancelled"
    (let* ((conn (enchiridion.llm:acp-backend :allowed-permissions '("allowed_tool")))
           (run (enchiridion.llm::make-acp-prompt-run :rpc-id 1 :session-id "s1"))
           (unknown-params (make-hash-table :test #'equal))
           (unknown-tc (make-hash-table :test #'equal))
           (allowed-params (make-hash-table :test #'equal))
           (allowed-tc (make-hash-table :test #'equal))
           (bridged-params (make-hash-table :test #'equal))
           (bridged-tc (make-hash-table :test #'equal)))
      (setf (gethash "name" unknown-tc) "shell_exec"
            (gethash "toolCall" unknown-params) unknown-tc
            (gethash "name" allowed-tc) "allowed_tool"
            (gethash "toolCall" allowed-params) allowed-tc
            (gethash "name" bridged-tc) "enchiridion_ping"
            (gethash "toolCall" bridged-params) bridged-tc
            (gethash "enchiridion_ping" (enchiridion.llm::acp-connection-session-allowed-tools conn)) t
            (enchiridion.llm::acp-connection-active-run conn) run)
      (ng (enchiridion.llm::acp-permission-allowed-p conn nil))
      (ng (enchiridion.llm::acp-permission-allowed-p conn unknown-params))
      (ok (enchiridion.llm::acp-permission-allowed-p conn allowed-params))
      (ok (enchiridion.llm::acp-permission-allowed-p conn bridged-params))
      (setf (enchiridion.llm::acp-prompt-run-cancelled-p run) t)
      (ng (enchiridion.llm::acp-permission-allowed-p conn allowed-params))
      (ng (enchiridion.llm::acp-permission-allowed-p conn bridged-params))))
  (testing "explicit :auto-approve-permissions-p approves while active and rejects when cancelled"
    (let* ((conn (enchiridion.llm:acp-backend :auto-approve-permissions-p t))
           (run (enchiridion.llm::make-acp-prompt-run :rpc-id 1 :session-id "s1")))
      (setf (enchiridion.llm::acp-connection-active-run conn) run)
      (ok (enchiridion.llm::acp-permission-allowed-p conn nil))
      (setf (enchiridion.llm::acp-prompt-run-cancelled-p run) t)
      (ng (enchiridion.llm::acp-permission-allowed-p conn nil)))))

(deftest mcp-stdio-client-enforces-read-deadline-and-restarts
  (testing "stdio MCP client times out hung server, tears it down, and recovers on the next call"
    (let* ((script-path (merge-pathnames
                         (format nil "mock-mcp-stdio-~D.py" (random 1000000))
                         (uiop:ensure-directory-pathname (enchiridion.compat:temp-directory))))
           (script-body
             (format nil "~{~A~%~}"
                     '("import sys, json, time"
                       "for line in sys.stdin:"
                       "    msg = json.loads(line)"
                       "    mid = msg.get('id')"
                       "    method = msg.get('method')"
                       "    if method == 'hang':"
                       "        time.sleep(30)"
                       "    else:"
                       "        print(json.dumps({'jsonrpc':'2.0','id':mid,'result':{'ok':True,'method':method}}), flush=True)"))))
      (with-open-file (out script-path :direction :output :if-exists :supersede)
        (write-string script-body out))
      (let ((client (enchiridion.mcp:make-mcp-client
                     :name "stdio-timeout-test"
                     :transport :stdio
                     :command "python3"
                     :args (list (namestring script-path))
                     :timeout 0.4)))
        (unwind-protect
             (progn
               (let ((err (handler-case
                              (progn (enchiridion.mcp::mcp-client-rpc client "hang") nil)
                            (enchiridion.errors:transport-error (c) c))))
                 (ok err)
                 (ok (null (enchiridion.mcp::mcp-client-process client))))
               ;; Subsequent call restarts a fresh subprocess and succeeds.
               (let ((res (enchiridion.mcp::mcp-client-rpc client "ping")))
                 (ok (hash-table-p res))
                 (ok (eq t (gethash "ok" res)))))
          (enchiridion.mcp:mcp-client-close client)
          (ignore-errors (delete-file script-path)))))))

(defclass test-mcp-http-acceptor (hunchentoot:acceptor)
  ((handler :initarg :handler :reader test-mcp-http-acceptor-handler)))

(defmethod hunchentoot:acceptor-dispatch-request ((acceptor test-mcp-http-acceptor) request)
  (declare (ignore request))
  (funcall (test-mcp-http-acceptor-handler acceptor)))

(deftest mcp-http-client-checks-status-and-parses-sse-frames
  (testing "HTTP MCP client parses text/event-stream responses and errors on non-2xx status"
    (let* ((sse-body (format nil ": keepalive~%event: message~%data: {\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\",\"params\":{}}~%~%event: message~%data: {\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"value\":42}}~%~%"))
           (parsed (enchiridion.mcp::parse-mcp-sse-response sse-body 1)))
      (ok (hash-table-p parsed))
      (ok (eql 42 (gethash "value" (gethash "result" parsed)))))
    ;; Exercise full HTTP client path against a local SSE + 500 + 302 loopback server.
    (let* ((port (enchiridion.mcp::pick-free-loopback-port))
           (mode :sse)
           (client (enchiridion.mcp:make-mcp-client
                    :name "sse-http-test"
                    :transport :http
                    :url (format nil "http://127.0.0.1:~D/mcp" port))))
      (flet ((dispatch ()
               (let* ((raw (or (hunchentoot:raw-post-data :force-text t) ""))
                      (req (enchiridion.mcp:parse-jsonrpc-message raw))
                      (id (and req (gethash "id" req))))
                 (ecase mode
                   (:sse
                    (setf (hunchentoot:content-type*) "text/event-stream; charset=utf-8")
                    (format nil "event: message~%data: {\"jsonrpc\":\"2.0\",\"id\":~D,\"result\":{\"pong\":true}}~%~%" id))
                   (:redirect
                    (setf (hunchentoot:return-code*) 302)
                    (setf (hunchentoot:header-out :location) "http://127.0.0.1/other")
                    "Moved")
                   (:error
                    (setf (hunchentoot:return-code*) 503)
                    "Service Unavailable")))))
        (let ((acceptor (make-instance 'test-mcp-http-acceptor
                                       :handler #'dispatch
                                       :address "127.0.0.1"
                                       :port port
                                       :access-log-destination nil
                                       :message-log-destination nil)))
          (hunchentoot:start acceptor)
          (unwind-protect
               (progn
                 (let ((res (enchiridion.mcp::mcp-client-rpc client "ping")))
                   (ok (hash-table-p res))
                   (ok (eq t (gethash "pong" res))))
                 (setf mode :redirect)
                 (let ((err (handler-case
                                (progn (enchiridion.mcp::mcp-client-rpc client "ping") nil)
                              (enchiridion.errors:backend-error (c) c))))
                   (ok err)
                   (ok (search "302" (enchiridion.errors:error-detail err))))
                 (setf mode :error)
                 (let ((err (handler-case
                                (progn (enchiridion.mcp::mcp-client-rpc client "ping") nil)
                              (enchiridion.errors:backend-error (c) c))))
                   (ok err)
                   (ok (search "503" (enchiridion.errors:error-detail err)))))
            (ignore-errors (hunchentoot:stop acceptor :soft t))))))))

(deftest mcp-suspended-server-times-out-orphaned-parked-call
  (testing "suspended MCP server wakes parked HTTP thread after parked-call-timeout and cleans up state"
    (let* ((server (enchiridion.mcp:start-mcp-server
                    :name "timeout-bridge"
                    :mode :suspended
                    :tool-prefix "enchiridion_"
                    :parked-call-timeout 0.25))
           (client (enchiridion.mcp:make-mcp-client
                    :name "timeout-agent"
                    :transport :http
                    :url (enchiridion.mcp:mcp-server-url server)
                    :headers (list (cons :authorization
                                         (format nil "Bearer ~A"
                                                 (enchiridion.mcp:mcp-server-token server)))))))
      (unwind-protect
           (multiple-value-bind (text err-p)
               (enchiridion.mcp:mcp-client-call-tool client "enchiridion_slow" "{}")
             (ok err-p)
             (ok (search "timed out" (string-downcase text)))
             (ok (zerop (hash-table-count (enchiridion.mcp::mcp-server-parked-map server))))
             (ok (null (enchiridion.mcp:take-pending-tool-calls server))))
        (enchiridion.mcp:stop-mcp-server server)))))

(deftest acp-reader-survives-malformed-notifications-and-timeout-does-not-deadlock
  (testing "dispatching notifications with NIL or non-string method/sessionId does not signal"
    (let* ((conn (enchiridion.llm:acp-backend))
           (run (enchiridion.llm::make-acp-prompt-run :rpc-id 1 :session-id "s1"))
           (nil-method (make-hash-table :test #'equal))
           (int-method (make-hash-table :test #'equal))
           (bad-sid (make-hash-table :test #'equal))
           (bad-params (make-hash-table :test #'equal))
           (bad-update (make-hash-table :test #'equal)))
      (setf (enchiridion.llm::acp-connection-active-run conn) run
            (gethash "jsonrpc" nil-method) "2.0"
            (gethash "method" nil-method) nil
            (gethash "jsonrpc" int-method) "2.0"
            (gethash "method" int-method) 42
            (gethash "sessionUpdate" bad-update) 99
            (gethash "sessionId" bad-params) 123
            (gethash "update" bad-params) bad-update
            (gethash "jsonrpc" bad-sid) "2.0"
            (gethash "method" bad-sid) "session/update"
            (gethash "params" bad-sid) bad-params)
      (ok (progn (enchiridion.llm::acp-dispatch-incoming-message conn nil-method) t))
      (ok (progn (enchiridion.llm::acp-dispatch-incoming-message conn int-method) t))
      (ok (progn (enchiridion.llm::acp-dispatch-incoming-message conn bad-sid) t))
      (ok (eq run (enchiridion.llm::acp-connection-active-run conn)))))
  (testing "acp-wait-for-yield-or-done times out cleanly without self-deadlocking on run lock"
    (let* ((conn (enchiridion.llm:acp-backend :timeout 1))
           (run (enchiridion.llm::make-acp-prompt-run :rpc-id 7 :session-id "s1"))
           (enchiridion.llm:*http-deadline-limit-seconds* 0.1))
      (setf (enchiridion.llm::acp-connection-active-run conn) run)
      (let ((caught (handler-case
                        (progn
                          (enchiridion.llm::acp-wait-for-yield-or-done conn run "m")
                          nil)
                      (enchiridion.errors:http-deadline-exceeded (c) c))))
        (ok caught)
        (ok (enchiridion.llm::acp-prompt-run-cancelled-p run))))))

(deftest acp-disambiguated-bridge-tools-and-burst-media ()
  (testing "acp-permission-allowed-p accepts disambiguated enchiridion-bridge tool names and rejects native tools"
    (let* ((conn (enchiridion.llm:acp-backend))
           (allowed (enchiridion.llm::acp-connection-session-allowed-tools conn)))
      (setf (gethash "enchiridion_paperclip" allowed) t
            (gethash "mcp_enchiridion-bridge_enchiridion_paperclip" allowed) t)
      (flet ((req (name)
               (let ((p (make-hash-table :test #'equal))
                     (tc (make-hash-table :test #'equal)))
                 (setf (gethash "name" tc) name
                       (gethash "toolCall" p) tc)
                 p)))
        (ok (enchiridion.llm::acp-permission-allowed-p
             conn (req "mcp_enchiridion-bridge_enchiridion_paperclip")))
        (ok (enchiridion.llm::acp-permission-allowed-p
             conn (req "mcp_enchiridion-bridge_5b7ebfb7_enchiridion_paperclip")))
        (ng (enchiridion.llm::acp-permission-allowed-p
             conn (req "mcp_enchiridion-bridge_5b7ebfb7_run_command")))
        (ng (enchiridion.llm::acp-permission-allowed-p
             conn (req "run_command"))))))
  (testing "denied permission requests are recorded on the active run"
    (let* ((conn (enchiridion.llm:acp-backend))
           (run (enchiridion.llm::make-acp-prompt-run :rpc-id 1 :session-id "s1"))
           (msg (make-hash-table :test #'equal))
           (params (make-hash-table :test #'equal))
           (tc (make-hash-table :test #'equal))
           (opt (make-hash-table :test #'equal)))
      (setf (enchiridion.llm::acp-connection-active-run conn) run
            (gethash "name" tc) "run_command"
            (gethash "title" tc) "sqlite3 memory.db"
            (gethash "kind" opt) "reject_once"
            (gethash "optionId" opt) "reject"
            (gethash "toolCall" params) tc
            (gethash "options" params) (vector opt)
            (gethash "id" msg) 9
            (gethash "method" msg) "session/request_permission"
            (gethash "params" msg) params)
      (ignore-errors (enchiridion.llm::acp-handle-incoming-request conn msg))
      (ok (member "run_command" (enchiridion.llm::acp-prompt-run-denied-permissions run)
                  :test #'string=))))
  (testing "build-acp-prompt-blocks includes image parts from burst and recalled history user messages"
    (let* ((conn (enchiridion.llm:acp-backend))
           (img (make-instance 'enchiridion.media::part
                               :kind :image :mime "image/png" :name "shot.png"
                               :bytes (make-array 4 :element-type '(unsigned-byte 8)
                                                    :initial-contents '(137 80 78 71))))
           (msgs (list (enchiridion.llm:user-message "earlier turn" :parts (list img))
                       (enchiridion.llm:assistant-message "earlier reply")
                       (enchiridion.llm:user-message "look at this" :parts (list img))
                       (enchiridion.llm:user-message "follow-up line"))))
      (setf (enchiridion.llm::acp-connection-supports-image-p conn) t)
      (let ((blocks (enchiridion.llm::build-acp-prompt-blocks conn msgs nil)))
        (ok (= 3 (length blocks)))
        (ok (string= "image" (gethash "type" (aref blocks 1))))
        (ok (string= "image" (gethash "type" (aref blocks 2))))))))
