;;;; paperclips.lsp --- Agent vent ledger for reporting harness friction and bugs.

(in-package #:enchiridion.tools.builtin)

(defvar *paperclip-directory* nil
  "Directory holding paperclips.jsonl, bound per turn or CLI command.")

(defparameter +paperclip-topics+
  '("harness" "tools" "memory" "channels" "workflow" "bug" "other")
  "Valid topic labels for paperclip entries.")

(defparameter +paperclip-statuses+
  '("open" "acknowledged" "resolved" "dismissed")
  "Valid lifecycle statuses for paperclip entries.")

(defvar *paperclip-lock* (bordeaux-threads:make-lock "enchiridion paperclips")
  "Serializes reads and atomic rewrites of paperclips.jsonl.")

(declaim (ftype (function () pathname) paperclip-file))

(defun paperclip-file ()
  "Return the pathname of the active paperclips.jsonl ledger."
  (let ((dir (or *paperclip-directory*
                 (and enchiridion.memory.store:*store-path*
                      (uiop:pathname-directory-pathname
                       (pathname enchiridion.memory.store:*store-path*)))
                 (uiop:getcwd))))
    (merge-pathnames #p"paperclips.jsonl"
                     (uiop:ensure-directory-pathname dir))))

(declaim (ftype (function (&optional integer) string) paperclip-iso-time))

(defun paperclip-iso-time (&optional (universal (get-universal-time)))
  "Format UNIVERSAL as an ISO-8601 UTC timestamp."
  (multiple-value-bind (sec min hour day month year)
      (decode-universal-time universal 0)
    (format nil "~4,'0D-~2,'0D-~2,'0DT~2,'0D:~2,'0D:~2,'0DZ"
            year month day hour min sec)))

(declaim (ftype (function (t) string) clean-paperclip-text))

(defun clean-paperclip-text (text)
  "Trim and secret-scrub TEXT for paperclip storage."
  (if (stringp text)
      (enchiridion.llm.secrets:scrub
       (string-trim '(#\Space #\Tab #\Newline #\Return) text))
      ""))

(declaim (ftype (function (t) (or null string)) normalize-paperclip-topic))

(defun normalize-paperclip-topic (topic)
  "Normalize TOPIC to a valid lowercase topic string, or NIL."
  (when (stringp topic)
    (let ((lower (string-downcase (string-trim '(#\Space #\Tab) topic))))
      (find lower +paperclip-topics+ :test #'string=))))

(declaim (ftype (function (t) (or null string)) normalize-paperclip-status))

(defun normalize-paperclip-status (status)
  "Normalize STATUS to a valid lowercase status string (or all), or NIL."
  (when (stringp status)
    (let ((lower (string-downcase (string-trim '(#\Space #\Tab) status))))
      (cond
        ((string= lower "all") "all")
        (t (find lower +paperclip-statuses+ :test #'string=))))))

(declaim (ftype (function (hash-table) list) hash-to-paperclip))

(defun hash-to-paperclip (ht)
  "Convert a decoded JSON object HT to a paperclip plist."
  (list :id (gethash "id" ht)
        :status (or (gethash "status" ht) "open")
        :topic (or (gethash "topic" ht) "other")
        :title (or (gethash "title" ht) "")
        :message (or (gethash "message" ht) "")
        :suggestion (or (gethash "suggestion" ht) "")
        :created-at (or (gethash "created_at" ht) "")
        :updated-at (or (gethash "updated_at" ht) "")
        :reply (or (gethash "reply" ht) "")
        :resolution (or (gethash "resolution" ht) "")))

(declaim (ftype (function (list) hash-table) paperclip-to-hash))

(defun paperclip-to-hash (entry)
  "Convert a paperclip plist ENTRY to a JSON-serializable hash table."
  (let ((ht (make-hash-table :test #'equal)))
    (setf (gethash "id" ht) (getf entry :id)
          (gethash "status" ht) (getf entry :status)
          (gethash "topic" ht) (getf entry :topic)
          (gethash "title" ht) (getf entry :title)
          (gethash "message" ht) (getf entry :message)
          (gethash "suggestion" ht) (or (getf entry :suggestion) "")
          (gethash "created_at" ht) (getf entry :created-at)
          (gethash "updated_at" ht) (getf entry :updated-at)
          (gethash "reply" ht) (or (getf entry :reply) "")
          (gethash "resolution" ht) (or (getf entry :resolution) ""))
    ht))

(declaim (ftype (function (&optional pathname) list) read-paperclips-unlocked))

(defun read-paperclips-unlocked (&optional (path (paperclip-file)))
  "Read all paperclip plists from PATH. Caller holds *PAPERCLIP-LOCK*."
  (if (probe-file path)
      (with-open-file (stream path :direction :input :external-format :utf-8)
        (loop for line = (read-line stream nil nil)
              while line
              for trimmed = (string-trim '(#\Space #\Tab #\Return) line)
              when (plusp (length trimmed))
                collect (handler-case
                            (let ((obj (com.inuoe.jzon:parse trimmed)))
                              (when (hash-table-p obj)
                                (hash-to-paperclip obj)))
                          (error () nil))
                into items
              finally (return (remove nil items))))
      '()))

(sb-alien:define-alien-routine ("flock" paperclip-flock) sb-alien:int
  (fd sb-alien:int) (operation sb-alien:int))

(defun call-with-paperclip-writer (path writer)
  (bordeaux-threads:with-lock-held (*paperclip-lock*)
    (ensure-directories-exist path)
    (let* ((lock (merge-pathnames "paperclips.lock" path))
           (fd (sb-posix:open (uiop:native-namestring lock)
                              (logior sb-posix:o-creat sb-posix:o-rdwr sb-posix:o-nofollow)
                              #o600)))
      (unwind-protect
           (progn
             (preserve-owner-if-root fd lock)
             (loop until (zerop (paperclip-flock fd 2))
                   unless (= (sb-alien:get-errno) sb-posix:eintr)
                     do (error "Could not lock ~A (errno ~D)." lock (sb-alien:get-errno)))
             (funcall writer))
        (sb-posix:close fd)))))

(declaim (ftype (function (list &optional pathname) pathname) write-paperclips-unlocked))

(defun write-paperclips-unlocked (entries &optional (path (paperclip-file)))
  "Atomically write ENTRIES to PATH. Caller holds the writer lock."
  (atomic-write-utf8
   path (lambda (stream)
          (dolist (entry entries)
            (write-string (com.inuoe.jzon:stringify (paperclip-to-hash entry)) stream)
            (terpri stream)))
   :mode #o644))

(declaim (ftype (function (&key (:status t) (:path t)) list) list-paperclips))

(defun list-paperclips (&key (status "open") path)
  "Return paperclip plists filtered by STATUS (open, all, etc.)."
  (let ((target (or path (paperclip-file)))
        (filter (or (normalize-paperclip-status status) "open")))
    (bordeaux-threads:with-lock-held (*paperclip-lock*)
      (let ((all (read-paperclips-unlocked target)))
        (if (string= filter "all")
            all
            (remove-if-not (lambda (entry)
                             (string= filter (getf entry :status)))
                           all))))))

(declaim (ftype (function (integer &key (:path t)) (or null list)) find-paperclip))

(defun find-paperclip (id &key path)
  "Return the paperclip plist with numeric ID, or NIL."
  (let ((target (or path (paperclip-file))))
    (bordeaux-threads:with-lock-held (*paperclip-lock*)
      (find id (read-paperclips-unlocked target)
            :key (lambda (e) (getf e :id))
            :test #'eql))))

(declaim (ftype (function (string string string &key (:suggestion string) (:path t)) list)
                create-paperclip))

(defun create-paperclip (topic title message &key (suggestion "") path)
  "Create and persist a new open paperclip, returning its plist."
  (let ((norm-topic (or (normalize-paperclip-topic topic) "other"))
        (clean-title (clean-paperclip-text title))
        (clean-msg (clean-paperclip-text message))
        (clean-sug (clean-paperclip-text suggestion))
        (target (or path (paperclip-file)))
        (now (paperclip-iso-time)))
    (when (zerop (length clean-title))
      (error 'enchiridion.errors:schema-error
             :detail "Paperclip title must be a non-empty string."))
    (when (zerop (length clean-msg))
      (error 'enchiridion.errors:schema-error
             :detail "Paperclip message must be a non-empty string."))
    (call-with-paperclip-writer
     target
     (lambda ()
        (let* ((existing (read-paperclips-unlocked target))
               (next-id (1+ (loop for e in existing
                                  maximize (or (getf e :id) 0))))
               (entry (list :id next-id
                            :status "open"
                            :topic norm-topic
                            :title clean-title
                            :message clean-msg
                            :suggestion clean-sug
                            :created-at now
                            :updated-at now
                            :reply ""
                            :resolution "")))
          (write-paperclips-unlocked (append existing (list entry)) target)
          entry)))))

(declaim (ftype (function (integer function &key (:path t)) (or null list))
                update-paperclip))

(defun update-paperclip (id mutator &key path)
  "Update paperclip ID using MUTATOR (entry -> new-entry), returning updated entry or NIL."
  (let ((target (or path (paperclip-file)))
        (updated nil))
    (call-with-paperclip-writer
     target
     (lambda ()
        (let* ((existing (read-paperclips-unlocked target))
               (next (mapcar (lambda (entry)
                               (if (eql (getf entry :id) id)
                                   (let ((changed (funcall mutator (copy-list entry))))
                                     (setf (getf changed :updated-at) (paperclip-iso-time)
                                           updated changed)
                                     changed)
                                   entry))
                             existing)))
          (when updated
            (write-paperclips-unlocked next target)))))
    updated))

(declaim (ftype (function (integer string &key (:path t)) (or null list)) reply-paperclip))

(defun reply-paperclip (id text &key path)
  "Record an operator reply on paperclip ID and mark it acknowledged if still open."
  (let ((clean (clean-paperclip-text text)))
    (update-paperclip
     id
     (lambda (entry)
       (setf (getf entry :reply) clean)
       (when (string= (getf entry :status) "open")
         (setf (getf entry :status) "acknowledged"))
       entry)
     :path path)))

(declaim (ftype (function (integer &key (:note string) (:path t)) (or null list))
                resolve-paperclip))

(defun resolve-paperclip (id &key (note "") path)
  "Mark paperclip ID as resolved with an optional NOTE."
  (let ((clean (clean-paperclip-text note)))
    (update-paperclip
     id
     (lambda (entry)
       (setf (getf entry :status) "resolved"
             (getf entry :resolution) clean)
       entry)
     :path path)))

(declaim (ftype (function (integer &key (:note string) (:path t)) (or null list))
                dismiss-paperclip))

(defun dismiss-paperclip (id &key (note "") path)
  "Mark paperclip ID as dismissed with an optional NOTE."
  (let ((clean (clean-paperclip-text note)))
    (update-paperclip
     id
     (lambda (entry)
       (setf (getf entry :status) "dismissed"
             (getf entry :resolution) clean)
       entry)
     :path path)))

(declaim (ftype (function (list) string) format-paperclip-line))

(defun format-paperclip-line (entry)
  "Format one paperclip ENTRY as a compact single-line summary."
  (format nil "#~D [~A/~A] ~A~@[ (reply: ~A)~]~@[ (resolved: ~A)~]"
          (getf entry :id)
          (getf entry :status)
          (getf entry :topic)
          (getf entry :title)
          (let ((r (getf entry :reply)))
            (and (stringp r) (plusp (length r)) r))
          (let ((res (getf entry :resolution)))
            (and (stringp res) (plusp (length res)) res))))

(declaim (ftype (function (list) string) format-paperclip-detail))

(defun format-paperclip-detail (entry)
  "Format one paperclip ENTRY with all fields for inspection."
  (with-output-to-string (out)
    (format out "Paperclip #~D [~A] (~A)~%"
            (getf entry :id) (getf entry :status) (getf entry :topic))
    (format out "Title: ~A~%" (getf entry :title))
    (format out "Created: ~A  Updated: ~A~%"
            (getf entry :created-at) (getf entry :updated-at))
    (format out "~%~A~%" (getf entry :message))
    (let ((sug (getf entry :suggestion)))
      (when (and (stringp sug) (plusp (length sug)))
        (format out "~%Suggestion: ~A~%" sug)))
    (let ((rep (getf entry :reply)))
      (when (and (stringp rep) (plusp (length rep)))
        (format out "~%Operator reply: ~A~%" rep)))
    (let ((res (getf entry :resolution)))
      (when (and (stringp res) (plusp (length res)))
        (format out "~%Resolution: ~A~%" res)))))

(declaim (ftype (function (t) string) paperclip-run))

(defun paperclip-run (args)
  "Dispatch the paperclip tool (vent, list, resolve)."
  (let* ((action (argument args "action"))
         (norm (and (stringp action)
                    (string-downcase (string-trim '(#\Space #\Tab) action)))))
    (cond
      ((or (string= norm "vent") (string= norm "create"))
       (let ((topic (or (argument args "topic") "harness"))
             (title (argument args "title"))
             (message (argument args "message"))
             (suggestion (or (argument args "suggestion") "")))
         (unless (stringp title)
           (error 'enchiridion.errors:schema-error
                  :detail "vent requires a short title string."))
         (unless (stringp message)
           (error 'enchiridion.errors:schema-error
                  :detail "vent requires a message string describing what happened."))
         (let ((entry (create-paperclip topic title message :suggestion suggestion)))
           (format nil "Filed paperclip #~D [~A]: ~A"
                   (getf entry :id) (getf entry :topic) (getf entry :title)))))
      ((string= norm "list")
       (let* ((status (or (argument args "status") "open"))
              (entries (list-paperclips :status status)))
         (if (null entries)
             (format nil "No paperclips (status=~A)." status)
             (format nil "~{~A~^~%~}" (mapcar #'format-paperclip-line entries)))))
      ((string= norm "resolve")
       (let ((id (argument args "id"))
             (note (or (argument args "note") "")))
         (unless (integerp id)
           (error 'enchiridion.errors:schema-error
                  :detail "resolve requires an integer paperclip id."))
         (let ((updated (resolve-paperclip id :note note)))
           (if updated
               (format nil "Resolved paperclip #~D: ~A" id (getf updated :title))
               (format nil "Paperclip #~D not found." id)))))
      (t
       (error 'enchiridion.errors:schema-error
              :detail "action must be vent, list, or resolve.")))))

(defparameter +paperclip-tools+
  (list
   (enchiridion.tools:make-tool
    :name "paperclip"
    :description "File or review harness feedback ('paperclips') for the operator. Use action='vent' whenever the harness, a tool, memory, a channel, or a workflow breaks, gets in your way, or wastes your effort — be direct and specific about what happened, what it cost you, and what would fix it. Check action='list' first to avoid filing duplicates. Use action='resolve' only when you verify an open paperclip is actually fixed."
    :schema '(:object
              :properties ((:action :string)
                           (:topic :string)
                           (:title :string)
                           (:message :string)
                           (:suggestion :string)
                           (:status :string)
                           (:id :integer)
                           (:note :string))
              :required (:action))
    :handler #'paperclip-run)))

(defun register-paperclip-tools ()
  "Register the paperclip tool. Idempotent."
  (dolist (tool +paperclip-tools+)
    (enchiridion.tools:register-tool tool))
  (length +paperclip-tools+))
