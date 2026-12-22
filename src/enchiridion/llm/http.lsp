;;;; http.lsp --- Shared HTTP transport, bounded response reading, and retry loop.

(in-package #:enchiridion.llm)

;;;; Small shared helpers.

(declaim (ftype (function (string) string) ensure-trailing-slash))

(defun ensure-trailing-slash (url)
  "Return URL with a trailing slash, appending one if missing."
  (if (and (plusp (length url))
           (char= (char url (1- (length url))) #\/))
      url
      (concatenate 'string url "/")))

(declaim (ftype (function () string) new-session-id))

(defun new-session-id ()
  "Return a 32-character uppercase hex session ID."
  (format nil "~32,'0X" (random (expt 2 128))))

(declaim (ftype (function (list list) list) merge-headers))

(declaim (ftype (function (t) list) beta-list))

(defun beta-list (value)
  "Normalize VALUE (comma-separated string or list of strings) into a list of
feature names."
  (cond
    ((null value) '())
    ((stringp value)
     (remove-if #'zerop
                (mapcar (lambda (beta) (string-trim '(#\Space #\Tab) beta))
                        (uiop:split-string value :separator ","))
                :key #'length))
    ((listp value) (remove-if-not #'stringp value))
    (t '())))

(declaim (ftype (function (list) list) header-pairs))

(defun header-pairs (headers)
  "Normalize HEADERS into an alist of (NAME . VALUE) conses for dexador, which
formats (NAME VALUE) lists with parentheses."
  (loop for header in headers
        when header
          collect (if (consp (cdr header))
                      (cons (car header) (cadr header))
                      header)))

(declaim (ftype (function (list list) list) merge-headers))

(defun merge-headers (base extra)
  "Merge EXTRA onto BASE case-insensitively (EXTRA wins), normalizing both sides
via HEADER-PAIRS."
  (let ((result (header-pairs base)))
    (dolist (header (header-pairs extra) result)
      (let ((name (car header)))
        (setf result
              (remove-if (lambda (candidate)
                           (string-equal (string (car candidate)) (string name)))
                         result))
        (push header result)))))

;;;; The request.

;; HEADERS must be an alist of (NAME . VALUE) conses for dexador.
(defstruct (http-request (:constructor make-http-request))
  (:url "" :type string)
  (:body "" :type string)
  (:headers '() :type list)
  (:timeout 60 :type (integer 1 *)))

;;;; The transport.

;; dexador uses :content, :read-timeout, and :connect-timeout, and signals
;; HTTP-REQUEST-FAILED on 4xx/5xx (status via RESPONSE-STATUS).
(defparameter *request-deadline-factor* 5
  "The wall-clock deadline as a multiple of one socket timeout.")

(defvar *http-deadline-limit-seconds* nil
  "When set, cap each HTTP attempt at this many seconds.")

(defvar *http-retries-override* nil
  "When non-NIL, override the per-request HTTP retry count in POST-WITH-RETRIES.")

(defun http-request-deadline (request)
  (let ((seconds (* *request-deadline-factor* (http-request-timeout request))))
    (if *http-deadline-limit-seconds*
        (min seconds *http-deadline-limit-seconds*)
        seconds)))

(defparameter +http-response-limit+ (* 16 1024 1024)
  "The maximum response body size in bytes.")

(defparameter *http-request-function* #'dexador:request
  "The low-level HTTP request function, replaced in transport tests.")

(defun bounded-response-text (body limit)
  "Return BODY as UTF-8 text, rejecting bodies larger than LIMIT bytes."
  (labels ((check-size (size)
             (when (> size limit)
               (error 'enchiridion.errors:transport-error
                      :detail (format nil "HTTP response exceeds ~D bytes" limit)))))
    (typecase body
      (string
       (check-size (length (enchiridion.compat:encode-utf8 body)))
       body)
      ((vector (unsigned-byte 8))
       (check-size (length body))
       (enchiridion.compat:decode-utf8 body))
      (stream
       (unwind-protect
            (let* ((octets (make-array (1+ limit) :element-type '(unsigned-byte 8)))
                   (count (read-sequence octets body)))
              (check-size count)
              (enchiridion.compat:decode-utf8 (subseq octets 0 count)))
         (close body)))
      (t (error 'enchiridion.errors:transport-error
                :detail "HTTP response is not text or a binary stream")))))

(defun bounded-http-request (request &key (method :post)
                                         (body-limit +http-response-limit+))
  "Send REQUEST with an overall deadline and a bounded response body."
  (let ((seconds (http-request-deadline request)))
    (enchiridion.compat:with-deadline
        (seconds :on-timeout
                 (error 'enchiridion.errors:http-deadline-exceeded
                        :detail (format nil "no reply within ~A seconds" seconds)))
      (handler-bind
          ((dexador.error:http-request-failed
             (lambda (failure)
               (setf (slot-value failure 'dexador.error::body)
                     (bounded-response-text (dexador.error:response-body failure)
                                            body-limit)))))
        (multiple-value-bind (body status)
            (funcall *http-request-function* (http-request-url request)
                     :method method
                     :headers (http-request-headers request)
                     :content (http-request-body request)
                     :read-timeout (http-request-timeout request)
                     :connect-timeout (http-request-timeout request)
                     :want-stream t :force-binary t
                     :keep-alive nil :use-connection-pool nil :max-redirects 0)
          (let ((text (bounded-response-text body body-limit)))
            (when (and status (not (<= 200 status 299)))
              (error 'enchiridion.errors:transport-error
                     :status status :detail "HTTP endpoint did not return success"))
            text))))))

(declaim (ftype (function (http-request) string) http-post))

(defun http-post (request)
  "POST REQUEST and return the reply text."
  (bounded-http-request request))

(defparameter *http-post-function* #'http-post
  "The function POST-WITH-RETRIES uses to make one HTTP request. Bound in tests.")

(defparameter *retry-delay* 2
  "Base retry backoff in seconds (attempt N sleeps exponentially). Bound to 0 in tests.")

(defparameter +max-retry-delay+ 60
  "Maximum seconds slept between HTTP retry attempts.")

(defparameter *retry-sleep-function* #'sleep
  "Sleep function invoked between HTTP retry attempts. Bound in tests.")

(defun header-lookup (headers name)
  "Look up HTTP header NAME case-insensitively in hash-table or alist HEADERS."
  (cond
    ((hash-table-p headers)
     (or (gethash name headers)
         (gethash (string-downcase name) headers)
         (loop for key being the hash-keys of headers using (hash-value val)
               when (string-equal (string key) name)
                 return val)))
    ((listp headers)
     (cdr (assoc name headers :test #'string-equal)))
    (t nil)))

(declaim (ftype (function (t) (or null (integer 0 *))) retry-after-raw-seconds retry-after-seconds))

(defun retry-after-raw-seconds (headers)
  "Parse an unclamped integer Retry-After delay in seconds from HEADERS, or NIL."
  (let ((raw (header-lookup headers "retry-after")))
    (when (stringp raw)
      (let ((trimmed (string-trim '(#\Space #\Tab #\Newline #\Return) raw)))
        (when (and (plusp (length trimmed))
                   (every (lambda (ch) (char<= #\0 ch #\9)) trimmed))
          (parse-integer trimmed))))))

(defun retry-after-seconds (headers)
  "Parse an integer Retry-After delay from HEADERS, clamped to +MAX-RETRY-DELAY+."
  (let ((raw (retry-after-raw-seconds headers)))
    (when raw (min +max-retry-delay+ raw))))

(declaim (ftype (function ((integer 0 *) t t) (integer 0 *)) compute-retry-delay))

(defun compute-retry-delay (attempt status headers)
  "Compute retry sleep seconds using exponential backoff, 529 floor, and Retry-After."
  (if (zerop *retry-delay*)
      0
      (let* ((base (* *retry-delay* (expt 2 attempt)))
             (with-overload (if (eql status 529)
                                (max base (* 2 *retry-delay*))
                                base))
             (header-wait (or (retry-after-seconds headers) 0)))
        (max 0 (min +max-retry-delay+ (ceiling (max with-overload header-wait)))))))

(declaim (ftype (function (string) (or null string)) provider-error-message))

(defun provider-error-message (payload)
  "Extract a provider error message from JSON PAYLOAD, or return a fallback note
if non-JSON."
  (handler-case
      (let* ((parsed (parse-json payload))
             (error-object (getf parsed :error)))
        (cond
          ((and (listp error-object) (stringp (getf error-object :message)))
           (getf error-object :message))
          ((stringp (getf parsed :error_description))
           (getf parsed :error_description))
          ((stringp error-object) error-object)
          ;; AWS and GCP use top-level message/Message without an error wrapper.
          ((stringp (getf parsed :message)) (getf parsed :message))
          ((stringp (getf parsed :Message)) (getf parsed :Message))
          (t (string-right-trim '(#\Space #\Newline #\Return) (or payload "")))))
    (error () "the provider replied with something that is not JSON")))

(declaim (ftype (function (t) (or null string)) provider-error-code))

(defun provider-error-code (payload)
  "Extract a machine-readable error code or type from JSON PAYLOAD, or NIL."
  (when (stringp payload)
    (handler-case
        (let* ((parsed (parse-json payload))
               (error-object (getf parsed :error)))
          (cond
            ((and (listp error-object) (stringp (getf error-object :code)))
             (getf error-object :code))
            ((and (listp error-object) (stringp (getf error-object :type)))
             (getf error-object :type))
            ((and (listp error-object) (stringp (getf error-object :status)))
             (getf error-object :status))
            ((stringp (getf parsed :code)) (getf parsed :code))
            ((stringp (getf parsed :error)) (getf parsed :error))
            (t nil)))
      (error () nil))))

(declaim (ftype (function (t) boolean) quota-exhausted-code-p))

(defun quota-exhausted-code-p (code)
  "Return T when provider error CODE indicates an exhausted usage or quota window."
  (and (stringp code)
       (not (null (member (string-downcase code)
                          '("subscription_sharing_usage_limit_exceeded"
                            "subscription_sharing_usage_unavailable"
                            "insufficient_quota"
                            "quota_exceeded"
                            "resource_exhausted")
                          :test #'string=)))))

(declaim (ftype (function (function http-request (integer 0 *)) string)
                post-with-retries))

(defun post-with-retries (transport request retries)
  "Send REQUEST via TRANSPORT, retrying HTTP 429 and 5xx up to RETRIES times
with exponential backoff (*RETRY-DELAY* * 2^attempt, 529 floor, and Retry-After).
Each attempt has a wall-clock deadline; timeouts and other 4xx fail immediately."
  (let ((attempt 0)
        (retries (if (integerp *http-retries-override*)
                     (max 0 *http-retries-override*)
                     retries))
        (deadline (http-request-deadline request))
        (url (http-request-url request)))
    (loop
      (let ((started (get-internal-real-time)))
        (handler-case
            (let ((reply (enchiridion.compat:with-deadline
                             (deadline :on-timeout
                                       (progn
                                         (enchiridion.log:log-warn
                                          :llm "request timed out after ~As: ~A (attempt ~D)"
                                          deadline url (1+ attempt))
                                         (error 'enchiridion.errors:http-deadline-exceeded
                                                :detail (format nil "no reply within ~A seconds"
                                                                deadline))))
                           (funcall transport request))))
              (enchiridion.log:log-debug
               :llm "request ok (~Dms, attempt ~D): ~A"
               (round (* 1000 (- (get-internal-real-time) started))
                      internal-time-units-per-second)
               (1+ attempt) url)
              (return reply))
          (dexador.error:http-request-failed (failure)
            (let ((status (dexador.error:response-status failure)))
              (if (and (integerp status)
                       (or (= status 429) (>= status 500))
                       (< attempt retries))
                  (let ((delay (compute-retry-delay
                                attempt status
                                (ignore-errors (dexador.error:response-headers failure)))))
                    (incf attempt)
                    (enchiridion.log:log-warn
                     :llm "retrying ~A after HTTP ~D (attempt ~D/~D, wait ~As)"
                     url status attempt retries delay)
                    (when (plusp delay)
                      (funcall *retry-sleep-function* delay)))
                  (let* ((body (dexador.error:response-body failure))
                         (headers (ignore-errors (dexador.error:response-headers failure)))
                         (code (provider-error-code body))
                         (quota-p (quota-exhausted-code-p code))
                         (detail (format nil "~D after ~D attempt~:P: ~A"
                                         status
                                         (1+ attempt)
                                         (provider-error-message body))))
                    (enchiridion.log:log-warn :llm "request failed for ~A: ~A" url detail)
                    (if (or (eql status 429) (eql status 529) quota-p)
                        (error 'enchiridion.errors:rate-limit-error
                               :status status
                               :detail detail
                               :retry-after (retry-after-raw-seconds headers)
                               :quota-exhausted-p (or quota-p nil)
                               :provider-code code)
                        (error 'enchiridion.errors:transport-error
                               :status status
                               :detail detail)))))))))))

;;;; The one GET.

(defparameter +http-get-timeout+ 10
  "Seconds before one catalog or model-list request is abandoned.")

(defun http-get (url &key headers (timeout +http-get-timeout+))
  "GET URL and return the reply text."
  (bounded-http-request (make-http-request :url url :headers headers :timeout timeout)
                        :method :get))

(defparameter *http-get-function* #'http-get
  "HTTP GET function used by catalog and model listers. Bound in tests.")

(defun get-with-retries (request &optional (retries 2))
  "GET REQUEST through the shared deadline and retry policy."
  (post-with-retries
   (lambda (value)
     (bounded-response-text
      (funcall *http-get-function* (http-request-url value)
               :headers (http-request-headers value)
               :timeout (http-request-timeout value))
      +http-response-limit+))
   request retries))

