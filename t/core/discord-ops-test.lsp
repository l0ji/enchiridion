;;;; discord-ops-test.lsp --- Discord-only operator commands.

(defpackage #:enchiridion-discord-ops-test
  (:use #:cl)
  (:import-from #:rove #:deftest #:ok #:ng #:testing)
  (:export #:run))

(in-package #:enchiridion-discord-ops-test)

(defmacro with-scratch-directory ((name &key (prefix "enchiridion-discord-ops-test-"))
                                  &body body)
  "Bind NAME to a fresh temporary directory, run BODY, then remove it."
  `(let ((,name (uiop:ensure-directory-pathname
                  (merge-pathnames
                   (format nil "~A~D" ,prefix (random most-positive-fixnum))
                   (uiop:ensure-directory-pathname *default-pathname-defaults*)))))
     (ensure-directories-exist ,name)
     (unwind-protect
          (progn ,@body)
       (uiop:delete-directory-tree ,name
                                   :validate t
                                   :if-does-not-exist :ignore))))

(defun write-log (path lines)
  "Write LINES, each followed by a newline, to PATH."
  (with-open-file (stream path :direction :output
                               :if-exists :supersede
                               :if-does-not-exist :create
                               :external-format :utf-8)
    (dolist (line lines)
      (write-line line stream)))
  path)

(defun invoke-extra (name arguments &key channel context)
  "Call RUN-EXTRA-COMMAND and return its reply."
  (enchiridion.channel.discord::run-extra-command channel context name arguments))

(defun test-context (&optional directory config)
  "Return a command context carrying DIRECTORY and CONFIG."
  (enchiridion.channel.cli:make-command-context
   :directory directory
   :config config))

;;;; Presence.

(deftest presence-reads-sets-and-clears-custom-status ()
  (let ((channel (enchiridion.channel.discord:make-discord-channel
                  :config '(:custom-status t
                            :custom-status-ttl-seconds 300
                            :custom-status-cooldown-seconds 0))))
    (testing "initial status is empty"
      (ok (search "No custom status set" (invoke-extra "presence" nil :channel channel))))
    (testing "set records the status even while disconnected"
      (let ((reply (invoke-extra "presence" '("set" "reading docs") :channel channel)))
        (ok (search "reading docs" reply))
        (ok (search "no live socket" reply))))
    (testing "status reports the live text"
      (let ((reply (invoke-extra "presence" '("status") :channel channel)))
        (ok (search "reading docs" reply))
        (ok (search "expires" reply))))
    (testing "clear clears it without waiting for a cooldown"
      (ok (search "cleared" (invoke-extra "presence" '("clear") :channel channel))))
    (testing "status is empty again"
      (ok (search "No custom status set"
                  (invoke-extra "presence" '("status") :channel channel)))))
  (testing "invalid arguments are refused"
    (let ((channel (enchiridion.channel.discord:make-discord-channel)))
      (ok (search "give status text"
                  (invoke-extra "presence" '("set" "  ") :channel channel)))
      (ok (search "use status"
                  (invoke-extra "presence" '("dance") :channel channel)))
      (ok (search "takes no text"
                  (invoke-extra "presence" '("clear" "x") :channel channel)))))
  (testing "no channel is reported cleanly"
    (ok (search "No live channel" (invoke-extra "presence" '("status"))))))

;;;; Logs.

(deftest logs-tail-and-grep-are-bounded-and-scrubbed ()
  (with-scratch-directory (dir)
    (let ((path (merge-pathnames #p"service.log" dir))
          (fake-key "sk-live-0000000000000000NOTREAL0000000000"))
      (write-log path
                 (list "alpha one"
                       "beta TWO"
                       "gamma three"
                       "error four"
                       "delta five"
                       "error six"
                       "token sk-live-0000000000000000NOTREAL0000000000"))
      (let ((enchiridion.channel.discord::*logs-file* path))
        (testing "default tail is the requested number of newest lines in order"
          (let ((reply (invoke-extra "logs" '("--lines" "3"))))
            (ok (search "delta five" reply))
            (ok (search "error six" reply))
            (ok (< (search "delta five" reply) (search "error six" reply)))
            (ng (search "alpha one" reply))))
        (testing "grep filters the tail"
          (let ((reply (invoke-extra "logs" '("--lines" "5" "--grep" "ERROR"))))
            (ok (search "error four" reply))
            (ok (search "error six" reply))
            (ng (search "beta TWO" reply))))
        (testing "secrets are scrubbed from log output"
          (ok (search "No service log lines matched"
                      (invoke-extra "logs" '("--grep" "NOTREAL"))))
          (let ((reply (invoke-extra "logs" '("--lines" "2"))))
            (ng (search fake-key reply))
            (ok (search "[redacted]" reply))))
        (testing "flags parse in either order"
          (ok (search "delta five"
                      (invoke-extra "logs" '("--grep" "delta" "--lines" "3")))))
        (testing "invalid or unknown input is reported"
          (ok (search "positive integer"
                      (invoke-extra "logs" '("--lines" "0"))))
          (ok (search "unknown option"
                      (invoke-extra "logs" '("2" "delta"))))
          (ok (search "not found"
                      (let ((enchiridion.channel.discord::*logs-file*
                              (merge-pathnames #p"missing.log" dir)))
                        (invoke-extra "logs" nil)))))))))

(deftest long-log-lines-are-truncated ()
  (with-scratch-directory (dir)
    (let* ((path (merge-pathnames #p"long.log" dir))
           (long (make-string 2000 :initial-element #\a)))
      (write-log path (list long))
      (let* ((enchiridion.channel.discord::*logs-file* path)
             (reply (invoke-extra "logs" '("--lines" "1"))))
        (ok (search "[truncated]" reply))
        (ok (< (length reply) 1500))))))

;;;; Quiet hours.

(deftest quiet-command-sets-and-clears-the-override ()
  (let ((context (test-context nil '(:sleep (:quiet-hours (22 7))))))
    (let ((enchiridion.kernel::*quiet-hours-override* nil))
      (testing "on forces quiet regardless of the clock"
        (ok (search "override: on"
                    (string-downcase (invoke-extra "quiet" '("on") :context context))))
        (ok (eq :on (enchiridion.kernel::quiet-hours-override)))
        (ok (search "Currently quiet"
                    (invoke-extra "quiet" '("status") :context context))))
      (testing "off disables quiet regardless of the clock"
        (ok (search "override: off"
                    (string-downcase (invoke-extra "quiet" '("off") :context context))))
        (ok (eq :off (enchiridion.kernel::quiet-hours-override)))
        (ok (search "not quiet"
                    (invoke-extra "quiet" '("status") :context context))))
      (testing "reset follows config again"
        (ok (search "following the configured schedule"
                    (invoke-extra "quiet" '("reset") :context context)))
        (ok (null (enchiridion.kernel::quiet-hours-override))))))
  (testing "status shows the configured schedule"
    (let ((context (test-context nil '(:sleep (:quiet-hours (22 7))))))
      (let ((enchiridion.kernel::*quiet-hours-override* nil))
        (ok (search "22:00-07:00"
                    (invoke-extra "quiet" nil :context context)))))))

(deftest quiet-override-applies-in-sleep-window-checks ()
  (let ((night (encode-universal-time 0 0 23 1 1 2026 0)))
    (testing "config schedule applies without an override"
      (let ((enchiridion.kernel::*quiet-hours-override* nil))
        (ok (enchiridion.kernel::quiet-hours-active-p '(22 7) :now night :utc-offset 0))
        (ng (enchiridion.kernel::quiet-hours-active-p '(9 17) :now night :utc-offset 0))))
    (testing "off overrides an active schedule"
      (let ((enchiridion.kernel::*quiet-hours-override* :off))
        (ng (enchiridion.kernel::quiet-hours-active-p '(22 7) :now night :utc-offset 0))))
    (testing "on overrides an inactive schedule"
      (let ((enchiridion.kernel::*quiet-hours-override* :on))
        (ok (enchiridion.kernel::quiet-hours-active-p '(9 17) :now night :utc-offset 0))
        (ok (enchiridion.kernel::quiet-hours-active-p nil :now night :utc-offset 0))))))

;;;; Config.

(deftest config-summary-is-safe-and-read-only ()
  (let* ((secret "sk-live-0000000000000000NOTREAL0000000000")
         (config
           (list :llm
                 '(:provider :openai)
                 '(:backend :openai)
                 '(:model-primary "primary-model")
                 '(:model-cheap ("cheap-model" "fallback"))
                 :channels
                 '(:cli (:enabled t))
                 (list :http '(:enabled t) '(:bind "127.0.0.1") '(:port 9999)
                       (list :token secret) '(:token-env "SECRET_ENV_NAME"))
                 '(:discord (:enabled t) (:token-env "DISCORD_TOKEN_ENV")
                            (:allowed-users ("u-1")))
                 '(:fluxer (:enabled nil))
                 :budget '(:max-tool-rounds 7)
                 :sleep '(:proactive t) '(:proactive-channel "discord")
                        '(:quiet-hours (23 6)) '(:max-proactive-per-day 3)
                        '(:max-proactive-unanswered 2)))
         (context (test-context nil config))
         (reply (invoke-extra "config" nil :context context)))
    (ok (search "Provider: openai" reply))
    (ok (search "primary=primary-model" reply))
    (ok (search "cheap=cheap-model -> fallback" reply))
    (ok (search "cli" reply))
    (ok (search "discord" reply))
    (ok (search "http 127.0.0.1:9999" reply))
    (ok (search "tool-rounds=7" reply))
    (ok (search "quiet=23:00-06:00" reply))
    (ng (search secret reply))
    (ng (search "SECRET_ENV_NAME" reply))
    (ng (search "DISCORD_TOKEN_ENV" reply))))

;;;; Paperclips.

(deftest paperclips-vent-writes-to-the-agent-directory ()
  (with-scratch-directory (dir)
    (let ((context (test-context dir)))
      (testing "vent files a paperclip"
        (let ((reply (invoke-extra "paperclips"
                                   '("vent" "harness" "Test title" "first" "second")
                                   :context context)))
          (ok (search "Filed #1" reply))
          (ok (search "harness" reply))
          (ok (search "Test title" reply)))
        (let ((entry (enchiridion.tools.builtin:find-paperclip
                      1 :path (merge-pathnames #p"paperclips.jsonl" dir))))
          (ok (not (null entry)))
          (ok (string= "first second" (getf entry :message)))))
      (testing "missing fields are refused"
        (ok (search "use vent"
                    (invoke-extra "paperclips" '("vent" "harness" "title")
                                  :context context)))))))

;;;; Stop.

(deftest stop-without-a-channel-is-reported ()
  (ok (search "No live channel" (invoke-extra "stop" nil))))

(deftest stop-cancels-an-active-discord-turn ()
  (let ((channel (enchiridion.channel.discord:make-discord-channel)))
    (testing "idle channel reports no turn"
      (ok (search "no turn in flight"
                  (invoke-extra "stop" nil :channel channel))))
    (testing "inferring turn requests cancellation"
      (setf (enchiridion.channel.discord::turn-state channel) :inferring)
      (ok (search "Cancellation requested" (invoke-extra "stop" nil :channel channel)))
      (ok (eq :cancelled (enchiridion.channel.discord::turn-state channel))))
    (testing "delivering turn reports reply already being sent"
      (setf (enchiridion.channel.discord::turn-state channel) :delivering)
      (ok (search "already being sent" (invoke-extra "stop" nil :channel channel)))
      (ok (eq :delivering (enchiridion.channel.discord::turn-state channel))))))

(deftest live-doctor-does-not-mutate-globals-or-reload-config ()
  (let* ((saved-config enchiridion:*config*)
         (live-config (enchiridion:default-config))
         (context (enchiridion.channel.cli:make-command-context
                   :config live-config)))
    (let ((enchiridion:*config* live-config))
      (let ((reply (invoke-extra "doctor" nil :context context)))
        (ok (search "doctor config: ok (live in-memory)" reply))
        (ok (eq enchiridion:*config* live-config))))
    (ok (eq enchiridion:*config* saved-config))))
