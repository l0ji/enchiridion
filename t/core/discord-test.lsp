;;;; discord-test.lsp --- Offline gateway and interaction wire tests.

(defpackage #:enchiridion-discord-test
  (:use #:cl)
  (:local-nicknames (#:dc #:enchiridion.channel.discord)
                    (#:gateway #:enchiridion.channel.fluxer)
                    (#:channel #:enchiridion.channel))
  (:import-from #:rove #:deftest #:ok #:ng #:signals))

(in-package #:enchiridion-discord-test)

(defun fixture (&optional turn)
  (let ((channel (dc:make-discord-channel
                  :turn turn :context (enchiridion.channel.cli:make-command-context)
                  :config '(:channels (:discord (:allowed-users ("123")) (:guild-id "456")
                                               (:dm-debounce-seconds 0) (:typing-wait-seconds 0))
                                      (:fluxer (:allowed-users ("999")))))))
    (setf (dc::application channel) "789"
          (gateway::fluxer-channel-token channel) "test-token")
    channel))

(defmacro with-requests ((calls) &body body)
  (let ((lock (gensym "CALLS-LOCK-")))
    `(let* ((,calls nil)
            (,lock (bordeaux-threads:make-lock "discord test calls"))
            (enchiridion.llm::*http-request-function*
              (lambda (url &key content method headers &allow-other-keys)
                (bordeaux-threads:with-lock-held (,lock)
                  (push (list :url url :body content :method method :headers headers) ,calls))
                (values (if (search "/gateway/bot" url)
                            "{\"url\":\"wss://gateway.discord.gg\"}" "{\"id\":\"222\"}")
                        200))))
       ,@body)))

(defun body (request)
  (enchiridion.llm:parse-json (getf request :body)))

(defun interaction (command &key (user "123") (guild "456") (app "789"))
  (list :type 2 :id "111" :token "interaction-token" :application_id app
        :guild_id guild :member (list :user (list :id user)) :data command))

(deftest discord-uses-its-own-credentials-and-protocol ()
  (let* ((channel (fixture))
         (login (getf (gateway::login-frame channel) :d)))
    (ok (equal "DISCORD_BOT_TOKEN" (gateway::channel-token-env channel)))
    (ok (= 20480 (getf login :intents)))
    (ok (equal "test-token" (getf login :token)))
    (ok (equal '("123") (gateway::channel-allowlist channel)))
    (let* ((wire (gateway::json-text (gateway::status-frame channel "reading")))
           (data (getf (enchiridion.llm:parse-json wire) :d))
           (activity (first (getf data :activities))))
      (ok (= 4 (getf activity :type)))
      (ok (equal "reading" (getf activity :state)))
      (ok (search "\"activities\":[]" (gateway::json-text (gateway::status-frame channel nil)))))
    (with-requests (calls)
      (ok (equal "wss://gateway.discord.gg?v=10&encoding=json" (gateway::gateway-address channel)))
      (ok (equal "https://discord.com/api/v10/gateway/bot" (getf (pop calls) :url)))
      (dc::register-commands channel "789" "456")
      (dc::register-commands channel "789" "456")
      (ok (= 2 (length calls)))
      (let ((guild-call (find "/applications/789/guilds/456/commands" calls
                              :key (lambda (c) (getf c :url)) :test #'search))
            (dm-call (find "/applications/789/commands" calls
                           :key (lambda (c) (getf c :url)) :test #'search)))
        (ok (and guild-call (eq :put (getf guild-call :method))))
        (ok (and dm-call (eq :put (getf dm-call :method))))
        (let* ((guild-cmds (body guild-call))
               (dm-cmds (body dm-call))
               (guild-names (sort (mapcar (lambda (row) (getf row :name)) guild-cmds) #'string<))
               (guild-ask (find "ask" guild-cmds :key (lambda (row) (getf row :name)) :test #'equal))
               (dm-ask (find "ask" dm-cmds :key (lambda (row) (getf row :name)) :test #'equal))
               (dm-health (find "health" dm-cmds :key (lambda (row) (getf row :name)) :test #'equal)))
          ;; Guild registers only the 4 channel commands, hidden from non-admins by default.
          (ok (equal '("ask" "digest" "recall" "stop") guild-names))
          (ok guild-ask)
          (ng (getf guild-ask :contexts))
          (ok (equal "0" (getf guild-ask :default_member_permissions)))
          ;; Global BOT_DM registers all commands including admin commands.
          (ok dm-ask)
          (ok dm-health)
          (ok (equal '(0) (getf dm-ask :integration_types)))
          (ok (equal '(1) (getf dm-ask :contexts)))
          (ok (equal "0" (getf dm-ask :default_member_permissions)))
          (ok (equal "0" (getf dm-health :default_member_permissions))))))
    (setf (gateway::fluxer-channel-session-id channel) "s"
          (gateway::fluxer-channel-session-ended channel) (get-universal-time)
          (dc::resume-url channel) "wss://resume.discord.gg?v=10&encoding=json")
    (ok (equal (dc::resume-url channel) (gateway::gateway-address channel)))
    (ng (gateway::retry-session-p channel 4014))
    (ok (gateway::retry-session-p channel 4007))
    (ng (gateway::fluxer-channel-session-id channel))))

(defparameter +dm+ '(:author (:id "123") :channel_id "222" :id "333" :content "hello"))

(deftest discord-dms-are-allowlisted-and-never-trigger-on-guild-posts ()
  (let ((channel (fixture)))
    (with-requests (calls)
      (unwind-protect
           (progn
             (dolist (prefix '((:guild_id "456") (:webhook_id "777") (:author (:id "123" :bot t))
                               (:author (:id "999")) (:channel_type 3) (:type 7)))
               (dc::offer-dm channel (append prefix +dm+)))
             (ok (channel:channel-drained-p channel))
             (dotimes (i 2)
               (gateway::handle-dispatch channel (list :op 0 :s 1 :t "MESSAGE_CREATE" :d +dm+)))
             (ok (= 1 (length (gateway::fluxer-channel-pending channel))))
             (ok (equal "222" (gateway:fluxer-last-dm-target channel)))
             (channel:channel-pause channel)
             (dc::offer-dm channel +dm+)
             (ok (= 1 (length (gateway::fluxer-channel-pending channel)))))
        (channel:channel-stop channel))
      (ok (listp calls)))))

(deftest discord-uses-dm-worker-for-media-progress-and-friendly-failures ()
  (let* ((received nil)
         (channel (fixture (lambda (message steer work)
                             (declare (ignore steer work))
                             (setf received message)
                             (funcall channel:*turn-sender* "One moment")
                             (error "sensitive provider error"))))
         (gateway::*attachment-downloader*
           (lambda (url &key max-redirects &allow-other-keys)
             (ok (zerop max-redirects))
             (ok (search "cdn.discordapp.com" url))
             (values (flex:make-in-memory-input-stream (enchiridion.compat:encode-utf8 "abc")) 200))))
    (with-requests (calls)
      (gateway::process-inbound
       channel (list* :attachments '((:url "https://cdn.discordapp.com/attachments/a"
                                      :size 3 :filename "a.txt" :content_type "text/plain")
                                     (:url "https://fluxerusercontent.com/attachments/b"
                                      :size 3 :filename "b.txt" :content_type "text/plain")) +dm+))
      (ok (eq :discord (channel:msg-channel received)))
      (ok (= 1 (length (channel:msg-parts received))))
      (ok (= 2 (length calls)))
      (ok (every (lambda (call) (equal "https://discord.com/api/v10/channels/222/messages"
                                       (getf call :url))) calls))
      (ok (equal "One moment" (getf (body (second calls)) :content)))
      (ok (equal (gateway::turn-failure-message nil) (getf (body (first calls)) :content)))
      (ng (gateway::fluxer-channel-typing-target channel)))))

(deftest untrusted-commands-never-enter-the-queue-or-command-table ()
  (let ((channel (fixture)))
    (with-requests (calls)
      (dolist (event (list (interaction '(:name "ask") :user "999")
                           (interaction '(:name "config") :guild "999")
                           (interaction '(:name "config") :app "999")
                           (interaction '(:name "undo"))))
        (dc::handle-interaction channel event)
        (let ((reply (body (pop calls))))
          (ok (= 4 (getf reply :type)))
          (ok (= 64 (getf (getf reply :data) :flags))))
        (ng calls))
      (ok (channel:channel-drained-p channel)))))

(deftest administrative-results-are-always-private-and-bypass-inference ()
  (let ((channel (fixture)))
    (with-requests (calls)
      (dc::handle-interaction channel (interaction '(:name "stop")))
      (ok (= 2 (length calls)))
      (ok (= 5 (getf (body (second calls)) :type)))
      (ok (= 64 (getf (getf (body (second calls)) :data) :flags)))
      (ok (eq :patch (getf (first calls) :method)))
      (ok (search "/messages/@original" (getf (first calls) :url)))
      (ok (channel:channel-drained-p channel))
      (ng (assoc :authorization (getf (first calls) :headers)))
      (dc::respond (dc::make-interaction :application "789" :token "token" :private-p t)
                   (make-string 2001 :initial-element #\a) :admin-p t)
      (ok (search "output.txt" (getf (first calls) :body))))))

(deftest ask-defers-before-inference-and-preserves-visibility-through-followups ()
  (dolist (private '(nil t))
    (let* ((received nil)
           (channel (fixture (lambda (message)
                               (setf received message)
                               (funcall channel:*turn-sender* "First")
                               '(:ok-p t :reply "And second")))))
      (with-requests (calls)
        (dc::handle-interaction
         channel (interaction `(:name "ask" :options ((:name "prompt" :type 3 :value "hi")
                                                      (:name "ephemeral" :type 5 :value ,private)))))
        (ng received)
        (ok (= 1 (length calls)))
        (ok (equal (and private 64) (getf (getf (body (first calls)) :data) :flags)))
        (gateway::process-inbound channel (gateway::claim-inkbound channel))
        (ok (equal "hi" (channel:msg-text received)))
        (ok (equal "" (channel:msg-target received)))
        (ok (= 3 (length calls)))
        (ok (eq :patch (getf (second calls) :method)))
        (ok (equal "First" (getf (body (second calls)) :content)))
        (ok (eq :post (getf (first calls) :method)))
        (ok (equal (and private 64) (getf (body (first calls)) :flags)))
        (ok (equal "And second" (getf (body (first calls)) :content)))
        (ng (some (lambda (call) (search "/channels/" (getf call :url))) calls))))))

(deftest cancellation-is-scoped-to-the-current-discord-turn ()
  (let ((channel (fixture)) (states nil))
    (setf (gateway::fluxer-channel-turn channel)
          (lambda (message)
            (declare (ignore message))
            (push (funcall dc:*cancel-p*) states)
            (dc::cancel-current-turn channel)
            (push (funcall dc:*cancel-p*) states)
            '(:ok-p nil :reason :cancelled)))
    (with-requests (calls)
      (dotimes (i 2)
        (dc::handle-interaction channel (interaction '(:name "digest")))
        (gateway::process-inbound channel (gateway::claim-inkbound channel))
        (ng (dc::cancel-current-turn channel)))
      (ok (equal '(t nil t nil) states))
      (ok (= 4 (length calls))))))

(deftest ambiguous-operators-never-get-private-access ()
  (let ((channel (fixture)))
    (dolist (pin '(nil "" "999" 123))
      (setf (gateway::fluxer-channel-config channel)
            (list :allowed-users '("123" "124") :operator-user pin :guild-id "456"))
      (dc::offer-dm channel +dm+)
      (with-requests (calls)
        (dc::handle-interaction channel (interaction '(:name "digest")))
        (ok (= 4 (getf (body (first calls)) :type))))
      (ok (channel:channel-drained-p channel)))
    (setf (gateway::fluxer-channel-config channel)
          '(:allowed-users ("123" "124") :operator-user "123"))
    (ok (dc::operator-p channel "123"))
    (ng (dc::operator-p channel "124"))))

(deftest a-deferred-reply-never-falls-back-to-a-guild-message ()
  (dolist (result '((:ok-p nil :error "sensitive provider detail")
                    (:ok-p t :reply "") (:ok-p t :silent-p t)))
    (let ((channel (fixture (lambda (message) (declare (ignore message)) result))))
      (with-requests (calls)
        (dc::handle-interaction channel (interaction '(:name "digest")))
        (gateway::process-inbound channel (gateway::claim-inkbound channel))
        (ok (= 2 (length calls)))
        (ok (search "/messages/@original" (getf (first calls) :url)))
        (if (getf result :silent-p)
            (ok (eq :delete (getf (first calls) :method)))
            (ok (equal (gateway::turn-failure-message nil)
                       (getf (body (first calls)) :content))))))))

(deftest supervisor-control-does-not-wait-for-its-own-discord-request ()
  (let ((channel (fixture)))
    (setf (dc::requests channel) (list (bordeaux-threads:current-thread)))
    (ng (channel:channel-drained-p channel))
    (dc::call-control channel (lambda () (ok (channel:channel-drained-p channel))))
    (ng (channel:channel-drained-p channel))
    (channel:channel-pause channel)
    (with-requests (calls)
      (dc::handle-interaction channel (interaction '(:name "digest")))
      (ok (search "paused" (getf (body (first calls)) :content)))
      (ng (gateway::fluxer-channel-pending channel)))))

(deftest stopping-discord-drains-outstanding-requests ()
  (let ((channel (fixture)) (completed nil))
    (dc::start-request channel
                       (lambda ()
                         (loop until (gateway::fluxer-channel-stopping-p channel) do (sleep 0.01))
                         (setf completed t)))
    (ng (channel:channel-drained-p channel))
    (channel:channel-stop channel)
    (ok completed)
    (ok (channel:channel-drained-p channel))
    (ng (dc::requests channel))
    (ng (dc::start-request channel (lambda () (error "late request"))))))

(deftest discord-webhooks-retry-rate-limits-within-bounds ()
  (let* ((calls 0)
         (enchiridion.llm::*http-request-function*
           (lambda (url &rest options)
             (declare (ignore url options))
             (incf calls)
             (if (= calls 1)
                 (error 'dexador.error:http-request-failed :status 429
                        :body "{\"retry_after\":0}" :headers nil :uri nil :method :patch)
                 "{}")))
         (item (dc::make-interaction :id "1" :token "tok" :application "789"
                                     :author "123" :name "ask" :private-p t)))
    (dc::respond item "ok")
    (ok (= 2 calls))
    (setf calls 0)
    (ok (signals (dc::acknowledge item) 'dexador.error:http-request-failed))
    (ok (= 1 calls))))

(deftest public-ephemeral-and-dm-turns-assemble-distinct-audience-prompts ()
  (let* ((agent (enchiridion.kernel:make-agent :name "test"))
         (dm-prompt (enchiridion.kernel::turn-prompt-text
                     agent nil :discord nil nil nil :private-p t))
         (public-prompt (enchiridion.kernel::turn-prompt-text
                         agent nil :discord nil nil nil :private-p nil))
         (seen-private '())
         (channel (fixture (lambda (msg)
                                   (push (channel:msg-private-p msg) seen-private)
                                   '(:ok-p t :reply "ok")))))
    (rove:testing "private DM/ephemeral prompt keeps private conversation guidance"
      (ok (search "In this private" dm-prompt))
      (ok (search "discuss their own" dm-prompt))
      (ng (search "visible to everyone in this channel" dm-prompt)))
    (rove:testing "public guild prompt keeps operator priority without claiming privacy"
      (ok (search "person who runs this agent" public-prompt))
      (ok (search "visible to everyone in this channel" public-prompt))
      (ng (search "In this private" public-prompt)))
    (with-requests (calls)
      (dc::run-interaction-turn
       channel (dc::make-interaction :id "1" :token "tok" :application "789"
                                     :author "123" :name "ask" :arguments '("hi")
                                     :private-p nil))
      (dc::run-interaction-turn
       channel (dc::make-interaction :id "2" :token "tok" :application "789"
                                     :author "123" :name "ask" :arguments '("hi")
                                     :private-p t))
      (ok (equal (reverse seen-private) '(nil t)))
      (ok (= 2 (length calls))))))

(deftest fatal-discord-config-marks-unavailable-and-stops-supervisor-retries ()
  (let* ((attempts 0)
         (channel (dc:make-discord-channel
                   :turn (lambda (m) (declare (ignore m)) '(:ok-p t :reply "ok"))
                   :config '(:allowed-users ("123") :token-env "TEST_DISCORD_401_TOKEN")))
         (sup (enchiridion.supervisor:make-supervisor :channels (list channel)))
         (enchiridion.llm::*http-request-function*
           (lambda (url &rest options)
             (declare (ignore url options))
             (incf attempts)
             (error 'dexador.error:http-request-failed :status 401
                    :body "unauthorized" :headers nil :uri nil :method :get))))
    (unwind-protect
         (progn
           (enchiridion.llm.secrets:register-secret "TEST_DISCORD_401_TOKEN" "bad.token")
           (setf (enchiridion.supervisor::supervisor-running-p sup) t)
           (enchiridion.supervisor::restart-channel-loop sup channel)
           (ok (= 1 attempts))
           (ok (eq :unavailable (channel:channel-status channel)))
           (ok (search "authentication failed" (or (channel::channel-start-error channel) ""))))
      (enchiridion.llm.secrets:clear-secrets)
      (ignore-errors (channel:channel-stop channel)))))

(deftest expired-interactions-are-skipped-and-shutdown-completes-queued-deferrals ()
  (let* ((turn-called nil)
         (channel (fixture (lambda (m)
                                   (declare (ignore m))
                                   (setf turn-called t)
                                   '(:ok-p t :reply "ok"))))
         (expired (dc::make-interaction :id "1" :token "tok" :application "789"
                                        :author "123" :name "ask" :arguments '("late")
                                        :received-at 0 :deadline 1)))
    (with-requests (calls)
      (dc::run-interaction-turn channel expired)
      (ng turn-called)
      (ng calls)))
  (let* ((channel (fixture))
         (queued (dc::make-interaction :id "2" :token "tok2" :application "789"
                                       :author "123" :name "ask" :arguments '("hi"))))
    (with-requests (calls)
      (gateway::enqueue-inkbound channel queued)
      (channel:channel-stop channel)
      (ok (some (lambda (call)
                  (and (eq (getf call :method) :patch)
                       (search "shutting down" (or (getf (body call) :content) ""))))
                calls)))))

(deftest paused-discord-refuses-mutating-admin-commands-but-allows-inspection ()
  (let ((channel (fixture)))
    (channel:channel-pause channel)
    (let ((backup-item (dc::make-interaction :id "1" :token "t1" :application "789"
                                             :author "123" :name "backup" :arguments '("snap")
                                             :private-p t))
          (tasks-add (dc::make-interaction :id "2" :token "t2" :application "789"
                                           :author "123" :name "tasks" :arguments '("add" "x")
                                           :private-p t))
          (cfg-item (dc::make-interaction :id "3" :token "t3" :application "789"
                                          :author "123" :name "config" :arguments nil
                                          :private-p t)))
      (ok (search "paused" (dc::command-reply channel backup-item)))
      (ok (search "paused" (dc::command-reply channel tasks-add)))
      (ok (search "Provider:" (dc::command-reply channel cfg-item))))))

(deftest saturated-request-pool-preserves-stop-and-returns-busy-ack ()
  (let* ((channel (fixture))
         (gate (bordeaux-threads:make-semaphore))
         (started (bordeaux-threads:make-semaphore))
         (ctrl-gate (bordeaux-threads:make-semaphore))
         (ctrl-started (bordeaux-threads:make-semaphore)))
    (setf (dc::turn-state channel) :inferring)
    (unwind-protect
         (progn
           (loop repeat 8 do
             (dc::start-request channel
                                (lambda ()
                                  (bordeaux-threads:signal-semaphore started)
                                  (bordeaux-threads:wait-on-semaphore gate))))
           (loop repeat 8 do (bordeaux-threads:wait-on-semaphore started))
           (with-requests (calls)
             ;; First verify busy ACK works when slow pool is full
             (dc::dispatch-interaction channel (interaction '(:name "config")))
             (loop repeat 40 until calls do (sleep 0.02))
             (ok (some (lambda (call)
                         (search "busy with other requests"
                                 (or (getf (getf (body call) :data) :content) "")))
                       calls))
             ;; Now saturate the 4-slot denial/busy control lane too and verify /stop still succeeds
             (loop repeat 4 do
               (dc::start-control-request channel
                                          (lambda ()
                                            (bordeaux-threads:signal-semaphore ctrl-started)
                                            (bordeaux-threads:wait-on-semaphore ctrl-gate))))
             (loop repeat 4 do (bordeaux-threads:wait-on-semaphore ctrl-started))
             (dc::dispatch-interaction channel (interaction '(:name "stop")))
             (loop repeat 40
                   until (eq :cancelled (dc::turn-state channel))
                   do (sleep 0.02))
             (ok (eq :cancelled (dc::turn-state channel)))))
      (loop repeat 8 do (bordeaux-threads:signal-semaphore gate))
      (loop repeat 4 do (bordeaux-threads:signal-semaphore ctrl-gate))
      (channel:channel-stop channel))))

(deftest channel-finish-joins-overlapping-control-waiters-after-shutdown ()
  (let* ((channel (fixture))
         (done-a nil) (done-b nil)
         (entered-a (bordeaux-threads:make-semaphore))
         (entered-b (bordeaux-threads:make-semaphore))
         (release-a (bordeaux-threads:make-semaphore))
         (release-b (bordeaux-threads:make-semaphore)))
    (dc::start-request
     channel
     (lambda ()
       (dc::call-control
        channel
        (lambda ()
          (bordeaux-threads:signal-semaphore entered-a)
          (bordeaux-threads:wait-on-semaphore release-a)
          (setf done-a t)))))
    (dc::start-request
     channel
     (lambda ()
       (dc::call-control
        channel
        (lambda ()
          (bordeaux-threads:signal-semaphore entered-b)
          (bordeaux-threads:wait-on-semaphore release-b)
          (sleep 0.05)
          (setf done-b t)))))
    (bordeaux-threads:wait-on-semaphore entered-a)
    (bordeaux-threads:wait-on-semaphore entered-b)
    (channel:channel-stop channel)
    (bordeaux-threads:signal-semaphore release-a)
    (loop repeat 40 until done-a do (sleep 0.01))
    ;; Finishing A must not clobber B's waiter marker
    (ng done-b)
    (bordeaux-threads:signal-semaphore release-b)
    (channel:channel-finish channel)
    (ok done-a)
    (ok done-b)))

(deftest command-registration-retries-transient-failure-and-resumed-recovers ()
  (let* ((channel (fixture))
         (attempts 0)
         (dc::*registration-retry-delays* '(0.01))
         (enchiridion.llm::*http-request-function*
           (lambda (url &rest options)
             (declare (ignore url options))
             (incf attempts)
             (if (<= attempts 2)
                 (error 'dexador.error:http-request-failed :status 503
                        :body "unavailable" :headers nil :uri nil :method :put)
                 "[]"))))
    ;; First attempt + 1 retry both fail -> :failed
    (ng (dc::register-commands channel "789" "456"))
    (ok (= 2 attempts))
    (ok (eq :failed (dc::registration-state channel)))
    ;; RESUMED triggers registration again and recovers to :ok
    (gateway::dispatch-event channel '(:op 0 :t "RESUMED" :d nil))
    (loop repeat 50 until (eq :ok (dc::registration-state channel)) do (sleep 0.02))
    (ok (eq :ok (dc::registration-state channel)))
    (channel:channel-stop channel)))

(deftest dm-queue-overload-sends-rate-limited-busy-notice ()
  (let ((channel (fixture)))
    (channel:channel-pause channel)
    (with-requests (calls)
      (gateway::offer-message channel
                              '(:id "m1" :channel_id "dm1" :channel_type 1
                                :author (:id "123") :content "hello"))
      (loop repeat 40 until calls do (sleep 0.02))
      (ok (some (lambda (call)
                  (and (eq (getf call :method) :post)
                       (search "paused" (or (getf (body call) :content) ""))))
                calls))
      (channel:channel-stop channel))))

(deftest dm-slash-commands-register-authorize-and-run-privately ()
  (let* ((seen-private :unset)
         (channel (fixture (lambda (message)
                                   (setf seen-private (channel:msg-private-p message))
                                   '(:ok-p t :reply "Private DM reply.")))))
    (with-requests (calls)
      ;; DM-only registration (nil guild) still registers global BOT_DM commands.
      (let ((dm-only (dc:make-discord-channel
                      :config '(:channels (:discord (:allowed-users ("123")) (:token-env "T"))))))
        (setf (gateway::fluxer-channel-token dm-only) "tok"
              (dc::application dm-only) "789")
        (ok (dc::register-commands dm-only "789" nil))
        (ok (= 1 (length calls)))
        (ok (search "/applications/789/commands" (getf (first calls) :url))))
      ;; Operator DM interaction (no guild_id, top-level :user, DM channel type 1).
      (let ((dm-ask (list :type 2 :id "901" :token "dm-tok" :application_id "789"
                          :channel '(:id "dm-ch" :type 1)
                          :user '(:id "123")
                          :data (list :name "ask" :type 1
                                      :options (list (list :name "prompt" :value "hi from dm")))))
            (non-op-dm (list :type 2 :id "902" :token "dm-tok2" :application_id "789"
                             :channel '(:id "dm-ch2" :type 1)
                             :user '(:id "999")
                             :data '(:name "health" :type 1)))
            (group-dm (list :type 2 :id "903" :token "dm-tok3" :application_id "789"
                            :channel '(:id "gdm-ch" :type 3)
                            :user '(:id "123")
                            :data '(:name "health" :type 1))))
        (ok (dc::authorized-interaction-p channel dm-ask))
        (ng (dc::authorized-interaction-p channel non-op-dm))
        (ng (dc::authorized-interaction-p channel group-dm))
        (setf calls nil)
        (dc::handle-interaction channel dm-ask)
        (gateway::process-inbound channel (gateway::claim-inkbound channel))
        (let ((ack (find "/interactions/901/dm-tok/callback" calls
                         :key (lambda (c) (getf c :url)) :test #'search)))
          (ok ack)
          ;; Persistent DM reply (not ephemeral flag 64), but private prompt visibility.
          (ng (getf (getf (body ack) :data) :flags))
          (ok (eq t seen-private)))))))

(deftest open-discord-dms-allow-guests-into-public-reply-while-keeping-commands-operator-only ()
  (let* ((private-calls 0)
         (guest-calls 0)
         (cfg '(:channels (:discord (:operator-user "123") (:open-dms t) (:guild-id "456")
                                    (:token-env "TEST_DISCORD_TOKEN"))))
         (discord-cfg (enchiridion:channel-config :discord cfg))
         (turn (gateway:dm-responder
                discord-cfg
                (lambda (message &optional steer work)
                  (declare (ignore message steer work))
                  (incf private-calls)
                  '(:ok-p t :reply "Operator reply"))
                (lambda (texts author)
                  (declare (ignore texts author))
                  (incf guest-calls)
                  "Guest reply")
                :channel :discord))
         (channel (dc:make-discord-channel :config cfg :turn turn)))
    (setf (gateway::fluxer-channel-token channel) "tok"
          (gateway::fluxer-channel-self-id channel) "9999"
          (dc::application channel) "789")
    (with-requests (calls)
      ;; Guest DM is accepted, routed to public-reply, and does NOT set proactive last-dm-target.
      (dc::offer-dm channel '(:author (:id "555") :channel_id "7001" :id "8001" :content "hi klara"))
      (ok (= 1 (length (gateway::fluxer-channel-pending channel))))
      (ng (gateway:fluxer-last-dm-target channel))
      (gateway::process-inbound channel (gateway::claim-inkbound channel))
      (ok (= 0 private-calls))
      (ok (= 1 guest-calls))
      ;; Operator DM routes to private-turn and sets proactive last-dm-target.
      (dc::offer-dm channel '(:author (:id "123") :channel_id "7002" :id "8002" :content "hey"))
      (ok (equal "7002" (gateway:fluxer-last-dm-target channel)))
      (gateway::process-inbound channel (gateway::claim-inkbound channel))
      (ok (= 1 private-calls))
      (ok (= 1 guest-calls))
      ;; Guest still cannot invoke slash commands in DMs or guilds; operator can.
      (ng (dc::authorized-interaction-p
           channel '(:type 2 :id "910" :token "t" :application_id "789"
                     :channel (:id "7001" :type 1) :user (:id "555")
                     :data (:name "health" :type 1))))
      (ok (dc::authorized-interaction-p
           channel '(:type 2 :id "911" :token "t" :application_id "789"
                     :channel (:id "7002" :type 1) :user (:id "123")
                     :data (:name "health" :type 1))))
      (ok (listp calls)))))
