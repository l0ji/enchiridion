;;;; oauth-test.lsp --- Unit tests for modular OAuth engine and ChatGPT SIWC registration.

(defpackage #:enchiridion-oauth-test
  (:use #:cl)
  (:import-from #:rove #:deftest #:ok #:ng #:testing))

(in-package #:enchiridion-oauth-test)

(deftest pkce-and-authorize-url
  (testing "generates RFC 7636 S256 PKCE pairs and OpenAI SIWC authorize URLs"
    (multiple-value-bind (verifier challenge) (enchiridion.llm:generate-pkce-pair)
      (ok (stringp verifier))
      (ok (plusp (length verifier)))
      (ok (string= challenge (enchiridion.llm:pkce-s256-challenge verifier)))
      (ng (find #\= challenge)))
    (let* ((spec (enchiridion.llm:find-oauth-provider :openai-chatgpt))
           (url (enchiridion.llm:oauth-authorize-url
                 spec :state "st123" :nonce "n789" :code-challenge "ch456"
                      :host-id "host-abc")))
      (ok spec)
      (ok (search "https://auth.openai.com/api/accounts/authorize?" url))
      (ok (search "client_id=dynamic_agent_client" url))
      (ok (search "ext_agent_host_id=host-abc" url))
      (ok (search "agent_name_hint=Enchiridion" url))
      (ok (search "nonce=n789" url))
      (ok (search "code_challenge=ch456" url))
      (ok (search "code_challenge_method=S256" url))
      (ok (search "chatgpt.tokens.use.direct" url))
      (ok (search "resource=https%3A%2F%2Fapi.openai.com%2Fv1" url)))))

(deftest oauth-store-refresh-and-auth-signer
  (testing "persists tokens, refreshes expired ones, scrubs secrets, and signs requests"
    (let* ((tmp-path (merge-pathnames
                      (format nil "enchiridion-oauth-test-~D.json" (random 1000000))
                      (uiop:ensure-directory-pathname (enchiridion.compat:temp-directory))))
           (now 5000)
           (refresh-called nil)
           (enchiridion.llm:*oauth-store-path* tmp-path)
           (enchiridion.llm:*oauth-token-cache* (make-hash-table :test #'eq))
           (enchiridion.llm:*oauth-clock* (lambda () now))
           (enchiridion.llm::*http-post-function*
             (lambda (req)
               (declare (ignore req))
               (setf refresh-called t)
               "{\"access_token\":\"fresh-tok-999\",\"refresh_token\":\"ref-2\",\"expires_in\":3600}")))
      (unwind-protect
           (progn
             (enchiridion.llm:oauth-save-token
              :openai-chatgpt
              (list :access-token "initial-tok-111"
                    :refresh-token "ref-1"
                    :expires-at 5500
                    :client-id "dynamic_agent_client"))
             (ok (enchiridion.llm:oauth-token-present-p :openai-chatgpt))
             ;; Active token returned without refresh.
             (ok (string= "initial-tok-111"
                          (enchiridion.llm:oauth-access-token :openai-chatgpt)))
             (ng refresh-called)
             ;; Secret scrubber masks the saved token.
             (ng (search "initial-tok-111"
                         (enchiridion.llm.secrets:scrub "Bearer initial-tok-111")))
             ;; Advance clock into safety margin -> automatic refresh.
             (setf now 5450)
             (ok (string= "fresh-tok-999"
                          (enchiridion.llm:oauth-access-token :openai-chatgpt)))
             (ok refresh-called)
             ;; AUTH-APPLY injects Bearer header for :openai-chatgpt dialect.
             (let* ((dialect (enchiridion.llm:make-dialect-for :openai-chatgpt :protocol :openai))
                    (req (enchiridion.llm:make-http-request :url "https://api.openai.com/v1/responses"))
                    (signed (enchiridion.llm:auth-apply dialect "" req)))
               (ok (string= "Bearer fresh-tok-999"
                            (cdr (assoc :authorization
                                        (enchiridion.llm:http-request-headers signed)
                                        :test #'string-equal)))))
             (enchiridion.llm:oauth-logout :openai-chatgpt)
             (ng (enchiridion.llm:oauth-token-present-p :openai-chatgpt)))
        (ignore-errors (delete-file tmp-path))))))
