;;;; http-media-test.lsp --- Authenticated raw uploads and message capabilities.

(defpackage #:enchiridion-http-media-test
  (:use #:cl)
  (:import-from #:rove #:deftest #:ok #:ng)
  (:export #:run))

(in-package #:enchiridion-http-media-test)

(defun request (service method path &key authorization content-type body body-octets)
  (enchiridion.channel.http:dispatch-http-request
   service
   (enchiridion.channel.http:make-http-request
    :method method :path path :authorization authorization
    :content-type content-type :body (or body "") :body-octets body-octets)))

(deftest authenticated-attachment-is-consumed-once ()
  (let* ((received nil)
         (service (enchiridion.channel.http:make-http-service
                   :token "secret" :turn (lambda (message)
                                          (setf received message)
                                          (list :ok-p t :reply "yes"))))
         (bytes #(137 80 78 71 13 10 26 10)))
    (flet ((upload (auth)
             (request service "POST" "/attachment" :authorization auth
                      :content-type "image/png" :body-octets bytes)))
      (ok (= 401 (handler-case (upload nil)
                   (enchiridion.channel.http:http-error (e)
                     (enchiridion.channel.http:http-error-status e)))))
      (multiple-value-bind (status body) (upload "Bearer secret")
        (ok (= 201 status))
        (let* ((id (gethash "id" (com.inuoe.jzon:parse body)))
               (payload (enchiridion.llm:stringify
                         (enchiridion.llm::json-object :attachments (vector id)))))
          (flet ((send () (request service "POST" "/message" :authorization "Bearer secret"
                                   :content-type "application/json" :body payload)))
            (ok (= 200 (send)))
            (ok (equalp bytes (enchiridion.media:part-bytes
                               (first (enchiridion.channel:msg-parts received)))))
            (ok (= 400 (handler-case (send)
                         (enchiridion.channel.http:http-error (e)
                           (enchiridion.channel.http:http-error-status e)))))))))))

(deftest accepted-followup-survives-a-full-turn ()
  (let* ((service (enchiridion.channel.http:make-http-service :followups-p t))
         (key (make-string 64 :initial-element #\a))
         (turn (enchiridion.channel.http::register-http-turn service key))
         (steer (enchiridion.channel.http::make-turn-steer service turn))
         (enchiridion.kernel::*turn-media-count* enchiridion.media:+max-parts+))
    (funcall steer :before-request)
    (multiple-value-bind (status body)
        (request service "POST" "/attachment" :content-type "image/jpeg"
                 :body-octets #(255 216 255))
      (ok (= 201 status))
      (let* ((id (gethash "id" (com.inuoe.jzon:parse body)))
             (payload (enchiridion.llm::json-object :follow_up_to key :attachments (vector id))))
        (ok (= 202 (request service "POST" "/message" :content-type "application/json"
                            :body (enchiridion.llm:stringify payload))))))
    (let ((messages (enchiridion.kernel::append-followups
                     steer :before-final nil nil nil :http "stale draft")))
      (ok (= 2 (length messages)))
      (ok (search "1 attachment omitted" (enchiridion.llm:message-content (second messages)))))))

(deftest text-attachment-upload-accepts-charset-parameter ()
  (let* ((received nil)
         (service (enchiridion.channel.http:make-http-service
                   :token "secret" :turn (lambda (message)
                                          (setf received message)
                                          (list :ok-p t :reply "ok"))))
         (bytes (enchiridion.compat:encode-utf8 "# Plan")))
    (multiple-value-bind (status body)
        (request service "POST" "/attachment" :authorization "Bearer secret"
                 :content-type "text/markdown; charset=utf-8" :body-octets bytes)
      (ok (= 201 status))
      (let* ((id (gethash "id" (com.inuoe.jzon:parse body)))
             (payload (enchiridion.llm:stringify
                       (enchiridion.llm::json-object :attachments (vector id)))))
        (ok (= 200 (request service "POST" "/message" :authorization "Bearer secret"
                            :content-type "application/json" :body payload)))
        (let ((part (first (enchiridion.channel:msg-parts received))))
          (ok (eq :text (enchiridion.media:part-kind part)))
          (ok (string= "text/markdown" (enchiridion.media:part-mime part)))
          (ok (string= "# Plan" (enchiridion.media:part-text part))))))))
