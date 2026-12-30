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

(deftest oauth-per-provider-locks-do-not-block-unrelated-providers
  (testing "a slow network refresh for provider A does not block cached token access for provider B"
    (let* ((tmp-path (merge-pathnames
                      (format nil "oauth-lock-test-~D.json" (random 1000000))
                      (uiop:ensure-directory-pathname (enchiridion.compat:temp-directory))))
           (enchiridion.llm:*oauth-store-path* tmp-path)
           (enchiridion.llm:*oauth-token-cache* (make-hash-table :test #'eq))
           (enchiridion.llm::*oauth-provider-locks* (make-hash-table :test #'eq))
           (enchiridion.llm:*oauth-clock* (lambda () 5000))
           (in-refresh (bordeaux-threads:make-semaphore :name "oauth-in-refresh"))
           (release-refresh (bordeaux-threads:make-semaphore :name "oauth-release-refresh"))
           (refresh-calls 0)
           (enchiridion.llm::*http-post-function*
             (lambda (req)
               (declare (ignore req))
               (incf refresh-calls)
               (bordeaux-threads:signal-semaphore in-refresh)
               (bordeaux-threads:wait-on-semaphore release-refresh :timeout 5)
               "{\"access_token\":\"refreshed-a\",\"refresh_token\":\"ra2\",\"expires_in\":3600}")))
      (enchiridion.llm:register-oauth-provider
       :test-oauth-a
       :name "Test OAuth A"
       :token-url "https://example.invalid/token-a"
       :client-id "cid-a")
      (enchiridion.llm:register-oauth-provider
       :test-oauth-b
       :name "Test OAuth B"
       :token-url "https://example.invalid/token-b"
       :client-id "cid-b")
      (unwind-protect
           (progn
             (enchiridion.llm:oauth-save-token
              :test-oauth-a
              (list :access-token "expired-a" :refresh-token "ra1" :expires-at 4900))
             (enchiridion.llm:oauth-save-token
              :test-oauth-b
              (list :access-token "fresh-b" :refresh-token "rb1" :expires-at 9000))
             (let* ((a-result nil)
                    (cache enchiridion.llm:*oauth-token-cache*)
                    (plocks enchiridion.llm::*oauth-provider-locks*)
                    (clock enchiridion.llm:*oauth-clock*)
                    (post-fn enchiridion.llm::*http-post-function*)
                    (a-thread (bordeaux-threads:make-thread
                               (lambda ()
                                 (let ((enchiridion.llm:*oauth-store-path* tmp-path)
                                       (enchiridion.llm:*oauth-token-cache* cache)
                                       (enchiridion.llm::*oauth-provider-locks* plocks)
                                       (enchiridion.llm:*oauth-clock* clock)
                                       (enchiridion.llm::*http-post-function* post-fn))
                                   (setf a-result (enchiridion.llm:oauth-access-token :test-oauth-a))))
                               :name "test-oauth-a-refresh")))
               (ok (bordeaux-threads:wait-on-semaphore in-refresh :timeout 2))
               ;; Provider B must return immediately while provider A is mid-refresh.
               (ok (string= "fresh-b" (enchiridion.llm:oauth-access-token :test-oauth-b)))
               (bordeaux-threads:signal-semaphore release-refresh)
               (bordeaux-threads:join-thread a-thread)
               (ok (string= "refreshed-a" a-result))
               (ok (= 1 refresh-calls))))
        (remhash :test-oauth-a enchiridion.llm::*oauth-providers*)
        (remhash :test-oauth-b enchiridion.llm::*oauth-providers*)
        (ignore-errors (delete-file tmp-path))))))

(deftest oauth-login-handles-busy-port-and-validates-headless-paste
  (testing "busy callback port falls back cleanly without raw socket error and reports actionable detail on EOF"
    (let* ((tmp-path (merge-pathnames
                      (format nil "oauth-busy-test-~D.json" (random 1000000))
                      (uiop:ensure-directory-pathname (enchiridion.compat:temp-directory))))
           (enchiridion.llm:*oauth-store-path* tmp-path)
           (enchiridion.llm:*oauth-token-cache* (make-hash-table :test #'eq))
           (enchiridion.llm::*oauth-acceptor-starter*
             (lambda (acc)
               (declare (ignore acc))
               (error "Address already in use")))
           (output nil)
           (caught nil))
      (enchiridion.llm:register-oauth-provider
       :test-oauth-busy
       :name "Test Busy"
       :authorize-url "https://example.invalid/auth"
       :token-url "https://example.invalid/token"
       :client-id "cid-busy"
       :redirect-uri "http://127.0.0.1:1455/auth/callback")
      (unwind-protect
           (progn
             (setf output
                   (with-output-to-string (*standard-output*)
                     (with-input-from-string (*standard-input*
                                              (format nil "not-a-callback~%http://127.0.0.1:1455/auth/callback?code=&state=bad~%"))
                       (setf caught
                             (handler-case
                                 (progn (enchiridion.llm:oauth-login :test-oauth-busy :timeout-seconds 5) nil)
                               (enchiridion.errors:backend-error (c) c))))))
             (ok caught)
             (ok (search "1455" (enchiridion.errors:error-detail caught)))
             ;; Must never print "Sign-in complete!" when no valid authorization code was captured.
             (ng (search "Sign-in complete!" output))
             (ok (search "No authorization code found" output)))
        (remhash :test-oauth-busy enchiridion.llm::*oauth-providers*)
        (ignore-errors (delete-file tmp-path))))))
