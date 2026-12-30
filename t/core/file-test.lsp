;;;; file-test.lsp --- File tools, starting with the index.
;;;;
;;;; The index is the first builtin because it is the token win. These tests
;;;; cover the line ranges, the read range, the unique edit, and the cap.

(defpackage #:enchiridion-file-test
  (:use #:cl)
  (:import-from #:rove #:deftest #:ok #:ng #:testing #:signals)
  (:export #:run))

(in-package #:enchiridion-file-test)

(defmacro with-scratch-directory ((name) &body body)
  "Bind NAME to a fresh directory under the current directory, then remove it."
  `(let ((,name (uiop:ensure-directory-pathname
                  (merge-pathnames
                   (format nil "enchiridion-file-test-~D/" (random most-positive-fixnum))
                   (uiop:ensure-directory-pathname *default-pathname-defaults*)))))
     (unwind-protect
          (progn ,@body)
       (uiop:delete-directory-tree ,name :validate t :if-does-not-exist :ignore))))

(defun write-text (path text)
  (ensure-directories-exist path)
  (with-open-file (stream path :direction :output
                               :if-exists :supersede
                               :if-does-not-exist :create
                               :external-format :utf-8)
    (write-string text stream)))

(deftest the-index-reports-forms-and-line-ranges ()
  (with-scratch-directory (scratch)
    (let* ((path (merge-pathnames "sample.lsp" scratch))
           (text (format nil "(defun one ()~%  :one)~%~%(defun two ()~%  :two)~%")))
      (write-text path text)
      (let ((forms (enchiridion.tools.builtin:file-index-forms path)))
        (ok (= 2 (length forms)))
        (ok (= 1 (getf (first forms) :start)))
        (ok (search "defun one" (getf (first forms) :form)))
        (ok (search "defun two" (getf (second forms) :form))))
      (let ((index (enchiridion.tools.builtin:file-index path)))
        (ok (search "2 top level forms" index))
        (ok (search "defun one" index))))))

(deftest the-builtins-dispatch-through-the-registry ()
  (enchiridion.tools:clear-registry)
  (enchiridion.tools.builtin:register-builtin-tools)
  (unwind-protect
       (with-scratch-directory (scratch)
         (let* ((path (merge-pathnames "code.lsp" scratch))
                (other (merge-pathnames "other.lsp" scratch)))
           (write-text path (format nil "(defun one ()~%  :one)~%"))
           (ok (search "defun one"
                       (enchiridion.tools:dispatch "index" (list :path (namestring path)))))
           (ok (search "defun one"
                       (enchiridion.tools:dispatch
                        "read-file" (list :path (namestring path) :from 1 :to 1))))
           (enchiridion.tools:dispatch
            "write-file" (list :path (namestring other) :text "one two three"))
           (ok (string= "one two three" (uiop:read-file-string other)))
           (enchiridion.tools:dispatch
            "edit-file" (list :path (namestring other) :old "two" :new "TWO"))
           (ok (search "one TWO three" (uiop:read-file-string other)))
           (ok (signals (enchiridion.tools:dispatch
                         "edit-file" (list :path (namestring other) :old "not-there" :new "x"))
                        'enchiridion.errors:tool-error))
           (ok (search "other.lsp"
                       (enchiridion.tools:dispatch
                        "glob" (list :pattern (namestring (merge-pathnames "*.lsp" scratch))))))))
    (enchiridion.tools:clear-registry)))

(deftest a-large-result-is-capped-and-spilled ()
  (with-scratch-directory (scratch)
    (let* ((text (make-string 200 :initial-element #\x))
           (capped (enchiridion.tools.builtin:cap-result
                    text :cap 20 :spill-directory scratch)))
      (ok (search "truncated 180 characters" capped))
      (ok (search "full result at" capped)))))

(deftest spill-files-are-private-and-pruned ()
  (with-scratch-directory (scratch)
    (let* ((path (enchiridion.tools.builtin:spill-path "retained text" :directory scratch))
           (directory (string-right-trim "/" (namestring scratch)))
           (other (merge-pathnames "other.txt" scratch))
           (old-age enchiridion.tools.builtin::+spill-max-age+))
      (ok (cl-ppcre:scan "^spill-[a-f0-9]{32}\\.txt$" (file-namestring path)))
      (ok (= #o600 (logand #o777 (sb-posix:stat-mode (sb-posix:stat path)))))
      (ok (= #o700 (logand #o777 (sb-posix:stat-mode (sb-posix:stat directory)))))
      (ok (string= "retained text" (uiop:read-file-string path)))
      (write-text other "do not delete")
      (let ((enchiridion.tools.builtin::+spill-max-age+ -1))
        (ok (probe-file (enchiridion.tools.builtin:spill-path "fresh" :directory scratch))))
      (ok (not (probe-file path)))
      (ok (probe-file other))
      (ok (= old-age enchiridion.tools.builtin::+spill-max-age+)))))

(deftest file-writes-replace-the-inode-and-keep-existing-mode ()
  (with-scratch-directory (scratch)
    (let* ((path (merge-pathnames "text.txt" scratch))
           (alias (merge-pathnames "alias.txt" scratch)))
      (enchiridion.tools.builtin::tool-write (list :path path :text "before"))
      (ok (= #o600 (logand #o777 (sb-posix:stat-mode (sb-posix:stat path)))))
      (sb-posix:chmod path #o640)
      (sb-posix:link path alias)
      (enchiridion.tools.builtin::tool-edit (list :path path :old "before" :new "after"))
      (ok (string= "after" (uiop:read-file-string path)))
      (ok (string= "before" (uiop:read-file-string alias)) "the old inode was not modified")
      (ok (= #o640 (logand #o777 (sb-posix:stat-mode (sb-posix:stat path)))))
      (ok (signals
            (enchiridion.tools.builtin::atomic-write-utf8
             path (lambda (stream) (write-string "partial" stream) (error "interrupted")))
            'error))
      (ok (string= "after" (uiop:read-file-string path)))
      (ok (null (directory (merge-pathnames ".enchiridion-write-*" scratch)))))))

(deftest seed-backed-writes-are-refused-until-handover ()
  (with-scratch-directory (scratch)
    (let ((previous-home (uiop:getenv "ENCHIRIDION_HOME")))
      (enchiridion.compat:set-environment-variable "ENCHIRIDION_HOME" (namestring scratch))
      (unwind-protect
           (let* ((directory (merge-pathnames "agents/default/" scratch))
                  (soul (merge-pathnames "SOUL.md" directory)))
             (enchiridion.tools:clear-registry)
             (enchiridion.tools.builtin:register-builtin-tools)
             (enchiridion.memory:init-agent directory)
             (ok (signals (enchiridion.tools:dispatch
                           "write-file"
                           (list :path (namestring soul) :text "new soul"))
                          'enchiridion.errors:bootstrap-pending))
             (ok (signals (enchiridion.tools:dispatch
                           "edit-file"
                           (list :path (namestring soul)
                                 :old "# Soul" :new "# Changed"))
                          'enchiridion.errors:bootstrap-pending))
             (dolist (step (enchiridion.memory:bootstrap-steps directory))
               (enchiridion.memory:mark-bootstrap-step directory (car step)))
             (ok (search "wrote"
                         (enchiridion.tools:dispatch
                          "write-file"
                          (list :path (namestring soul) :text "new soul"))))
             (ok (search "edited"
                         (enchiridion.tools:dispatch
                          "edit-file"
                          (list :path (namestring soul) :old "new" :new "changed")))))
        (enchiridion.tools:clear-registry)
        (if previous-home
            (enchiridion.compat:set-environment-variable "ENCHIRIDION_HOME" previous-home)
            (enchiridion.compat:unset-environment-variable "ENCHIRIDION_HOME"))))))

(deftest adaptation-writes-are-refused-at-every-bootstrap-state ()
  (with-scratch-directory (scratch)
    (let ((previous-home (uiop:getenv "ENCHIRIDION_HOME")))
      (enchiridion.compat:set-environment-variable "ENCHIRIDION_HOME" (namestring scratch))
      (unwind-protect
           (let* ((directory (merge-pathnames "agents/default/" scratch))
                  (adaptation (merge-pathnames "ADAPT.md" directory)))
             (enchiridion.tools:clear-registry)
             (enchiridion.tools.builtin:register-builtin-tools)
             (enchiridion.memory:init-agent directory)
             (testing "before handover"
               (ok (signals (enchiridion.tools:dispatch
                             "write-file"
                             (list :path (namestring adaptation) :text "new bearing"))
                            'enchiridion.errors:tool-error))
               (ok (signals (enchiridion.tools:dispatch
                             "edit-file"
                             (list :path (namestring adaptation)
                                   :old "Bearing:" :new "Bearing: changed"))
                            'enchiridion.errors:tool-error)))
             (testing "after handover"
               (dolist (step (enchiridion.memory:bootstrap-steps directory))
                 (enchiridion.memory:mark-bootstrap-step directory (car step)))
               (ok (signals (enchiridion.tools:dispatch
                             "write-file"
                             (list :path (namestring adaptation) :text "new bearing"))
                            'enchiridion.errors:tool-error)))
             (testing "a symlink to the same file is refused"
               (let ((link (merge-pathnames "adapt-link.md" directory)))
                 (sb-posix:symlink (namestring adaptation) (namestring link))
                 (ok (signals (enchiridion.tools:dispatch
                               "write-file"
                               (list :path (namestring link) :text "through a link"))
                              'enchiridion.errors:tool-error))))
             (testing "and the harness file still holds its bearing"
               (ok (search "Bearing:" (uiop:read-file-string adaptation)))))
        (enchiridion.tools:clear-registry)
        (if previous-home
            (enchiridion.compat:set-environment-variable "ENCHIRIDION_HOME" previous-home)
            (enchiridion.compat:unset-environment-variable "ENCHIRIDION_HOME"))))))

(deftest an-empty-file-reads-as-nothing-by-default ()
  (with-scratch-directory (scratch)
    (let ((path (merge-pathnames "empty.txt" scratch)))
      (write-text path "")
      (testing "no range means the whole file, and an empty file is empty"
        (ok (string= "" (enchiridion.tools.builtin::tool-read
                         (list :path (namestring path)))))))))

(deftest an-explicit-range-outside-an-empty-file-is-refused ()
  (with-scratch-directory (scratch)
    (let ((path (merge-pathnames "empty.txt" scratch)))
      (write-text path "")
      (testing "a range on a file with no lines is not silently empty"
        (ok (signals (enchiridion.tools.builtin::tool-read
                      (list :path (namestring path) :from 1 :to 3))
                     'enchiridion.errors:schema-error))
        (ok (signals (enchiridion.tools.builtin::tool-read
                      (list :path (namestring path) :from 1))
                     'enchiridion.errors:schema-error))
        (ok (signals (enchiridion.tools.builtin::tool-read
                      (list :path (namestring path) :to 1))
                     'enchiridion.errors:schema-error))))))

(deftest a-range-outside-a-file-is-refused-and-the-last-line-is-not ()
  (with-scratch-directory (scratch)
    (let ((path (merge-pathnames "three.txt" scratch)))
      (write-text path (format nil "one~%two~%three~%"))
      (testing "the last line is inside the file"
        (ok (string= "three" (enchiridion.tools.builtin::tool-read
                              (list :path (namestring path) :from 3 :to 3))))
        (ok (string= "two" (enchiridion.tools.builtin::tool-read
                            (list :path (namestring path) :from 2 :to 2)))))
      (testing "and the whole file reads back exactly, trailing newline included"
        (ok (string= (format nil "one~%two~%three~%")
                     (enchiridion.tools.builtin::tool-read
                      (list :path (namestring path))))))
      (testing "and a reversed or past-the-end range is refused"
        (ok (signals (enchiridion.tools.builtin::tool-read
                      (list :path (namestring path) :from 3 :to 2))
                     'enchiridion.errors:schema-error))
        (ok (signals (enchiridion.tools.builtin::tool-read
                      (list :path (namestring path) :from 1 :to 5))
                     'enchiridion.errors:schema-error))
        (ok (signals (enchiridion.tools.builtin::tool-read
                      (list :path (namestring path) :from 0 :to 1))
                     'enchiridion.errors:schema-error))))))

#+sbcl
(deftest private-spill-directory-tightens-existing-0755-directory ()
  (let* ((tmp (uiop:ensure-directory-pathname
               (format nil "/tmp/enchiridion-spill-tighten-~D-~D/"
                       (get-universal-time) (random 1000000))))
         (spill-dir (merge-pathnames "tmp/" tmp)))
    (ensure-directories-exist spill-dir)
    (sb-posix:chmod (string-right-trim "/" (uiop:native-namestring spill-dir)) #o755)
    (unwind-protect
         (progn
           (enchiridion.tools.builtin::private-spill-directory spill-dir)
           (let ((stat (sb-posix:lstat (string-right-trim "/" (uiop:native-namestring spill-dir)))))
             (ok (= #o700 (logand #o777 (sb-posix:stat-mode stat))))))
      (ignore-errors (uiop:delete-directory-tree tmp :validate t :if-does-not-exist :ignore)))))
