;;;; discord-ops.lsp --- Discord-only operator commands.

(in-package #:enchiridion.channel.discord)

(defparameter +default-log-lines+ 50)
(defparameter +max-log-lines+ 1000)
(defparameter +max-log-bytes+ 262144)
(defparameter +max-log-scan-lines+ 5000)
(defparameter +max-log-line-chars+ 1000)
(defparameter +max-log-output-chars+ 12000)
(defparameter +max-log-grep-chars+ 500)
(defparameter *logs-file* nil
  "Optional log path override for tests; NIL reads ENCHIRIDION_LOG_FILE.")

(defun blank-string-p (value)
  "Return T when VALUE is not a string or holds only whitespace."
  (or (not (stringp value))
      (zerop (length (string-trim '(#\Space #\Tab #\Newline #\Return) value)))))

(defun join-arguments (arguments)
  "Join ARGUMENTS with single spaces."
  (format nil "~{~A~^ ~}" arguments))

(defun context-config (context)
  "Return the configuration carried by CONTEXT, or the active configuration."
  (or (and context (enchiridion.channel.cli:command-context-config context))
      (enchiridion:config)))

(defun context-agent-directory (context)
  "Return the agent directory carried by CONTEXT."
  (if context
      (enchiridion.channel.cli:command-context-directory context)
      (enchiridion:agent-directory)))

(defun digest-prompt (context)
  "Anchor the catch-up before the current command enters the transcript."
  (let* ((store (and context (enchiridion.channel.cli:command-context-store context)))
         (row (and store
                   (first (ignore-errors
                            (enchiridion.memory.store:query-rows
                             store "SELECT ts FROM episodes
                                      WHERE role = 'user' AND provenance = 'owner'
                                        AND channel IN ('cli', 'discord', 'fluxer')
                                      ORDER BY id DESC LIMIT 1")))))
         (time (getf row :ts)))
    (format nil "Give me a short catch-up since my last message~@[ (~A)~]. ~
                 Check recent activity and tasks. If there's nothing new, say so."
            (and time (enchiridion.log:utc-timestamp time)))))

;;;; Presence.

(defun format-status-outcome (result text)
  "Describe status proposal RESULT for TEXT as one line."
  (let ((outcome (getf result :outcome))
        (reason (getf result :reason)))
    (case outcome
      (:applied
       (if (and (stringp reason) (plusp (length reason)))
           (format nil "Custom status saved as ~S, but ~A" text reason)
           (format nil "Custom status set to ~S." text)))
      (:cleared
       (if (and (stringp reason) (plusp (length reason)))
           (format nil "Custom status cleared locally, but ~A" reason)
           "Custom status cleared."))
      (:unchanged "Custom status unchanged.")
      (:disabled "Custom status is disabled for this channel.")
      (:refused (format nil "Custom status refused: ~A" reason))
      (t (format nil "Custom status outcome: ~A~@[ (~A)~]." outcome reason)))))

(defun report-custom-status (channel)
  "Return one line describing CHANNEL's custom status."
  (let* ((state (gateway:custom-status channel))
         (text (getf state :text))
         (live (getf state :live))
         (expires (getf state :expires)))
    (cond
      ((and (stringp text) (plusp (length text)) live)
       (let ((remaining (and (integerp expires)
                             (max 0 (- expires (get-universal-time))))))
         (if remaining
             (format nil "Current custom status: ~S (expires in ~D second~:P)."
                     text remaining)
             (format nil "Current custom status: ~S." text))))
      ((and (stringp text) (plusp (length text)))
       "No active custom status; the last one expired.")
      (t "No custom status set."))))

(defun presence-reply (channel arguments)
  "Handle /presence ARGUMENTS for CHANNEL and return one reply string."
  (unless channel
    (return-from presence-reply "No live channel is attached."))
  (unless (typep channel 'gateway:fluxer-channel)
    (return-from presence-reply "Presence requires the live Discord channel."))
  (let ((action (string-downcase (or (first arguments) "status"))))
    (cond
      ((member action '("status" "show") :test #'string=)
       (report-custom-status channel))
      ((string= action "clear")
       (if (rest arguments)
           "presence: clear takes no text."
           (format-status-outcome
            (gateway:propose-custom-status channel :clear)
            "cleared")))
      ((string= action "set")
       (let ((text (join-arguments (rest arguments))))
         (if (blank-string-p text)
             "presence: give status text after set."
             (format-status-outcome
              (gateway:propose-custom-status channel text)
              text))))
      (t
       "presence: use status, set <text>, or clear."))))

;;;; Service logs.

(defun service-log-path ()
  "Return the configured service log pathname, or NIL."
  (let ((value (or *logs-file* (uiop:getenv "ENCHIRIDION_LOG_FILE"))))
    (cond
      ((pathnamep value) value)
      ((and (stringp value)
            (plusp (length (string-trim '(#\Space #\Tab) value))))
       (pathname (string-trim '(#\Space #\Tab) value)))
      (t nil))))

(defun read-log-tail-bytes (path max-bytes)
  "Return (values OCTETS TRUNCATED-P) for at most the last MAX-BYTES of regular file PATH."
  #+sbcl
  (let* ((flags (logior sb-posix:o-rdonly sb-posix:o-nofollow sb-posix:o-nonblock))
         (fd (sb-posix:open (pathname path) flags)))
    (unwind-protect
         (let ((info (sb-posix:fstat fd)))
           (unless (eql (logand (sb-posix:stat-mode info) #o170000) #o100000)
             (error "Service log path is not a regular file: ~A" path))
           (let* ((length (sb-posix:stat-size info))
                  (start (max 0 (- length max-bytes)))
                  (in (sb-sys:make-fd-stream fd :input t
                                                :element-type '(unsigned-byte 8)
                                                :auto-close nil)))
             (unless (plusp length)
               (return-from read-log-tail-bytes
                 (values (make-array 0 :element-type '(unsigned-byte 8)) nil)))
             (let* ((buffer (make-array (- length start) :element-type '(unsigned-byte 8)))
                    (count (progn (file-position in start) (read-sequence buffer in))))
               (values (subseq buffer 0 count) (plusp start)))))
      (sb-posix:close fd)))
  #-sbcl
  (with-open-file (in path :direction :input :element-type '(unsigned-byte 8)
                           :if-does-not-exist nil)
    (unless in
      (return-from read-log-tail-bytes (values nil nil)))
    (let* ((length (file-length in)))
      (unless (and (integerp length) (plusp length))
        (return-from read-log-tail-bytes
          (values (make-array 0 :element-type '(unsigned-byte 8)) nil)))
      (let* ((start (max 0 (- length max-bytes)))
             (buffer (make-array (- length start) :element-type '(unsigned-byte 8)))
             (count (progn (file-position in start) (read-sequence buffer in))))
        (values (subseq buffer 0 count) (plusp start))))))

(defun split-log-lines (text)
  "Split TEXT into lines without newline or carriage-return characters."
  (let ((lines '()) (start 0) (length (length text)))
    (loop for index from 0 below length
          when (char= (char text index) #\Newline)
            do (push (string-right-trim '(#\Return) (subseq text start index)) lines)
               (setf start (1+ index)))
    (when (< start length)
      (push (string-right-trim '(#\Return) (subseq text start)) lines))
    (nreverse lines)))

(defun clean-log-line (line)
  "Scrub LINE of secrets, flatten controls, and bound its length."
  (let* ((flat (map 'string
                    (lambda (character)
                      (let ((code (char-code character)))
                        (if (or (< code 32) (= code 127)) #\Space character)))
                    line))
         (clean (enchiridion.llm.secrets:scrub flat)))
    (if (> (length clean) +max-log-line-chars+)
        (concatenate 'string
                     (subseq clean 0 (- +max-log-line-chars+ 12))
                     " [truncated]")
        clean)))

(defun bounded-log-lines (lines)
  (let ((chosen '()) (used 0))
    (dolist (line (reverse lines))
      (incf used (1+ (length line)))
      (when (> used +max-log-output-chars+) (return))
      (push line chosen))
    (format nil "~{~A~^~%~}" chosen)))

(defun parse-log-lines (value)
  "Parse log line count VALUE, returning an integer or NIL when invalid."
  (cond
    ((null value) +default-log-lines+)
    ((and (stringp value) (plusp (length value)) (every #'digit-char-p value))
     (let ((count (parse-integer value)))
       (when (plusp count)
         (min +max-log-lines+ count))))
    (t nil)))

(defun logs-reply (arguments)
  "Tail the configured service log for ARGUMENTS and return reply text."
  (let ((lines nil) (grep nil) (remaining arguments))
    (loop while remaining
          for argument = (pop remaining)
          do (cond
               ((string-equal argument "--lines")
                (if remaining
                    (setf lines (pop remaining))
                    (return-from logs-reply "logs: --lines needs a number.")))
               ((string-equal argument "--grep")
                (if remaining
                    (setf grep (pop remaining))
                    (return-from logs-reply "logs: --grep needs text.")))
               (t
                (return-from logs-reply
                  (format nil "logs: unknown option ~A." argument)))))
    (when (and (stringp grep) (zerop (length grep)))
      (setf grep nil))
    (let ((count (parse-log-lines lines)))
      (unless count
        (return-from logs-reply "logs: --lines takes a positive integer."))
      (when (and grep (> (length grep) +max-log-grep-chars+))
        (return-from logs-reply
          (format nil "logs: --grep is longer than ~D characters." +max-log-grep-chars+)))
      (let ((path (service-log-path)))
        (unless path
          (return-from logs-reply
            "No service log file is configured. Set ENCHIRIDION_LOG_FILE to a readable file."))
        (unless (and (probe-file path) (not (uiop:directory-pathname-p path)))
          (return-from logs-reply (format nil "Service log file not found: ~A" path)))
        (multiple-value-bind (octets truncated-p)
            (handler-case (read-log-tail-bytes path +max-log-bytes+)
              (error (condition)
                (return-from logs-reply (format nil "Could not read service logs: ~A" condition))))
          (unless octets
            (return-from logs-reply (format nil "Service log file is not readable: ~A" path)))
          (let* ((text (enchiridion.compat:decode-utf8-lenient octets))
                 (all-lines (split-log-lines text))
                 (tail-lines (if (and truncated-p all-lines)
                                 (rest all-lines)
                                 all-lines))
                 (scanned (mapcar #'clean-log-line (last tail-lines +max-log-scan-lines+)))
                 (matching (if grep
                               (remove-if-not (lambda (line) (search grep line :test #'char-equal))
                                              scanned)
                               scanned))
                 (selected (last matching count)))
            (cond (selected
                   (format nil "Last ~D service log line~:P~@[ matching ~S~]:~%~A"
                           (length selected) grep (bounded-log-lines selected)))
                  (grep (format nil "No service log lines matched ~S." grep))
                  (t "The service log is empty."))))))))

;;;; Quiet hours.

(defun format-quiet-schedule (quiet)
  "Return QUIET as a compact schedule label."
  (cond
    ((null quiet) "off")
    ((and (consp quiet) (= (length quiet) 2) (every #'integerp quiet))
     (format nil "~2,'0D:00-~2,'0D:00" (first quiet) (second quiet)))
    (t "invalid")))

(defun quiet-status-line (context)
  "Return one line describing quiet hours and the temporary override."
  (let* ((config (context-config context))
         (quiet (enchiridion:config-setting config :sleep :quiet-hours))
         (offset (enchiridion:config-setting config :sleep :utc-offset))
         (override (enchiridion.kernel::quiet-hours-override))
         (active (enchiridion.kernel::quiet-hours-active-p quiet :utc-offset offset)))
    (format nil "Quiet hours: ~A. Override: ~A. Currently ~A."
            (format-quiet-schedule quiet)
            (case override
              (:on "on (forced until restart)")
              (:off "off (disabled until restart)")
              (t "none (following config)"))
            (if active "quiet" "not quiet"))))

(defun quiet-reply (context arguments)
  "Handle /quiet ARGUMENTS and return one reply string."
  (let ((action (string-downcase (or (first arguments) "status"))))
    (cond
      ((member action '("status" "show") :test #'string=)
       (quiet-status-line context))
      ((string= action "on")
       (setf (enchiridion.kernel::quiet-hours-override) :on)
       "Quiet hours override: on (until restart). Proactive messages are paused.")
      ((string= action "off")
       (setf (enchiridion.kernel::quiet-hours-override) :off)
       "Quiet hours override: off (until restart). Proactive messages ignore configured quiet hours.")
      ((member action '("reset" "auto" "config") :test #'string=)
       (setf (enchiridion.kernel::quiet-hours-override) nil)
       "Quiet hours override cleared; following the configured schedule.")
      (t "quiet: use status, on, off, or reset."))))

;;;; Configuration summary.

(defun display-config-value (value)
  "Return VALUE as a display string, labeling NIL as default."
  (cond ((null value) "default")
        ((stringp value) (if (zerop (length value)) "default" value))
        ((keywordp value) (string-downcase (symbol-name value)))
        (t (string value))))

(defun config-llm-value (config key)
  "Return LLM option KEY from CONFIG or the shipped default."
  (let ((value (enchiridion:config-value config key :absent)))
    (if (eq value :absent)
        (enchiridion:config-value (enchiridion:default-config) key)
        value)))

(defun config-enabled-channels (config)
  "Return enabled channel names from CONFIG in table order."
  (let ((keys '()))
    (dolist (entry (append (enchiridion:config-section (enchiridion:default-config) :channels)
                           (enchiridion:config-section config :channels)))
      (pushnew (first entry) keys :test #'eq))
    (let ((names '()))
      (dolist (key (nreverse keys))
        (when (getf (enchiridion:channel-config key config) :enabled)
          (push (string-downcase (symbol-name key)) names)))
      (nreverse names))))

(defun config-summary (context)
  "Return a safe read-only summary of live startup CONFIG."
  (let* ((config (context-config context))
         (provider (config-llm-value config :provider))
         (backend (config-llm-value config :backend))
         (enabled (config-enabled-channels config))
         (http-enabled (getf (enchiridion:channel-config :http config) :enabled))
         (http-port (getf (enchiridion:channel-config :http config) :port))
         (http-bind (getf (enchiridion:channel-config :http config) :bind))
         (logging (enchiridion:config-section-value config :logging :level nil)))
    (with-output-to-string (out)
      (format out "Provider: ~A (backend ~A)~%"
              (display-config-value provider)
              (display-config-value backend))
      (format out "Models: primary=~A cheap=~A sleep=~A critic=~A~%"
              (enchiridion.llm:model-spec-label (config-llm-value config :model-primary))
              (enchiridion.llm:model-spec-label (config-llm-value config :model-cheap))
              (enchiridion.llm:model-spec-label (config-llm-value config :model-sleep))
              (enchiridion.llm:model-spec-label (config-llm-value config :model-critic)))
      (format out "Enabled channels: ~A~@[ (http ~A)~]~%"
              (if enabled (format nil "~{~A~^, ~}" enabled) "none")
              (and http-enabled
                   (format nil "~A:~A" (or http-bind "127.0.0.1") http-port)))
      (format out "Sleep: interval=~As proactive=~A~@[ -> ~A~] quiet=~A utc-offset=~A caps=~A/~A~%"
              (enchiridion:config-setting config :sleep :interval-seconds)
              (if (enchiridion:config-setting config :sleep :proactive) "on" "off")
              (and (enchiridion:config-setting config :sleep :proactive)
                   (enchiridion:config-setting config :sleep :proactive-channel))
              (format-quiet-schedule (enchiridion:config-setting config :sleep :quiet-hours))
              (or (enchiridion:config-setting config :sleep :utc-offset) "local")
              (or (enchiridion:config-setting config :sleep :max-proactive-per-day) "none")
              (or (enchiridion:config-setting config :sleep :max-proactive-unanswered) "none"))
      (format out "Proactive interval: ~As; quiet override: ~A~%"
              (enchiridion:config-setting config :sleep :proactive-interval-seconds)
              (case (enchiridion.kernel::quiet-hours-override)
                (:on "on (forced)")
                (:off "off (disabled)")
                (t "none")))
      (format out "Budget: tool-rounds=~A tokens/tick=~A tokens/day=~A~%"
              (enchiridion:config-tool-rounds config)
              (enchiridion:config-setting config :budget :max-tokens-per-tick)
              (enchiridion:config-setting config :budget :max-tokens-per-day))
      (format out "Memory: enabled=~A retrieve=~A push=~A pack-chars=~A t2=~A~%"
              (if (enchiridion:config-setting config :memory :enabled) "on" "off")
              (if (enchiridion:config-setting config :memory :retrieve) "on" "off")
              (if (enchiridion:config-setting config :memory :push) "on" "off")
              (enchiridion:config-setting config :memory :pack-chars)
              (if (enchiridion:config-setting config :memory :t2-enabled) "on" "off"))
      (format out "HTTP bind: ~A; logging: ~A"
              (if http-bind http-bind "default")
              (if (and (stringp logging) (plusp (length logging))) logging "default")))))

;;;; Paperclips.

(defun vent-reply (context arguments)
  "File one paperclip from /paperclips vent ARGUMENTS."
  (let* ((topic (first arguments))
         (title (second arguments))
         (message (join-arguments (rest (rest arguments)))))
    (when (or (blank-string-p topic) (blank-string-p title) (blank-string-p message))
      (return-from vent-reply "paperclips vent: use vent <topic> <title> <message>."))
    (let ((enchiridion.tools.builtin:*paperclip-directory* (context-agent-directory context)))
      (handler-case
          (let ((entry (enchiridion.tools.builtin:create-paperclip topic title message)))
            (format nil "Filed ~A" (enchiridion.tools.builtin:format-paperclip-line entry)))
        (error (condition)
          (format nil "paperclips vent: ~A" condition))))))

;;;; Live read-only doctor.

(defun doctor-reply (channel context)
  "Run a read-only diagnostic against CONTEXT without reloading config, secrets, or stores."
  (let* ((config (context-config context))
         (store (and context (enchiridion.channel.cli:command-context-store context)))
         (broker (and context (enchiridion.channel.cli:command-context-broker context)))
         (supervisor (and context (enchiridion.channel.cli:command-context-supervisor context))))
    (with-output-to-string (out)
      (format out "doctor git: ~A~%"
              (if (ignore-errors (enchiridion.git:git-available-p)) "ok (available)" "fail (missing)"))
      (format out "doctor config: ok (live in-memory)~%")
      (dolist (warning (ignore-errors (enchiridion:config-warnings config)))
        (format out "doctor config warning: ~A~%" warning))
      (dolist (name (remove-duplicates
                     (ignore-errors (enchiridion.llm:provider-key-names config))
                     :test #'string=))
        (let ((value (enchiridion.llm.secrets:secret-value name)))
          (format out "doctor provider key ~A: ~:[missing~;present~]~%"
                  name (and value (plusp (length value))))))
      (if store
          (handler-case
              (let* ((newest (first (enchiridion.memory.store:recent-turns store :limit 1)))
                     (pending (enchiridion.memory.store:count-tasks store :status :pending))
                     (running (enchiridion.memory.store:count-tasks store :status :running))
                     (failed (enchiridion.memory.store:count-tasks store :status :failed))
                     (usage-rows (enchiridion.memory.store:recent-usage-rows store :limit 200))
                     (verdicts (and usage-rows
                                    (enchiridion.kernel:classify-usage-verdicts usage-rows))))
                (format out "doctor store: ok (live)~%")
                (if newest
                    (format out "doctor last turn: ~A (~A ~A)~%"
                            (enchiridion.log:utc-timestamp
                             (enchiridion.memory.store:turn-row-ts newest))
                            (enchiridion.memory.store:turn-row-channel newest)
                            (enchiridion.memory.store:turn-row-role newest))
                    (format out "doctor last turn: none~%"))
                (format out "doctor tasks: ~D pending, ~D running, ~D failed~%"
                        pending running failed)
                (if (and verdicts (plusp (getf verdicts :calls)))
                    (format out "doctor cache verdicts: ~D calls, ~D% hit~%"
                            (getf verdicts :calls)
                            (round (* 100.0 (getf verdicts :hit-ratio))))
                    (format out "doctor cache verdicts: none~%")))
            (error (condition)
              (format out "doctor store: fail (~A)~%" (type-of condition))))
          (format out "doctor store: none attached~%"))
      (format out "doctor broker: ~A~%"
              (cond ((null broker) "none")
                    ((ignore-errors (enchiridion.tools.broker:broker-running-p broker)) "ok (running)")
                    (t "stopped")))
      (when (and channel (typep channel 'discord-channel) (registration-error channel))
        (format out "doctor discord commands: fail (~A)~%" (registration-error channel)))
      (when supervisor
        (format out "doctor supervisor: ~A~:[~; (paused)~]"
                (if (enchiridion.supervisor:supervisor-running-p supervisor) "running" "stopped")
                (enchiridion.supervisor:supervisor-paused-p supervisor))))))

;;;; Stop.

(defun stop-reply (channel)
  "Cancel the in-flight turn on CHANNEL and return one reply string."
  (cond
    ((null channel) "No live channel is attached.")
    (t
     (case (cancel-current-turn channel)
       (:requested "Cancellation requested.")
       (:delivering "The reply is already being sent.")
       (t "There is no turn in flight.")))))

;;;; Dispatch.

(defun run-extra-command (channel context name arguments)
  "Run Discord-only command NAME with ARGUMENTS for CHANNEL and return text."
  (cond
    ((string= name "doctor") (doctor-reply channel context))
    ((string= name "presence") (presence-reply channel arguments))
    ((string= name "logs") (logs-reply arguments))
    ((string= name "quiet") (quiet-reply context arguments))
    ((string= name "config") (config-summary context))
    ((string= name "stop") (stop-reply channel))
    ((and (string= name "paperclips")
          (first arguments)
          (string-equal (first arguments) "vent"))
     (vent-reply context (rest arguments)))
    (t (format nil "Unknown Discord command: ~A." name))))
