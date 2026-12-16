(defpackage #:enchiridion-extensibility-test
  (:use #:cl)
  (:import-from #:rove #:deftest #:ok #:ng #:testing #:signals)
  (:export #:run))

(in-package #:enchiridion-extensibility-test)

(defmacro with-scratch ((dir) &body body)
  `(let ((,dir (uiop:ensure-directory-pathname
                (merge-pathnames
                 (format nil "enchiridion-ext-test-~D/"
                         (random most-positive-fixnum))
                 (uiop:ensure-directory-pathname *default-pathname-defaults*)))))
     (ensure-directories-exist ,dir)
     (unwind-protect (progn ,@body)
       (uiop:delete-directory-tree ,dir :validate t :if-does-not-exist :ignore))))

(deftest lazy-tool-visibility-and-discover-tools
  (testing ":lazy tools are excluded from schema budget until activated via discover-tools"
    (enchiridion.tools:clear-registry)
    (unwind-protect
         (let ((enchiridion.tools:*active-lazy-tools* (make-hash-table :test #'equal)))
           (enchiridion.tools.builtin:register-builtin-tools)
           (enchiridion.tools:register-tool
            (enchiridion.tools:make-tool
             :name "secret-gizmo"
             :description "Special gizmo for quantum debugging"
             :schema '(:object :properties ((:x :string)))
             :visibility :lazy
             :tags '("quantum" "debug")
             :handler (lambda (args)
                        (declare (ignore args))
                        "gizmo-ok")))
           (let ((tokens-before (getf (enchiridion.tools:schema-budget-report) :used))
                 (defs-before (enchiridion.tools:registry-tool-definitions)))
             (ng (find "secret-gizmo" defs-before
                       :key (lambda (d) (gethash "name" d))
                       :test #'string=))
             (let ((found (enchiridion.tools:discover-tools :query "quantum")))
               (ok (= 1 (length found)))
               (ok (string= "secret-gizmo"
                            (enchiridion.tools:tool-name (first found)))))
             (let ((activated-msg (enchiridion.tools.builtin:discover-tools-run
                                   (list :activate "secret-gizmo"))))
               (ok (search "activated secret-gizmo" activated-msg)))
             (let ((tokens-after (getf (enchiridion.tools:schema-budget-report) :used))
                   (defs-after (enchiridion.tools:registry-tool-definitions)))
               (ok (> tokens-after tokens-before))
               (ok (find "secret-gizmo" defs-after
                         :key (lambda (d) (gethash "name" d))
                         :test #'string=)))))
      (enchiridion.tools:clear-registry))))

(deftest multi-hook-and-packaged-plugin-lifecycle
  (testing "define-plugin registers hooks, verifies cleanly, loads packaged dirs, and discards"
    (enchiridion.tools:clear-registry)
    (enchiridion.hooks:clear-hooks)
    (let ((enchiridion.plugin::*plugins* '())
          (enchiridion.plugin:*generation* 0))
      (unwind-protect
           (with-scratch (dir)
             (let ((plugin-path (merge-pathnames "tools/sample-pkg/plugin.lsp" dir)))
               (ensure-directories-exist plugin-path)
               (with-open-file (out plugin-path :direction :output
                                                :if-exists :supersede
                                                :external-format :utf-8)
                 (write-string
                  "(enchiridion.plugin:define-plugin sample-pkg
                     :tool (enchiridion.plugin:tool \"sample-pkg\" \"Sample packaged tool\" (:object :properties ((:v :string))))
                     :handler (lambda (args) (or (gethash \"v\" args) \"ok\"))
                     :visibility :lazy
                     :tags (\"packaged\")
                     :version \"1.0.0\"
                     :depends-on (\"meta\")
                     :evolvable-p nil
                     :hooks (list (list :stage :pre-tool
                                        :priority 10
                                        :fn (lambda (ctx state)
                                              (declare (ignore state))
                                              (list* :hook-ran t ctx)))
                                  (list :post-tool
                                        (lambda (ctx state)
                                          (declare (ignore state))
                                          ctx)
                                        :priority 20))
                     :self-test (lambda () t))"
                  out))
               (let ((manifests (enchiridion.plugin:plugin-manifests (list plugin-path))))
                 (ok (= 1 (length manifests)))
                 (ok (= 2 (getf (first manifests) :hooks-count)))
                 (ok (eq :lazy (getf (first manifests) :visibility)))
                 (ok (equal '("packaged") (getf (first manifests) :tags))))
               (let ((v (enchiridion.plugin:verify-directory dir :generation 1)))
                 (ok (enchiridion.plugin:verify-ok-p v))
                 ;; Verification must not leak hooks into live registry.
                 (ok (null (enchiridion.hooks:list-hooks))))
               (let ((res (enchiridion.plugin:load-generation dir :generation 1)))
                 (ok (enchiridion.plugin:generation-result-ok-p res))
                 (ok (enchiridion.tools:find-tool "sample-pkg"))
                 (ok (eq :lazy (enchiridion.tools:tool-visibility
                                (enchiridion.tools:find-tool "sample-pkg"))))
                 (ok (= 1 (length (enchiridion.hooks:list-hooks :stage :pre-tool))))
                 (ok (= 1 (length (enchiridion.hooks:list-hooks :stage :post-tool))))
                 (let ((out (enchiridion.hooks:run-hooks :pre-tool '(:name "sample-pkg"))))
                   (ok (eq t (getf out :hook-ran))))
                 (enchiridion.plugin:discard-generation 1)
                 (ng (enchiridion.tools:find-tool "sample-pkg"))
                 (ok (null (enchiridion.hooks:list-hooks :stage :pre-tool)))
                 (ok (null (enchiridion.hooks:list-hooks :stage :post-tool))))))
        (enchiridion.tools:clear-registry)
        (enchiridion.hooks:clear-hooks)))))

(deftest invoke-tool-depth-and-subagent-plugin
  (testing "invoke-tool enforces depth cap and define-subagent-plugin invokes runner"
    (enchiridion.tools:clear-registry)
    (unwind-protect
         (progn
           (enchiridion.tools:define-tool "recurse-self"
             :description "Recurses via invoke-tool"
             :schema (:object :properties ())
             :handler (lambda (args)
                        (declare (ignore args))
                        (enchiridion.plugin:invoke-tool "recurse-self" nil)))
           (ok (signals (enchiridion.plugin:invoke-tool "recurse-self" nil)
                        'enchiridion.errors:tool-error))
           (let ((seen nil)
                 (enchiridion.plugin:*subagent-runner*
                   (lambda (sys input &key tools max-rounds model)
                     (declare (ignore tools max-rounds model))
                     (format nil "~A|~A" sys input))))
             (enchiridion.plugin:define-subagent-plugin helper-sub
               :description "Helper subagent"
               :system-prompt "Be terse"
               :tags ("subagent"))
             (let ((tool (enchiridion.tools:find-tool "helper-sub")))
               (ok tool)
               (ok (eq :lazy (enchiridion.tools:tool-visibility tool)))
               (setf seen (enchiridion.tools:dispatch
                           "helper-sub" (list :input "ping")))
               (ok (string= "Be terse|ping" seen)))))
      (enchiridion.tools:clear-registry))))

(deftest tool-friction-and-repeated-chains-and-meta-skill
  (testing "detect-tool-friction, detect-repeated-tool-chains, and skills/meta-evolve.md"
    (with-scratch (dir)
      (let ((store (enchiridion.memory.store:open-store
                    :path (merge-pathnames "memory.db" dir))))
        (unwind-protect
             (progn
               (dotimes (i 3)
                 (enchiridion.memory.store:record-turn
                  store :session "s1" :role "tool" :name "flaky-tool"
                  :body (format nil "error: failure ~D" i)))
               (loop repeat 2 do
                 (dolist (tname '("glob" "read-file" "edit-file"))
                   (enchiridion.memory.store:record-turn
                    store :session "s2" :role "tool" :name tname :body "ok")))
               (let ((friction (enchiridion.kernel:detect-tool-friction store :min-failures 3))
                     (chains (enchiridion.kernel:detect-repeated-tool-chains store :min-length 3 :min-occurrences 2)))
                 (ok (= 1 (length friction)))
                 (ok (string= "flaky-tool" (getf (first friction) :tool)))
                 (ok (= 3 (getf (first friction) :failures)))
                 (ok (plusp (length (enchiridion.memory:sim-attempts store))))
                 (ok (= 1 (length chains)))
                 (ok (equal '("glob" "read-file" "edit-file")
                            (getf (first chains) :chain)))
                 (ok (= 2 (getf (first chains) :count)))))
          (ignore-errors (enchiridion.memory.store:close-store store))))
      (ok (member "skills/meta-evolve.md" (enchiridion.memory:seed-file-names)
                  :test #'string=)))))

(defstruct (subagent-stub-backend (:constructor make-subagent-stub-backend))
  (replies '() :type list)
  (seen-tools '() :type list)
  (seen-systems '() :type list))

(defmethod enchiridion.llm:complete ((backend subagent-stub-backend) messages
                                     &key model tools budget)
  (declare (ignore model budget))
  (push (mapcar (lambda (d) (gethash "name" d)) tools)
        (subagent-stub-backend-seen-tools backend))
  (let ((sys (find-if (lambda (m)
                        (string-equal "system" (string (enchiridion.llm:message-role m))))
                      messages)))
    (when sys
      (push (enchiridion.llm:message-content sys)
            (subagent-stub-backend-seen-systems backend))))
  (or (pop (subagent-stub-backend-replies backend))
      (enchiridion.llm::%make-completion
       :text "stub-done" :model "stub" :input-tokens 1 :output-tokens 1)))

(defmethod enchiridion.llm:model-capabilities ((backend subagent-stub-backend))
  (declare (ignore backend))
  '(:tools t))

(defmethod enchiridion.llm:backend-name ((backend subagent-stub-backend))
  (declare (ignore backend))
  "subagent-stub")

(deftest default-subagent-runner-scoping-and-depth-limit
  (testing "default-subagent-runner compiles system-prompt block, scopes tools, and caps recursion depth"
    (enchiridion.tools:clear-registry)
    (unwind-protect
         (progn
           (enchiridion.tools:define-tool "allowed-tool"
             :description "Allowed"
             :schema (:object :properties ())
             :tags '("scoped")
             :handler (lambda (args) (declare (ignore args)) "allowed-ok"))
           (enchiridion.tools:define-tool "forbidden-tool"
             :description "Forbidden"
             :schema (:object :properties ())
             :handler (lambda (args) (declare (ignore args)) "forbidden-ran"))
           (enchiridion.plugin:define-subagent-plugin scoped-sub
             :description "Scoped subagent"
             :system-prompt "You are a specialized reviewer."
             :tools ("allowed-tool")
             :visibility :pinned
             :tags '("sub"))
           ;; Quoted tags on define-tool and define-subagent-plugin work with discover-tools.
           (ok (= 1 (length (enchiridion.tools:discover-tools :tag "scoped"))))
           (ok (= 1 (length (enchiridion.tools:discover-tools :tag "sub"))))
           (let* ((backend (make-subagent-stub-backend
                            :replies
                            (list
                             ;; Parent calls scoped-sub.
                             (enchiridion.llm::%make-completion
                              :text "" :model "stub" :input-tokens 1 :output-tokens 1
                              :tool-calls (list (enchiridion.llm:make-tool-call
                                                 :id "p1" :name "scoped-sub"
                                                 :arguments "{\"input\":\"check\"}")))
                             ;; Child tries forbidden-tool and allowed-tool.
                             (enchiridion.llm::%make-completion
                              :text "" :model "stub" :input-tokens 1 :output-tokens 1
                              :tool-calls (list (enchiridion.llm:make-tool-call
                                                 :id "c1" :name "forbidden-tool"
                                                 :arguments "{}")
                                                (enchiridion.llm:make-tool-call
                                                 :id "c2" :name "allowed-tool"
                                                 :arguments "{}")))
                             ;; Child finishes.
                             (enchiridion.llm::%make-completion
                              :text "child-done" :model "stub" :input-tokens 1 :output-tokens 1)
                             ;; Parent finishes.
                             (enchiridion.llm::%make-completion
                              :text "parent-done" :model "stub" :input-tokens 1 :output-tokens 1))))
                  (agent (enchiridion.kernel:make-agent
                          :name "parent"
                          :backend backend
                          :blocks (list (enchiridion.memory:make-block
                                         :label :persona :text "Parent persona."))
                          :tools-p t :tool-rounds 4)))
             (let ((completion (enchiridion.kernel:run-turn agent "run subagent" :model "stub")))
               (ok (string= "parent-done" (enchiridion.llm:completion-text completion)))
               ;; Child saw only allowed-tool in its tool definitions.
               (let ((child-tools (second (reverse (subagent-stub-backend-seen-tools backend)))))
                 (ok (equal '("allowed-tool") child-tools)))
               ;; Child system prompt contained the custom system-prompt block text.
               (ok (some (lambda (sys) (search "specialized reviewer" sys))
                         (subagent-stub-backend-seen-systems backend)))))
           ;; Recursion depth cap is enforced.
           (let* ((backend (make-subagent-stub-backend))
                  (agent (enchiridion.kernel:make-agent
                          :name "depth-parent"
                          :backend backend
                          :blocks (list (enchiridion.memory:make-block
                                         :label :persona :text "Depth test."))
                          :tools-p t))
                  (enchiridion.kernel::*current-turn-agent* agent)
                  (enchiridion.kernel::*subagent-depth* enchiridion.kernel::+max-subagent-depth+))
             (ok (signals (enchiridion.kernel::default-subagent-runner "sys" "hi")
                          'enchiridion.errors:tool-error))))
      (enchiridion.tools:clear-registry))))

(deftest lazy-tool-activation-enforces-schema-budget-and-does-not-mutate-nil
  (testing "activate-tool refuses over-budget lazy tools without polluting *active-lazy-tools*"
    (enchiridion.tools:clear-registry)
    (unwind-protect
         (progn
           (enchiridion.tools:register-tool
            (enchiridion.tools:make-tool
             :name "huge-lazy"
             :description "Very large schema tool"
             :schema '(:object :properties
                       ((:alpha :string) (:beta :string) (:gamma :string)
                        (:delta :string) (:epsilon :string)))
             :visibility :lazy
             :handler (lambda (args) (declare (ignore args)) "ok")))
           ;; When *active-lazy-tools* is NIL, activate-tool does not mutate the global binding.
           (let ((enchiridion.tools:*active-lazy-tools* nil))
             (ok (null (enchiridion.tools:activate-tool "huge-lazy")))
             (ok (null enchiridion.tools:*active-lazy-tools*)))
           ;; When activating would exceed *schema-budget*, activate-tool signals tool-error
           ;; and leaves *active-lazy-tools* clean so registry-tool-definitions still succeeds.
           (let ((enchiridion.tools:*active-lazy-tools* (make-hash-table :test #'equal))
                 (enchiridion.tools:*schema-budget* 1))
             (ok (signals (enchiridion.tools:activate-tool "huge-lazy")
                          'enchiridion.errors:tool-error))
             (ok (zerop (hash-table-count enchiridion.tools:*active-lazy-tools*)))
             (ok (null (enchiridion.tools:registry-tool-definitions)))))
      (enchiridion.tools:clear-registry))))

(deftest subagent-plugin-manifest-extraction
  (testing "plugin-manifests parses define-subagent-plugin forms with visibility and tags"
    (with-scratch (dir)
      (let ((path (merge-pathnames "tools/sub.lsp" dir)))
        (ensure-directories-exist path)
        (with-open-file (out path :direction :output :if-exists :supersede :external-format :utf-8)
          (write-string
           "(enchiridion.plugin:define-subagent-plugin code-audit
              :description \"Audit code changes\"
              :system-prompt \"Be strict.\"
              :tools '(\"read-file\")
              :tags '(\"audit\" \"review\"))"
           out))
        (let ((manifests (enchiridion.plugin:plugin-manifests (list path))))
          (ok (= 1 (length manifests)))
          (let ((m (first manifests)))
            (ok (string= "code-audit" (enchiridion.plugin:manifest-name m)))
            (ok (string= "Audit code changes" (enchiridion.plugin:manifest-description m)))
            (ok (eq :lazy (getf m :visibility)))
            (ok (equal '("audit" "review") (getf m :tags)))
            (ok (= 0 (getf m :hooks-count)))))))))

(defun run ()
  (rove:run-suite *package*))
