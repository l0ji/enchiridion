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
