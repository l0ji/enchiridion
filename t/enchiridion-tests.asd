;;;; enchiridion-tests.asd --- The test systems.
;;;;
;;;; Two systems, because they run at different times from different places.
;;;; enchiridion-tests is the suite every commit passes.
;;;; enchiridion-tests/property is slower and separate, so a five second check
;;;; does not turn into a five minute one.
;;;;
;;;; The system is named enchiridion-tests because that is what ASDF matches
;;;; against the file name. A secondary system defined here has to be named
;;;; enchiridion-tests/<something>; ASDF says so and means it.
;;;;
;;;; There is no outer module for t. This file already lives in t, so an outer
;;;; module named t would resolve the components to t/t and find nothing.
;;;;
;;;; :default-component-class is on every module for the reason given in
;;;; enchiridion.asd: it is how ASDF 3.3 is told the extension is .lsp.

(defsystem "enchiridion-tests"
  :description "Unit tests for enchiridion"
  :depends-on ("enchiridion" "rove")
  :serial t
  :components
  ((:module "support"
    :serial t
    :default-component-class "cl-source-file.lsp"
    :components
    ((:file "rove-bridge")))
   (:module "core"
    :serial t
    :default-component-class "cl-source-file.lsp"
    :components
    ((:file "errors-test")
     (:file "log-test")
     (:file "compat-test")
     (:file "config-test")
     (:file "startup-test")
     (:file "llm-test")
     ;; The Anthropic wire format. It is a separate file because it is a
     ;; separate wire shape; it loads right after the OpenAI one for the same
     ;; reason the backends do.
     (:file "anthropic-test")
     ;; The provider layer: the quirk profiles, the runtime catalog, the
     ;; provider table, and the vendor-only handlers. One file each, in the
     ;; order the modules they test load.
     (:file "dialect-test")
     (:file "catalog-test")
     (:file "provider-test")
     (:file "router-test")
     (:file "oauth-test")
     (:file "openai-responses-test")
     (:file "mcp-acp-test")
     (:file "aws-sigv4-test")
     (:file "bedrock-test")
     (:file "gcp-oauth-test")
     (:file "vertex-test")
     (:file "blocks-test")
     (:file "store-test")
     (:file "episodic-test")
     (:file "episodic-hooks-test")
     (:file "generation-test")
     (:file "tiers-test")
     (:file "kernel-test")
     (:file "schema-test")
     (:file "registry-test")
     (:file "pipe-test")
     (:file "file-test")
     (:file "reload-test")
     (:file "broker-test")
     (:file "builtin-test")
     (:file "git-test")
     (:file "loader-test")
     (:file "channel-test")
     (:file "cli-test")
     (:file "supervisor-test")
     (:file "tool-loop-test")
     (:file "seed-test")
     (:file "secrets-test")
     (:file "http-test")
     (:file "fluxer-test")
     (:file "discord-test")
     (:file "discord-ops-test")
     (:file "discord-commands-test")
     (:file "media-test")
     (:file "media-history-test")
     (:file "modalities-test")
     (:file "wire-media-test")
     (:file "cli-media-test")
     (:file "http-media-test")
     (:file "fluxer-media-test")
     (:file "kernel-media-test")
     (:file "browser-test")
     (:file "sleep-test")
     (:file "sim-test")
     (:file "hooks-test")
     (:file "belief-canary-test")
     (:file "compaction-tree-test")
     (:file "critic-procedures-audit-test")
     (:file "extensibility-test")
     (:file "connectome-ops-test"))))

  ;; Every suite rove collected is run, and the count is checked first. The
  ;; obvious implementation, (rove:run "enchiridion-tests"), finds nothing
  ;; here, because rove maps source files to packages by .lisp extension and
  ;; this project uses .lsp. It would report success having run nothing.
  :perform
  (test-op (operation component)
    (declare (ignore operation component))
    (finish-output)
    (let ((count (uiop:symbol-call :enchiridion-rove-bridge 'run-suites)))
      (format t "~&enchiridion-tests: ~D tests passed.~%" count)
      (finish-output)))

  ;; The same gate as the core system, for the same three reasons. A test file
  ;; that compiles with a warning is a test file nobody trusts. See
  ;; enchiridion.asd for what each part of the hook is for.
  :around-compile
  (lambda (compile-function)
    (handler-bind ((warning #'error))
      (let ((asdf:*compile-file-warnings-behaviour* :error))
        (with-compilation-unit (:override t)
          (funcall compile-function))))))

(defsystem "enchiridion-tests/property"
  :description "Property tests for enchiridion"
  :depends-on ("enchiridion-tests" "cl-quickcheck")
  :serial t
  :components
  ((:module "property"
    :serial t
    :default-component-class "cl-source-file.lsp"
    :components
    ((:file "seed-property")
     (:file "prompt-property"))))

  :perform
  (test-op (operation component)
    (declare (ignore operation component))
    (finish-output)
    (let ((count (uiop:symbol-call :enchiridion-rove-bridge 'run-suites)))
      (format t "~&enchiridion-tests/property: ~D tests passed.~%" count)
      (finish-output)))

  ;; The same gate as the core system, for the same three reasons. A test file
  ;; that compiles with a warning is a test file nobody trusts. See
  ;; enchiridion.asd for what each part of the hook is for.
  :around-compile
  (lambda (compile-function)
    (handler-bind ((warning #'error))
      (let ((asdf:*compile-file-warnings-behaviour* :error))
        (with-compilation-unit (:override t)
          (funcall compile-function))))))