;;;; browser-test.lsp --- Optional browser worker protocol tests.

(defpackage #:enchiridion-browser-test
  (:use #:cl)
  (:import-from #:rove #:deftest #:ok #:testing)
  (:export #:run))

(in-package #:enchiridion-browser-test)

(deftest browser-disabled-without-a-worker ()
  (let ((enchiridion.browser::*worker-command-function* (constantly nil)))
    (testing "the browser tool is absent when no worker is configured"
      (ok (not (enchiridion.browser:enabled-p)))
      (ok (null (enchiridion.browser:definition)))
      (multiple-value-bind (text parts)
          (enchiridion.browser:invoke (make-hash-table :test #'equal) '("route"))
        (ok (search "disabled" text))
        (ok (null parts))))))

(deftest browser-route-key-is-private-and-stable-for-one-process ()
  (let ((first (enchiridion.browser::private-route '("session" "channel")))
        (same (enchiridion.browser::private-route '("session" "channel")))
        (other (enchiridion.browser::private-route '("other" "channel"))))
    (ok (string= first same))
    (ok (not (string= first other)))
    (ok (= 64 (length first)))))

(deftest browser-uses-a-persistent-worker-process ()
  (let* ((directory (uiop:ensure-directory-pathname
                     (merge-pathnames (format nil "browser-worker-~D/" (random 1000000))
                                      (uiop:temporary-directory))))
         (worker (merge-pathnames "worker" directory)))
    (ensure-directories-exist worker)
    (unwind-protect
         (progn
           (with-open-file (stream worker :direction :output :if-exists :supersede
                                                   :if-does-not-exist :create)
             (format stream
                     "#!/bin/sh~%while IFS= read -r request; do~%  printf '%s\\n' '{\"ok\":true,\"text\":\"ok\",\"parts\":[{\"mime\":\"image/png\",\"name\":\"shot.png\",\"data\":\"iVBORw0KGgo=\"}]}'~%done~%"))
           (uiop:run-program (list "chmod" "+x" (namestring worker)))
           (let ((enchiridion.browser::*worker-command-function*
                   (lambda (name) (declare (ignore name)) (namestring worker))))
             (let ((enchiridion.browser::*worker* nil))
               (unwind-protect
                    (let ((enchiridion.kernel::*turn-route* '(:cli :terminal))
                          (enchiridion.kernel::*turn-media-count* 7)
                          (enchiridion.kernel::*turn-media-bytes* 0)
                          (agent (enchiridion.kernel:make-agent))
                          (call (enchiridion.llm::%make-tool-call
                                 :name "browser" :arguments "{\"action\":\"screenshot\"}")))
                      (multiple-value-bind (text outcome failed parts)
                          (enchiridion.kernel::execute-tool agent call)
                        (declare (ignore outcome))
                        (ok (not failed))
                        (ok (string= "ok" text))
                        (ok (string= "image/png" (enchiridion.media:part-mime (first parts)))))
                      (multiple-value-bind (text outcome failed parts)
                          (enchiridion.kernel::execute-tool agent call)
                        (declare (ignore outcome failed))
                        (ok (null parts))
                        (ok (search "1 attachment omitted" text))))
                 (enchiridion.browser:shutdown)))))
      (ignore-errors (uiop:delete-directory-tree directory :validate t)))))

(defun run ()
  (rove:run-tests '(browser-disabled-without-a-worker
                    browser-route-key-is-private-and-stable-for-one-process
                    browser-uses-a-persistent-worker-process)))
