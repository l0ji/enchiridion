;;;; wire-media-test.lsp --- Multimodal provider wire regressions.

(defpackage #:enchiridion-wire-media-test
  (:use #:cl)
  (:import-from #:rove #:deftest #:ok #:testing)
  (:export #:run))

(in-package #:enchiridion-wire-media-test)

(defun image-part ()
  (enchiridion.media:from-bytes #(137 80 78 71 13 10 26 10) "image/png" "pixel.png"))

(defun wav-part ()
  (enchiridion.media:from-bytes #(82 73 70 70 4 0 0 0 87 65 86 69) "audio/wav" "sound.wav"))

(defun pdf-part ()
  (enchiridion.media:from-bytes #(37 80 68 70 45 49 46 55) "application/pdf" "report.pdf"))

(defun markdown-part ()
  (enchiridion.media:from-bytes (enchiridion.compat:encode-utf8 "# Title")
                                "text/markdown; charset=utf-8" "notes.md"))

(deftest openai-encodes-image-audio-and-pdf-content
  (testing "OpenAI image content is an inline data URL"
    (let* ((message (enchiridion.llm:user-message "look" :parts (list (image-part))))
           (body (enchiridion.llm::openai-request-body "vision-model" (list message)))
           (content (gethash "content" (first (gethash "messages" body)))))
      (ok (vectorp content))
      (ok (string= "image_url" (gethash "type" (aref content 1))))
      (ok (search "data:image/png;base64," (gethash "url" (gethash "image_url" (aref content 1)))))))
  (testing "WAV is identified as WAV"
    (let* ((message (enchiridion.llm:user-message "transcribe" :parts (list (wav-part))))
           (body (enchiridion.llm::openai-request-body "audio-model" (list message)))
           (content (gethash "content" (first (gethash "messages" body)))))
      (ok (string= "wav" (gethash "format" (gethash "input_audio" (aref content 1)))))))
  (testing "PDF carries its filename and MIME data"
    (let* ((message (enchiridion.llm:user-message "read" :parts (list (pdf-part))))
           (body (enchiridion.llm::openai-request-body "file-model" (list message)))
           (file (gethash "file" (aref (gethash "content" (first (gethash "messages" body))) 1))))
      (ok (string= "report.pdf" (gethash "filename" file)))
      (ok (search "data:application/pdf;base64," (gethash "file_data" file))))))

(deftest anthropic-encodes-images-documents-and-tool-results
  (testing "Anthropic uses base64 image and document sources"
    (let* ((image (enchiridion.llm::anthropic-part-block (image-part)))
           (document (enchiridion.llm::anthropic-part-block (pdf-part))))
      (ok (string= "image" (gethash "type" image)))
      (ok (string= "base64" (gethash "type" (gethash "source" image))))
      (ok (string= "document" (gethash "type" document)))))
  (testing "tool results carry image blocks alongside text"
    (let* ((message (enchiridion.llm:tool-message "found it" "call-1" :parts (list (image-part))))
           (block (enchiridion.llm::anthropic-tool-result-block message))
           (content (gethash "content" block)))
      (ok (string= "call-1" (gethash "tool_use_id" block)))
      (ok (vectorp content))
      (ok (string= "text" (gethash "type" (aref content 0))))
      (ok (string= "image" (gethash "type" (aref content 1)))))))

(deftest screenshot-follows-all-parallel-results ()
  (let* ((messages (list (enchiridion.llm:tool-message "shot" "a" :parts (list (image-part)))
                         (enchiridion.llm:tool-message "result" "b")))
         (wire (enchiridion.llm::openai-messages messages nil nil)))
    (ok (equal '("tool" "tool" "user") (mapcar (lambda (m) (gethash "role" m)) wire)))
    (ok (equal "shot" (gethash "content" (first wire))))
    (ok (equal "image_url" (gethash "type" (aref (gethash "content" (third wire)) 1))))
    (ok (enchiridion.llm:message-parts (first messages)))))

(deftest encoded-image-limits-and-mp3-alias ()
  (flet ((jpeg (size)
           (let ((bytes (make-array size :element-type '(unsigned-byte 8) :initial-element 0)))
             (replace bytes #(255 216 255))
             (enchiridion.media:from-bytes bytes "image/jpeg"))))
    (ok (enchiridion.llm::anthropic-input-p (jpeg 7500000)))
    (ok (not (enchiridion.llm::anthropic-input-p (jpeg 7500001))))
    (ok (enchiridion.llm::anthropic-input-p (jpeg 3750000) 5000000))
    (ok (not (enchiridion.llm::anthropic-input-p (jpeg 3750001) 5000000))))
  (ok (eq :audio (enchiridion.media:part-kind
                   (enchiridion.media:from-bytes #(73 68 51) "audio/mp3")))))

(deftest openrouter-sends-video-only-for-capable-models ()
  (let* ((enchiridion:*config*
           '(:providers ((:id :router :models ((:id "video" :input-kinds (:text :video)))))))
         (backend (enchiridion.llm:openai-backend
                   :model "video" :provider-id :router
                   :dialect (enchiridion.llm::make-dialect-for :openrouter)))
         (part (enchiridion.media:from-bytes #(0 0 0 20 102 116 121 112) "video/mp4"))
         (messages (list (enchiridion.llm:user-message "describe" :parts (list part))))
         (sent nil)
         (enchiridion.llm::*http-post-function*
           (lambda (request)
             (setf sent (enchiridion.llm::http-request-body request))
             "{\"choices\":[{\"message\":{\"content\":\"ok\"}}]}")))
    (enchiridion.llm:complete backend messages :model "unknown")
    (ok (not (search "video_url" sent)))
    (ok (search "omitted" sent))
    (enchiridion.llm:complete backend messages)
    (ok (search "video_url" sent))
    (ok (search "data:video/mp4;base64," sent))))

(deftest text-parts-encode-across-providers-including-unknown-models ()
  (let* ((part (markdown-part))
         (with-text (enchiridion.llm:user-message "summarize" :parts (list part)))
         (only-part (enchiridion.llm:user-message "" :parts (list part))))
    (testing "OpenAI encodes text parts as text blocks and preserves attachment-only messages"
      (let* ((body (enchiridion.llm::openai-request-body "text-model" (list with-text)))
             (content (gethash "content" (first (gethash "messages" body)))))
        (ok (vectorp content))
        (ok (string= "text" (gethash "type" (aref content 1))))
        (ok (search "notes.md" (gethash "text" (aref content 1))))
        (ok (search "# Title" (gethash "text" (aref content 1)))))
      (let* ((body (enchiridion.llm::openai-request-body "text-model" (list only-part)))
             (content (gethash "content" (first (gethash "messages" body)))))
        (ok (stringp content))
        (ok (search "# Title" content))))
    (testing "Anthropic accepts and encodes text parts as text blocks"
      (ok (enchiridion.llm::anthropic-input-p part))
      (let ((block (enchiridion.llm::anthropic-part-block part)))
        (ok (string= "text" (gethash "type" block)))
        (ok (search "notes.md" (gethash "text" block)))
        (ok (search "# Title" (gethash "text" block)))))
    (testing "Unknown models still receive text attachments"
      (let* ((enchiridion:*config* nil)
             (prepared (enchiridion.llm::prepare-message-inputs
                        :unknown-provider "unknown-model"
                        (list with-text) #'enchiridion.llm::anthropic-input-p)))
        (ok (= 1 (length (enchiridion.llm:message-parts (first prepared)))))))))

(defun run ()
  (rove:run-tests '(openai-encodes-image-audio-and-pdf-content
                    anthropic-encodes-images-documents-and-tool-results
                    screenshot-follows-all-parallel-results
                    encoded-image-limits-and-mp3-alias
                    openrouter-sends-video-only-for-capable-models
                    text-parts-encode-across-providers-including-unknown-models)))
