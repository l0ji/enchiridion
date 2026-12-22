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

(deftest acp-permission-allowlist-handles-direct-and-call-mcp-tool
  (testing "allows bridge tools and call_mcp_tool targeting enchiridion-bridge, denies built-ins"
    (let ((conn (enchiridion.llm:acp-backend)))
      (setf (gethash "enchiridion_ping" (enchiridion.llm::acp-connection-session-allowed-tools conn)) t
            (gethash "mcp_enchiridion-bridge_enchiridion_ping"
                     (enchiridion.llm::acp-connection-session-allowed-tools conn)) t)
      (flet ((req (name &optional raw-input)
               (let ((p (make-hash-table :test #'equal))
                     (tc (make-hash-table :test #'equal)))
                 (setf (gethash "name" tc) name)
                 (when raw-input (setf (gethash "rawInput" tc) raw-input))
                 (setf (gethash "toolCall" p) tc)
                 p)))
        (ok (enchiridion.llm::acp-permission-allowed-p
             conn (req "mcp_enchiridion-bridge_enchiridion_ping")))
        (let ((ri (make-hash-table :test #'equal)))
          (setf (gethash "ServerName" ri) "enchiridion-bridge"
                (gethash "ToolName" ri) "enchiridion_ping")
          (ok (enchiridion.llm::acp-permission-allowed-p conn (req "call_mcp_tool" ri))))
        (ng (enchiridion.llm::acp-permission-allowed-p conn (req "run_command")))))))
