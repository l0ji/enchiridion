;;;; connectome-ops-test.lsp --- Tests for paperclips, solved-problem guidance,
;;;; router cooldown release, over-cap block warnings, Fluxer judge health,
;;;; dry-run context preview, dispatch-level deny-tools, and MCP token-command.

(defpackage #:enchiridion-connectome-ops-test
  (:use #:cl #:rove))

(in-package #:enchiridion-connectome-ops-test)

(defun make-temp-dir (prefix)
  (let ((dir (uiop:ensure-directory-pathname
              (merge-pathnames
               (format nil "~A-~D-~D/" prefix (get-universal-time) (random 1000000))
               (uiop:temporary-directory)))))
    (ensure-directories-exist dir)
    dir))

(deftest paperclip-tool-and-cli-lifecycle
  (let ((dir (make-temp-dir "ench-paperclips")))
    (unwind-protect
         (let ((enchiridion.tools.builtin:*paperclip-directory* dir)
               (enchiridion.llm.secrets:*loaded-secrets* (make-hash-table :test #'equal)))
           (enchiridion.llm.secrets:register-secret "TEST_KEY" "sk-super-secret-value-123456")
           (enchiridion.tools.builtin:register-paperclip-tools)
           (testing "vent scrubs secrets and lists open entries"
             (let ((reply (enchiridion.tools:dispatch
                           "paperclip"
                           (list :action "vent"
                                 :topic "harness"
                                 :title "Broken shell"
                                 :message "Hit error with sk-super-secret-value-123456"
                                 :suggestion "Fix the broker"))))
               (ok (search "#1" reply))
               (let ((open-list (enchiridion.tools.builtin:list-paperclips :status "open")))
                 (ok (= 1 (length open-list)))
                 (ng (search "sk-super-secret-value-123456"
                             (getf (first open-list) :message))))))
           (testing "operator reply acknowledges and resolve closes from open view"
             (let ((replied (enchiridion.tools.builtin:reply-paperclip 1 "Fixed in main")))
               (ok (string= "acknowledged" (getf replied :status)))
               (ok (string= "Fixed in main" (getf replied :reply))))
             (let ((res (enchiridion.tools:dispatch
                         "paperclip"
                         (list :action "resolve" :id 1 :note "Verified working"))))
               (ok (search "Resolved paperclip #1" res))
               (ok (null (enchiridion.tools.builtin:list-paperclips :status "open")))
               (ok (= 1 (length (enchiridion.tools.builtin:list-paperclips :status "all")))))))
      (ignore-errors (uiop:delete-directory-tree dir :validate t :if-does-not-exist :ignore)))))

(deftest router-cooldown-inspection-and-release
  (let* ((now 4000000000)
         (router (enchiridion.llm:make-router-backend
                  :default-provider-id :openai
                  :clock (lambda () now))))
    (enchiridion.llm:router-record-cooldown router :openai "gpt-5" 120)
    (enchiridion.llm:router-record-cooldown router :anthropic "claude-4" 300)
    (testing "active cooldowns lists both providers"
      (let ((rows (enchiridion.llm:router-active-cooldowns router now)))
        (ok (= 2 (length rows)))
        (ok (= 120 (getf (first rows) :remaining-seconds)))))
    (testing "releasing one provider leaves the other active"
      (ok (= 1 (enchiridion.llm:router-clear-cooldown router :provider :openai)))
      (let ((rows (enchiridion.llm:router-active-cooldowns router now)))
        (ok (= 1 (length rows)))
        (ok (eq :anthropic (getf (first rows) :provider)))))
    (testing "releasing with NIL clears all remaining cooldowns"
      (ok (= 1 (enchiridion.llm:router-clear-cooldown router)))
      (ok (null (enchiridion.llm:router-active-cooldowns router now))))))

(deftest over-cap-block-warnings
  (let* ((ok-blk (enchiridion.memory:make-block :label :soul :text "short" :limit 50))
         (big-blk (enchiridion.memory:make-block :label :memory :text "0123456789abcdef" :limit 10))
         (rendered (enchiridion.memory:compile-blocks (list ok-blk big-blk))))
    (ok (equal (list big-blk) (enchiridion.memory:over-cap-blocks (list ok-blk big-blk))))
    (ok (search "[OVER CAP: 16/10 characters (6 over limit)." rendered))
    (ng (search "[OVER CAP:" (enchiridion.memory:compile-blocks (list ok-blk))))))

(deftest fluxer-room-judge-consecutive-failures
  (let ((ch (enchiridion.channel.fluxer:make-fluxer-channel)))
    (ok (not (getf (enchiridion.channel.fluxer:fluxer-room-judge-health ch) :degraded-p)))
    (enchiridion.channel.fluxer::record-room-judge-failure ch "timeout")
    (enchiridion.channel.fluxer::record-room-judge-failure ch "timeout")
    (ok (not (getf (enchiridion.channel.fluxer:fluxer-room-judge-health ch) :degraded-p)))
    (enchiridion.channel.fluxer::record-room-judge-failure ch "timeout")
    (let ((health (enchiridion.channel.fluxer:fluxer-room-judge-health ch)))
      (ok (getf health :degraded-p))
      (ok (= 3 (getf health :consecutive-failures)))
      (ok (string= "timeout" (getf health :last-error))))
    (enchiridion.channel.fluxer::reset-room-judge-failures ch)
    (let ((health (enchiridion.channel.fluxer:fluxer-room-judge-health ch)))
      (ok (not (getf health :degraded-p)))
      (ok (= 0 (getf health :consecutive-failures))))))

(deftest dispatch-level-deny-tools
  (let ((enchiridion.tools:*denied-tools* nil))
    (enchiridion.tools:register-tool
     (enchiridion.tools:make-tool
      :name "deny-test-tool"
      :description "Test tool for deny-tools."
      :schema '(:object :properties () :required ())
      :handler (lambda (args) (declare (ignore args)) "ok")))
    (unwind-protect
         (progn
           (ok (string= "ok" (enchiridion.tools:dispatch "deny-test-tool" '())))
           (enchiridion.tools:deny-tool "deny-test-tool")
           (ok (enchiridion.tools:tool-denied-p "deny-test-tool"))
           (ng (find "deny-test-tool" (enchiridion.tools:visible-tools)
                     :key #'enchiridion.tools:tool-name :test #'string=))
           (ok (signals (enchiridion.tools:dispatch "deny-test-tool" '())
                        'enchiridion.errors:tool-error))
           (enchiridion.tools:allow-tool "deny-test-tool")
           (ok (string= "ok" (enchiridion.tools:dispatch "deny-test-tool" '()))))
      (enchiridion.tools:unregister-tool "deny-test-tool"))))

(deftest mcp-token-command-fetches-and-caches
  (let ((client (enchiridion.mcp:make-mcp-client
                 :name "test-mcp"
                 :url "http://127.0.0.1:9/mcp"
                 :token-command (list "/bin/sh" "-c" "printf '  tok-abc-123\\n'"))))
    (ok (string= "tok-abc-123" (enchiridion.mcp:mcp-client-fetch-token client)))
    (let ((bad (enchiridion.mcp:make-mcp-client
                :name "bad-mcp"
                :url "http://127.0.0.1:9/mcp"
                :token-command (list "/bin/sh" "-c" "exit 1"))))
      (ok (signals (enchiridion.mcp:mcp-client-fetch-token bad)
                   'enchiridion.errors:backend-error)))))

(deftest preview-turn-context-and-http-debug-context
  (let* ((dir (make-temp-dir "ench-preview"))
         (ok-blk (enchiridion.memory:make-block :label :soul :text "Voice." :limit 100))
         (big-blk (enchiridion.memory:make-block :label :memory :text "0123456789abcdef" :limit 8))
         (agent (enchiridion.kernel:make-agent
                 :name "klara-test"
                 :directory dir
                 :blocks (list ok-blk big-blk))))
    (unwind-protect
         (progn
           (enchiridion.tools.builtin:register-paperclip-tools)
           (let ((preview (enchiridion.kernel:preview-turn-context agent)))
             (ok (string= "klara-test" (getf preview :agent)))
             (ok (plusp (getf preview :system-chars)))
             (ok (equal '(:memory) (getf preview :over-cap-blocks)))
             (ok (search "paperclip" (getf preview :system-prompt)))
             (ok (search "already solved" (getf preview :system-prompt))))
           (let* ((svc (enchiridion.channel.http:make-http-service
                        :token "secret-tok"
                        :context-preview (lambda () (enchiridion.kernel:preview-turn-context agent))))
                  (req (enchiridion.channel.http:make-http-request
                        :method "GET"
                        :path "/debug/context"
                        :authorization "Bearer secret-tok")))
             (multiple-value-bind (status body)
                 (enchiridion.channel.http:handle-http-request svc req)
               (ok (= 200 status))
               (ok (search "\"klara-test\"" body))
               (ok (search "\"over_cap_blocks\":[\"memory\"]" body)))))
      (ignore-errors (uiop:delete-directory-tree dir :validate t :if-does-not-exist :ignore)))))

(deftest backup-verify-restore-and-rollback
  (let* ((agent-dir (make-temp-dir "ench-bk-agent"))
         (bk-dir (make-temp-dir "ench-bk-dest")))
    ;; Remove empty bk-dir so create-backup creates it fresh
    (uiop:delete-directory-tree bk-dir :validate t :if-does-not-exist :ignore)
    (unwind-protect
         (progn
           (with-open-file (s (merge-pathnames #p"SOUL.md" agent-dir)
                              :direction :output :if-exists :supersede)
             (write-string "original soul" s))
           (with-open-file (s (merge-pathnames #p"MEMORY.md" agent-dir)
                              :direction :output :if-exists :supersede)
             (write-string "original memory" s))
           (let ((res (enchiridion.memory:create-backup agent-dir bk-dir)))
             (ok (member "SOUL.md" (getf res :files) :test #'string=))
             (ok (member "MEMORY.md" (getf res :files) :test #'string=))
             (multiple-value-bind (ok-p problems) (enchiridion.memory:verify-backup bk-dir)
               (ok ok-p)
               (ok (null problems))))
           ;; Mutate live file and preview restore
           (with-open-file (s (merge-pathnames #p"SOUL.md" agent-dir)
                              :direction :output :if-exists :supersede)
             (write-string "mutated soul" s))
           (let ((prev (enchiridion.memory:restore-backup bk-dir agent-dir :preview-p t)))
             (ok (getf prev :verified-p))
             (ok (getf prev :preview-p))
             (ok (string= "mutated soul"
                          (uiop:read-file-string (merge-pathnames #p"SOUL.md" agent-dir)))))
           ;; Apply restore -> SOUL.md restored, preimage saved
           (let ((applied (enchiridion.memory:restore-backup bk-dir agent-dir :preview-p nil)))
             (ok (getf applied :preimage))
             (ok (string= "original soul"
                          (uiop:read-file-string (merge-pathnames #p"SOUL.md" agent-dir)))))
           ;; Rollback -> returns to mutated soul from preimage
           (let ((rb (enchiridion.memory:rollback-restore agent-dir)))
             (ok (getf rb :rolled-back-p))
             (ok (string= "mutated soul"
                          (uiop:read-file-string (merge-pathnames #p"SOUL.md" agent-dir))))))
      (ignore-errors (uiop:delete-directory-tree agent-dir :validate t :if-does-not-exist :ignore))
      (ignore-errors (uiop:delete-directory-tree bk-dir :validate t :if-does-not-exist :ignore)))))

(deftest supervisor-stop-if-idle-respects-active-work
  (let* ((dir (make-temp-dir "ench-sup-idle"))
         (sup (enchiridion.supervisor:make-supervisor :directory (namestring dir))))
    (unwind-protect
         (progn
           (ok (enchiridion.supervisor:supervisor-idle-p sup))
           (setf (enchiridion.supervisor::supervisor-t2-running-p sup) t)
           (ng (enchiridion.supervisor:supervisor-idle-p sup))
           (multiple-value-bind (msg ok-p) (enchiridion.supervisor:supervisor-stop-if-idle sup)
             (ng ok-p)
             (ok (search "busy" msg)))
           (setf (enchiridion.supervisor::supervisor-t2-running-p sup) nil)
           (ok (enchiridion.supervisor:supervisor-idle-p sup))
           (multiple-value-bind (msg ok-p) (enchiridion.supervisor:supervisor-stop-if-idle sup)
             (ok ok-p)
             (ok (search "stopping" msg))))
      (ignore-errors (uiop:delete-directory-tree dir :validate t :if-does-not-exist :ignore)))))

(deftest t2-quarantine-list-and-release
  (let* ((dir (make-temp-dir "ench-quar"))
         (db-path (merge-pathnames #p"memory.db" dir))
         (store (enchiridion.memory.store:open-store :path db-path)))
    (unwind-protect
         (progn
           (enchiridion.memory::cache-derivation-reply
            store "k-cap-1" "gpt-5" enchiridion.memory::+incomplete-derivation-reply+ 4000000000)
           (enchiridion.memory::cache-derivation-reply
            store "k-ok-1" "gpt-5" "[]" 4000000000)
           (let ((rows (enchiridion.memory:list-quarantined-derivations store)))
             (ok (= 1 (length rows)))
             (ok (string= "k-cap-1" (getf (first rows) :key))))
           (ok (= 1 (enchiridion.memory:release-quarantined-derivation store :key "k-cap-1")))
           (ok (null (enchiridion.memory:list-quarantined-derivations store))))
      (enchiridion.memory.store:close-store store)
      (ignore-errors (uiop:delete-directory-tree dir :validate t :if-does-not-exist :ignore)))))

(deftest restore-refuses-live-supervisor-and-clears-sqlite-sidecars
  (let* ((agent-dir (make-temp-dir "ench-bk-guard-agent"))
         (run-dir (make-temp-dir "ench-bk-guard-run"))
         (bk-dir (make-temp-dir "ench-bk-guard-backup"))
         (status (merge-pathnames "enchiridion.status" run-dir)))
    (unwind-protect
         (progn
           (with-open-file (s (merge-pathnames #p"SOUL.md" agent-dir)
                              :direction :output :if-exists :supersede)
             (write-string "original soul" s))
           (let ((store (enchiridion.memory.store:open-store
                         :path (merge-pathnames #p"memory.db" agent-dir))))
             (enchiridion.memory.store:close-store store))
           (enchiridion.memory:create-backup agent-dir bk-dir)
           (with-open-file (s (merge-pathnames #p"SOUL.md" agent-dir)
                              :direction :output :if-exists :supersede)
             (write-string "mutated soul" s))
           (dolist (name '("memory.db-wal" "memory.db-shm"))
             (with-open-file (s (merge-pathnames name agent-dir)
                                :direction :output :if-exists :supersede)
               (write-string "stale" s)))
           (flet ((write-status ()
                    (with-open-file (s status :direction :output
                                              :if-exists :supersede
                                              :if-does-not-exist :create)
                      (write-string
                       (format nil "{\"running\":true,\"updated\":~D,\"pid\":~D}"
                               (get-universal-time)
                               (enchiridion.compat:process-id))
                       s))))
             (testing "preview succeeds while a supervisor is live"
               (write-status)
               (ok (getf (enchiridion.memory:restore-backup
                          bk-dir agent-dir :preview-p t :run-dir run-dir)
                         :verified-p)))
             (testing "apply refuses a live supervisor and leaves files untouched"
               (ok (signals (enchiridion.memory:restore-backup
                             bk-dir agent-dir :preview-p nil :run-dir run-dir)
                            'enchiridion.errors:configuration-error))
               (ok (string= "mutated soul"
                            (uiop:read-file-string (merge-pathnames #p"SOUL.md" agent-dir))))
               (ok (probe-file (merge-pathnames "memory.db-wal" agent-dir))))
             (testing "a broker socket also blocks restore"
               (delete-file status)
               (with-open-file (s (merge-pathnames "broker.sock" run-dir)
                                  :direction :output :if-exists :supersede
                                  :if-does-not-exist :create)
                 (write-string "socket" s))
               (ok (signals (enchiridion.memory:restore-backup
                             bk-dir agent-dir :preview-p nil :run-dir run-dir)
                            'enchiridion.errors:configuration-error))
               (delete-file (merge-pathnames "broker.sock" run-dir)))
             (testing "allow-live-p applies, restores files, and removes WAL/SHM sidecars"
               (write-status)
               (let ((applied (enchiridion.memory:restore-backup
                               bk-dir agent-dir :preview-p nil :run-dir run-dir
                               :allow-live-p t)))
                 (ok (getf applied :preimage))
                 (ok (string= "original soul"
                              (uiop:read-file-string (merge-pathnames #p"SOUL.md" agent-dir))))
                 (ng (probe-file (merge-pathnames "memory.db-wal" agent-dir)))
                 (ng (probe-file (merge-pathnames "memory.db-shm" agent-dir)))))
             (testing "rollback refuses a live supervisor and clears sidecars once stopped"
               (dolist (name '("memory.db-wal" "memory.db-shm"))
                 (with-open-file (s (merge-pathnames name agent-dir)
                                    :direction :output :if-exists :supersede)
                   (write-string "stale" s)))
               (ok (signals (enchiridion.memory:rollback-restore
                             agent-dir :run-dir run-dir)
                            'enchiridion.errors:configuration-error))
               (delete-file status)
               (let ((rb (enchiridion.memory:rollback-restore
                          agent-dir :run-dir run-dir)))
                 (ok (getf rb :rolled-back-p))
                 (ok (string= "mutated soul"
                              (uiop:read-file-string (merge-pathnames #p"SOUL.md" agent-dir))))
                 (ng (probe-file (merge-pathnames "memory.db-wal" agent-dir)))
                 (ng (probe-file (merge-pathnames "memory.db-shm" agent-dir)))))))
      (ignore-errors (uiop:delete-directory-tree agent-dir :validate t :if-does-not-exist :ignore))
      (ignore-errors (uiop:delete-directory-tree run-dir :validate t :if-does-not-exist :ignore))
      (ignore-errors (uiop:delete-directory-tree bk-dir :validate t :if-does-not-exist :ignore)))))
