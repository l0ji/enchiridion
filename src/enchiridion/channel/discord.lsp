;;;; discord.lsp --- Discord v10 direct messages and guild interactions.

(in-package #:enchiridion.channel.discord)

(defparameter +api+ "https://discord.com/api/v10")
(defconstant +intents+ (logior (ash 1 12) (ash 1 14))) ; Direct messages and DM typing
(defparameter *interaction-lifetime-seconds* 840
  "Usable lifetime of a Discord interaction token (14m, leaving 60s delivery margin).")
(defparameter *shutdown-deferral-budget-seconds* 2
  "Wall-clock budget for completing queued deferred interactions at shutdown.")
(defparameter *registration-retry-delays* '(0.5 1.5 3.0)
  "Backoff delays in seconds for retrying transient command registration failures.")
(defvar *cancel-p* nil)

(defclass discord-channel (gateway:fluxer-channel)
  ((context :reader command-context :initarg :context :initform nil :type t)
   (application :accessor application :initform nil :type (or null string))
   (registered :accessor registered :initform nil :type list)
   (registration-state :accessor registration-state :initform nil
                       :type (member nil :pending :ok :failed))
   (registration-error :accessor registration-error :initform nil :type (or null string))
   (resume-url :accessor resume-url :initform nil :type (or null string))
   (turn-state :accessor turn-state :initform nil
               :type (member nil :inferring :cancelled :delivering))
   (requests :accessor requests :initform nil :type list)
   (control-requests :accessor control-requests :initform nil :type list)
   (stop-requests :accessor stop-requests :initform nil :type list)
   (registration-thread :accessor registration-thread :initform nil :type t)
   (control-waiters :accessor control-waiters :initform nil :type list)
   (admin-lock :reader admin-lock :initform (bordeaux-threads:make-lock "discord admin")))
  (:default-initargs :name "discord" :service :discord :rest-base +api+))

(declaim (ftype (function (&key (:turn t) (:config t) (:context t) (:followups-p boolean))
                          discord-channel)
                make-discord-channel))

(defun make-discord-channel (&key turn config context (followups-p t))
  (make-instance 'discord-channel :turn turn :config config
                 :context context :followups-p followups-p))

(declaim (ftype (function (discord-channel) (member nil :requested :delivering))
                cancel-current-turn))

(defun cancel-current-turn (channel)
  (bordeaux-threads:with-lock-held ((gateway::fluxer-channel-pending-lock channel))
    (case (turn-state channel)
      (:inferring
       (setf (turn-state channel) :cancelled)
       :requested)
      (:cancelled :requested)
      (:delivering :delivering)
      (t nil))))

(defmethod gateway::login-frame ((channel discord-channel))
  (let ((frame (gateway::identify-frame (gateway::fluxer-channel-token channel))))
    (setf (getf (getf frame :d) :intents) +intents+)
    frame))

(defmethod gateway::status-frame ((channel discord-channel) text)
  (list :op 3 :d (list :since gateway::+json-null+ :status "online" :afk nil
                       :activities (if text
                                       (vector (list :type 4 :name "custom" :state text))
                                       #()))))

(defun gateway-url (url)
  (when (and (stringp url) (uiop:string-prefix-p "wss://" url))
    (concatenate 'string url "?v=10&encoding=json")))

(defmethod gateway::gateway-address ((channel discord-channel))
  (or (and (gateway::resume-open-p channel) (resume-url channel))
      (gateway::discover-gateway (gateway::fluxer-channel-token channel) +api+ #'gateway-url)))

(defmethod gateway::invalid-session ((channel discord-channel) socket resumable-p)
  (unless resumable-p (gateway::note-fresh-session channel))
  (gateway::close-socket socket))

(defmethod gateway::retry-session-p ((channel discord-channel) code)
  (when (member code '(4007 4009)) (gateway::note-fresh-session channel))
  (not (member code '(4004 4010 4011 4012 4013 4014))))

;;;; Command registration and interaction webhooks.

(declaim (ftype (function (&key (:guild-only-p t) (:integration-types t) (:contexts t)
                                        (:default-member-permissions t))
                                  vector)
                        command-definitions)
         (ftype (function (t) (values string list boolean &rest t)) parse-command)
         (ftype (function (t) string) digest-prompt)
         (ftype (function (t t string list) string) run-admin-command)
         (ftype (function (t list) boolean) mutating-admin-command-p))

(defun snowflake-p (id)
  (and (stringp id) (<= 1 (length id) 20) (every (lambda (c) (char<= #\0 c #\9)) id)))

(defun operator-p (channel id)
  (and (snowflake-p id)
       (equal id (channel::channel-operator-user :discord (gateway::channel-options channel)))))

(defun guild-id (channel)
  (let ((id (getf (gateway::channel-options channel) :guild-id)))
    (and (snowflake-p id) id)))

(defun request (method path &key data token (timeout 10) body content-type (retries 2))
  (let ((rate-limits 0)
        (gateway::*send-deadline* (+ (gateway::real-seconds) (+ timeout (* retries 10)))))
    (loop
      (handler-case
          (let ((enchiridion.llm::*http-deadline-limit-seconds* timeout))
            (return
              (enchiridion.llm::bounded-http-request
               (enchiridion.llm:make-http-request
                :url (concatenate 'string +api+ path) :timeout timeout
                :headers (if token (gateway::bot-headers token)
                             (list (cons :content-type (or content-type "application/json"))))
                :body (or body (and data (gateway::json-text data)) ""))
               :method method :body-limit 524288)))
        (dexador.error:http-request-failed (failure)
          (let ((status (dexador.error:response-status failure))
                (payload (dexador.error:response-body failure)))
            (if (and (eql status 429) (< rate-limits retries))
                (progn
                  (incf rate-limits)
                  (gateway::wait-to-retry
                   (or (gateway::retry-after-seconds payload)
                       (gateway::next-backoff rate-limits))))
                (error failure))))))))

(defun transient-registration-error-p (condition)
  "Return T when CONDITION looks transient and worth retrying for command registration."
  (if (typep condition 'dexador.error:http-request-failed)
      (let ((status (dexador.error:response-status condition)))
        (or (null status) (eql status 429) (eql status 408) (>= status 500)))
      t))

(defun sleep-stop-aware (channel seconds)
  (let ((end (+ (gateway::real-seconds) seconds)))
    (loop while (and (not (gateway::fluxer-channel-stopping-p channel))
                     (< (gateway::real-seconds) end))
          do (sleep (max 0 (min 0.05 (- end (gateway::real-seconds))))))))

(defun register-commands (channel application guild)
  (let ((key (list application guild)))
    (bordeaux-threads:with-lock-held ((gateway::fluxer-channel-pending-lock channel))
      (when (or (equal key (registered channel))
                (eq (registration-state channel) :pending))
        (return-from register-commands nil))
      (setf (registration-state channel) :pending
            (registration-error channel) nil))
    (let ((delays *registration-retry-delays*)
          (guild-done (null guild))
          (dm-done nil)
          (done nil))
      (unwind-protect
           (loop
             (when (gateway::fluxer-channel-stopping-p channel)
               (return nil))
             (handler-case
                 (progn
                   (unless guild-done
                     (request :put (format nil "/applications/~A/guilds/~A/commands" application guild)
                              :token (gateway::fluxer-channel-token channel)
                              :data (command-definitions :guild-only-p t
                                                         :default-member-permissions "0"))
                     (setf guild-done t))
                   (unless dm-done
                     (request :put (format nil "/applications/~A/commands" application)
                              :token (gateway::fluxer-channel-token channel)
                              :data (command-definitions :integration-types #(0) :contexts #(1)
                                                         :default-member-permissions "0"))
                     (setf dm-done t))
                   (bordeaux-threads:with-lock-held ((gateway::fluxer-channel-pending-lock channel))
                     (setf (registered channel) key
                           (registration-state channel) :ok
                           (registration-error channel) nil))
                   (setf done t)
                   (return t))
               (error (condition)
                 (let ((reason (format nil "~A" (type-of condition))))
                   (if (and delays (transient-registration-error-p condition)
                            (not (gateway::fluxer-channel-stopping-p channel)))
                       (let ((delay (pop delays)))
                         (gateway::note "Discord command registration failed (~A); retrying in ~As."
                                        reason delay)
                         (sleep-stop-aware channel delay))
                       (progn
                         (bordeaux-threads:with-lock-held ((gateway::fluxer-channel-pending-lock channel))
                           (setf (registration-state channel) :failed
                                 (registration-error channel) reason))
                         (gateway::note "Discord command registration failed (~A)." reason)
                         (return nil)))))))
        (unless done
          (bordeaux-threads:with-lock-held ((gateway::fluxer-channel-pending-lock channel))
            (when (eq (registration-state channel) :pending)
              (setf (registration-state channel) nil))))))))

(defun spawn-request-thread (channel function name)
  (let ((http-fn enchiridion.llm::*http-request-function*))
    (bordeaux-threads:make-thread
     (lambda ()
       ;; HTTP conditions may contain the interaction token in the URL
       (let ((gateway::*send-channel* channel)
             (enchiridion.llm::*http-request-function* http-fn))
         (handler-case (funcall function)
           (error (condition)
             (gateway::note "Discord request failed (~A)." (type-of condition))))))
     :name name)))

(defun start-request (channel function)
  "Start FUNCTION on the bounded slow-request pool. Return T when accepted, NIL when full."
  (bordeaux-threads:with-lock-held ((gateway::fluxer-channel-pending-lock channel))
    (unless (gateway::fluxer-channel-stopping-p channel)
      (setf (requests channel) (remove-if-not #'bordeaux-threads:thread-alive-p (requests channel)))
      (when (< (length (requests channel)) 8)
        (push (spawn-request-thread channel function "enchiridion discord request")
              (requests channel))
        t))))

(defun start-control-request (channel function)
  "Start FUNCTION on the bounded ACK/denial lane (cap 4)."
  (bordeaux-threads:with-lock-held ((gateway::fluxer-channel-pending-lock channel))
    (unless (gateway::fluxer-channel-stopping-p channel)
      (setf (control-requests channel)
            (remove-if-not #'bordeaux-threads:thread-alive-p (control-requests channel)))
      (if (< (length (control-requests channel)) 4)
          (progn
            (push (spawn-request-thread channel function "enchiridion discord control")
                  (control-requests channel))
            t)
          (progn
            (gateway::note "Discord control request limit reached.")
            nil)))))

(defun start-stop-request (channel function)
  "Start authorized /stop on its own reserved lane (cap 2), isolated from denials and admin work."
  (bordeaux-threads:with-lock-held ((gateway::fluxer-channel-pending-lock channel))
    (unless (gateway::fluxer-channel-stopping-p channel)
      (setf (stop-requests channel)
            (remove-if-not #'bordeaux-threads:thread-alive-p (stop-requests channel)))
      (when (< (length (stop-requests channel)) 2)
        (push (spawn-request-thread channel function "enchiridion discord stop")
              (stop-requests channel))
        t))))

(defun call-control (channel function)
  ;; Track all active control threads so overlapping control PATCHes never clobber one another
  (let ((me (bordeaux-threads:current-thread))
        (lock (gateway::fluxer-channel-pending-lock channel)))
    (bordeaux-threads:with-lock-held (lock)
      (pushnew me (control-waiters channel)))
    (unwind-protect (funcall function)
      (bordeaux-threads:with-lock-held (lock)
        (setf (control-waiters channel) (delete me (control-waiters channel)))))))

(defmethod gateway::shutdown :after ((channel discord-channel))
  ;; Control waiters can be waiting for this very shutdown to complete
  (let* ((deadline (+ (gateway::real-seconds) gateway::+stop-join-seconds+))
         (threads (bordeaux-threads:with-lock-held ((gateway::fluxer-channel-pending-lock channel))
                    (let ((waiters (control-waiters channel))
                          (all (append (requests channel)
                                       (control-requests channel)
                                       (stop-requests channel)
                                       (when (registration-thread channel)
                                         (list (registration-thread channel))))))
                      (remove-if (lambda (th) (member th waiters)) all)))))
    (dolist (thread threads)
      (unless (eq thread (bordeaux-threads:current-thread))
        (gateway::join-thread-bounded thread (max 0 (- deadline (gateway::real-seconds))))))
    (bordeaux-threads:with-lock-held ((gateway::fluxer-channel-pending-lock channel))
      (setf (requests channel)
            (remove-if-not #'bordeaux-threads:thread-alive-p (requests channel))
            (control-requests channel)
            (remove-if-not #'bordeaux-threads:thread-alive-p (control-requests channel))
            (stop-requests channel)
            (remove-if-not #'bordeaux-threads:thread-alive-p (stop-requests channel))
            (registration-thread channel)
            (and (registration-thread channel)
                 (bordeaux-threads:thread-alive-p (registration-thread channel))
                 (registration-thread channel))))))

(defmethod channel:channel-finish ((channel discord-channel))
  "Wait briefly for all in-flight control replies (such as /stop-if-idle) after shutdown."
  (let ((deadline (+ (gateway::real-seconds) gateway::+stop-join-seconds+))
        (waiters (bordeaux-threads:with-lock-held ((gateway::fluxer-channel-pending-lock channel))
                   (copy-list (control-waiters channel)))))
    (dolist (waiter waiters)
      (when (and waiter
                 (not (eq waiter (bordeaux-threads:current-thread)))
                 (bordeaux-threads:thread-alive-p waiter))
        (gateway::join-thread-bounded waiter (max 0 (- deadline (gateway::real-seconds)))))))
  nil)

(defmethod channel:channel-drained-p ((channel discord-channel))
  (and (call-next-method)
       (bordeaux-threads:with-lock-held ((gateway::fluxer-channel-pending-lock channel))
         (let ((waiters (control-waiters channel)))
           (not (some (lambda (thread)
                        (and (not (member thread waiters))
                             (bordeaux-threads:thread-alive-p thread)))
                      (requests channel)))))))

(defstruct interaction
  id token application author name arguments private-p dm-p replied-p
  (received-at (gateway::real-seconds))
  deadline)

(defun interaction-deadline-seconds (interaction)
  (or (interaction-deadline interaction)
      (+ (or (interaction-received-at interaction) (gateway::real-seconds))
         *interaction-lifetime-seconds*)))

(defun interaction-expired-p (interaction)
  (>= (gateway::real-seconds) (interaction-deadline-seconds interaction)))

(defmethod gateway::discard-pending-items ((channel discord-channel) items)
  "Best-effort finish queued deferred slash interactions within a bounded shutdown budget."
  (let ((budget-end (+ (gateway::real-seconds) *shutdown-deferral-budget-seconds*))
        (gateway::*send-channel* channel)
        (gateway::*allow-retry-while-stopping* t))
    (dolist (item items)
      (when (and (interaction-p item)
                 (not (interaction-replied-p item))
                 (not (interaction-expired-p item)))
        (let ((left (- budget-end (gateway::real-seconds))))
          (when (<= left 0.05) (return))
          (handler-case
              (request :patch (webhook-path item)
                       :timeout (max 1 (floor left)) :retries 0
                       :data (gateway::message-body
                              "I'm shutting down; please try again shortly."
                              nil :suppress-mentions-p t))
            (error () nil))))))
  nil)

(defun acknowledge (interaction &optional denial)
  (request :post (format nil "/interactions/~A/~A/callback"
                         (interaction-id interaction) (interaction-token interaction))
           :timeout 2 :retries 0
           :data (cond (denial (list :type 4 :data (list :content denial :flags 64)))
                       ((interaction-private-p interaction) '(:type 5 :data (:flags 64)))
                       (t '(:type 5)))))

(defun webhook-path (interaction)
  (format nil "/webhooks/~A/~A~A" (interaction-application interaction)
          (interaction-token interaction)
          (if (interaction-replied-p interaction) "" "/messages/@original")))

(defun send-file (interaction text)
  (let* ((boundary (enchiridion.llm::new-session-id))
         (crlf (coerce '(#\Return #\Newline) 'string))
         (body (with-output-to-string (out)
                 (flet ((line (value) (write-string value out) (write-string crlf out)))
                   (line (concatenate 'string "--" boundary))
                   (line "Content-Disposition: form-data; name=\"payload_json\"")
                   (line "Content-Type: application/json")
                   (line "")
                   (line (gateway::json-text '(:attachments #((:id 0 :filename "output.txt")))))
                   (line (concatenate 'string "--" boundary))
                   (line "Content-Disposition: form-data; name=\"files[0]\"; filename=\"output.txt\"")
                   (line "Content-Type: text/plain; charset=utf-8")
                   (line "")
                   (line text)
                   (line (concatenate 'string "--" boundary "--"))))))
    (request :patch (webhook-path interaction) :body body
             :content-type (format nil "multipart/form-data; boundary=~A" boundary))
    (setf (interaction-replied-p interaction) t)))

(defun respond (interaction text &key admin-p)
  (let ((clean (or (gateway::non-blank-string (enchiridion.llm.secrets:scrub text)) "Done.")))
    (if (and admin-p (> (gateway::message-width clean) gateway::+message-limit+))
        (send-file interaction clean)
        (dolist (piece (gateway::chunk-text clean gateway::+message-limit+))
          (let ((followup (interaction-replied-p interaction)))
            (request (if followup :post :patch) (webhook-path interaction)
                     :data (append (gateway::message-body piece nil :suppress-mentions-p t)
                                   (when (and followup (interaction-private-p interaction))
                                     '(:flags 64))))
            (setf (interaction-replied-p interaction) t))))))

;;;; Inference is serialized with DMs. Commands never become follow-up DM text.

(defun inference-p (name)
  (member name '("ask" "recall" "digest") :test #'equal))

(defun interaction-prompt (channel interaction)
  (let ((name (interaction-name interaction))
        (input (first (interaction-arguments interaction))))
    (cond ((equal name "ask") input)
          ((equal name "recall")
           (format nil "Search memory and files, then summarize what you find: ~A" input))
          (t (digest-prompt (command-context channel))))))

(defun interaction-sender (channel interaction)
  (let ((left (gateway::channel-max-mid-turn-messages channel)))
    (when (plusp left)
      (lambda (text)
        (when (or (zerop left) (gateway::fluxer-channel-stopping-p channel))
          (error 'enchiridion.errors:tool-error :tool "send-message"
                 :detail "Finish with your final reply."))
        (decf left)
        (handler-case (respond interaction text)
          (error ()
            (error 'enchiridion.errors:tool-error :tool "send-message"
                   :detail "I couldn't deliver that message.")))
        "Sent."))))

(defun run-interaction-turn (channel interaction)
  (when (interaction-expired-p interaction)
    (gateway::note "Discord /~A expired before execution; skipping." (interaction-name interaction))
    (return-from run-interaction-turn nil))
  (let* ((lock (gateway::fluxer-channel-pending-lock channel))
         (channel:*turn-sender* (interaction-sender channel interaction))
         ;; Only an actual DM may set the proactive target; carry audience separately
         (message (channel:normalize :channel :discord :id (interaction-id interaction)
                                     :author (interaction-author interaction)
                                     :private-p (not (null (or (interaction-private-p interaction)
                                                               (interaction-dm-p interaction))))
                                     :text (interaction-prompt channel interaction)))
         (result (handler-case (funcall (gateway::fluxer-channel-turn channel) message)
                   (error () nil))))
    (bordeaux-threads:with-lock-held (lock)
      (setf (turn-state channel) :delivering))
    (when (interaction-expired-p interaction)
      (gateway::note "Discord /~A token expired before reply delivery." (interaction-name interaction))
      (return-from run-interaction-turn nil))
    (cond
      ((or (not (listp result)) (not (getf result :ok-p)))
       (respond interaction (gateway::turn-failure-message
                             (and (listp result) (getf result :reason)))))
      ((getf result :silent-p)
       (unless (interaction-replied-p interaction)
         (request :delete (webhook-path interaction))))
      ((gateway::non-blank-string (getf result :reply))
       (respond interaction (getf result :reply))
       (unless (interaction-private-p interaction)
         (gateway::publish-turn-status channel message (getf result :status))))
      (t (respond interaction (gateway::turn-failure-message nil))))))

(defmethod gateway::process-inbound ((channel discord-channel) payload)
  (let* ((lock (gateway::fluxer-channel-pending-lock channel))
         (gateway::*send-channel* channel)
         (*cancel-p* (lambda ()
                       (or (and (interaction-p payload) (interaction-expired-p payload))
                           (bordeaux-threads:with-lock-held (lock)
                             (or (eq (turn-state channel) :cancelled)
                                 (gateway::fluxer-channel-stopping-p channel)))))))
    (bordeaux-threads:with-lock-held (lock) (setf (turn-state channel) :inferring))
    (unwind-protect
         (if (interaction-p payload)
             (handler-case (run-interaction-turn channel payload)
               (error (condition)
                 (gateway::note "Discord response failed (~A)." (type-of condition))))
             (call-next-method))
      (bordeaux-threads:with-lock-held (lock) (setf (turn-state channel) nil)))))

(defun control-command-p (name)
  (not (null (member name '("channels" "stop-if-idle" "reload" "pause" "resume" "heartbeat")
                     :test #'equal))))

(defun command-reply (channel interaction)
  (let ((name (interaction-name interaction))
        (args (interaction-arguments interaction)))
    (flet ((run ()
             (let ((gate (bordeaux-threads:with-lock-held ((gateway::fluxer-channel-pending-lock channel))
                           (cond
                             ((gateway::fluxer-channel-stopping-p channel) :stopping)
                             ((interaction-expired-p interaction) :expired)
                             ((and (mutating-admin-command-p name args)
                                   (channel:channel-paused-p channel))
                              :paused)
                             (t nil)))))
               (cond
                 ((eq gate :stopping) "I'm shutting down.")
                 ((eq gate :expired) "That request expired before it could run.")
                 ((eq gate :paused) "I'm paused right now.")
                 (t (run-admin-command channel (command-context channel) name args))))))
      (handler-case
          (if (equal name "stop")
              (run)
              (bordeaux-threads:with-lock-held ((admin-lock channel))
                (run)))
        (error (condition)
          (gateway::note "Discord /~A failed (~A)." name (type-of condition))
          "I couldn't finish that command.")))))

(defun interaction-user (data)
  "Return the invoking user plist from a guild (:member :user) or DM (:user) interaction."
  (or (getf (getf data :member) :user)
      (getf data :user)))

(defun build-interaction-from-data (data)
  (let ((user (interaction-user data)))
    (make-interaction :id (getf data :id)
                      :token (getf data :token)
                      :application (getf data :application_id)
                      :author (getf user :id)
                      :dm-p (null (getf data :guild_id)))))

(defun authorized-interaction-p (channel data)
  (let* ((user (interaction-user data))
         (guild (getf data :guild_id))
         (dm-channel (getf data :channel))
         (location-ok (if guild
                          (and (guild-id channel) (equal (guild-id channel) guild))
                          (or (null dm-channel) (eql 1 (getf dm-channel :type 1))))))
    (and (eql 1 (getf (getf data :data) :type 1))
         location-ok
         (application channel) (equal (application channel) (getf data :application_id))
         user
         (not (getf user :bot))
         (operator-p channel (getf user :id)))))

(defun handle-interaction (channel data)
  (unless (and (eql 2 (getf data :type)) (snowflake-p (getf data :id))
               (gateway::non-blank-string (getf data :token)))
    (return-from handle-interaction nil))
  (let ((interaction (build-interaction-from-data data)))
    (unless (authorized-interaction-p channel data)
      (return-from handle-interaction (acknowledge interaction "This command is private.")))
    (multiple-value-bind (name args private-p)
        (handler-case (parse-command (getf data :data))
          (error ()
            (return-from handle-interaction
              (acknowledge interaction "I don't recognize that command or its options."))))
      (setf (interaction-name interaction) name
            (interaction-arguments interaction) args
            (interaction-private-p interaction) (or (not (inference-p name)) private-p))
      (acknowledge interaction)
      (cond
        ((inference-p name)
         (let ((reason (gateway::enqueue-inkbound channel interaction)))
           (when reason
             (respond interaction (if (eq reason :paused) "I'm paused right now."
                                      (gateway::turn-failure-message :busy))))))
        ((control-command-p name)
         (call-control channel
                       (lambda ()
                         (let ((reply (command-reply channel interaction))
                               (gateway::*allow-retry-while-stopping* t))
                           (respond interaction reply :admin-p t)))))
        (t
         (respond interaction (command-reply channel interaction) :admin-p t))))))

(defun offer-dm (channel data)
  ;; Discord omits channel_type on direct MESSAGE_CREATE events
  (let ((author (gateway::author-id data))
        (options (gateway::channel-options channel)))
    (when (and (not (getf data :guild_id)) (not (getf data :webhook_id))
               (eql 1 (getf data :channel_type 1)) (member (getf data :type 0) '(0 19))
               (snowflake-p (getf data :channel_id)) (snowflake-p (getf data :id))
               (not (gateway::bot-author-p data))
               (not (gateway::own-author-p data (gateway::fluxer-channel-self-id channel)))
               (or (operator-p channel author)
                   (and (getf options :open-dms)
                        (gateway::non-blank-string author))))
      (gateway::offer-message channel (list* :channel_type 1 data)))))

(defun schedule-registration (channel)
  (let ((app (application channel))
        (guild (guild-id channel)))
    (when app
      (bordeaux-threads:with-lock-held ((gateway::fluxer-channel-pending-lock channel))
        (unless (or (gateway::fluxer-channel-stopping-p channel)
                    (eq (registration-state channel) :ok)
                    (and (registration-thread channel)
                         (bordeaux-threads:thread-alive-p (registration-thread channel))))
          (setf (registration-thread channel)
                (spawn-request-thread
                 channel
                 (lambda () (register-commands channel app guild))
                 "enchiridion discord register")))))))

(defun dispatch-interaction (channel data)
  (unless (and (eql 2 (getf data :type)) (snowflake-p (getf data :id))
               (gateway::non-blank-string (getf data :token)))
    (return-from dispatch-interaction nil))
  (let* ((cmd-name (getf (getf data :data) :name))
         (authorized-p (authorized-interaction-p channel data)))
    (cond
      ((and authorized-p (equal cmd-name "stop"))
       (start-stop-request channel (lambda () (handle-interaction channel data))))
      ((not authorized-p)
       (start-control-request channel (lambda () (handle-interaction channel data))))
      (t
       (unless (start-request channel (lambda () (handle-interaction channel data)))
         (let ((interaction (build-interaction-from-data data)))
           (start-control-request
            channel
            (lambda ()
              (acknowledge interaction
                           "I'm busy with other requests right now; try again in a moment.")))))))))

(defmethod gateway::dispatch-event ((channel discord-channel) frame)
  (let ((data (gateway::frame-data frame)))
    (cond
      ((gateway::ready-p frame)
       (call-next-method)
       (let ((app (getf (getf data :application) :id)))
         (setf (resume-url channel) (gateway-url (getf data :resume_gateway_url))
               (application channel) (and (snowflake-p app) app))
         (schedule-registration channel)))
      ((equal (getf frame :t) "RESUMED")
       (schedule-registration channel))
      ((gateway::message-create-p frame) (offer-dm channel data))
      ((equal (getf frame :t) "INTERACTION_CREATE")
       (dispatch-interaction channel data))
      (t (call-next-method)))))
