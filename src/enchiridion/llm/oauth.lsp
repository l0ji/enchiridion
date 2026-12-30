;;;; oauth.lsp --- Modular OAuth 2.0 / PKCE / Device-Code / External-CLI auth engine.
;;;;
;;;; Providers register declarative OAUTH-PROVIDER specs via REGISTER-OAUTH-PROVIDER.
;;;; Tokens are stored per-provider in a 0600 JSON file, registered with
;;;; ENCHIRIDION.LLM.SECRETS for scrubbing, cached in memory, and refreshed
;;;; automatically under a lock. Any provider dialect with :AUTH-SCHEME :OAUTH
;;;; and :OAUTH-PROVIDER <id> gets a fresh Bearer header via AUTH-APPLY.

(in-package #:enchiridion.llm)

;;;; Provider registry.

(defstruct (oauth-provider (:constructor make-oauth-provider))
  (id nil :type symbol)
  (name "" :type string)
  (flow :pkce-loopback :type keyword)  ; :PKCE-LOOPBACK, :DEVICE-CODE, :EXTERNAL-CLI
  (authorize-url "" :type string)
  (token-url "" :type string)
  (device-url "" :type string)
  (client-id "" :type string)
  (scopes '() :type list)
  (resource nil :type (or null string))
  (redirect-uri "http://127.0.0.1:1455/auth/callback" :type string)
  (dynamic-registration-p nil :type boolean)
  (agent-name-hint nil :type (or null string))
  (extra-auth-params '() :type list)
  (extra-token-params '() :type list)
  (login-hook nil :type (or null function))
  (status-hook nil :type (or null function))
  (documentation "" :type string))

(defparameter *oauth-providers* (make-hash-table :test #'eq)
  "Map from provider keyword id to OAUTH-PROVIDER.")

(defun register-oauth-provider (id &rest args)
  "Register an OAUTH-PROVIDER under keyword ID and return it."
  (let ((spec (apply #'make-oauth-provider :id id args)))
    (setf (gethash id *oauth-providers*) spec)
    spec))

(defun find-oauth-provider (id)
  "Return the registered OAUTH-PROVIDER for ID (keyword or string), or NIL."
  (let ((kw (if (keywordp id) id (intern (string-upcase (string id)) :keyword))))
    (gethash kw *oauth-providers*)))

(defun list-oauth-providers ()
  "Return all registered OAUTH-PROVIDER structs sorted by id."
  (let ((items '()))
    (maphash (lambda (k v) (declare (ignore k)) (push v items)) *oauth-providers*)
    (sort items #'string< :key (lambda (p) (symbol-name (oauth-provider-id p))))))

;;;; Runtime hooks (overridable in tests).

(defparameter *oauth-clock* #'get-universal-time
  "Clock function returning current universal time in seconds.")

(defparameter *oauth-safety-margin* 60
  "Seconds subtracted from token expiry before triggering proactive refresh.")

(defparameter *oauth-store-path* nil
  "Optional explicit pathname override for the OAuth token store JSON file.")

(defparameter *oauth-token-cache* (make-hash-table :test #'eq)
  "In-memory map of provider keyword -> token plist.")

(defparameter *oauth-lock* (bordeaux-threads:make-lock "enchiridion-oauth")
  "Lock serializing OAuth token store reads, writes, and per-provider lock lookup.")

(defparameter *oauth-provider-locks* (make-hash-table :test #'eq)
  "Map from provider keyword id to per-provider single-flight refresh lock.")

(defparameter *oauth-acceptor-starter* #'hunchentoot:start
  "Function used to start the loopback OAuth callback acceptor. Bound in tests.")

(defparameter *oauth-acceptor-stopper*
  (lambda (acceptor) (hunchentoot:stop acceptor :soft t))
  "Function used to stop the loopback OAuth callback acceptor. Bound in tests.")

(defun oauth-provider-lock (provider-id)
  "Return the per-provider refresh lock for PROVIDER-ID, creating it under *OAUTH-LOCK*."
  (bordeaux-threads:with-lock-held (*oauth-lock*)
    (or (gethash provider-id *oauth-provider-locks*)
        (setf (gethash provider-id *oauth-provider-locks*)
              (bordeaux-threads:make-lock
               (format nil "enchiridion-oauth-~(~A~)" provider-id))))))

(declaim (ftype (function () pathname) oauth-store-path))

(defun oauth-store-path ()
  "Return the pathname of the OAuth token store JSON file (in root/operator-only auth/ dir)."
  (cond
    (*oauth-store-path* (pathname *oauth-store-path*))
    ((let ((env (enchiridion.compat:environment-value "ENCHIRIDION_OAUTH_STORE")))
       (and (stringp env) (plusp (length env)) (pathname env))))
    (t (merge-pathnames "auth/oauth-tokens.json"
                        (uiop:ensure-directory-pathname (enchiridion::home-root))))))

;;;; PKCE S256 & URL helpers.

(declaim (ftype (function ((vector (unsigned-byte 8))) string) base64url-encode))

(defun base64url-encode (octets)
  "Encode OCTETS as unpadded RFC 4648 base64url text."
  (let ((b64 (cl-base64:usb8-array-to-base64-string octets :uri t)))
    (string-right-trim '(#\= #\.) b64)))

(declaim (ftype (function (&optional (integer 16 128)) string) oauth-random-token))

(defun oauth-random-token (&optional (byte-count 32))
  "Return a URL-safe CSPRNG token of BYTE-COUNT random bytes."
  (base64url-encode (ironclad:random-data byte-count)))

(declaim (ftype (function (string) string) pkce-s256-challenge))

(defun pkce-s256-challenge (verifier)
  "Return the base64url(SHA-256(ASCII(VERIFIER))) PKCE S256 challenge."
  (let* ((bytes (enchiridion.compat:encode-utf8 verifier))
         (digest (ironclad:digest-sequence :sha256 bytes)))
    (base64url-encode digest)))

(defun generate-pkce-pair ()
  "Return (VALUES VERIFIER CHALLENGE) for PKCE S256."
  (let ((verifier (oauth-random-token 32)))
    (values verifier (pkce-s256-challenge verifier))))

(declaim (ftype (function (list) string) form-urlencode))

(defun form-urlencode (pairs)
  "Encode an alist of (NAME . VALUE) pairs as application/x-www-form-urlencoded."
  (format nil "~{~A=~A~^&~}"
          (loop for (k . v) in pairs
                when (and k v)
                  append (list (quri:url-encode (princ-to-string k))
                               (quri:url-encode (princ-to-string v))))))

(defun generate-uuid-v4-urn ()
  "Return a CSPRNG RFC 4122 UUID v4 URN (urn:uuid:xxxxxxxx-xxxx-4xxx-yxxx-xxxxxxxxxxxx)."
  (let ((b (ironclad:random-data 16)))
    (setf (aref b 6) (logior #x40 (logand #x0f (aref b 6)))
          (aref b 8) (logior #x80 (logand #x3f (aref b 8))))
    (format nil "urn:uuid:~(~2,'0x~2,'0x~2,'0x~2,'0x-~2,'0x~2,'0x-~2,'0x~2,'0x-~2,'0x~2,'0x-~2,'0x~2,'0x~2,'0x~2,'0x~2,'0x~2,'0x~)"
            (aref b 0) (aref b 1) (aref b 2) (aref b 3)
            (aref b 4) (aref b 5) (aref b 6) (aref b 7)
            (aref b 8) (aref b 9) (aref b 10) (aref b 11)
            (aref b 12) (aref b 13) (aref b 14) (aref b 15))))

(defun oauth-host-id ()
  "Return a stable urn:uuid:<v4> host identifier for dynamic OAuth registration, persisted next to the token store."
  (let* ((store (oauth-store-path))
         (host-file (make-pathname :name "oauth-host-id" :type "txt" :defaults store)))
    (or (when (probe-file host-file)
          (let ((s (string-trim '(#\Space #\Tab #\Newline #\Return)
                                (uiop:read-file-string host-file :external-format :utf-8))))
            (when (uiop:string-prefix-p "urn:" s) s)))
        (let* ((id (generate-uuid-v4-urn))
               (dir (uiop:pathname-directory-pathname host-file))
               (tmp (make-pathname :name (format nil "oauth-host-id.tmp-~A" (oauth-random-token 16))
                                   :type "txt" :defaults host-file)))
          (ensure-directories-exist dir)
          (ignore-errors (enchiridion.compat:set-file-mode dir #o700))
          (with-open-file (out tmp :direction :output :if-exists :error
                                   :external-format :utf-8)
            (write-line id out))
          (enchiridion.compat:set-file-mode tmp #o600)
          (rename-file tmp host-file)
          id))))

(defun oauth-authorize-url (spec &key state nonce code-challenge redirect-uri
                                      client-id host-id)
  "Build the authorization URL for OAUTH-PROVIDER SPEC."
  (let* ((uri (or redirect-uri (oauth-provider-redirect-uri spec)))
         (cid (or client-id (oauth-provider-client-id spec)))
         (initial-dynamic-p (and (oauth-provider-dynamic-registration-p spec)
                                 (string= cid (oauth-provider-client-id spec))))
         (params (append
                  (list (cons "response_type" "code")
                        (cons "client_id" cid)
                        (cons "redirect_uri" uri)
                        (cons "scope" (format nil "~{~A~^ ~}" (oauth-provider-scopes spec)))
                        (cons "state" state))
                  (when nonce
                    (list (cons "nonce" nonce)))
                  (when (oauth-provider-dynamic-registration-p spec)
                    (list (cons "ext_agent_host_id" (or host-id (oauth-host-id)))))
                  (when (and initial-dynamic-p (oauth-provider-agent-name-hint spec))
                    (list (cons "agent_name_hint" (oauth-provider-agent-name-hint spec))))
                  (when code-challenge
                    (list (cons "code_challenge" code-challenge)
                          (cons "code_challenge_method" "S256")))
                  (when (oauth-provider-resource spec)
                    (list (cons "resource" (oauth-provider-resource spec))))
                  (oauth-provider-extra-auth-params spec))))
    (format nil "~A~A~A"
            (oauth-provider-authorize-url spec)
            (if (search "?" (oauth-provider-authorize-url spec)) "&" "?")
            (form-urlencode params))))

;;;; Persistent 0600 token store.

(defun scrub-register-token-entry (provider-id entry)
  "Register any access/refresh tokens in ENTRY with ENCHIRIDION.LLM.SECRETS for scrubbing."
  (let ((access (getf entry :access-token))
        (refresh (getf entry :refresh-token))
        (prefix (string-upcase (symbol-name provider-id))))
    (when (and (stringp access) (plusp (length access)))
      (enchiridion.llm.secrets:register-secret
       (format nil "OAUTH_~A_ACCESS_TOKEN" prefix) access :oauth))
    (when (and (stringp refresh) (plusp (length refresh)))
      (enchiridion.llm.secrets:register-secret
       (format nil "OAUTH_~A_REFRESH_TOKEN" prefix) refresh :oauth))))

(defun read-oauth-store-file ()
  "Read the OAuth token store JSON file into a hash-table of keyword -> plist."
  (let ((path (oauth-store-path))
        (table (make-hash-table :test #'eq)))
    (when (probe-file path)
      (let* ((raw (uiop:read-file-string path :external-format :utf-8))
             (parsed (handler-case (com.inuoe.jzon:parse raw)
                       (error () nil))))
        (when (hash-table-p parsed)
          (maphash
           (lambda (k v)
             (when (and (stringp k) (hash-table-p v))
               (let* ((pid (intern (string-upcase k) :keyword))
                      (entry (list :access-token (gethash "access_token" v)
                                   :refresh-token (gethash "refresh_token" v)
                                   :expires-at (gethash "expires_at" v)
                                   :client-id (gethash "client_id" v)
                                   :token-type (gethash "token_type" v)
                                   :account-id (gethash "account_id" v))))
                 (scrub-register-token-entry pid entry)
                 (setf (gethash pid table) entry))))
           parsed))))
    table))

(defun write-oauth-store-file (table)
  "Atomically write TABLE (keyword -> token plist) to OAUTH-STORE-PATH with mode 0600."
  (let* ((path (oauth-store-path))
         (dir (uiop:pathname-directory-pathname path))
         (tmp (make-pathname :name (format nil "~A.tmp-~A"
                                           (or (pathname-name path) "oauth-tokens")
                                           (oauth-random-token 16))
                             :type "json"
                             :defaults path))
         (root (make-hash-table :test #'equal)))
    (ensure-directories-exist dir)
    (ignore-errors (enchiridion.compat:set-file-mode dir #o700))
    (maphash
     (lambda (pid entry)
       (when (and pid entry)
         (let ((obj (make-hash-table :test #'equal)))
           (when (getf entry :access-token)
             (setf (gethash "access_token" obj) (getf entry :access-token)))
           (when (getf entry :refresh-token)
             (setf (gethash "refresh_token" obj) (getf entry :refresh-token)))
           (when (getf entry :expires-at)
             (setf (gethash "expires_at" obj) (getf entry :expires-at)))
           (when (getf entry :client-id)
             (setf (gethash "client_id" obj) (getf entry :client-id)))
           (when (getf entry :token-type)
             (setf (gethash "token_type" obj) (getf entry :token-type)))
           (when (getf entry :account-id)
             (setf (gethash "account_id" obj) (getf entry :account-id)))
           (setf (gethash (string-downcase (symbol-name pid)) root) obj))))
     table)
    (with-open-file (out tmp :direction :output :if-exists :error
                             :external-format :utf-8)
      (write-string (com.inuoe.jzon:stringify root :pretty t) out)
      (terpri out))
    (enchiridion.compat:set-file-mode tmp #o600)
    (rename-file tmp path)
    (enchiridion.compat:set-file-mode path #o600)
    path))

(defun oauth-save-token (provider-id entry)
  "Save token ENTRY for PROVIDER-ID in memory and on disk (mode 0600)."
  (bordeaux-threads:with-lock-held (*oauth-lock*)
    (let ((table (read-oauth-store-file)))
      (setf (gethash provider-id table) entry
            (gethash provider-id *oauth-token-cache*) entry)
      (scrub-register-token-entry provider-id entry)
      (write-oauth-store-file table)
      entry)))

(defun oauth-load-token (provider-id)
  "Return the cached or persisted token plist for PROVIDER-ID, or NIL."
  (bordeaux-threads:with-lock-held (*oauth-lock*)
    (or (gethash provider-id *oauth-token-cache*)
        (let* ((table (read-oauth-store-file))
               (entry (gethash provider-id table)))
          (when entry
            (setf (gethash provider-id *oauth-token-cache*) entry))
          entry))))

(defun oauth-logout (provider-id)
  "Remove stored credentials for PROVIDER-ID."
  (let ((pid (if (keywordp provider-id)
                 provider-id
                 (intern (string-upcase (string provider-id)) :keyword))))
    (bordeaux-threads:with-lock-held (*oauth-lock*)
      (remhash pid *oauth-token-cache*)
      (let ((table (read-oauth-store-file)))
        (remhash pid table)
        (when (probe-file (oauth-store-path))
          (write-oauth-store-file table))))
    t))

;;;; Token exchange and refresh.

(defun parse-oauth-token-response (body now &key fallback-refresh-token fallback-client-id)
  "Parse an OAuth 2.0 JSON token reply into a normalized token plist."
  (let* ((parsed (parse-json body))
         (access (getf parsed :access_token))
         (refresh (or (getf parsed :refresh_token) fallback-refresh-token))
         (expires-in (or (getf parsed :expires_in) 3600))
         (client-id (or (getf parsed :client_id) fallback-client-id))
         (token-type (or (getf parsed :token_type) "Bearer")))
    (unless (and (stringp access) (plusp (length access)))
      (error 'enchiridion.errors:backend-error
             :backend "oauth"
             :detail (format nil "OAuth token endpoint returned no access_token: ~A"
                             (provider-error-message body))))
    (list :access-token access
          :refresh-token refresh
          :expires-at (+ now (if (and (integerp expires-in) (plusp expires-in))
                                 expires-in
                                 3600))
          :client-id client-id
          :token-type token-type)))

(defun oauth-exchange-code (spec code &key code-verifier redirect-uri client-id)
  "Exchange authorization CODE at SPEC's token endpoint and return a token plist."
  (let* ((now (funcall *oauth-clock*))
         (cid (or client-id (oauth-provider-client-id spec)))
         (params (append
                  (list (cons "grant_type" "authorization_code")
                        (cons "client_id" cid)
                        (cons "code" code)
                        (cons "redirect_uri" (or redirect-uri (oauth-provider-redirect-uri spec))))
                  (when code-verifier
                    (list (cons "code_verifier" code-verifier)))
                  (when (oauth-provider-resource spec)
                    (list (cons "resource" (oauth-provider-resource spec))))
                  (oauth-provider-extra-token-params spec)))
         (request (make-http-request
                   :url (oauth-provider-token-url spec)
                   :body (form-urlencode params)
                   :headers (list (cons :content-type "application/x-www-form-urlencoded")
                                  (cons :accept "application/json"))
                   :timeout 30))
         (reply (post-with-retries *http-post-function* request 0)))
    (parse-oauth-token-response reply now :fallback-client-id cid)))

(defun oauth-refresh-token (spec refresh-token &key client-id)
  "Refresh an access token using REFRESH-TOKEN at SPEC's token endpoint."
  (let* ((now (funcall *oauth-clock*))
         (cid (or client-id (oauth-provider-client-id spec)))
         (params (append
                  (list (cons "grant_type" "refresh_token")
                        (cons "client_id" cid)
                        (cons "refresh_token" refresh-token))
                  (when (oauth-provider-resource spec)
                    (list (cons "resource" (oauth-provider-resource spec))))
                  (oauth-provider-extra-token-params spec)))
         (request (make-http-request
                   :url (oauth-provider-token-url spec)
                   :body (form-urlencode params)
                   :headers (list (cons :content-type "application/x-www-form-urlencoded")
                                  (cons :accept "application/json"))
                   :timeout 30))
         (reply (post-with-retries *http-post-function* request 0)))
    (parse-oauth-token-response reply now
                                :fallback-refresh-token refresh-token
                                :fallback-client-id cid)))

(defun oauth-access-token (provider-id &key (force-refresh nil))
  "Return a valid Bearer access token for OAuth PROVIDER-ID, refreshing single-flight
under PROVIDER-ID's per-provider lock without holding *OAUTH-LOCK* across network I/O."
  (let* ((spec (find-oauth-provider provider-id))
         (pid (if spec (oauth-provider-id spec) provider-id)))
    (unless spec
      (error 'enchiridion.errors:configuration-error
             :key :oauth-provider
             :detail (format nil "Unknown OAuth provider ~S." provider-id)))
    (let ((plock (oauth-provider-lock pid)))
      (bordeaux-threads:with-lock-held (plock)
        (let* ((now (funcall *oauth-clock*))
               (entry (oauth-load-token pid)))
          (unless entry
            (error 'enchiridion.errors:configuration-error
                   :key :oauth
                   :detail (format nil "Not signed in to ~A (~(~A~)). Run `enchiridion auth login ~(~A~)`."
                                   (oauth-provider-name spec) pid pid)))
          (let ((expires-at (getf entry :expires-at))
                (access (getf entry :access-token))
                (refresh (getf entry :refresh-token)))
            (if (and (not force-refresh)
                     (stringp access) (plusp (length access))
                     (or (null expires-at)
                         (< (+ now *oauth-safety-margin*) expires-at)))
                access
                (if (and (stringp refresh) (plusp (length refresh)))
                    (handler-case
                        (let ((updated (oauth-refresh-token
                                        spec refresh :client-id (getf entry :client-id))))
                          (oauth-save-token pid updated)
                          (getf updated :access-token))
                      (enchiridion.errors:transport-error (err)
                        ;; On invalid_grant, clear stale tokens while keeping issued client_id.
                        (when (search "invalid_grant" (string-downcase (princ-to-string err)))
                          (ignore-errors
                            (oauth-save-token pid (list :client-id (getf entry :client-id)))))
                        (error 'enchiridion.errors:configuration-error
                               :key :oauth
                               :detail (format nil "OAuth refresh for ~A failed (~A). Run `enchiridion auth login ~(~A~)`."
                                               (oauth-provider-name spec)
                                               (enchiridion.errors:condition-report-line err)
                                               pid))))
                    (error 'enchiridion.errors:configuration-error
                           :key :oauth
                           :detail (format nil "OAuth token for ~A expired and has no refresh token. Run `enchiridion auth login ~(~A~)`."
                                           (oauth-provider-name spec) pid))))))))))

(defun oauth-token-present-p (provider-id)
  "Return T when PROVIDER-ID has stored OAuth credentials (or external CLI readiness)."
  (let ((spec (find-oauth-provider provider-id)))
    (cond
      ((null spec) nil)
      ((and (eq (oauth-provider-flow spec) :external-cli)
            (oauth-provider-status-hook spec))
       (not (null (ignore-errors (funcall (oauth-provider-status-hook spec))))))
      (t (not (null (oauth-load-token (oauth-provider-id spec))))))))

(defun oauth-status (&optional provider-id)
  "Return a list of status plists for PROVIDER-ID or all registered OAuth providers."
  (let ((specs (if provider-id
                   (let ((s (find-oauth-provider provider-id)))
                     (if s (list s) '()))
                   (list-oauth-providers)))
        (now (funcall *oauth-clock*)))
    (loop for spec in specs
          for pid = (oauth-provider-id spec)
          for entry = (oauth-load-token pid)
          for expires-at = (and entry (getf entry :expires-at))
          collect (list :id pid
                        :name (oauth-provider-name spec)
                        :flow (oauth-provider-flow spec)
                        :signed-in-p (oauth-token-present-p pid)
                        :expires-in (and (integerp expires-at) (- expires-at now))
                        :has-refresh-p (not (null (and entry (getf entry :refresh-token))))))))

;;;; Interactive PKCE loopback login flow.

(defclass oauth-callback-acceptor (hunchentoot:acceptor)
  ((handler :initarg :handler :reader oauth-callback-acceptor-handler)))

(defmethod hunchentoot:acceptor-dispatch-request ((acceptor oauth-callback-acceptor) request)
  (declare (ignore request))
  (funcall (oauth-callback-acceptor-handler acceptor)))

(defun parse-redirect-port-and-path (redirect-uri)
  "Return (VALUES HOST PORT PATH) from REDIRECT-URI."
  (let* ((uri (quri:uri redirect-uri))
         (host (or (quri:uri-host uri) "127.0.0.1"))
         (port (or (quri:uri-port uri) 1455))
         (path (or (quri:uri-path uri) "/auth/callback")))
    (values host port path)))

(defun non-empty-oauth-param (value)
  "Return VALUE if it is a non-empty string, else NIL."
  (when (and (stringp value) (plusp (length value)))
    value))

(defun extract-callback-code-and-state (callback-url)
  "Extract (VALUES CODE STATE ERROR-TEXT CLIENT-ID) from a callback URL or query string."
  (let* ((normalized (cond
                       ((not (stringp callback-url)) "")
                       ((or (search "://" callback-url) (position #\? callback-url))
                        callback-url)
                       ((position #\= callback-url)
                        (concatenate 'string "http://127.0.0.1/callback?" callback-url))
                       (t callback-url)))
         (uri (handler-case (quri:uri normalized) (error () nil)))
         (params (and uri (quri:uri-query-params uri))))
    (values (non-empty-oauth-param (cdr (assoc "code" params :test #'string=)))
            (non-empty-oauth-param (cdr (assoc "state" params :test #'string=)))
            (or (non-empty-oauth-param (cdr (assoc "error_description" params :test #'string=)))
                (non-empty-oauth-param (cdr (assoc "error" params :test #'string=))))
            (non-empty-oauth-param (cdr (assoc "client_id" params :test #'string=))))))

(defun oauth-login (provider-id &key (timeout-seconds 300) manual-callback-url)
  "Run the interactive login flow for OAuth PROVIDER-ID and persist the token."
  (let ((spec (find-oauth-provider provider-id)))
    (unless spec
      (error 'enchiridion.errors:configuration-error
             :key :oauth-provider
             :detail (format nil "Unknown OAuth provider ~S. Known: ~{~(~A~)~^, ~}."
                             provider-id
                             (mapcar #'oauth-provider-id (list-oauth-providers)))))
    (ecase (oauth-provider-flow spec)
      (:external-cli
       (unless (oauth-provider-login-hook spec)
         (error 'enchiridion.errors:configuration-error
                :key :oauth
                :detail (format nil "Provider ~A has no login hook." (oauth-provider-name spec))))
       (funcall (oauth-provider-login-hook spec)))
      (:pkce-loopback
       (multiple-value-bind (verifier challenge) (generate-pkce-pair)
         (let* ((state (oauth-random-token 24))
                (nonce (oauth-random-token 24))
                (existing (oauth-load-token (oauth-provider-id spec)))
                (saved-cid (and existing (getf existing :client-id)))
                (initial-cid (if (and (stringp saved-cid)
                                      (plusp (length saved-cid))
                                      (not (string= saved-cid (oauth-provider-client-id spec))))
                                 saved-cid
                                 (oauth-provider-client-id spec)))
                (auth-url (oauth-authorize-url spec
                                               :state state
                                               :nonce nonce
                                               :code-challenge challenge
                                               :client-id initial-cid)))
           (when manual-callback-url
             (multiple-value-bind (code cb-state cb-err cb-cid)
                 (extract-callback-code-and-state manual-callback-url)
               (when cb-err
                 (error 'enchiridion.errors:backend-error :backend "oauth" :detail cb-err))
               (unless (and (non-empty-oauth-param code) (string= state (or cb-state "")))
                 (error 'enchiridion.errors:backend-error
                        :backend "oauth" :detail "Callback URL missing code or state mismatch."))
               (return-from oauth-login
                 (oauth-save-token (oauth-provider-id spec)
                                   (oauth-exchange-code spec code
                                                        :code-verifier verifier
                                                        :client-id (or cb-cid initial-cid))))))
           (multiple-value-bind (host port cb-path)
               (parse-redirect-port-and-path (oauth-provider-redirect-uri spec))
             (let* ((lock (bordeaux-threads:make-lock "oauth-callback"))
                    (cv (bordeaux-threads:make-condition-variable :name "oauth-callback-cv"))
                    (result nil)
                    (acceptor-started-p nil)
                    (bind-error nil)
                    (stdin-eof-p nil)
                    (acceptor nil))
               (flet ((handle-request ()
                        (let ((script (hunchentoot:script-name*)))
                          (if (string= script cb-path)
                              (let ((code (non-empty-oauth-param (hunchentoot:get-parameter "code")))
                                    (cb-state (non-empty-oauth-param (hunchentoot:get-parameter "state")))
                                    (cb-cid (non-empty-oauth-param (hunchentoot:get-parameter "client_id")))
                                    (cb-err (or (non-empty-oauth-param (hunchentoot:get-parameter "error_description"))
                                                (non-empty-oauth-param (hunchentoot:get-parameter "error")))))
                                (setf (hunchentoot:content-type*) "text/plain; charset=utf-8")
                                (cond
                                  ((not (and cb-state (string= state cb-state)))
                                   (setf (hunchentoot:return-code*) 400)
                                   "Invalid state parameter.")
                                  ((and (null code) (null cb-err))
                                   (setf (hunchentoot:return-code*) 400)
                                   "Sign-in failed: missing authorization code.")
                                  (t
                                   (bordeaux-threads:with-lock-held (lock)
                                     (unless result
                                       (setf result (list :code code :state cb-state
                                                          :client-id cb-cid :error cb-err))
                                       (bordeaux-threads:condition-notify cv)))
                                   (if cb-err
                                       (format nil "Sign-in failed: ~A~%You can close this tab." cb-err)
                                       "Sign-in complete! You can close this tab and return to enchiridion."))))
                              (progn
                                (setf (hunchentoot:return-code*) 404)
                                "Not found")))))
                 (setf acceptor (make-instance 'oauth-callback-acceptor
                                               :handler #'handle-request
                                               :address host
                                               :port port
                                               :access-log-destination nil
                                               :message-log-destination nil))
                 (progn
                   (handler-case
                       (progn
                         (funcall *oauth-acceptor-starter* acceptor)
                         (setf acceptor-started-p t))
                     (error (err)
                       (setf bind-error err)))
                   (unwind-protect
                        (progn
                          (if acceptor-started-p
                              (format t "~&Open this URL in your browser to sign in to ~A:~%~%  ~A~%~%Waiting up to ~Ds on ~A~%Or paste the redirected callback URL here and press Enter: "
                                      (oauth-provider-name spec) auth-url timeout-seconds
                                      (oauth-provider-redirect-uri spec))
                              (format t "~&Note: callback port ~A:~D is busy (~A).~%Using manual paste fallback. Open this URL in your browser to sign in to ~A:~%~%  ~A~%~%After authorizing, paste the redirected callback URL here and press Enter: "
                                      host port bind-error
                                      (oauth-provider-name spec) auth-url))
                          (finish-output)
                          (let ((stdin *standard-input*)
                                (stdout *standard-output*))
                            (bordeaux-threads:make-thread
                             (lambda ()
                               (handler-case
                                   (loop for line = (read-line stdin nil nil)
                                         while line
                                         for trimmed = (string-trim '(#\Space #\Tab #\Newline #\Return #\' #\") line)
                                         when (plusp (length trimmed))
                                           do (multiple-value-bind (code cb-state cb-err cb-cid)
                                                  (extract-callback-code-and-state trimmed)
                                                (cond
                                                  (cb-err
                                                   (bordeaux-threads:with-lock-held (lock)
                                                     (unless result
                                                       (setf result (list :code nil :state cb-state
                                                                          :client-id cb-cid :error cb-err))
                                                       (bordeaux-threads:condition-notify cv)))
                                                   (return))
                                                  ((and code (string= state (or cb-state "")))
                                                   (bordeaux-threads:with-lock-held (lock)
                                                     (unless result
                                                       (setf result (list :code code :state cb-state
                                                                          :client-id cb-cid :error nil))
                                                       (bordeaux-threads:condition-notify cv)))
                                                   (format stdout "~&Sign-in complete! Exchanging authorization code...~%")
                                                   (finish-output stdout)
                                                   (return))
                                                  (code
                                                   (format stdout "~&Callback state mismatch; paste the callback URL from this sign-in attempt: ")
                                                   (finish-output stdout))
                                                  (t
                                                   (format stdout "~&No authorization code found; paste the full redirected callback URL (containing code=...): ")
                                                   (finish-output stdout))))
                                         finally
                                            (bordeaux-threads:with-lock-held (lock)
                                              (setf stdin-eof-p t)
                                              (bordeaux-threads:condition-notify cv)))
                                 (error ()
                                   (bordeaux-threads:with-lock-held (lock)
                                     (setf stdin-eof-p t)
                                     (bordeaux-threads:condition-notify cv)))))
                             :name "oauth-stdin-callback"))
                          (let ((deadline (+ (get-universal-time) timeout-seconds)))
                            (bordeaux-threads:with-lock-held (lock)
                              (loop until (or result
                                              (and (not acceptor-started-p) stdin-eof-p)
                                              (>= (get-universal-time) deadline))
                                    do (bordeaux-threads:condition-wait cv lock :timeout 1)))))
                     (when acceptor-started-p
                       (ignore-errors (funcall *oauth-acceptor-stopper* acceptor)))))
                 (unless result
                   (if (not acceptor-started-p)
                       (error 'enchiridion.errors:backend-error
                              :backend "oauth"
                              :detail (format nil "OAuth callback port ~A:~D is already in use (~A) and no valid callback URL was provided on stdin."
                                              host port bind-error))
                       (error 'enchiridion.errors:backend-error
                              :backend "oauth"
                              :detail (format nil "Timed out waiting for OAuth callback after ~Ds." timeout-seconds))))
                 (when (getf result :error)
                   (error 'enchiridion.errors:backend-error
                          :backend "oauth" :detail (getf result :error)))
                 (unless (and (non-empty-oauth-param (getf result :code))
                              (string= state (or (getf result :state) "")))
                   (error 'enchiridion.errors:backend-error
                          :backend "oauth" :detail "OAuth callback state mismatch or missing code."))
                 (let ((issued-cid (or (getf result :client-id) initial-cid)))
                   (when (and (oauth-provider-dynamic-registration-p spec)
                              (string= issued-cid (oauth-provider-client-id spec)))
                     (error 'enchiridion.errors:backend-error
                            :backend "oauth"
                            :detail "Dynamic registration callback did not return an issued client_id."))
                   (oauth-save-token
                    (oauth-provider-id spec)
                    (oauth-exchange-code spec (getf result :code)
                                         :code-verifier verifier
                                         :client-id issued-cid))))))))))))

;;;; Register generic :OAUTH signer for AUTH-APPLY.

(register-auth-signer
 :oauth
 (lambda (dialect key request)
   "Return the Authorization header for a dialect using :AUTH-SCHEME :OAUTH."
   (declare (ignore request))
   (let ((provider-id (dialect-field dialect :oauth-provider nil)))
     (cond
       ((and (stringp key) (plusp (length key)))
        (list (cons :authorization (format nil "Bearer ~A" key))))
       (provider-id
        (list (cons :authorization (format nil "Bearer ~A" (oauth-access-token provider-id)))))
       (t '())))))
