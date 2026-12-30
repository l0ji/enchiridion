;;;; config-test.lsp --- Reading the operator configuration.
;;;;
;;;; config.example.lsp writes sections, not a property list. The two shapes
;;;; are both accepted, and the reader has to tell them apart without a flag.

(defpackage #:enchiridion-config-test
  (:use #:cl)
  (:import-from #:rove #:deftest #:ok #:testing #:signals)
  (:export #:run))

(in-package #:enchiridion-config-test)

(deftest a-sectioned-config-is-read ()
  (let ((config '(:llm
                  (:backend :openai)
                  (:base-url "https://example.test/v1")
                  (:model-primary "section-model"))))
    (ok (eq :openai (enchiridion:config-value config :backend)))
    (ok (string= "https://example.test/v1"
                 (enchiridion:config-value config :base-url)))
    (ok (string= "section-model"
                 (enchiridion:config-value config :model-primary)))
    (testing "a key that is absent is the default"
      (ok (null (enchiridion:config-value config :missing)))
      (ok (eq :fallback (enchiridion:config-value config :missing :fallback))))))

(deftest the-example-config-keeps-defaults-for-omitted-settings ()
  (progv '(enchiridion.user:*enchiridion-config*) '(nil)
    (load (merge-pathnames "../config.example.lsp"
                           (asdf:system-source-directory "enchiridion-tests"))
          :verbose nil :print nil)
    (let* ((config (symbol-value 'enchiridion.user:*enchiridion-config*))
           (shipped (enchiridion:default-config)))
      (ok (enchiridion::sectioned-config-p config))
      (ok (null (enchiridion:config-value config :provider)))
      (ok (= 4096 (enchiridion:config-value config :max-tokens)))
      (ok (= 86400 (enchiridion:config-value config :providers-ttl-seconds)))
      (testing "omitted sections inherit their defaults"
        (dolist (section '(:memory :sandbox :sleep :budget))
          (dolist (entry (enchiridion:config-section shipped section))
            (ok (equal (second entry)
                       (enchiridion:config-setting
                        config section (first entry)))))))
      (testing "channels retain their defaults"
        (dolist (channel '(:cli :http :fluxer :discord))
          (ok (equal (enchiridion:channel-config channel shipped)
                     (enchiridion:channel-config channel config)))))
      (testing "each shipped provider resolves with the shortened config"
        (dolist (id '(:openai :opencode :anthropic))
          (let* ((configured (enchiridion:config-with-llm-value config :provider id))
                 (provider (enchiridion.llm:resolve-provider
                            configured :api-key "fixture-key")))
            (ok (eq id (enchiridion.llm:provider-id provider)))
            (ok (= 4096
                   (enchiridion.llm:provider-option provider :max-tokens)))
            (ok (plusp (length
                        (enchiridion.llm:provider-base-url provider))))))))))

(deftest t2-extraction-has-a-small-independent-reply-cap ()
  (let* ((config (enchiridion:default-config))
         (cap (enchiridion:config-setting
                config :memory :t2-deriver-max-tokens))
         (deriver-config (enchiridion:config-with-llm-value config :max-tokens cap)))
    (ok (= 1280 cap))
    (ok (= 125000 (enchiridion:config-setting
                   config :memory :t2-max-tokens-per-pass)))
    (ok (= 4096 (enchiridion:config-value config :max-tokens)))
    (dolist (id '(:openai :opencode :anthropic))
      (let ((provider (enchiridion.llm:resolve-provider
                       (enchiridion:config-with-llm-value deriver-config :provider id)
                       :api-key "fixture-key")))
        (ok (= cap (enchiridion.llm:provider-option provider :max-tokens)))))))

(deftest a-flat-config-is-read ()
  ;; The first adapter only understood this shape, and a one-line test config
  ;; is still easier to write this way.
  (let ((config '(:backend :openai
                  :base-url "https://flat.test/v1"
                  :model-primary "flat-model")))
    (ok (eq :openai (enchiridion:config-value config :backend)))
    (ok (string= "flat-model" (enchiridion:config-value config :model-primary)))))

(deftest a-section-stops-at-the-next-section ()
  (let* ((config '(:llm (:backend :openai) (:model-primary "m")
                   :channels (:cli (:enabled t))))
         (llm (enchiridion:config-section config :llm)))
    (ok (= 2 (length llm)))
    (ok (eq :backend (first (first llm))))
    (testing "and the next section is not part of it"
      (ok (null (assoc :channels llm))))))

(deftest the-memory-store-path-is-read-from-its-own-section ()
  (let ((config '(:llm (:backend :openai)
                  :memory (:db "/var/lib/enchiridion/memory.db"))))
    (ok (string= "/var/lib/enchiridion/memory.db"
                 (enchiridion:config-memory-db config))))
  (testing "a config with no memory section is not an error"
    (ok (null (enchiridion:config-memory-db '(:backend :openai)))))
  (testing "and a memory section that names no db keeps the default file"
    (ok (null (enchiridion:config-memory-db
               '(:llm (:backend :openai)
                 :memory (:block-limits (:persona 10))))))))

(deftest a-section-outside-llm-is-read-by-name ()
  (let ((config '(:llm (:backend :openai)
                  :budget (:max-tokens-per-tick 4000) (:max-tokens-per-day 100)
                  :sleep (:enabled nil) (:interval-seconds 60))))
    (testing "the budget section answers"
      (ok (eql 4000 (enchiridion:config-section-value config :budget :max-tokens-per-tick)))
      (ok (eql 100 (enchiridion:config-section-value config :budget :max-tokens-per-day))))
    (testing "the sleep section answers"
      (ok (eql 60 (enchiridion:config-section-value config :sleep :interval-seconds)))
      (testing "and an explicit NIL is a value, not a missing key"
        (ok (null (enchiridion:config-section-value config :sleep :enabled :on)))))
    (testing "an absent key is the caller's default"
      (ok (null (enchiridion:config-section-value config :sleep :missing)))
      (ok (eq :fallback (enchiridion:config-section-value config :sleep :missing :fallback))))
    (testing "another section's key is not invented from the :LLM section"
      (ok (eq :fallback
              (enchiridion:config-section-value config :sleep :backend :fallback))))))

(deftest a-flat-config-has-no-section-to-read ()
  (let ((config '(:backend :openai :max-tokens-per-tick 4000)))
    (testing "the flat shape answers with the default rather than guessing"
      (ok (eq :fallback
              (enchiridion:config-section-value config :budget :max-tokens-per-tick
                                                :fallback))))))

(deftest every-credential-name-the-config-mentions-is-collected ()
  (testing "the shipped names, so an unconfigured harness still loads them"
    ;; The shipped config names no LLM key variable: the provider table in the
    ;; LLM module decides that name, and main.lsp unions provider-key-names in
    ;; before it loads anything. The channel tokens are still shipped here,
    ;; because no provider table can supply them, and so is the dense
    ;; retrieval key, which the embedder reads whenever :embed is turned on.
    (ok (equal '("FLUXER_BOT_TOKEN" "DISCORD_BOT_TOKEN" "ENCHIRIDION_HTTP_TOKEN" "OPENAI_API_KEY")
               (enchiridion:configured-secret-names (enchiridion:default-config)))))
  (testing "a configured name wins and the channels are still read"
    (let ((config '(:llm (:api-key-env "MY_LLM_KEY")
                    :channels (:http (:enabled t) (:token-env "MY_WEBHOOK_TOKEN"))
                               (:fluxer (:enabled t) (:token-env "MY_FLUXER_TOKEN"))
                               (:discord (:enabled t) (:token-env "MY_DISCORD_TOKEN")))))
      (ok (equal '("MY_LLM_KEY" "MY_FLUXER_TOKEN" "MY_DISCORD_TOKEN" "MY_WEBHOOK_TOKEN" "OPENAI_API_KEY")
                 (enchiridion:configured-secret-names config)))))
  (testing "an empty name is skipped rather than turned back into a default"
    ;; The operator wrote the empty string, so it wins over the shipped name
    ;; the way every other explicit value does; there is simply nothing to
    ;; read. FLUXER_BOT_TOKEN is still collected because :fluxer was not
    ;; configured at all.
    (ok (equal '("FLUXER_BOT_TOKEN" "DISCORD_BOT_TOKEN" "OPENAI_API_KEY")
               (enchiridion:configured-secret-names
                '(:llm (:api-key-env "")
                  :channels (:http (:enabled t) (:token-env "")))))))
  (testing "the dense retrieval key is a configured secret too"
    (ok (member "MY_EMBED_KEY"
                (enchiridion:configured-secret-names
                 '(:memory (:embed t) (:embed-key-env "MY_EMBED_KEY")))
                :test #'string=)))
  (testing "a name repeated in two places is collected once"
    (let ((config '(:llm (:api-key-env "SAME_NAME")
                    :channels (:http (:enabled t) (:token-env "SAME_NAME")))))
      (ok (equal '("SAME_NAME" "FLUXER_BOT_TOKEN" "DISCORD_BOT_TOKEN" "OPENAI_API_KEY")
                 (enchiridion:configured-secret-names config))))))

(deftest a-key-variable-list-is-collected-for-the-loader ()
  ;; A row may name more than one variable for its key, and the top level key
  ;; takes the same two shapes. Only the string was collected, so a list read
  ;; neither name and the provider was built with no key.
  (ok (equal '("FIRST_KEY" "SECOND_KEY" "FLUXER_BOT_TOKEN" "DISCORD_BOT_TOKEN"
               "ENCHIRIDION_HTTP_TOKEN" "OPENAI_API_KEY")
             (enchiridion:configured-secret-names
              '(:llm (:api-key-env ("FIRST_KEY" "SECOND_KEY"))))))
  (testing "an unusable member is dropped rather than loaded"
    (ok (equal '("FIRST_KEY" "FLUXER_BOT_TOKEN" "DISCORD_BOT_TOKEN"
                 "ENCHIRIDION_HTTP_TOKEN" "OPENAI_API_KEY")
               (enchiridion:configured-secret-names
                '(:llm (:api-key-env ("FIRST_KEY" "" 42)))))))
  (testing "and a single name still reads the way it always did"
    (ok (equal '("ONE_KEY" "FLUXER_BOT_TOKEN" "DISCORD_BOT_TOKEN"
                 "ENCHIRIDION_HTTP_TOKEN" "OPENAI_API_KEY")
               (enchiridion:configured-secret-names
                '(:llm (:api-key-env "ONE_KEY")))))))

(deftest a-channel-entry-inherits-what-it-does-not-name ()
  (let ((config '(:llm (:backend :openai)
                  :channels (:http (:enabled t) (:port 9999)))))
    (let ((enchiridion:*config* config))
      (testing "the operator's key wins"
        (ok (eql 9999 (enchiridion:channel-value :http :port)))
        (ok (eq t (enchiridion:channel-value :http :enabled))))
      (testing "a key the entry does not mention comes from the shipped entry"
        (ok (string= "127.0.0.1" (enchiridion:channel-value :http :bind)))
        (ok (null (enchiridion:channel-value :http :token))))
      (testing "a channel the config does not mention is the shipped entry"
        (ok (null (enchiridion:channel-value :fluxer :enabled)))
        (ok (string= "FLUXER_BOT_TOKEN" (enchiridion:channel-value :fluxer :token-env))))
      (testing "an unknown key is the caller's default"
        (ok (eq :fallback (enchiridion:channel-value :http :missing :fallback))))
      (testing "a string names the same channel as a keyword"
        (ok (eql 9999 (enchiridion:channel-value "http" :port))))
      (testing "the shipped entry carries every option, not only the first"
        (let ((http (enchiridion:channel-config :http (enchiridion:default-config))))
          (ok (eql 8787 (getf http :port)))
          (ok (string= "127.0.0.1" (getf http :bind)))
          (ok (null (getf http :enabled))))))))

(deftest a-setting-falls-back-to-the-shipped-default ()
  ;; A reader with its own fallback is how a setting comes to be hardcoded:
  ;; config.lsp leaves the key out and the reader's copy wins.
  (let ((config '(:llm (:backend :openai)
                  :budget (:max-tokens-per-tick 10))))
    (testing "the operator's value wins"
      (ok (eql 10 (enchiridion:config-setting config :budget :max-tokens-per-tick))))
    (testing "a key the operator left out is the shipped one, not no value"
      (ok (eql (enchiridion:config-section-value (enchiridion:default-config)
                                                 :budget :max-tokens-per-day)
               (enchiridion:config-setting config :budget :max-tokens-per-day))))
    (testing "a flat config answers with the shipped default"
      (ok (eql (enchiridion:config-section-value (enchiridion:default-config)
                                                 :sleep :interval-seconds)
               (enchiridion:config-setting '(:backend :openai)
                                           :sleep :interval-seconds))))
    (testing "an explicit NIL is a value, not a missing key"
      (ok (null (enchiridion:config-setting '(:llm (:backend :openai)
                                              :sleep (:enabled nil))
                                            :sleep :enabled))))
    (testing "a key with no shipped default signals"
      (ok (signals (enchiridion:config-setting config :budget :not-a-setting))))))

(deftest tool-round-limit-is-configurable ()
  (ok (= 64 (enchiridion:config-tool-rounds nil)))
  (ok (= 128 (enchiridion:config-tool-rounds '(:budget (:max-tool-rounds 128)))))
  (ok (zerop (enchiridion:config-tool-rounds '(:budget (:max-tool-rounds 0)))))
  (ok (signals (enchiridion:config-tool-rounds '(:budget (:max-tool-rounds -1)))
               'enchiridion.errors:configuration-error)))

(deftest one-llm-option-can-be-overridden-in-a-copy ()
  (let* ((config '(:llm (:max-tokens 4096) (:model-cheap "m") :memory (:enabled t)))
         (copy (enchiridion:config-with-llm-value config :max-tokens 16384)))
    (ok (= 16384 (enchiridion:config-value copy :max-tokens)))
    (ok (equal "m" (enchiridion:config-value copy :model-cheap)))
    (ok (enchiridion:config-section-value copy :memory :enabled))
    (testing "the original is untouched"
      (ok (= 4096 (enchiridion:config-value config :max-tokens)))))
  (testing "a config with no :llm section, and a flat one"
    (ok (= 9 (enchiridion:config-value
              (enchiridion:config-with-llm-value '(:memory (:enabled t)) :max-tokens 9)
              :max-tokens)))
    (ok (= 9 (enchiridion:config-value
              (enchiridion:config-with-llm-value '(:max-tokens 1) :max-tokens 9)
              :max-tokens)))))


(defmacro with-environment ((name value) &body body)
  "Run BODY with environment variable NAME set to VALUE, then restore it."
  (let ((previous (gensym "PREVIOUS")))
    `(let ((,previous (uiop:getenv ,name)))
       (unwind-protect
            (progn
              (if ,value
                  (enchiridion.compat:set-environment-variable ,name ,value)
                  (enchiridion.compat:unset-environment-variable ,name))
              ,@body)
         (if ,previous
             (enchiridion.compat:set-environment-variable ,name ,previous)
             (enchiridion.compat:unset-environment-variable ,name))))))

(defmacro with-process-uid ((uid) &body body)
  "Run BODY with PROCESS-UID returning UID, then restore the real function."
  (let ((original (gensym "ORIGINAL")))
    `(let ((,original (symbol-function 'enchiridion.compat:process-uid)))
       (unwind-protect
            (progn
              (setf (symbol-function 'enchiridion.compat:process-uid)
                    (lambda () ,uid))
              ,@body)
         (setf (symbol-function 'enchiridion.compat:process-uid) ,original)))))

(defmacro with-config-scratch ((directory) &body body)
  "Run BODY in a fresh DIRECTORY containing trusted and untrusted configs."
  `(let ((,directory (uiop:ensure-directory-pathname
                      (merge-pathnames
                       (format nil "enchiridion-config-test-~D/"
                               (random most-positive-fixnum))
                       *default-pathname-defaults*))))
     (unwind-protect
          (progn
            (dolist (name '("cwd/nested/" "source/"))
              (let ((parent (merge-pathnames name ,directory)))
                (ensure-directories-exist parent)
                (with-open-file (stream (merge-pathnames "config.lsp" parent)
                                        :direction :output :if-exists :supersede)
                  (write-string "(list :backend :openai)" stream))))
            (with-open-file (stream (merge-pathnames "enchiridion.asd" ,directory)
                                    :direction :output :if-exists :supersede)
              (write-string "" stream))
             (with-environment ("ENCHIRIDION_CONFIG" nil)
               ,@body))
       (uiop:delete-directory-tree ,directory :validate t
                                              :if-does-not-exist :ignore))))

(defmacro with-root-config-metadata ((&rest overrides) &body body)
  "Run BODY with root-owned metadata, except for OVERRIDES."
  `(let ((original (symbol-function 'sb-posix:stat)))
     (unwind-protect
          (progn
            (setf (symbol-function 'sb-posix:stat)
                  (lambda (path &optional stat)
                    (let* ((info (if stat (funcall original path stat)
                                     (funcall original path)))
                           (override (assoc path (list ,@overrides) :test #'equal)))
                      (setf (slot-value info 'sb-posix::uid)
                            (if override (second override) 0)
                            (slot-value info 'sb-posix::mode)
                            (if override (third override) #o755))
                      info)))
            ,@body)
       (setf (symbol-function 'sb-posix:stat) original))))

(deftest a-nonroot-installed-run-keeps-working-directory-config-resolution ()
  (with-config-scratch (scratch)
    (let ((cwd (merge-pathnames "cwd/nested/" scratch))
          (source (merge-pathnames "source/" scratch)))
      (uiop:with-current-directory (cwd)
        (with-environment ("ENCHIRIDION_SOURCE" (namestring source))
          (with-process-uid (1000)
            (ok (uiop:pathname-equal
                 (merge-pathnames "config.lsp" cwd)
                 (enchiridion::config-path)))))
        (testing "root trusts only the installed source"
          (with-environment ("ENCHIRIDION_SOURCE" (namestring source))
            (with-process-uid (0)
              (with-root-config-metadata ()
                (ok (uiop:pathname-equal
                     (merge-pathnames "config.lsp" source)
                     (enchiridion::config-path)))))))))))

(deftest root-without-an-installed-source-does-not-read-the-working-directory ()
  (with-config-scratch (scratch)
    (uiop:with-current-directory ((merge-pathnames "cwd/nested/" scratch))
      (with-environment ("ENCHIRIDION_SOURCE" nil)
        (with-process-uid (0)
          (ok (null (enchiridion::config-path))))))))

(deftest an-unprivileged-checkout-keeps-current-directory-config-resolution ()
  (with-config-scratch (scratch)
    (let ((cwd (merge-pathnames "cwd/nested/" scratch)))
      (uiop:with-current-directory (cwd)
        (with-environment ("ENCHIRIDION_SOURCE" nil)
          (with-process-uid (1000)
            (ok (uiop:pathname-equal
                 (merge-pathnames "config.lsp" cwd)
                 (enchiridion::config-path)))))))))

(deftest recent-message-window-defaults-are-bounded ()
  (let ((config (enchiridion:default-config)))
    (ok (eql 6 (enchiridion:config-setting config :memory :recent-turns)))
    (ok (eql 4000 (enchiridion:config-setting config :memory :recent-window-chars)))))

(deftest an-explicit-config-path-wins-without-fallback ()
  (with-config-scratch (scratch)
    (let ((explicit (merge-pathnames "source/config.lsp" scratch)))
      (uiop:with-current-directory ((merge-pathnames "cwd/nested/" scratch))
        (with-environment ("ENCHIRIDION_CONFIG" (namestring explicit))
          (dolist (uid '(0 1000))
            (with-process-uid (uid)
              (with-root-config-metadata ()
                (ok (equal explicit (enchiridion::config-path)))))))
        (with-environment ("ENCHIRIDION_CONFIG"
                           (namestring (merge-pathnames "absent.lsp" scratch)))
          (ok (null (enchiridion::config-path))))))))

(deftest root-config-checks-file-and-both-symlink-ancestries ()
  (with-config-scratch (scratch)
    (let* ((path (merge-pathnames "source/config.lsp" scratch))
           (link (merge-pathnames "cwd/config.lsp" scratch)))
      (sb-posix:symlink (namestring path) (namestring link))
      (with-root-config-metadata ()
        (ok (equal (truename path) (enchiridion::check-root-config-path path)))
        (ok (equal (truename path) (enchiridion::check-root-config-path link))))
      (dolist (entry (list path (merge-pathnames "source/" scratch)
                          (merge-pathnames "cwd/" scratch)))
        (let ((candidate (if (equal entry path) path link)))
          (testing "an agent-owned file or parent is refused"
            (with-root-config-metadata ((list (namestring entry) 1000 #o755))
              (ok (signals (enchiridion::check-root-config-path candidate)
                           'enchiridion.errors:configuration-error))))
          (testing "a writable file or parent is refused"
            (with-root-config-metadata ((list (namestring entry) 0 #o777))
              (ok (signals (enchiridion::check-root-config-path candidate)
                           'enchiridion.errors:configuration-error))))))
      (with-root-config-metadata ()
        (ok (signals (enchiridion::check-root-config-path #p"config.lsp")
                     'enchiridion.errors:configuration-error))))))

(deftest root-config-loading-does-not-execute-a-working-directory-shadow ()
  (with-config-scratch (scratch)
    (let ((source (merge-pathnames "source/" scratch))
          (cwd (merge-pathnames "cwd/nested/" scratch)))
      (with-open-file (stream (merge-pathnames "config.lsp" cwd)
                              :direction :output :if-exists :supersede)
        (write-string "(error \"Working directory shadow executed.\")" stream))
      (with-open-file (stream (merge-pathnames "config.lsp" source)
                              :direction :output :if-exists :supersede)
        (write-string "(setf enchiridion.user::*enchiridion-config* '(:model-primary \"trusted\"))" stream))
      (uiop:with-current-directory (cwd)
        (with-environment ("ENCHIRIDION_SOURCE" (namestring source))
          (with-process-uid (0)
            (with-root-config-metadata ()
              (let ((enchiridion:*config* nil)
                    (enchiridion:*config-source* nil))
                (progv '(enchiridion.user::*enchiridion-config*) '(nil)
                  (ok (equal "trusted"
                             (enchiridion:config-value
                              (enchiridion:read-config) :model-primary))))))))))))

(deftest config-warnings-spot-typos-without-leaking-values ()
  (ok (null (enchiridion:config-warnings (enchiridion:default-config))))
  (progv '(enchiridion.user:*enchiridion-config*) '(nil)
    (load (merge-pathnames "../config.example.lsp"
                           (asdf:system-source-directory "enchiridion-tests"))
          :verbose nil :print nil)
    (ok (null (enchiridion:config-warnings
               (symbol-value 'enchiridion.user:*enchiridion-config*)))))
  (let* ((bad '(:llm (:max-token 4096) (:api-key-env "sk-secret-value")
                :chanels (:cli (:enabled t))
                :channels (:fluxer (:room-debonce-seconds 5))))
         (warnings (enchiridion:config-warnings bad))
         (joined (format nil "~{~A~^~%~}" warnings)))
    (ok (= 3 (length warnings)))
    (ok (search ":MAX-TOKENS" joined))
    (ok (search ":CHANNELS" joined))
    (ok (search ":ROOM-DEBOUNCE-SECONDS" joined))
    (ok (null (search "sk-secret-value" joined)))))


(deftest config-path-rejects-directory-config-lsp ()
  (with-config-scratch (scratch)
    (let ((dir-config (merge-pathnames "dir/config.lsp/" scratch)))
      (ensure-directories-exist dir-config)
      (with-environment ("ENCHIRIDION_CONFIG"
                         (string-right-trim "/" (namestring dir-config)))
        (ok (signals (enchiridion::config-path)
                     'enchiridion.errors:configuration-error))
        (ok (signals (enchiridion:read-config)
                     'enchiridion.errors:configuration-error))))))

(deftest read-config-rejects-file-that-does-not-set-config-var ()
  (with-config-scratch (scratch)
    (let ((bad-pkg (merge-pathnames "wrong-pkg-config.lsp" scratch))
          (nil-cfg (merge-pathnames "nil-config.lsp" scratch)))
      (with-open-file (stream bad-pkg :direction :output :if-exists :supersede)
        (write-string "(defparameter *enchiridion-config* '(:llm (:provider :openai)))"
                      stream))
      (with-open-file (stream nil-cfg :direction :output :if-exists :supersede)
        (write-string "(in-package #:enchiridion.user) (defparameter *enchiridion-config* nil)"
                      stream))
      (dolist (path (list bad-pkg nil-cfg))
        (with-environment ("ENCHIRIDION_CONFIG" (namestring path))
          (let ((enchiridion:*config* nil)
                (enchiridion:*config-source* nil))
            (progv '(enchiridion.user::*enchiridion-config*)
                '((:llm (:provider :stale)))
              (ok (signals (enchiridion:read-config)
                           'enchiridion.errors:configuration-error)))))))))

(deftest config-warnings-check-flat-configs-and-numeric-types ()
  (testing "flat config unknown keys and mistyped numeric values"
    (let* ((bad '(:backend :openai :max-token 4096 :max-tokens "4096"
                  :api-key-env "sk-secret-value"))
           (warnings (enchiridion:config-warnings bad))
           (joined (format nil "~{~A~^~%~}" warnings)))
      (ok (= 2 (length warnings)))
      (ok (search ":MAX-TOKENS" joined))
      (ok (search "integer" joined))
      (ok (null (search "sk-secret-value" joined)))))
  (testing "flat config odd length"
    (let ((warnings (enchiridion:config-warnings '(:backend :openai :max-tokens))))
      (ok (some (lambda (w) (search "odd" w)) warnings))))
  (testing "sectioned config mistyped numeric values"
    (let* ((bad '(:llm (:max-tokens "4096")
                  :channels (:http (:port "8787"))
                  :sleep (:interval-seconds :fast)
                  :memory (:min-pack-score "0.5")))
           (warnings (enchiridion:config-warnings bad))
           (joined (format nil "~{~A~^~%~}" warnings)))
      (ok (= 4 (length warnings)))
      (ok (search ":MAX-TOKENS" joined))
      (ok (search ":PORT" joined))
      (ok (search ":INTERVAL-SECONDS" joined))
      (ok (search ":MIN-PACK-SCORE" joined)))))

(defun ensure-main-test-definitions ()
  "Load the target definitions from src/main.lsp into ENCHIRIDION.MAIN."
  (unless (find-package :enchiridion.main)
    (let ((*read-eval* nil)
          (*package* (find-package :cl-user)))
      (with-open-file (stream (asdf:system-relative-pathname "enchiridion" "src/main.lsp"))
        (loop for form = (read stream nil nil)
              while form
              when (and (consp form)
                        (eq (first form) 'defpackage)
                        (string= (string (second form)) "ENCHIRIDION.MAIN"))
                do (eval form) (return)))))
  (let ((*read-eval* nil)
        (*package* (find-package :enchiridion.main))
        (targets '("WAIT-FOR-TERMINAL-WORKER" "CLOSE-CONTEXT" "PARSE-PORT-STRING"
                   "HTTP-ENTRY" "SPLIT-OPTIONS" "VALIDATE-OPTIONS"
                   "SUPERVISOR-COMMAND-P" "RUN-DOCTOR" "FIRST-LAUNCH-P" "MAIN")))
    (with-open-file (stream (asdf:system-relative-pathname "enchiridion" "src/main.lsp"))
      (loop for form = (read stream nil nil)
            while form
            when (or (and (consp form)
                          (eq (first form) 'defstruct)
                          (let ((head (second form)))
                            (and head
                                 (string= (symbol-name (if (consp head) (first head) head))
                                          "CONTEXT"))))
                     (and (consp form)
                          (eq (first form) 'defun)
                          (symbolp (second form))
                          (member (symbol-name (second form)) targets :test #'string=)))
              do (eval form)))))

(deftest main-port-validation-rejects-non-integer-and-out-of-range ()
  (ensure-main-test-definitions)
  (let ((validate (find-symbol "VALIDATE-OPTIONS" :enchiridion.main))
        (http-entry (find-symbol "HTTP-ENTRY" :enchiridion.main))
        (parse-port (find-symbol "PARSE-PORT-STRING" :enchiridion.main)))
    (ok (= 1 (funcall parse-port "1")))
    (ok (= 8787 (funcall parse-port "8787")))
    (ok (= 65535 (funcall parse-port "65535")))
    (dolist (bad '("8787abc" "0" "65536" "99999" "-1" "+8787" " 8787" ""))
      (ok (null (funcall parse-port bad)))
      (ok (stringp (funcall validate (list :channel "http" :port bad))))
      (ok (signals (funcall http-entry (enchiridion:default-config) (list :port bad))
                   'enchiridion.errors:usage-error)))
    (ok (null (funcall validate (list :channel "http" :port "8787"))))
    (ok (= 8787 (getf (funcall http-entry (enchiridion:default-config) (list :port "8787"))
                      :port)))))

(deftest close-context-tears-down-even-when-terminal-worker-is-alive ()
  (ensure-main-test-definitions)
  (let* ((make-ctx (find-symbol "%MAKE-CONTEXT" :enchiridion.main))
         (close-ctx (find-symbol "CLOSE-CONTEXT" :enchiridion.main))
         (stop-flag nil)
         (worker (bordeaux-threads:make-thread
                  (lambda ()
                    (loop until stop-flag do (sleep 0.02)))
                  :name "test-terminal-worker"))
         (ctx (funcall make-ctx
                       :broker :fake-broker
                       :session :fake-session
                       :store :fake-store
                       :started-p t
                       :terminal-worker worker))
         (browser-shut nil)
         (broker-stopped nil)
         (session-ended nil)
         (store-forgotten nil)
         (store-closed nil)
         (orig-browser (symbol-function 'enchiridion.browser:shutdown))
         (orig-broker (symbol-function 'enchiridion.tools.broker:broker-stop))
         (orig-session (symbol-function 'enchiridion.kernel:end-session))
         (orig-flush (symbol-function 'enchiridion.memory:flush-retrieval-captures))
         (orig-forget (symbol-function 'enchiridion.media:forget-store))
         (orig-close (symbol-function 'enchiridion.memory.store:close-store)))
    (unwind-protect
         (progn
           (setf (symbol-function 'enchiridion.browser:shutdown)
                 (lambda () (setf browser-shut t))
                 (symbol-function 'enchiridion.tools.broker:broker-stop)
                 (lambda (b) (declare (ignore b)) (setf broker-stopped t))
                 (symbol-function 'enchiridion.kernel:end-session)
                 (lambda (s) (declare (ignore s)) (setf session-ended t))
                 (symbol-function 'enchiridion.memory:flush-retrieval-captures)
                 (lambda (&key timeout) (declare (ignore timeout)) nil)
                 (symbol-function 'enchiridion.media:forget-store)
                 (lambda (s) (declare (ignore s)) (setf store-forgotten t))
                 (symbol-function 'enchiridion.memory.store:close-store)
                 (lambda (s) (declare (ignore s)) (setf store-closed t)))
           ;; Simulate a worker that finishes shortly after close-context starts waiting.
           (bordeaux-threads:make-thread
            (lambda () (sleep 0.05) (setf stop-flag t))
            :name "test-terminal-worker-stopper")
           (funcall close-ctx ctx)
           (ok browser-shut)
           (ok broker-stopped)
           (ok session-ended)
           (ok store-forgotten)
           (ok store-closed))
      (setf stop-flag t)
      (setf (symbol-function 'enchiridion.browser:shutdown) orig-browser
            (symbol-function 'enchiridion.tools.broker:broker-stop) orig-broker
            (symbol-function 'enchiridion.kernel:end-session) orig-session
            (symbol-function 'enchiridion.memory:flush-retrieval-captures) orig-flush
            (symbol-function 'enchiridion.media:forget-store) orig-forget
            (symbol-function 'enchiridion.memory.store:close-store) orig-close))))

(deftest main-channel-flags-are-not-hijacked-by-first-launch ()
  (ensure-main-test-definitions)
  (let* ((main-fn (find-symbol "MAIN" :enchiridion.main))
         (first-launch-sym (find-symbol "FIRST-LAUNCH-P" :enchiridion.main))
         (print-launch-sym (find-symbol "PRINT-FIRST-LAUNCH" :enchiridion.main))
         (run-sup-sym (find-symbol "RUN-SUPERVISED-COMMAND" :enchiridion.main))
         (called nil)
         (orig-first (symbol-function first-launch-sym))
         (orig-print (and (fboundp print-launch-sym) (symbol-function print-launch-sym)))
         (orig-sup (and (fboundp run-sup-sym) (symbol-function run-sup-sym))))
    (unwind-protect
         (progn
           (setf (symbol-function first-launch-sym) (lambda () t)
                 (symbol-function print-launch-sym)
                 (lambda () (setf called :first-launch) 0)
                 (symbol-function run-sup-sym)
                 (lambda (name args &optional options)
                   (setf called (list :supervised name args options))
                   0))
           (ok (zerop (funcall main-fn "--channel" "http" "--bind" "127.0.0.1" "--port" "8787")))
           (ok (equal '(:supervised "serve" () (:channel "http" :bind "127.0.0.1" :port "8787"))
                      called)))
      (setf (symbol-function first-launch-sym) orig-first)
      (when orig-print (setf (symbol-function print-launch-sym) orig-print))
      (when orig-sup (setf (symbol-function run-sup-sym) orig-sup)))))

(deftest read-config-accepts-defvar-config-file ()
  (let* ((tmp (uiop:ensure-directory-pathname
               (format nil "/tmp/enchiridion-defvar-cfg-~D-~D/"
                       (get-universal-time) (random 1000000))))
         (cfg-file (merge-pathnames #p"config.lsp" tmp))
         (saved enchiridion:*config*))
    (ensure-directories-exist tmp)
    (unwind-protect
         (progn
           (with-open-file (out cfg-file :direction :output :if-exists :supersede)
             (write-line "(in-package #:enchiridion.user)" out)
             (write-line "(defvar *enchiridion-config* '(:provider :anthropic))" out))
           (let ((old-env (enchiridion.compat:environment-value "ENCHIRIDION_CONFIG"))
                 (enchiridion:*config* nil))
             (unwind-protect
                  (progn
                    (enchiridion.compat:set-environment-variable
                     "ENCHIRIDION_CONFIG" (namestring cfg-file))
                    (let ((loaded (enchiridion:read-config)))
                      (ok (eq :anthropic (getf loaded :provider)))))
               (if old-env
                   (enchiridion.compat:set-environment-variable "ENCHIRIDION_CONFIG" old-env)
                   (enchiridion.compat:unset-environment-variable "ENCHIRIDION_CONFIG")))))
      (setf enchiridion:*config* saved)
      (ignore-errors (uiop:delete-directory-tree tmp :validate t :if-does-not-exist :ignore)))))
