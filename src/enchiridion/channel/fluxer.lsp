;;;; fluxer.lsp --- Fluxer direct-message channel (gateway websocket inbound, REST outbound).
;;;;
;;;; Enforces deny-by-default allowlisting, DM-only filtering, and secret scrubbing on outbound
;;;; replies. Uses bounded reconnects, a single turn worker thread, and a coalescing reaction worker.

(in-package #:enchiridion.channel.fluxer)

;;;; Protocol constants.

(defparameter +rest-base+ "https://api.fluxer.app/v1"
  "The REST base every Fluxer call is made under.")

(defparameter +gateway-path+ "/gateway/bot"
  "The discovery path, under +REST-BASE+, that answers with the websocket url.")

(defparameter +gateway-query+ "?v=1&encoding=json"
  "Query string appended to /gateway/bot URLs to request v1 JSON frames.")

(defparameter +default-heartbeat-interval+ 41250
  "Fallback heartbeat interval in milliseconds before Hello arrives.")

(defparameter +heartbeat-ack-timeout-seconds+ 45
  "Seconds an unacknowledged heartbeat may remain open before closing the socket.
Gateway closes with 4009 after 45s; this detects half-open transports.")

(defparameter +identify-wait-seconds+ 10
  "Seconds to wait for Hello after the websocket handshake.")

(defparameter +message-limit+ 2000
  "The outbound message limit, in UTF-16 code units.")

(defparameter +custom-status-max-characters+ 128
  "The longest custom status text the gateway accepts, in characters.")

(defparameter +custom-status-max-ttl-seconds+ 86400
  "The longest configurable custom status lifetime, in seconds.")

(defparameter +custom-status-max-cooldown-seconds+ 3600
  "The longest configurable custom status cooldown, in seconds.")

(defparameter +presence-online+ "online"
  "Base presence state; gateway requires d.status even when only custom_status changes.")

(defparameter +http-timeout-seconds+ 15
  "Timeout in seconds for a single REST request.")

(defparameter +max-reconnect-attempts+ 5
  "Consecutive reconnect attempts before returning :FAILED to the supervisor.")

(defparameter +reconnect-base-seconds+ 1
  "The first reconnect wait, in seconds. Each later wait doubles it.")

(defparameter +reconnect-max-seconds+ 60
  "Maximum reconnect backoff wait, in seconds.")

(defparameter +reconnect-stable-seconds+ 30
  "Minimum connection duration in seconds before resetting the reconnect budget.
Prevents rapid retry loops when a gateway reaches READY and immediately closes.")

(defparameter +resume-window-seconds+ 60
  "Seconds the gateway retains a session after disconnect for op 6 Resume.")

(defparameter +rate-limit-attempts+ 3
  "Retries after HTTP 429 (route bucket is 20 requests/10s per user per channel).")

(defparameter +max-pending-messages+ 32
  "Maximum inbound messages queued for the turn worker.")

(defparameter +typing-fresh-seconds+ 8)

(defparameter +dm-typing-fresh-seconds+ 11
  "Freshness window for pre-turn DM typing events; covers 10s mobile TYPING_START intervals.")

(defparameter +typing-timeout-seconds+ 5
  "HTTP timeout in seconds for a single outbound typing indicator request.")

(defparameter +typing-refresh-seconds+ 7
  "Seconds between outbound typing refreshes while a DM turn is running.")

(defparameter +typing-stop-seconds+ 1
  "Seconds to wait for the typing worker thread to exit during stop.")

(defparameter +dm-burst-message-limit+ 8
  "Maximum additional DM messages folded into one burst or in-flight steer.")

(defparameter +max-mid-turn-messages-cap+ 32
  "Upper bound for configurable :MAX-MID-TURN-MESSAGES.")

(defparameter +worker-wait-seconds+ 0.2
  "Semaphore wait timeout in seconds before re-checking the stop flag.")

(defparameter +stop-join-seconds+ 5
  "Seconds to wait for an in-flight turn on stop before destroying the worker thread.")

(defparameter +op-dispatch+ 0
  "The dispatch opcode. Every event arrives as one of these.")

(defparameter +op-heartbeat+ 1
  "Heartbeat opcode; payload is last processed sequence (or null), answered with op 11.")

(defparameter +op-identify+ 2
  "The identify opcode. It authenticates a fresh session on an open socket.")

(defparameter +op-presence+ 3
  "Presence opcode for status/custom_status updates (unacknowledged by gateway).")

(defparameter +op-resume+ 6
  "The resume opcode. It reattaches to a session the gateway still holds.")

(defparameter +op-reconnect+ 7
  "The reconnect opcode. The gateway is asking for a new socket.")

(defparameter +op-invalid-session+ 9
  "Invalid session opcode; socket stays open and requires a fresh Identify, not Resume.")

(defparameter +op-hello+ 10
  "Hello opcode; first frame after handshake, carrying heartbeat_interval.")

(defparameter +op-heartbeat-ack+ 11
  "Heartbeat ACK opcode; gateway closes 4009 if 45s pass without one.")

(defparameter +direct-message-channel-type+ 1
  "channel_type for 1:1 DMs; all other types (group/guild) are ignored.")

(defparameter +fatal-close-codes+ '(4002 4004 4012)
  "Gateway close codes that must not be retried: 4002 (decode error), 4004 (auth failed),
4012 (invalid API version).")

(defparameter +close-code-notes+
  '((1000 . "normal closure")
    (1001 . "going away")
    (1006 . "abnormal closure")
    (4000 . "unknown error")
    (4001 . "unknown opcode")
    (4002 . "decode error")
    (4003 . "not authenticated")
    (4004 . "authentication failed")
    (4005 . "already authenticated")
    (4007 . "invalid sequence")
    (4008 . "rate limited")
    (4009 . "heartbeat timeout")
    (4010 . "invalid shard")
    (4011 . "sharding required")
    (4012 . "invalid API version")
    (4013 . "invalid intents")
    (4014 . "disallowed intents"))
  "Human-readable log descriptions for gateway close codes.")

(defparameter +token-env-default+ "FLUXER_BOT_TOKEN"
  "The environment variable name used when the configuration names none.")

;; jzon encodes NIL as false and uses this unexported symbol for JSON null,
;; required by heartbeat frames before the first dispatch.
(defconstant +json-null+ 'com.inuoe.jzon::null
  "Value serialized as JSON null rather than false.")

;;;; Reading a frame.

(declaim (ftype (function (string) t) parse-frame))

(defun parse-frame (text)
  "Parse gateway frame TEXT into a keyword plist, or NIL for non-JSON / missing numeric :op.
Never signals on the read thread."
  (handler-case
      (let ((frame (enchiridion.llm:parse-json text)))
        (when (and (consp frame) (integerp (getf frame :op)))
          frame))
    (error () nil)))

(declaim (ftype (function (t) t) frame-op))

(defun frame-op (frame)
  "Return the opcode of FRAME, or NIL."
  (getf frame :op))

(declaim (ftype (function (t) t) frame-seq))

(defun frame-seq (frame)
  "Return the dispatch sequence number of FRAME, or NIL. Replays retain their original number."
  (getf frame :s))

(declaim (ftype (function (t) t) frame-data))

(defun frame-data (frame)
  "Return the payload of FRAME, or NIL."
  (getf frame :d))

(declaim (ftype (function (t) (or null integer)) hello-interval))

(defun hello-interval (frame)
  "Return the heartbeat interval in milliseconds from an op 10 Hello FRAME, or NIL."
  (let ((data (frame-data frame)))
    (when (consp data)
      (let ((interval (getf data :heartbeat_interval)))
        (and (integerp interval) (plusp interval) interval)))))

(declaim (ftype (function (t &optional t t) (or null integer)) frame-close-code))

(defun frame-close-code (data &optional start end)
  "Extract the 16-bit close code from raw websocket frame bytes DATA, or NIL.
Unmasks masked close frames (opcode 8). Needed because websocket-driver drops the
close code before firing its :close event."
  (let ((start (or start 0))
        (end (or end (length data))))
    (when (>= (- end start) 2)
      (let* ((opcode (logand #x0f (aref data start)))
             (masked (logand #x80 (aref data (1+ start))))
             (length (logand #x7f (aref data (1+ start))))
             (extended (cond ((= length 126) 2)
                             ((= length 127) 8)
                             (t 0)))
             (key-start (+ start 2 extended))
             (payload-start (if (plusp masked) (+ key-start 4) key-start)))
        (when (and (= opcode 8) (<= (+ payload-start 2) end))
          (let ((high (aref data payload-start))
                (low (aref data (1+ payload-start))))
            (when (plusp masked)
              (setf high (logxor high (aref data key-start))
                    low (logxor low (aref data (1+ key-start)))))
            (+ (ash high 8) low)))))))

(declaim (ftype (function (t) string) close-code-note))

(defun close-code-note (code)
  "Return a short phrase for CODE, a websocket close code, for one log line."
  (or (cdr (assoc code +close-code-notes+))
      (and (integerp code) (format nil "close code ~D" code))
      "no close code"))

;;;; Building a frame.

(declaim (ftype (function (t) t) json-shape))

(defun json-shape (value)
  "Convert VALUE for STRINGIFY: keyword plists become hash tables with downcased keys,
and non-keyword lists become vectors (otherwise plists serialize as JSON arrays)."
  (cond
    ((and (consp value) (keywordp (first value)))
     (let ((table (make-hash-table :test #'equal)))
       (loop for (key item) on value by #'cddr
             do (setf (gethash (string-downcase (symbol-name key)) table)
                      (json-shape item)))
       table))
    ((consp value) (coerce (mapcar #'json-shape value) 'vector))
    ((and (vectorp value) (not (stringp value))) (map 'vector #'json-shape value))
    (t value)))

(declaim (ftype (function (t) string) json-text))

(defun json-text (value)
  "Return VALUE as the JSON text one frame or one REST body is sent as."
  (enchiridion.llm:stringify (json-shape value)))

(declaim (ftype (function (t) (or null string)) non-blank-string))

(defun non-blank-string (value)
  "Return VALUE trimmed of whitespace if it is a non-empty string, else NIL."
  (let ((trimmed (and (stringp value)
                      (string-trim '(#\Space #\Tab #\Newline #\Return) value))))
    (and trimmed (plusp (length trimmed)) trimmed)))

;;;; Message times.
;;;;
;;;; The gateway sends an ISO 8601 timestamp with every message. Parsing it keeps
;;;; the sender's clock: NORMALIZE's fallback is when the frame arrived, which is
;;;; later and would hide a gap between messages.

(declaim (ftype (function (string) (or null integer)) iso-offset))

(defun iso-offset (tail)
  "Return the UTC offset in seconds named by TAIL, or NIL.
TAIL is what follows the seconds field: an optional fraction, then Z or +HH:MM."
  (let* ((fraction (and (plusp (length tail)) (char= #\. (char tail 0))))
         (start (if fraction
                    (position-if-not #'digit-char-p tail :start 1)
                    0))
         (zone (and start (subseq tail start))))
    (cond
      ((and fraction (or (null start) (= start 1))) nil)
      ((or (null zone) (zerop (length zone))) nil)
      ((or (string= zone "Z") (string= zone "z")) 0)
      ((and (= 6 (length zone))
            (member (char zone 0) '(#\+ #\-))
            (char= #\: (char zone 3))
            (every #'digit-char-p (subseq zone 1 3))
            (every #'digit-char-p (subseq zone 4 6)))
       (let ((hours (parse-integer zone :start 1 :end 3))
             (minutes (parse-integer zone :start 4 :end 6)))
         (when (and (<= hours 23) (<= minutes 59))
           (* (if (char= #\- (char zone 0)) -1 1) (+ (* hours 3600) (* minutes 60))))))
      (t nil))))

(declaim (ftype (function (t) (or null integer)) parse-iso-timestamp))

(defun parse-iso-timestamp (text)
  "Return TEXT, an ISO 8601 timestamp, as universal time, or NIL.
Requires YYYY-MM-DDTHH:MM:SS and a trailing Z or +HH:MM offset. An unreadable
or unzoned string is NIL rather than a guessed time."
  (when (and (stringp text) (>= (length text) 19))
    (let ((year (ignore-errors (parse-integer text :start 0 :end 4)))
          (month (ignore-errors (parse-integer text :start 5 :end 7)))
          (day (ignore-errors (parse-integer text :start 8 :end 10)))
          (hour (ignore-errors (parse-integer text :start 11 :end 13)))
          (minute (ignore-errors (parse-integer text :start 14 :end 16)))
          (second (ignore-errors (parse-integer text :start 17 :end 19))))
      (when (and year month day hour minute second
                 (char= #\- (char text 4))
                 (char= #\- (char text 7))
                 (member (char text 10) '(#\T #\t))
                 (char= #\: (char text 13))
                 (char= #\: (char text 16))
                 (<= 0 second 59)
                 (<= 0 minute 59)
                 (<= 0 hour 23)
                 (<= 1900 year 9999))
        (let ((offset (iso-offset (subseq text 19))))
          (when offset
            (handler-case
                (let ((encoded (encode-universal-time second minute hour day month year 0)))
                  (multiple-value-bind (s m h d mon y) (decode-universal-time encoded 0)
                    (when (equal (list s m h d mon y)
                                 (list second minute hour day month year))
                      (- encoded offset))))
              (error () nil))))))))

(declaim (ftype (function (t) (or null integer)) message-sent-time))

(defun message-sent-time (data)
  "Return DATA's ISO :TIMESTAMP as universal time, or NIL when absent or unreadable."
  (let ((raw (and (consp data) (getf data :timestamp))))
    (and (stringp raw) (parse-iso-timestamp raw))))

(declaim (ftype (function (t) (or null string)) gateway-url))

(defun gateway-url (advertised)
  "Append v=1&encoding=json to ADVERTISED /gateway/bot URL, or return NIL.
Preserves the advertised scheme (ws:// or wss://) for self-hosted deployments."
  (let ((url (non-blank-string advertised)))
    (when url
      (concatenate 'string url (if (find #\? url) "&v=1&encoding=json"
                                   +gateway-query+)))))

(declaim (ftype (function (string) list) identify-frame))

(defun identify-frame (token)
  "Return an op 2 Identify frame for TOKEN.
Omits intents/shard (DMs are account-scoped); :properties is required or gateway closes 4002."
  (list :op +op-identify+
        :d (list :token token
                 :properties (list :os "linux"
                                   :browser "enchiridion"
                                   :device "enchiridion"))))

(declaim (ftype (function (t) list) heartbeat-frame))

(defun heartbeat-frame (sequence)
  "Return an op 1 Heartbeat frame for last processed SEQUENCE, encoding NIL as JSON null
rather than false."
  (list :op +op-heartbeat+
        :d (if (integerp sequence) sequence +json-null+)))

(declaim (ftype (function (string string t) list) resume-frame))

(defun resume-frame (token session-id sequence)
  "Return an op 6 Resume frame for TOKEN, SESSION-ID, and SEQUENCE (valid within 60s)."
  (list :op +op-resume+
        :d (list :token token
                 :session_id session-id
                 :seq (if (integerp sequence) sequence +json-null+))))

(declaim (ftype (function (string (or null string) &key (:suppress-mentions-p boolean)) list)
                message-body))

(defun message-body (text reply-to &key suppress-mentions-p)
  "Return the REST body for TEXT, with a non-pinging reply reference when set."
  (append (list :content text)
          (when reply-to (list :message_reference (list :message_id reply-to)))
          (cond (suppress-mentions-p
                 (list :allowed_mentions (list :parse #() :replied_user nil)))
                (reply-to (list :allowed_mentions (list :replied_user nil))))))

;;;; Custom status validation and frames.
;;;; Enforces single-line, bounded, secret-free proposals with channel-owned TTL and cooldown.

(declaim (ftype (function (character) boolean) control-character-p))

(defun control-character-p (character)
  "Return T when CHARACTER cannot appear in a one line status."
  (let ((code (char-code character)))
    (or (< code 32) (= code 127))))

(declaim (ftype (function (t) (values (or null string) (or null string)))
                validate-custom-status))

(declaim (ftype (function (string) boolean) status-contains-pii-p))

(defun status-contains-pii-p (text)
  "Lightweight check for obvious PII patterns (emails, IPv4, SSN, phone numbers)."
  (not (null
        (or (cl-ppcre:scan "[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\\.[A-Za-z]{2,}" text)
            (cl-ppcre:scan "\\b(?:\\d{1,3}\\.){3}\\d{1,3}\\b" text)
            (cl-ppcre:scan "\\b\\d{3}-\\d{2}-\\d{4}\\b" text)
            (and (cl-ppcre:scan "(?:\\+?\\d[\\d\\s().-]{8,}\\d)" text)
                 (>= (count-if #'digit-char-p text) 10))))))

(defun validate-custom-status (proposal)
  "Validate PROPOSAL as custom status text; return (values TEXT NIL) or (values NIL REASON).
Requires trimmed non-empty text <= +CUSTOM-STATUS-MAX-CHARACTERS+, no control chars, no secrets, and no obvious PII."
  (unless (stringp proposal)
    (return-from validate-custom-status
      (values nil "a custom status is a string.")))
  (let ((text (string-trim '(#\Space #\Tab #\Newline #\Return) proposal)))
    (cond
      ((zerop (length text))
       (values nil "the custom status is blank."))
      ((> (length text) +custom-status-max-characters+)
       (values nil (format nil "the custom status is longer than ~D characters."
                           +custom-status-max-characters+)))
      ((find-if #'control-character-p text)
       (values nil "the custom status must be one line."))
      ((status-contains-pii-p text)
       (values nil "the custom status looks like it contains PII."))
      (t
       (let ((clean (enchiridion.llm.secrets:scrub text)))
         (if (string= clean text)
             (values text nil)
             (values nil "the scrubber redacts this status.")))))))

(declaim (ftype (function ((or null string)) list) presence-frame))

(defun presence-frame (text)
  "Return an op 3 presence frame setting custom_status to TEXT, or JSON null to clear.
Always includes d.status = \"online\" as required by the gateway."
  (list :op +op-presence+
        :d (list :status +presence-online+
                 :custom_status (if text
                                    (list :text text)
                                    +json-null+))))

;;;; Who may talk, and what counts as a message.

(declaim (ftype (function (t t) boolean) allowed-p))

(defun allowed-p (allowlist id)
  "Return T iff non-empty string user ID is a member of string list ALLOWLIST.
Deny-by-default: NIL/empty/non-list allowlists and non-string entries match nothing. Keyed on user ID, never username."
  (and (stringp id)
       (plusp (length id))
       (consp allowlist)
       (not (null (member id (remove-if-not #'stringp allowlist)
                          :test #'string=)))))

(defun bot-profile-p (options id)
  (eq :bot (second (enchiridion.channel:person-profile options :fluxer id))))

(defun operator-user (options)
  "Return the pinned DM operator or the sole allowed user on a personal bot."
  (let* ((allowed (getf options :allowed-users))
         (id (or (getf options :operator-user)
                 (and (consp allowed) (null (rest allowed)) (first allowed)))))
    (and (allowed-p allowed id) (not (bot-profile-p options id)) id)))

(defun dm-responder (options private-turn public-reply)
  "Route only the operator to the agent and give guests a text-only reply."
  (let ((operator (operator-user options)))
    (lambda (message &optional steer work)
      (if (and operator (equal operator (enchiridion.channel:msg-author message)))
          (funcall private-turn message steer work)
          (flet ((entry-text (entry)
                   (cond ((enchiridion.channel:msg-p entry) (enchiridion.channel:msg-text entry))
                         ((consp entry) (car entry))
                         (t entry))))
            (let ((texts (cons (enchiridion.channel:msg-text message)
                               (mapcar #'entry-text (enchiridion.channel:msg-burst message)))))
              (list :ok-p t :reply (funcall public-reply texts
                                            (enchiridion.channel:msg-author message)))))))))

(declaim (ftype (function (t) (or null string)) author-id))

(defun author-id (data)
  "Return the sender's user id in DATA, a message object, or NIL."
  (let ((author (and (consp data) (getf data :author))))
    (when (consp author)
      (non-blank-string (getf author :id)))))

(declaim (ftype (function (t t) string) text-field))

(defun text-field (data key)
  "Return string value of KEY in DATA, or \"\" if missing or non-string."
  (let ((value (and (consp data) (getf data key))))
    (if (stringp value) value "")))

(defun id-field (data key)
  "Return string or integer snowflake KEY in DATA as a string, or \"\" if absent."
  (let ((value (and (consp data) (getf data key))))
    (cond ((stringp value) value)
          ((integerp value) (princ-to-string value))
          (t ""))))

(declaim (ftype (function (t) boolean) direct-message-p))

(defun direct-message-p (data)
  "Return T when DATA describes a one-on-one direct message."
  (and (consp data)
       (eql +direct-message-channel-type+ (getf data :channel_type))))

(declaim (ftype (function (t) boolean) guild-event-p))

(defun guild-event-p (data)
  "Return T when DATA carries a non-blank :guild_id."
  (not (null (non-blank-string (id-field data :guild_id)))))

(declaim (ftype (function (t) boolean) bot-author-p))

(defun bot-author-p (data)
  "Return T when DATA's author has a truthy :bot flag (prevents bot-to-bot loops)."
  (let ((author (and (consp data) (getf data :author))))
    (and (consp author) (not (null (getf author :bot))))))

(declaim (ftype (function (t t) boolean) own-author-p))

(defun own-author-p (data self-id)
  "Return T when DATA's author matches SELF-ID (NIL before READY)."
  (let ((author (author-id data)))
    (and (non-blank-string self-id)
         (non-blank-string author)
         (string= author self-id))))

(declaim (ftype (function (t t) boolean) inkbound-p))

(defun inkbound-p (data self-id)
  "Return T when DATA is a 1:1 DM (no guild_id) from a non-bot user other than SELF-ID."
  (and (direct-message-p data)
       (not (guild-event-p data))
       (not (bot-author-p data))
       (not (own-author-p data self-id))))

(declaim (ftype (function (t) boolean) message-create-p))

(defun message-create-p (frame)
  "Return T when FRAME is a MESSAGE_CREATE dispatch."
  (and (eql +op-dispatch+ (frame-op frame))
       (let ((type (getf frame :t)))
         (and (stringp type) (string= "MESSAGE_CREATE" type)))))

(declaim (ftype (function (t) boolean) ready-p))

(defun ready-p (frame)
  "Return T when FRAME is a READY dispatch."
  (and (eql +op-dispatch+ (frame-op frame))
       (let ((type (getf frame :t)))
         (and (stringp type) (string= "READY" type)))))

(defvar *attachment-downloader* #'dexador:get)
(defvar *attachment-bytes-left* enchiridion.media:+max-bytes+)
(defvar *attachment-count-left* enchiridion.media:+max-parts+)

(defun trusted-media-url-p (url)
  (and (stringp url) (uiop:string-prefix-p "https://fluxerusercontent.com/attachments/" url)))

(defun fetch-attachment (attachment budget)
  (let ((url (text-field attachment :url))
        (size (getf attachment :size)))
    (when (and (trusted-media-url-p url) (typep size '(integer 1 *)) (<= size budget))
      (multiple-value-bind (stream status)
          (funcall *attachment-downloader* url :want-stream t :force-binary t
                   :max-redirects 0 :connect-timeout 5 :read-timeout 10
                   :use-connection-pool nil :keep-alive nil
                   :headers '(("Accept-Encoding" . "identity")))
        (unwind-protect
             (when (= status 200)
               (let ((bytes (make-array size :element-type '(unsigned-byte 8))))
                 (when (and (= (read-sequence bytes stream) size) (null (read-byte stream nil)))
                   (enchiridion.media:from-bytes bytes (getf attachment :content_type)
                                                 (getf attachment :filename)))))
          (close stream))))))

(defun download-message-parts (attachments)
  "Fetch authorized DM attachments on the turn worker, outside the inbox lock."
  (let ((parts nil))
    (enchiridion.compat:with-deadline (15 :on-timeout nil)
      (loop for attachment in attachments
            while (plusp *attachment-count-left*)
            do (decf *attachment-count-left*)
               (let ((part (ignore-errors (fetch-attachment attachment *attachment-bytes-left*))))
                 (when part
                   (decf *attachment-bytes-left* (enchiridion.media:part-size part))
                   (push part parts)))))
    (nreverse parts)))

(declaim (ftype (function (t) list) message-fields))

(defun message-fields (data)
  "Convert MESSAGE_CREATE payload DATA to the plist expected by NORMALIZE.
Uses channel_id as :target and preserves the gateway send time."
  (let* ((sent (message-sent-time data))
         (attachments (getf data :attachments))
         (parts (when (consp attachments) (download-message-parts attachments)))
         (text (text-field data :content)))
    (append (list :channel :fluxer
                  :id (text-field data :id)
                  :author (or (author-id data) "")
                  :target (text-field data :channel_id)
                  :text (if (and (consp attachments) (< (length parts) (length attachments)))
                            (format nil "~A~%[Attachment unavailable]" text)
                            text)
                  :parts parts)
            (when (and sent (plusp sent)) (list :ts sent)))))

(declaim (ftype (function (t) t) message-create->msg))

(defun message-create->msg (data)
  "Normalize MESSAGE_CREATE payload DATA into a channel message using the gateway message id."
  (enchiridion.channel:normalize (message-fields data)))

(declaim (ftype (function (t t) t) advance-sequence))

(defun advance-sequence (last incoming)
  "Return (values NEW-LAST FRESH-P) for INCOMING dispatch sequence against LAST.
Drops replays (INCOMING <= LAST); accepts frames with non-integer sequences without advancing LAST."
  (cond
    ((not (integerp incoming)) (values last t))
    ((and (integerp last) (<= incoming last)) (values last nil))
    (t (values incoming t))))

;;;; Cutting a reply into messages.

(defun whitespace-character-p (character)
  (not (null (member character '(#\Space #\Tab #\Newline #\Return #\Page)
                     :test #'char=))))

(defun message-character-width (character)
  ;; Fluxer measures content in UTF-16 code units
  (if (> (char-code character) #xffff) 2 1))

(defun message-width (text)
  (loop for character across text sum (message-character-width character)))

(defun message-end (text start end budget)
  (loop for index from start below end
        do (decf budget (message-character-width (char text index)))
        when (minusp budget) return index
        finally (return end)))

(defstruct markdown-span
  start end body-start body-end fence block-spoiler)

(defparameter +inline-markdown-scanner+
  (cl-ppcre:create-scanner
   (concatenate 'string
                "\\\\[^\\r\\n]|\\[[^\\[\\]\\r\\n]*\\]"
                "\\((?>[^()\\r\\n]*)(?:\\([^()\\r\\n]*\\)(?>[^()\\r\\n]*))*\\)"
                "|<https?://[^\\s<>]+>|https?://[^\\s<>]+"
                "|(?<!`)(`{1,2})(?!`)[^\\r\\n]+?(?<![\\\\`])\\1(?!`)"
                "|(\\|\\|)[^\\r\\n]+?(?<!\\\\)\\2"
                "|(?<![\\w*_~])((?>\\*{1,3}|_{1,3}|~~))(?![\\s*_~])"
                "[^\\r\\n]+?(?<![\\\\\\s])\\3(?![*_~])")))

(defun inline-markdown-spans (text start end)
  (loop for from = start then to
        while (< from end)
        for (match to groups-start groups-end) =
          (multiple-value-list (cl-ppcre:scan +inline-markdown-scanner+ text :start from :end end))
        while match
        for marker = (position-if #'identity groups-start)
        for width = (and marker (- (aref groups-end marker) (aref groups-start marker)))
        unless (and width (not (position-if-not (lambda (c) (char= c (char text match)))
                                                text :start match :end to)))
          collect (make-markdown-span :start match :end to
                                      :body-start (and width (+ match width))
                                      :body-end (and width (- to width)))))

(defun backtick-end (text start end)
  (or (position-if-not (lambda (character) (char= character #\`)) text :start start :end end)
      end))

(defun fence-opener (text start end)
  (loop with inline-width = nil
        for index = start then after
        while (< index end)
        for character = (char text index)
        for after = (case character
                      (#\\ (min end (+ index 2)))
                      (#\` (backtick-end text index end))
                      (otherwise (1+ index)))
        when (char= character #\`)
          do (let ((width (- after index)))
               (cond ((eql width inline-width) (setf inline-width nil))
                     (inline-width nil)
                     ((< width 3) (setf inline-width width))
                     ((not (position #\` text :start after :end end))
                      (return (values index width)))))))

(defun fence-closer (text start end width)
  (loop for tick = (position #\` text :start start :end end)
          then (position #\` text :start after :end end)
        while tick
        for after = (backtick-end text tick end)
        when (>= (- after tick) width)
          do (when (or (= after end) (whitespace-character-p (char text after)))
               (return (values (if (position-if-not #'whitespace-character-p text
                                                    :start start :end tick)
                                   tick
                                   start)
                               after)))
             (return)))

(defun markdown-spans (text &optional (from 0) (end (length text)))
  (let ((prose-start from)
        (opening nil)
        (spans '()))
    (labels ((add-prose (stop)
               (dolist (span (inline-markdown-spans text prose-start stop))
                 (push span spans))))
      (loop for start = from then next
            while (< start end)
            for line-end = (or (position #\Newline text :start start :end end) end)
            for next = (min (1+ line-end) end)
            for first = (position-if-not #'whitespace-character-p text :start start :end line-end)
            do (cond
                 (opening
                  (multiple-value-bind (body-end close)
                      (fence-closer text start line-end (markdown-span-fence opening))
                    (when close
                      (setf (markdown-span-body-end opening) body-end
                            (markdown-span-end opening) close
                            prose-start close)
                      (push opening spans)
                      (setf opening nil))))
                 ((and first (<= (+ first 2) line-end)
                       (string= "||" text :start2 first :end2 (+ first 2))
                       (not (search "||" text :start2 (+ first 2) :end2 line-end)))
                  (let ((close (search "||" text :start2 next :end2 end)))
                    (when close
                      (add-prose start)
                      (setf prose-start (+ close 2)
                            next (1+ (or (position #\Newline text :start prose-start :end end)
                                         (1- end))))
                      (push (make-markdown-span :start start :end prose-start :block-spoiler t
                                                :body-start (+ first 2) :body-end close)
                            spans))))
                 ((and first (< line-end end) (not (char= #\> (char text first))))
                  (multiple-value-bind (tick width) (fence-opener text first line-end)
                    (when tick
                      (let ((opener (if (= tick first) start tick)))
                        (add-prose opener)
                        (setf prose-start opener
                              opening (make-markdown-span :start opener :body-start next
                                                          :fence width))))))))
      (add-prose end))
    (nreverse spans)))

(defun next-chunk-start (text start end keep-indent)
  (let ((visible (position-if-not #'whitespace-character-p text :start start :end end)))
    (if visible
        (let ((newline (position #\Newline text :start start :end visible :from-end t)))
          (cond (newline (1+ newline))
                ((or keep-indent (and (plusp start) (char= (char text (1- start)) #\Newline)))
                 start)
                (t visible)))
        end)))

(defun markdown-cut (text start end spans)
  "Return the best cut in the window, without splitting a protected span."
  (let ((paragraph nil)
        (line nil)
        (space nil))
    (loop for index from start below end
          for span = (first spans)
          for character = (char text index)
          do (cond
               ((and span (= index (markdown-span-start span)))
                (when (> (markdown-span-end span) end)
                  (setf end index)
                  (return))
                (setf index (1- (markdown-span-end span)))
                (pop spans))
               ((char= character #\Newline)
                (when (and line (not (position-if-not #'whitespace-character-p text
                                                      :start line :end index)))
                  (setf paragraph (1+ index)))
                (setf line (1+ index)))
               ((and (> index start) (whitespace-character-p character)
                     (not (whitespace-character-p (char text (1- index)))))
                (setf space index))))
    (or paragraph line space end)))

(declaim (ftype (function (string (integer 2 *)) list) chunk-text))

(defun chunk-text (text limit)
  "Fit Fluxer messages to LIMIT, counting any repeated Markdown delimiters."
  (let ((end (length text))
        (pieces '()))
    (labels ((emit (start end prefix suffix)
               (when (or (plusp (length prefix))
                         (position-if-not #'whitespace-character-p text :start start :end end))
                 (push (with-output-to-string (message)
                         (write-string prefix message)
                         (write-string text message :start start :end end)
                         (write-string suffix message))
                       pieces)))
             (body-room (budget prefix suffix)
               (- budget (message-width prefix) (message-width suffix)))
             (split-verbatim (start end prefix suffix fence)
               (let ((budget (body-room limit prefix suffix))
                     (line-suffix (and fence (format nil "~%~A" suffix))))
                 (when (<= (if fence 3 2) budget)
                   (loop for from = start then cut
                         while (< from end)
                         for hard-end = (message-end text from end budget)
                         for newline = (and fence (position #\Newline text :start from :end hard-end
                                                             :from-end t))
                         for cut = (cond (newline (1+ newline))
                                         (fence (message-end text from hard-end (1- budget)))
                                         (t hard-end))
                         do (emit from cut prefix (if (and fence (not newline)) line-suffix suffix)))
                   t)))
             (split-span (span prefix suffix depth)
               (let* ((start (markdown-span-start span))
                      (end (markdown-span-end span))
                      (body-start (markdown-span-body-start span))
                      (body-end (markdown-span-body-end span))
                      (fence (markdown-span-fence span))
                      (spoiler (markdown-span-block-spoiler span))
                      (code (and body-start (char= (char text start) #\`)))
                      (opener (cond (spoiler (format nil "~A||~%" prefix))
                                    (body-start (concatenate 'string prefix
                                                             (subseq text start body-start)))))
                      (closer (cond (fence (concatenate 'string
                                                       (make-string fence :initial-element #\`)
                                                       suffix))
                                    (spoiler (format nil "~%||~A" suffix))
                                    (body-end (concatenate 'string
                                                           (subseq text body-end end) suffix)))))
                 (cond
                   ((and (or fence code) (split-verbatim body-start body-end opener closer fence)))
                   ((and body-start (not (or fence code)) (< depth 10)
                         (<= 2 (body-room limit opener closer)))
                    (split-range body-start body-end
                                 (if spoiler (markdown-spans text body-start body-end)
                                     (inline-markdown-spans text body-start body-end))
                                 opener closer (1+ depth)))
                   (t (split-range start end nil prefix suffix depth)))))
             (split-range (start end spans prefix suffix &optional (depth 0))
               (loop with budget = (body-room limit prefix suffix)
                     with next = start
                     for first-span = (first spans)
                     for keep-indent = (and first-span (= (markdown-span-start first-span) next)
                                            (or (markdown-span-fence first-span)
                                                (markdown-span-block-spoiler first-span)))
                     for from = (next-chunk-start text next end keep-indent)
                     for hard-end = (message-end text from end budget)
                     while (< from end)
                     do (loop while (and spans (<= (markdown-span-end (first spans)) from))
                              do (pop spans))
                        (let ((span (first spans)))
                          (cond
                            ((= hard-end end)
                             (emit from end prefix suffix)
                             (return))
                            ((and span (= (markdown-span-start span) from)
                                  (> (markdown-span-end span) hard-end))
                             (split-span span prefix suffix depth)
                             (setf next (markdown-span-end span)))
                            (t
                             (setf next (markdown-cut text from hard-end spans))
                             (emit from (if (zerop (length suffix))
                                            next
                                            (1+ (or (position-if-not #'whitespace-character-p text
                                                                    :start from :end next :from-end t)
                                                    (1- from))))
                                   prefix suffix)))))))
      (cond
        ((not (position-if-not #'whitespace-character-p text)) nil)
        ((= end (message-end text 0 end limit)) (list text))
        (t (split-range 0 end (markdown-spans text) "" "")
           (nreverse pieces))))))

(declaim (ftype (function (t (integer 2 *)) list) outbound-chunks))

(defun outbound-chunks (text limit)
  "Scrub secrets from TEXT and chunk to LIMIT UTF-16 code units, or return NIL if empty."
  (let ((clean (enchiridion.llm.secrets:scrub text)))
    (if (stringp clean)
        (chunk-text clean limit)
        nil)))

;;;; Waiting between attempts.

(declaim (ftype (function (integer) real) next-backoff))

(defun next-backoff (attempt)
  "Return exponential backoff in seconds for ATTEMPT, capped at +RECONNECT-MAX-SECONDS+."
  (min +reconnect-max-seconds+
       (* +reconnect-base-seconds+ (expt 2 (max 0 (1- attempt))))))

(declaim (ftype (function (integer integer) integer) next-attempt))

(defun next-attempt (attempt connection-seconds)
  "Return the next reconnect attempt count after a connection lasting CONNECTION-SECONDS.
Resets to 1 if >= +RECONNECT-STABLE-SECONDS+; otherwise increments ATTEMPT."
  (if (>= connection-seconds +reconnect-stable-seconds+)
      1
      (1+ attempt)))

(declaim (ftype (function (t) (or null real)) retry-after-seconds))

(defun retry-after-seconds (body)
  "Parse numeric retry_after seconds from a 429 JSON BODY, or return NIL."
  (handler-case
      (let ((data (enchiridion.llm:parse-json body)))
        (when (consp data)
          (let ((value (getf data :retry_after)))
            (when (and (realp value) (not (minusp value)))
              value))))
    (error () nil)))

(declaim (ftype (function (t t) boolean) resume-window-open-p))

(defun resume-window-open-p (ended now)
  "Return T when universal time NOW is within +RESUME-WINDOW-SECONDS+ of ENDED."
  (and (integerp ended)
       (integerp now)
       (<= (- now ended) +resume-window-seconds+)))

;;;; Finding the token.

(declaim (ftype (function () string) configured-token-env))

(defun configured-token-env ()
  "Return the environment variable name the :FLUXER configuration names."
  (or (non-blank-string (enchiridion:channel-value :fluxer :token-env))
      +token-env-default+))

(declaim (ftype (function (string) (or null string)) environment-token))

(defun environment-token (name)
  "Read token from environment variable NAME and register it with the secret scrubber before returning, or NIL."
  (let ((token (non-blank-string (enchiridion.compat:environment-value name))))
    (when token
      (enchiridion.llm.secrets:register-secret name token :env)
      token)))

(declaim (ftype (function (&key (:name t)) (or null string)) resolve-token))

(defun resolve-token (&key name)
  "Resolve the Fluxer bot token from secrets store first, then environment variable NAME (default :TOKEN-ENV).
Returns NIL if missing or blank without signalling."
  (let ((name (or (non-blank-string name) (configured-token-env))))
    (or (non-blank-string (enchiridion.llm.secrets:secret-value name))
        (environment-token name))))

;;;; The socket.

(defclass fluxer-socket (websocket-driver.ws.client:client)
  ((close-code :accessor fluxer-socket-close-code :initform nil :type t
               :documentation "Close code captured from raw close frame bytes before websocket-driver drops it.")
   (closed-p :accessor fluxer-socket-closed-p :initform nil :type boolean
             :documentation "True once :close has been handled (guards against duplicate :close events).")
   (hello :accessor fluxer-socket-hello
          :initform (bordeaux-threads:make-semaphore :name "fluxer hello")
          :type t
          :documentation "Semaphore signalled when Hello arrives or the socket closes.")
   (done :accessor fluxer-socket-done
         :initform (bordeaux-threads:make-semaphore :name "fluxer done")
         :type t
         :documentation "Semaphore signalled when the socket closes to wake the heartbeat loop.")
   (heartbeat-interval :accessor fluxer-socket-heartbeat-interval :initform nil
                       :type t
                       :documentation "Heartbeat interval from Hello, in milliseconds.")
   (last-ack :accessor fluxer-socket-last-ack :initform nil :type t
             :documentation "Universal time of the last heartbeat ACK.")
   (state-lock :accessor fluxer-socket-state-lock
               :initform (bordeaux-threads:make-lock "fluxer socket")
               :type t
               :documentation "Guards mutable socket state shared between the read and session threads."))
  (:documentation
   "Gateway websocket client subclass that captures the close code from raw frame bytes
before websocket-driver discards it."))

(defmethod websocket-driver.ws.base:parse :around ((socket fluxer-socket)
                                                   data &key start end)
  "Record the close code from raw frame bytes DATA before delegating to websocket-driver."
  (let ((code (frame-close-code data start end)))
    (when code
      (bordeaux-threads:with-lock-held ((fluxer-socket-state-lock socket))
        (setf (fluxer-socket-close-code socket) code))))
  (call-next-method))

;;;; The channel.

(defclass fluxer-channel (enchiridion.channel:channel)
  ((turn :accessor fluxer-channel-turn :initarg :turn :initform nil :type t
         :documentation "Injected turn handler (lambda (msg) ...) returning a result plist.")
   (handling-p :accessor fluxer-channel-handling-p :initform nil :type boolean)
   (room-turn :reader fluxer-channel-room-turn :initarg :room-turn :initform nil)
   (room-judge :reader fluxer-channel-room-judge :initarg :room-judge :initform nil :type t)
   (room-pending :accessor fluxer-channel-room-pending :initform nil)
   (room-ready :accessor fluxer-channel-room-ready :initform nil)
   (room-bot-p :accessor fluxer-channel-room-bot-p :initform nil)
   (dm-bot-p :accessor fluxer-channel-dm-bot-p :initform nil)
   (room-seen :accessor fluxer-channel-room-seen :initform nil)
   (room-wake-time :accessor fluxer-channel-room-wake-time :initform nil)
   (room-ambient-chars :accessor fluxer-channel-room-ambient-chars :initform 0 :type integer)
   (room-flood-muted-p :accessor fluxer-channel-room-flood-muted-p :initform nil :type boolean)
   (room-judge-failures :accessor fluxer-channel-room-judge-failures :initform 0 :type (integer 0 *))
   (room-judge-last-error :accessor fluxer-channel-room-judge-last-error :initform nil :type (or null string))
   (reuse :reader fluxer-channel-reuse :initform (enchiridion.channel:make-turn-reuse))
   (followups-p :reader fluxer-channel-followups-p :initarg :followups-p :initform nil
                :type boolean)
   (config :accessor fluxer-channel-config :initarg :config :initform nil
           :type t
           :documentation "Explicit :FLUXER options or full config; NIL uses the active config.")
   (token :accessor fluxer-channel-token :initform nil :type t
          :documentation "Bot token resolved at start; never logged.")
   (socket :accessor fluxer-channel-socket :initform nil :type t
           :documentation "The live gateway socket, or NIL.")
   (send-lock :accessor fluxer-channel-send-lock
              :initform (bordeaux-threads:make-lock "fluxer send")
              :type t
              :documentation "Serializes websocket writes; websocket-driver send is unlocked and interleaving causes 4002.")
   (pending :accessor fluxer-channel-pending :initform nil :type list
            :documentation "FIFO queue of inbound MESSAGE_CREATE payloads for the turn worker.")
   (typing :accessor fluxer-channel-typing :initform nil :type list
           :documentation "Recent typing times by DM route.")
   (active-route :accessor fluxer-channel-active-route :initform nil :type list)
   (last-dm-target :accessor fluxer-channel-last-dm-target :initform nil
                   :type (or null string)
                   :documentation "Channel ID of the most recent allowlisted inbound DM, or NIL.")
   (pending-lock :accessor fluxer-channel-pending-lock
                 :initform (bordeaux-threads:make-lock "fluxer pending")
                 :type t
                 :documentation "Guards the inbox, active route, typing times, and the stop handoff.")
   (pending-ready :accessor fluxer-channel-pending-ready
                  :initform (bordeaux-threads:make-condition-variable
                             :name "fluxer pending")
                  :type t
                  :documentation "Notifies the worker when work arrives or the channel stops.")
   (worker :accessor fluxer-channel-worker :initform nil :type t
           :documentation "The one thread that runs turns.")
   (stopping-p :accessor fluxer-channel-stopping-p :initform nil :type boolean
               :documentation "True once channel shutdown has been requested.")
   (sequence :accessor fluxer-channel-sequence :initform nil :type t
             :documentation "Last processed dispatch sequence, or NIL before the first dispatch.")
   (self-id :accessor fluxer-channel-self-id :initform nil :type t
            :documentation "Bot user ID from READY, used by the echo guard.")
   (session-id :accessor fluxer-channel-session-id :initform nil :type t
               :documentation "Session ID from READY, used for op 6 Resume.")
   (session-ended :accessor fluxer-channel-session-ended :initform nil :type t
                  :documentation "Universal time when the last transport ended, for the resume window.")
   (attempt :accessor fluxer-channel-attempt :initform 0 :type integer
            :documentation "Consecutive reconnect attempts since the last stable connection.")
   (status-text :accessor fluxer-channel-status-text :initform nil :type t
                :documentation "Active custom status text from an explicit proposal, or NIL.")
   (status-expires :accessor fluxer-channel-status-expires :initform nil :type t
                   :documentation "Universal time when the active custom status expires, or NIL.")
   (status-changed :accessor fluxer-channel-status-changed :initform nil :type t
                   :documentation "Universal time of the last accepted status change, for cooldown.")
   (status-lock :accessor fluxer-channel-status-lock
                :initform (bordeaux-threads:make-lock "fluxer status")
                :type t
                :documentation "Guards custom status state across worker, read thread (READY), and heartbeat expiry.")
   (dropped :accessor fluxer-channel-dropped :initform 0 :type integer
            :documentation "How many messages a full queue has dropped.")
   (reaction-pending :accessor fluxer-channel-reaction-pending
                     :initform (make-hash-table :test #'equal) :type hash-table
                     :documentation "Coalescing map of \"channel/message\" -> newest pending reaction state.")
   (reaction-order :accessor fluxer-channel-reaction-order :initform nil :type list
                   :documentation "FIFO keys in REACTION-PENDING, bounded by +MAX-PENDING-REACTIONS+.")
   (reaction-lock :accessor fluxer-channel-reaction-lock
                  :initform (bordeaux-threads:make-lock "fluxer reactions")
                  :type t
                  :documentation "Guards REACTION-PENDING and REACTION-ORDER.")
   (reaction-ready :accessor fluxer-channel-reaction-ready
                   :initform (bordeaux-threads:make-semaphore
                              :name "fluxer reactions")
                   :type t
                   :documentation "Semaphore counting queued reaction updates.")
   (reaction-worker :accessor fluxer-channel-reaction-worker :initform nil :type t
                    :documentation "The one thread that sends reactions, or NIL.")
   (reaction-stopping-p :accessor fluxer-channel-reaction-stopping-p
                        :initform nil :type boolean
                        :documentation "True once reaction worker drain/shutdown has been requested (separate from STOPPING-P).")
   (reaction-deadline :accessor fluxer-channel-reaction-deadline :initform nil
                      :type t
                      :documentation "REAL-SECONDS deadline for draining reactions during stop, or NIL.")
   (reaction-applied :accessor fluxer-channel-reaction-applied
                     :initform (make-hash-table :test #'equal) :type hash-table
                     :documentation "Map of \"channel/message\" -> last applied emoji to skip redundant DELETEs.")
   (reaction-applied-order :accessor fluxer-channel-reaction-applied-order
                           :initform nil :type list
                           :documentation "FIFO keys in REACTION-APPLIED, bounded by +REACTION-TRACKED-LIMIT+.")
   (room-probe-seen-p :accessor fluxer-channel-room-probe-seen-p :initform nil
                      :type boolean)
   (active-reactions :accessor fluxer-channel-active-reactions :initform nil
                     :type list
                     :documentation "Reaction keys for messages claimed by the current turn.")
   (typing-target :accessor fluxer-channel-typing-target :initform nil
                  :type (or null string)
                  :documentation "DM channel ID currently showing outbound typing, or NIL.")
   (typing-pulse :accessor fluxer-channel-typing-pulse :initform 0
                 :type (integer 0 *)
                 :documentation "Monotonic counter bumped to trigger an immediate typing refresh.")
   (typing-lock :accessor fluxer-channel-typing-lock
                :initform (bordeaux-threads:make-lock "fluxer typing")
                :type t
                :documentation "Guards TYPING-TARGET, TYPING-PULSE, and TYPING-STOPPING-P.")
   (typing-ready :accessor fluxer-channel-typing-ready
                 :initform (bordeaux-threads:make-condition-variable :name "fluxer typing")
                 :type t
                 :documentation "Signalled when outbound typing starts, pulses, stops, or shuts down.")
   (typing-worker :accessor fluxer-channel-typing-worker :initform nil :type t
                  :documentation "Background thread sending outbound typing keepalives, or NIL.")
   (typing-stopping-p :accessor fluxer-channel-typing-stopping-p :initform nil
                      :type boolean
                      :documentation "True once typing worker shutdown has been requested."))
  (:documentation
   "Fluxer DM and optional room channel with separate turn and reaction workers."))

(declaim (ftype (function (&key (:turn t) (:room-turn t) (:room-judge t)
                                (:config t) (:followups-p boolean))
                           (values fluxer-channel &rest t))
                make-fluxer-channel))

(defun make-fluxer-channel (&key turn room-turn room-judge config (followups-p nil))
  "Return a stopped channel with separate callbacks for DMs and room batches."
  (make-instance 'fluxer-channel :name "fluxer" :turn turn :config config
                 :room-turn room-turn :room-judge room-judge
                 :followups-p followups-p))

;;;; What the configuration says.

(declaim (ftype (function (fluxer-channel) list) channel-options))

(defun channel-options (channel)
  "Return effective :FLUXER options for CHANNEL.
Merges a section plist over the active config key-by-key so partial overrides preserve :ALLOWED-USERS."
  (let ((config (fluxer-channel-config channel)))
    (cond
      ((null config) (enchiridion:channel-config :fluxer))
      ((enchiridion:sectioned-config-p config)
       (enchiridion:channel-config :fluxer config))
      (t (let ((options (enchiridion:channel-config :fluxer)))
           (loop for (key value) on config by #'cddr
                 do (setf (getf options key) value))
           options)))))

(declaim (ftype (function (fluxer-channel) list) channel-allowlist))

(defun channel-allowlist (channel)
  "Return the :ALLOWED-USERS list for CHANNEL, or NIL (deny all) if missing or not a list."
  (let ((allowlist (getf (channel-options channel) :allowed-users)))
    (if (listp allowlist) allowlist nil)))

(declaim (ftype (function (fluxer-channel) string) channel-token-env))

(defun channel-token-env (channel)
  "Return the configured :TOKEN-ENV name for CHANNEL, or +TOKEN-ENV-DEFAULT+."
  (or (non-blank-string (getf (channel-options channel) :token-env))
      +token-env-default+))

(declaim (ftype (function (fluxer-channel) boolean) channel-custom-status-p))

(defun channel-custom-status-p (channel)
  "Return T unless :CUSTOM-STATUS is disabled for CHANNEL."
  (not (null (getf (channel-options channel) :custom-status))))

(declaim (ftype (function (keyword) (or null integer)) shipped-status-seconds))

(defun shipped-status-seconds (key)
  "Return KEY from the shipped :FLUXER entry, or NIL when it names none."
  (getf (enchiridion:channel-config :fluxer (enchiridion:default-config)) key))

(declaim (ftype (function (fluxer-channel keyword integer integer) integer)
                status-seconds))

(defun status-seconds (channel key minimum maximum)
  "Return integer option KEY within [MINIMUM, MAXIMUM] for CHANNEL, or the shipped default."
  (let ((value (getf (channel-options channel) key)))
    (if (and (integerp value) (<= minimum value maximum))
        value
        (shipped-status-seconds key))))

(declaim (ftype (function (fluxer-channel) integer) channel-custom-status-ttl))

(defun channel-custom-status-ttl (channel)
  "Return how many seconds a custom status stays live on CHANNEL."
  (status-seconds channel :custom-status-ttl-seconds
                  1 +custom-status-max-ttl-seconds+))

(declaim (ftype (function (fluxer-channel) integer)
                channel-custom-status-cooldown))

(defun channel-custom-status-cooldown (channel)
  "Return the cooldown between accepted custom status changes on CHANNEL."
  (status-seconds channel :custom-status-cooldown-seconds
                  0 +custom-status-max-cooldown-seconds+))

(declaim (ftype (function (fluxer-channel) boolean) channel-outbound-typing-p))

(defun channel-outbound-typing-p (channel)
  "Return T when outbound typing indicators are enabled for CHANNEL."
  (not (null (getf (channel-options channel) :outbound-typing))))

(declaim (ftype (function (fluxer-channel) real) dm-debounce-seconds))

(defun dm-debounce-seconds (channel)
  "Return the DM burst debounce window in seconds (0 disables), bounded to [0, 15]."
  (let ((value (getf (channel-options channel) :dm-debounce-seconds)))
    (if (and (realp value) (<= 0 value 15))
        value
        (or (shipped-status-seconds :dm-debounce-seconds) 0))))

(declaim (ftype (function (fluxer-channel) integer) channel-max-mid-turn-messages))

(defun channel-max-mid-turn-messages (channel)
  "Return how many mid-turn send-message calls are allowed per DM turn."
  (status-seconds channel :max-mid-turn-messages 0 +max-mid-turn-messages-cap+))

;;;; Saying what happened.

(defparameter *log-lock* (bordeaux-threads:make-lock "fluxer log")
  "Serializes log lines across the read, turn, and reaction threads.")

(declaim (ftype (function (t integer) string) short-text))

(defun short-text (text limit)
  "Return the first line of TEXT truncated to LIMIT characters with \"...\"."
  (let* ((line (if (stringp text) text (format nil "~S" text)))
         (end (or (position #\Newline line) (length line))))
    (if (< end limit)
        (if (= end (length line))
            line
            (subseq line 0 end))
        (concatenate 'string (subseq line 0 limit) "..."))))

(declaim (ftype (function (string &rest t) null) note))

(defun note (control &rest arguments)
  "Write one flattened, secret-scrubbed log line to *ERROR-OUTPUT* and return NIL."
  (let* ((text (apply #'format nil control arguments))
         ;; Flatten whitespace so untrusted remote strings cannot inject extra log lines.
         (flat (substitute #\Space #\Newline
                           (substitute #\Space #\Return
                                       (substitute #\Space #\Tab text))))
         (line (enchiridion.llm.secrets:scrub flat)))
    (bordeaux-threads:with-lock-held (*log-lock*)
      (format *error-output* "~&enchiridion fluxer: ~A~%" line)
      (finish-output *error-output*)))
  nil)

(declaim (ftype (function (t) string) error-note))

(defun error-note (payload)
  "Return a short, scrubbed note from PAYLOAD, a service error body."
  (let ((text (handler-case
                  (let ((data (enchiridion.llm:parse-json payload)))
                    (or (and (consp data) (non-blank-string (getf data :message)))
                        (and (consp data) (non-blank-string (getf data :error)))))
                (error () nil))))
    (let* ((line (or text (and (stringp payload) payload) ""))
           (end (or (position #\Newline line) (length line)))
           (cut (min end 200))
           (flat (subseq line 0 cut)))
      (enchiridion.llm.secrets:scrub
       (if (< cut end)
           (concatenate 'string flat "...")
           flat)))))

;;;; Clocks and threads.

(declaim (ftype (function () real) real-seconds))

(defun real-seconds ()
  "Return monotonic clock time in seconds (sub-second resolution for heartbeats/backoff)."
  (/ (get-internal-real-time) internal-time-units-per-second))

(declaim (ftype (function (t t integer) boolean) heartbeat-ack-overdue-p))

(defun heartbeat-ack-overdue-p (sent acked now)
  "Return T when heartbeat sent at universal time SENT is unacknowledged past +HEARTBEAT-ACK-TIMEOUT-SECONDS+
at NOW (ACKED is NIL or earlier than SENT)."
  (and (integerp sent)
       (integerp now)
       (> (- now sent) +heartbeat-ack-timeout-seconds+)
       (or (not (integerp acked))
           (< acked sent))))

(declaim (ftype (function (integer integer &optional t) real) heartbeat-delay))

(defun heartbeat-delay (beat interval &optional jitter)
  "Return seconds to wait before heartbeat BEAT given INTERVAL ms.
Beat 0 waits a random jitter fraction of INTERVAL (or explicit JITTER); later beats wait one full INTERVAL."
  (let ((interval (max 1 interval)))
    (if (plusp beat)
        (/ interval 1000)
        (/ (or jitter (random interval)) 1000))))

(declaim (ftype (function (t real) boolean) join-thread-bounded))

(defun join-thread-bounded (thread seconds)
  "Wait up to SECONDS for THREAD to exit, destroying it if still alive.
Returns T if destroyed, NIL if it exited cleanly."
  (let ((destroyed nil))
    (when (and thread (bordeaux-threads:thread-alive-p thread))
      (let ((deadline (+ (real-seconds) seconds)))
        (loop while (and (bordeaux-threads:thread-alive-p thread)
                         (< (real-seconds) deadline))
              do (sleep 0.05))
        (when (bordeaux-threads:thread-alive-p thread)
          (ignore-errors (bordeaux-threads:destroy-thread thread))
          (setf destroyed t))))
    destroyed))

;;;; The socket's own small operations.

(declaim (ftype (function (t) null) close-socket))

(defun close-socket (socket)
  "Close SOCKET if non-NIL, ignoring errors. Idempotent with the :close handler."
  (when socket
    (ignore-errors (websocket-driver:close-connection socket)))
  nil)

(declaim (ftype (function (fluxer-socket t) null) note-socket-closed))

(defun note-socket-closed (socket code)
  "Idempotently mark SOCKET closed, preserve its close CODE, and signal both DONE and HELLO semaphores."
  (bordeaux-threads:with-lock-held ((fluxer-socket-state-lock socket))
    (unless (fluxer-socket-closed-p socket)
      (setf (fluxer-socket-closed-p socket) t)
      (when (and code (null (fluxer-socket-close-code socket)))
        (setf (fluxer-socket-close-code socket) code))))
  (bordeaux-threads:signal-semaphore (fluxer-socket-done socket))
  (bordeaux-threads:signal-semaphore (fluxer-socket-hello socket))
  nil)

(declaim (ftype (function (fluxer-socket integer) boolean) wait-for-hello))

(defun wait-for-hello (socket seconds)
  "Wait up to SECONDS for Hello or socket close; callers disambiguate via CLOSED-P."
  (and (bordeaux-threads:wait-on-semaphore (fluxer-socket-hello socket)
                                           :timeout seconds)
       t))

(declaim (ftype (function (fluxer-socket real) null) wait-for-close))

(defun wait-for-close (socket seconds)
  "Wait up to SECONDS for SOCKET to close, or for the wait to time out."
  (bordeaux-threads:wait-on-semaphore (fluxer-socket-done socket)
                                      :timeout (max 0.05 seconds))
  nil)

(declaim (ftype (function (fluxer-channel fluxer-socket t) string) send-frame))

(defun send-frame (channel socket frame)
  "Serialize plist FRAME to JSON and write it to SOCKET under SEND-LOCK to prevent interleaved frames (4002)."
  (let ((text (json-text frame)))
    (bordeaux-threads:with-lock-held ((fluxer-channel-send-lock channel))
      (websocket-driver:send socket text))
    text))

;;;; Custom status state machine (never signals; failures must not affect replies).

(declaim (ftype (function (fluxer-channel &optional integer) boolean)
                custom-status-live-p))

(defun custom-status-live-p (channel &optional (now (get-universal-time)))
  "Return T when CHANNEL has a non-empty custom status with strict expiry NOW < EXPIRES."
  (let ((text (fluxer-channel-status-text channel))
        (expires (fluxer-channel-status-expires channel)))
    (and (stringp text)
         (plusp (length text))
         (integerp expires)
         (< now expires))))

(declaim (ftype (function (fluxer-channel (or null string)) (or null string))
                send-presence))

(defun send-presence (channel text)
  "Send an op 3 presence frame for TEXT (or NIL to clear); returns frame text or NIL if disconnected."
  (let ((socket (fluxer-channel-socket channel)))
    (when socket
      (send-frame channel socket (presence-frame text)))))

(declaim (ftype (function (fluxer-channel t integer) list)
                apply-status-proposal))

(defun apply-status-proposal (channel proposal now)
  "Apply validated status PROPOSAL (text or :CLEAR) at NOW under STATUS-LOCK; return decision plist.
Holds STATUS-LOCK across the socket write to preserve wire ordering and prevent racing with expiry."
  (let ((outcome nil) (reason nil) (frame-p nil) (frame-text nil))
    (bordeaux-threads:with-lock-held ((fluxer-channel-status-lock channel))
      (let ((cooldown (channel-custom-status-cooldown channel))
            (live (custom-status-live-p channel now))
            (changed (fluxer-channel-status-changed channel)))
        ;; Drop expired status before deciding so clears are no-ops and new text does not deduplicate against it.
        (when (and (fluxer-channel-status-text channel) (not live))
          (setf (fluxer-channel-status-text channel) nil
                (fluxer-channel-status-expires channel) nil))
        (cond
          ((eq proposal :clear)
           (cond
             ((not live)
              (setf outcome :unchanged))
             ((and (integerp changed)
                   (< (- now changed) cooldown))
              (setf outcome :refused
                    reason (format nil "the cooldown has ~D seconds left."
                                   (- cooldown (- now changed)))))
             (t
              (setf (fluxer-channel-status-text channel) nil
                    (fluxer-channel-status-expires channel) nil
                    (fluxer-channel-status-changed channel) now
                    outcome :cleared
                    frame-p t
                    frame-text nil))))
          ((and live
                (string= proposal (fluxer-channel-status-text channel)))
           (setf outcome :unchanged))
          ((and (integerp changed)
                (< (- now changed) cooldown))
           (setf outcome :refused
                 reason (format nil "the cooldown has ~D seconds left."
                                (- cooldown (- now changed)))))
          (t
           (setf (fluxer-channel-status-text channel) proposal
                 (fluxer-channel-status-expires channel)
                 (+ now (channel-custom-status-ttl channel))
                 (fluxer-channel-status-changed channel) now
                 outcome :applied
                 frame-p t
                 frame-text proposal))))
      (when frame-p
        (handler-case
            (let ((sent (send-presence channel frame-text)))
              (unless sent
                (setf reason
                      (if frame-text
                          "no live socket; the status waits for READY."
                          "no live socket; a new session has no status."))))
          (error (condition)
            (setf reason
                  (format nil "the status frame was not sent: ~A" condition))))))
    (cond
      ((eq outcome :applied)
       (note "custom status set: ~A" (short-text frame-text 64)))
      ((eq outcome :cleared)
       (note "custom status cleared."))
      ((eq outcome :refused)
       (note "refused a custom status change: ~A" reason)))
    (list :outcome outcome
          :reason reason
          :sent (and frame-p (null reason)))))

(declaim (ftype (function (fluxer-channel t &key (:now integer)
                                             (:author (or null string)))
                            list)
                propose-custom-status))

(defun propose-custom-status (channel proposal &key (now (get-universal-time))
                                                author)
  "Autonomously apply PROPOSAL (string, :CLEAR, or NIL) as CHANNEL's custom status.
Enforces basic length, single-line, secret-scrubber, and PII checks without requiring
operator intervention. Returns (:outcome KEYWORD :reason STRING-OR-NIL :sent BOOL)."
  (declare (ignore author))
  (cond
    ((null proposal)
     (list :outcome :unchanged :reason nil :sent nil))
    ((not (channel-custom-status-p channel))
     (list :outcome :disabled
           :reason "the Fluxer channel is not opted in to a custom status."
           :sent nil))
    ((eq proposal :clear)
     (apply-status-proposal channel :clear now))
    (t
     (multiple-value-bind (text reason)
         (validate-custom-status proposal)
       (if text
           (apply-status-proposal channel text now)
           (progn
             (note "refused a custom status proposal: ~A" reason)
             (list :outcome :refused :reason reason :sent nil)))))))

(declaim (ftype (function (fluxer-channel enchiridion.channel:msg t) (or null list))
                publish-turn-status))

(defun publish-turn-status (channel message status)
  "Autonomously publish a delivered turn's custom status (subject to PII/secret checks)."
  (when (and status (channel-custom-status-p channel))
    (propose-custom-status channel status
                           :author (enchiridion.channel:msg-author message))))

(declaim (ftype (function (fluxer-channel &key (:now integer)) list)
                expire-custom-status))

(defun expire-custom-status (channel &key (now (get-universal-time)))
  "Clear CHANNEL's custom status if expired at NOW, sending an op 3 clear if connected.
Returns (:outcome (:expired|:unchanged) :reason STRING-OR-NIL :sent BOOL)."
  (let ((expired nil) (sent nil) (reason nil))
    (bordeaux-threads:with-lock-held ((fluxer-channel-status-lock channel))
      (when (and (stringp (fluxer-channel-status-text channel))
                 (integerp (fluxer-channel-status-expires channel))
                 (>= now (fluxer-channel-status-expires channel)))
        (setf (fluxer-channel-status-text channel) nil
              (fluxer-channel-status-expires channel) nil
              expired t)
        (handler-case
            (let ((socket (fluxer-channel-socket channel)))
              (when socket
                (send-frame channel socket (presence-frame nil))
                (setf sent t)))
          (error (condition)
            (setf reason (format nil "the expiry clear could not be sent: ~A"
                                 condition))))))
    (when expired
      (if reason
          (note "the custom status expired, but the clear could not be sent: ~A"
                reason)
          (note "the custom status expired.")))
    (if expired
        (list :outcome :expired :reason reason :sent sent)
        (list :outcome :unchanged :reason nil :sent nil))))

(declaim (ftype (function (fluxer-channel &key (:now integer)) list)
                reapply-custom-status))

(defun reapply-custom-status (channel &key (now (get-universal-time)))
  "Reapply a still-live custom status on a fresh READY session without resetting cooldown;
drops statuses that expired while disconnected or if :CUSTOM-STATUS was disabled."
  (let ((outcome nil) (sent nil) (reason nil) (expired nil) (disabled nil))
    (bordeaux-threads:with-lock-held ((fluxer-channel-status-lock channel))
      (let ((text (fluxer-channel-status-text channel)))
        (cond
          ((not (channel-custom-status-p channel))
           (when text
             (setf (fluxer-channel-status-text channel) nil
                   (fluxer-channel-status-expires channel) nil
                   disabled t))
           (setf outcome :disabled))
          ((null text) (setf outcome :unchanged))
          ((custom-status-live-p channel now)
           ;; Hold STATUS-LOCK across the write so expiry cannot race republish.
           (handler-case
               (if (send-presence channel text)
                   (setf outcome :reapplied sent t)
                   (setf outcome :reapplied
                         reason "the channel has no live socket."))
             (error (condition)
               (setf outcome :failed
                     reason (format nil "the status was not reapplied: ~A"
                                    condition)))))
          (t
           (setf (fluxer-channel-status-text channel) nil
                 (fluxer-channel-status-expires channel) nil
                 expired t
                 outcome :expired)))))
    (cond
      (disabled
       (note "dropped a custom status because the channel is opted out."))
      (expired (note "a custom status expired while disconnected."))
      ((eq outcome :failed)
       (note "the custom status was not reapplied: ~A" reason)))
    (list :outcome outcome :reason reason :sent sent)))

(declaim (ftype (function (fluxer-channel &key (:now integer)) list)
                custom-status))

(defun custom-status (channel &key (now (get-universal-time)))
  "Return what CHANNEL currently has as (:text TEXT :expires TIME :live BOOL)."
  (bordeaux-threads:with-lock-held ((fluxer-channel-status-lock channel))
    (list :text (fluxer-channel-status-text channel)
          :expires (fluxer-channel-status-expires channel)
          :live (custom-status-live-p channel now))))

(declaim (ftype (function (fluxer-channel fluxer-socket) string)
                send-heartbeat))

(defun send-heartbeat (channel socket)
  "Send one op 1 heartbeat carrying the last processed sequence."
  (send-frame channel socket
              (heartbeat-frame (fluxer-channel-sequence channel))))

(declaim (ftype (function (fluxer-channel) null) note-fresh-session))

(defun note-fresh-session (channel)
  "Clear session ID and dispatch sequence cursor. Must run on fresh Identify so the monotonic
sequence filter does not drop new-session dispatches (which restart at 1) as replays."
  (setf (fluxer-channel-sequence channel) nil
        (fluxer-channel-session-id channel) nil)
  nil)

(declaim (ftype (function (fluxer-channel fluxer-socket) string) send-identify))

(defun send-identify (channel socket)
  "Reset session state and send op 2 Identify on SOCKET."
  (note-fresh-session channel)
  (send-frame channel socket (identify-frame (fluxer-channel-token channel))))

(declaim (ftype (function (fluxer-channel fluxer-socket) string) send-resume))

(defun send-resume (channel socket)
  "Send op 6 Resume for the session this channel already had."
  (send-frame channel socket
              (resume-frame (fluxer-channel-token channel)
                            (fluxer-channel-session-id channel)
                            (fluxer-channel-sequence channel))))

;;;; REST.

(declaim (ftype (function (string) list) bot-headers))

(defun bot-headers (token)
  "Return REST headers with Bot authorization scheme (never placed in URLs)."
  (list (cons :authorization (format nil "Bot ~A" token))
        (cons :content-type "application/json")
        (cons :user-agent "enchiridion/0.1.0")))

(declaim (ftype (function (string) (or null string)) discover-gateway))

(defun discover-gateway (token)
  "Fetch websocket URL via GET /gateway/bot; logs and returns NIL on error."
  (handler-case
      (let* ((body (enchiridion.llm::bounded-http-request
                     (enchiridion.llm:make-http-request
                      :url (concatenate 'string +rest-base+ +gateway-path+)
                      :headers (bot-headers token) :timeout +http-timeout-seconds+)
                     :method :get :body-limit 65536))
             (data (enchiridion.llm:parse-json body))
             (url (and (consp data) (gateway-url (getf data :url)))))
        (unless url
          (note "GET ~A answered without a usable url." +gateway-path+))
        url)
    (error (condition)
      (note "gateway discovery failed: ~A" condition)
      nil)))

(declaim (ftype (function (t) (or null string)) message-id))

(defun message-id (data)
  "Return the message id in DATA, a message object, or NIL."
  (and (consp data) (non-blank-string (getf data :id))))

(declaim (ftype (function (t) (or null string)) reply-anchor))

(defun reply-anchor (data)
  "Return the gateway ID for a default or reply message."
  (when (member (getf data :type 0) '(0 19))
    (message-id data)))

(declaim (ftype (function (string string string (or null string)
                          &key (:suppress-mentions-p boolean))
                          (or null string))
                post-message))

(defvar *send-channel* nil)
(defvar *send-deadline* nil)
(defparameter +reply-deadline-seconds+ 30)

(defun wait-to-retry (seconds)
  "Wait in stop-aware slices within the reply deadline."
  (let ((end (+ (real-seconds) (min seconds +reply-deadline-seconds+))))
    (loop while (< (real-seconds) end)
          do (when (or (and *send-channel* (fluxer-channel-stopping-p *send-channel*))
                       (and *send-deadline* (>= (real-seconds) *send-deadline*)))
               (error 'enchiridion.errors:transport-error :detail "reply stopped or timed out"))
             (sleep (max 0 (min 0.05 (- end (real-seconds))))))))

(defun post-message (token channel-id text reply-to &key suppress-mentions-p)
  "Post TEXT to CHANNEL-ID, dropping the reference if its message is gone."
  (let ((url (concatenate 'string +rest-base+ "/channels/" channel-id "/messages"))
        (headers (bot-headers token))
        (rate-limits 0))
    (loop for attempt from 1 do
      (when (and *send-channel* (fluxer-channel-stopping-p *send-channel*))
        (error 'enchiridion.errors:transport-error :detail "reply stopped"))
      (handler-case
          (let ((reply (enchiridion.llm::bounded-http-request
                        (enchiridion.llm:make-http-request
                         :url url :headers headers
                         :body (json-text (message-body text reply-to
                                                         :suppress-mentions-p suppress-mentions-p))
                         :timeout +http-timeout-seconds+)
                        :body-limit 65536)))
            ;; A 2xx accepted the message even if its response cannot be parsed
            (return (message-id (ignore-errors (enchiridion.llm:parse-json reply)))))
        (dexador.error:http-request-failed (failure)
          (let ((status (dexador.error:response-status failure))
                (payload (dexador.error:response-body failure)))
            (cond
              ((and (eql status 429) (< rate-limits +rate-limit-attempts+))
               (incf rate-limits)
               (wait-to-retry (or (retry-after-seconds payload)
                                  (next-backoff rate-limits))))
              ((and reply-to (eql status 404)
                    (equal "UNKNOWN_MESSAGE"
                           (ignore-errors
                             (getf (enchiridion.llm:parse-json payload) :code))))
               (note "reply target ~A was not found; sending without the reference."
                     reply-to)
               (setf reply-to nil))
              (t
               (error 'enchiridion.errors:transport-error
                      :status status
                      :detail (format nil "~D after ~D attempt~:P: ~A"
                                      status attempt (error-note payload)))))))))))

(declaim (ftype (function (fluxer-channel string string &key (:reply-to (or null string))
                          (:suppress-mentions-p boolean)) list)
                send-reply))

(declaim (ftype (function (string string) boolean) post-typing))

(defun send-reply (channel target text &key reply-to suppress-mentions-p)
  "Send scrubbed TEXT in chunks, referencing REPLY-TO on the first chunk only.
When outbound typing is enabled, emits POST /typing strictly before posting so
the indicator only appears while actively writing a message to the channel."
  (let ((*send-channel* channel)
        (*send-deadline* (+ (real-seconds) +reply-deadline-seconds+))
        (token (fluxer-channel-token channel))
        (typing-p (and (channel-outbound-typing-p channel)
                       (fluxer-channel-typing-worker channel)
                       (non-blank-string (fluxer-channel-token channel))
                       (non-blank-string target))))
    (enchiridion.compat:with-deadline
        (+reply-deadline-seconds+
         :on-timeout (error 'enchiridion.errors:transport-error :detail "reply timed out"))
      (loop for piece in (outbound-chunks text +message-limit+)
            for anchor = (non-blank-string reply-to) then nil
            for id = (progn
                       (when typing-p
                         (post-typing token target))
                       (post-message token target piece anchor
                                     :suppress-mentions-p suppress-mentions-p))
            when id collect id))))

;;;; Reaction lifecycle: ⏳ queued -> 🔧 processing -> cleared on delivery (or ⚠️ on failure/eviction).
;;;; Cosmetic REST calls run on a dedicated worker with a bounded, per-message coalescing queue
;;;; and a bounded applied-marker table to skip redundant DELETEs.

(defparameter +queued-reaction+ "⏳"
  "The marker on a direct message that is waiting for the worker.")

(defparameter +processing-reaction+ "🔧"
  "The marker on a direct message whose turn is running.")

(defparameter +failed-reaction+ "⚠️"
  "Marker left on a DM whose turn/reply failed or was evicted from the queue.")

(defparameter +reaction-states+ '(:queued :processing :failed :delivered)
  "Valid reaction states (:DELIVERED clears the active marker).")

(defparameter +max-pending-reactions+ 128
  "Maximum distinct messages queued for the reaction worker (coalesced per message).")

(defparameter +reaction-tracked-limit+ 512
  "Maximum entries in the applied-reaction table (FIFO-evicted to bound memory).")

(defparameter +reaction-drain-seconds+ 1
  "Seconds spent draining final reaction updates (e.g., failure markers) during stop.")

(defparameter +reaction-stop-seconds+ 1
  "Seconds to wait for the reaction thread to exit after drain before destroying it.")

(defparameter +reaction-timeout-seconds+ 5
  "HTTP timeout in seconds for a single cosmetic reaction request.")

(declaim (ftype (function (t) (or null string)) message-reaction-key))

(defun message-reaction-key (data)
  "Return \"channel_id/message_id\" key for DATA, or NIL if either ID is missing."
  (let ((channel (text-field data :channel_id))
        (message (text-field data :id)))
    (when (and (plusp (length channel)) (plusp (length message)))
      (concatenate 'string channel "/" message))))

(declaim (ftype (function (t) boolean) reaction-key-p))

(defun reaction-key-p (key)
  "Return T when KEY is a channel id and a message id with a slash between."
  (and (stringp key)
       (let ((slash (position #\/ key)))
         (and slash
              (plusp slash)
              (< (1+ slash) (length key))))))

(declaim (ftype (function (string) (values string string)) reaction-parts))

(defun reaction-parts (key)
  "Return the channel id and the message id in KEY as two values."
  (let ((slash (position #\/ key)))
    (values (subseq key 0 slash) (subseq key (1+ slash)))))

(defparameter +path-unreserved+
  "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"
  "RFC 3986 unreserved characters; all other UTF-8 octets (including emoji) are percent-encoded.")

(declaim (ftype (function (string) string) percent-encode-segment))

(defun percent-encode-segment (text)
  "Return TEXT percent encoded as one URL path segment."
  (let ((octets (enchiridion.compat:encode-utf8 text))
        (out (make-string-output-stream)))
    (loop for octet across octets
          do (let ((character (code-char octet)))
               (if (and character
                        (find character +path-unreserved+ :test #'char=))
                   (write-char character out)
                   (format out "%~2,'0X" octet))))
    (get-output-stream-string out)))

(declaim (ftype (function (string string) string) reaction-url))

(defun reaction-url (key emoji)
  "Return the PUT/DELETE reaction endpoint URL for KEY and EMOJI (using literal @me)."
  (multiple-value-bind (channel message) (reaction-parts key)
    (format nil "~A/channels/~A/messages/~A/reactions/~A/@me"
            +rest-base+
            (percent-encode-segment channel)
            (percent-encode-segment message)
            (percent-encode-segment emoji))))

(declaim (ftype (function (keyword) (or null string)) reaction-emoji))

(defun reaction-emoji (state)
  "Return the marker STATE shows, or NIL for a state that shows none."
  (case state
    (:queued +queued-reaction+)
    (:processing +processing-reaction+)
    (:failed +failed-reaction+)
    (t nil)))

;;;; What the bot has on a message.

(declaim (ftype (function (t string) (or null string)) applied-reaction))

(defun applied-reaction (channel key)
  "Return the marker CHANNEL last put on KEY, or NIL."
  (gethash key (fluxer-channel-reaction-applied channel)))

(declaim (ftype (function (t string string) null) track-reaction))

(defun track-reaction (channel key emoji)
  "Remember that EMOJI is the marker on KEY, evicting the oldest entry when the
table is full. Return NIL."
  (let ((table (fluxer-channel-reaction-applied channel))
        (order (fluxer-channel-reaction-applied-order channel)))
    (setf (gethash key table) emoji)
    (setf order (append (remove key order :test #'string=) (list key)))
    (loop while (> (length order) +reaction-tracked-limit+)
          do (remhash (pop order) table))
    (setf (fluxer-channel-reaction-applied-order channel) order))
  nil)

(declaim (ftype (function (t string) null) forget-reaction))

(defun forget-reaction (channel key)
  "Forget the marker on KEY. Return NIL."
  (remhash key (fluxer-channel-reaction-applied channel))
  (setf (fluxer-channel-reaction-applied-order channel)
        (remove key (fluxer-channel-reaction-applied-order channel)
                :test #'string=))
  nil)

;;;; Sending one change.

(declaim (ftype (function (t real) boolean) reaction-wait))

(defun reaction-wait (channel seconds)
  "Wait up to SECONDS, stopping early when the channel is shutting down.
Return T when the wait ran out and NIL when a stop cut it short."
  (let ((end (+ (real-seconds) (max 0 seconds))))
    (loop
      (when (fluxer-channel-reaction-stopping-p channel)
        (return nil))
      (when (>= (real-seconds) end)
        (return t))
      (sleep (max 0.01 (min 0.05 (- end (real-seconds))))))))

(declaim (ftype (function (t string string boolean &optional integer) boolean)
                reaction-call))

(defun reaction-call (channel key emoji add-p &optional (attempt 0))
  "PUT (when ADD-P) or DELETE EMOJI on KEY; return T on success.
Treats 404 as success, retries 429 up to +RATE-LIMIT-ATTEMPTS+ times, and logs/returns NIL on other errors."
  (let ((token (non-blank-string (fluxer-channel-token channel))))
    (if (null token)
        (progn
          (note "there is no token, so a ~A marker was not sent." emoji)
          nil)
        (handler-case
            (progn
              (enchiridion.llm::bounded-http-request
               (enchiridion.llm:make-http-request
                :url (reaction-url key emoji)
                :headers (bot-headers token)
                :body ""
                :timeout +reaction-timeout-seconds+)
               :method (if add-p :put :delete)
               :body-limit 4096)
              t)
          (dexador.error:http-request-failed (failure)
            (let ((status (dexador.error:response-status failure)))
              (cond
                ((eql status 404) t)
                ((and (eql status 429)
                      (< attempt +rate-limit-attempts+)
                      (reaction-wait channel
                                     (or (retry-after-seconds
                                          (dexador.error:response-body failure))
                                         (next-backoff (1+ attempt)))))
                 (reaction-call channel key emoji add-p (1+ attempt)))
                (t
                 (note "the ~A reaction on ~A failed with ~D: ~A"
                       (if add-p "add" "remove") key status
                       (error-note (dexador.error:response-body failure)))
                 nil))))
          (error (condition)
            (note "the ~A reaction on ~A failed: ~A"
                  (if add-p "add" "remove") key condition)
            nil)))))

(declaim (ftype (function (t string keyword) (or null string))
                apply-reaction-state))

(defun apply-reaction-state (channel key state)
  "Transition KEY to STATE using the applied-marker table to skip redundant DELETEs.
If removing the prior marker fails, aborts before adding the new one to avoid leaving two markers."
  (let* ((applied (applied-reaction channel key))
         (want (reaction-emoji state)))
    (cond
      ((null want)
       (when (and applied (reaction-call channel key applied nil))
         (forget-reaction channel key))
       nil)
      ((and applied (string= applied want))
       applied)
      (t
       (let ((removed (or (null applied)
                          (reaction-call channel key applied nil))))
         (if (not removed)
             applied
             (progn
               (when applied (forget-reaction channel key))
               (when (reaction-call channel key want t)
                 (track-reaction channel key want))
               (applied-reaction channel key))))))))

;;;; The queue between the two callers and the reaction thread.

(declaim (ftype (function (t t keyword) null) enqueue-reaction))

(defun enqueue-reaction (channel key state)
  "Non-blocking enqueue of STATE for KEY on the reaction worker.
Coalesces by replacing any queued state for KEY; drops with a log line if full."
  (when (and (reaction-key-p key)
             (member state +reaction-states+))
    (let ((queued nil)
          (full nil))
      (bordeaux-threads:with-lock-held ((fluxer-channel-reaction-lock channel))
        (let ((states (fluxer-channel-reaction-pending channel)))
          (cond
            ((gethash key states)
             (setf (gethash key states) state))
            ((>= (length (fluxer-channel-reaction-order channel))
                 +max-pending-reactions+)
             (setf full t))
            (t
             (setf (gethash key states) state)
             (setf (fluxer-channel-reaction-order channel)
                   (nconc (fluxer-channel-reaction-order channel)
                          (list key)))
             (setf queued t)))))
      (when full
        (note "the reaction queue is full, so a ~(~A~) marker on ~A was dropped."
              state key))
      (when queued
        (bordeaux-threads:signal-semaphore
         (fluxer-channel-reaction-ready channel)))))
  nil)

(declaim (ftype (function (t) t) dequeue-reaction))

(defun dequeue-reaction (channel)
  "Return the next (KEY . STATE) for the reaction worker, or NIL."
  (bordeaux-threads:with-lock-held ((fluxer-channel-reaction-lock channel))
    (let ((key (pop (fluxer-channel-reaction-order channel))))
      (when key
        (let ((state (gethash key (fluxer-channel-reaction-pending channel))))
          (remhash key (fluxer-channel-reaction-pending channel))
          (cons key state))))))

(declaim (ftype (function (t) null) fail-pending-reactions))

(defun fail-pending-reactions (channel)
  "Rewrite all queued :QUEUED/:PROCESSING reaction states to :FAILED (leaving :DELIVERED intact)."
  (bordeaux-threads:with-lock-held ((fluxer-channel-reaction-lock channel))
    (let ((states (fluxer-channel-reaction-pending channel))
          (keys '()))
      (maphash (lambda (key state)
                 (when (member state '(:queued :processing))
                   (push key keys)))
               states)
      (dolist (key keys)
        (setf (gethash key states) :failed))))
  nil)

;;;; The one thread that applies them.

(declaim (ftype (function (t) boolean) reaction-drain-expired-p))

(defun reaction-drain-expired-p (channel)
  "Return T when a stop's drain window has passed."
  (let ((deadline (fluxer-channel-reaction-deadline channel)))
    (and deadline
         (fluxer-channel-reaction-stopping-p channel)
         (>= (real-seconds) deadline))))

(declaim (ftype (function (t) null) run-reaction-worker))

(defun run-reaction-worker (channel)
  "Drain queued reaction states until stopped and either empty or past +REACTION-DRAIN-SECONDS+."
  (loop
    (let ((entry (dequeue-reaction channel)))
      (cond
        (entry
         (apply-reaction-state channel (car entry) (cdr entry)))
        ((fluxer-channel-reaction-stopping-p channel)
         (return))
        (t
         (bordeaux-threads:wait-on-semaphore
          (fluxer-channel-reaction-ready channel)
          :timeout +worker-wait-seconds+))))
    (when (reaction-drain-expired-p channel)
      (return)))
  nil)

(declaim (ftype (function (t) t) start-reaction-worker))

(defun start-reaction-worker (channel)
  "Reset the reaction state and start the one thread that applies it."
  (setf (fluxer-channel-reaction-stopping-p channel) nil
        (fluxer-channel-reaction-deadline channel) nil
        (fluxer-channel-reaction-pending channel) (make-hash-table :test #'equal)
        (fluxer-channel-reaction-order channel) nil
        (fluxer-channel-reaction-applied channel) (make-hash-table :test #'equal)
        (fluxer-channel-reaction-applied-order channel) nil
        (fluxer-channel-reaction-worker channel)
        (bordeaux-threads:make-thread
         (lambda () (run-reaction-worker channel))
         :name "enchiridion fluxer reactions"))
  channel)

(declaim (ftype (function (t) null) stop-reaction-worker))

(defun stop-reaction-worker (channel)
  "Mark pending reactions failed, drain up to +REACTION-DRAIN-SECONDS+, and bounded-join the reaction thread."
  (let ((worker (fluxer-channel-reaction-worker channel)))
    (when worker
      (fail-pending-reactions channel)
      (setf (fluxer-channel-reaction-stopping-p channel) t
            (fluxer-channel-reaction-deadline channel)
            (+ (real-seconds) +reaction-drain-seconds+))
      (bordeaux-threads:signal-semaphore (fluxer-channel-reaction-ready channel))
      (join-thread-bounded worker +reaction-stop-seconds+)
      ;; Thread is stopped; avoid taking REACTION-LOCK in case it was destroyed while holding it.
      (let ((left (length (fluxer-channel-reaction-order channel))))
        (setf (fluxer-channel-reaction-pending channel) (make-hash-table :test #'equal)
              (fluxer-channel-reaction-order channel) nil)
        (when (plusp left)
          (note "~D reaction~:P were not sent before the stop." left)))
      (setf (fluxer-channel-reaction-worker channel) nil)))
  nil)

;;;; Outbound typing indicator: POST /channels/{channel_id}/typing keepalive.

(declaim (ftype (function (string) string) typing-url))

(defun typing-url (channel-id)
  "Return the POST typing indicator endpoint URL for CHANNEL-ID."
  (format nil "~A/channels/~A/typing"
          +rest-base+
          (percent-encode-segment channel-id)))

(declaim (ftype (function (string string) boolean) post-typing))

(defun post-typing (token channel-id)
  "Send one best-effort outbound typing indicator to CHANNEL-ID; return T on 2xx."
  (handler-case
      (progn
        (enchiridion.llm::bounded-http-request
         (enchiridion.llm:make-http-request
          :url (typing-url channel-id)
          :headers (bot-headers token)
          :body ""
          :timeout +typing-timeout-seconds+)
         :method :post
         :body-limit 4096)
        t)
    (error (condition)
      (note "the typing indicator for ~A failed: ~A"
            channel-id (or (ignore-errors (enchiridion.errors:condition-report-line condition))
                           (type-of condition)))
      nil)))

(declaim (ftype (function (fluxer-channel t) null) start-typing-indicator))

(defun start-typing-indicator (channel target)
  "Begin periodic outbound typing indicators for TARGET when enabled."
  (let ((clean (non-blank-string target)))
    (when (and clean (channel-outbound-typing-p channel))
      (bordeaux-threads:with-lock-held ((fluxer-channel-typing-lock channel))
        (setf (fluxer-channel-typing-target channel) clean)
        (incf (fluxer-channel-typing-pulse channel))
        (bordeaux-threads:condition-notify (fluxer-channel-typing-ready channel)))))
  nil)

(declaim (ftype (function (fluxer-channel) null) pulse-typing-indicator))

(defun pulse-typing-indicator (channel)
  "Trigger an immediate outbound typing refresh if a turn is currently typing."
  (bordeaux-threads:with-lock-held ((fluxer-channel-typing-lock channel))
    (when (fluxer-channel-typing-target channel)
      (incf (fluxer-channel-typing-pulse channel))
      (bordeaux-threads:condition-notify (fluxer-channel-typing-ready channel))))
  nil)

(declaim (ftype (function (fluxer-channel) null) stop-typing-indicator))

(defun stop-typing-indicator (channel)
  "Stop outbound typing indicators for the active turn."
  (bordeaux-threads:with-lock-held ((fluxer-channel-typing-lock channel))
    (setf (fluxer-channel-typing-target channel) nil)
    (bordeaux-threads:condition-notify (fluxer-channel-typing-ready channel)))
  nil)

(declaim (ftype (function (fluxer-channel) null) run-typing-worker))

(defun run-typing-worker (channel)
  "Send periodic outbound typing indicators while TYPING-TARGET is active."
  (let ((lock (fluxer-channel-typing-lock channel))
        (ready (fluxer-channel-typing-ready channel)))
    (loop
      (multiple-value-bind (stop-p target pulse)
          (bordeaux-threads:with-lock-held (lock)
            (loop while (and (not (fluxer-channel-typing-stopping-p channel))
                             (null (fluxer-channel-typing-target channel)))
                  do (bordeaux-threads:condition-wait ready lock))
            (values (fluxer-channel-typing-stopping-p channel)
                    (fluxer-channel-typing-target channel)
                    (fluxer-channel-typing-pulse channel)))
        (when stop-p
          (return))
        (let ((token (non-blank-string (fluxer-channel-token channel))))
          (when (and token target (channel-outbound-typing-p channel))
            (post-typing token target)))
        (let ((deadline (+ (real-seconds) +typing-refresh-seconds+)))
          (bordeaux-threads:with-lock-held (lock)
            (loop while (and (not (fluxer-channel-typing-stopping-p channel))
                             (equal target (fluxer-channel-typing-target channel))
                             (= pulse (fluxer-channel-typing-pulse channel))
                             (< (real-seconds) deadline))
                  do (bordeaux-threads:condition-wait
                      ready lock :timeout (max 0.01 (- deadline (real-seconds))))))))))
  nil)

(declaim (ftype (function (fluxer-channel) fluxer-channel) start-typing-worker))

(defun start-typing-worker (channel)
  "Reset typing state and start the outbound typing keepalive thread."
  (bordeaux-threads:with-lock-held ((fluxer-channel-typing-lock channel))
    (setf (fluxer-channel-typing-stopping-p channel) nil
          (fluxer-channel-typing-target channel) nil
          (fluxer-channel-typing-pulse channel) 0))
  (setf (fluxer-channel-typing-worker channel)
        (bordeaux-threads:make-thread
         (lambda () (run-typing-worker channel))
         :name "enchiridion fluxer typing"))
  channel)

(declaim (ftype (function (fluxer-channel) null) stop-typing-worker))

(defun stop-typing-worker (channel)
  "Stop and bounded-join the outbound typing worker thread."
  (let ((worker (fluxer-channel-typing-worker channel)))
    (when worker
      (bordeaux-threads:with-lock-held ((fluxer-channel-typing-lock channel))
        (setf (fluxer-channel-typing-stopping-p channel) t
              (fluxer-channel-typing-target channel) nil)
        (bordeaux-threads:condition-notify (fluxer-channel-typing-ready channel)))
      (join-thread-bounded worker +typing-stop-seconds+)
      (setf (fluxer-channel-typing-worker channel) nil)))
  nil)

;;;; The queue between the read thread and the worker.

(defun dm-route (target author)
  (when (and (non-blank-string target) (non-blank-string author))
    (list target author)))

(defun inbound-route (data)
  (dm-route (text-field data :channel_id) (author-id data)))

(defun clear-typing (channel route)
  "Remove ROUTE's typing time with the inbox lock held."
  (when route
    (setf (fluxer-channel-typing channel)
          (delete route (fluxer-channel-typing channel) :key #'car :test #'equal))))

(declaim (ftype (function (fluxer-channel t) null) enqueue-inkbound))

(defun enqueue-inkbound (channel data)
  "Queue DATA, evicting the oldest waiting message if full."
  (let ((dropped nil)
        (refused nil))
    (bordeaux-threads:with-lock-held ((fluxer-channel-pending-lock channel))
      (cond
        ((fluxer-channel-stopping-p channel) (setf refused :stopping))
        ((enchiridion.channel:channel-paused-p channel) (setf refused :paused))
        (t
         (when (>= (length (fluxer-channel-pending channel)) +max-pending-messages+)
           (setf dropped (pop (fluxer-channel-pending channel)))
           (incf (fluxer-channel-dropped channel)))
         (clear-typing channel (inbound-route data))
         (setf (fluxer-channel-pending channel)
               (nconc (fluxer-channel-pending channel) (list data)))
         (bordeaux-threads:condition-notify (fluxer-channel-pending-ready channel)))))
    (cond
      (refused
       (note "the channel is ~(~A~), so a message was not queued." refused)
       (enqueue-reaction channel (message-reaction-key data) :failed))
      (dropped
       (note "the queue is full, so the oldest waiting message was dropped (~D so far)."
             (fluxer-channel-dropped channel))
       (enqueue-reaction channel (message-reaction-key dropped) :failed))))
  nil)

(defconstant +room-wake-spacing+ 15)
(defconstant +room-max-wait+ 60)
(defconstant +room-message-limit+ 8)
(defconstant +room-text-limit+ 500)
(defconstant +room-seen-limit+ 128)

(defstruct room-batch target anchor messages first-at last-at (mentioned-p nil :type boolean))

(declaim (ftype (function (list) (or null integer)) room-debounce-seconds))

(defun room-debounce-seconds (options)
  (let ((seconds (getf options :room-debounce-seconds)))
    (and (typep seconds '(integer 1 30)) seconds)))

(declaim (ftype (function (fluxer-channel real) room-batch) take-room-batch))

(defun take-room-batch (channel now)
  "Claim the pending batch under the inbox lock."
  (let ((batch (shiftf (fluxer-channel-room-pending channel) nil)))
    (setf (room-batch-messages batch) (nreverse (room-batch-messages batch))
          (fluxer-channel-room-wake-time channel) now)
    batch))

(declaim (ftype (function (fluxer-channel) (or null real)) room-deadline))

(defun room-deadline (channel)
  "Return the trailing deadline, capped at 60 seconds and subject to wake spacing."
  (let ((batch (fluxer-channel-room-pending channel)))
    (when batch
      (let ((delay (room-debounce-seconds (channel-options channel)))
            (last (fluxer-channel-room-wake-time channel)))
        (when delay
          (max (min (+ (room-batch-first-at batch) +room-max-wait+)
                    (+ (room-batch-last-at batch) delay))
               (if last (+ last +room-wake-spacing+) 0)))))))

(declaim (ftype (function (fluxer-channel &key (:wait-p boolean) (:clock function)
                                              (:track-p boolean) (:wait function)) t)
                claim-inkbound))

(defun claim-inkbound (channel &key (wait-p nil) (clock #'real-seconds) (track-p nil)
                                   (wait #'bordeaux-threads:condition-wait))
  "Pop the oldest waiting payload, optionally waiting until work or shutdown."
  (let ((lock (fluxer-channel-pending-lock channel)))
    (bordeaux-threads:with-lock-held (lock)
      (flet ((claim (data)
               (when track-p
                 (setf (fluxer-channel-handling-p channel) t)
                 (unless (room-batch-p data)
                   (let ((route (inbound-route data)))
                     (when route
                       (setf (fluxer-channel-active-route channel) route)))))
               data))
        (loop
          (when (fluxer-channel-stopping-p channel)
            (return nil))
          (when (fluxer-channel-pending channel)
            (return (claim (pop (fluxer-channel-pending channel)))))
          (when (fluxer-channel-room-ready channel)
            (return (claim (shiftf (fluxer-channel-room-ready channel) nil))))
          (let* ((deadline (room-deadline channel))
                 (now (and deadline (funcall clock))))
            (when (and deadline (<= deadline now))
              (return (claim (take-room-batch channel now))))
            (unless wait-p
              (return nil))
            (funcall wait (fluxer-channel-pending-ready channel) lock
                     :timeout (and deadline (- deadline now)))))))))

;;;; The worker: the one thread that runs a turn.

(defun typing-expires-at (channel route &optional (fresh +typing-fresh-seconds+))
  (let ((entry (assoc route (fluxer-channel-typing channel) :test #'equal)))
    (when entry (+ (cdr entry) fresh))))

(defun claim-followups (channel select route grace
                        &key (clock #'real-seconds) (wait #'bordeaux-threads:condition-wait))
  "Claim matching payloads. Wait for fresh typing at most GRACE seconds."
  (let ((lock (fluxer-channel-pending-lock channel))
        (deadline (when (plusp grace) (+ (funcall clock) grace)))
        (waited nil))
    (bordeaux-threads:with-lock-held (lock)
      (loop
        (when (fluxer-channel-stopping-p channel)
          (return (values nil waited)))
        (multiple-value-bind (claimed waiting room-p)
            (funcall select (fluxer-channel-pending channel))
          (when claimed
            (setf (fluxer-channel-pending channel) waiting)
            (dolist (data claimed)
              (let ((key (message-reaction-key data)))
                (when key (push key (fluxer-channel-active-reactions channel)))))
            (return (values claimed waited)))
          (let* ((now (funcall clock))
                 (typing-end (when (and deadline room-p)
                               (typing-expires-at channel route)))
                 (wait-until (when typing-end (min deadline typing-end))))
            (unless (and wait-until (< now wait-until))
              (return (values nil waited)))
            (setf waited t)
            (funcall wait (fluxer-channel-pending-ready channel)
                     lock :timeout (- wait-until now))))))))

(defun burst-entry (data)
  "Return DATA as a rich message when it carries attachments, else its legacy text entry."
  (if (getf data :attachments)
      (message-create->msg data)
      (let ((text (text-field data :content))
            (sent (message-sent-time data)))
        (if (and sent (plusp sent)) (cons text sent) text))))

(defun collect-dm-burst (channel initial &key (clock #'real-seconds)
                                           (wait #'bordeaux-threads:condition-wait))
  "Wait briefly after INITIAL for rapid follow-up DMs on the same route so a
burst of small messages enters one turn together. Extends while messages arrive
or the sender is actively typing, bounded by :TYPING-WAIT-SECONDS (or debounce)
per message and capped at 30 seconds total."
  (let* ((debounce (dm-debounce-seconds channel))
         (typing-wait (status-seconds channel :typing-wait-seconds 0 30))
         (route (inbound-route initial)))
    (when (and (fluxer-channel-followups-p channel)
               (or (plusp debounce) (plusp typing-wait))
               route)
      (labels ((text (data) (text-field data :content))
               (matches (data)
                 (and (equal route (inbound-route data))
                      (or (non-blank-string (text data))
                          (consp (getf data :attachments))))))
        (let* ((lock (fluxer-channel-pending-lock channel))
               (select (enchiridion.channel:make-followup-selector
                        #'matches #'text :count +dm-burst-message-limit+))
               (max-wait (max debounce typing-wait))
               (first-at (funcall clock))
               (burst-ceiling (+ first-at (max max-wait 30)))
               (hard-deadline (min burst-ceiling (+ first-at max-wait)))
               (quiet-deadline (min hard-deadline (+ first-at debounce)))
               (collected nil))
          (bordeaux-threads:with-lock-held (lock)
            (setf (fluxer-channel-active-route channel) route)
            (loop
              (when (fluxer-channel-stopping-p channel)
                (return (nreverse collected)))
              (multiple-value-bind (claimed waiting room-p)
                  (funcall select (fluxer-channel-pending channel))
                (when claimed
                  (setf (fluxer-channel-pending channel) waiting)
                  (dolist (item claimed)
                    (push item collected))
                  (let ((now (funcall clock)))
                    (setf hard-deadline (min burst-ceiling (+ now max-wait))
                          quiet-deadline (min hard-deadline (+ now debounce))))
                  (unless room-p
                    (return (nreverse collected))))
                (unless claimed
                  (let* ((now (funcall clock))
                         (typing-end (when room-p
                                       (typing-expires-at channel route +dm-typing-fresh-seconds+)))
                         (wait-until (min hard-deadline
                                          (if (and typing-end (> typing-end quiet-deadline))
                                              typing-end
                                              quiet-deadline))))
                    (unless (< now wait-until)
                      (return (nreverse collected)))
                    (funcall wait (fluxer-channel-pending-ready channel)
                             lock :timeout (- wait-until now))))))))))))

(defun make-turn-steer (channel route)
  "Return the follow-up callback for an authenticated DM route.
A claimed message is its text, paired with the gateway send time when the
payload carries one, so the kernel can date the follow-up."
  (when route
    (labels ((text (data) (text-field data :content))
             (matches (data)
               (and (equal route (inbound-route data))
                    (or (non-blank-string (text data))
                        (consp (getf data :attachments))))))
      (let ((select (enchiridion.channel:make-followup-selector
                     #'matches #'text :count +dm-burst-message-limit+))
            (grace (status-seconds channel :typing-wait-seconds 0 30))
            (held-p nil))
        (lambda (phase)
          (multiple-value-bind (claimed waited)
              (claim-followups channel select route
                               (if (and (eq phase :before-final) (not held-p)) grace 0))
            (when waited (setf held-p t))
            (mapcar #'burst-entry claimed)))))))

(defun make-turn-sender (channel target anchor anchor-box)
  "Return the mid-turn send callback for an active DM turn.
Uses ANCHOR on the first message posted in the turn (recording it in ANCHOR-BOX)
and pulses the outbound typing indicator after each send so long work stays visible."
  (let ((limit (channel-max-mid-turn-messages channel))
        (sent 0))
    (when (and (fluxer-channel-followups-p channel)
               (non-blank-string (fluxer-channel-token channel))
               (non-blank-string target)
               (plusp limit))
      (lambda (text)
        (cond
          ((fluxer-channel-stopping-p channel)
           (error 'enchiridion.errors:tool-error
                  :tool "send-message"
                  :detail "The Fluxer channel is stopping."))
          ((>= sent limit)
           (error 'enchiridion.errors:tool-error
                  :tool "send-message"
                  :detail (format nil "Mid-turn message limit (~D) reached for this turn; finish with your final reply."
                                  limit)))
          (t
           (let ((reply-to (unless (car anchor-box)
                             (setf (car anchor-box) t)
                             anchor)))
             (send-reply channel target text :reply-to reply-to)
             (incf sent)
             "Sent.")))))))

(defun set-active-reactions (channel keys &optional route)
  (bordeaux-threads:with-lock-held ((fluxer-channel-pending-lock channel))
    (let ((active (fluxer-channel-active-route channel)))
      (unless (or route (member active (fluxer-channel-pending channel)
                                :key #'inbound-route :test #'equal))
        (clear-typing channel active)))
    (setf (fluxer-channel-active-reactions channel) keys
          (fluxer-channel-active-route channel) route)))

(declaim (ftype (function (fluxer-channel t &key (:burst list)) null) handle-inkbound))

(defun handle-inkbound (channel data &key burst)
  "Execute one turn for DATA (and any coalesced BURST messages) and send its reply,
catching errors so the worker stays alive.
Marks :DELIVERED only after all reply chunks succeed; otherwise marks :FAILED."
  (let* ((*attachment-bytes-left* enchiridion.media:+max-bytes+)
         (*attachment-count-left* enchiridion.media:+max-parts+)
         (message (message-create->msg data))
         (items (cons data burst))
         (keys (loop for item in items
                     for k = (message-reaction-key item)
                     when k collect k))
         (route (inbound-route data))
         (target (enchiridion.channel:msg-target message))
         (anchor (reply-anchor data))
         (anchor-box (list nil))
         (reuse (fluxer-channel-reuse channel))
         (turn (fluxer-channel-turn channel))
         (completed nil))
    (when burst
      (setf (enchiridion.channel:msg-burst message)
            (mapcar #'burst-entry burst)))
    (unwind-protect
         (progn
           (set-active-reactions channel keys route)
           (dolist (k keys)
             (enqueue-reaction channel k :processing))
           (cond
             ((not (functionp turn))
              (note "there is no turn function, so ~A was not answered."
                    (enchiridion.channel:message-digest message))
              (dolist (k keys)
                (enqueue-reaction channel k :failed)))
             ((handler-case
                  (let* ((enchiridion.channel:*turn-sender*
                           (make-turn-sender channel target anchor anchor-box))
                         (result (if (fluxer-channel-followups-p channel)
                                     (funcall turn message (make-turn-steer channel route)
                                              (enchiridion.channel:take-turn-work reuse route))
                                     (funcall turn message))))
                    (cond
                      ((not (listp result))
                       (note "the turn answered ~S, which is not a result plist."
                             result)
                       nil)
                      ((not (getf result :ok-p))
                       (note "the turn failed for ~A: ~A"
                             (enchiridion.channel:message-digest message)
                             (or (getf result :error) "no reason given"))
                       nil)
                      ((getf result :silent-p)
                       (if (car anchor-box)
                           (progn
                             (when route
                               (enchiridion.channel:remember-turn-work
                                reuse route (getf result :work)))
                             (ignore-errors
                               (publish-turn-status channel message (getf result :status))))
                           (note "chose not to reply to message ~A."
                                 (enchiridion.channel:msg-id message)))
                       t)
                      ((not (non-blank-string (getf result :reply)))
                       (note "the turn returned no reply for message ~A."
                             (enchiridion.channel:msg-id message))
                       nil)
                      (t
                       (handler-case
                           (progn
                             (send-reply channel
                                         target
                                         (getf result :reply)
                                         :reply-to (unless (car anchor-box) anchor))
                             (when route
                               (enchiridion.channel:remember-turn-work reuse route (getf result :work)))
                             (ignore-errors
                               (publish-turn-status channel message (getf result :status)))
                             t)
                         (error (condition)
                           (note "the reply for ~A did not finish: ~A"
                                 (enchiridion.channel:message-digest message)
                                 condition)
                           nil)))))
                (error (condition)
                  (note "the turn for ~A signalled: ~A"
                        (enchiridion.channel:message-digest message)
                        condition)
                  nil))
              (dolist (claimed (fluxer-channel-active-reactions channel))
                (enqueue-reaction channel claimed :delivered)))
             (t
              (dolist (claimed (fluxer-channel-active-reactions channel))
                (enqueue-reaction channel claimed :failed))))
           (setf completed t))
      (stop-typing-indicator channel)
      ;; Leave active reactions if destroyed mid-turn so STOP-WORKER marks it failed.
      (when completed
        (set-active-reactions channel nil))))
  nil)

(declaim (ftype (function (fluxer-channel room-batch) null) handle-room-batch))

(defparameter +room-judge-failure-alert-threshold+ 3
  "Consecutive room-judge failures before logging a degraded-judge warning.")

(declaim (ftype (function (fluxer-channel string) (integer 0 *)) record-room-judge-failure))

(defun record-room-judge-failure (channel detail)
  "Increment CHANNEL's consecutive room-judge failure counter and warn once degraded."
  (let ((count (bordeaux-threads:with-lock-held ((fluxer-channel-pending-lock channel))
                 (setf (fluxer-channel-room-judge-last-error channel) detail)
                 (incf (fluxer-channel-room-judge-failures channel)))))
    (when (>= count +room-judge-failure-alert-threshold+)
      (enchiridion.log:log-warn :fluxer
                                "room judge degraded (~D consecutive failures; last: ~A)"
                                count detail))
    count))

(declaim (ftype (function (fluxer-channel) null) reset-room-judge-failures))

(defun reset-room-judge-failures (channel)
  "Clear CHANNEL's consecutive room-judge failure counter after a healthy verdict."
  (bordeaux-threads:with-lock-held ((fluxer-channel-pending-lock channel))
    (setf (fluxer-channel-room-judge-failures channel) 0
          (fluxer-channel-room-judge-last-error channel) nil))
  nil)

(declaim (ftype (function (fluxer-channel) list) fluxer-room-judge-health))

(defun fluxer-room-judge-health (channel)
  "Return a plist describing CHANNEL's room-judge health."
  (bordeaux-threads:with-lock-held ((fluxer-channel-pending-lock channel))
    (let ((count (fluxer-channel-room-judge-failures channel)))
      (list :consecutive-failures count
            :last-error (fluxer-channel-room-judge-last-error channel)
            :degraded-p (>= count +room-judge-failure-alert-threshold+)))))

(defun handle-room-batch (channel batch)
  "Reply to the platform route without entering the DM turn or reaction paths."
  (bordeaux-threads:with-lock-held ((fluxer-channel-pending-lock channel))
    (cond
      ((room-batch-mentioned-p batch)
       (setf (fluxer-channel-room-ambient-chars channel) 0
             (fluxer-channel-room-flood-muted-p channel) nil))
      ((not (fluxer-channel-room-flood-muted-p channel))
       (setf (fluxer-channel-room-ambient-chars channel) 0))))
  (handler-case
      (let* ((judge (fluxer-channel-room-judge channel))
             (speak-p
               (or (room-batch-mentioned-p batch)
                   (not (functionp judge))
                   (handler-case
                       (enchiridion.compat:with-deadline
                           (15 :on-timeout
                               (progn
                                 (record-room-judge-failure channel "deadline expired")
                                 (note "the room judge deadline expired.")
                                 t))
                         (let ((verdict (not (null (funcall judge (room-batch-messages batch))))))
                           (reset-room-judge-failures channel)
                           verdict))
                     (error (condition)
                       (record-room-judge-failure channel (format nil "~A" (type-of condition)))
                       (note "the room judge failed (~A)." (type-of condition))
                       t)))))
        (when speak-p
          (let ((reply (enchiridion.compat:with-deadline
                           (30 :on-timeout (progn (note "the room model deadline expired.") nil))
                         (funcall (fluxer-channel-room-turn channel) (room-batch-messages batch)))))
            (when (non-blank-string reply)
              (send-reply channel (room-batch-target batch) reply
                          :reply-to (room-batch-anchor batch) :suppress-mentions-p t)))))
    (error (condition) (note "the room turn failed (~A)." (type-of condition))))
  nil)

(declaim (ftype (function (fluxer-channel) null) run-worker))

(defun run-worker (channel)
  "Process queued messages sequentially until the channel stops."
  (loop for data = (claim-inkbound channel :wait-p t :track-p t)
        while data
        do (unwind-protect
                (if (room-batch-p data)
                    (handle-room-batch channel data)
                    (let ((burst (collect-dm-burst channel data)))
                      (handle-inkbound channel data :burst burst)))
             (bordeaux-threads:with-lock-held ((fluxer-channel-pending-lock channel))
               (setf (fluxer-channel-handling-p channel) nil
                     (fluxer-channel-active-route channel) nil))))
  nil)

(defmethod enchiridion.channel:channel-pause ((channel fluxer-channel))
  (bordeaux-threads:with-lock-held ((fluxer-channel-pending-lock channel))
    (setf (enchiridion.channel:channel-paused-p channel) t
          (fluxer-channel-room-pending channel) nil
          (fluxer-channel-room-ambient-chars channel) 0
          (fluxer-channel-room-flood-muted-p channel) nil
          (fluxer-channel-typing channel) nil))
  (values "" t))

(defmethod enchiridion.channel:channel-resume ((channel fluxer-channel))
  (bordeaux-threads:with-lock-held ((fluxer-channel-pending-lock channel))
    (setf (enchiridion.channel:channel-paused-p channel) nil))
  (values "" t))

(defmethod enchiridion.channel:channel-drained-p ((channel fluxer-channel))
  (bordeaux-threads:with-lock-held ((fluxer-channel-pending-lock channel))
    (not (or (fluxer-channel-handling-p channel)
             (fluxer-channel-pending channel)
             (fluxer-channel-room-ready channel)))))

(declaim (ftype (function (fluxer-channel) null) stop-worker))

(defun stop-worker (channel)
  "Set STOPPING-P, wake and bounded-join the turn worker, and mark any destroyed or queued
messages :FAILED. Must run before STOP-REACTION-WORKER so failure markers can be drained."
  (bordeaux-threads:with-lock-held ((fluxer-channel-pending-lock channel))
    (setf (fluxer-channel-stopping-p channel) t)
    (bordeaux-threads:condition-notify (fluxer-channel-pending-ready channel)))
  (let ((worker (fluxer-channel-worker channel))
        (abandoned nil)
        (active nil)
        (waiting nil))
    (when worker
      (setf abandoned (join-thread-bounded worker +stop-join-seconds+)
            (fluxer-channel-worker channel) nil))
    (bordeaux-threads:with-lock-held ((fluxer-channel-pending-lock channel))
      (setf active (fluxer-channel-active-reactions channel)
            (fluxer-channel-active-reactions channel) nil
            waiting (fluxer-channel-pending channel)
            (fluxer-channel-pending channel) nil
            (fluxer-channel-room-pending channel) nil
            (fluxer-channel-room-ready channel) nil
            (fluxer-channel-room-ambient-chars channel) 0
            (fluxer-channel-room-flood-muted-p channel) nil
            (fluxer-channel-handling-p channel) nil
            (fluxer-channel-active-route channel) nil
            (fluxer-channel-typing channel) nil))
    (when abandoned
      (dolist (key active)
        (enqueue-reaction channel key :failed)))
    (dolist (data waiting)
      (enqueue-reaction channel (message-reaction-key data) :failed))
    (when waiting
      (note "~D waiting message~:P dropped at the stop." (length waiting))))
  nil)

;;;; Read-thread frame handlers (must stay non-blocking so heartbeats never stall).

(declaim (ftype (function (t) (or null string)) message-text))

(defun message-text (message)
  "Return MESSAGE if it is a text string, else NIL (binary frames are ignored)."
  (and (stringp message) message))

(declaim (ftype (function (fluxer-socket t) null) note-hello))

(defun note-hello (socket frame)
  "Record the interval Hello names and wake the thread waiting for it."
  (let ((interval (hello-interval frame)))
    (when interval
      (setf (fluxer-socket-heartbeat-interval socket) interval)))
  (bordeaux-threads:signal-semaphore (fluxer-socket-hello socket))
  nil)

(declaim (ftype (function (fluxer-socket) null) note-ack))

(defun note-ack (socket)
  "Record that the gateway accepted a heartbeat."
  (setf (fluxer-socket-last-ack socket) (get-universal-time))
  nil)

(declaim (ftype (function (fluxer-channel fluxer-socket) null)
                note-invalid-session))

(defun note-invalid-session (channel socket)
  "Re-identify on the same open socket after op 9 (session is unresumable)."
  (unless (fluxer-channel-stopping-p channel)
    (send-identify channel socket))
  nil)

(declaim (ftype (function (fluxer-socket) null) note-reconnect-requested))

(defun note-reconnect-requested (socket)
  "Log op 7 reconnect request and close SOCKET so the reconnect loop resumes or re-identifies."
  (note "the gateway asked for a reconnect.")
  (close-socket socket)
  nil)

(declaim (ftype (function (fluxer-channel t) null) note-ready))

(declaim (ftype (function (t) (or null string)) ready-user-id))

(defun ready-user-id (data)
  "Extract the bot's user ID from READY payload DATA (:user/:id or :user_id), or NIL."
  (or (let ((user (and (consp data) (getf data :user))))
        (and (consp user) (non-blank-string (getf user :id))))
      (non-blank-string (and (consp data) (getf data :user_id)))))

(declaim (ftype (function (fluxer-channel t) null) note-ready))

(defun note-ready (channel frame)
  "Record self ID and session ID from READY and reapply any live custom status.
Does not reset reconnect attempts (handled by NEXT-ATTEMPT after +RECONNECT-STABLE-SECONDS+)."
  (let ((data (frame-data frame)))
    (when (consp data)
      (setf (fluxer-channel-self-id channel) (ready-user-id data))
      (setf (fluxer-channel-session-id channel)
            (non-blank-string (getf data :session_id))))
    (note "connected as ~A." (or (fluxer-channel-self-id channel)
                                 "an unknown user"))
    (reapply-custom-status channel))
  nil)

(declaim (ftype (function (list t) t) check-sender))

(defun check-sender (allowlist id)
  "Return ID if allowlisted, otherwise signal ENCHIRIDION.ERRORS:UNAUTHORIZED."
  (unless (allowed-p allowlist id)
    (error 'enchiridion.errors:unauthorized :channel (or id "an unknown sender")))
  id)

(declaim (ftype (function (t t t) boolean) room-match-p))

(defun room-match-p (room guild target)
  "Match a configured guild and channel pair, never a missing ID."
  (and (non-blank-string guild) (non-blank-string target)
       (equal room (list guild target))))

(declaim (ftype (function (t string) boolean) directly-mentioned-p))

(defun directly-mentioned-p (data self)
  "Check the platform's user mentions, not text or role mentions."
  (let ((mentions (getf data :mentions)))
    (and (listp mentions)
         (not (null (some (lambda (entry)
                            (and (consp entry)
                                 (equal self (ignore-errors (getf entry :id)))))
                          mentions))))))

(declaim (ftype (function (fluxer-channel t &key (:now real)) null) offer-room-message))

(defun offer-room-message (channel data &key (now (real-seconds)))
  "Keep up to eight short messages and wake at most once per 15 seconds."
  (unless (functionp (fluxer-channel-room-turn channel))
    (return-from offer-room-message nil))
  (let* ((options (channel-options channel))
         (target (text-field data :channel_id))
         (self (fluxer-channel-self-id channel)))
    (unless (and (room-match-p (getf options :room-gate)
                               (text-field data :guild_id) target)
                 (non-blank-string self)
                 (allowed-p (getf options :allowed-users) (author-id data))
                 (not (own-author-p data self))
                 (if (bot-author-p data)
                     (and (bot-profile-p options (author-id data))
                          (directly-mentioned-p data self))
                     (not (bot-profile-p options (author-id data)))))
      (return-from offer-room-message nil))
    (let ((id (message-id data))
          (text (non-blank-string (text-field data :content))))
      (when (and id text)
        (bordeaux-threads:with-lock-held ((fluxer-channel-pending-lock channel))
          (unless (or (fluxer-channel-stopping-p channel)
                      (enchiridion.channel:channel-paused-p channel)
                      (member id (fluxer-channel-room-seen channel) :test #'string=))
            (when (and (bot-author-p data) (fluxer-channel-room-bot-p channel))
              (return-from offer-room-message nil))
            (setf (fluxer-channel-room-bot-p channel) (bot-author-p data))
            (push id (fluxer-channel-room-seen channel))
            (let ((tail (nthcdr (1- +room-seen-limit+) (fluxer-channel-room-seen channel))))
              (when tail (setf (cdr tail) nil)))
            (let ((mentioned-p (directly-mentioned-p data self))
                  (ambient-limit (getf options :room-ambient-char-limit)))
              (if mentioned-p
                  (setf (fluxer-channel-room-ambient-chars channel) 0
                        (fluxer-channel-room-flood-muted-p channel) nil)
                  (progn
                    (incf (fluxer-channel-room-ambient-chars channel) (length text))
                    (when (and (integerp ambient-limit)
                               (plusp ambient-limit)
                               (> (fluxer-channel-room-ambient-chars channel) ambient-limit))
                      (unless (fluxer-channel-room-flood-muted-p channel)
                        (setf (fluxer-channel-room-flood-muted-p channel) t)
                        (note "room ambient flood cap reached; waiting for direct mention."))
                      (return-from offer-room-message nil))))
              (let ((batch (or (fluxer-channel-room-pending channel)
                               (setf (fluxer-channel-room-pending channel)
                                     (make-room-batch :target target :first-at now)))))
                (setf (room-batch-anchor batch) id (room-batch-last-at batch) now)
                (when mentioned-p
                  (setf (room-batch-mentioned-p batch) t))
                (let ((body (subseq text 0 (min +room-text-limit+ (length text)))))
                  (push (if (or (getf options :people) (rest (getf options :allowed-users)))
                            (format nil "~A: ~A" (enchiridion.channel:speaker-label
                                                  options :fluxer (author-id data)) body)
                            body)
                        (room-batch-messages batch)))
                (let ((tail (nthcdr (1- +room-message-limit+) (room-batch-messages batch))))
                  (when tail (setf (cdr tail) nil))))
              (let ((last (fluxer-channel-room-wake-time channel)))
                (when (and (null (fluxer-channel-room-ready channel))
                           (or (null last) (>= (- now last) +room-wake-spacing+))
                           mentioned-p)
                  (setf (fluxer-channel-room-ready channel) (take-room-batch channel now))))
              (when (or (fluxer-channel-room-ready channel) (room-debounce-seconds options))
                (bordeaux-threads:condition-notify (fluxer-channel-pending-ready channel)))))))))
  nil)

(declaim (ftype (function (fluxer-channel t) null) observe-room-probe))

(defun observe-room-probe (channel data)
  "Log the first human message received from the configured probe room."
  (unless (fluxer-channel-room-probe-seen-p channel)
    (let* ((options (channel-options channel))
           (room (or (getf options :room-probe)
                     (and (functionp (fluxer-channel-room-turn channel))
                          (getf options :room-gate))))
           (guild (text-field data :guild_id))
           (target (text-field data :channel_id))
           (self (fluxer-channel-self-id channel)))
      (when (and (room-match-p room guild target)
                 (non-blank-string self) (non-blank-string (author-id data))
                 (not (bot-author-p data)) (not (own-author-p data self)))
        (setf (fluxer-channel-room-probe-seen-p channel) t)
        (note "room probe received a human message."))))
  nil)

(declaim (ftype (function (fluxer-channel t) null) offer-message))

(defun offer-message (channel data)
  "Route room events separately and enqueue only allowlisted DMs for DM processing."
  (cond
    ((guild-event-p data)
     (observe-room-probe channel data)
     (offer-room-message channel data))
    ((not (or (inkbound-p data (fluxer-channel-self-id channel))
              (and (direct-message-p data) (bot-author-p data)
                   (non-blank-string (fluxer-channel-self-id channel))
                   (not (own-author-p data (fluxer-channel-self-id channel)))
                   (bot-profile-p (channel-options channel) (author-id data)))))
     (note "dropped a message that is not an eligible direct message."))
    (t
     (handler-case
         (progn
            (check-sender (channel-allowlist channel) (author-id data))
            (let ((target (non-blank-string (text-field data :channel_id))))
              (bordeaux-threads:with-lock-held ((fluxer-channel-pending-lock channel))
                (when (and (bot-author-p data) (fluxer-channel-dm-bot-p channel))
                  (return-from offer-message nil))
                (setf (fluxer-channel-dm-bot-p channel) (bot-author-p data))
                (when target (setf (fluxer-channel-last-dm-target channel) target))))
            (enqueue-reaction channel (message-reaction-key data) :queued)
            (enqueue-inkbound channel data))
       (enchiridion.errors:unauthorized (condition)
         (note "~A" condition))
       (error (condition)
         (note "dropped a message that could not be checked: ~A" condition)))))
  nil)

(declaim (ftype (function (fluxer-channel t) null) note-session-start))

(defun note-session-start (channel frame)
  "Reset the sequence cursor if READY carries a new session_id (numbering restarts at 1);
resumed sessions keep their existing cursor."
  (let* ((data (frame-data frame))
         (session (non-blank-string (and (consp data) (getf data :session_id)))))
    (when (and session
               (non-blank-string (fluxer-channel-session-id channel))
               (not (string= session (fluxer-channel-session-id channel))))
      (note-fresh-session channel)))
  nil)

(defun note-typing (channel data)
  "Record typing only for the sender of an active or queued DM."
  (let* ((channel-id (id-field data :channel_id))
         (user-id (or (non-blank-string (id-field data :user_id))
                      (let ((user (and (consp data) (getf data :user))))
                        (and (consp user) (non-blank-string (id-field user :id))))
                      (let ((member (and (consp data) (getf data :member))))
                        (and (consp member)
                             (let ((user (getf member :user)))
                               (and (consp user) (non-blank-string (id-field user :id))))))))
         (route (and (consp data) (not (guild-event-p data))
                     (dm-route channel-id user-id))))
    (when route
      (bordeaux-threads:with-lock-held ((fluxer-channel-pending-lock channel))
        (when (and (not (fluxer-channel-stopping-p channel))
                   (not (enchiridion.channel:channel-paused-p channel))
                   (or (equal route (fluxer-channel-active-route channel))
                       (member route (fluxer-channel-pending channel)
                               :key #'inbound-route :test #'equal)))
          (clear-typing channel route)
          (when (> (length (fluxer-channel-typing channel)) +max-pending-messages+)
            (setf (fluxer-channel-typing channel) (butlast (fluxer-channel-typing channel))))
          (push (cons route (real-seconds)) (fluxer-channel-typing channel))
          (bordeaux-threads:condition-notify (fluxer-channel-pending-ready channel)))))))

(declaim (ftype (function (fluxer-channel t) null) handle-dispatch))

(defun handle-dispatch (channel frame)
  "Advance the dispatch sequence and route ready, message, and typing events.
Checks READY session change before filtering so a stale cursor cannot drop a new session's READY."
  (when (ready-p frame)
    (note-session-start channel frame))
  (multiple-value-bind (sequence fresh-p)
      (advance-sequence (fluxer-channel-sequence channel) (frame-seq frame))
    (setf (fluxer-channel-sequence channel) sequence)
    (when fresh-p
      (cond
        ((ready-p frame) (note-ready channel frame))
        ((message-create-p frame) (offer-message channel (frame-data frame)))
        ((equal "TYPING_START" (getf frame :t)) (note-typing channel (frame-data frame))))))
  nil)

(declaim (ftype (function (fluxer-channel t) boolean) current-socket-p))

(defun current-socket-p (channel socket)
  "Return T when SOCKET is CHANNEL's active socket (or none is recorded yet).
Ignores late frames from destroyed prior sockets so they cannot corrupt the live sequence cursor."
  (let ((current (fluxer-channel-socket channel)))
    (or (null current) (eq current socket))))

(declaim (ftype (function (fluxer-channel fluxer-socket t) null) handle-text))

(defun handle-text (channel socket message)
  "Parse and dispatch one inbound JSON text frame on the read thread, catching all errors."
  (handler-case
      (let ((text (message-text message)))
        (when (and text (current-socket-p channel socket))
          (let ((frame (parse-frame text)))
            (cond
              ((null frame)
               (note "dropped a frame that is not a JSON object: ~A"
                     (short-text text 120)))
              ((eql +op-hello+ (frame-op frame)) (note-hello socket frame))
              ((eql +op-heartbeat+ (frame-op frame)) (send-heartbeat channel socket))
              ((eql +op-heartbeat-ack+ (frame-op frame)) (note-ack socket))
              ((eql +op-invalid-session+ (frame-op frame))
               (note-invalid-session channel socket))
              ((eql +op-reconnect+ (frame-op frame)) (note-reconnect-requested socket))
              ((eql +op-dispatch+ (frame-op frame)) (handle-dispatch channel frame))
              (t nil)))))
    (error (condition)
      (note "a frame could not be handled: ~A" condition)))
  nil)

;;;; One connection.

(declaim (ftype (function (fluxer-channel) boolean) resume-open-p))

(defun resume-open-p (channel)
  "Return T when CHANNEL has a session ID within +RESUME-WINDOW-SECONDS+ of disconnect."
  (and (non-blank-string (fluxer-channel-session-id channel))
       (resume-window-open-p (fluxer-channel-session-ended channel)
                             (get-universal-time))))

(declaim (ftype (function (fluxer-channel string) (or null fluxer-socket))
                open-socket))

(defun open-socket (channel url)
  "Create fluxer-socket, attach handlers before START-CONNECTION, and return it (or NIL on error)."
  (handler-case
      (let ((socket (make-instance 'fluxer-socket :url url)))
        (websocket-driver:on :message socket
                             (lambda (message)
                               (handle-text channel socket message)))
        (websocket-driver:on :close socket
                             (lambda (&key code reason)
                               (note-socket-closed socket code)
                               (when reason
                                 (note "the gateway closed: ~A" reason))))
        (websocket-driver:on :error socket
                             (lambda (condition)
                               (note "the socket errored: ~A" condition)))
        (websocket-driver:start-connection socket)
        socket)
    (error (condition)
      (note "could not connect to ~A: ~A" url condition)
      nil)))

(declaim (ftype (function (fluxer-channel fluxer-socket) null) run-heartbeats))

(defun run-heartbeats (channel socket)
  "Send heartbeats on SOCKET until closed or stopped, slicing waits at 1s for responsiveness
and custom-status expiry. Closes SOCKET if an ACK is overdue past +HEARTBEAT-ACK-TIMEOUT-SECONDS+
to detect half-open transports."
  (let* ((beat 0)
         (interval (or (fluxer-socket-heartbeat-interval socket)
                       +default-heartbeat-interval+))
         (sent nil)
         (due (+ (real-seconds) (heartbeat-delay 0 interval))))
    (loop
      (when (or (fluxer-channel-stopping-p channel)
                (fluxer-socket-closed-p socket))
        (return))
      (when (fluxer-channel-status-text channel)
        (expire-custom-status channel))
      (when (heartbeat-ack-overdue-p sent (fluxer-socket-last-ack socket)
                                    (get-universal-time))
        (note "no heartbeat acknowledged for ~D seconds, so this socket is gone."
              +heartbeat-ack-timeout-seconds+)
        (close-socket socket)
        (return))
      (let ((now (real-seconds)))
        (if (< now due)
            (wait-for-close socket (min 1.0 (- due now)))
            (progn
              (send-heartbeat channel socket)
              (setf sent (get-universal-time))
              (setf interval (or (fluxer-socket-heartbeat-interval socket)
                                 interval))
              (incf beat)
              (setf due (+ (real-seconds) (heartbeat-delay beat interval))))))))
  nil)

(declaim (ftype (function (fluxer-channel fluxer-socket) null) run-session))

(defun run-session (channel socket)
  "Send Resume (if within window) or Identify, then run the heartbeat loop."
  (if (resume-open-p channel)
      (send-resume channel socket)
      (send-identify channel socket))
  (run-heartbeats channel socket)
  nil)

(declaim (ftype (function (fluxer-socket) null) note-pre-hello-close))

(defun note-pre-hello-close (socket)
  "Log a gateway close that occurred before Hello."
  (note "the gateway closed before Hello: ~A."
        (close-code-note (fluxer-socket-close-code socket)))
  nil)

(declaim (ftype (function (fluxer-channel) t) connect-once))

(defun connect-once (channel)
  "Run one gateway connection attempt; return close code, :CLOSED, or NIL on discovery/connect failure."
  (let ((socket nil))
    (unwind-protect
         (progn
           (let ((url (discover-gateway (fluxer-channel-token channel))))
             (when url
               (setf socket (open-socket channel url))))
           (when socket
             (setf (fluxer-channel-socket channel) socket)
             (cond
               ((fluxer-socket-closed-p socket) (note-pre-hello-close socket))
               ((not (wait-for-hello socket +identify-wait-seconds+))
                (note "the gateway sent no Hello within ~D seconds."
                      +identify-wait-seconds+))
               ((fluxer-socket-closed-p socket) (note-pre-hello-close socket))
               (t (run-session channel socket)))
             (or (fluxer-socket-close-code socket) :closed)))
      (close-socket socket)
      (when socket
        (setf (fluxer-channel-session-ended channel) (get-universal-time))
        (setf (fluxer-channel-socket channel) nil)))))

(declaim (ftype (function (t) boolean) fatal-close-p))

(defun fatal-close-p (code)
  "Return T when CODE says reconnecting cannot work."
  (and (integerp code)
       (not (null (member code +fatal-close-codes+)))))

(declaim (ftype (function (fluxer-channel integer) null) sleep-backoff))

(defun sleep-backoff (channel attempt)
  "Sleep NEXT-BACKOFF seconds in stop-aware slices."
  (let ((deadline (+ (real-seconds) (next-backoff attempt))))
    (loop while (and (not (fluxer-channel-stopping-p channel))
                     (< (real-seconds) deadline))
          do (sleep (min 0.5 (max 0.05 (- deadline (real-seconds)))))))
  nil)

;;;; The protocol.

(declaim (ftype (function (fluxer-channel) null) shutdown))

(defun shutdown (channel)
  "Idempotently close the socket, stop the turn worker, stop typing, and drain the reaction worker.
Stops the turn worker before the reaction worker so failure markers can still be sent."
  (close-socket (fluxer-channel-socket channel))
  (stop-worker channel)
  (stop-typing-worker channel)
  (stop-reaction-worker channel)
  nil)

(defmethod enchiridion.channel:channel-start ((channel fluxer-channel) &key config)
  "Start CHANNEL and block until stopped or reconnect budget (+MAX-RECONNECT-ATTEMPTS+) is exhausted.
Logs and marks :FAILED without signalling if token or turn function is missing.
Fatal close codes stop retrying immediately."
  (when config
    (setf (fluxer-channel-config channel) config))
  (let ((token (resolve-token :name (channel-token-env channel))))
    (unless token
      (note "no bot token: set ~A, or :token-env in the :fluxer section."
            (channel-token-env channel))
      (setf (enchiridion.channel:channel-live-p channel) nil
            (enchiridion.channel:channel-state channel) :failed)
      (return-from enchiridion.channel:channel-start channel))
    (setf (fluxer-channel-token channel) token))
  (unless (functionp (fluxer-channel-turn channel))
    (note "no turn function is injected, so there is nothing to answer with.")
    (setf (enchiridion.channel:channel-live-p channel) nil
          (enchiridion.channel:channel-state channel) :failed)
    (return-from enchiridion.channel:channel-start channel))
  (setf (fluxer-channel-stopping-p channel) nil
        (fluxer-channel-attempt channel) 0
        (fluxer-channel-dropped channel) 0
        (fluxer-channel-pending channel) nil
        (fluxer-channel-room-pending channel) nil
        (fluxer-channel-room-ready channel) nil
        (fluxer-channel-room-probe-seen-p channel) nil
        (fluxer-channel-active-reactions channel) nil
        (fluxer-channel-active-route channel) nil
        (fluxer-channel-typing channel) nil
        ;; Clear any stale socket so CURRENT-SOCKET-P does not misclassify frames.
        (fluxer-channel-socket channel) nil
        (enchiridion.channel:channel-live-p channel) t
        (enchiridion.channel:channel-state channel) :live)
  (enchiridion.channel:clear-turn-work (fluxer-channel-reuse channel))
  ;; Start reaction and typing workers before turn worker so queued messages have consumers.
  (start-reaction-worker channel)
  (start-typing-worker channel)
  (setf (fluxer-channel-worker channel)
        (bordeaux-threads:make-thread
         (lambda () (run-worker channel))
         :name "enchiridion fluxer worker"))
  (let ((outcome
          (unwind-protect
               (loop
                 (when (fluxer-channel-stopping-p channel)
                   (return :stopped))
                 (let* ((started (get-universal-time))
                        (code (handler-case (connect-once channel)
                                (error (condition)
                                  (note "the connection failed: ~A" condition)
                                  nil))))
                   (when (fluxer-channel-stopping-p channel)
                     (return :stopped))
                   (cond
                     ((null code)
                      (note "could not open a gateway connection."))
                     ((fatal-close-p code)
                      (note "the gateway refused the session: ~A. Not retrying."
                            (close-code-note code))
                      (return :failed))
                     (t
                      (note "the gateway connection ended: ~A."
                            (close-code-note code))))
                   (setf (fluxer-channel-attempt channel)
                         (next-attempt (fluxer-channel-attempt channel)
                                       (- (get-universal-time) started))))
                 (when (> (fluxer-channel-attempt channel)
                          +max-reconnect-attempts+)
                   (note "gave up after ~D reconnects."
                         +max-reconnect-attempts+)
                   (return :failed))
                 (sleep-backoff channel (fluxer-channel-attempt channel)))
            (shutdown channel))))
    (setf (enchiridion.channel:channel-live-p channel) nil
          (enchiridion.channel:channel-state channel)
          (if (eq outcome :stopped) :stopped :failed)))
  channel)

(defmethod enchiridion.channel:channel-stop ((channel fluxer-channel))
  "Idempotently stop CHANNEL and set its state to :STOPPED."
  (shutdown channel)
  (setf (enchiridion.channel:channel-live-p channel) nil
        (enchiridion.channel:channel-state channel) :stopped)
  channel)

(defmethod enchiridion.channel:channel-send ((channel fluxer-channel) target text
                                             &key reply-to)
  "Send TEXT to DM channel TARGET and return the accepted message IDs."
  (unless (fluxer-channel-token channel)
    (error 'enchiridion.errors:configuration-error
           :key "fluxer"
           :detail "the channel is not started, so there is no token to send with."))
  (send-reply channel target text :reply-to reply-to))

(defmethod enchiridion.channel:channel-status ((channel fluxer-channel))
  "Return CHANNEL's state."
  (enchiridion.channel:channel-state channel))

;;;; The entry points.

(declaim (ftype (function (t) boolean) fluxer-running-p))

(defun fluxer-running-p (channel)
  "Return T while CHANNEL is live."
  (and (typep channel 'fluxer-channel)
       (eq :live (enchiridion.channel:channel-status channel))))

(declaim (ftype (function (fluxer-channel) (or null string)) fluxer-last-dm-target))

(defun fluxer-last-dm-target (channel)
  "Return the channel ID of the most recent allowlisted inbound DM, or NIL."
  (bordeaux-threads:with-lock-held ((fluxer-channel-pending-lock channel))
    (fluxer-channel-last-dm-target channel)))

(declaim (ftype (function (&key (:turn t) (:config t))
                           (values fluxer-channel &rest t))
                start-fluxer))

(defun start-fluxer (&key turn config)
  "Create, start, and block on a Fluxer channel; return it when stopped."
  (let ((channel (make-fluxer-channel :turn turn :config config)))
    (enchiridion.channel:channel-start channel)
    channel))

(declaim (ftype (function (t) t) stop-fluxer))

(defun stop-fluxer (channel)
  "Stop CHANNEL and return it."
  (enchiridion.channel:channel-stop channel))
