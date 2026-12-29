;;;; backup.lsp --- SHA-256 verified offline backup, preview, apply, and rollback.

(in-package #:enchiridion.memory)

(defparameter +backup-manifest-version+ 1
  "Schema version written into backup manifest.json files.")

(defparameter +restore-preimage-dir+ ".restore-preimage"
  "Subdirectory inside an agent directory holding the pre-restore snapshot.")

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

(declaim (ftype (function (pathname pathname) pathname) snapshot-sqlite-file))

(defun snapshot-sqlite-file (source destination)
  "Copy SQLite database SOURCE to DESTINATION using sqlite3 VACUUM INTO when available."
  (ensure-directories-exist destination)
  (let* ((src-str (namestring (truename source)))
         (dst-str (namestring destination))
         (escaped (with-output-to-string (out)
                    (loop for ch across dst-str
                          do (if (char= ch #\')
                                 (write-string "''" out)
                                 (write-char ch out)))))
         (used-vacuum nil))
    (when (probe-file destination)
      (delete-file destination))
    (handler-case
        (multiple-value-bind (out err code)
            (uiop:run-program
             (list "sqlite3" src-str (format nil "VACUUM INTO '~A';" escaped))
             :output :string :error-output :string :ignore-error-status t)
          (declare (ignore out err))
          (when (and (eql code 0) (probe-file destination))
            (setf used-vacuum t)))
      (error () nil))
    (unless used-vacuum
      (copy-file-bytes source destination))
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

(declaim (ftype (function (pathname pathname) list) create-backup))

(defun create-backup (agent-dir dest-dir)
  "Create a SHA-256 verified backup of AGENT-DIR into empty/new DEST-DIR.
Return a summary plist (:DIRECTORY :FILES :MANIFEST)."
  (let ((src (uiop:ensure-directory-pathname agent-dir))
        (dst (uiop:ensure-directory-pathname dest-dir)))
    (when (and (probe-file dst)
               (or (uiop:directory-files dst) (uiop:subdirectories dst)))
      (error 'enchiridion.errors:configuration-error
             :key :backup
             :detail (format nil "Backup destination ~A already exists and is not empty." dst)))
    (ensure-directories-exist dst)
    (let ((files (backup-source-files src))
          (digests (make-hash-table :test #'equal))
          (manifest (make-hash-table :test #'equal)))
      (dolist (fname files)
        (let ((s-path (merge-pathnames (pathname fname) src))
              (d-path (merge-pathnames (pathname fname) dst)))
          (if (string= fname "memory.db")
              (snapshot-sqlite-file s-path d-path)
              (copy-file-bytes s-path d-path))
          (setf (gethash fname digests) (file-sha256-hex d-path))))
      (setf (gethash "version" manifest) +backup-manifest-version+
            (gethash "created_ts" manifest) (get-universal-time)
            (gethash "files" manifest) digests)
      (let ((manifest-path (merge-pathnames #p"manifest.json" dst)))
        (with-open-file (out manifest-path
                             :direction :output
                             :if-exists :supersede
                             :if-does-not-exist :create
                             :external-format :utf-8)
          (write-string (com.inuoe.jzon:stringify manifest :pretty t) out)
          (terpri out))
        (multiple-value-bind (ok-p problems) (verify-backup dst)
          (unless ok-p
            (error 'enchiridion.errors:configuration-error
                   :key :backup
                   :detail (format nil "Backup self-verification failed: ~{~A~^; ~}" problems))))
        (list :directory dst :files files :manifest manifest-path)))))

(declaim (ftype (function (pathname pathname &key (:preview-p boolean)) list) restore-backup))

(defun restore-backup (backup-dir agent-dir &key (preview-p nil))
  "Verify BACKUP-DIR and preview or apply restore into AGENT-DIR.
When PREVIEW-P is NIL, captures a verified preimage in .restore-preimage first."
  (let ((src (uiop:ensure-directory-pathname backup-dir))
        (dst (uiop:ensure-directory-pathname agent-dir)))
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
        (let ((pre-dir (uiop:ensure-directory-pathname
                        (merge-pathnames (format nil "~A/" +restore-preimage-dir+) dst))))
          (when (probe-file pre-dir)
            (uiop:delete-directory-tree pre-dir :validate t :if-does-not-exist :ignore))
          (setf preimage (getf (create-backup dst pre-dir) :directory)))
        (dolist (fname (append additions replacements))
          (copy-file-bytes (merge-pathnames (pathname fname) src)
                           (merge-pathnames (pathname fname) dst))))
      (list :verified-p t
            :preview-p preview-p
            :additions additions
            :replacements replacements
            :preimage preimage))))

(declaim (ftype (function (pathname) list) rollback-restore))

(defun rollback-restore (agent-dir)
  "Restore AGENT-DIR from its verified .restore-preimage snapshot."
  (let* ((dst (uiop:ensure-directory-pathname agent-dir))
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
    (let* ((manifest (com.inuoe.jzon:parse
                      (uiop:read-file-string (merge-pathnames #p"manifest.json" pre-dir))))
           (restored '()))
      (maphash (lambda (fname expected)
                 (declare (ignore expected))
                 (copy-file-bytes (merge-pathnames (pathname fname) pre-dir)
                                  (merge-pathnames (pathname fname) dst))
                 (push fname restored))
               (gethash "files" manifest))
      (list :rolled-back-p t :files (sort restored #'string<)))))
