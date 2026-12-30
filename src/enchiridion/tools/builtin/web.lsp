;;;; web.lsp --- SSRF-guarded HTTP fetch, HTML cleanup, and DuckDuckGo search.

(in-package #:enchiridion.tools.builtin)

(defparameter *web-allow-private-network* :config
  "When :CONFIG, read :SANDBOX :ALLOW-PRIVATE-NETWORK from CONFIG; otherwise boolean.")

(defparameter *web-resolve-function* nil
  "Optional hostname resolver (HOST -> list of IP strings) used in tests.")

(defparameter *web-boundary-nonce-function* nil
  "Optional zero-argument function returning a boundary tag nonce string.")

(defparameter +web-timeout+ 20
  "Seconds before one web request is abandoned.")

(defun uri-host-for-address (address)
  "Format numeric ADDRESS for a URI host (bracketing IPv6 literals)."
  (let ((bare (string-trim "[]" address)))
    (if (find #\: bare)
        (format nil "[~A]" bare)
        bare)))

(defun pinned-socket-stream (uri address &key (timeout +web-timeout+))
  "Open a pinned TCP (and TLS for https) stream directly to ADDRESS with SO_RCVTIMEO."
  (let* ((connection (usocket:socket-connect (string-trim "[]" address) (quri:uri-port uri)
                                             :timeout timeout
                                             :element-type '(unsigned-byte 8)))
         (stream nil))
    (unwind-protect
         (progn
           (ignore-errors (setf (usocket:socket-option connection :receive-timeout) timeout))
           (setf stream
                 (if (string= "https" (quri:uri-scheme uri))
                     (dexador.backend.usocket::make-ssl-stream
                      (usocket:socket-stream connection) nil nil nil nil
                      (string-trim "[]" (quri:uri-host uri)) nil)
                     (usocket:socket-stream connection))))
      (unless stream (ignore-errors (usocket:socket-close connection))))))

(defun merged-web-headers (extra-headers &optional host-authority)
  (let ((headers (copy-list extra-headers)))
    (unless (assoc "accept-encoding" headers :test #'string-equal)
      (push (cons "Accept-Encoding" "identity") headers))
    (when (and host-authority (not (assoc "host" headers :test #'string-equal)))
      (push (cons "Host" host-authority) headers))
    headers))

(defun request-web-page (url &rest options &key address &allow-other-keys)
  "Connect only to ADDRESS when pinned, without changing HTTP Host or TLS identity."
  (let* ((opts (copy-list options))
         (extra-headers (getf opts :headers))
         (timeout (or (getf opts :read-timeout) +web-timeout+)))
    (remf opts :address)
    (remf opts :headers)
    (enchiridion.compat:with-deadline
        (timeout :on-timeout (error "Web request timed out after ~Ds." timeout))
      (if address
          (let* ((uri (quri:uri url))
                 (numeric-uri (quri:copy-uri uri :host (uri-host-for-address address)))
                 (stream (pinned-socket-stream uri address :timeout timeout))
                 (returned nil))
            (unwind-protect
                 (multiple-value-prog1
                     (apply #'dexador:get numeric-uri :stream stream :proxy nil :insecure nil
                            :headers (merged-web-headers extra-headers (quri:uri-authority uri))
                            opts)
                   (setf returned t))
              (when (and stream (not returned)) (ignore-errors (close stream :abort t)))))
          (apply #'dexador:get url :proxy nil :insecure nil
                 :headers (merged-web-headers extra-headers) opts)))))

(defparameter *web-get-function* #'request-web-page
  "The HTTP GET function; tests may substitute it without opening a socket.")

(defparameter +web-max-redirects+ 10
  "Maximum redirect hops followed for a single fetch.")

(defparameter +web-page-chars+ 7200
  "Characters per paginated fetch slice (leaves framing room inside +RESULT-CAP+).")

(defparameter +web-snapshot-ttl+ 900
  "Seconds a fetched page snapshot stays reusable for offset reads.")

(defparameter +web-snapshot-max-entries+ 32
  "Maximum cached page snapshots retained in memory.")

(defparameter +web-snapshot-max-chars+ (* 4 1024 1024)
  "Maximum cumulative characters kept across cached page snapshots.")

(defun web-allow-private-network-p ()
  "Return T when private/local network addresses are permitted for web fetches."
  (if (eq *web-allow-private-network* :config)
      (not (null (enchiridion:config-setting
                  (enchiridion:config) :sandbox :allow-private-network)))
      (not (null *web-allow-private-network*))))

(defun url-encode (text)
  "Return TEXT percent encoded as UTF-8."
  (with-output-to-string (stream)
    (loop for byte across (enchiridion.compat:encode-utf8 text)
          do (if (or (<= (char-code #\A) byte (char-code #\Z))
                     (<= (char-code #\a) byte (char-code #\z))
                     (<= (char-code #\0) byte (char-code #\9))
                     (member byte (map 'list #'char-code "-_.~")))
                 (write-char (code-char byte) stream)
                 (format stream "%~2,'0X" byte)))))

(defparameter +web-body-limit+ (* 2 1024 1024)
  "Maximum bytes read per HTTP fetch before truncating.")

(defun binary-octets-p (octets count)
  "Return T if a NUL byte appears in the first 1024 (or COUNT) bytes of OCTETS."
  (loop for index from 0 below (min count 1024)
        thereis (zerop (aref octets index))))

(defun octets-text (octets count truncated-p)
  "Return the first COUNT OCTETS as the text a fetch reports."
  (if (binary-octets-p octets count)
      (format nil "[binary content, ~:[~D~;more than ~D~] bytes, not shown]"
              truncated-p count)
      (format nil "~A~:[~;~%[truncated at ~D bytes]~]"
              (enchiridion.compat:decode-utf8-lenient (subseq octets 0 count))
              truncated-p count)))

(defun web-body-text (body)
  "Convert HTTP response BODY (stream, octet vector, or string) to bounded text.
Reads streams up to +WEB-BODY-LIMIT+ bytes and closes them."
  (typecase body
    (string body)
    ((vector (unsigned-byte 8))
     (let ((count (min (length body) +web-body-limit+)))
       (octets-text body count (> (length body) count))))
    (stream
     (unwind-protect
          (let* ((octets (make-array +web-body-limit+ :element-type '(unsigned-byte 8)))
                 (count (read-sequence octets body))
                 (truncated-p (and (= count +web-body-limit+)
                                   (not (eq :eof (read-byte body nil :eof))))))
            (octets-text octets count truncated-p))
       (ignore-errors (close body))))
    (t (princ-to-string body))))

;;;; SSRF address classification & URL validation.

(defun ascii-digit-p (character)
  "Return T when CHARACTER is an ASCII decimal digit."
  (char<= #\0 character #\9))

(defun ascii-hex-digit-p (character)
  "Return T when CHARACTER is an ASCII hexadecimal digit."
  (or (ascii-digit-p character)
      (char<= #\a character #\f)
      (char<= #\A character #\F)))

(defun parse-ipv4-octets (text)
  "Parse strict dotted-quad IPv4 TEXT into a list of 4 octets, or NIL."
  (when (and (stringp text) (= 3 (count #\. text)))
    (let ((parts (uiop:split-string text :separator "."))
          (octets '()))
      (when (= 4 (length parts))
        (dolist (part parts (nreverse octets))
          (when (or (zerop (length part))
                    (> (length part) 3)
                    (notevery #'ascii-digit-p part)
                    ;; Reject leading zeroes (octal ambiguity).
                    (and (> (length part) 1) (char= #\0 (char part 0))))
            (return-from parse-ipv4-octets nil))
          (let ((value (parse-integer part)))
            (when (> value 255)
              (return-from parse-ipv4-octets nil))
            (push value octets)))))))

(defun numeric-label-p (label)
  "Return T when LABEL is pure decimal digits or a 0x-prefixed hex integer."
  (and (plusp (length label))
       (or (every #'ascii-digit-p label)
           (and (>= (length label) 3)
                (or (uiop:string-prefix-p "0x" label)
                    (uiop:string-prefix-p "0X" label))
                (every #'ascii-hex-digit-p (subseq label 2))))))

(defun obfuscated-ipv4-host-p (host)
  "Return T when HOST looks like a non-canonical numeric/hex/octal IPv4 literal."
  (when (and (stringp host) (plusp (length host)) (not (parse-ipv4-octets host)))
    (let* ((trimmed (string-right-trim '(#\.) host))
           (labels (and (plusp (length trimmed))
                        (uiop:split-string trimmed :separator "."))))
      (and labels
           (every #'numeric-label-p labels)))))

(defun split-char (text delimiter)
  "Split TEXT on DELIMITER without dropping empty segments."
  (uiop:split-string text :separator (string delimiter)))

(defun parse-ipv6-groups (text)
  "Parse IPv6 literal TEXT (optionally bracketed, with %zone or embedded IPv4)
into a list of 8 16-bit integers, or NIL."
  (when (stringp text)
    (let ((s text))
      (when (and (>= (length s) 2)
                 (char= #\[ (char s 0))
                 (char= #\] (char s (1- (length s)))))
        (setf s (subseq s 1 (1- (length s)))))
      (let ((zone (position #\% s)))
        (when zone
          (setf s (subseq s 0 zone))))
      (when (zerop (length s))
        (return-from parse-ipv6-groups nil))
      (let* ((dc (search "::" s))
             (second-dc (and dc (search "::" s :start2 (+ dc 2)))))
        (when second-dc
          (return-from parse-ipv6-groups nil))
        (let* ((left-str (if dc (subseq s 0 dc) s))
               (right-str (if dc (subseq s (+ dc 2)) ""))
               (left-parts (if (zerop (length left-str)) '() (split-char left-str #\:)))
               (right-parts (if (zerop (length right-str)) '() (split-char right-str #\:))))
          ;; Reject leading/trailing single colon when not part of ::
          (when (or (some (lambda (p) (zerop (length p))) left-parts)
                    (some (lambda (p) (zerop (length p))) right-parts))
            (return-from parse-ipv6-groups nil))
          (flet ((parse-hex-group (part)
                   (when (and (<= 1 (length part) 4)
                              (every #'ascii-hex-digit-p part))
                     (parse-integer part :radix 16)))
                 (expand-tail (parts)
                   (if (and parts (find #\. (car (last parts))))
                       (let ((octets (parse-ipv4-octets (car (last parts)))))
                         (unless octets
                           (return-from parse-ipv6-groups nil))
                         (values (butlast parts)
                                 (list (+ (ash (first octets) 8) (second octets))
                                       (+ (ash (third octets) 8) (fourth octets)))))
                       (values parts '()))))
            (multiple-value-bind (tail-parts embedded-groups)
                (expand-tail (if dc right-parts left-parts))
              (when (and dc (null right-parts)
                         (some (lambda (p) (find #\. p)) left-parts))
                (return-from parse-ipv6-groups nil))
              (when (and (not dc)
                         (some (lambda (p) (find #\. p)) (butlast left-parts)))
                (return-from parse-ipv6-groups nil))
              (let ((left-raw (if dc left-parts tail-parts))
                    (right-raw (if dc tail-parts '()))
                    (left-nums '())
                    (right-nums '()))
                (dolist (p left-raw)
                  (let ((v (parse-hex-group p)))
                    (unless v (return-from parse-ipv6-groups nil))
                    (push v left-nums)))
                (dolist (p right-raw)
                  (let ((v (parse-hex-group p)))
                    (unless v (return-from parse-ipv6-groups nil))
                    (push v right-nums)))
                (setf left-nums (nreverse left-nums)
                      right-nums (append (nreverse right-nums) embedded-groups))
                (let ((total (+ (length left-nums) (length right-nums))))
                  (if dc
                      (when (< total 8)
                        (append left-nums
                                (make-list (- 8 total) :initial-element 0)
                                right-nums))
                      (when (= total 8)
                        (append left-nums right-nums))))))))))))

(defun ipv4-public-octets-p (octets)
  "Return T when 4-octet IPv4 list OCTETS is a globally routable public address."
  (destructuring-bind (a b c d) octets
    (not (or (= a 0)                                     ; 0.0.0.0/8
             (= a 10)                                    ; 10.0.0.0/8
             (and (= a 100) (<= 64 b 127))               ; 100.64.0.0/10 (CGNAT/Tailscale)
             (= a 127)                                   ; 127.0.0.0/8 (loopback)
             (and (= a 168) (= b 63) (= c 129) (= d 16)) ; 168.63.129.16/32 (Azure)
             (and (= a 169) (= b 254))                   ; 169.254.0.0/16 (link-local/metadata)
             (and (= a 172) (<= 16 b 31))                ; 172.16.0.0/12
             (and (= a 192) (= b 0) (= c 0))             ; 192.0.0.0/24
             (and (= a 192) (= b 0) (= c 2))             ; 192.0.2.0/24
             (and (= a 192) (= b 168))                   ; 192.168.0.0/16
             (and (= a 198) (<= 18 b 19))                ; 198.18.0.0/15
             (and (= a 198) (= b 51) (= c 100))          ; 198.51.100.0/24
             (and (= a 203) (= b 0) (= c 113))           ; 203.0.113.0/24
             (>= a 224)))))                              ; 224.0.0.0/4 & 240.0.0.0/4

(defun ipv6-public-groups-p (groups)
  "Return T when 8-group IPv6 list GROUPS is a globally routable public address."
  (destructuring-bind (g0 g1 g2 g3 g4 g5 g6 g7) groups
    (if (or (and (= g0 0) (= g1 0) (= g2 0) (= g3 0) (= g4 0) (= g5 #xffff))       ; ::ffff:0:0/96
            (and (= g0 0) (= g1 0) (= g2 0) (= g3 0) (= g4 #xffff) (= g5 0))       ; ::ffff:0:0:0/96
            (and (= g0 #x0064) (= g1 #xff9b) (= g2 0) (= g3 0) (= g4 0) (= g5 0))) ; 64:ff9b::/96
        (ipv4-public-octets-p
         (list (ash g6 -8) (logand g6 #xff) (ash g7 -8) (logand g7 #xff)))
        (not (or (and (= g0 0) (= g1 0) (= g2 0) (= g3 0) (= g4 0) (= g5 0)) ; ::/96 (incl. ::1)
                 (and (= g0 #x0064) (= g1 #xff9b) (= g2 1))                   ; 64:ff9b:1::/48
                 (and (= g0 #x0100) (= g1 0) (= g2 0) (= g3 0))               ; 100::/64
                 (and (= g0 #x2001) (< g1 #x0200))                            ; 2001::/23 (Teredo)
                 (and (= g0 #x2001) (= g1 #x0db8))                            ; 2001:db8::/32 (doc)
                 (= g0 #x2002)                                                 ; 2002::/16 (6to4)
                 (= (logand g0 #xfe00) #xfc00)                                ; fc00::/7 (ULA)
                 (= (logand g0 #xffc0) #xfe80)                                ; fe80::/10 (link-local)
                 (= (logand g0 #xffc0) #xfec0)                                ; fec0::/10 (site-local)
                 (= (logand g0 #xff00) #xff00))))))                           ; ff00::/8 (multicast)

(declaim (ftype (function (t) boolean) public-ip-p))

(defun public-ip-p (address)
  "Return T when ADDRESS is a valid IPv4 or IPv6 address on the public internet."
  (when (stringp address)
    (let* ((trimmed (string-trim '(#\Space #\Tab) address))
           (octets (parse-ipv4-octets trimmed)))
      (if octets
          (ipv4-public-octets-p octets)
          (let ((groups (parse-ipv6-groups trimmed)))
            (and groups (ipv6-public-groups-p groups)))))))

(defun http-scheme-prefix-length (url)
  "Return 7 for http://, 8 for https:// (case-insensitive), or NIL."
  (cond
    ((and (>= (length url) 8) (string-equal "https://" url :end2 8)) 8)
    ((and (>= (length url) 7) (string-equal "http://" url :end2 7)) 7)
    (t nil)))

(defun control-or-backslash-char-p (ch)
  "Return T when CH is an ASCII control character or backslash."
  (let ((code (char-code ch)))
    (or (< code 32) (= code 127) (char= ch #\\))))

(defun extract-url-authority (url)
  "Return the authority substring (after scheme:// up to /, ?, or #) and path tail.
Rejects URLs containing control characters or backslashes."
  (let ((start (http-scheme-prefix-length url)))
    (when (and start (not (some #'control-or-backslash-char-p url)))
      (let* ((end (or (position-if (lambda (ch) (member ch '(#\/ #\? #\#)))
                                   url :start start)
                      (length url)))
             (authority (subseq url start end)))
        (unless (some (lambda (ch) (char= ch #\Space)) authority)
          (values authority
                  (subseq url 0 start)
                  (subseq url end)))))))

(defun normalize-quri-host (host)
  "Strip optional IPv6 brackets and trailing dots from a quri host string."
  (when (and (stringp host) (plusp (length host)))
    (let ((unbracketed (if (and (>= (length host) 2)
                                (char= #\[ (char host 0))
                                (char= #\] (char host (1- (length host)))))
                           (subseq host 1 (1- (length host)))
                           host)))
      (string-right-trim '(#\.) unbracketed))))

(defun extract-url-host (url)
  "Extract the bare host (without userinfo, brackets, or port) from URL.
Cross-checks against QURI:URI so URL parsing cannot diverge from Dexador."
  (let ((authority (extract-url-authority url)))
    (when (and authority (plusp (length authority)))
      (let* ((first-at (position #\@ authority))
             (last-at (position #\@ authority :from-end t)))
        (when (eql first-at last-at)
          (let ((hostport (if last-at (subseq authority (1+ last-at)) authority)))
            (when (plusp (length hostport))
              (let ((host
                      (if (char= #\[ (char hostport 0))
                          (let ((close (position #\] hostport)))
                            (when (and close
                                       (or (= (1+ close) (length hostport))
                                           (and (< (+ close 2) (length hostport))
                                                (char= #\: (char hostport (1+ close)))
                                                (every #'ascii-digit-p
                                                       (subseq hostport (+ close 2))))))
                              (subseq hostport 1 close)))
                          (unless (or (find #\[ hostport) (find #\] hostport))
                            (let ((colon (position #\: hostport))
                                  (last-colon (position #\: hostport :from-end t)))
                              (when (eql colon last-colon)
                                (if colon
                                    (when (and (< (1+ colon) (length hostport))
                                               (every #'ascii-digit-p
                                                      (subseq hostport (1+ colon))))
                                      (subseq hostport 0 colon))
                                    hostport)))))))
                (when (and host (plusp (length host)))
                  (let* ((trimmed (string-right-trim '(#\.) host))
                         (parsed (ignore-errors (quri:uri url)))
                         (quri-scheme (and parsed (quri:uri-scheme parsed)))
                         (quri-host (and parsed (normalize-quri-host (quri:uri-host parsed)))))
                    (when (and (plusp (length trimmed))
                               (stringp quri-scheme)
                               (or (string-equal quri-scheme "http")
                                   (string-equal quri-scheme "https"))
                               quri-host
                               (string-equal trimmed quri-host))
                      trimmed)))))))))))

(defun format-resolved-host (entry)
  "Convert a usocket host entry (octet vector or string) to an IP string."
  (typecase entry
    (string entry)
    (vector
     (case (length entry)
       (4 (format nil "~D.~D.~D.~D"
                  (aref entry 0) (aref entry 1) (aref entry 2) (aref entry 3)))
       (16 (format nil "~{~(~X~)~^:~}"
                   (loop for i from 0 below 16 by 2
                         collect (+ (ash (aref entry i) 8) (aref entry (1+ i))))))
       (t nil)))
    (t nil)))

(defun resolve-system-host-addresses (host)
  "Resolve HOST to all IPv4 and IPv6 IP strings via the OS resolver.
On SBCL, collects both IPv4 and IPv6 host-ent values from SB-BSD-SOCKETS:GET-HOST-BY-NAME,
falling back to USOCKET:GET-HOSTS-BY-NAME."
  (let ((entries
          #+sbcl
          (let ((pkg (find-package "SB-BSD-SOCKETS")))
            (if pkg
                (let ((get-host (find-symbol "GET-HOST-BY-NAME" pkg))
                      (get-addrs (find-symbol "HOST-ENT-ADDRESSES" pkg)))
                  (if (and get-host (fboundp get-host) get-addrs (fboundp get-addrs))
                      (loop for ent in (multiple-value-list (funcall get-host host))
                            when ent
                              append (alexandria:ensure-list (funcall get-addrs ent)))
                      (alexandria:ensure-list (usocket:get-hosts-by-name host))))
                (alexandria:ensure-list (usocket:get-hosts-by-name host))))
          #-sbcl
          (alexandria:ensure-list (usocket:get-hosts-by-name host))))
    (remove-duplicates
     (remove nil (mapcar #'format-resolved-host entries))
     :test #'string=)))

(defun resolve-host-addresses (host)
  "Resolve HOST to a list of IP strings, or :SKIP-DNS when mocked without a resolver."
  (cond
    (*web-resolve-function*
     (remove nil (mapcar #'format-resolved-host
                         (alexandria:ensure-list
                          (funcall *web-resolve-function* host)))))
    ((eq *web-get-function* #'request-web-page)
     (handler-case
         (resolve-system-host-addresses host)
       (error (condition)
         (error 'enchiridion.errors:tool-error
                :tool "web"
                :detail (format nil "Could not resolve host ~A: ~A"
                                host condition)))))
    (t :skip-dns)))

(defun refuse-private-url (reason)
  "Signal a web TOOL-ERROR refusing a non-public URL."
  (error 'enchiridion.errors:tool-error
         :tool "web"
         :detail (format nil "~A Set :allow-private-network t under :sandbox in config.lsp to permit local/private fetches."
                         reason)))

(declaim (ftype (function (string) t) check-url-allowed))

(defun check-url-allowed (url)
  "Validate URL and return the checked numeric destination, or NIL when unpinned."
  (let ((host (extract-url-host url)))
    (unless (and host (plusp (length host)))
      (error 'enchiridion.errors:schema-error
             :detail "url must include a valid http:// or https:// host."))
    (unless (web-allow-private-network-p)
      (when (or (string-equal host "localhost")
                (uiop:string-suffix-p (string-downcase host) ".localhost")
                (obfuscated-ipv4-host-p host))
        (refuse-private-url (format nil "Refused private or local host ~A." host)))
      (let ((addresses (if (or (parse-ipv4-octets host) (parse-ipv6-groups host))
                           (list host)
                           (resolve-host-addresses host))))
        (unless (eq addresses :skip-dns)
          (unless addresses
            (refuse-private-url (format nil "Host ~A resolved to no addresses." host)))
          (dolist (address addresses)
            (unless (public-ip-p address)
              (refuse-private-url
               (format nil "Host ~A resolved to non-public address ~A." host address))))
          (or (find-if #'parse-ipv4-octets addresses) (first addresses)))))))

;;;; HTTP transport & manual redirect loop.

(defun header-value (headers name)
  "Look up HTTP header NAME case-insensitively from hash-table or alist HEADERS."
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

(defun resolve-redirect-url (base-url location)
  "Resolve redirect target LOCATION relative to BASE-URL."
  (let ((loc (string-trim '(#\Space #\Tab #\Newline #\Return) (or location ""))))
    (cond
      ((zerop (length loc))
       (error 'enchiridion.errors:tool-error
              :tool "web" :detail "Redirect response carried an empty Location header."))
      ((http-scheme-prefix-length loc) loc)
      ((search "://" loc)
       (error 'enchiridion.errors:tool-error
              :tool "web"
              :detail (format nil "Refused redirect to unsupported scheme: ~A" loc)))
      (t
       (multiple-value-bind (authority scheme tail) (extract-url-authority base-url)
         (declare (ignore tail))
         (unless (and authority scheme)
           (error 'enchiridion.errors:tool-error
                  :tool "web"
                  :detail (format nil "Cannot resolve redirect from malformed base URL: ~A"
                                  base-url)))
         (let* ((base-no-frag (let ((hash (position #\# base-url)))
                                (if hash (subseq base-url 0 hash) base-url)))
                (base-no-query (let ((q (position #\? base-no-frag)))
                                 (if q (subseq base-no-frag 0 q) base-no-frag))))
           (cond
             ((uiop:string-prefix-p "//" loc)
              (concatenate 'string scheme (subseq loc 2)))
             ((char= #\/ (char loc 0))
              (concatenate 'string scheme authority loc))
             ((char= #\? (char loc 0))
              (concatenate 'string base-no-query loc))
             ((char= #\# (char loc 0))
              (concatenate 'string base-no-frag loc))
             (t
              (let* ((base-path-start (+ (length scheme) (length authority)))
                     (slash (position #\/ base-no-query :from-end t :start base-path-start)))
                (if slash
                    (concatenate 'string (subseq base-no-query 0 (1+ slash)) loc)
                    (concatenate 'string scheme authority "/" loc)))))))))))

(defun close-if-stream (value)
  "Best-effort close when VALUE is an open stream."
  (when (streamp value)
    (ignore-errors (close value))))

(defun web-get (url &key (address (check-url-allowed url)))
  "Return (VALUES text content-type final-url) for URL, validating every redirect hop."
  (let ((current-url url)
        (hops 0))
    (loop
      (when (plusp hops)
        (setf address (check-url-allowed current-url)))
      (handler-case
          (multiple-value-bind (body status headers)
              (funcall *web-get-function* current-url
                       :address address
                       :read-timeout +web-timeout+
                       :connect-timeout +web-timeout+
                       :want-stream t
                       :force-binary t
                       :max-redirects 0
                       :use-connection-pool nil
                       :keep-alive nil
                       :headers '(("Accept-Encoding" . "identity")))
            (if (and (integerp status) (member status '(301 302 303 307 308)))
                (progn
                  (close-if-stream body)
                  (when (>= hops +web-max-redirects+)
                    (error 'enchiridion.errors:tool-error
                           :tool "web"
                           :detail (format nil "Too many redirects (> ~D)." +web-max-redirects+)))
                  (let ((location (header-value headers "location")))
                    (unless (and (stringp location) (plusp (length location)))
                      (error 'enchiridion.errors:tool-error
                             :tool "web"
                             :detail (format nil "HTTP ~D without Location header." status)))
                    (incf hops)
                    (setf current-url (resolve-redirect-url current-url location))))
                (return (values (web-body-text body)
                                (header-value headers "content-type")
                                current-url))))
        (enchiridion.errors:enchiridion-error (condition)
          (error condition))
        (dexador.error:http-request-failed (failure)
          (let ((status (dexador.error:response-status failure))
                (headers (ignore-errors (dexador.error:response-headers failure)))
                (body (dexador.error:response-body failure)))
            (if (and (integerp status) (member status '(301 302 303 307 308)))
                (progn
                  (close-if-stream body)
                  (when (>= hops +web-max-redirects+)
                    (error 'enchiridion.errors:tool-error
                           :tool "web"
                           :detail (format nil "Too many redirects (> ~D)." +web-max-redirects+)))
                  (let ((location (header-value headers "location")))
                    (unless (and (stringp location) (plusp (length location)))
                      (error 'enchiridion.errors:tool-error
                             :tool "web"
                             :detail (format nil "HTTP ~D without Location header." status)))
                    (incf hops)
                    (setf current-url (resolve-redirect-url current-url location))))
                (error 'enchiridion.errors:tool-error
                       :tool "web"
                       :detail (format nil "HTTP ~A: ~A"
                                       status
                                       (if (or (stringp body) (typep body '(vector (unsigned-byte 8))))
                                           (let ((text (web-body-text body)))
                                             (subseq text 0 (min 2000 (length text))))
                                           (progn (close-if-stream body) "")))))))
        (error (condition)
          (error 'enchiridion.errors:tool-error
                 :tool "web" :detail (princ-to-string condition)))))))

;;;; HTML cleanup & entity decoding.

(defparameter +void-html-tags+
  '("area" "base" "br" "col" "embed" "hr" "img" "input" "link"
    "meta" "param" "source" "track" "wbr")
  "HTML void elements that never carry a closing tag.")

(defparameter +hidden-style-scanner+
  (cl-ppcre:create-scanner
   "(?:^|;|\\s)(?:display\\s*:\\s*none|visibility\\s*:\\s*(?:hidden|collapse))(?:\\s|;|!|$)"
   :case-insensitive-mode t)
  "Matches CSS declarations hiding element content from visual readers.")

(defparameter +html-comment-scanner+
  (cl-ppcre:create-scanner "<!--.*?-->" :single-line-mode t))

(defparameter +noncontent-block-scanners+
  (mapcar (lambda (tag)
            (cl-ppcre:create-scanner
             (format nil "<~A\\b[^>]*>.*?</~A\\s*>" tag tag)
             :case-insensitive-mode t :single-line-mode t))
          '("script" "style" "noscript" "template" "svg")))

(defparameter +block-tag-scanner+
  (cl-ppcre:create-scanner
   "</?(?:p|div|br|li|h[1-6]|tr|blockquote|pre|hr|section|article|header|footer|aside|main|nav|table|ul|ol)\\b[^>]*>"
   :case-insensitive-mode t))

(defparameter +any-tag-scanner+
  (cl-ppcre:create-scanner "<[^>]*>" :single-line-mode t))

(defparameter +entity-scanner+
  (cl-ppcre:create-scanner "&(#x[0-9a-fA-F]+|#[0-9]+|[a-zA-Z]+);"))

(defparameter +script-tag-scanner+
  (cl-ppcre:create-scanner "<script\\b" :case-insensitive-mode t))

(defparameter +html-start-scanner+
  (cl-ppcre:create-scanner "^\\s*(?:<!doctype\\s+html|<html\\b)" :case-insensitive-mode t))

(defun html-content-p (text content-type)
  "Return T when CONTENT-TYPE or TEXT head indicates HTML."
  (or (and (stringp content-type)
           (or (search "text/html" (string-downcase content-type))
               (search "application/xhtml+xml" (string-downcase content-type))))
      (and (stringp text) (not (null (cl-ppcre:scan +html-start-scanner+ text))))))

(defun alpha-negate-alnum-p (ch)
  "Return T for ASCII tag name characters."
  (or (char<= #\a ch #\z)
      (char<= #\A ch #\Z)
      (char<= #\0 ch #\9)
      (char= #\- ch)))

(defun html-whitespace-p (ch)
  "Return T when CH is ASCII HTML whitespace."
  (not (null (member ch '(#\Space #\Tab #\Newline #\Return #\Page)))))

(defun parse-html-attributes (attrs)
  "Parse HTML tag attribute string ATTRS into an alist of (downcase-name . value-or-nil)."
  (let ((len (length attrs))
        (pos 0)
        (result '()))
    (loop
      (loop while (and (< pos len)
                       (or (html-whitespace-p (char attrs pos))
                           (char= #\/ (char attrs pos))))
            do (incf pos))
      (when (>= pos len)
        (return (nreverse result)))
      (let ((name-start pos))
        (loop while (and (< pos len)
                         (not (html-whitespace-p (char attrs pos)))
                         (not (member (char attrs pos) '(#\= #\/))))
              do (incf pos))
        (let ((name (string-downcase (subseq attrs name-start pos))))
          (loop while (and (< pos len) (html-whitespace-p (char attrs pos)))
                do (incf pos))
          (if (and (< pos len) (char= #\= (char attrs pos)))
              (progn
                (incf pos)
                (loop while (and (< pos len) (html-whitespace-p (char attrs pos)))
                      do (incf pos))
                (let ((value
                        (cond
                          ((>= pos len) "")
                          ((member (char attrs pos) '(#\" #\'))
                           (let* ((quote (char attrs pos))
                                  (val-start (1+ pos))
                                  (val-end (or (position quote attrs :start val-start) len)))
                             (setf pos (if (< val-end len) (1+ val-end) len))
                             (subseq attrs val-start val-end)))
                          (t
                           (let ((val-start pos))
                             (loop while (and (< pos len)
                                              (not (html-whitespace-p (char attrs pos))))
                                   do (incf pos))
                             (subseq attrs val-start pos))))))
                  (when (plusp (length name))
                    (push (cons name value) result))))
              (when (plusp (length name))
                (push (cons name nil) result))))))))

(defun hidden-attributes-p (attrs)
  "Return T when parsed HTML attribute string ATTRS marks an element hidden."
  (loop for (name . value) in (parse-html-attributes attrs)
        thereis (or (string= name "hidden")
                    (and (string= name "aria-hidden")
                         (stringp value)
                         (string-equal "true"
                                       (string-trim '(#\Space #\Tab #\Newline #\Return) value)))
                    (and (string= name "style")
                         (stringp value)
                         (not (null (cl-ppcre:scan +hidden-style-scanner+ value)))))))

(defun find-tag-close (html start)
  "Return the index of the closing > for a tag starting at START, respecting quotes."
  (let ((len (length html))
        (quote nil))
    (loop for i from (1+ start) below len
          for ch = (char html i)
          do (cond
               (quote
                (when (char= ch quote)
                  (setf quote nil)))
               ((or (char= ch #\") (char= ch #\'))
                (setf quote ch))
               ((char= ch #\>)
                (return i))))))

(defun tag-boundary-at (html start)
  "If HTML has a tag at START, return (VALUES end closing-p tag-name attrs self-closing-p)."
  (when (and (< (1+ start) (length html)) (char= #\< (char html start)))
    (let ((close (find-tag-close html start)))
      (when close
        (let* ((closing-p (char= #\/ (char html (1+ start))))
               (name-start (if closing-p (+ start 2) (1+ start)))
               (name-end (loop for i from name-start below close
                               for ch = (char html i)
                               while (alpha-negate-alnum-p ch)
                               finally (return i)))
               (tag-name (string-downcase (subseq html name-start name-end))))
          (when (plusp (length tag-name))
            (let* ((self-closing-p (and (not closing-p)
                                        (>= (1- close) name-end)
                                        (char= #\/ (char html (1- close)))))
                   (attrs-end (if self-closing-p (1- close) close))
                   (attrs (if (< name-end attrs-end)
                              (subseq html name-end attrs-end)
                              "")))
              (values (1+ close) closing-p tag-name attrs self-closing-p))))))))

(defun matching-closing-tag-end (html tag-name start)
  "Return the index right after the matching closing tag for TAG-NAME starting at START,
or NIL if no matching closing tag exists before EOF."
  (let ((pos start)
        (len (length html))
        (depth 1))
    (loop while (< pos len)
          do (let ((lt (position #\< html :start pos)))
               (unless lt
                 (return nil))
               (multiple-value-bind (end closing-p inner-name attrs self-closing-p)
                   (tag-boundary-at html lt)
                 (declare (ignore attrs))
                 (if (null end)
                     (setf pos (1+ lt))
                     (progn
                       (when (string= inner-name tag-name)
                         (if closing-p
                             (progn
                               (decf depth)
                               (when (<= depth 0)
                                 (return end)))
                             (unless (or self-closing-p
                                         (member inner-name +void-html-tags+ :test #'string=))
                               (incf depth))))
                       (setf pos end))))))))

(defun strip-hidden-elements (html)
  "Remove elements marked hidden, aria-hidden=true, or display:none / visibility:hidden.
Unclosed hidden opening tags drop only the tag itself rather than swallowing the document."
  (with-output-to-string (out)
    (let ((pos 0)
          (len (length html)))
      (loop while (< pos len)
            do (let ((lt (position #\< html :start pos)))
                 (unless lt
                   (write-string html out :start pos :end len)
                   (return))
                 (when (> lt pos)
                   (write-string html out :start pos :end lt))
                 (multiple-value-bind (end closing-p tag-name attrs self-closing-p)
                     (tag-boundary-at html lt)
                   (if (null end)
                       (progn
                         (write-char #\< out)
                         (setf pos (1+ lt)))
                       (if (and (not closing-p) (hidden-attributes-p attrs))
                           (if (or self-closing-p
                                   (member tag-name +void-html-tags+ :test #'string=))
                               (setf pos end)
                               (let ((close-end (matching-closing-tag-end html tag-name end)))
                                 (setf pos (or close-end end))))
                           (progn
                             (write-string html out :start lt :end end)
                             (setf pos end))))))))))

(defun decode-html-entities (text)
  "Decode common named and numeric HTML entities in TEXT."
  (cl-ppcre:regex-replace-all
   +entity-scanner+ text
   (lambda (target start end match-start match-end reg-starts reg-ends)
     (declare (ignore start end match-start match-end))
     (let ((entity (subseq target (aref reg-starts 0) (aref reg-ends 0))))
       (cond
         ((string-equal entity "amp") "&")
         ((string-equal entity "lt") "<")
         ((string-equal entity "gt") ">")
         ((string-equal entity "quot") "\"")
         ((string-equal entity "apos") "'")
         ((string-equal entity "nbsp") " ")
         ((uiop:string-prefix-p "#x" (string-downcase entity))
          (let ((code (ignore-errors (parse-integer (subseq entity 2) :radix 16))))
            (if (and code (< 0 code #x110000) (not (<= #xd800 code #xdfff)))
                (string (code-char code))
                (subseq target (1- (aref reg-starts 0)) (1+ (aref reg-ends 0))))))
         ((char= #\# (char entity 0))
          (let ((code (ignore-errors (parse-integer (subseq entity 1)))))
            (if (and code (< 0 code #x110000) (not (<= #xd800 code #xdfff)))
                (string (code-char code))
                (subseq target (1- (aref reg-starts 0)) (1+ (aref reg-ends 0))))))
         (t (format nil "&~A;" entity)))))))

(defun normalize-whitespace-lines (text)
  "Trim each line and collapse runs of blank lines to at most one empty line."
  (let ((lines '())
        (blank-run 0))
    (dolist (raw-line (uiop:split-string text :separator '(#\Newline #\Return)))
      (let ((trimmed (string-trim '(#\Space #\Tab) raw-line)))
        (if (zerop (length trimmed))
            (when (and lines (< blank-run 1))
              (incf blank-run)
              (push "" lines))
            (progn
              (setf blank-run 0)
              (push trimmed lines)))))
    (string-trim '(#\Newline #\Space #\Tab)
                 (format nil "~{~A~^~%~}" (nreverse lines)))))

(declaim (ftype (function (string) string) html-to-text))

(defun html-to-text (html)
  "Convert HTML to readable plain text, stripping scripts, styles, and hidden elements."
  (let* ((had-script (not (null (cl-ppcre:scan +script-tag-scanner+ html))))
         (text (cl-ppcre:regex-replace-all +html-comment-scanner+ html "")))
    (dolist (scanner +noncontent-block-scanners+)
      (setf text (cl-ppcre:regex-replace-all scanner text "")))
    (setf text (strip-hidden-elements text))
    (setf text (cl-ppcre:regex-replace-all +block-tag-scanner+ text (string #\Newline)))
    (setf text (cl-ppcre:regex-replace-all +any-tag-scanner+ text ""))
    (setf text (normalize-whitespace-lines (decode-html-entities text)))
    (if (and had-script (> (length html) 2000) (< (length text) 200))
        (format nil "~A~:[~;~%~%~][note: page has little static text and may require JavaScript]"
                text (plusp (length text)))
        text)))

;;;; Snapshot cache & boundary framing.

(defstruct (web-snapshot (:constructor %make-web-snapshot))
  (url "" :type string)
  (final-url "" :type string)
  (text "" :type string)
  (fetched-at 0 :type integer))

(defparameter *web-snapshot-lock* (bordeaux-threads:make-lock "web snapshots"))
(defvar *web-snapshots* '())

(defun prune-snapshots-locked (now)
  "Remove expired snapshots from *WEB-SNAPSHOTS*; caller holds *WEB-SNAPSHOT-LOCK*."
  (setf *web-snapshots*
        (remove-if (lambda (snap)
                     (> (- now (web-snapshot-fetched-at snap)) +web-snapshot-ttl+))
                   *web-snapshots*)))

(defun snapshot-get (url &optional (now (get-universal-time)))
  "Return (VALUES text final-url) for URL if present and fresh, else NIL."
  (bordeaux-threads:with-lock-held (*web-snapshot-lock*)
    (prune-snapshots-locked now)
    (let ((found (find url *web-snapshots* :key #'web-snapshot-url :test #'string=)))
      (when found
        (values (web-snapshot-text found)
                (if (plusp (length (web-snapshot-final-url found)))
                    (web-snapshot-final-url found)
                    (web-snapshot-url found)))))))

(defun snapshot-put (url text &optional (now (get-universal-time)) (final-url url))
  "Store TEXT and FINAL-URL for URL in *WEB-SNAPSHOTS*, enforcing count and byte budgets."
  (when (<= (length text) +web-snapshot-max-chars+)
    (bordeaux-threads:with-lock-held (*web-snapshot-lock*)
      (prune-snapshots-locked now)
      (setf *web-snapshots*
            (cons (%make-web-snapshot :url url
                                      :final-url (or final-url url)
                                      :text text
                                      :fetched-at now)
                  (remove url *web-snapshots* :key #'web-snapshot-url :test #'string=)))
      (loop while (or (> (length *web-snapshots*) +web-snapshot-max-entries+)
                      (> (loop for s in *web-snapshots* sum (length (web-snapshot-text s)))
                         +web-snapshot-max-chars+))
            do (setf *web-snapshots* (butlast *web-snapshots*))))))

(defun clear-web-snapshots ()
  "Clear the in-memory web snapshot cache (used by tests)."
  (bordeaux-threads:with-lock-held (*web-snapshot-lock*)
    (setf *web-snapshots* '()))
  nil)

(defun shown-url (url)
  "Sanitize URL into a single-line bounded label for tool output."
  (let ((clean (map 'string (lambda (ch)
                              (let ((code (char-code ch)))
                                (if (or (< code 32) (= code 127)) #\Space ch)))
                    url)))
    (if (<= (length clean) 300)
        clean
        (concatenate 'string (subseq clean 0 297) "..."))))

(defun boundary-nonce ()
  "Return a per-call nonce string for wrapping untrusted fetched content."
  (if *web-boundary-nonce-function*
      (funcall *web-boundary-nonce-function*)
      (ironclad:byte-array-to-hex-string (ironclad:random-data 16))))

;;;; Search & paginated fetch entry points.

(defun web-search (query limit)
  "Return up to LIMIT DuckDuckGo related topics for QUERY."
  (let* ((url (format nil "https://api.duckduckgo.com/?q=~A&format=json&no_html=1&skip_disambig=1"
                      (url-encode query)))
         (data (enchiridion.llm:parse-json (web-get url)))
         (results '()))
    (labels ((collect (topics)
               (dolist (topic topics)
                 (when (listp topic)
                   (let ((nested (getf topic :topics)))
                     (if nested
                         (collect nested)
                         (let ((text (getf topic :text))
                               (url (getf topic :firsturl)))
                           (when (and text url)
                             (push (format nil "~A - ~A" text url) results)))))))))
      ;; The abstract is the direct answer, so it leads.
      (let ((abstract (getf data :abstracttext))
            (abstract-url (getf data :abstracturl)))
        (when (and abstract abstract-url)
          (push (format nil "~A - ~A" abstract abstract-url) results)))
      (collect (getf data :relatedtopics)))
    ;; Restore arrival order before applying LIMIT.
    (let* ((ordered (nreverse results))
           (limited (subseq ordered 0 (min (length ordered) limit))))
      (cap-result (if limited
                      (format nil "~{~A~^~%~}" limited)
                      "no results")))))

(defun fetch-normalized-document (url address)
  "Fetch URL via WEB-GET and normalize HTML to plain text."
  (multiple-value-bind (text content-type final-url)
      (web-get url :address address)
    (let ((normalized (if (html-content-p text content-type)
                          (html-to-text text)
                          text)))
      (values normalized (or final-url url)))))

(declaim (ftype (function (t) string) web-fetch))

(defun web-fetch (args)
  "Fetch URL (with optional OFFSET pagination), or search for QUERY when ACTION is search."
  (let* ((action (string-downcase (or (argument args "action") "fetch")))
         (limit (or (argument args "limit") 10))
         (offset (or (argument args "offset") 0)))
    (unless (and (integerp limit) (plusp limit))
      (error 'enchiridion.errors:schema-error
             :detail "limit must be a positive integer."))
    (unless (and (integerp offset) (>= offset 0))
      (error 'enchiridion.errors:schema-error
             :detail "offset must be a non-negative integer."))
    (cond
      ((string= action "fetch")
       (let ((url (argument args "url")))
         (unless (and (stringp url) (http-scheme-prefix-length url))
           (error 'enchiridion.errors:schema-error
                  :detail "url must start with http:// or https://."))
         (let ((address (check-url-allowed url))
               (stale-note "")
               (doc nil)
               (display-url url))
           (if (plusp offset)
               (multiple-value-bind (cached cached-final-url) (snapshot-get url)
                 (if cached
                     (setf doc cached
                           display-url (or cached-final-url url))
                     (multiple-value-bind (fresh final-url)
                         (fetch-normalized-document url address)
                       (setf doc fresh
                             display-url final-url
                             stale-note "; cached copy expired, parts may not align")
                       (snapshot-put url fresh (get-universal-time) final-url))))
               (multiple-value-bind (fresh final-url)
                   (fetch-normalized-document url address)
                 (setf doc fresh
                       display-url final-url)
                 (snapshot-put url fresh (get-universal-time) final-url)))
           (let* ((total (length doc))
                  (start (min offset total))
                  (end (min total (+ start +web-page-chars+)))
                  (slice (subseq doc start end))
                  (nonce (boundary-nonce))
                  (tail-note (if (< end total)
                                 (format nil "; pass offset=~D to read more" end)
                                 "; end of document")))
             (cap-result
              (format nil "[web fetch: ~A chars ~D-~D of ~D~A~A]~%<document-~A>~%~A~%</document-~A>"
                      (shown-url display-url) start end total tail-note stale-note
                      nonce slice nonce))))))
      ((string= action "search")
       (let ((query (argument args "query")))
         (unless (and (stringp query) (plusp (length query)))
           (error 'enchiridion.errors:schema-error
                  :detail "query must be a non-empty string."))
         (web-search query limit)))
      (t (error 'enchiridion.errors:schema-error
                :detail (format nil "Unknown web action ~A." action))))))

(defparameter +web-tools+
  (list
   (enchiridion.tools:make-tool
    :name "web"
    :description "Fetch an http(s) URL (pass offset to paginate) or search the web."
    :schema '(:object :properties
              ((:action :string) (:url :string) (:query :string)
               (:limit :integer) (:offset :integer)))
    :handler #'web-fetch)))

(defun register-web-tools ()
  "Register the web tool. Idempotent."
  (dolist (tool +web-tools+)
    (enchiridion.tools:register-tool tool))
  (length +web-tools+))
