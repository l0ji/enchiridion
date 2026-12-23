;;;; protocol.lsp --- Backend protocol and normalized completion/message types.
;;;;
;;;; Messages hold text and optional media; tool-call arguments are stored verbatim as JSON
;;;; strings so the tool layer owns parsing and validation.

(in-package #:enchiridion.llm)

;; The catalog loads after the wire adapters
(declaim (ftype (function (t t) list) input-kinds))

;;;; Messages.

;; role is "user", "assistant", "system", or "tool".
;; tool-call-id links a tool message to its originating tool call.
(defstruct (message (:constructor %make-message))
  (:role "" :type string)
  (:content "" :type string)
  (:parts nil :type list)
  (:tool-call-id "" :type string)
  (:tool-calls '() :type list)
  ;; Provider reasoning for the current tool round
  (:tool-reasoning nil :type (or null string)))

(defun system-message (text)
  "Return a message carrying instructions, which the model never replies to."
  (%make-message :role "system" :content text))

(defun user-message (text &key parts)
  "Return a message carrying what the operator or an agent asked."
  (%make-message :role "user" :content text :parts parts))

(defun assistant-message (text &optional tool-calls)
  "Return a message carrying what the model said and the calls it asked for."
  (%make-message :role "assistant" :content text :tool-calls tool-calls))

(defun tool-message (text id &key parts)
  "Return a message carrying the result of tool call ID."
  (%make-message :role "tool" :content text :tool-call-id id :parts parts))

(declaim (ftype (function (t) string) text-part-content))

(defun text-part-content (part)
  "Return a labeled, secret-scrubbed text representation of a :TEXT media PART."
  (let* ((raw-name (enchiridion.media:part-name part))
         (name (when (and (stringp raw-name) (plusp (length raw-name)))
                 (substitute #\Space #\Newline
                             (substitute #\Space #\Return raw-name))))
         (mime (enchiridion.media:part-mime part))
         (text (enchiridion.llm.secrets:scrub (enchiridion.media:part-text part))))
    (if name
        (format nil "[Attachment: ~A (~A)]~%~A" name mime text)
        (format nil "[Attachment (~A)]~%~A" mime text))))

(defun prepare-message-inputs (provider-id model messages accepted-p)
  "Replace unsupported inputs with a notice without changing the source messages."
  (unless (some #'message-parts messages) (return-from prepare-message-inputs messages))
  (let ((supported (input-kinds provider-id model)))
    (flet ((accepted (part)
             (and (member (enchiridion.media:part-kind part) supported)
                  (funcall accepted-p part))))
      (loop for message in messages
            for parts = (message-parts message)
            for omitted = (remove-if #'accepted parts)
            collect (if omitted
                        (let ((copy (copy-message message)))
                          (setf (message-parts copy) (remove-if-not #'accepted parts)
                                (message-content copy)
                                (format nil "~A~%[Unsupported or oversized input omitted: ~A]"
                                        (message-content message) (enchiridion.media:summary omitted)))
                          copy)
                        message)))))

;;;; Tool calls.

;; arguments is raw JSON text as emitted by the model.
(defstruct (tool-call (:constructor %make-tool-call))
  (:id "" :type string)
  (:name "" :type string)
  (:arguments "" :type string))

(defun make-tool-call (&key (id "") (name "") (arguments ""))
  "Construct a TOOL-CALL struct."
  (%make-tool-call :id id :name name :arguments arguments))

;;;; Usage.
;;;;
;;;; Cache read/write counts are tracked separately for cost accounting. The
;;;; reported flags say whether the reply carried a counter at all, so a
;;;; provider that omits one is not read as having reported zero.
;;;; reasoning-text holds chain-of-thought apart from text so private reasoning
;;;; is not mixed into user-facing output.

(defstruct (completion (:constructor %make-completion))
  (:text "" :type string)
  (:reasoning-text "" :type string)
  ;; Moved to the tool-call message before the completion enters session history
  (:tool-reasoning nil :type (or null string))
  (:tool-calls '() :type list)
  (:model "" :type string)
  (:stop-reason "" :type string)
  (:input-tokens 0 :type (integer 0 *))
  (:output-tokens 0 :type (integer 0 *))
  (:cache-read-tokens 0 :type (integer 0 *))
  (:cache-write-tokens 0 :type (integer 0 *))
  (:cache-read-reported-p nil :type boolean)
  (:cache-write-reported-p nil :type boolean))

(defun take-completion-tool-message (completion)
  "Move the current tool round's replay data out of COMPLETION."
  (when (completion-tool-calls completion)
    (%make-message :role "assistant"
                   :content (completion-text completion)
                   :tool-calls (completion-tool-calls completion)
                   :tool-reasoning (shiftf (completion-tool-reasoning completion) nil))))

(defun completion-total-tokens (completion)
  "Return total billed tokens (input + output). Backends normalize input-tokens
to include cache reads and writes, so cached tokens are not double-counted."
  (+ (completion-input-tokens completion)
     (completion-output-tokens completion)))

;;;; Tiers.
;;;;
;;;; Prefixed names (PRIMARY-MODEL, CHEAP-MODEL, SLEEP-MODEL) avoid colliding
;;;; with CL:SLEEP.

(defparameter *model-primary*
  "deepseek-v4.1-flash"
  "Default model for reasoning turns.")

(defparameter *model-cheap*
  "deepseek-v4.1-flash"
  "The model that handles memory digests and compaction.")

(defparameter *model-sleep*
  nil
  "Model for the sleep agent; NIL falls back to *MODEL-CHEAP*.")

;; Argument type is T because NIL is a valid input (defaults to :PRIMARY).
(declaim (ftype (function (t) keyword) tier))

(defun tier (name)
  "Return NAME as a tier keyword (:PRIMARY, :CHEAP, or :SLEEP), defaulting
NIL or unknown values to :PRIMARY."
  ;; Distinct keys only to avoid SBCL duplicate-case warnings.
  (case (or name :primary)
    (:primary :primary)
    (:cheap :cheap)
    (:sleep :sleep)
    (t :primary)))

(declaim (ftype (function () string) primary-model cheap-model sleep-model))
(declaim (ftype (function (keyword) string) model-for-tier))

(defun primary-model ()
  "Return the model that handles reasoning turns."
  *model-primary*)

(defun cheap-model ()
  "Return the model that handles memory digests and compaction."
  *model-cheap*)

(defun sleep-model ()
  "Return the model the sleep agent uses, falling back to the cheap one."
  (or *model-sleep* *model-cheap*))

(defun model-for-tier (name)
  "Return the model name for tier NAME."
  (ecase (tier name)
    (:primary (primary-model))
    (:cheap (cheap-model))
    (:sleep (sleep-model))))

;;;; The protocol.

(defvar *completion-max-tokens* nil
  "Optional per-call max-tokens override for COMPLETE; NIL uses the backend's setting.")

(defvar *completion-reasoning-effort* nil
  "Optional per-call reasoning effort hint (e.g. \"low\", \"minimal\", \"medium\",
\"high\", or \"none\") for COMPLETE on dialects that support it.")

(defvar *completion-session-id* nil
  "Optional per-call OpenCode session ID override for COMPLETE; NIL uses the backend's ID.")

(defgeneric complete (this messages &key model tools budget)
  (:documentation
   "Ask this backend to continue MESSAGES. MODEL names the model to use and NIL
means the backend's own default. Return a COMPLETION."))

(defgeneric embed (this texts &key model dimensions)
  (:documentation
   "Return one embedding per string in TEXTS, in order, each a vector of
SINGLE-FLOAT. MODEL names the embedding model. DIMENSIONS, when an integer,
asks a model that supports truncation for that many components. A backend
whose wire has no embeddings endpoint signals."))

(defgeneric model-capabilities (this)
  (:documentation
   "Return a plist describing what this backend's models support: :TOOLS,
:CACHE, :STREAMING, :CACHE-BREAKPOINTS."))

(defgeneric backend-name (this)
  (:documentation
   "Return a short name for this backend, for logs and for `enchiridion doctor'."))

(declaim (ftype (function (t) boolean) backendp))

(defun backendp (object)
  "Return T when OBJECT implements COMPLETE, MODEL-CAPABILITIES, and BACKEND-NAME.
FIND-METHOD takes (gf qualifiers specializers errorp): NIL qualifiers, exact
specializer arity per generic, and ERRORP NIL to return NIL instead of signalling."
  (and (not (null object))
       (let ((class (class-of object)))
         (not (null (and (find-method #'complete nil (list class t) nil)
                         (find-method #'model-capabilities nil (list class) nil)
                         (find-method #'backend-name nil (list class) nil)))))))
