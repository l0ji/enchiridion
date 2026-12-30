;;;; backup.lsp --- SHA-256 verified offline backup, preview, apply, and rollback.

(in-package #:enchiridion.memory)

(defparameter +backup-manifest-version+ 1
  "Schema version written into backup manifest.json files.")

(defparameter +restore-preimage-dir+ ".restore-preimage"
  "Subdirectory inside an agent directory holding the pre-restore snapshot.")

(defparameter *sqlite3-program* "sqlite3"
  "Executable invoked for online SQLite VACUUM INTO snapshots.")

(defun strip-trailing-slash (path)
  "Return PATH without a trailing directory slash so lstat inspects the entry itself."
  (let ((text (namestring (pathname path))))
    (if (and (> (length text) 1)
             (char= #\/ (char text (1- (length text)))))
        (pathname (subseq text 0 (1- (length text))))
        (pathname text))))

(defun check-real-directory (path label)
  "Signal a CONFIGURATION-ERROR unless PATH is an existing non-symlink directory."
  (let* ((entry (strip-trailing-slash path))
         (kind (enchiridion.compat:file-kind entry)))
    (unless (eq kind :directory)
      (error 'enchiridion.errors:configuration-error
             :key :backup
             :detail (format nil "~A must be a real directory (found ~(~A~)): ~A"
                             label (or kind :missing) path)))
    entry))

(defun check-online-privilege-boundary (dir label)
  "Refuse live online backup when running as root (uid 0)."
  (when (eql (enchiridion.compat:process-uid) 0)
    (error 'enchiridion.errors:configuration-error
           :key :backup
           :detail (format nil "Refusing live backup as root over ~A (~A); stop the service and run enchiridion backup offline."
                           label dir))))

(declaim (ftype (function (pathname) string) file-sha256-hex))

(defun file-sha256-hex (path)
  "Return the lowercase hex SHA-256 digest of file PATH."
  (ironclad:byte-array-to-hex-string
   (ironclad:digest-file :sha256 path)))

(declaim (ftype (function (pathname pathname) pathname) copy-file-bytes))

(defun copy-file-bytes (source destination)
  "Atomically copy raw bytes from SOURCE to DESTINATION via a temporary sibling."
  (ensure-directories-exist destination)
  (let ((tmp (make-pathname :name (format nil ".~A.~D.tmp"
                                          (or (pathname-name destination) "file")
                                          (get-internal-real-time))
                            :type nil
                            :defaults destination))
        (buffer (make-array 65536 :element-type '(unsigned-byte 8))))
    (with-open-file (in source :direction :input :element-type '(unsigned-byte 8))
      (with-open-file (out tmp :direction :output
                               :if-exists :supersede
                               :if-does-not-exist :create
                               :element-type '(unsigned-byte 8))
        (loop for count = (read-sequence buffer in)
              while (plusp count)
              do (write-sequence buffer out :end count))))
    (rename-file tmp destination)
    destination))

(declaim (ftype (function (pathname pathname &key (:allow-offline-copy-p boolean)) pathname)
                snapshot-sqlite-file))

(defun snapshot-sqlite-file (source destination &key (allow-offline-copy-p t))
  "Snapshot SQLite database SOURCE to DESTINATION via sqlite3 VACUUM INTO.
When ALLOW-OFFLINE-COPY-P is NIL, fail closed instead of raw-copying a live database."
  (unless (eq (enchiridion.compat:file-kind source) :file)
    (error 'enchiridion.errors:configuration-error
           :key :backup
           :detail (format nil "Refusing to snapshot non-regular SQLite source: ~A" source)))
  (when (enchiridion.compat:file-kind destination)
    (error 'enchiridion.errors:configuration-error
           :key :backup
           :detail (format nil "SQLite backup destination already exists: ~A" destination)))
  (let* ((src-str (namestring source))
         (dst-str (namestring destination))
         (escaped (with-output-to-string (out)
                    (loop for ch across dst-str
                          do (if (char= ch #\')
                                 (write-string "''" out)
                                 (write-char ch out)))))
         (used-vacuum nil)
         (failure nil))
    (handler-case
        (multiple-value-bind (out err code)
            (uiop:run-program
             (list *sqlite3-program* src-str (format nil "VACUUM INTO '~A';" escaped))
             :output :string :error-output :string :ignore-error-status t)
          (declare (ignore out))
          (if (and (eql code 0) (eq (enchiridion.compat:file-kind destination) :file))
              (setf used-vacuum t)
              (setf failure (or (and (stringp err) (plusp (length err)) err)
                                (format nil "sqlite3 exited with status ~A" code)))))
      (error (c)
        (setf failure (princ-to-string c))))
    (unless used-vacuum
      (unless allow-offline-copy-p
        (when (eq (enchiridion.compat:file-kind destination) :file)
          (ignore-errors (delete-file destination)))
        (error 'enchiridion.errors:configuration-error
               :key :backup
               :detail (format nil "Online SQLite snapshot failed (~A); refusing raw file copy of live database."
                               (or failure "unknown error"))))
      (enchiridion.compat:copy-regular-file-nofollow source destination :mode #o600))
    destination))

(declaim (ftype (function (pathname) list) backup-source-files))

(defun backup-source-files (agent-dir)
  "Return sorted relative filename strings in AGENT-DIR included in a backup."
  (let* ((dir (uiop:ensure-directory-pathname agent-dir))
         (names '()))
    (dolist (path (uiop:directory-files dir))
      (let* ((fname (file-namestring path))
             (ext (pathname-type path)))
        (when (and fname
                   (not (uiop:string-prefix-p "." fname))
                   (or (string-equal (or ext "") "md")
                       (member fname '("memory.db" "state.json" "paperclips.jsonl")
                               :test #'string=)))
          (push fname names))))
    (sort names #'string<)))

(declaim (ftype (function (pathname) (values boolean list)) verify-backup))

(defun verify-backup (backup-dir)
  "Verify manifest.json and every SHA-256 digest in BACKUP-DIR.
Return (VALUES OK-P PROBLEMS)."
  (let* ((dir (uiop:ensure-directory-pathname backup-dir))
         (manifest-path (merge-pathnames #p"manifest.json" dir))
         (problems '()))
    (unless (probe-file manifest-path)
      (return-from verify-backup (values nil (list "missing manifest.json"))))
    (let ((manifest (handler-case
                        (com.inuoe.jzon:parse (uiop:read-file-string manifest-path))
                      (error (c)
                        (return-from verify-backup
                          (values nil (list (format nil "unreadable manifest.json: ~A" c))))))))
      (unless (and (hash-table-p manifest)
                   (hash-table-p (gethash "files" manifest)))
        (return-from verify-backup (values nil (list "malformed manifest.json"))))
      (maphash (lambda (fname expected)
                 (let ((path (merge-pathnames (pathname fname) dir)))
                   (cond
                     ((not (probe-file path))
                      (push (format nil "missing file: ~A" fname) problems))
                     ((not (string= expected (file-sha256-hex path)))
                      (push (format nil "checksum mismatch: ~A" fname) problems)))))
               (gethash "files" manifest)))
    (values (null problems) (nreverse problems))))

(declaim (ftype (function (pathname pathname &key (:online-p boolean) (:db-path t)) list)
                create-backup))

(defun same-pathname-p (left right)
  "Return T when LEFT and RIGHT resolve to the same existing file or equal namestring."
  (let ((a (or (ignore-errors (truename left)) (pathname left)))
        (b (or (ignore-errors (truename right)) (pathname right))))
    (equal (namestring a) (namestring b))))

(defun create-backup (agent-dir dest-dir &key (online-p nil) (db-path nil))
  "Create a SHA-256 verified backup of AGENT-DIR into empty/new DEST-DIR.
When ONLINE-P is true, require online SQLite snapshots, enforce regular no-follow
file boundaries, refuse root-over-agent privilege crossings, and verify DB-PATH.
Return a summary plist (:DIRECTORY :FILES :MANIFEST)."
  (let* ((src (uiop:ensure-directory-pathname agent-dir))
         (dst (uiop:ensure-directory-pathname dest-dir))
         (dst-entry (strip-trailing-slash dst))
         (dst-parent (uiop:pathname-directory-pathname dst-entry))
         (dst-kind (enchiridion.compat:file-kind dst-entry)))
    (check-real-directory src "Backup source directory")
    (when online-p
      (check-online-privilege-boundary src "agent directory"))
    (when (eq dst-kind :symlink)
      (error 'enchiridion.errors:configuration-error
             :key :backup
             :detail (format nil "Backup destination must not be a symlink: ~A" dst)))
    (when (and dst-kind (not (eq dst-kind :directory)))
      (error 'enchiridion.errors:configuration-error
             :key :backup
             :detail (format nil "Backup destination already exists and is not a directory: ~A" dst)))
    (when (and online-p dst-kind)
      (error 'enchiridion.errors:configuration-error
             :key :backup
             :detail (format nil "Live backup destination already exists: ~A" dst)))
    (when (and (eq dst-kind :directory)
               (or (uiop:directory-files dst) (uiop:subdirectories dst)))
      (error 'enchiridion.errors:configuration-error
             :key :backup
             :detail (format nil "Backup destination ~A already exists and is not empty." dst)))
    (when db-path
      (let ((default-db (merge-pathnames #p"memory.db" src)))
        (unless (same-pathname-p db-path default-db)
          (error 'enchiridion.errors:configuration-error
                 :key :backup
                 :detail (format nil "Active memory database (~A) is not ~A; custom :memory :db layouts are unsupported for backup."
                                 db-path default-db)))))
    (if dst-kind
        (check-real-directory dst "Backup destination")
        (progn
          (when (enchiridion.compat:file-kind (strip-trailing-slash dst-parent))
            (check-real-directory dst-parent "Backup parent directory")
            (when online-p
              (check-online-privilege-boundary dst-parent "backups directory")))
          (ensure-directories-exist dst-parent)
          (check-real-directory dst-parent "Backup parent directory")
          (when online-p
            (check-online-privilege-boundary dst-parent "backups directory"))
          (enchiridion.compat:make-directory dst-entry :mode #o700)))
    (let ((files (backup-source-files src))
          (digests (make-hash-table :test #'equal))
          (manifest (make-hash-table :test #'equal)))
      (when (and db-path (not (member "memory.db" files :test #'string=)))
        (error 'enchiridion.errors:configuration-error
               :key :backup
               :detail (format nil "Active memory database ~A was not found in ~A." db-path src)))
      (dolist (fname files)
        (let ((s-path (merge-pathnames (pathname fname) src))
              (d-path (merge-pathnames (pathname fname) dst)))
          (unless (eq (enchiridion.compat:file-kind s-path) :file)
            (error 'enchiridion.errors:configuration-error
                   :key :backup
                   :detail (format nil "Refusing to back up non-regular entry: ~A" fname)))
          (if (string= fname "memory.db")
              (snapshot-sqlite-file s-path d-path :allow-offline-copy-p (not online-p))
              (enchiridion.compat:copy-regular-file-nofollow s-path d-path :mode #o600))
          (setf (gethash fname digests) (file-sha256-hex d-path))))
      (setf (gethash "version" manifest) +backup-manifest-version+
            (gethash "created_ts" manifest) (get-universal-time)
            (gethash "files" manifest) digests)
      (let ((manifest-path (merge-pathnames #p"manifest.json" dst)))
        (enchiridion.compat:write-file-exclusive-nofollow
         manifest-path
         (format nil "~A~%" (com.inuoe.jzon:stringify manifest :pretty t))
         :mode #o600)
        (multiple-value-bind (ok-p problems) (verify-backup dst)
          (unless ok-p
            (error 'enchiridion.errors:configuration-error
                   :key :backup
                   :detail (format nil "Backup self-verification failed: ~{~A~^; ~}" problems))))
        (list :directory dst :files files :manifest manifest-path)))))

(declaim (ftype (function (pathname) pathname) restore-run-directory))

(defun restore-run-directory (agent-dir)
  "Return the run directory next to AGENT-DIR (HOME/run for HOME/agents/<name>/)."
  (let* ((dir (uiop:ensure-directory-pathname agent-dir))
         (parent (uiop:pathname-directory-pathname (strip-trailing-slash dir))))
    (if (string-equal (or (car (last (pathname-directory parent))) "") "agents")
        (merge-pathnames "run/"
                         (uiop:pathname-directory-pathname
                          (strip-trailing-slash parent)))
        (merge-pathnames "run/" parent))))

(defparameter +restore-status-fresh-seconds+ 30
  "Maximum status-file age still treated as a live supervisor during restore.")

(declaim (ftype (function (t t) (or null string)) live-supervisor-refusal))

(defun live-supervisor-refusal (agent-dir run-dir)
  "Return why a live supervisor blocks restore, or NIL when none is found."
  (let* ((run (uiop:ensure-directory-pathname run-dir))
         (status-path (merge-pathnames "enchiridion.status" run))
         (status (when (probe-file status-path)
                   (handler-case
                       (com.inuoe.jzon:parse
                        (uiop:read-file-string status-path :external-format :utf-8))
                     (error () nil))))
         (now (get-universal-time)))
    (when (hash-table-p status)
      (let ((updated (gethash "updated" status))
            (pid (gethash "pid" status)))
        (when (and (gethash "running" status)
                   (or (null updated)
                       (and (integerp updated)
                            (<= 0 (- now updated) +restore-status-fresh-seconds+)))
                   (or (null pid)
                       (and (integerp pid)
                            (enchiridion.compat:process-alive-p pid))))
          (return-from live-supervisor-refusal
            (format nil "The supervisor is running against ~A (pid ~A, status ~A). Stop the service before restoring or rolling back."
                    run pid status-path)))))
    (dolist (socket (list (merge-pathnames "broker.sock" run)
                          (merge-pathnames "broker.sock"
                                           (uiop:ensure-directory-pathname agent-dir))))
      (when (or (probe-file socket) (enchiridion.compat:file-kind socket))
        (return-from live-supervisor-refusal
          (format nil "A broker socket is present at ~A. Stop the service before restoring or rolling back."
                  socket))))
    nil))

(defun check-not-live-supervisor (agent-dir run-dir allow-live-p)
  "Signal CONFIGURATION-ERROR when a live supervisor blocks restore unless ALLOW-LIVE-P."
  (unless allow-live-p
    (let ((refusal (live-supervisor-refusal agent-dir run-dir)))
      (when refusal
        (error 'enchiridion.errors:configuration-error
               :key :restore
               :detail refusal)))))

(declaim (ftype (function (pathname) null) remove-sqlite-sidecars))

(defun remove-sqlite-sidecars (agent-dir)
  "Remove stale memory.db WAL/SHM/journal sidecars under AGENT-DIR."
  (let ((dir (uiop:ensure-directory-pathname agent-dir)))
    (dolist (name '("memory.db-wal" "memory.db-shm" "memory.db-journal"))
      (let ((path (merge-pathnames name dir)))
        (when (probe-file path)
          (ignore-errors (delete-file path)))))
    nil))

(declaim (ftype (function (pathname pathname &key (:preview-p boolean) (:run-dir t)
                                            (:allow-live-p boolean))
                          list)
                restore-backup))

(defun restore-backup (backup-dir agent-dir &key (preview-p nil) run-dir (allow-live-p nil))
  "Verify BACKUP-DIR and preview or apply restore into AGENT-DIR.
When PREVIEW-P is NIL, refuse while a supervisor is live, remove stale SQLite
WAL/SHM sidecars, and capture a verified preimage in .restore-preimage first."
  (let* ((src (uiop:ensure-directory-pathname backup-dir))
         (dst (uiop:ensure-directory-pathname agent-dir))
         (run (or run-dir (restore-run-directory dst))))
    (multiple-value-bind (ok-p problems) (verify-backup src)
      (unless ok-p
        (error 'enchiridion.errors:configuration-error
               :key :restore
               :detail (format nil "Backup verification failed: ~{~A~^; ~}" problems))))
    (let* ((manifest (com.inuoe.jzon:parse
                      (uiop:read-file-string (merge-pathnames #p"manifest.json" src))))
           (files-ht (gethash "files" manifest))
           (additions '())
           (replacements '())
           (preimage nil))
      (maphash (lambda (fname expected)
                 (declare (ignore expected))
                 (if (probe-file (merge-pathnames (pathname fname) dst))
                     (push fname replacements)
                     (push fname additions)))
               files-ht)
      (setf additions (sort additions #'string<)
            replacements (sort replacements #'string<))
      (unless preview-p
        (check-not-live-supervisor dst run allow-live-p)
        (let ((pre-dir (uiop:ensure-directory-pathname
                        (merge-pathnames (format nil "~A/" +restore-preimage-dir+) dst))))
          (when (probe-file pre-dir)
            (uiop:delete-directory-tree pre-dir :validate t :if-does-not-exist :ignore))
          (setf preimage (getf (create-backup dst pre-dir) :directory)))
        (when (member "memory.db" (append additions replacements) :test #'string=)
          (remove-sqlite-sidecars dst))
        (dolist (fname (append additions replacements))
          (copy-file-bytes (merge-pathnames (pathname fname) src)
                           (merge-pathnames (pathname fname) dst))))
      (list :verified-p t
            :preview-p preview-p
            :additions additions
            :replacements replacements
            :preimage preimage))))

(declaim (ftype (function (pathname &key (:run-dir t) (:allow-live-p boolean)) list)
                rollback-restore))

(defun rollback-restore (agent-dir &key run-dir (allow-live-p nil))
  "Restore AGENT-DIR from its verified .restore-preimage snapshot.
Refuses while a supervisor is live and removes stale SQLite WAL/SHM sidecars."
  (let* ((dst (uiop:ensure-directory-pathname agent-dir))
         (run (or run-dir (restore-run-directory dst)))
         (pre-dir (uiop:ensure-directory-pathname
                   (merge-pathnames (format nil "~A/" +restore-preimage-dir+) dst))))
    (unless (probe-file (merge-pathnames #p"manifest.json" pre-dir))
      (error 'enchiridion.errors:configuration-error
             :key :restore
             :detail "No restore preimage found to roll back."))
    (multiple-value-bind (ok-p problems) (verify-backup pre-dir)
      (unless ok-p
        (error 'enchiridion.errors:configuration-error
               :key :restore
               :detail (format nil "Preimage verification failed: ~{~A~^; ~}" problems))))
    (check-not-live-supervisor dst run allow-live-p)
    (let* ((manifest (com.inuoe.jzon:parse
                      (uiop:read-file-string (merge-pathnames #p"manifest.json" pre-dir))))
           (files (gethash "files" manifest))
           (restored '()))
      (when (nth-value 1 (gethash "memory.db" files))
        (remove-sqlite-sidecars dst))
      (maphash (lambda (fname expected)
                 (declare (ignore expected))
                 (copy-file-bytes (merge-pathnames (pathname fname) pre-dir)
                                  (merge-pathnames (pathname fname) dst))
                 (push fname restored))
               files)
      (list :rolled-back-p t :files (sort restored #'string<)))))
