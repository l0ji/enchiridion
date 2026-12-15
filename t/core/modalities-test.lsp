;;;; modalities-test.lsp --- Catalog input modality metadata.

(defpackage #:enchiridion-modalities-test
  (:use #:cl)
  (:import-from #:rove #:deftest #:ok #:testing)
  (:export #:run))

(in-package #:enchiridion-modalities-test)

(deftest catalog-retains-known-input-modalities
  (let* ((entry (enchiridion.llm:parse-json
                 (enchiridion.llm:stringify
                  (enchiridion.llm::json-object
                   "modalities" (enchiridion.llm::json-object
                                 "input" #("text" "image" "audio" "pdf" "future"))))))
         (kinds (enchiridion.llm::catalog-input-kinds entry)))
    (ok (equal '(:text :image :audio :document) kinds))))

(deftest model-capabilities-survive-both-caches ()
  (flet ((reload-model (data)
           (enchiridion.llm::model-info-from-data
            "vision" (enchiridion.llm:parse-json (enchiridion.llm:stringify data)))))
    (let* ((trimmed (enchiridion.llm::trim-model "vision" '(:modalities (:input ("text" "image")))))
           (model (reload-model (enchiridion.llm::model-info->data (reload-model trimmed))))
           (enchiridion.llm::*catalog-models* (make-hash-table :test #'equal)))
      (setf (gethash "alpha" enchiridion.llm::*catalog-models*) (list model))
      (ok (equal '(:text :image) (enchiridion.llm:input-kinds :alpha "vision")))
      (ok (equal '(:text) (enchiridion.llm:input-kinds :alpha "unknown")))
      (let ((enchiridion:*config*
              '(:providers ((:id :alpha :models ((:id "vision" :input-kinds (:text :audio))))))))
        (ok (equal '(:text :audio) (enchiridion.llm:input-kinds :alpha "vision")))))))
