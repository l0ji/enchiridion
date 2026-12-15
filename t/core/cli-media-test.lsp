;;;; cli-media-test.lsp --- CLI attachment argument handling.

(defpackage #:enchiridion-cli-media-test
  (:use #:cl)
  (:import-from #:rove #:deftest #:ok)
  (:export #:run))

(in-package #:enchiridion-cli-media-test)

(deftest ask-collects-repeated-attachments-with-prompt-text
  (multiple-value-bind (prompt attachments problem)
      (enchiridion.channel.cli::parse-ask-arguments
       '("What is this?" "--attach" "first.png" "--attach" "second.pdf"))
    (ok (null problem))
    (ok (equal "What is this?" prompt))
    (ok (equal '("first.png" "second.pdf") attachments))))

(deftest ask-rejects-an-attachment-without-a-path
  (multiple-value-bind (prompt attachments problem)
      (enchiridion.channel.cli::parse-ask-arguments '("--attach"))
    (ok (null prompt))
    (ok (null attachments))
    (ok (search "needs a file path" problem))))

(deftest ask-leaves-ordinary-prompts-unchanged
  (multiple-value-bind (prompt attachments problem)
      (enchiridion.channel.cli::parse-ask-arguments '("hello" "there"))
    (ok (null problem))
    (ok (equal "hello there" prompt))
    (ok (null attachments))))
