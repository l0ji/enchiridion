;;;; router.lsp --- Multi-model and multi-provider strict-failover router.
;;;;
;;;; Wraps one or more concrete LLM backends behind the standard COMPLETE/EMBED
;;;; protocol. Each model tier (:model-primary, :model-cheap, :model-sleep,
;;;; :model-critic, :t2-deriver-model) may name a single model or an ordered
;;;; fallback list across providers. On rate-limit or quota exhaustion, the
;;;; router records a cooldown and immediately fails over to the next healthy
;;;; target, including mid-turn.

(in-package #:enchiridion.llm)

;;;; Model target representation.

(defstruct (model-target (:constructor make-model-target))
  (provider nil :type t)
  (model nil :type (or null string))
  (effort nil :type (or null string))
  (max-tokens nil :type (or null (integer 1 *)))
  (cooldown-seconds nil :type (or null (integer 1 *))))

(declaim (ftype (function (t) boolean) target-plist-p))

(defun target-plist-p (form)
  "Return T when FORM looks like a single target plist, e.g. (:provider :p :model \"m\")."
  (not (null (and (consp form)
                  (keywordp (first form))
                  (or (member :provider form :test #'eq)
                      (member :model form :test #'eq))))))

(defparameter +aggregator-providers+
  '(:openrouter :togetherai :fireworks :deepinfra :vercel)
  "Providers whose native model IDs use vendor/model slashes and must not be auto-split.")

(declaim (ftype (function (string list &optional t) (values t string)) split-provider-model))

(defun split-provider-model (spec known-providers &optional default-provider)
  "If SPEC is \"provider/model\" and PROVIDER is in KNOWN-PROVIDERS (and DEFAULT-PROVIDER
is not an aggregator), return (VALUES provider-keyword model). Otherwise (VALUES NIL spec)."
  (let ((slash (position #\/ spec)))
    (if (and slash (plusp slash) (< (1+ slash) (length spec))
             (not (member default-provider +aggregator-providers+ :test #'eq)))
        (let* ((prefix (subseq spec 0 slash))
               (kw (provider-id-keyword prefix)))
          (if (and kw (member kw known-providers :test #'eq))
              (values kw (subseq spec (1+ slash)))
              (values nil spec)))
        (values nil spec))))

(declaim (ftype (function (t &optional t list) (or null model-target)) parse-one-model-target))

(defun parse-one-model-target (entry &optional default-provider known-providers)
  "Normalize one target ENTRY (model-target, string, or plist) into a MODEL-TARGET."
  (cond
    ((null entry) nil)
    ((model-target-p entry)
     (if (or (model-target-provider entry) (null default-provider))
         entry
         (make-model-target
          :provider default-provider
          :model (model-target-model entry)
          :effort (model-target-effort entry)
          :max-tokens (model-target-max-tokens entry)
          :cooldown-seconds (model-target-cooldown-seconds entry))))
    ((stringp entry)
     (when (plusp (length entry))
       (multiple-value-bind (prov model)
           (split-provider-model entry known-providers default-provider)
         (make-model-target :provider (or prov default-provider) :model model))))
    ((target-plist-p entry)
     (let ((prov (getf entry :provider))
           (model (getf entry :model))
           (effort (getf entry :effort))
           (max-tokens (getf entry :max-tokens))
           (cooldown (getf entry :cooldown-seconds)))
       (make-model-target
        :provider (or (and prov (provider-id-keyword prov)) default-provider)
        :model (and (stringp model) (plusp (length model)) model)
        :effort (and (stringp effort) (plusp (length effort)) effort)
        :max-tokens (and (integerp max-tokens) (plusp max-tokens) max-tokens)
        :cooldown-seconds (and (integerp cooldown) (plusp cooldown) cooldown))))
    (t nil)))

(declaim (ftype (function (t &optional t list) list) parse-model-targets))

(defun parse-model-targets (spec &optional default-provider known-providers)
  "Normalize SPEC into an ordered list of MODEL-TARGET structs."
  (cond
    ((null spec) '())
    ((or (model-target-p spec) (stringp spec) (target-plist-p spec))
     (let ((one (parse-one-model-target spec default-provider known-providers)))
       (if one (list one) '())))
    ((listp spec)
     (loop for item in spec
           for target = (parse-one-model-target item default-provider known-providers)
           when target collect target))
    (t '())))

(declaim (ftype (function (t) string) model-spec-label))

(defun model-spec-label (spec)
  "Return a short human-readable label for model SPEC (string, target, or list)."
  (cond
    ((null spec) "default")
    ((stringp spec) (if (plusp (length spec)) spec "default"))
    ((model-target-p spec)
     (let ((p (model-target-provider spec))
           (m (model-target-model spec)))
       (cond
         ((and p m) (format nil "~(~A~)/~A" p m))
         (m m)
         (p (format nil "~(~A~)" p))
         (t "default"))))
    ((listp spec)
     (let ((targets (parse-model-targets spec)))
       (if targets
           (format nil "~{~A~^ -> ~}" (mapcar #'model-spec-label targets))
           "default")))
    (t (princ-to-string spec))))

(declaim (ftype (function (t) list) known-provider-ids))

(defun known-provider-ids (config)
  "Return all known provider id keywords from CONFIG rows and cached catalog."
  (let ((ids '()))
    (dolist (row (provider-plists (or config '())))
      (let ((id (provider-id-keyword (getf row :id))))
        (when id (pushnew id ids :test #'eq))))
    (dolist (row (catalog-plists))
      (let ((id (provider-id-keyword (getf row :id))))
        (when id (pushnew id ids :test #'eq))))
    ids))

(declaim (ftype (function (t) boolean) config-uses-routing-p))

(defun config-uses-routing-p (config)
  "Return T when CONFIG specifies any multi-target list or cross-provider tier."
  (when config
    (let* ((default-id (backend-provider-id config))
           (known (known-provider-ids config))
           (specs (list (enchiridion:config-value config :model-primary)
                        (enchiridion:config-value config :model-cheap)
                        (enchiridion:config-value config :model-sleep)
                        (enchiridion:config-value config :model-critic)
                        (enchiridion:config-setting config :memory :t2-deriver-model))))
      (not (null
            (some (lambda (spec)
                    (or (and (consp spec) (not (null spec)))
                        (let ((targets (parse-model-targets spec default-id known)))
                          (or (> (length targets) 1)
                              (some (lambda (target)
                                      (and (model-target-provider target)
                                           default-id
                                           (not (eq (model-target-provider target) default-id))))
                                    targets)))))
                  specs))))))

;;;; Proactive quota hooks (e.g. Antigravity `agy usage --json`).

(defparameter *router-proactive-checks* (make-hash-table :test #'eq)
  "Map from provider-id keyword to (FUNCTION (MODEL NOW) (OR NULL INTEGER))
returning a universal-time cooldown deadline when proactively exhausted.")

(declaim (ftype (function (symbol (or null function)) t) router-register-proactive-check))

(defun router-register-proactive-check (provider-id fn)
  "Register FN as the proactive quota check for PROVIDER-ID (NIL clears it)."
  (if fn
      (setf (gethash provider-id *router-proactive-checks*) fn)
      (remhash provider-id *router-proactive-checks*))
  fn)

;;;; Router backend.

(defstruct (router-backend (:constructor %make-router-backend))
  (config nil :type t)
  (default-provider-id nil :type t)
  (default-backend nil :type t)
  (backends (make-hash-table :test #'eq) :type hash-table)
  (cooldowns (make-hash-table :test #'equal) :type hash-table)
  (lock (bordeaux-threads:make-lock "enchiridion-llm-router"))
  (default-cooldown-seconds 300 :type (integer 1 *))
  (max-tokens nil :type (or null (integer 1 *)))
  (clock #'get-universal-time :type function)
  (backend-builder nil :type (or null function))
  (last-provider nil :type t))

(defun make-router-backend (&key config default-provider-id default-backend
                                 backends (default-cooldown-seconds 300)
                                 max-tokens (clock #'get-universal-time)
                                 backend-builder)
  "Construct a strict-failover ROUTER-BACKEND."
  (let ((table (make-hash-table :test #'eq)))
    (when (hash-table-p backends)
      (maphash (lambda (k v) (setf (gethash k table) v)) backends))
    (when (listp backends)
      (loop for (k v) on backends by #'cddr
            do (setf (gethash k table) v)))
    (when (and default-provider-id default-backend)
      (setf (gethash default-provider-id table) default-backend))
    (%make-router-backend
     :config config
     :default-provider-id default-provider-id
     :default-backend default-backend
     :backends table
     :default-cooldown-seconds (max 1 (or default-cooldown-seconds 300))
     :max-tokens max-tokens
     :clock clock
     :backend-builder backend-builder)))

(declaim (ftype (function (t t) cons) cooldown-key))

(defun cooldown-key (provider-id model)
  "Return the hash-table key for PROVIDER-ID and MODEL."
  (cons provider-id (or model "")))

(defun router-cooldown-until (router provider-id model)
  "Return the universal-time cooldown deadline for (PROVIDER-ID, MODEL), or NIL."
  (bordeaux-threads:with-lock-held ((router-backend-lock router))
    (gethash (cooldown-key provider-id model) (router-backend-cooldowns router))))

(defun router-record-cooldown (router provider-id model seconds-or-deadline)
  "Mark (PROVIDER-ID, MODEL) unavailable until deadline (or now + seconds)."
  (let* ((now (funcall (router-backend-clock router)))
         (deadline (cond
                     ((and (integerp seconds-or-deadline)
                           (> seconds-or-deadline 1000000000))
                      seconds-or-deadline)
                     ((and (integerp seconds-or-deadline) (plusp seconds-or-deadline))
                      (+ now seconds-or-deadline))
                     (t (+ now (router-backend-default-cooldown-seconds router))))))
    (bordeaux-threads:with-lock-held ((router-backend-lock router))
      (let* ((key (cooldown-key provider-id model))
             (existing (gethash key (router-backend-cooldowns router))))
        (setf (gethash key (router-backend-cooldowns router))
              (if (and (integerp existing) (> existing deadline))
                  existing
                  deadline))))
    deadline))

(defun router-active-cooldowns (router &optional now)
  "Return a list of (:PROVIDER P :MODEL M :UNTIL DEADLINE :REMAINING-SECONDS S) for active cooldowns."
  (let ((now (or now (funcall (router-backend-clock router))))
        (active '()))
    (bordeaux-threads:with-lock-held ((router-backend-lock router))
      (maphash (lambda (key deadline)
                 (when (and (integerp deadline) (> deadline now))
                   (push (list :provider (car key)
                               :model (cdr key)
                               :until deadline
                               :remaining-seconds (- deadline now))
                         active)))
               (router-backend-cooldowns router)))
    (sort active #'< :key (lambda (row) (getf row :until)))))

(defun router-clear-cooldown (router &key provider model)
  "Clear active cooldowns matching PROVIDER and/or MODEL (all when both NIL). Return count cleared."
  (let ((cleared 0)
        (to-remove '()))
    (bordeaux-threads:with-lock-held ((router-backend-lock router))
      (maphash (lambda (key deadline)
                 (declare (ignore deadline))
                 (when (and (or (null provider)
                                (string-equal (string (car key)) (string provider)))
                            (or (null model)
                                (string-equal (string (cdr key)) (string model))))
                   (push key to-remove)))
               (router-backend-cooldowns router))
      (dolist (key to-remove)
        (when (remhash key (router-backend-cooldowns router))
          (incf cleared))))
    cleared))

(defun router-target-available-p (router target &optional now)
  "Return (VALUES AVAILABLE-P COOLDOWN-UNTIL) for TARGET at universal time NOW."
  (let* ((now (or now (funcall (router-backend-clock router))))
         (prov (or (model-target-provider target) (router-backend-default-provider-id router)))
         (model (model-target-model target))
         (until (router-cooldown-until router prov model)))
    (cond
      ((and (integerp until) (> until now))
       (values nil until))
      (t
       (let ((probe (and prov (gethash prov *router-proactive-checks*))))
         (if probe
             (let ((proactive-until (handler-case (funcall probe model now)
                                      (error () nil))))
               (if (and (integerp proactive-until) (> proactive-until now))
                   (progn
                     (router-record-cooldown router prov model proactive-until)
                     (values nil proactive-until))
                   (values t nil)))
             (values t nil)))))))

(defun router-resolve-provider-backend (router provider-id)
  "Return the cached concrete backend for PROVIDER-ID, building it once (single-flight)."
  (let ((pid (or provider-id (router-backend-default-provider-id router))))
    (bordeaux-threads:with-lock-held ((router-backend-lock router))
      (or (gethash pid (router-backend-backends router))
          (let ((built (cond
                         ((router-backend-backend-builder router)
                          (funcall (router-backend-backend-builder router) pid))
                         ((and (eq pid (router-backend-default-provider-id router))
                               (router-backend-default-backend router))
                          (router-backend-default-backend router))
                         (t
                          (let ((cap (router-backend-max-tokens router)))
                            (if cap
                                (resolve-provider-backend
                                 :config (router-backend-config router)
                                 :provider-id pid
                                 :max-tokens cap)
                                (resolve-provider-backend
                                 :config (router-backend-config router)
                                 :provider-id pid)))))))
            (setf (gethash pid (router-backend-backends router)) built))))))

(declaim (ftype (function (list) list) strip-foreign-tool-reasoning))

(defun strip-foreign-tool-reasoning (messages)
  "Return MESSAGES with any MESSAGE-TOOL-REASONING cleared (shallow copies only)
so rotating mid-turn across providers does not replay incompatible thinking blobs."
  (if (some #'message-tool-reasoning messages)
      (mapcar (lambda (msg)
                (if (message-tool-reasoning msg)
                    (let ((copy (copy-message msg)))
                      (setf (message-tool-reasoning copy) nil)
                      copy)
                    msg))
              messages)
      messages))

(defun router-candidates (router model)
  "Resolve MODEL (tier keyword, string, target, list, or NIL) into an ordered list of MODEL-TARGETs."
  (let* ((config (router-backend-config router))
         (default-id (router-backend-default-provider-id router))
         (known (known-provider-ids config))
         (raw (cond
                ((keywordp model)
                 (if config
                     (enchiridion:config-value
                      config (ecase model
                               (:primary :model-primary)
                               (:cheap :model-cheap)
                               (:sleep :model-sleep)
                               (:critic :model-critic)))
                     (enchiridion:model-for model)))
                ((null model) (and config (enchiridion:config-value config :model-primary)))
                (t model)))
         (targets (parse-model-targets raw default-id known)))
    (or targets
        (list (make-model-target :provider default-id :model nil)))))

(defmethod backend-name ((router router-backend))
  (format nil "router (~A)" (or (router-backend-default-provider-id router) "multi")))

(defmethod model-capabilities ((router router-backend))
  (let ((backend (or (router-backend-default-backend router)
                     (and (router-backend-default-provider-id router)
                          (ignore-errors
                            (router-resolve-provider-backend
                             router (router-backend-default-provider-id router)))))))
    (if backend
        (model-capabilities backend)
        '(:tools t :streaming t :cache t :cache-breakpoints nil))))

(defmethod embed ((router router-backend) texts &key model dimensions)
  (let ((backend (or (router-backend-default-backend router)
                     (router-resolve-provider-backend
                      router (router-backend-default-provider-id router)))))
    (embed backend texts :model model :dimensions dimensions)))

(defmethod complete ((router router-backend) messages &key model tools budget)
  "Execute COMPLETE with strict priority failover across resolved targets.
Rotates on RATE-LIMIT-ERROR (including mid-turn), recording cooldowns per target."
  (let* ((candidates (router-candidates router model))
         (now (funcall (router-backend-clock router)))
         (last-error nil)
         (earliest-until nil)
         (prev-provider (bordeaux-threads:with-lock-held ((router-backend-lock router))
                          (router-backend-last-provider router))))
    (loop for tail on candidates
          for target = (first tail)
          for remaining = (rest tail)
          for prov = (or (model-target-provider target)
                         (router-backend-default-provider-id router))
          for target-model = (model-target-model target)
          do (multiple-value-bind (available-p until)
                 (router-target-available-p router target now)
               (if (not available-p)
                   (when (and (integerp until)
                              (or (null earliest-until) (< until earliest-until)))
                     (setf earliest-until until))
                   (let* ((has-fallback-p
                            (some (lambda (cand)
                                    (router-target-available-p router cand now))
                                  remaining))
                          (req-messages (if (and prev-provider (not (eq prev-provider prov)))
                                            (strip-foreign-tool-reasoning messages)
                                            messages)))
                     (handler-case
                         (let* ((backend (router-resolve-provider-backend router prov))
                                (*http-retries-override*
                                  (if (and has-fallback-p (null *http-retries-override*))
                                      0
                                      *http-retries-override*))
                                (*completion-reasoning-effort*
                                  (or *completion-reasoning-effort*
                                      (model-target-effort target)))
                                (*completion-max-tokens*
                                  (or *completion-max-tokens*
                                      (model-target-max-tokens target)))
                                (result (progn
                                          (enchiridion.log:log-info
                                           :llm "route -> ~A (tools=~D)"
                                           (model-spec-label target) (length tools))
                                          (complete backend req-messages
                                                    :model target-model
                                                    :tools tools
                                                    :budget budget))))
                           (enchiridion.log:log-info
                            :llm "route ok: ~A stop=~A calls=~D in=~D out=~D chars=~D"
                            (model-spec-label target)
                            (completion-stop-reason result)
                            (length (completion-tool-calls result))
                            (completion-input-tokens result)
                            (completion-output-tokens result)
                            (length (completion-text result)))
                           (bordeaux-threads:with-lock-held ((router-backend-lock router))
                             (setf (router-backend-last-provider router) prov))
                           (return-from complete result))
                       (enchiridion.errors:rate-limit-error (err)
                         (let* ((wait (or (enchiridion.errors:rate-limit-retry-after err)
                                          (model-target-cooldown-seconds target)
                                          (router-backend-default-cooldown-seconds router)))
                                (until (router-record-cooldown router prov target-model wait)))
                           (when (or (null earliest-until) (< until earliest-until))
                             (setf earliest-until until))
                           (setf last-error err)
                           (enchiridion.log:log-warn
                            :llm "model ~A hit usage/rate limit (~A); cooling down for ~Ds~:[ (no fallback left)~; and failing over~]"
                            (model-spec-label target)
                            (enchiridion.errors:condition-report-line err)
                            (max 0 (- until now))
                            has-fallback-p)))
                       (enchiridion.errors:configuration-error (err)
                         (unless has-fallback-p (error err))
                         (setf last-error err)
                         (router-record-cooldown router prov target-model
                                                 (min 60 (router-backend-default-cooldown-seconds router)))
                         (enchiridion.log:log-warn
                          :llm "model ~A failed (~A); failing over to next target"
                          (model-spec-label target)
                          (enchiridion.errors:condition-report-line err)))
                       (enchiridion.errors:transport-error (err)
                         (unless has-fallback-p (error err))
                         (setf last-error err)
                         (router-record-cooldown router prov target-model
                                                 (min 60 (router-backend-default-cooldown-seconds router)))
                         (enchiridion.log:log-warn
                          :llm "model ~A failed (~A); failing over to next target"
                          (model-spec-label target)
                          (enchiridion.errors:condition-report-line err)))
                       (enchiridion.errors:backend-error (err)
                         (unless has-fallback-p (error err))
                         (setf last-error err)
                         (router-record-cooldown router prov target-model
                                                 (min 60 (router-backend-default-cooldown-seconds router)))
                         (enchiridion.log:log-warn
                          :llm "model ~A failed (~A); failing over to next target"
                          (model-spec-label target)
                          (enchiridion.errors:condition-report-line err))))))))
    (if last-error
        (error last-error)
        (error 'enchiridion.errors:rate-limit-error
               :status 429
               :quota-exhausted-p t
               :retry-after (and earliest-until (max 1 (- earliest-until now)))
               :detail (format nil "All configured models (~A) are currently in cooldown~@[ (earliest reset in ~Ds)~]."
                               (model-spec-label candidates)
                               (and earliest-until (max 1 (- earliest-until now))))))))
