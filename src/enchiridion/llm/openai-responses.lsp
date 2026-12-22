;;;; openai-responses.lsp --- OpenAI Responses API handler (/v1/responses, SSE).
;;;;
;;;; Supports both standard OpenAI API-key requests and Sign in with ChatGPT
;;;; (SIWC) OAuth requests (store=false, stream=true, instructions, no unsupported
;;;; parameters, and SSE quota-exhaustion error detection).
;;;; Registered as :OPENAI-RESPONSES at EOF.

(in-package #:enchiridion.llm)

;;;; Connection (inherits openai-connection slots + EMBED).

(defstruct (openai-responses-connection (:include openai-connection)
                                        (:constructor %make-responses-connection)))

(defun openai-responses-backend (&key (base-url "https://api.openai.com/v1/")
                                      (provider-id :openai)
                                      api-key
                                      (model nil)
                                      (session-id nil)
                                      (headers '())
                                      (dialect nil)
                                      (max-tokens nil)
                                      (timeout 60)
                                      (retries 2))
  "Return a BACKEND for the OpenAI Responses API (/v1/responses)."
  (%make-responses-connection
   :base-url (ensure-trailing-slash base-url)
   :api-key (or api-key "")
   :model (or model (primary-model))
   :provider-id provider-id
   :session-id (or session-id (new-session-id))
   :headers headers
   :dialect dialect
   :max-tokens max-tokens
   :timeout timeout
   :retries retries))

;;;; Request encoding (pure).

(defun responses-media-content-items (message)
  "Encode MESSAGE's text and media parts into a list of Responses API content items."
  (let ((items '())
        (text (message-content message)))
    (when (and (stringp text) (plusp (length text)))
      (let ((obj (make-hash-table :test #'equal)))
        (setf (gethash "type" obj) "input_text"
              (gethash "text" obj) text)
        (push obj items)))
    (dolist (part (message-parts message))
      (case (enchiridion.media:part-kind part)
        (:image
         (let* ((bytes (enchiridion.media:part-bytes part))
                (mime (enchiridion.media:part-mime part))
                (b64 (cl-base64:usb8-array-to-base64-string bytes))
                (obj (make-hash-table :test #'equal)))
           (setf (gethash "type" obj) "input_image"
                 (gethash "image_url" obj) (format nil "data:~A;base64,~A" mime b64))
           (push obj items)))
        (:text
         (let ((obj (make-hash-table :test #'equal)))
           (setf (gethash "type" obj) "input_text"
                 (gethash "text" obj) (text-part-content part))
           (push obj items)))))
    (when (null items)
      (let ((obj (make-hash-table :test #'equal)))
        (setf (gethash "type" obj) "input_text"
              (gethash "text" obj) "")
        (push obj items)))
    (coerce (nreverse items) 'vector)))

(defun responses-encode-tool (tool-def)
  "Convert an OpenAI-style tool definition plist/hash-table into a Responses API function tool."
  (let ((out (make-hash-table :test #'equal)))
    (cond
      ((hash-table-p tool-def)
       (let ((fn (gethash "function" tool-def)))
         (setf (gethash "type" out) "function"
               (gethash "name" out) (or (and (hash-table-p fn) (gethash "name" fn))
                                        (gethash "name" tool-def) "")
               (gethash "description" out) (or (and (hash-table-p fn) (gethash "description" fn))
                                               (gethash "description" tool-def) ""))
         (let ((params (or (and (hash-table-p fn) (gethash "parameters" fn))
                           (gethash "parameters" tool-def))))
           (when params (setf (gethash "parameters" out) params)))))
      ((listp tool-def)
       (let* ((fn (or (getf tool-def :function) tool-def))
              (name (or (getf fn :name) ""))
              (desc (or (getf fn :description) ""))
              (params (getf fn :parameters)))
         (setf (gethash "type" out) "function"
               (gethash "name" out) name
               (gethash "description" out) desc)
         (when params (setf (gethash "parameters" out) (plist-to-json-object params))))))
    out))

(defun plist-to-json-object (value)
  "Convert nested Lisp plists/lists used in tool schemas into jzon-ready hash-tables/vectors."
  (cond
    ((hash-table-p value) value)
    ((null value) nil)
    ((and (consp value) (keywordp (first value)))
     (let ((ht (make-hash-table :test #'equal)))
       (loop for (k v) on value by #'cddr
             do (setf (gethash (string-downcase (symbol-name k)) ht)
                      (plist-to-json-object v)))
       ht))
    ((listp value)
     (coerce (mapcar #'plist-to-json-object value) 'vector))
    (t value)))

(defun responses-completion-request (messages model &key dialect tools max-tokens
                                                         reasoning-effort)
  "Return a JSON string for a POST /v1/responses request."
  (let ((body (make-hash-table :test #'equal))
        (instructions '())
        (input-items '())
        (siwc-p (and dialect (dialect-field dialect :siwc-p nil))))
    (dolist (msg messages)
      (let ((role (message-role msg)))
        (cond
          ((string= role "system")
           (when (plusp (length (message-content msg)))
             (push (message-content msg) instructions)))
          ((string= role "user")
           (let ((item (make-hash-table :test #'equal)))
             (setf (gethash "type" item) "message"
                   (gethash "role" item) "user"
                   (gethash "content" item) (responses-media-content-items msg))
             (push item input-items)))
          ((string= role "assistant")
           (when (plusp (length (message-content msg)))
             (let ((item (make-hash-table :test #'equal))
                   (part (make-hash-table :test #'equal)))
               (setf (gethash "type" part) "output_text"
                     (gethash "text" part) (message-content msg)
                     (gethash "type" item) "message"
                     (gethash "role" item) "assistant"
                     (gethash "content" item) (vector part))
               (push item input-items)))
           (dolist (tc (message-tool-calls msg))
             (let ((fc (make-hash-table :test #'equal)))
               (setf (gethash "type" fc) "function_call"
                     (gethash "call_id" fc) (tool-call-id tc)
                     (gethash "name" fc) (tool-call-name tc)
                     (gethash "arguments" fc) (tool-call-arguments tc))
               (push fc input-items))))
          ((string= role "tool")
           (let ((out (make-hash-table :test #'equal))
                 (text (message-content msg))
                 (image-items '()))
             (when (message-parts msg)
               (let ((extra '()))
                 (dolist (part (message-parts msg))
                   (case (enchiridion.media:part-kind part)
                     (:text (push (text-part-content part) extra))
                     (:image
                      (let* ((bytes (enchiridion.media:part-bytes part))
                             (mime (enchiridion.media:part-mime part))
                             (b64 (cl-base64:usb8-array-to-base64-string bytes))
                             (img (make-hash-table :test #'equal)))
                        (setf (gethash "type" img) "input_image"
                              (gethash "image_url" img) (format nil "data:~A;base64,~A" mime b64))
                        (push img image-items)))))
                 (when extra
                   (setf text (format nil "~A~%~{~A~^~%~}" text (nreverse extra))))))
             (setf (gethash "type" out) "function_call_output"
                   (gethash "call_id" out) (tool-call-id-for-message msg)
                   (gethash "output" out) text)
             (push out input-items)
             (when image-items
               (let ((uitem (make-hash-table :test #'equal)))
                 (setf (gethash "type" uitem) "message"
                       (gethash "role" uitem) "user"
                       (gethash "content" uitem) (coerce (nreverse image-items) 'vector))
                 (push uitem input-items))))))))
    (setf (gethash "model" body) model
          (gethash "input" body) (coerce (nreverse input-items) 'vector)
          (gethash "store" body) nil
          (gethash "stream" body) t)
    (when instructions
      (setf (gethash "instructions" body)
            (format nil "~{~A~^~%~%~}" (nreverse instructions))))
    (when tools
      (setf (gethash "tools" body)
            (coerce (mapcar #'responses-encode-tool tools) 'vector)))
    ;; SIWC preview forbids max_output_tokens, temperature, top_p, previous_response_id, metadata.
    (unless siwc-p
      (when (and (integerp max-tokens) (plusp max-tokens))
        (setf (gethash "max_output_tokens" body) max-tokens)))
    (let ((effort (or reasoning-effort *completion-reasoning-effort*)))
      (when (and (stringp effort) (plusp (length effort)))
        (let ((r (make-hash-table :test #'equal)))
          (setf (gethash "effort" r) effort
                (gethash "reasoning" body) r))))
    (com.inuoe.jzon:stringify body)))

(defun tool-call-id-for-message (msg)
  (message-tool-call-id msg))

;;;; SSE response accumulation (pure).

(defstruct (responses-sse-state (:constructor make-responses-sse-state))
  (text-stream (make-string-output-stream))
  (reasoning-stream (make-string-output-stream))
  (fallback-text nil :type (or null string))
  (tool-calls '() :type list)
  (seen-call-ids (make-hash-table :test #'equal) :type hash-table)
  (completed-p nil :type boolean)
  (model "" :type string)
  (stop-reason "" :type string)
  (input-tokens 0 :type (integer 0 *))
  (output-tokens 0 :type (integer 0 *))
  (cache-read-tokens 0 :type (integer 0 *))
  (cache-read-reported-p nil :type boolean))

(defun signal-responses-stream-error (code message)
  "Signal RATE-LIMIT-ERROR for quota/rate-limit stream errors, else BACKEND-ERROR."
  (let ((detail (or message code "OpenAI Responses stream failed")))
    (if (or (quota-exhausted-code-p code)
            (and (stringp code)
                 (string-equal code "rate_limit_exceeded")))
        (error 'enchiridion.errors:rate-limit-error
               :status 429
               :quota-exhausted-p (or (quota-exhausted-code-p code) nil)
               :provider-code code
               :detail detail)
        (error 'enchiridion.errors:backend-error
               :backend "openai-responses"
               :detail detail))))

(defun responses-sse-consume-event (state event-type data)
  "Update STATE with one parsed SSE event (EVENT-TYPE, JSON DATA string)."
  (let* ((parsed (handler-case (com.inuoe.jzon:parse data)
                   (error () nil))))
    (unless (hash-table-p parsed)
      (return-from responses-sse-consume-event state))
    (let ((etype (or (gethash "type" parsed) event-type "")))
      (cond
        ((string= etype "response.output_text.delta")
         (let ((delta (gethash "delta" parsed)))
           (when (stringp delta)
             (write-string delta (responses-sse-state-text-stream state)))))
        ((or (string= etype "response.reasoning_summary_text.delta")
             (string= etype "response.reasoning_text.delta"))
         (let ((delta (gethash "delta" parsed)))
           (when (stringp delta)
             (write-string delta (responses-sse-state-reasoning-stream state)))))
        ((string= etype "response.output_item.done")
         (let ((item (gethash "item" parsed)))
           (when (hash-table-p item)
             (let ((itype (gethash "type" item)))
               (cond
                 ((string= itype "function_call")
                  (let ((cid (or (gethash "call_id" item) (gethash "id" item) "")))
                    (unless (gethash cid (responses-sse-state-seen-call-ids state))
                      (setf (gethash cid (responses-sse-state-seen-call-ids state)) t)
                      (push (make-tool-call
                             :id cid
                             :name (or (gethash "name" item) "")
                             :arguments (let ((a (gethash "arguments" item)))
                                          (if (stringp a) a (com.inuoe.jzon:stringify a))))
                            (responses-sse-state-tool-calls state)))))
                 ((string= itype "message")
                  (let ((content (gethash "content" item)))
                    (when (vectorp content)
                      (loop for part across content
                            when (and (hash-table-p part)
                                      (string= (or (gethash "type" part) "") "output_text")
                                      (stringp (gethash "text" part)))
                              do (setf (responses-sse-state-fallback-text state)
                                       (gethash "text" part)))))))))))
        ((or (string= etype "response.completed")
             (string= etype "response.incomplete"))
         (setf (responses-sse-state-completed-p state) t)
         (let ((resp (gethash "response" parsed)))
           (when (hash-table-p resp)
             (when (stringp (gethash "model" resp))
               (setf (responses-sse-state-model state) (gethash "model" resp)))
             (let* ((status (gethash "status" resp))
                    (inc (gethash "incomplete_details" resp))
                    (reason (and (hash-table-p inc) (gethash "reason" inc))))
               (setf (responses-sse-state-stop-reason state)
                     (cond
                       ((equal reason "max_output_tokens") "length")
                       ((stringp reason) reason)
                       ((equal status "completed") "stop")
                       ((stringp status) status)
                       (t ""))))
             (let ((usage (gethash "usage" resp)))
               (when (hash-table-p usage)
                 (let ((in-tok (gethash "input_tokens" usage))
                       (out-tok (gethash "output_tokens" usage))
                       (details (gethash "input_tokens_details" usage)))
                   (when (and (integerp in-tok) (>= in-tok 0))
                     (setf (responses-sse-state-input-tokens state) in-tok))
                   (when (and (integerp out-tok) (>= out-tok 0))
                     (setf (responses-sse-state-output-tokens state) out-tok))
                   (when (hash-table-p details)
                     (let ((cached (gethash "cached_tokens" details)))
                       (when (and (integerp cached) (>= cached 0))
                         (setf (responses-sse-state-cache-read-tokens state) cached
                               (responses-sse-state-cache-read-reported-p state) t))))))))))
        ((or (string= etype "response.failed") (string= etype "error"))
         (let* ((resp (gethash "response" parsed))
                (err (or (and (hash-table-p resp) (gethash "error" resp))
                         (gethash "error" parsed)
                         parsed))
                (code (and (hash-table-p err) (gethash "code" err)))
                (msg (and (hash-table-p err) (gethash "message" err))))
           (signal-responses-stream-error code msg))))))
  state)

(defun responses-sse-finalize (state fallback-model)
  "Build a normalized COMPLETION from accumulated RESPONSES-SSE-STATE."
  (unless (responses-sse-state-completed-p state)
    (error 'enchiridion.errors:transport-error
           :detail "OpenAI Responses SSE stream ended before response.completed."))
  (let* ((delta-text (get-output-stream-string (responses-sse-state-text-stream state)))
         (text (if (plusp (length delta-text))
                   delta-text
                   (or (responses-sse-state-fallback-text state) "")))
         (reasoning (get-output-stream-string (responses-sse-state-reasoning-stream state)))
         (calls (nreverse (responses-sse-state-tool-calls state))))
    (%make-completion
     :text text
     :reasoning-text reasoning
     :tool-calls calls
     :model (if (plusp (length (responses-sse-state-model state)))
                (responses-sse-state-model state)
                (or fallback-model ""))
     :stop-reason (if calls "tool_calls" (responses-sse-state-stop-reason state))
     :input-tokens (responses-sse-state-input-tokens state)
     :output-tokens (responses-sse-state-output-tokens state)
     :cache-read-tokens (responses-sse-state-cache-read-tokens state)
     :cache-read-reported-p (responses-sse-state-cache-read-reported-p state))))

;;;; Protocol methods.

(defmethod backend-name ((connection openai-responses-connection))
  (format nil "openai-responses (~A)" (openai-connection-base-url connection)))

(defmethod complete ((connection openai-responses-connection) messages
                     &key model tools budget)
  "Continue MESSAGES via OpenAI Responses API (/v1/responses SSE stream)."
  (declare (ignore budget))
  (let* ((chosen-model (or model (openai-connection-model connection)))
         (dialect (openai-connection-dialect connection))
         (inputs (prepare-message-inputs
                  (openai-connection-provider-id connection) chosen-model messages
                  (lambda (part)
                    (case (enchiridion.media:part-kind part)
                      (:image (not (equal "image/avif" (enchiridion.media:part-mime part))))
                      (:text t)
                      (t nil)))))
         (max-tokens (or *completion-max-tokens* (openai-connection-max-tokens connection)))
         (payload (responses-completion-request
                   inputs chosen-model
                   :dialect dialect
                   :tools tools
                   :max-tokens max-tokens
                   :reasoning-effort *completion-reasoning-effort*))
         (path (or (and dialect (dialect-field dialect :chat-path nil)) "responses"))
         (url (concatenate 'string
                           (ensure-trailing-slash (openai-connection-base-url connection))
                           path))
         (oauth-provider (and dialect (dialect-field dialect :oauth-provider nil))))
    (flet ((run-once ()
             (let* ((retries (if (integerp *http-retries-override*)
                                 (max 0 *http-retries-override*)
                                 (openai-connection-retries connection)))
                    (attempt 0)
                    (req (make-http-request
                          :url url
                          :body payload
                          :headers (list (cons :content-type "application/json")
                                         (cons :accept "text/event-stream"))
                          :timeout (openai-connection-timeout connection)))
                    (signed (auth-apply dialect (openai-connection-api-key connection) req
                                        :extra (openai-connection-headers connection))))
               (loop
                 (let ((state (make-responses-sse-state)))
                   (handler-case
                       (progn
                         (funcall *http-post-sse-function*
                                  signed
                                  (lambda (ev data)
                                    (responses-sse-consume-event state ev data)))
                         (return (responses-sse-finalize state chosen-model)))
                     (dexador.error:http-request-failed (failure)
                       (let* ((status (dexador.error:response-status failure))
                              (headers (ignore-errors (dexador.error:response-headers failure))))
                         (if (and (integerp status)
                                  (or (= status 429) (>= status 500))
                                  (< attempt retries))
                             (let ((delay (compute-retry-delay attempt status headers)))
                               (incf attempt)
                               (when (plusp delay)
                                 (funcall *retry-sleep-function* delay)))
                             (let* ((body (dexador.error:response-body failure))
                                    (code (provider-error-code body))
                                    (quota-p (quota-exhausted-code-p code))
                                    (detail (format nil "~D: ~A" status (provider-error-message body))))
                               (if (or (eql status 429) (eql status 529) quota-p)
                                   (error 'enchiridion.errors:rate-limit-error
                                          :status status
                                          :detail detail
                                          :retry-after (retry-after-raw-seconds headers)
                                          :quota-exhausted-p (or quota-p nil)
                                          :provider-code code)
                                   (error 'enchiridion.errors:transport-error
                                          :status status
                                          :detail detail))))))))))))
      (handler-case (run-once)
        (enchiridion.errors:transport-error (err)
          ;; On OAuth 401, force-refresh once and retry.
          (if (and oauth-provider
                   (eql 401 (enchiridion.errors:transport-status err)))
              (progn
                (oauth-access-token oauth-provider :force-refresh t)
                (run-once))
              (error err)))))))

;;;; Registration.

(defun openai-responses-build (provider)
  "Return the OpenAI Responses API backend PROVIDER describes."
  (openai-responses-backend
   :base-url (provider-base-url provider)
   :api-key (provider-key provider)
   :model (or (provider-model provider) (provider-default-model provider))
   :provider-id (provider-id provider)
   :headers (provider-headers provider)
   :dialect (make-dialect-for (provider-profile provider)
                              :protocol :openai
                              :overrides (append (provider-option provider :dialect-overrides)
                                                 (when (provider-query-params provider)
                                                   (list :query-params
                                                         (provider-query-params provider)))))
   :max-tokens (provider-option provider :max-tokens)
   :timeout (provider-option provider :timeout 60)
   :retries (provider-option provider :retries 2)))

(register-api-handler
 :openai-responses
 :schema :openai
 :build #'openai-responses-build
 :list-models #'list-openai-models
 :documentation "OpenAI Responses API (/v1/responses, SSE streaming; API key and ChatGPT OAuth).")
