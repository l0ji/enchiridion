;;;; fluxer-media-test.lsp --- Fluxer attachment URL and message policy.

(defpackage #:enchiridion-fluxer-media-test
  (:use #:cl)
  (:import-from #:rove #:deftest #:ok #:ng)
  (:export #:run))

(in-package #:enchiridion-fluxer-media-test)

(deftest attachment-downloads-require-a-fluxer-https-cdn-origin
  (ok (enchiridion.channel.fluxer::trusted-media-url-p
       "https://fluxerusercontent.com/attachments/abc/file.png?sig=secret"))
  (ng (enchiridion.channel.fluxer::trusted-media-url-p
       "http://fluxerusercontent.com/attachments/a"))
  (ng (enchiridion.channel.fluxer::trusted-media-url-p
       "https://fluxerusercontent.com.attacker.test/attachments/a"))
  (ng (enchiridion.channel.fluxer::trusted-media-url-p
       "https://user@fluxerusercontent.com/attachments/a")))

(deftest attachment-only-dm-uses-the-bounded-stream ()
  (let* ((enchiridion.channel.fluxer::*attachment-count-left* 1)
         (enchiridion.channel.fluxer::*attachment-bytes-left* 8)
         (enchiridion.channel.fluxer::*attachment-downloader*
           (lambda (url &key want-stream force-binary max-redirects &allow-other-keys)
             (declare (ignore url))
             (ok (and want-stream force-binary (zerop max-redirects)))
             (values (flex:make-in-memory-input-stream
                      (make-array 8 :element-type '(unsigned-byte 8)
                                    :initial-contents '(137 80 78 71 13 10 26 10))) 200)))
         (data '(:id "m" :channel_id "d" :content "" :author (:id "u")
                 :attachments ((:url "https://fluxerusercontent.com/attachments/a"
                                :size 8 :content_type "image/png" :filename "photo.png"))))
         (message (enchiridion.channel.fluxer::message-create->msg data))
         (later (enchiridion.channel.fluxer::burst-entry data)))
    (ok (string= "" (enchiridion.channel:msg-text message)))
    (ok (= 1 (length (enchiridion.channel:msg-parts message))))
    (ng (enchiridion.channel:msg-parts later))
    (ok (search "unavailable" (enchiridion.channel:msg-text later)))))

(deftest markdown-and-plaintext-attachments-download-as-text-parts ()
  (let* ((md (enchiridion.compat:encode-utf8 "# Hello\nworld"))
         (txt (enchiridion.compat:encode-utf8 "plain text"))
         (enchiridion.channel.fluxer::*attachment-count-left* 2)
         (enchiridion.channel.fluxer::*attachment-bytes-left* 1024)
         (enchiridion.channel.fluxer::*attachment-downloader*
           (lambda (url &key &allow-other-keys)
             (values (flex:make-in-memory-input-stream
                      (if (search "notes.md" url) md txt))
                     200)))
         (data `(:id "m2" :channel_id "d" :content "read these" :author (:id "u")
                 :attachments ((:url "https://fluxerusercontent.com/attachments/1/notes.md"
                                :size ,(length md)
                                :content_type "text/markdown; charset=utf-8"
                                :filename "notes.md")
                               (:url "https://fluxerusercontent.com/attachments/2/readme.txt"
                                :size ,(length txt)
                                :content_type nil
                                :filename "readme.txt"))))
         (message (enchiridion.channel.fluxer::message-create->msg data))
         (parts (enchiridion.channel:msg-parts message)))
    (ok (string= "read these" (enchiridion.channel:msg-text message)))
    (ng (search "unavailable" (enchiridion.channel:msg-text message)))
    (ok (= 2 (length parts)))
    (ok (eq :text (enchiridion.media:part-kind (first parts))))
    (ok (string= "text/markdown" (enchiridion.media:part-mime (first parts))))
    (ok (string= "# Hello\nworld" (enchiridion.media:part-text (first parts))))
    (ok (eq :text (enchiridion.media:part-kind (second parts))))
    (ok (string= "text/plain" (enchiridion.media:part-mime (second parts))))
    (ok (string= "plain text" (enchiridion.media:part-text (second parts))))))
