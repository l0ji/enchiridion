;;;; media-test.lsp --- Validated multimodal media part tests.

(defpackage #:enchiridion-media-test
  (:use #:cl)
  (:import-from #:rove #:deftest #:ok #:signals)
  (:export #:run))

(in-package #:enchiridion-media-test)

(deftest validated-parts-protect-content-and-metadata
  (let* ((source (make-array 9 :initial-contents '(137 80 78 71 13 10 26 10 1)))
         (part (enchiridion.media:from-bytes source "image/png" "secret-name.png"))
         (copy (enchiridion.media:part-bytes part))
         (printed (princ-to-string part))
         (summary (enchiridion.media:summary (list part))))
    (setf (aref source 8) 7 (aref copy 8) 8)
    (ok (eq :image (enchiridion.media:part-kind part)))
    (ok (string= "image/png" (enchiridion.media:part-mime part)))
    (ok (= 1 (aref (enchiridion.media:part-bytes part) 8)))
    (ok (not (search "secret-name" printed)))
    (ok (not (search "secret-name" summary)))
    (ok (search "image/png" summary))))

(deftest media-validation-rejects-unsupported-and-mismatched-data
  (ok (signals (enchiridion.media:from-bytes #(1 2 3) "image/png")))
  (ok (signals (enchiridion.media:from-bytes #(1 2 3) "application/octet-stream")))
  (ok (signals (enchiridion.media:from-bytes #(255 254) "text/plain")))
  (ok (signals (enchiridion.media:from-bytes #(65 0 66) "text/plain")))
  (ok (signals (enchiridion.media:from-bytes #() "application/pdf")))
  (ok (signals
       (enchiridion.media:from-bytes
        (make-array (1+ enchiridion.media:+max-text-bytes+)
                    :element-type '(unsigned-byte 8) :initial-element 65)
        "text/plain")))
  (ok (signals
       (enchiridion.media:from-bytes
        (make-array (1+ enchiridion.media:+max-bytes+)
                    :element-type '(unsigned-byte 8) :initial-element 0)
        "image/png"))))

(deftest text-media-parts-validate-utf8-and-normalize-mime
  (let* ((bytes (enchiridion.compat:encode-utf8 "# Notes"))
         (part (enchiridion.media:from-bytes bytes "text/markdown; charset=utf-8" "notes.md"))
         (fallback (enchiridion.media:from-bytes bytes "application/octet-stream" "notes.md"))
         (nil-mime (enchiridion.media:from-bytes bytes nil "notes.txt"))
         (bom-bytes (concatenate '(vector (unsigned-byte 8)) #(239 187 191) bytes))
         (bom-part (enchiridion.media:from-bytes bom-bytes "text/plain")))
    (ok (eq :text (enchiridion.media:part-kind part)))
    (ok (string= "text/markdown" (enchiridion.media:part-mime part)))
    (ok (string= "# Notes" (enchiridion.media:part-text part)))
    (ok (eq :text (enchiridion.media:part-kind fallback)))
    (ok (string= "text/markdown" (enchiridion.media:part-mime fallback)))
    (ok (eq :text (enchiridion.media:part-kind nil-mime)))
    (ok (string= "text/plain" (enchiridion.media:part-mime nil-mime)))
    (ok (string= "# Notes" (enchiridion.media:part-text bom-part)))))

(deftest media-summary-bounds-part-count
  (let ((part (enchiridion.media:from-bytes #(37 80 68 70 45) "application/pdf")))
    (ok (signals
         (enchiridion.media:summary
          (make-list (1+ enchiridion.media:+max-parts+) :initial-element part))))))

(deftest media-files-are-detected-and-bounded
  (let ((path (merge-pathnames
               (format nil "enchiridion-media-~D.png" (random most-positive-fixnum))
               *default-pathname-defaults*)))
    (unwind-protect
         (progn
           (with-open-file (stream path :direction :output :if-exists :supersede
                                        :element-type '(unsigned-byte 8))
             (write-sequence #(137 80 78 71 13 10 26 10 9) stream))
           (let ((part (enchiridion.media:from-file path)))
             (ok (eq :image (enchiridion.media:part-kind part)))
             (ok (string= "image/png" (enchiridion.media:part-mime part)))
             (ok (string= (file-namestring path) (enchiridion.media:part-name part))))
           (with-open-file (stream path :direction :output :if-exists :supersede)
             (write-string "not a png" stream))
           (ok (signals (enchiridion.media:from-file path))))
      (when (probe-file path) (delete-file path))))
  (let ((md-path (merge-pathnames
                  (format nil "enchiridion-media-~D.md" (random most-positive-fixnum))
                  *default-pathname-defaults*)))
    (unwind-protect
         (progn
           (with-open-file (stream md-path :direction :output :if-exists :supersede
                                           :external-format :utf-8)
             (write-string "# Hello" stream))
           (let ((part (enchiridion.media:from-file md-path)))
             (ok (eq :text (enchiridion.media:part-kind part)))
             (ok (string= "text/markdown" (enchiridion.media:part-mime part)))
             (ok (string= "# Hello" (enchiridion.media:part-text part)))))
      (when (probe-file md-path) (delete-file md-path)))))
