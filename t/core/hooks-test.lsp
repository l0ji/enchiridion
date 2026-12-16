(defpackage #:enchiridion-hooks-test
  (:use #:cl)
  (:import-from #:rove #:deftest #:ok #:ng #:testing)
  (:export #:run))

(in-package #:enchiridion-hooks-test)

(defstruct (hook-test-backend (:constructor make-hook-test-backend))
  (calls 0 :type integer)
  (replies '() :type list)
  (seen-user-texts '() :type list))

(defmethod enchiridion.llm:complete ((backend hook-test-backend) messages
                                     &key model tools budget)
  (declare (ignore model tools budget))
  (incf (hook-test-backend-calls backend))
  (dolist (m messages)
    (when (string-equal "user" (string (enchiridion.llm:message-role m)))
      (push (enchiridion.llm:message-content m)
            (hook-test-backend-seen-user-texts backend))))
  (let ((next (pop (hook-test-backend-replies backend))))
    (or next
        (enchiridion.llm::%make-completion
         :text "done"
         :model "fake-model"
         :input-tokens 5
         :output-tokens 2))))

(defmethod enchiridion.llm:model-capabilities ((backend hook-test-backend))
  (declare (ignore backend))
  '(:tools t))

(defmethod enchiridion.llm:backend-name ((backend hook-test-backend))
  (declare (ignore backend))
  "hook-test")

(deftest hook-priority-isolation-and-generation-cleanup ()
  (enchiridion.hooks:clear-hooks)
  (unwind-protect
       (progn
         (enchiridion.hooks:register-hook
          "b-second" :pre-turn
          (lambda (payload state)
            (declare (ignore state))
            (list* :trace (append (getf payload :trace) '("b")) payload))
          :priority 20 :generation 1)
         (enchiridion.hooks:register-hook
          "a-first" :pre-turn
          (lambda (payload state)
            (declare (ignore state))
            (list* :trace (append (getf payload :trace) '("a")) payload))
          :priority 10 :generation 0)
         (enchiridion.hooks:register-hook
          "bad-hook" :pre-turn
          (lambda (payload state)
            (declare (ignore payload state))
            (error "boom"))
          :priority 15 :generation 1)
         (let ((out (enchiridion.hooks:run-hooks :pre-turn '(:trace nil))))
           (ok (equal '("a" "b") (getf out :trace))))
         (enchiridion.hooks:discard-hook-generation 1)
         (ok (= 1 (length (enchiridion.hooks:list-hooks))))
         (ok (string= "a-first"
                      (enchiridion.hooks:hook-name
                       (first (enchiridion.hooks:list-hooks))))))
    (enchiridion.hooks:clear-hooks)))

(deftest hooks-integrate-with-kernel-episode-state-and-pre-stop ()
  (enchiridion.hooks:clear-hooks)
  (enchiridion.tools:clear-registry)
  (unwind-protect
       (progn
         (enchiridion.tools:define-tool "ping"
           :description "Return pong"
           :schema (:object :properties ())
           :handler (lambda (args) (declare (ignore args)) "pong"))
         (enchiridion.hooks:register-hook
          "pre-turn-tag" :pre-turn
          (lambda (payload state)
            (declare (ignore state))
            (list* :user-text (format nil "~A [tagged]" (getf payload :user-text))
                   payload)))
         (enchiridion.hooks:register-hook
          "post-tool-note" :post-tool
          (lambda (payload state)
            (declare (ignore state))
            (enchiridion.hooks:episode-state-set "saw-ping" t)
            (list* :result (format nil "~A!" (getf payload :result)) payload)))
         (enchiridion.hooks:register-hook
          "pre-stop-check" :pre-stop
          (lambda (payload state)
            (declare (ignore payload state))
            (unless (enchiridion.hooks:episode-state-get "verified")
              (enchiridion.hooks:episode-state-set "verified" t)
              (list :continue-prompt "Please verify once before stopping."))))
         (let* ((backend (make-hook-test-backend
                          :replies
                          (list
                           (enchiridion.llm::%make-completion
                            :text ""
                            :model "fake-model"
                            :tool-calls (list (enchiridion.llm:make-tool-call
                                               :id "c1" :name "ping" :arguments "{}"))
                            :input-tokens 5 :output-tokens 2)
                           (enchiridion.llm::%make-completion
                            :text "initial answer"
                            :model "fake-model"
                            :input-tokens 5 :output-tokens 2)
                           (enchiridion.llm::%make-completion
                            :text "verified final"
                            :model "fake-model"
                            :input-tokens 5 :output-tokens 2))))
                (agent (enchiridion.kernel:make-agent
                        :name "hook-agent"
                        :backend backend
                        :blocks (list (enchiridion.memory:make-block
                                       :label :persona :text "You are a test.")))))
           (multiple-value-bind (completion proposal silent-p work)
               (enchiridion.kernel:run-turn agent "hello" :model "fake-model")
             (declare (ignore proposal silent-p work))
             (ok (= 3 (hook-test-backend-calls backend)))
             (ok (string= "verified final" (enchiridion.llm:completion-text completion)))
             (ok (some (lambda (txt) (search "[tagged]" txt))
                       (hook-test-backend-seen-user-texts backend))))))
    (enchiridion.hooks:clear-hooks)
    (enchiridion.tools:clear-registry)))

(deftest pre-turn-partial-plist-and-post-tool-effective-args ()
  (enchiridion.hooks:clear-hooks)
  (enchiridion.tools:clear-registry)
  (unwind-protect
       (let ((post-saw-args nil))
         (enchiridion.tools:define-tool "echo-arg"
           :description "Echo v"
           :schema (:object :properties ((:v :string)))
           :handler (lambda (args) (or (gethash "v" args) "")))
         ;; :pre-turn returning a partial plist without :user-text must not clobber user-text.
         (enchiridion.hooks:register-hook
          "partial-pre-turn" :pre-turn
          (lambda (payload state)
            (declare (ignore payload state))
            '(:extra t)))
         (enchiridion.hooks:register-hook
          "rewrite-args" :pre-tool
          (lambda (payload state)
            (declare (ignore state))
            (list* :arguments "{\"v\":\"rewritten\"}" payload)))
         (enchiridion.hooks:register-hook
          "inspect-post" :post-tool
          (lambda (payload state)
            (declare (ignore state))
            (setf post-saw-args (getf payload :arguments))
            (list :result "override-result" :failed nil)))
         (let* ((backend (make-hook-test-backend
                          :replies
                          (list
                           (enchiridion.llm::%make-completion
                            :text "" :model "fake-model"
                            :tool-calls (list (enchiridion.llm:make-tool-call
                                               :id "c1" :name "echo-arg"
                                               :arguments "{\"v\":\"orig\"}"))
                            :input-tokens 5 :output-tokens 2)
                           (enchiridion.llm::%make-completion
                            :text "all-good" :model "fake-model"
                            :input-tokens 5 :output-tokens 2))))
                (agent (enchiridion.kernel:make-agent
                        :name "hook-agent-2"
                        :backend backend
                        :blocks (list (enchiridion.memory:make-block
                                       :label :persona :text "You are a test.")))))
           (enchiridion.kernel:run-turn agent "keep-me" :model "fake-model")
           (ok (some (lambda (txt) (search "keep-me" txt))
                     (hook-test-backend-seen-user-texts backend)))
           (ok (string= "{\"v\":\"rewritten\"}" post-saw-args)))
         ;; enable-hook / disable-hook toggle under lock.
         (ok (enchiridion.hooks:disable-hook "partial-pre-turn"))
         (ng (enchiridion.hooks:hook-enabled-p (enchiridion.hooks:find-hook "partial-pre-turn")))
         (ok (enchiridion.hooks:enable-hook "partial-pre-turn"))
         (ok (enchiridion.hooks:hook-enabled-p (enchiridion.hooks:find-hook "partial-pre-turn"))))
    (enchiridion.hooks:clear-hooks)
    (enchiridion.tools:clear-registry)))

(defun run ()
  (rove:run-suite *package*))
