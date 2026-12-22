;;;; openai-responses-test.lsp --- Unit tests for OpenAI Responses API (/v1/responses SSE).

(defpackage #:enchiridion-openai-responses-test
  (:use #:cl)
  (:import-from #:rove #:deftest #:ok #:ng #:testing))

(in-package #:enchiridion-openai-responses-test)

(deftest responses-request-encoding-and-siwc-restrictions
  (testing "maps system to instructions, tool history to function_call/output, and honors SIWC limits"
    (let* ((msgs (list (enchiridion.llm:system-message "Be concise.")
                       (enchiridion.llm:user-message "Run echo")
                       (enchiridion.llm:assistant-message
                        "" (list (enchiridion.llm:make-tool-call
                                  :id "call_1" :name "echo" :arguments "{\"x\":1}")))
                       (enchiridion.llm:tool-message "ok" "call_1")))
           (tools (list '(:type "function"
                          :function (:name "echo" :description "Echo input"
                                     :parameters (:type "object")))))
           (api-dialect (enchiridion.llm:make-dialect-for :openai-responses :protocol :openai))
           (siwc-dialect (enchiridion.llm:make-dialect-for :openai-chatgpt :protocol :openai))
           (api-json (com.inuoe.jzon:parse
                      (enchiridion.llm:responses-completion-request
                       msgs "gpt-5.6-luna" :dialect api-dialect :tools tools :max-tokens 2048)))
           (siwc-json (com.inuoe.jzon:parse
                       (enchiridion.llm:responses-completion-request
                        msgs "gpt-6.2-sol" :dialect siwc-dialect :tools tools :max-tokens 2048))))
      (ok (string= "Be concise." (gethash "instructions" api-json)))
      (ok (eql nil (gethash "store" api-json)))
      (ok (eql t (gethash "stream" api-json)))
      (ok (= 2048 (gethash "max_output_tokens" api-json)))
      (ok (= 3 (length (gethash "input" api-json))))
      ;; SIWC omits max_output_tokens.
      (multiple-value-bind (val present) (gethash "max_output_tokens" siwc-json)
        (declare (ignore val))
        (ng present)))))

(deftest responses-sse-streaming-and-quota-errors
  (testing "parses SSE deltas, function_call items, usage, and SIWC quota exhaustion"
    (let* ((sse (format nil
                        "event: response.output_text.delta~%data: {\"type\":\"response.output_text.delta\",\"delta\":\"Hel\"}~%~%~
event: response.output_text.delta~%data: {\"type\":\"response.output_text.delta\",\"delta\":\"lo\"}~%~%~
event: response.output_item.done~%data: {\"type\":\"response.output_item.done\",\"item\":{\"type\":\"function_call\",\"call_id\":\"c7\",\"name\":\"ls\",\"arguments\":\"{}\"}}~%~%~
event: response.completed~%data: {\"type\":\"response.completed\",\"response\":{\"model\":\"gpt-6.2-sol\",\"status\":\"completed\",\"usage\":{\"input_tokens\":100,\"output_tokens\":25,\"input_tokens_details\":{\"cached_tokens\":40}}}}~%~%"))
           (enchiridion.llm:*http-post-sse-function*
             (lambda (req on-event)
               (declare (ignore req))
               (enchiridion.llm:parse-sse-text sse on-event)))
           (backend (enchiridion.llm:openai-responses-backend
                     :api-key "sk-test" :model "gpt-6.2-sol"
                     :dialect (enchiridion.llm:make-dialect-for :openai-responses :protocol :openai)))
           (res (enchiridion.llm:complete
                 backend (list (enchiridion.llm:user-message "hi")))))
      (ok (string= "Hello" (enchiridion.llm:completion-text res)))
      (ok (= 1 (length (enchiridion.llm:completion-tool-calls res))))
      (ok (string= "ls" (enchiridion.llm:tool-call-name (first (enchiridion.llm:completion-tool-calls res)))))
      (ok (= 100 (enchiridion.llm:completion-input-tokens res)))
      (ok (= 25 (enchiridion.llm:completion-output-tokens res)))
      (ok (= 40 (enchiridion.llm:completion-cache-read-tokens res))))
    ;; In-stream SIWC usage limit error signals RATE-LIMIT-ERROR for router failover.
    (let* ((err-sse (format nil
                            "event: response.failed~%data: {\"type\":\"response.failed\",\"response\":{\"error\":{\"code\":\"subscription_sharing_usage_limit_exceeded\",\"message\":\"Plan limit reached\"}}}~%~%"))
           (enchiridion.llm:*http-post-sse-function*
             (lambda (req on-event)
               (declare (ignore req))
               (enchiridion.llm:parse-sse-text err-sse on-event)))
           (backend (enchiridion.llm:openai-responses-backend
                     :api-key "sk-test" :model "gpt-6.2-sol"))
           (caught (handler-case
                       (progn
                         (enchiridion.llm:complete
                          backend (list (enchiridion.llm:user-message "hi")))
                         nil)
                     (enchiridion.errors:rate-limit-error (c) c))))
      (ok caught)
      (ok (enchiridion.errors:rate-limit-quota-exhausted-p caught))
      (ok (string= "subscription_sharing_usage_limit_exceeded"
                   (enchiridion.errors:rate-limit-provider-code caught))))
    ;; Truncated SSE stream without response.completed/incomplete signals transport-error.
    (let* ((trunc-sse (format nil "event: response.output_text.delta~%data: {\"type\":\"response.output_text.delta\",\"delta\":\"partial\"}~%~%"))
           (enchiridion.llm:*http-post-sse-function*
             (lambda (req on-event)
               (declare (ignore req))
               (enchiridion.llm:parse-sse-text trunc-sse on-event)))
           (backend (enchiridion.llm:openai-responses-backend :api-key "sk-test" :model "gpt-6.2-sol")))
      (ok (handler-case
              (progn (enchiridion.llm:complete backend (list (enchiridion.llm:user-message "hi"))) nil)
            (enchiridion.errors:transport-error () t))))
    ;; response.incomplete with max_output_tokens maps stop-reason to "length" for T2 deriver.
    (let* ((inc-sse (format nil "event: response.incomplete~%data: {\"type\":\"response.incomplete\",\"response\":{\"model\":\"gpt-6.2-sol\",\"status\":\"incomplete\",\"incomplete_details\":{\"reason\":\"max_output_tokens\"}}}~%~%"))
           (enchiridion.llm:*http-post-sse-function*
             (lambda (req on-event)
               (declare (ignore req))
               (enchiridion.llm:parse-sse-text inc-sse on-event)))
           (backend (enchiridion.llm:openai-responses-backend :api-key "sk-test" :model "gpt-6.2-sol"))
           (res (enchiridion.llm:complete backend (list (enchiridion.llm:user-message "hi")))))
      (ok (string= "length" (enchiridion.llm:completion-stop-reason res))))))
