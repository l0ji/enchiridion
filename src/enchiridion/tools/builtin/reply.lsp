;;;; reply.lsp --- Mid-turn chat messaging tool.

(in-package #:enchiridion.tools.builtin)

(declaim (ftype (function (t) t) reply-run))

(defun reply-run (args)
  "Validate arguments for send-message.
Delivery runs in the supervisor process during an active turn on a channel that
supports mid-turn messages; direct or broker dispatch without a bound sender refuses."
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
              :tool "send-message"
              :detail "Mid-turn messaging is only available during an active chat turn on a channel that supports it.")))))

(defparameter +reply-tools+
  (list
   (enchiridion.tools:make-tool
    :name "send-message"
    :description "Send a chat message to the user immediately while your turn is still running. Use this to acknowledge a request before longer tool work, share brief progress updates or findings along the way, or split a conversational reply into short natural messages instead of one long block. Do not repeat sent text in your final reply; if you have already said everything, finish with [enchiridion:no-reply]."
    :schema '(:object :properties ((:text :string)) :required (:text))
    :handler #'reply-run)))

(defun register-reply-tools ()
  "Register the send-message tool. Idempotent."
  (dolist (tool +reply-tools+)
    (enchiridion.tools:register-tool tool))
  (length +reply-tools+))
