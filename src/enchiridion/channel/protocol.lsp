;;;; protocol.lsp --- Normalized message struct and channel protocol.
;;;;
;;;; All channels normalize inbound traffic into MSG and implement the four
;;;; channel generic functions. The state slot accessor is CHANNEL-STATE to
;;;; avoid colliding with the CHANNEL-STATUS generic function.

(in-package #:enchiridion.channel)

;;;; The message.

;; Every slot has a type and default so callers only supply known fields.
(defstruct msg
  (:id "" :type string)          ; the channel's own id for this message
  (:channel :cli :type keyword)  ; where it came from
  (:target "" :type string)      ; where a reply goes
  (:thread "" :type string)      ; thread id, empty when there is none
  (:author "" :type string)      ; who sent it
  (:text "" :type string)        ; the body
  (:parts nil :type list)         ; validated attachments in source order
  (:ts 0 :type fixnum)           ; unix time; the sender's when known
  (:ts-known-p nil :type boolean) ; true when :ts came from the sender, not the clock
  (:reply-to "" :type string)     ; the message this one answers
  (:burst nil :type list)         ; additional messages coalesced into this turn
  (:private-p t :type boolean))   ; NIL when reply is visible to a public channel

;;;; Identifiers.

(defvar *message-counter* 0
  "How many messages NORMALIZE has numbered. One counter for every channel, so
two channels cannot mint the same id.")

(declaim (ftype (function (keyword) string) next-message-id))

(defun next-message-id (channel)
  "Return the next message id for CHANNEL, a short string such as cli-1."
  (format nil "~(~A~)-~D" channel (incf *message-counter*)))

;;;; Normalizing.

(declaim (ftype (function (&rest t) msg) normalize))

(defun normalize (&rest arguments)
  "Return a MSG built from ARGUMENTS (either a single plist or keyword args).
Mints an id via NEXT-MESSAGE-ID when absent/empty. A positive integer :ts is the
sender's time and sets TS-KNOWN-P; otherwise the slot is filled from
GET-UNIVERSAL-TIME and TS-KNOWN-P stays NIL, so a receive time is never
reported as a send time."
  (let* ((plist (cond
                  ((null arguments) '())
                  ((listp (first arguments)) (first arguments))
                  (t arguments)))
         (channel (or (getf plist :channel) :cli))
         (id (getf plist :id))
         (ts (getf plist :ts 0))
         (ts-known-p (and (integerp ts) (plusp ts))))
    (make-msg
     :id (if (and (stringp id) (plusp (length id))) id (next-message-id channel))
     :channel channel
     :target (or (getf plist :target) "")
     :thread (or (getf plist :thread) "")
     :author (or (getf plist :author) "")
     :text (or (getf plist :text) "")
     :parts (getf plist :parts)
     :ts (if ts-known-p ts (get-universal-time))
     :ts-known-p ts-known-p
     :reply-to (or (getf plist :reply-to) "")
     :burst (getf plist :burst)
     :private-p (multiple-value-bind (ind val)
                    (get-properties plist '(:private-p))
                  (if ind (not (null val)) t)))))

;;;; In-flight follow-ups.

(declaim (ftype (function (function function &key
                           (:count (integer 0 *)) (:chars (integer 0 *)))
                          function)
                make-followup-selector))

(defun make-followup-selector (same-route-p message-text &key (count 4) (chars 16000))
  "Return a selector for one turn, with a shared COUNT and CHARS budget.
Given a pending list, return the claims, the remaining list in order, and
whether another match can fit. Leave an oversized match and later matches
queued. Call with the queue lock held."
  (lambda (pending)
    (let ((claimed '()) (waiting '()))
      (loop for tail on pending
            for message = (first tail)
            do (cond
                 ((zerop count)
                  (return (values (nreverse claimed) (nreconc waiting tail))))
                 ((funcall same-route-p message)
                  (let ((size (length (funcall message-text message))))
                    (when (> size chars)
                      (return (values (nreverse claimed) (nreconc waiting tail))))
                    (push message claimed)
                    (decf count)
                    (decf chars size)))
                 (t (push message waiting)))
            finally (return (values (nreverse claimed) (nreverse waiting)
                                    (and (plusp count) (plusp chars))))))))

(defparameter +turn-reuse-limit+ 8)

(defstruct (saved-work (:constructor make-saved-work (route value expires-at)))
  route value expires-at)

(defstruct turn-reuse
  (entries nil :type list))

(defun turn-time ()
  (/ (get-internal-real-time) internal-time-units-per-second))

(defun prune-turn-work (reuse route now)
  (setf (turn-reuse-entries reuse)
        (delete-if (lambda (entry)
                     (or (equal route (saved-work-route entry))
                         (<= (saved-work-expires-at entry) now)))
                   (turn-reuse-entries reuse))))

(defun remember-turn-work (reuse route work &key (now (turn-time)))
  "Keep the last published turn's work for ROUTE for up to 30 seconds."
  (prune-turn-work reuse route now)
  (when work
    (push (make-saved-work route work (+ now 30)) (turn-reuse-entries reuse))
    (let ((tail (nthcdr (1- +turn-reuse-limit+) (turn-reuse-entries reuse))))
      (when tail (setf (cdr tail) nil)))))

(defun take-turn-work (reuse route &key (now (turn-time)))
  "Consume recent saved work for ROUTE without discarding other routes' work."
  (let ((entry (find route (turn-reuse-entries reuse) :key #'saved-work-route :test #'equal)))
    (prune-turn-work reuse route now)
    (when (and entry (< now (saved-work-expires-at entry)))
      (saved-work-value entry))))

(defun clear-turn-work (reuse)
  (setf (turn-reuse-entries reuse) nil))

;;;; The digest.

(defparameter +message-digest-length+ 60
  "Maximum characters kept from the first line by MESSAGE-DIGEST.")

(declaim (ftype (function (string) string) digest-text))

(defun digest-text (text)
  "Return the first line of TEXT, cut to +MESSAGE-DIGEST-LENGTH+ characters and
marked with an ellipsis when it was cut."
  (let* ((end (or (position #\Newline text) (length text)))
         (line (subseq text 0 end)))
    (when (> (length line) +message-digest-length+)
      (setf line (concatenate 'string (subseq line 0 +message-digest-length+) "...")))
    line))

(declaim (ftype (function (msg) string) message-digest))

(defun message-digest (message)
  "Return a one-line summary of MESSAGE (channel/author: truncated first line)."
  (format nil "~(~A~)/~A: ~A"
          (msg-channel message)
          (msg-author message)
          (digest-text (msg-text message))))

;;;; People.

(defun person-profile (options channel author)
  "Look up a platform account, never a display name or message text."
  (let* ((account (list channel author))
         (matches (remove-if-not (lambda (profile) (member account (cddr profile) :test #'equal))
                                 (getf options :people))))
    (when (rest matches)
      (error 'enchiridion.errors:configuration-error :key :people
             :detail "An account belongs to more than one person."))
    (first matches)))

(defun person-key (options channel author)
  "Use the first linked account as the private history key."
  (destructuring-bind (platform id)
      (or (third (person-profile options channel author)) (list channel author))
    (format nil "~(~A~):~A" platform id)))

(defun channel-operator-user (channel options)
  "Return the pinned or sole allowlisted human operator for CHANNEL OPTIONS.
A non-NIL malformed pin (empty or non-string) denies instead of falling back."
  (let* ((allowed (getf options :allowed-users))
         (pin (getf options :operator-user))
         (id (or pin
                 (and (consp allowed) (null (rest allowed)) (first allowed)))))
    (and (stringp id)
         (plusp (length id))
         (if (and pin (null allowed) (getf options :open-dms))
             t
             (and (consp allowed)
                  (alexandria:proper-list-p allowed)
                  (member id allowed :test #'equal)))
         (not (eq :bot (second (person-profile options channel id))))
         id)))

(defun speaker-label (options channel author)
  (let* ((profile (person-profile options channel author))
         (index (and (member channel '(:fluxer :discord))
                     (position author (getf options :allowed-users) :test #'equal))))
    (format nil "~A~@[ ~D~]~@[ (~A)~]" (if (eq :bot (second profile)) "Bot" "Person")
            (and index (1+ index)) (first profile))))

;;;; The channel class.

(defclass channel ()
  ((name :accessor channel-name :initarg :name :initform "" :type string
         :documentation "The channel's name, as config and the status file write it.")
   (live-p :accessor channel-live-p :initarg :live-p :initform nil :type boolean
           :documentation "True while the channel is accepting traffic.")
   (state :accessor channel-state :initarg :state :initform :stopped :type keyword
          :documentation "Where the channel is: :stopped, :starting, :live, :unavailable, or :failed.")
   (paused-p :accessor channel-paused-p :initarg :paused-p :initform nil :type boolean
             :documentation "True while the supervisor's pause is in force; STATE is left alone, so a paused channel can still report the transport it holds.")
   (start-error :accessor channel-start-error :initform nil :type (or null string)
                :documentation "Scrubbed condition text from the last failed start, or NIL.")
   (thread :accessor channel-thread :initarg :thread :initform nil :type t
           :documentation "The thread the channel runs on, or NIL when it has none."))
  (:documentation "Base CLOS class for all channel implementations."))

;;;; Defining a channel.

(defmacro define-channel (name &key constructor)
  "Define a CHANNEL subclass NAME and its constructor (default MAKE-<NAME> in
NAME's package), accepting the four base CHANNEL slots."
  (let ((constructor (or constructor
                         (intern (format nil "MAKE-~A" (symbol-name name))
                                 (symbol-package name)))))
    `(progn
       (defclass ,name (channel) ())
       (defun ,constructor (&key (name ,(string-downcase (symbol-name name)))
                              (live-p nil) (state :stopped) (thread nil))
         ,(format nil "Return a new ~A with the given slot values." name)
         (make-instance ',name :name name :live-p live-p :state state :thread thread)))))

;;;; The protocol.

(defgeneric channel-start (channel &key config)
  (:documentation "Start CHANNEL with its CONFIG section and return it."))

(defgeneric channel-stop (channel)
  (:documentation "Stop CHANNEL and release its resources."))

(defgeneric channel-send (channel target text &key reply-to)
  (:documentation "Send TEXT to TARGET through CHANNEL, optionally answering REPLY-TO."))

(defgeneric channel-status (channel)
  (:documentation "Return CHANNEL's current state keyword."))

(defgeneric channel-pause (channel)
  (:documentation "Stop CHANNEL admitting new work and return (values report ok-p).
Work already in flight keeps running; nothing is torn down. A channel with no cut of
its own accepts the pause, keeps serving, and reports nothing."))

(defgeneric channel-resume (channel)
  (:documentation "Let CHANNEL admit work again and return (values report ok-p)."))

(defgeneric channel-drained-p (channel)
  (:documentation "Return T when CHANNEL has no admitted work left to finish.
Must not block: the supervisor calls it while writing the status file."))

(defgeneric channel-finish (channel)
  (:documentation "Complete any post-shutdown cleanup (such as control replies) before process exit."))

(declaim (ftype (function (channel symbol) null) unimplemented-channel-operation))

(defun unimplemented-channel-operation (channel operation)
  "Signal a CONFIGURATION-ERROR with CHANNEL's name as :KEY and OPERATION in :DETAIL."
  (error 'enchiridion.errors:configuration-error
         :key (channel-name channel)
         :detail (format nil "~A does not implement ~A." (type-of channel) operation)))

(defmethod channel-start ((channel channel) &key config)
  "Refuse to start a channel that has no CHANNEL-START method."
  (declare (ignore config))
  (unimplemented-channel-operation channel 'channel-start))

(defmethod channel-stop ((channel channel))
  "Refuse to stop a channel that has no CHANNEL-STOP method."
  (unimplemented-channel-operation channel 'channel-stop))

(defmethod channel-send ((channel channel) target text &key reply-to)
  "Refuse to send through a channel that has no CHANNEL-SEND method."
  (declare (ignore target text reply-to))
  (unimplemented-channel-operation channel 'channel-send))

(defmethod channel-status ((channel channel))
  "Refuse to report the state of a channel that has no CHANNEL-STATUS method."
  (unimplemented-channel-operation channel 'channel-status))

(defmethod channel-pause ((channel channel))
  "Accept the pause without cutting anything, and report nothing.
A channel that can refuse new work implements this; one that cannot would have to
invent a cut, and a channel that keeps serving silently is worse than one that says
so in its own method."
  (setf (channel-paused-p channel) t)
  (values "" t))

(defmethod channel-resume ((channel channel))
  "Clear the shared pause flag and report nothing."
  (setf (channel-paused-p channel) nil)
  (values "" t))

(defmethod channel-drained-p ((channel channel))
  "Return T: a channel with no bookkeeping admits nothing to wait for."
  (declare (ignore channel))
  t)

(defmethod channel-finish ((channel channel))
  "Default no-op post-shutdown hook."
  (declare (ignore channel))
  nil)

;;;; Sending a reply.

(declaim (ftype (function (channel t string &key (:reply-to string)) t) deliver))

(defun deliver (channel target text &key reply-to)
  "Send TEXT to TARGET through CHANNEL as a reply via CHANNEL-SEND."
  (channel-send channel target text :reply-to reply-to))

;;;; Mid-turn outbound sender hook.

(defvar *turn-sender* nil
  "Function (text) -> result-string bound by a channel during an active turn
when mid-turn outbound messages are supported, or NIL.")
