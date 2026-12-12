;;;; proactive.lsp --- Outbound direct-message tool for sleep passes.

(in-package #:enchiridion.tools.builtin)

(declaim (ftype (function (t) t) proactive-run))

(defun proactive-run (args)
  "Validate arguments for message-operator.
Delivery runs in the supervisor process during sleep passes; direct or broker
dispatch without a bound sender refuses."
  (let ((text (argument args "text")))
    (cond
      ((not (stringp text))
       (error 'enchiridion.errors:schema-error
              :detail "Give the message text as a string."))
      ((zerop (length (string-trim '(#\Space #\Tab #\Newline #\Return) text)))
       (error 'enchiridion.errors:schema-error
              :detail "The message text is blank."))
      (t
       (error 'enchiridion.errors:tool-error
              :tool "message-operator"
              :detail "Proactive messaging is only available during sleep passes when enabled.")))))

(defparameter +proactive-tools+
  (list
   (enchiridion.tools:make-tool
    :name "message-operator"
    :description "Send a direct message to the operator on their chat channel. Use only when you genuinely have something worth sharing. Do not send scheduled greetings or filler. The harness enforces quiet hours and stops after one unanswered message until the operator writes back."
    :schema '(:object :properties ((:text :string)) :required (:text))
    :handler #'proactive-run)))

(defun register-proactive-tools ()
  "Register the message-operator tool. Idempotent."
  (dolist (tool +proactive-tools+)
    (enchiridion.tools:register-tool tool))
  (length +proactive-tools+))
