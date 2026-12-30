;;;; router-test.lsp --- Unit tests for strict-failover multi-model router.

(defpackage #:enchiridion-router-test
  (:use #:cl)
  (:import-from #:rove #:deftest #:ok #:ng #:testing))

(in-package #:enchiridion-router-test)

(defstruct stub-backend
  (name "stub" :type string)
  (fn nil :type function))

(defmethod enchiridion.llm:backend-name ((b stub-backend))
  (stub-backend-name b))

(defmethod enchiridion.llm:model-capabilities ((b stub-backend))
  '(:tools t :streaming t :cache t :cache-breakpoints nil))

(defmethod enchiridion.llm:complete ((b stub-backend) messages &key model tools budget)
  (declare (ignore budget))
  (funcall (stub-backend-fn b) messages model tools))

(deftest parse-model-targets-shapes
  (testing "accepts nil, string, provider/model string, plist, and ordered lists"
    (ok (null (enchiridion.llm:parse-model-targets nil :openai '(:openai :anthropic))))
    (let ((one (enchiridion.llm:parse-model-targets "gpt-5" :openai '(:openai :anthropic))))
      (ok (= 1 (length one)))
      (ok (eq :openai (enchiridion.llm:model-target-provider (first one))))
      (ok (string= "gpt-5" (enchiridion.llm:model-target-model (first one)))))
    (let ((split (enchiridion.llm:parse-model-targets
                  "anthropic/claude-sonnet-5-5" :openai '(:openai :anthropic))))
      (ok (= 1 (length split)))
      (ok (eq :anthropic (enchiridion.llm:model-target-provider (first split))))
      (ok (string= "claude-sonnet-5-5" (enchiridion.llm:model-target-model (first split)))))
    (let ((chain (enchiridion.llm:parse-model-targets
                  '((:provider :openai :model "gpt-6" :effort "high")
                    "anthropic/claude-sonnet-5-5"
                    "fallback-local")
                  :opencode '(:openai :anthropic :opencode))))
      (ok (= 3 (length chain)))
      (ok (eq :openai (enchiridion.llm:model-target-provider (first chain))))
      (ok (string= "high" (enchiridion.llm:model-target-effort (first chain))))
      (ok (eq :anthropic (enchiridion.llm:model-target-provider (second chain))))
      (ok (eq :opencode (enchiridion.llm:model-target-provider (third chain)))))))

(deftest router-strict-failover-and-cooldown
  (testing "fails over on rate-limit-error, cools down failed target, and recovers after cooldown"
    (let* ((now 1000)
           (calls '())
           (b1 (make-stub-backend
                :name "p1"
                :fn (lambda (msgs model tools)
                      (declare (ignore msgs tools))
                      (push (list :p1 model enchiridion.llm:*http-retries-override*) calls)
                      (if (< now 1050)
                          (error 'enchiridion.errors:rate-limit-error
                                 :status 429 :retry-after 60 :quota-exhausted-p t
                                 :provider-code "subscription_sharing_usage_limit_exceeded"
                                 :detail "limit reached")
                          (enchiridion.llm::%make-completion :text "from-p1" :model model)))))
           (b2 (make-stub-backend
                :name "p2"
                :fn (lambda (msgs model tools)
                      (declare (ignore msgs tools))
                      (push (list :p2 model enchiridion.llm:*http-retries-override*) calls)
                      (enchiridion.llm::%make-completion :text "from-p2" :model model))))
           (router (enchiridion.llm:make-router-backend
                    :default-provider-id :p1
                    :default-backend b1
                    :backends (list :p1 b1 :p2 b2)
                    :clock (lambda () now)))
           (targets '((:provider :p1 :model "m1")
                      (:provider :p2 :model "m2"))))
      ;; First call: p1 fails with 429 (with retries overridden to 0), p2 answers.
      (let ((res (enchiridion.llm:complete
                  router (list (enchiridion.llm:user-message "hi")) :model targets)))
        (ok (string= "from-p2" (enchiridion.llm:completion-text res)))
        (ok (equal '((:p2 "m2" nil) (:p1 "m1" 0)) calls)))
      ;; Second call within cooldown: p1 is skipped completely, p2 answers immediately.
      (setf calls '() now 1030)
      (let ((res (enchiridion.llm:complete
                  router (list (enchiridion.llm:user-message "hi again")) :model targets)))
        (ok (string= "from-p2" (enchiridion.llm:completion-text res)))
        (ok (equal '((:p2 "m2" nil)) calls)))
      ;; Third call after cooldown expires: strict priority returns to p1.
      (setf calls '() now 1061)
      (let ((res (enchiridion.llm:complete
                  router (list (enchiridion.llm:user-message "back")) :model targets)))
        (ok (string= "from-p1" (enchiridion.llm:completion-text res)))
        (ok (equal '((:p1 "m1" 0)) calls))))))

(deftest router-mid-turn-strips-foreign-tool-reasoning
  (testing "rotating mid-turn to a different provider strips foreign tool-reasoning"
    (let* ((seen-reasoning :unset)
           (round 0)
           (b1 (make-stub-backend
                :name "p1"
                :fn (lambda (msgs model tools)
                      (declare (ignore msgs tools))
                      (incf round)
                      (if (= round 1)
                          (enchiridion.llm::%make-completion
                           :text "" :model model :tool-reasoning "p1-thought-blob"
                           :tool-calls (list (enchiridion.llm:make-tool-call
                                              :id "c1" :name "echo" :arguments "{}")))
                          (error 'enchiridion.errors:rate-limit-error
                                 :status 429 :retry-after 30 :detail "429")))))
           (b2 (make-stub-backend
                :name "p2"
                :fn (lambda (msgs model tools)
                      (declare (ignore tools))
                      (setf seen-reasoning
                            (some #'enchiridion.llm::message-tool-reasoning msgs))
                      (enchiridion.llm::%make-completion :text "done" :model model))))
           (router (enchiridion.llm:make-router-backend
                    :default-provider-id :p1 :default-backend b1
                    :backends (list :p1 b1 :p2 b2)))
           (targets '((:provider :p1 :model "m1") (:provider :p2 :model "m2"))))
      (let* ((c1 (enchiridion.llm:complete
                  router (list (enchiridion.llm:user-message "go")) :model targets))
             (tm (enchiridion.llm:take-completion-tool-message c1))
             (c2 (enchiridion.llm:complete
                  router (list (enchiridion.llm:user-message "go")
                               tm
                               (enchiridion.llm:tool-message "ok" "c1"))
                  :model targets)))
        (ok (string= "done" (enchiridion.llm:completion-text c2)))
        (ok (null seen-reasoning))))))

(deftest router-proactive-quota-check-skips-exhausted-provider
  (testing "proactive quota check skips provider before calling it"
    (let* ((called-p1 nil)
           (now 2000)
           (b1 (make-stub-backend
                :name "p1"
                :fn (lambda (msgs model tools)
                      (declare (ignore msgs model tools))
                      (setf called-p1 t)
                      (enchiridion.llm::%make-completion :text "p1" :model "m1"))))
           (b2 (make-stub-backend
                :name "p2"
                :fn (lambda (msgs model tools)
                      (declare (ignore msgs model tools))
                      (enchiridion.llm::%make-completion :text "p2" :model "m2"))))
           (router (enchiridion.llm:make-router-backend
                    :default-provider-id :p1 :default-backend b1
                    :backends (list :p1 b1 :p2 b2)
                    :clock (lambda () now))))
      (unwind-protect
           (progn
             (enchiridion.llm:router-register-proactive-check
              :p1 (lambda (model ts)
                    (declare (ignore model))
                    (+ ts 120)))
             (let ((res (enchiridion.llm:complete
                         router (list (enchiridion.llm:user-message "hi"))
                         :model '((:provider :p1 :model "m1")
                                  (:provider :p2 :model "m2")))))
               (ng called-p1)
               (ok (string= "p2" (enchiridion.llm:completion-text res)))))
        (enchiridion.llm:router-register-proactive-check :p1 nil)))))

(deftest router-lazy-provider-resolution-without-max-tokens-override
  (testing "resolving a secondary provider lazily succeeds when router max-tokens override is NIL"
    (let* ((config '(:llm
                     (:provider :opencode)
                     (:model-primary
                      ((:provider :antigravity :model "gemini-4-neon")
                       (:provider :opencode :model "muse-ember-1.1")))))
           (router (enchiridion.llm:resolve-backend :config config :api-key "k")))
      (ok (enchiridion.llm:router-backend-p router))
      (let ((acp (enchiridion.llm::router-resolve-provider-backend router :antigravity)))
        (ok acp)
        (ok (search "antigravity-acp" (enchiridion.llm:backend-name acp)))))))

(deftest router-fails-over-on-auth-configuration-error
  (testing "fails over to fallback target when primary raises configuration-error (e.g. not signed in)"
    (let* ((b1 (make-stub-backend
                :name "p1"
                :fn (lambda (msgs model tools)
                      (declare (ignore msgs model tools))
                      (error 'enchiridion.errors:configuration-error
                             :key :oauth :detail "Not signed in"))))
           (b2 (make-stub-backend
                :name "p2"
                :fn (lambda (msgs model tools)
                      (declare (ignore msgs tools))
                      (enchiridion.llm::%make-completion :text "fallback-ok" :model model))))
           (router (enchiridion.llm:make-router-backend
                    :default-provider-id :p1 :default-backend b1
                    :backends (list :p1 b1 :p2 b2)))
           (res (enchiridion.llm:complete
                 router (list (enchiridion.llm:user-message "hi"))
                 :model '((:provider :p1 :model "m1") (:provider :p2 :model "m2")))))
      (ok (string= "fallback-ok" (enchiridion.llm:completion-text res))))))

(deftest router-resamples-clock-across-failover-attempts
  (testing "secondary target whose cooldown expires during primary attempt is used on failover"
    (let* ((now 1000)
           (b1 (make-stub-backend
                :name "p1"
                :fn (lambda (msgs model tools)
                      (declare (ignore msgs model tools))
                      ;; Simulate primary taking 120s before failing; p2's cooldown expires at 1050.
                      (incf now 120)
                      (error 'enchiridion.errors:transport-error :detail "primary failed"))))
           (b2 (make-stub-backend
                :name "p2"
                :fn (lambda (msgs model tools)
                      (declare (ignore msgs tools))
                      (enchiridion.llm::%make-completion :text "recovered-on-p2" :model model))))
           (router (enchiridion.llm:make-router-backend
                    :default-provider-id :p1 :default-backend b1
                    :backends (list :p1 b1 :p2 b2)
                    :clock (lambda () now))))
      ;; Put p2 in cooldown until t=1050 (unavailable when loop starts at t=1000).
      (enchiridion.llm:router-record-cooldown router :p2 "m2" 50)
      (let ((res (enchiridion.llm:complete
                  router (list (enchiridion.llm:user-message "hi"))
                  :model '((:provider :p1 :model "m1") (:provider :p2 :model "m2")))))
        (ok (string= "recovered-on-p2" (enchiridion.llm:completion-text res)))))))
