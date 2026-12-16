;;;; hooks.lsp --- Scoped runtime lifecycle hooks and per-turn episode state.
;;;;
;;;; Exposes five isolated lifecycle stages (:pre-turn, :pre-tool, :post-tool,
;;;; :compaction, :pre-stop) with priority ordering, generation-tagged cleanup,
;;;; and handler-case error isolation.

(in-package #:enchiridion.hooks)

(defparameter +hook-stages+
  '(:pre-turn :pre-tool :post-tool :compaction :pre-stop)
  "Valid lifecycle hook stages.")

(defstruct (hook (:constructor make-hook))
  (name "" :type string)
  (stage :pre-turn :type keyword)
  (priority 100 :type integer)
  (enabled-p t :type boolean)
  (generation 0 :type integer)
  (description "" :type string)
  (fn nil :type t))

(defvar *hooks* '()
  "Registered lifecycle hooks.")

(defvar *hooks-lock*
  (bordeaux-threads:make-lock "enchiridion hooks")
  "Lock serializing hook registration and snapshot reads.")

(defvar *episode-state* nil
  "Per-turn hash table shared across hooks during a single turn, or NIL.")

(defun episode-state-get (key &optional default)
  "Return KEY from *EPISODE-STATE* when active, else DEFAULT."
  (if (hash-table-p *episode-state*)
      (gethash key *episode-state* default)
      default))

(defun episode-state-set (key value)
  "Set KEY to VALUE in *EPISODE-STATE* when active and return VALUE."
  (when (hash-table-p *episode-state*)
    (setf (gethash key *episode-state*) value))
  value)

(defun normalize-hook-name (name)
  "Return NAME as a lowercase string."
  (string-downcase (string name)))

(defun validate-hook-stage (stage)
  "Signal CONFIGURATION-ERROR if STAGE is not in +HOOK-STAGES+."
  (unless (member stage +hook-stages+ :test #'eq)
    (error 'enchiridion.errors:configuration-error
           :key :hooks
           :detail (format nil "Unknown hook stage ~S; expected one of ~{~(~A~)~^, ~}."
                           stage +hook-stages+)))
  stage)

(defun register-hook (name stage fn &key (priority 100) (enabled-p t)
                                         (generation 0) (description ""))
  "Register or replace hook NAME at STAGE with FN, returning the HOOK struct."
  (check-type fn function)
  (validate-hook-stage stage)
  (let* ((key (normalize-hook-name name))
         (instance (make-hook :name key
                              :stage stage
                              :priority priority
                              :enabled-p (not (null enabled-p))
                              :generation generation
                              :description (or description "")
                              :fn fn)))
    (bordeaux-threads:with-lock-held (*hooks-lock*)
      (setf *hooks* (cons instance
                          (remove key *hooks* :key #'hook-name :test #'string=))))
    instance))

(defun unregister-hook (name)
  "Remove hook NAME and return T if it existed."
  (let ((key (normalize-hook-name name))
        (removed-p nil))
    (bordeaux-threads:with-lock-held (*hooks-lock*)
      (when (find key *hooks* :key #'hook-name :test #'string=)
        (setf removed-p t
              *hooks* (remove key *hooks* :key #'hook-name :test #'string=))))
    removed-p))

(defun clear-hooks ()
  "Remove all registered hooks."
  (bordeaux-threads:with-lock-held (*hooks-lock*)
    (setf *hooks* '()))
  nil)

(defun discard-hook-generation (generation)
  "Remove all hooks registered for GENERATION (> 0)."
  (when (plusp generation)
    (bordeaux-threads:with-lock-held (*hooks-lock*)
      (setf *hooks* (remove generation *hooks* :key #'hook-generation))))
  generation)

(defun find-hook (name)
  "Return the hook named NAME, or NIL."
  (let ((key (normalize-hook-name name)))
    (bordeaux-threads:with-lock-held (*hooks-lock*)
      (find key *hooks* :key #'hook-name :test #'string=))))

(defun hook-sort-key (hook)
  (hook-priority hook))

(defun list-hooks (&key stage enabled-only-p)
  "Return hooks sorted by priority then name, optionally filtered by STAGE or ENABLED-ONLY-P."
  (let ((snapshot (bordeaux-threads:with-lock-held (*hooks-lock*)
                    (copy-list *hooks*))))
    (when stage
      (setf snapshot (remove-if-not (lambda (h) (eq (hook-stage h) stage)) snapshot)))
    (when enabled-only-p
      (setf snapshot (remove-if-not #'hook-enabled-p snapshot)))
    (stable-sort (sort snapshot #'string< :key #'hook-name)
                 #'< :key #'hook-sort-key)))

(defun enable-hook (name)
  "Enable hook NAME and return T if found."
  (let ((key (normalize-hook-name name)))
    (bordeaux-threads:with-lock-held (*hooks-lock*)
      (let ((hook (find key *hooks* :key #'hook-name :test #'string=)))
        (when hook
          (setf (hook-enabled-p hook) t)
          t)))))

(defun disable-hook (name)
  "Disable hook NAME and return T if found."
  (let ((key (normalize-hook-name name)))
    (bordeaux-threads:with-lock-held (*hooks-lock*)
      (let ((hook (find key *hooks* :key #'hook-name :test #'string=)))
        (when hook
          (setf (hook-enabled-p hook) nil)
          t)))))

(defun run-hooks (stage payload &key (episode-state *episode-state*))
  "Run enabled hooks for STAGE in priority order on PAYLOAD and EPISODE-STATE.
Each hook receives (PAYLOAD EPISODE-STATE) and may return an updated plist or NIL.
Errors are logged and ignored so a failing hook never aborts a turn."
  (validate-hook-stage stage)
  (let ((current payload)
        (*episode-state* (or episode-state *episode-state*)))
    (dolist (hook (list-hooks :stage stage :enabled-only-p t) current)
      (handler-case
          (let ((updated (funcall (hook-fn hook) current *episode-state*)))
            (when (and updated (listp updated))
              (setf current updated)))
        (error (condition)
          (enchiridion.log:log-warn
           :hooks "hook ~A (~(~A~)) failed: ~A"
           (hook-name hook) stage condition))))))
