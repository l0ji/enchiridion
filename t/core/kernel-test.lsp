;;;; kernel-test.lsp --- The prompt compiler, the frozen snapshot, and the turn.
;;;;
;;;; The backend here is a fake. A turn is the boundary between the kernel and
;;;; a provider, and the two facts that matter at that boundary are the bytes
;;;; that leave and the ledger row that comes back. Neither needs a socket.

(defpackage #:enchiridion-kernel-test
  (:use #:cl)
  (:import-from #:rove #:deftest #:ok #:ng #:testing #:signals)
  (:export #:run))

(in-package #:enchiridion-kernel-test)

(deftest prompt-times-use-the-system-time-zone ()
  (dolist (time (list (encode-universal-time 0 30 12 15 1 2026 0)
                      (encode-universal-time 0 30 12 15 7 2026 0)))
    (multiple-value-bind (second minute hour day month year)
        (decode-universal-time time)
      (let* ((offset (- (encode-universal-time second minute hour day month year 0)
                        time))
             (minutes (abs (round offset 60)))
             (expected (format nil
                               "~4,'0D-~2,'0D-~2,'0DT~2,'0D:~2,'0D:~2,'0D~A~2,'0D:~2,'0D"
                               year month day hour minute second
                               (if (minusp offset) "-" "+")
                               (floor minutes 60) (mod minutes 60))))
        (ok (equal expected (enchiridion.kernel::prompt-timestamp time)))
        (ok (equal (format nil "[now ~A]" expected)
                   (enchiridion.kernel::turn-time-line nil time)))
        (ok (equal (format nil "[sent ~A, 0 seconds ago; now ~A]" expected expected)
                   (enchiridion.kernel::turn-time-line time time)))
        (ok (equal (format nil "[~A] hello" expected)
                   (enchiridion.llm:message-content
                    (enchiridion.kernel::history-message (list "user" "hello" time)))))
        (ok (equal "hello"
                   (enchiridion.llm:message-content
                    (enchiridion.kernel::history-message
                     (list "assistant" "hello" time)))))))))

(defstruct (fake-backend (:constructor make-fake-backend))
  (transcript '() :type list)
  (text "fake reply" :type string))

(defmethod enchiridion.llm:complete ((backend fake-backend) messages
                                     &key model tools budget)
  (declare (ignore model tools budget))
  (setf (fake-backend-transcript backend) messages)
  (enchiridion.llm::%make-completion
   :text (fake-backend-text backend)
   :model "fake-model"
   :input-tokens 7
   :output-tokens 3))

(defmethod enchiridion.llm:model-capabilities ((backend fake-backend))
  (declare (ignore backend))
  '(:tools nil))

(defmethod enchiridion.llm:backend-name ((backend fake-backend))
  (declare (ignore backend))
  "fake")

(defun make-test-block (text &key (label :persona) (limit 100) (writable-p t))
  (enchiridion.memory:make-block :label label :text text
                                 :limit limit :writable-p writable-p))

(deftest a-silent-turn-keeps-the-input-and-usage-but-writes-no-assistant-message ()
  (let* ((directory (merge-pathnames (format nil "enchiridion-silent-~D/"
                                            (random most-positive-fixnum))
                                     (uiop:temporary-directory)))
         (store (enchiridion.memory.store:open-store
                 :path (merge-pathnames "memory.db" directory)))
         (backend (make-fake-backend :text (format nil " ~A~%" "[enchiridion:no-reply]")))
         (agent (enchiridion.kernel:make-agent :backend backend :tools-p nil)))
    (unwind-protect
         (multiple-value-bind (completion proposal silent-p)
             (enchiridion.kernel:run-turn agent "Thanks, that's all."
                                          :channel :fluxer :store store :allow-silence-p t)
           (ng proposal)
           (ok silent-p)
           (ok (equal "" (enchiridion.llm:completion-text completion)))
           (ok (= 1 (length (enchiridion.memory.store:usage-rows store))))
           (ok (equal '(("user" . "Thanks, that's all."))
                      (enchiridion.memory:conversation-window store)))
           (ok (search "[enchiridion:no-reply]"
                       (enchiridion.llm:message-content (first (fake-backend-transcript backend))))))
      (enchiridion.memory.store:close-store store)
      (uiop:delete-directory-tree directory :validate t :if-does-not-exist :ignore))))

(deftest only-an-exact-no-reply-decision-on-an-enabled-turn-is-silent ()
  (let* ((backend (make-fake-backend :text "[enchiridion:no-reply]"))
         (agent (enchiridion.kernel:make-agent :backend backend :tools-p nil)))
    (testing "a direct caller still gets text and no silence instruction"
      (ok (equal "[enchiridion:no-reply]"
                 (enchiridion.llm:completion-text (enchiridion.kernel:run-turn agent "Quote it."))))
      (ng (search "[enchiridion:no-reply]"
                  (enchiridion.llm:message-content (first (fake-backend-transcript backend))))))
    (testing "blank output and prose containing the marker are not no-reply decisions"
      (dolist (reply '("" "The literal marker is [enchiridion:no-reply]."))
        (setf (fake-backend-text backend) reply)
        (multiple-value-bind (completion proposal silent-p)
            (enchiridion.kernel:run-turn agent "Another message" :allow-silence-p t)
          (declare (ignore proposal))
          (ng silent-p)
          (ok (equal reply (enchiridion.llm:completion-text completion))))))))

(deftest live-style-guidance-keeps-the-current-user-message-in-place ()
  (let* ((backend (make-fake-backend))
         (agent (enchiridion.kernel:make-agent :backend backend :tools-p nil))
         (correction "Please drop the headings from now on."))
    (enchiridion.kernel:run-turn agent correction :channel :fluxer)
    (let ((messages (fake-backend-transcript backend)))
      (ok (search enchiridion.kernel::+live-style-note+
                  (enchiridion.llm:message-content (first messages))))
      (ok (equal correction (enchiridion.llm:message-content (car (last messages))))))
    (enchiridion.kernel:run-turn agent "maintenance" :channel :sleep)
    (ng (search enchiridion.kernel::+live-style-note+
                (enchiridion.llm:message-content (first (fake-backend-transcript backend)))))))

(deftest a-turn-dates-the-message-it-answers-and-the-history-around-it ()
  (let* ((directory (uiop:ensure-directory-pathname
                     (merge-pathnames
                      (format nil "enchiridion-time-~D/" (random most-positive-fixnum))
                      (uiop:ensure-directory-pathname *default-pathname-defaults*))))
         (store (enchiridion.memory.store:open-store
                 :path (merge-pathnames "memory.db" directory)))
         (backend (make-fake-backend))
         (agent (enchiridion.kernel:make-agent :backend backend :tools-p nil))
         (sent (- (get-universal-time) 3600)))
    (unwind-protect
         (progn
           (enchiridion.kernel:run-turn agent "Are you there?" :channel :fluxer
                                        :store store :sent-at sent)
           (let ((current (enchiridion.llm:message-content
                           (car (last (fake-backend-transcript backend))))))
             (testing "the current message carries its own send time"
               (ok (search (enchiridion.kernel::prompt-timestamp sent) current)))
             (testing "the gap to this turn and the current time are named"
               (ok (search "1 hour ago" current))
               (ok (search "; now " current))))
           (enchiridion.kernel:run-turn agent "And now?" :channel :fluxer :store store
                                        :sent-at (- (get-universal-time) 30))
           (let ((earlier (find-if (lambda (message)
                                     (and (string= "user"
                                                   (enchiridion.llm:message-role message))
                                          (search "Are you there?"
                                                  (enchiridion.llm:message-content message))))
                                   (butlast (fake-backend-transcript backend)))))
             (testing "a later turn sees the first message with its original time"
               (ok earlier)
               (ok (search (format nil "[~A] Are you there?"
                                   (enchiridion.kernel::prompt-timestamp sent))
                           (enchiridion.llm:message-content earlier))))))
      (ignore-errors (enchiridion.memory.store:close-store store))
      (uiop:delete-directory-tree directory :validate t :if-does-not-exist :ignore))))

(deftest a-turn-without-a-send-time-does-not-invent-one ()
  (let* ((backend (make-fake-backend))
         (agent (enchiridion.kernel:make-agent :backend backend :tools-p nil)))
    (enchiridion.kernel:run-turn agent "hello" :channel :fluxer)
    (ok (equal "hello"
               (enchiridion.llm:message-content
                (car (last (fake-backend-transcript backend))))))))

(deftest a-timed-turn-without-a-send-time-still-shows-now ()
  (let* ((backend (make-fake-backend))
         (agent (enchiridion.kernel:make-agent :backend backend :tools-p nil)))
    (enchiridion.kernel:run-turn agent "hello" :channel :fluxer :timed-p t)
    (let ((current (enchiridion.llm:message-content
                    (car (last (fake-backend-transcript backend))))))
      (testing "the turn is dated without claiming the message's send time"
        (ok (search "[now 20" current))
        (ng (search "[sent " current))))))

(deftest a-mid-turn-follow-up-keeps-its-sent-time ()
  (let* ((directory (uiop:ensure-directory-pathname
                     (merge-pathnames
                      (format nil "enchiridion-followup-time-~D/" (random most-positive-fixnum))
                      (uiop:ensure-directory-pathname *default-pathname-defaults*))))
         (store (enchiridion.memory.store:open-store
                 :path (merge-pathnames "memory.db" directory)))
         (backend (make-fake-backend))
         (agent (enchiridion.kernel:make-agent :backend backend :tools-p nil))
         (sent (- (get-universal-time) 120))
         (folded-p nil)
         (steer (lambda (phase)
                  (when (and (eq phase :before-request) (not folded-p))
                    (setf folded-p t)
                    (list (cons "still there?" sent))))))
    (unwind-protect
         (progn
           (enchiridion.kernel:run-turn agent "first" :channel :fluxer :store store
                                        :steer steer)
           (let ((follow-up (find-if (lambda (message)
                                       (and (string= "user"
                                                     (enchiridion.llm:message-role message))
                                            (search "still there?"
                                                    (enchiridion.llm:message-content message))))
                                     (fake-backend-transcript backend))))
             (testing "the follow-up carries its send time in the prompt"
               (ok follow-up)
               (ok (search (format nil "[sent ~A," (enchiridion.kernel::prompt-timestamp sent))
                           (enchiridion.llm:message-content follow-up)))
               (ok (search "2 minutes ago" (enchiridion.llm:message-content follow-up))))
             (testing "and the stored turn keeps it"
               (let ((row (find-if (lambda (row)
                                     (string= "still there?"
                                              (enchiridion.memory.store:turn-row-body row)))
                                   (enchiridion.memory.store:recent-turns store :limit 4))))
                 (ok row)
                 (ok (eql sent (enchiridion.memory.store:turn-row-ts row)))))))
      (ignore-errors (enchiridion.memory.store:close-store store))
      (uiop:delete-directory-tree directory :validate t :if-does-not-exist :ignore))))

(deftest fluxer-mood-guidance-follows-configuration-and-tool-budget ()
  (let ((agent (enchiridion.kernel:make-agent :tool-rounds 2))
        (enchiridion:*config* nil))
    (flet ((prompt (channel tools)
             (enchiridion.kernel::turn-prompt-text agent tools channel t nil nil)))
      (ok (search "use presence" (prompt :fluxer t)))
      (ok (search "never include user PII" (prompt :fluxer t)))
      (ng (search "Only the configured status user" (prompt :fluxer t)))
      (ok (search "use presence" (prompt :discord t)))
      (ok (search "public Discord status" (prompt :discord t)))
      (ok (search "never include user PII" (prompt :discord t)))
      (ng (search "use presence" (prompt :cli t)))
      (ng (search "use presence" (prompt :fluxer nil)))
      (let ((enchiridion:*config* '(:channels (:fluxer (:custom-status nil)))))
        (ng (search "use presence" (prompt :fluxer t))))
      (let ((enchiridion:*config* '(:channels (:discord (:custom-status nil)))))
        (ng (search "use presence" (prompt :discord t))))
      (setf (enchiridion.kernel::agent-tool-rounds agent) 0)
      (ng (search "use presence" (prompt :fluxer t))))))

(deftest opencode-deepseek-replays-only-the-current-tool-rounds ()
  (let* ((directory (merge-pathnames (format nil "enchiridion-replay-~D/"
                                            (random most-positive-fixnum))
                                    (uiop:temporary-directory)))
         (store (enchiridion.memory.store:open-store
                 :path (merge-pathnames "memory.db" directory)))
         (backend (enchiridion.llm:resolve-backend
                   :config '(:llm (:provider :opencode)) :api-key "fixture"))
         (agent (enchiridion.kernel:make-agent
                 :backend backend :blocks (list (make-test-block "voice")) :tools-p t))
         (session (enchiridion.kernel:make-session :agent agent))
         (requests '())
         (progress '())
         (enchiridion.tools::*registry* (make-hash-table :test #'equal))
         (enchiridion.kernel:*turn-progress-function*
           (lambda (event data) (when (eq event :response) (push data progress))))
         (enchiridion.llm::*http-post-function*
           (lambda (request)
             (push (enchiridion.llm:parse-json (enchiridion.llm::http-request-body request))
                   requests)
             (case (length requests)
               ((1 2 3)
                (let ((i (length requests)))
                  (format nil "{\"choices\":[{\"message\":{\"content\":null,~A\
\"tool_calls\":[{\"id\":\"call-~D\",\"function\":{\"name\":\"replay-echo\",\"arguments\":\"{}\"}}]}}]}"
                          (case i
                            (1 "\"reasoning_content\":\"private-notes-1\",")
                            (2 "")
                            (3 "\"reasoning_content\":\"\","))
                          i)))
               (4 "{\"choices\":[{\"message\":{\"content\":\"first reply\",\"reasoning_content\":\"final private notes\"}}]}")
               (5 "{\"choices\":[{\"message\":{\"content\":\"second reply\"}}]}")
               (otherwise (error "Unexpected extra request"))))))
    (unwind-protect
         (progn
           (enchiridion.tools:define-tool "replay-echo"
             :description "Return fixture text."
             :schema (:object)
             :handler (lambda (arguments) (declare (ignore arguments)) "fixture output"))
           (ok (string= "first reply"
                        (enchiridion.llm:completion-text
                         (enchiridion.kernel:run-turn agent "first question"
                                                      :store store :session session))))
           (ok (string= "second reply"
                        (enchiridion.llm:completion-text
                         (enchiridion.kernel:run-turn agent "follow up"
                                                      :store store :session session))))
           (destructuring-bind (next fourth third second first) requests
             (ok (every (lambda (request) (getf request :tools)) requests))
             (ok (eq :absent (getf (car (last (getf first :messages))) :reasoning_content :absent)))
             (loop for body in (list second third fourth)
                   for expected in '(2 4 6)
                   do
               (let ((rounds (member "assistant" (getf body :messages)
                                     :test #'string= :key (lambda (m) (getf m :role)))))
                 (ok (= expected (length rounds)))
                 (loop for (assistant result) on rounds by #'cddr
                       for i from 1
                       do (ok (equal (getf assistant :reasoning_content)
                                     (if (= i 1) "private-notes-1" "")))
                          (ok (null (getf assistant :content :absent)))
                          (ok (equal (getf result :content) "fixture output"))
                          (ok (equal (getf (first (getf assistant :tool_calls)) :id)
                                     (getf result :tool_call_id)))
                          (ok (equal (getf result :role) "tool")))))
             (let* ((messages (getf next :messages))
                    (assistant (find "assistant" messages :test #'string=
                                     :key (lambda (m) (getf m :role)))))
               (ok (equal "first reply" (getf assistant :content)))
               (ok (equal "" (getf assistant :reasoning_content)))
               (ok (equal "follow up" (getf (car (last messages)) :content)))))
           (ng (enchiridion.memory.store:search-sessions store "private-notes"))
           (ok (every (lambda (completion) (null (enchiridion.llm::completion-tool-reasoning completion)))
                      (enchiridion.kernel:session-turns session)))
           (ok (every (lambda (event) (string= "" (getf event :reasoning))) progress)))
      (enchiridion.memory.store:close-store store)
      (uiop:delete-directory-tree directory :validate t :if-does-not-exist :ignore))))

(deftest a-turn-with-a-store-is-recorded ()
  (let* ((directory (uiop:ensure-directory-pathname
                     (merge-pathnames
                      (format nil "enchiridion-kernel-test-~D/"
                              (random most-positive-fixnum))
                      (uiop:ensure-directory-pathname *default-pathname-defaults*))))
         (store (enchiridion.memory.store:open-store
                 :path (merge-pathnames "memory.db" directory))))
    (unwind-protect
         (let* ((blocks (list (make-test-block "voice")))
                (agent (enchiridion.kernel:make-agent
                        :backend (make-fake-backend) :blocks blocks :tools-p nil))
                (session (enchiridion.kernel:make-session :agent agent)))
           (enchiridion.kernel:run-turn agent "what is the index"
                                        :session session :store store)
           (testing "the question is in the transcript, under its session"
             (let ((hits (enchiridion.memory.store:search-sessions store "index")))
               (ok (= 1 (length hits)))
               (ok (string= "user" (enchiridion.memory.store:turn-row-role (first hits))))
               (ok (string= (enchiridion.kernel:session-id session)
                            (enchiridion.memory.store:turn-row-session (first hits))))))
           (testing "the answer is there too, exactly once, and names its model"
             (let ((hits (enchiridion.memory.store:search-sessions store "fake reply")))
               (ok (= 1 (length hits)))
               (ok (string= "fake-model"
                            (enchiridion.memory.store:turn-row-model (first hits))))))
           (testing "the answer is marked as the turn's final reply"
             (let ((row (first (enchiridion.memory.store::query-rows
                                store "SELECT final_p FROM episodes
                                        WHERE role = 'assistant'"))))
               (ok (= 1 (getf row :final_p)))))
           (testing "and the spend row is in the usage ledger"
             (let ((rows (enchiridion.memory.store:usage-rows store)))
               (ok (= 1 (length rows)))
               (ok (string= "fake-model" (getf (first rows) :model)))
               (ok (= 7 (getf (first rows) :input)))
               (ok (= 3 (getf (first rows) :output)))
               (ok (string= (enchiridion.kernel:session-id session)
                            (getf (first rows) :session))))))
      (enchiridion.memory.store:close-store store)
      (uiop:delete-directory-tree directory
                                  :validate t
                                  :if-does-not-exist :ignore))))

(deftest a-failed-store-write-is-reported-once-and-counted ()
  (let* ((directory (uiop:ensure-directory-pathname
                     (merge-pathnames
                      (format nil "enchiridion-kernel-test-~D/"
                              (random most-positive-fixnum))
                      (uiop:ensure-directory-pathname *default-pathname-defaults*))))
         (store (enchiridion.memory.store:open-store
                 :path (merge-pathnames "memory.db" directory))))
    (unwind-protect
         (progn
           (enchiridion.memory.store:close-store store)
           (let ((reported '())
                 (before (enchiridion.kernel:persistence-failures)))
             (let ((enchiridion.kernel:*persistence-failure-reporter*
                     (lambda (kind detail) (push (cons kind detail) reported))))
               (enchiridion.kernel::persist-turn store nil "user" "hello"
                                                 :channel :cli)
               (enchiridion.kernel::persist-usage
                store nil
                (enchiridion.kernel::%make-spend-row :model "m" :channel :http)))
             (testing "both losses are counted"
               (ok (= (+ before 2) (enchiridion.kernel:persistence-failures))))
             (testing "each report is one bounded line with the row's context"
               (ok (= 2 (length reported)))
               (let ((turn (cdr (assoc :turn reported)))
                     (usage (cdr (assoc :usage reported))))
                 (ok (search "role user" turn))
                 (ok (search "channel cli" turn))
                 (ok (search "channel http" usage))
                 (ok (not (find #\Newline turn)))
                 (ok (not (find #\Newline usage)))
                 (ok (<= (length turn)
                         enchiridion.kernel::+persistence-detail-limit+)))))
             (testing "the newest failure is readable without the log"
               (let ((last (enchiridion.kernel:last-persistence-failure)))
                 (ok (eq :usage (car last)))
                 (ok (search "channel http" (cdr last))))))
      (ignore-errors (enchiridion.memory.store:close-store store))
      (uiop:delete-directory-tree directory
                                  :validate t
                                  :if-does-not-exist :ignore))))

(deftest a-prompt-is-compiled-once-and-flagged-frozen ()
  (let* ((blocks (list (make-test-block "voice")))
         (prompt (enchiridion.kernel:compile-prompt blocks))
         (agent (enchiridion.kernel:make-agent :blocks blocks)))
    (ok (enchiridion.kernel:snapshot-p prompt))
    (ok (plusp (enchiridion.kernel:prompt-tokens prompt)))
    (ok (search "voice" (enchiridion.kernel:prompt-text prompt)))
    (ok (string= (enchiridion.kernel:prompt-text prompt)
                 (enchiridion.kernel:prompt-text
                  (enchiridion.kernel:agent-snapshot agent))))))

(deftest a-write-after-the-snapshot-does-not-change-the-prompt ()
  (let* ((persona (make-test-block "one"))
         (agent (enchiridion.kernel:make-agent :blocks (list persona)))
         (before (enchiridion.kernel:prompt-text
                  (enchiridion.kernel:agent-snapshot agent))))
    (enchiridion.memory:set-block-text persona "two")
    (ok (string= "two" (enchiridion.memory:block-text persona)))
    (testing "the live block changed"
      (ok (string= "two" (enchiridion.memory:block-text persona))))
    (testing "but the compiled prompt did not"
      (ok (string= before
                   (enchiridion.kernel:prompt-text
                    (enchiridion.kernel:agent-snapshot agent)))))))

(deftest a-turn-sends-the-prompt-and-the-user-text ()
  (let* ((backend (make-fake-backend))
         (agent (enchiridion.kernel:make-agent
                 :blocks (list (make-test-block "identity"))
                 :backend backend))
         (completion (enchiridion.kernel:run-turn agent "hello")))
    (ok (string= "fake reply" (enchiridion.llm:completion-text completion)))
    (let ((transcript (fake-backend-transcript backend)))
      (ok (= 2 (length transcript)))
      (ok (string= "system" (enchiridion.llm:message-role (first transcript))))
      (ok (search "identity" (enchiridion.llm:message-content (first transcript))))
      (ok (string= "user" (enchiridion.llm:message-role (second transcript))))
      (ok (string= "hello" (enchiridion.llm:message-content (second transcript)))))
    (ok (= 1 (enchiridion.kernel:agent-turn agent)))
    (let ((rows (enchiridion.kernel:spend agent)))
      (ok (= 1 (length rows)))
      (ok (string= "fake-model"
                   (enchiridion.kernel::spend-row-model (first rows))))
      (ok (= 7 (enchiridion.kernel::spend-row-input (first rows))))
      (ok (= 3 (enchiridion.kernel::spend-row-output (first rows)))))))

(deftest a-secret-in-the-user-text-is-scrubbed-before-the-backend-sees-it ()
  (enchiridion.llm.secrets:clear-secrets)
  (enchiridion.llm.secrets:register-secret "TEST_KEY" "secret-value-123456")
  (unwind-protect
       (let* ((backend (make-fake-backend))
              (agent (enchiridion.kernel:make-agent
                      :blocks (list (make-test-block "identity"))
                      :backend backend)))
         (enchiridion.kernel:run-turn agent "my key is secret-value-123456")
         (let ((text (enchiridion.llm:message-content
                      (second (fake-backend-transcript backend)))))
           (ng (search "secret-value-123456" text))
           (ok (search enchiridion.llm.secrets:+redaction-marker+ text))))
    (enchiridion.llm.secrets:clear-secrets)))

(deftest a-session-collects-turns-and-closes ()
  (let* ((agent (enchiridion.kernel:make-agent
                 :blocks (list (make-test-block "identity"))
                 :backend (make-fake-backend)))
         (session (enchiridion.kernel:make-session :agent agent)))
    (ok (plusp (length (enchiridion.kernel:session-id session))))
    (enchiridion.kernel:run-turn agent "one" :session session)
    (enchiridion.kernel:run-turn agent "two" :session session)
    (ok (= 2 (length (enchiridion.kernel:session-turns session))))
    (enchiridion.kernel:end-session session)
    (ok (signals (enchiridion.kernel:run-turn agent "three" :session session)
                 'enchiridion.errors:configuration-error))))

(deftest the-ledger-stops-at-a-tick-cap ()
  (let* ((agent (enchiridion.kernel:make-agent
                 :blocks (list (make-test-block "identity"))
                 :backend (make-fake-backend)
                 :budget '(:max-tokens-per-tick 5))))
    (ng (enchiridion.kernel:budget-exhausted-p agent))
    (enchiridion.kernel:run-turn agent "hello")
    (ok (enchiridion.kernel:budget-exhausted-p agent))
    (enchiridion.kernel:reset-spend agent)
    (ng (enchiridion.kernel:budget-exhausted-p agent))))

(deftest an-agent-directory-supplies-the-persona-block ()
  (let* ((directory (merge-pathnames
                     (format nil "enchiridion-kernel-test-~D/"
                             (random most-positive-fixnum))
                     (uiop:ensure-directory-pathname *default-pathname-defaults*)))
         (soul (merge-pathnames "SOUL.md" directory)))
    (unwind-protect
         (progn
           (ensure-directories-exist soul)
           (with-open-file (stream soul :direction :output
                                        :if-exists :supersede
                                        :if-does-not-exist :create)
             (write-string "the operator's soul" stream))
           (let ((agent (enchiridion.kernel:make-agent :directory directory)))
             (ok (search "the operator's soul"
                         (enchiridion.kernel:prompt-text
                          (enchiridion.kernel:agent-snapshot agent))))))
      (uiop:delete-directory-tree directory
                                  :validate t
                                  :if-does-not-exist :ignore))))

;;;; The channel a turn arrived on.

(deftest a-turn-records-the-channel-it-arrived-on ()
  ;; Every surface normalises into one loop, so the only place a webhook turn
  ;; and a typed turn differ is the channel they carry. A ledger grouped by
  ;; channel is a lie if the loop does not pass it on.
  (let* ((directory (uiop:ensure-directory-pathname
                     (merge-pathnames
                      (format nil "enchiridion-kernel-test-~D/"
                              (random most-positive-fixnum))
                      (uiop:ensure-directory-pathname *default-pathname-defaults*))))
         (store (enchiridion.memory.store:open-store
                 :path (merge-pathnames "memory.db" directory))))
    (unwind-protect
         (let ((agent (enchiridion.kernel:make-agent
                       :backend (make-fake-backend)
                       :blocks (list (make-test-block "voice"))
                       :tools-p nil)))
           (enchiridion.kernel:run-turn agent "who is asking" :channel :http
                                                          :store store)
           (testing "the transcript row names the channel"
             (let ((row (first (enchiridion.memory.store:search-sessions
                                store "who is asking"))))
               (ok row)
               ;; A turn row carries the channel as a keyword; the usage row
               ;; below carries it as the string SQLite stores.
               (ok (eq :http
                       (enchiridion.memory.store:turn-row-channel row)))))
           (testing "and the spend row names it too"
             (let ((row (first (enchiridion.memory.store:usage-rows store))))
               (ok row)
               (ok (string= "http" (getf row :channel))))))
      (ignore-errors (enchiridion.memory.store:close-store store))
      (uiop:delete-directory-tree directory
                                  :validate t
                                  :if-does-not-exist :ignore))))

;;;; One turn at a time.

;; A backend that stays inside COMPLETE until the test lets it go, so a second
;; turn arrives while the first is really in flight rather than racing a fast
;; one.
(defstruct (blocking-backend (:constructor make-blocking-backend))
  (entered nil :type boolean)
  (release nil :type boolean))

(defmethod enchiridion.llm:complete ((backend blocking-backend) messages
                                     &key model tools budget)
  (declare (ignore messages model tools budget))
  (setf (blocking-backend-entered backend) t)
  (loop until (blocking-backend-release backend) do (sleep 0.01))
  (enchiridion.llm::%make-completion
   :text "released"
   :model "blocking-model"
   :input-tokens 5
   :output-tokens 2))

(defmethod enchiridion.llm:model-capabilities ((backend blocking-backend))
  (declare (ignore backend))
  '(:tools nil))

(defmethod enchiridion.llm:backend-name ((backend blocking-backend))
  (declare (ignore backend))
  "blocking")

(deftest a-busy-agent-refuses-rather-than-queueing ()
  (let* ((backend (make-blocking-backend))
         (agent (enchiridion.kernel:make-agent
                 :backend backend
                 :blocks (list (make-test-block "voice"))
                 :tools-p nil))
         (thread (bordeaux-threads:make-thread
                  (lambda () (enchiridion.kernel:run-turn agent "first")))))
    (unwind-protect
         (progn
           (loop repeat 500 until (blocking-backend-entered backend) do (sleep 0.01))
           (ok (blocking-backend-entered backend))
           (testing "a caller that will not wait is told the agent is busy"
             (ok (handler-case
                     (progn (enchiridion.kernel:run-turn agent "second" :block-p nil)
                            nil)
                   (enchiridion.errors:turn-busy () t))))
           (testing "and a caller that waits gets its turn afterwards"
             (setf (blocking-backend-release backend) t)
             (bordeaux-threads:join-thread thread)
             (enchiridion.kernel:run-turn agent "third")
             (ok (= 2 (enchiridion.kernel:agent-turn agent)))))
      (setf (blocking-backend-release backend) t)
      (when (bordeaux-threads:thread-alive-p thread)
        (bordeaux-threads:join-thread thread)))))

(deftest many-turns-through-one-agent-keep-every-ledger-row ()
  ;; The spend list, the turn counter and the session's turn list are pushed
  ;; without a lock of their own, so the agent's lock is the only thing that
  ;; stops two channels from losing each other's rows.
  (let* ((agent (enchiridion.kernel:make-agent
                 :backend (make-fake-backend)
                 :blocks (list (make-test-block "voice"))
                 :tools-p nil))
         (session (enchiridion.kernel:make-session :agent agent))
         (threads (loop for index from 1 to 8
                        collect (bordeaux-threads:make-thread
                                 (lambda ()
                                   (enchiridion.kernel:run-turn
                                    agent (format nil "turn ~D" index)
                                    :session session))))))
    (dolist (thread threads)
      (bordeaux-threads:join-thread thread))
    (testing "every turn's spend row survived"
      (ok (= 8 (length (enchiridion.kernel:spend agent)))))
    (testing "and every turn was counted"
      (ok (= 8 (enchiridion.kernel:agent-turn agent))))
    (testing "and every completion is in the session"
      (ok (= 8 (length (enchiridion.kernel:session-turns session)))))))

;; A backend that asks for a tool on every round until the turn tells it the
;; round limit is reached, and only then answers in words.
(defstruct (looping-backend (:constructor make-looping-backend))
  (calls 0 :type integer))

(defmethod enchiridion.llm:complete ((backend looping-backend) messages
                                     &key model tools budget)
  (declare (ignore model tools budget))
  (incf (looping-backend-calls backend))
  (let ((last (enchiridion.llm:message-content (car (last messages)))))
    (if (and (stringp last) (search "round limit" last))
        (enchiridion.llm::%make-completion
         :text "what I found" :model "looping-model"
         :input-tokens 5 :output-tokens 2)
        (enchiridion.llm::%make-completion
         :text "" :model "looping-model"
         :tool-calls (list (enchiridion.llm::%make-tool-call
                            :id (format nil "call-~D" (looping-backend-calls backend))
                            :name "no-such-tool"
                            :arguments "{}"))
         :input-tokens 5 :output-tokens 2))))

(defmethod enchiridion.llm:model-capabilities ((backend looping-backend))
  (declare (ignore backend))
  '(:tools t))

(defmethod enchiridion.llm:backend-name ((backend looping-backend))
  (declare (ignore backend))
  "looping")

(deftest a-turn-at-the-tool-round-cap-still-answers ()
  (let* ((backend (make-looping-backend))
         (agent (enchiridion.kernel:make-agent
                 :backend backend
                 :blocks (list (make-test-block "voice"))
                 :tools-p nil
                 :tool-rounds 2))
         (completion (enchiridion.kernel:run-turn agent "hi")))
    (testing "the turn ends on the model's words, not on a tool request"
      (ok (string= "what I found" (enchiridion.llm:completion-text completion)))
      (ok (null (enchiridion.llm:completion-tool-calls completion))))
    (testing "two tool rounds ran, then one round to answer"
      (ok (= 4 (looping-backend-calls backend))))))

(deftest a-turn-reports-its-steps-to-the-progress-hook ()
  (let* ((events '())
         (agent (enchiridion.kernel:make-agent
                 :backend (make-looping-backend)
                 :blocks (list (make-test-block "voice"))
                 :tools-p nil
                 :tool-rounds 1))
         (enchiridion.kernel:*turn-progress-function*
           (lambda (event details) (push (cons event details) events))))
    (enchiridion.kernel:run-turn agent "hi")
    (setf events (nreverse events))
    (testing "the steps arrive in the order the turn takes them"
      (ok (equal '(:request :response :tool-start :tool-end
                   :request :response :round-limit :request :response)
                 (mapcar #'car events))))
    (testing "a tool that fails says so, and says why"
      (let ((end (cdr (find :tool-end events :key #'car))))
        (ok (getf end :failed))
        (ok (string= "no-such-tool" (getf end :name)))
        (ok (search "no-such-tool" (getf end :result)))))))

(deftest a-progress-hook-that-fails-does-not-fail-the-turn ()
  (let* ((agent (enchiridion.kernel:make-agent
                 :backend (make-fake-backend)
                 :blocks (list (make-test-block "voice"))
                 :tools-p nil))
         (enchiridion.kernel:*turn-progress-function*
           (lambda (event details)
             (declare (ignore event details))
             (error "display broke"))))
    (ok (string= "fake reply"
                 (enchiridion.llm:completion-text
                  (enchiridion.kernel:run-turn agent "hi"))))))

;; A backend that never stops asking for a tool, even after the cap note. The
;; first round says something; the rest say nothing.
(defstruct (stubborn-backend (:constructor make-stubborn-backend))
  (calls 0 :type integer)
  (first-words "" :type string))

(defmethod enchiridion.llm:complete ((backend stubborn-backend) messages
                                     &key model tools budget)
  (declare (ignore messages model tools budget))
  (incf (stubborn-backend-calls backend))
  (enchiridion.llm::%make-completion
   :text (if (= 1 (stubborn-backend-calls backend))
             (stubborn-backend-first-words backend)
             "")
   :model "stubborn-model"
   :tool-calls (list (enchiridion.llm::%make-tool-call
                      :id (format nil "call-~D" (stubborn-backend-calls backend))
                      :name "no-such-tool"
                      :arguments "{}"))
   :input-tokens 5 :output-tokens 2))

(defmethod enchiridion.llm:model-capabilities ((backend stubborn-backend))
  (declare (ignore backend))
  '(:tools t))

(defmethod enchiridion.llm:backend-name ((backend stubborn-backend))
  (declare (ignore backend))
  "stubborn")

(deftest a-capped-turn-never-answers-with-nothing ()
  (flet ((final-turn (first-words)
           (let* ((backend (make-stubborn-backend :first-words first-words))
                  (agent (enchiridion.kernel:make-agent
                          :backend backend
                          :blocks (list (make-test-block "voice"))
                          :tools-p nil
                          :tool-rounds 1)))
             (values (enchiridion.kernel:run-turn agent "hi") backend))))
    (testing "a model that kept asking for tools answers with its last words"
      (multiple-value-bind (completion backend) (final-turn "checking the logs")
        (ok (string= "checking the logs" (enchiridion.llm:completion-text completion)))
        (ok (null (enchiridion.llm:completion-tool-calls completion))
            "the dropped calls are not handed back")
        (ok (= 3 (stubborn-backend-calls backend)) "one round, the cap, one answer")))
    (testing "a model that never said anything gets the cap note"
      (let ((completion (final-turn "")))
        (ok (search "tool round limit"
                    (enchiridion.llm:completion-text completion)))))))

(deftest the-ledger-is-bounded-and-its-index-stays-valid ()
  (let* ((agent (enchiridion.kernel:make-agent
                 :backend (make-fake-backend)
                 :blocks (list (make-test-block "voice"))
                 :tools-p nil))
         (completion (enchiridion.llm::%make-completion
                      :text "x" :model "m" :input-tokens 1 :output-tokens 1))
         (keep enchiridion.kernel::+spend-keep+))
    (dotimes (index (* 3 keep))
      (enchiridion.kernel:record-spend agent completion))
    (ok (< (length (enchiridion.kernel:spend agent)) (* 2 keep))
        "the in-memory ledger stops growing")
    (ok (= (* 3 keep) (enchiridion.kernel:spend-count agent))
        "the count still covers every row")
    (let ((before (enchiridion.kernel:spend-count agent)))
      (enchiridion.kernel:record-spend agent completion)
      (enchiridion.kernel:record-spend agent completion)
      (ok (= 2 (length (enchiridion.kernel:spend-since agent before)))
          "an index taken before a cut still names the turn's own rows"))))

;; A backend that asks for one tool round before answering, and keeps the last
;; request it saw so a test can compare the capture with the bytes sent.
(defstruct (capture-backend (:constructor make-capture-backend))
  (transcript nil :type list)
  (calls 0 :type integer))

(defmethod enchiridion.llm:complete ((backend capture-backend) messages
                                     &key model tools budget)
  (declare (ignore model tools budget))
  (incf (capture-backend-calls backend))
  (setf (capture-backend-transcript backend) messages)
  (if (= 1 (capture-backend-calls backend))
      (enchiridion.llm::%make-completion
       :text "" :model "capture-model" :input-tokens 1 :output-tokens 1
       :tool-calls (list (enchiridion.llm::%make-tool-call
                          :id "call-1" :name "no-such-tool" :arguments "{}")))
      (enchiridion.llm::%make-completion
       :text "done" :model "capture-model" :input-tokens 1 :output-tokens 1)))

(defmethod enchiridion.llm:model-capabilities ((backend capture-backend))
  (declare (ignore backend))
  '(:tools t))

(defmethod enchiridion.llm:backend-name ((backend capture-backend))
  (declare (ignore backend))
  "capture")

(deftest the-first-backend-call-captures-only-the-scrubbed-pack ()
  (let* ((directory (uiop:ensure-directory-pathname
                     (merge-pathnames
                      (format nil "enchiridion-capture-~D/"
                              (random most-positive-fixnum))
                      (uiop:ensure-directory-pathname *default-pathname-defaults*))))
         (store (enchiridion.memory.store:open-store
                 :path (merge-pathnames "memory.db" directory)))
         (backend (make-capture-backend))
         (agent (enchiridion.kernel:make-agent
                 :backend backend
                 :blocks (list (make-test-block "voice"))
                 :tools-p nil :tool-rounds 0))
         (session (enchiridion.kernel:make-session :agent agent))
         (path (enchiridion.memory:retrieval-capture-path directory)))
    (unwind-protect
         (let ((enchiridion.memory:*retrieval-capture-p* t)
               (enchiridion.memory::*retrieval-capture-file* path)
               (enchiridion.memory:*retrieval-capture-entries* 5))
           (enchiridion.kernel:run-turn
            agent "the release checklist is in the blue annex"
            :session session :store store)
           (setf (capture-backend-calls backend) 0)
           (enchiridion.kernel:run-turn
            agent "where is the release checklist"
            :session (enchiridion.kernel:make-session :agent agent) :store store)
           (ok (enchiridion.memory:flush-retrieval-captures))
           (let* ((messages (capture-backend-transcript backend))
                  (current
                    (enchiridion.llm:message-content
                     (find-if (lambda (message)
                                (and (string= "user"
                                              (enchiridion.llm:message-role message))
                                     (search "Retrieved records"
                                             (enchiridion.llm:message-content
                                              message))))
                              messages)))
                  (row (first (enchiridion.memory.store:query-rows
                               store "SELECT id, ts FROM retrievals
                                       ORDER BY id DESC LIMIT 1")))
                  (id (enchiridion.memory.store:field row "id"))
                  (ts (enchiridion.memory.store:field row "ts"))
                  (db (enchiridion.memory:retrieval-capture-database
                       (enchiridion.memory.store:store-path store)))
                  (record (enchiridion.memory:read-retrieval-capture
                           path id db ts)))
             (testing "two backend calls in the turn, one capture"
               (ok current)
               (ok (= 2 (capture-backend-calls backend)))
               (ok record)
               (ok (string= db (gethash "db" record)))
               (ok (= ts (gethash "ts" record)))
               (ok (= 1 (length (uiop:read-file-lines
                                path :external-format :utf-8)))))
             (testing "the capture is the exact block the request carried"
               (let ((block (gethash "text" record)))
                 (ok (plusp (length block)))
                 (ok (>= (length current) (length block)))
                 (ok (string= block (subseq current 0 (length block))))
                 (ok (search "Retrieved records" block))
                 (ok (search "blue annex" block))))
             (testing "it is not the system prompt or the operator's text"
               (let ((block (gethash "text" record)))
                 (ng (search "voice" block))
                 (ng (search "where is the release checklist" block))))))
      (enchiridion.memory.store:close-store store)
      (uiop:delete-directory-tree directory
                                  :validate t :if-does-not-exist :ignore))))

(defstruct (mid-turn-backend (:constructor make-mid-turn-backend))
  (seen-tools nil :type list)
  (seen-messages nil :type list)
  (calls 0 :type integer))

(defmethod enchiridion.llm:complete ((backend mid-turn-backend) messages
                                     &key model tools budget)
  (declare (ignore model budget))
  (incf (mid-turn-backend-calls backend))
  (setf (mid-turn-backend-seen-messages backend) messages
        (mid-turn-backend-seen-tools backend)
        (mapcar (lambda (entry) (gethash "name" entry)) tools))
  (if (= 1 (mid-turn-backend-calls backend))
      (enchiridion.llm::%make-completion
       :text "" :model "mid-turn-model" :input-tokens 1 :output-tokens 1
       :tool-calls (list (enchiridion.llm::%make-tool-call
                          :id "send-1"
                          :name "send-message"
                          :arguments "{\"text\":\"on it, checking now\"}")))
      (enchiridion.llm::%make-completion
       :text enchiridion.kernel::+no-reply-text+
       :model "mid-turn-model" :input-tokens 1 :output-tokens 1)))

(defmethod enchiridion.llm:model-capabilities ((backend mid-turn-backend))
  (declare (ignore backend))
  '(:tools t))

(defmethod enchiridion.llm:backend-name ((backend mid-turn-backend))
  (declare (ignore backend))
  "mid-turn")

(deftest send-message-sends-mid-turn-persists-and-allows-silent-finish ()
  (enchiridion.tools:clear-registry)
  (let* ((directory (uiop:ensure-directory-pathname
                     (merge-pathnames
                      (format nil "enchiridion-midturn-~D/"
                              (random most-positive-fixnum))
                      (uiop:ensure-directory-pathname *default-pathname-defaults*))))
         (store (enchiridion.memory.store:open-store
                 :path (merge-pathnames "memory.db" directory)))
         (backend (make-mid-turn-backend))
         (agent (enchiridion.kernel:make-agent
                 :backend backend
                 :blocks (list (make-test-block "voice"))
                 :tools-p t :tool-rounds 4))
         (session (enchiridion.kernel:make-session :agent agent))
         (delivered '()))
    (unwind-protect
         (progn
           (enchiridion.tools.builtin:register-reply-tools)
           (testing "send-message is advertised and delivers mid-turn when *turn-sender* is bound"
             (let ((enchiridion.channel:*turn-sender*
                     (lambda (text)
                       (push text delivered)
                       "Sent.")))
               (multiple-value-bind (completion proposal silent-p work)
                   (enchiridion.kernel:run-turn
                    agent "check the logs"
                    :session session :store store :channel :fluxer
                    :allow-silence-p t :reuse-p t)
                 (declare (ignore proposal))
                 (ok (member "send-message" (mid-turn-backend-seen-tools backend)
                             :test #'string=))
                 (ok (equal '("on it, checking now") delivered))
                 (ok silent-p "no-reply after mid-turn send is a clean silent finish")
                 (ok (string= "" (enchiridion.llm:completion-text completion)))
                 (ok (and work (string= "on it, checking now"
                                        (enchiridion.kernel::turn-work-reply work)))))))
           (testing "mid-turn message is persisted as an assistant turn"
             (let ((rows (enchiridion.memory.store:query-rows
                          store "SELECT role, body FROM turns ORDER BY id ASC")))
               (ok (some (lambda (row)
                           (and (string= "assistant" (enchiridion.memory.store:field row "role"))
                                (string= "on it, checking now"
                                         (enchiridion.memory.store:field row "body"))))
                         rows))))
           (testing "send-message is hidden when *turn-sender* is nil"
             (setf (mid-turn-backend-calls backend) 1)
             (enchiridion.kernel:run-turn agent "plain turn" :channel :cli)
             (ng (member "send-message" (mid-turn-backend-seen-tools backend)
                         :test #'string=))))
      (enchiridion.tools:clear-registry)
      (enchiridion.memory.store:close-store store)
      (uiop:delete-directory-tree directory
                                  :validate t :if-does-not-exist :ignore))))

(deftest a-burst-of-messages-enters-one-turn-together-and-persists-each ()
  (let* ((directory (uiop:ensure-directory-pathname
                     (merge-pathnames
                      (format nil "enchiridion-burst-~D/"
                              (random most-positive-fixnum))
                      (uiop:ensure-directory-pathname *default-pathname-defaults*))))
         (store (enchiridion.memory.store:open-store
                 :path (merge-pathnames "memory.db" directory)))
         (backend (make-mid-turn-backend))
         (agent (enchiridion.kernel:make-agent
                 :backend backend
                 :blocks (list (make-test-block "voice"))
                 :tools-p nil :tool-rounds 0))
         (session (enchiridion.kernel:make-session :agent agent))
         (t1 (encode-universal-time 0 10 12 6 12 2026 0))
         (t2 (encode-universal-time 2 10 12 6 12 2026 0)))
    (unwind-protect
         (progn
           (setf (mid-turn-backend-calls backend) 1)
           (enchiridion.kernel:run-turn
            agent "hey"
            :session session :store store :channel :fluxer
            :sent-at t1 :timed-p t
            :burst (list (cons "quick question" t2) "did deploy finish?"))
           (let ((user-msgs (remove-if-not
                             (lambda (m) (string= "user" (enchiridion.llm:message-role m)))
                             (mid-turn-backend-seen-messages backend))))
             (ok (= 3 (length user-msgs)))
             (ok (search "hey" (enchiridion.llm:message-content (first user-msgs))))
             (ok (search "quick question" (enchiridion.llm:message-content (second user-msgs))))
             (ok (search "did deploy finish?" (enchiridion.llm:message-content (third user-msgs)))))
           (let ((rows (enchiridion.memory.store:query-rows
                        store "SELECT body FROM turns WHERE role = 'user' ORDER BY id ASC")))
             (ok (equal '("hey" "quick question" "did deploy finish?")
                        (mapcar (lambda (row) (enchiridion.memory.store:field row "body"))
                                rows)))))
      (enchiridion.memory.store:close-store store)
      (uiop:delete-directory-tree directory
                                  :validate t :if-does-not-exist :ignore))))

(defstruct (silent-tool-backend (:constructor make-silent-tool-backend))
  (calls 0 :type integer))

(defmethod enchiridion.llm:complete ((backend silent-tool-backend) messages
                                     &key model tools budget)
  (declare (ignore messages model tools budget))
  (incf (silent-tool-backend-calls backend))
  (if (= 1 (silent-tool-backend-calls backend))
      (enchiridion.llm::%make-completion
       :text "" :model "silent-tool-model" :input-tokens 5 :output-tokens 2
       :tool-calls (list (enchiridion.llm::%make-tool-call
                          :id "chk-1" :name "check-only" :arguments "{}")))
      (enchiridion.llm::%make-completion
       :text enchiridion.kernel::+no-reply-text+
       :model "silent-tool-model" :input-tokens 8 :output-tokens 1)))

(defmethod enchiridion.llm:model-capabilities ((backend silent-tool-backend))
  (declare (ignore backend))
  '(:tools t))

(defmethod enchiridion.llm:backend-name ((backend silent-tool-backend))
  (declare (ignore backend))
  "silent-tool")

(deftest silent-turn-succeeds-after-a-tool-round-and-writes-no-final-assistant-row ()
  (enchiridion.tools:clear-registry)
  (let* ((directory (uiop:ensure-directory-pathname
                     (merge-pathnames
                      (format nil "enchiridion-silent-tool-~D/"
                              (random most-positive-fixnum))
                      (uiop:ensure-directory-pathname *default-pathname-defaults*))))
         (store (enchiridion.memory.store:open-store
                 :path (merge-pathnames "memory.db" directory)))
         (backend (make-silent-tool-backend))
         (agent (enchiridion.kernel:make-agent
                 :backend backend
                 :blocks (list (make-test-block "voice"))
                 :tools-p t :tool-rounds 4))
         (session (enchiridion.kernel:make-session :agent agent))
         (runs 0))
    (unwind-protect
         (progn
           (enchiridion.tools:define-tool "check-only"
             :description "Check state."
             :schema (:object)
             :handler (lambda (arguments)
                        (declare (ignore arguments))
                        (incf runs)
                        "nothing urgent"))
           (multiple-value-bind (completion proposal silent-p)
               (enchiridion.kernel:run-turn
                agent "just checking"
                :session session :store store :channel :fluxer
                :allow-silence-p t)
             (ng proposal)
             (ok silent-p)
             (ok (= 1 runs))
             (ok (string= "" (enchiridion.llm:completion-text completion)))
             (let ((assistant-rows
                     (enchiridion.memory.store:query-rows
                      store "SELECT id FROM turns WHERE role = 'assistant'")))
               (ok (null assistant-rows)))))
      (enchiridion.tools:clear-registry)
      (enchiridion.memory.store:close-store store)
      (uiop:delete-directory-tree directory
                                  :validate t :if-does-not-exist :ignore))))

(deftest classify-usage-verdicts-distinguishes-hits-expiries-and-unexplained-rewrites ()
  (let* ((rows
           (list
            (enchiridion.kernel::%make-spend-row
             :model "claude" :input 100 :output 10 :cache-read 0 :cache-write 90
             :cache-read-reported-p t :cache-write-reported-p t
             :channel :cli :lineage "lin-a" :time 1000)
            (enchiridion.kernel::%make-spend-row
             :model "claude" :input 110 :output 10 :cache-read 90 :cache-write 0
             :cache-read-reported-p t :cache-write-reported-p t
             :channel :cli :lineage "lin-a" :time 1060)
            (enchiridion.kernel::%make-spend-row
             :model "claude" :input 120 :output 10 :cache-read 90 :cache-write 20
             :cache-read-reported-p t :cache-write-reported-p t
             :channel :cli :lineage "lin-a" :time 1120)
            (enchiridion.kernel::%make-spend-row
             :model "claude" :input 120 :output 10 :cache-read 0 :cache-write 110
             :cache-read-reported-p t :cache-write-reported-p t
             :channel :cli :lineage "lin-a" :time 1200)
            (enchiridion.kernel::%make-spend-row
             :model "claude" :input 120 :output 10 :cache-read 0 :cache-write 110
             :cache-read-reported-p t :cache-write-reported-p t
             :channel :cli :lineage "lin-a" :time 1700)
            (enchiridion.kernel::%make-spend-row
             :model "claude" :input 50 :output 10 :cache-read 0 :cache-write 0
             :cache-read-reported-p t :cache-write-reported-p t
             :channel :cli :lineage "lin-a" :time 1750)
            (enchiridion.kernel::%make-spend-row
             :model "other" :input 50 :output 10 :cache-read 0 :cache-write 0
             :cache-read-reported-p nil :cache-write-reported-p nil
             :channel :cli :lineage "lin-b" :time 1760)))
         (report (enchiridion.kernel:classify-usage-verdicts rows :ttl-seconds 300))
         (verdicts (mapcar (lambda (row) (getf row :verdict))
                           (getf report :rows))))
    (ok (= 7 (getf report :calls)))
    (ok (= 180 (getf report :cache-read)))
    (ok (= 330 (getf report :cache-write)))
    (ok (equal '(:first-write :hit :hit+extend :rewrite-unexplained
                 :rewrite-expired :empty :unreported)
               verdicts))
    (ok (plusp (getf report :hit-ratio)))))

(defstruct (pre-stop-backend (:constructor make-pre-stop-backend))
  (replies '() :type list)
  (transcripts '() :type list))

(defmethod enchiridion.llm:complete ((backend pre-stop-backend) messages
                                     &key model tools budget)
  (declare (ignore model tools budget))
  (push messages (pre-stop-backend-transcripts backend))
  (or (pop (pre-stop-backend-replies backend))
      (enchiridion.llm::%make-completion
       :text "final" :model "pre-stop-model" :input-tokens 5 :output-tokens 2)))

(defmethod enchiridion.llm:model-capabilities ((backend pre-stop-backend))
  (declare (ignore backend))
  '(:tools nil))

(defmethod enchiridion.llm:backend-name ((backend pre-stop-backend))
  (declare (ignore backend))
  "pre-stop")

(deftest pre-stop-continuation-preserves-assistant-turn-resets-silence-and-persists-one-final ()
  (enchiridion.hooks:clear-hooks)
  (let* ((directory (uiop:ensure-directory-pathname
                     (merge-pathnames
                      (format nil "enchiridion-pre-stop-~D/"
                              (random most-positive-fixnum))
                      (uiop:ensure-directory-pathname *default-pathname-defaults*))))
         (store (enchiridion.memory.store:open-store
                 :path (merge-pathnames "memory.db" directory))))
    (unwind-protect
         (progn
           (testing "non-blank draft is appended as assistant before continue-prompt and only final reply has final_p=1"
             (let ((continued nil))
               (enchiridion.hooks:register-hook
                "continue-once" :pre-stop
                (lambda (payload state)
                  (declare (ignore payload state))
                  (unless continued
                    (setf continued t)
                    '(:continue-prompt "Double-check your work.")))))
             (let* ((backend (make-pre-stop-backend
                              :replies
                              (list
                               (enchiridion.llm::%make-completion
                                :text "draft answer" :model "pre-stop-model"
                                :input-tokens 5 :output-tokens 2)
                               (enchiridion.llm::%make-completion
                                :text "checked answer" :model "pre-stop-model"
                                :input-tokens 5 :output-tokens 2))))
                    (agent (enchiridion.kernel:make-agent
                            :backend backend
                            :blocks (list (make-test-block "voice"))
                            :tools-p nil :tool-rounds 4))
                    (session (enchiridion.kernel:make-session :agent agent)))
               (multiple-value-bind (completion proposal silent-p)
                   (enchiridion.kernel:run-turn agent "please check"
                                                :session session :store store :channel :cli)
                 (declare (ignore proposal))
                 (ng silent-p)
                 (ok (string= "checked answer" (enchiridion.llm:completion-text completion)))
                 ;; Second call's transcript has assistant("draft answer") before user("Double-check your work.").
                 (let* ((second-call (first (pre-stop-backend-transcripts backend)))
                        (tail (last second-call 2)))
                   (ok (= 2 (length tail)))
                   (ok (string-equal "assistant" (string (enchiridion.llm:message-role (first tail)))))
                   (ok (string= "draft answer" (enchiridion.llm:message-content (first tail))))
                   (ok (string-equal "user" (string (enchiridion.llm:message-role (second tail)))))
                   (ok (string= "Double-check your work." (enchiridion.llm:message-content (second tail)))))
                 ;; Store has intermediate draft with final_p=0 and only one final_p=1 assistant row.
                 (let ((rows (enchiridion.memory.store:query-rows
                              store
                              "SELECT body, final_p FROM episodes WHERE role = 'assistant' ORDER BY id")))
                   (ok (= 2 (length rows)))
                   (ok (string= "draft answer" (enchiridion.memory.store:field (first rows) "body")))
                   (ok (= 0 (enchiridion.memory.store:field (first rows) "final_p")))
                   (ok (string= "checked answer" (enchiridion.memory.store:field (second rows) "body")))
                   (ok (= 1 (enchiridion.memory.store:field (second rows) "final_p")))))))
           (enchiridion.hooks:clear-hooks)
           (testing "pre-stop continuation after [enchiridion:no-reply] resets silent-p to NIL"
             (let ((continued nil))
               (enchiridion.hooks:register-hook
                "continue-silent" :pre-stop
                (lambda (payload state)
                  (declare (ignore payload state))
                  (unless continued
                    (setf continued t)
                    '(:continue-prompt "Actually, please answer.")))))
             (let* ((backend (make-pre-stop-backend
                              :replies
                              (list
                               (enchiridion.llm::%make-completion
                                :text enchiridion.kernel::+no-reply-text+
                                :model "pre-stop-model" :input-tokens 5 :output-tokens 2)
                               (enchiridion.llm::%make-completion
                                :text "real answer" :model "pre-stop-model"
                                :input-tokens 5 :output-tokens 2))))
                    (agent (enchiridion.kernel:make-agent
                            :backend backend
                            :blocks (list (make-test-block "voice"))
                            :tools-p nil :tool-rounds 4)))
               (multiple-value-bind (completion proposal silent-p)
                   (enchiridion.kernel:run-turn agent "hello?" :channel :fluxer :allow-silence-p t)
                 (declare (ignore proposal))
                 (ng silent-p)
                 (ok (string= "real answer" (enchiridion.llm:completion-text completion)))))))
      (enchiridion.hooks:clear-hooks)
      (enchiridion.memory.store:close-store store)
      (uiop:delete-directory-tree directory :validate t :if-does-not-exist :ignore))))

(deftest a-new-tick-resets-per-tick-budget-accounting ()
  (let* ((agent (enchiridion.kernel:make-agent
                 :blocks (list (make-test-block "identity"))
                 :backend (make-fake-backend)
                 :budget '(:max-tokens-per-tick 5)))
         (completion (enchiridion.llm::%make-completion
                      :text "x" :model "fake-model"
                      :input-tokens 4 :output-tokens 4)))
    (ng (enchiridion.kernel:budget-exhausted-p agent :window :tick))
    (enchiridion.kernel:record-spend agent completion)
    (ok (enchiridion.kernel:budget-exhausted-p agent :window :tick))
    (ok (= 8 (enchiridion.kernel::spend-total agent :window :tick)))
    (enchiridion.kernel::mark-tick-start agent)
    (ng (enchiridion.kernel:budget-exhausted-p agent :window :tick))
    (ok (zerop (enchiridion.kernel::spend-total agent :window :tick)))
    (ok (= 8 (enchiridion.kernel::spend-total agent :window :day)))
    (enchiridion.kernel:record-spend agent completion)
    (ok (= 8 (enchiridion.kernel::spend-total agent :window :tick)))
    (ok (= 16 (enchiridion.kernel::spend-total agent :window :day)))))

(deftest channel-turns-record-derived-provenance-and-authority ()
  (let* ((directory (uiop:ensure-directory-pathname
                     (merge-pathnames
                      (format nil "enchiridion-provenance-~D/"
                              (random most-positive-fixnum))
                      (uiop:ensure-directory-pathname *default-pathname-defaults*))))
         (store (enchiridion.memory.store:open-store
                 :path (merge-pathnames "memory.db" directory))))
    (unwind-protect
         (let ((agent (enchiridion.kernel:make-agent
                       :backend (make-fake-backend)
                       :blocks (list (make-test-block "identity"))
                       :tools-p nil)))
           (enchiridion.kernel:run-turn agent "web turn" :channel :http :store store)
           (enchiridion.kernel:run-turn agent "room turn" :channel :fluxer
                                        :private-p nil :store store)
           (enchiridion.kernel:run-turn agent "dm turn" :channel :fluxer :store store)
           (let ((rows (enchiridion.memory.store::query-rows
                        store "SELECT provenance, authority FROM episodes
                               WHERE role = 'user' ORDER BY id")))
             (ok (= 3 (length rows)))
             (ok (string= "external" (getf (first rows) :provenance)))
             (ok (< (getf (first rows) :authority) 5))
             (ok (string= "external" (getf (second rows) :provenance)))
             (ok (< (getf (second rows) :authority) 5))
             (ok (string= "owner" (getf (third rows) :provenance)))
             (ok (= 5 (getf (third rows) :authority)))))
      (enchiridion.memory.store:close-store store)
      (uiop:delete-directory-tree directory :validate t :if-does-not-exist :ignore))))

(deftest turns-expose-active-channel-and-history-channels ()
  (let* ((directory (uiop:ensure-directory-pathname
                     (merge-pathnames
                      (format nil "enchiridion-channel-vis-~D/" (random most-positive-fixnum))
                      (uiop:ensure-directory-pathname *default-pathname-defaults*))))
         (store (enchiridion.memory.store:open-store
                 :path (merge-pathnames "memory.db" directory)))
         (backend (make-fake-backend))
         (agent (enchiridion.kernel:make-agent
                 :backend backend
                 :blocks (list (make-test-block "identity"))
                 :tools-p nil))
         (session (enchiridion.kernel:make-session :agent agent)))
    (unwind-protect
         (progn
           (enchiridion.kernel:run-turn agent "hello on discord"
                                        :channel :discord :private-p t
                                        :session session :store store)
           (let ((sys1 (enchiridion.llm:message-content (first (fake-backend-transcript backend)))))
             (ok (search "Channel: discord (private DM)" sys1)))
           (enchiridion.kernel:run-turn agent "switching to fluxer"
                                        :channel :fluxer :private-p t
                                        :session session :store store)
           (let* ((transcript (fake-backend-transcript backend))
                  (sys2 (enchiridion.llm:message-content (first transcript)))
                  (earlier (find-if (lambda (m)
                                      (and (string= "user" (enchiridion.llm:message-role m))
                                           (search "hello on discord"
                                                   (enchiridion.llm:message-content m))))
                                    (butlast transcript))))
             (ok (search "Channel: fluxer (private DM)" sys2))
             (ok earlier)
             (ok (search "[discord]" (enchiridion.llm:message-content earlier))))
           (enchiridion.kernel:run-turn agent "public ask"
                                        :channel :discord :private-p nil
                                        :session session :store store)
           (ok (search "Channel: discord (public channel)"
                       (enchiridion.llm:message-content (first (fake-backend-transcript backend))))))
      (enchiridion.memory.store:close-store store)
      (uiop:delete-directory-tree directory :validate t :if-does-not-exist :ignore))))

(defstruct empty-then-reply-backend
  (calls 0 :type integer)
  (transcripts '() :type list))

(defmethod enchiridion.llm:complete ((backend empty-then-reply-backend) messages &key model tools budget)
  (declare (ignore model tools budget))
  (incf (empty-then-reply-backend-calls backend))
  (push messages (empty-then-reply-backend-transcripts backend))
  (if (= 1 (empty-then-reply-backend-calls backend))
      (enchiridion.llm::%make-completion :text "" :model "fake" :stop-reason "end_turn")
      (enchiridion.llm::%make-completion :text "Recovered reply." :model "fake" :stop-reason "stop")))

(deftest empty-non-silent-reply-retries-once-with-feedback ()
  (let* ((backend (make-empty-then-reply-backend))
         (agent (enchiridion.kernel:make-agent :backend backend :tools-p nil)))
    (multiple-value-bind (completion proposal silent-p)
        (enchiridion.kernel:run-turn agent "Hello?" :channel :discord :allow-silence-p t)
      (declare (ignore proposal))
      (ng silent-p)
      (ok (= 2 (empty-then-reply-backend-calls backend)))
      (ok (equal "Recovered reply." (enchiridion.llm:completion-text completion)))
      (let ((retry-msg (car (last (first (empty-then-reply-backend-transcripts backend))))))
        (ok (search "previous response was empty"
                    (enchiridion.llm:message-content retry-msg)))))))
