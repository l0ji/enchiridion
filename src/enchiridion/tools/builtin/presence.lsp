;;;; presence.lsp --- Public custom status proposal tool.

(in-package #:enchiridion.tools.builtin)

(defparameter +status-moods+
  '("Curious" "Focused" "Pleased" "Concerned" "Reflective" "Calm"))

(declaim (ftype (function (t) (or null string)) status-mood))

(defun status-mood (value)
  "Return the canonical public mood label for VALUE, or NIL."
  (when (stringp value)
    (find (string-trim '(#\Space #\Tab #\Newline #\Return) value)
          +status-moods+ :test #'string-equal)))

(declaim (ftype (function (t) t) presence-run))

(defun presence-run (args)
  "Validate a custom status proposal (TEXT or CLEAR); the Fluxer channel enforces limits and publishing."
  (let ((text (argument args "text"))
        (clear (argument args "clear")))
    (cond
      ((and (not (null clear)) (stringp text))
       (error 'enchiridion.errors:schema-error
              :detail "Give text or clear, not both."))
      ((and (null clear) (not (stringp text)))
       (error 'enchiridion.errors:schema-error
              :detail "Give the status text as a string, or clear true."))
      ((and (stringp text)
            (zerop (length (string-trim '(#\Space #\Tab #\Newline #\Return)
                                        text))))
       (error 'enchiridion.errors:schema-error
              :detail "The status text is blank."))
      ((not (null clear))
       "Proposed clearing the Fluxer custom status.")
      (t
       "Proposed a Fluxer custom status. The channel decides whether to show it."))))

(defparameter +presence-tools+
  (list
   (enchiridion.tools:make-tool
    :name "presence"
    :description (format nil "Propose a public Fluxer mood: ~{~A~^, ~}. ~
                              Only the configured status user can request custom text ~
                              (one line, at most 128 characters). Use clear to propose removing it. ~
                              Never propose message content, private reasoning, or secrets."
                         +status-moods+)
    :schema '(:object :properties ((:text :string) (:clear :boolean)))
    :handler #'presence-run)))

(defun register-presence-tools ()
  "Register the presence tool. Idempotent."
  (dolist (tool +presence-tools+)
    (enchiridion.tools:register-tool tool))
  (length +presence-tools+))
