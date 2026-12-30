;;;; discord-commands-test.lsp --- Discord slash command schema, parsing, and admin dispatch.

(defpackage #:enchiridion-discord-commands-test
  (:use #:cl)
  (:import-from #:rove #:deftest #:ok #:ng #:testing #:signals)
  (:export #:run))

(in-package #:enchiridion-discord-commands-test)

(defparameter +expected-commands+
  '("health" "doctor" "pause" "resume" "stop-if-idle" "reload" "heartbeat"
    "channels" "version" "usage" "budget" "providers" "router" "secrets"
    "paperclips" "tasks" "memory" "blocks" "identity" "sessions" "journey"
    "context" "quarantine" "tools" "skills" "backup" "presence" "logs" "quiet"
    "config" "stop" "ask" "recall" "digest")
  "Every slash command the Discord surface registers.")

(defmacro with-scratch-directory ((name &key (prefix "enchiridion-discord-test-"))
                                  &body body)
  "Bind NAME to a fresh temporary directory under the repository, then remove it."
  `(let ((,name (uiop:ensure-directory-pathname
                  (merge-pathnames
                   (format nil "~A~D" ,prefix (random most-positive-fixnum))
                   (uiop:ensure-directory-pathname *default-pathname-defaults*)))))
     (unwind-protect
          (progn ,@body)
       (uiop:delete-directory-tree ,name
                                   :validate t
                                   :if-does-not-exist :ignore))))

(defun scratch-context (directory)
  "Return a command context whose agent directory is DIRECTORY."
  (let ((context (enchiridion.channel.cli:make-command-context)))
    (setf (enchiridion.channel.cli:command-context-directory context) directory)
    context))

(defun write-text-file (path text)
  "Write TEXT to PATH and return PATH."
  (ensure-directories-exist path)
  (with-open-file (out path :direction :output :if-exists :supersede
                            :if-does-not-exist :create :external-format :utf-8)
    (write-string text out))
  path)

(defun call-with-extra-stub (responder thunk)
  "Run THUNK with RUN-EXTRA-COMMAND replaced by RESPONDER, then restore it."
  (let ((symbol 'enchiridion.channel.discord::run-extra-command)
        (original (symbol-function 'enchiridion.channel.discord::run-extra-command)))
    (unwind-protect
         (progn
           (setf (symbol-function symbol)
                 (lambda (channel context name arguments)
                   (declare (ignore channel context))
                   (funcall responder name arguments)))
           (funcall thunk))
      (setf (symbol-function symbol) original))))

;;;; Schema.

(defun slash-name-p (name &key (max 32))
  "Return T when NAME is a lowercase Discord name of at most MAX characters."
  (and (stringp name)
       (plusp (length name))
       (<= (length name) max)
       (every (lambda (character)
                (or (find character "abcdefghijklmnopqrstuvwxyz0123456789-_")))
              name)))

(defun option-problems (option &key top-level-p)
  "Return a list of schema problems for one option hash table."
  (let ((problems '())
        (name (gethash "name" option))
        (description (gethash "description" option))
        (type (gethash "type" option))
        (options (gethash "options" option))
        (choices (gethash "choices" option))
        (required (gethash "required" option)))
    (labels ((problem (control &rest args)
               (push (apply #'format nil control args) problems)))
      (unless (slash-name-p name)
        (problem "bad option name ~S" name))
      (unless (and (stringp description) (plusp (length description))
                   (<= (length description) 100))
        (problem "bad option description for ~A" name))
      (unless (member type '(1 3 4 5))
        (problem "bad option type ~S for ~A" type name))
      (when (and (eql type 1) (not top-level-p))
        (problem "nested subcommand ~A" name))
      (when (and (not (eql type 1)) (hash-table-count option))
        (when (gethash "options" option)
          (problem "non-subcommand ~A has nested options" name)))
      (unless (or (null required) (eq required t))
        (problem "bad required flag for ~A" name))
      (cond
        ((eql type 1)
         (when choices
           (problem "subcommand ~A has choices" name)))
        ((eql type 3)
         (let ((min-length (gethash "min_length" option))
               (max-length (gethash "max_length" option)))
           (unless (and (integerp max-length) (<= 1 max-length 6000))
             (problem "string option ~A has no bounded max_length" name))
           (when (and min-length
                      (not (and (integerp min-length) (<= 1 min-length max-length))))
             (problem "string option ~A has bad min_length" name))))
        ((eql type 4)
         (let ((min-value (gethash "min_value" option))
               (max-value (gethash "max_value" option)))
           (unless (integerp min-value)
             (problem "integer option ~A has no min_value" name))
           (when (and min-value max-value (> min-value max-value))
             (problem "integer option ~A has inverted bounds" name))))
        ((eql type 5)
         (when (or (gethash "min_length" option) (gethash "max_length" option)
                   choices)
           (problem "boolean option ~A has string or choice fields" name))))
      (when choices
        (unless (and (vectorp choices) (plusp (length choices))
                     (<= (length choices) 25))
          (problem "bad choices for ~A" name))
        (when (vectorp choices)
          (let ((seen '()))
            (loop for choice across choices
                  do (let ((cname (gethash "name" choice))
                           (cvalue (gethash "value" choice)))
                       (unless (and (stringp cname) (plusp (length cname))
                                    (<= (length cname) 100))
                         (problem "bad choice name in ~A" name))
                       (when (member cvalue seen :test #'equal)
                         (problem "duplicate choice in ~A" name))
                       (push cvalue seen))))))
      (when options
        (unless (and (vectorp options) (<= 1 (length options) 25))
          (problem "bad nested options for ~A" name))
        (when (vectorp options)
          (let ((seen-names '())
                (optional-seen nil))
            (loop for nested across options
                  do (let ((nested-name (gethash "name" nested)))
                       (when (member nested-name seen-names :test #'equal)
                         (problem "duplicate nested option ~A in ~A" nested-name name))
                       (push nested-name seen-names)
                       (if (eq (gethash "required" nested) t)
                           (when optional-seen
                             (problem "required option ~A follows optional in ~A"
                                      nested-name name))
                           (setf optional-seen t)))
                     (setf problems
                           (nconc (option-problems nested :top-level-p nil)
                                  problems)))))))
    problems))

(defun command-problems (command)
  "Return a list of schema problems for one command definition."
  (let ((problems '())
        (name (gethash "name" command))
        (description (gethash "description" command))
        (type (gethash "type" command))
        (options (gethash "options" command)))
    (labels ((problem (control &rest args)
               (push (apply #'format nil control args) problems)))
      (unless (slash-name-p name)
        (problem "bad command name ~S" name))
      (unless (and (stringp description) (plusp (length description))
                   (<= (length description) 100))
        (problem "bad command description for ~A" name))
      (unless (eql type 1)
        (problem "bad command type for ~A" name))
      (when options
        (unless (and (vectorp options) (<= 1 (length options) 25))
          (problem "bad options for command ~A" name))
        (when (vectorp options)
          (let ((kinds (map 'list (lambda (option) (gethash "type" option)) options)))
            (when (and (some (lambda (kind) (eql kind 1)) kinds)
                       (some (lambda (kind) (not (eql kind 1))) kinds))
              (problem "command ~A mixes subcommands and options" name)))
          (let ((seen '())
                (optional-seen nil))
            (loop for option across options
                  do (let ((option-name (gethash "name" option)))
                       (when (member option-name seen :test #'equal)
                         (problem "duplicate option ~A in ~A" option-name name))
                       (push option-name seen)
                       (if (and (eq (gethash "required" option) t)
                                (not (eql (gethash "type" option) 1)))
                           (when optional-seen
                             (problem "required option ~A follows optional in ~A"
                                      option-name name))
                           (setf optional-seen t)))
                     (setf problems
                           (nconc (option-problems option :top-level-p t)
                                  problems)))))))
    problems))

(deftest command-definitions-match-the-plan-and-discord-limits ()
  (let* ((definitions (enchiridion.channel.discord::command-definitions))
         (names (map 'list (lambda (definition) (gethash "name" definition))
                     definitions)))
    (testing "the registered set is complete and unique"
      (ok (vectorp definitions))
      (ok (= (length definitions) (length +expected-commands+)))
      (ok (null (set-difference names +expected-commands+ :test #'string=)))
      (ok (null (set-difference +expected-commands+ names :test #'string=)))
      (ok (= (length names) (length (remove-duplicates names :test #'string=)))))
    (testing "every definition satisfies the Discord schema limits"
      (let ((problems (loop for definition across definitions
                            append (command-problems definition))))
        (ok (null problems))))))

(deftest dangerous-cli-derived-commands-stay-out-of-the-schema ()
  (let* ((definitions (enchiridion.channel.discord::command-definitions))
         (by-name (lambda (name)
                    (find name definitions
                          :key (lambda (definition) (gethash "name" definition))
                          :test #'string=))))
    (flet ((subcommands (name)
             (loop for option across (gethash "options" (funcall by-name name))
                   collect (gethash "name" option))))
      (ok (equal (sort (subcommands "memory") #'string<)
                 '("canaries" "candidates" "gates" "preflight" "search" "sim"
                   "status" "trace")))
      (ok (member "vent" (subcommands "paperclips") :test #'string=))
      (loop for forbidden in '("restore" "undo" "forget" "auth" "bootstrap"
                               "serve" "chat" "edit")
            do (ng (funcall by-name forbidden))))))

;;;; Parsing.

(deftest parse-command-returns-lowercase-name-arguments-and-privacy ()
  (multiple-value-bind (name arguments ephemeral-p)
      (enchiridion.channel.discord::parse-command
       '(:name "ask" :options ((:name "prompt" :type 3 :value "hello"))))
    (ok (equal "ask" name))
    (ok (equal '("hello") arguments))
    (ng ephemeral-p))
  (multiple-value-bind (name arguments ephemeral-p)
      (enchiridion.channel.discord::parse-command
       '(:name "ask" :options ((:name "prompt" :type 3 :value "quiet")
                               (:name "ephemeral" :type 5 :value t))))
    (ok (equal "ask" name))
    (ok (equal '("quiet") arguments))
    (ok ephemeral-p))
  (multiple-value-bind (name arguments ephemeral-p)
      (enchiridion.channel.discord::parse-command
       '(:name "ask" :options ((:name "prompt" :type 3 :value "loud")
                               (:name "ephemeral" :type 5 :value nil))))
    (ok (equal "ask" name))
    (ok (equal '("loud") arguments))
    (ng ephemeral-p))
  (multiple-value-bind (name arguments ephemeral-p)
      (enchiridion.channel.discord::parse-command
       '(:name "recall" :options ((:name "question" :type 3 :value "why"))))
    (ok (equal "recall" name))
    (ok (equal '("why") arguments))
    (ng ephemeral-p))
  (multiple-value-bind (name arguments ephemeral-p)
      (enchiridion.channel.discord::parse-command '(:name "digest"))
    (ok (equal "digest" name))
    (ok (null arguments))
    (ng ephemeral-p))
  (multiple-value-bind (name arguments ephemeral-p)
      (enchiridion.channel.discord::parse-command '(:name "HEALTH"))
    (ok (equal "health" name))
    (ok (null arguments))
    (ok ephemeral-p)))

(deftest parse-command-flattens-subcommands-and-options ()
  (flet ((parse (name &optional options)
           (enchiridion.channel.discord::parse-command
            (list :name name :options options))))
    (multiple-value-bind (name arguments ephemeral-p)
        (parse "memory" '((:name "search" :type 1
                           :options ((:name "query" :type 3 :value "needle")))))
      (ok (equal "memory" name))
      (ok (equal '("search" "needle") arguments))
      (ok ephemeral-p))
    (multiple-value-bind (name arguments)
        (parse "memory" '((:name "gates" :type 1
                           :options ((:name "id" :type 4 :value 7)))))
      (ok (equal "memory" name))
      (ok (equal '("gates" "7") arguments)))
    (multiple-value-bind (name arguments)
        (parse "paperclips" '((:name "list" :type 1
                              :options ((:name "all" :type 5 :value t)))))
      (ok (equal "paperclips" name))
      (ok (equal '("list" "--all") arguments)))
    (multiple-value-bind (name arguments)
        (parse "paperclips" '((:name "list" :type 1
                              :options ((:name "all" :type 5 :value nil)))))
      (ok (equal "paperclips" name))
      (ok (equal '("list") arguments)))
    (multiple-value-bind (name arguments)
        (parse "paperclips" '((:name "vent" :type 1
                              :options ((:name "topic" :type 3 :value "bug")
                                        (:name "title" :type 3 :value "Broken")
                                        (:name "message" :type 3 :value "It failed")))))
      (ok (equal "paperclips" name))
      (ok (equal '("vent" "bug" "Broken" "It failed") arguments)))
    (multiple-value-bind (name arguments)
        (parse "identity" '((:name "operator" :type 1)))
      (ok (equal "identity" name))
      (ok (equal '("operator") arguments)))
    (multiple-value-bind (name arguments)
        (parse "channels")
      (ok (equal "channels" name))
      (ok (equal '("list") arguments)))
    (multiple-value-bind (name arguments)
        (parse "channels" '((:name "enable" :type 1
                            :options ((:name "name" :type 3 :value "discord")))))
      (ok (equal "channels" name))
      (ok (equal '("enable" "discord") arguments)))
    (multiple-value-bind (name arguments)
        (parse "tasks" '((:name "add" :type 1
                         :options ((:name "text" :type 3 :value "do it")))))
      (ok (equal "tasks" name))
      (ok (equal '("add" "do it") arguments)))
    (multiple-value-bind (name arguments)
        (parse "tools" '((:name "show" :type 1
                         :options ((:name "name" :type 3 :value "bash")))))
      (ok (equal "tools" name))
      (ok (equal '("show" "bash") arguments)))
    (multiple-value-bind (name arguments)
        (parse "skills" '((:name "show" :type 1
                          :options ((:name "number" :type 4 :value 3)))))
      (ok (equal "skills" name))
      (ok (equal '("show" "3") arguments)))
    (multiple-value-bind (name arguments)
        (parse "presence" '((:name "status" :type 1)))
      (ok (equal "presence" name))
      (ok (equal '("status") arguments)))
    (multiple-value-bind (name arguments)
        (parse "quiet" '((:name "action" :type 3 :value "reset")))
      (ok (equal "quiet" name))
      (ok (equal '("reset") arguments)))
    (multiple-value-bind (name arguments)
        (parse "journey")
      (ok (equal "journey" name))
      (ok (equal '("list") arguments)))
    (multiple-value-bind (name arguments)
        (parse "journey" '((:name "n" :type 4 :value 2)))
      (ok (equal "journey" name))
      (ok (equal '("show" "2") arguments)))
    (multiple-value-bind (name arguments)
        (parse "context" '((:name "cue" :type 3 :value "why")))
      (ok (equal "context" name))
      (ok (equal '("--cue" "why") arguments)))
    (multiple-value-bind (name arguments)
        (parse "router" '((:name "release" :type 1
                          :options ((:name "provider" :type 3 :value "p")
                                    (:name "model" :type 3 :value "m")))))
      (ok (equal "router" name))
      (ok (equal '("release" "p" "m") arguments)))
    (multiple-value-bind (name arguments)
        (parse "router" '((:name "release" :type 1
                           :options ((:name "model" :type 3 :value "m")))))
      (ok (equal "router" name))
      (ok (equal '("release" "*" "m") arguments)))
    (multiple-value-bind (name arguments)
        (parse "backup" '((:name "dest" :type 3 :value "snap")))
      (ok (equal "backup" name))
      (ok (equal '("snap") arguments)))
    (multiple-value-bind (name arguments)
        (parse "presence")
      (ok (equal "presence" name))
      (ok (null arguments)))
    (multiple-value-bind (name arguments)
        (parse "presence" '((:name "set" :type 1
                            :options ((:name "text" :type 3 :value "busy")))))
      (ok (equal "presence" name))
      (ok (equal '("set" "busy") arguments)))
    (multiple-value-bind (name arguments)
        (parse "logs" '((:name "grep" :type 3 :value "err")
                        (:name "lines" :type 4 :value 50)))
      (ok (equal "logs" name))
      (ok (equal '("--lines" "50" "--grep" "err") arguments)))
    (multiple-value-bind (name arguments)
        (parse "quiet")
      (ok (equal "quiet" name))
      (ok (null arguments)))))

(deftest parse-command-rejects-unknown-and-invalid-forms ()
  (testing "bad top-level data"
    (ok (signals (enchiridion.channel.discord::parse-command "health")))
    (ok (signals (enchiridion.channel.discord::parse-command '(:name "nope"))))
    (ok (signals (enchiridion.channel.discord::parse-command '(:options nil))))
    (ok (signals (enchiridion.channel.discord::parse-command
                  '(:name "ask" :options "not-a-list")))))
  (testing "option shape, type, and bounds"
    (ok (signals (enchiridion.channel.discord::parse-command
                  '(:name "ask" :options ((:name "prompt" :type 3 :value "x")
                                          (:name "prompt" :type 3 :value "y"))))))
    (ok (signals (enchiridion.channel.discord::parse-command
                  '(:name "ask" :options ((:name "bogus" :type 3 :value "x"))))))
    (ok (signals (enchiridion.channel.discord::parse-command
                  '(:name "ask" :options ((:name "prompt" :type 4 :value 1))))))
    (ok (signals (enchiridion.channel.discord::parse-command
                  '(:name "ask" :options ((:name "prompt" :type 3 :value ""))))))
    (ok (signals (enchiridion.channel.discord::parse-command
                  (list :name "ask"
                        :options (list (list :name "prompt" :type 3
                                             :value (make-string 4001 :initial-element #\a)))))))
    (ok (signals (enchiridion.channel.discord::parse-command
                  '(:name "ask" :options ((:name "prompt" :type 3 :value "x")
                                          (:name "ephemeral" :type 3 :value "yes"))))))
    (ok (signals (enchiridion.channel.discord::parse-command '(:name "ask"))))
    (ok (signals (enchiridion.channel.discord::parse-command
                  '(:name "digest" :options ((:name "extra" :type 3 :value "x")))))))
  (testing "subcommand rejection and mutation verbs"
    (ok (signals (enchiridion.channel.discord::parse-command '(:name "memory"))))
    (ok (signals (enchiridion.channel.discord::parse-command
                  '(:name "memory" :options ((:name "promote" :type 1
                                              :options ((:name "id" :type 4 :value 1))))))))
    (ok (signals (enchiridion.channel.discord::parse-command
                  '(:name "memory" :options ((:name "gates" :type 1))))))
    (ok (signals (enchiridion.channel.discord::parse-command
                  '(:name "memory" :options ((:name "status" :type 3 :value "status"))))))
    (ok (signals (enchiridion.channel.discord::parse-command
                  '(:name "paperclips" :options ((:name "list" :type 1)
                                                 (:name "show" :type 1))))))
    (ok (signals (enchiridion.channel.discord::parse-command
                  '(:name "paperclips" :options ((:name "show" :type 1
                                                  :options ((:name "id" :type 4 :value 0))))))))
    (ok (signals (enchiridion.channel.discord::parse-command
                  '(:name "paperclips" :options ((:name "vent" :type 1
                                                  :options ((:name "topic" :type 3 :value "bug")
                                                            (:name "title" :type 3 :value "T"))))))))
    (ok (signals (enchiridion.channel.discord::parse-command
                  '(:name "presence" :options ((:name "set" :type 1))))))
    (ok (signals (enchiridion.channel.discord::parse-command
                  '(:name "journey" :options ((:name "n" :type 4 :value 0))))))
    (ok (signals (enchiridion.channel.discord::parse-command
                  '(:name "logs" :options ((:name "lines" :type 4 :value 1001)))))))
  (testing "choice fields are validated"
    (ok (signals (enchiridion.channel.discord::parse-command
                  '(:name "heartbeat" :options ((:name "action" :type 3 :value "bogus"))))))
    (ok (signals (enchiridion.channel.discord::parse-command
                  '(:name "quiet" :options ((:name "action" :type 3 :value "bogus"))))))
    (ok (signals (enchiridion.channel.discord::parse-command
                  '(:name "paperclips" :options ((:name "vent" :type 1
                                                  :options ((:name "topic" :type 3 :value "nope")
                                                            (:name "title" :type 3 :value "T")
                                                            (:name "message" :type 3 :value "M"))))))))
    (ok (signals (enchiridion.channel.discord::parse-command
                  '(:name "tasks" :options ((:name "list" :type 1
                                             :options ((:name "status" :type 3 :value "bogus"))))))))))

;;;; Admin dispatch.

(deftest admin-commands-capture-cli-output-and-remap-identity ()
  (with-scratch-directory (scratch)
    (let* ((context (scratch-context scratch))
           (skills-text (enchiridion.channel.discord::run-admin-command
                         nil context "skills" '())))
      (ok (stringp skills-text))
      (ok (search "no skills yet." skills-text)))
    (let* ((context (scratch-context scratch)))
      (write-text-file (merge-pathnames "SOUL.md" scratch) "hello soul")
      (let ((text (enchiridion.channel.discord::run-admin-command
                   nil context "identity" '("persona"))))
        (ok (equal "hello soul" text)))
      (write-text-file (merge-pathnames "WORLD.md" scratch) "world text")
      (let ((text (enchiridion.channel.discord::run-admin-command
                   nil context "blocks" '("show" "world"))))
        (ok (equal "world text" text)))
      (let ((text (enchiridion.channel.discord::run-admin-command
                   nil context "blocks" '("show" "nope"))))
        (ok (search "Unknown block" text))))))

(deftest admin-commands-refuse-unknown-and-mutation-forms ()
  (with-scratch-directory (scratch)
    (let ((context (scratch-context scratch)))
      (flet ((refusal (name arguments)
               (enchiridion.channel.discord::run-admin-command
                nil context name arguments)))
        (testing "unknown command"
          (ok (search "not available" (refusal "nope" '()))))
        (testing "memory and block and journey mutations stay blocked"
          (ok (search "not available" (refusal "memory" '("promote" "1"))))
          (ok (search "not available" (refusal "memory" '("build"))))
          (ok (search "canaries takes no arguments"
                      (refusal "memory" '("canaries" "approve" "x"))))
          (ok (search "read-only" (refusal "blocks" '("edit" "0" "text"))))
          (ok (search "read-only" (refusal "journey" '("rm" "1"))))
          (ok (search "identity takes" (refusal "identity" '("persona" "edit")))))
        (testing "backup must be a fresh plain leaf under backups/"
          (ok (search "plain name" (refusal "backup" '("../escape"))))
          (ok (search "plain name" (refusal "backup" '("/tmp/escape"))))
          (ok (search "plain name" (refusal "backup" '(".hidden"))))
          (write-text-file (merge-pathnames "marker" scratch) "x")
          (let ((existing (merge-pathnames (uiop:ensure-directory-pathname "backups/used/")
                                           scratch)))
            (ensure-directories-exist existing)
            (ok (search "already exists" (refusal "backup" '("used"))))))))))

(deftest admin-commands-delegate-extra-and-scrub-secrets ()
  (with-scratch-directory (scratch)
    (let* ((context (scratch-context scratch))
           (seen nil)
           (secret "discord-command-secret-value-0123456789"))
      (enchiridion.llm.secrets:register-secret "DISCORD_COMMAND_TEST" secret)
      (testing "extra commands receive name and argument list"
        (call-with-extra-stub
            (lambda (name arguments)
              (setf seen (list name arguments))
              "presence updated")
          (lambda ()
            (let ((text (enchiridion.channel.discord::run-admin-command
                         :channel context "presence" '("set" "busy"))))
              (ok (equal "presence updated" text))
              (ok (equal '("presence" ("set" "busy")) seen))
              (setf seen nil)
              (let ((vent (enchiridion.channel.discord::run-admin-command
                           :channel context "paperclips"
                           '("vent" "bug" "Title" "Message"))))
                (ok (equal "presence updated" vent))
                (ok (equal '("paperclips" ("vent" "bug" "Title" "Message")) seen)))))))
      (testing "returned text is scrubbed"
        (call-with-extra-stub
            (lambda (name arguments)
              (declare (ignore name arguments))
              (format nil "leaked ~A" secret))
          (lambda ()
            (let ((text (enchiridion.channel.discord::run-admin-command
                         :channel context "logs" '("--lines" "10"))))
              (ng (search secret text))
              (ok (search enchiridion.llm.secrets:+redaction-marker+ text))))))
      (testing "paperclips vent requires its four arguments"
        (call-with-extra-stub
            (lambda (name arguments)
              (declare (ignore name arguments))
              "should not run")
          (lambda ()
            (let ((text (enchiridion.channel.discord::run-admin-command
                         :channel context "paperclips" '("vent" "bug"))))
              (ok (search "needs a topic" text)))))))))

(deftest memory-search-runs-directly-not-through-the-cli-action-path ()
  (with-scratch-directory (scratch)
    (let* ((context (scratch-context scratch))
           (store (enchiridion.memory.store:open-store
                   :path (merge-pathnames "memory.db" scratch))))
      (unwind-protect
           (progn
             (setf (enchiridion.channel.cli:command-context-store context) store)
             (enchiridion.memory.store:record-turn store :channel :discord :ts 4000000000)
             (enchiridion.memory.store:record-turn store :channel :sleep :ts 4000000001)
             (ok (search (enchiridion.log:utc-timestamp 4000000000)
                         (enchiridion.channel.discord::digest-prompt context)))
             (enchiridion.memory.store:save-memory store "note" "needle content")
             (let ((text (enchiridion.channel.discord::run-admin-command
                          nil context "memory" '("search" "needle"))))
               (ok (search "memories: 1" text))
               (ok (search "needle content" text)))
             (testing "a query naming a mutating CLI action is still search"
               (let ((text (enchiridion.channel.discord::run-admin-command
                            nil context "memory" '("search" "build"))))
                 (ok (search "memories:" text))
                 (ok (search "turns:" text))
                 (ng (search "generation" text)))))
        (enchiridion.memory.store:close-store store)))))

(deftest backup-creates-a-verified-snapshot-under-backups ()
  (with-scratch-directory (scratch)
    (let ((context (scratch-context scratch)))
      (write-text-file (merge-pathnames "SOUL.md" scratch) "soul text")
      (let ((text (enchiridion.channel.discord::run-admin-command
                   nil context "backup" '("snap"))))
        (ok (search "Backed up" text))
        (ok (probe-file (merge-pathnames "backups/snap/manifest.json" scratch)))
        (ok (probe-file (merge-pathnames "backups/snap/SOUL.md" scratch))))
      (let ((again (enchiridion.channel.discord::run-admin-command
                    nil context "backup" '("snap"))))
        (ok (search "already exists" again))))))

(deftest online-backup-fails-closed-without-sqlite-vacuum ()
  (with-scratch-directory (scratch)
    (let ((store (enchiridion.memory.store:open-store
                  :path (merge-pathnames "memory.db" scratch))))
      (unwind-protect
           (let ((context (enchiridion.channel.cli:make-command-context :directory scratch :store store))
                 (enchiridion.memory::*sqlite3-program* "/nonexistent-sqlite3-for-test"))
             (write-text-file (merge-pathnames "SOUL.md" scratch) "soul text")
             (let ((text (enchiridion.channel.discord::run-admin-command
                          nil context "backup" '("fail-snap"))))
               (ok (search "Online SQLite snapshot failed" text))
               (ng (probe-file (merge-pathnames "backups/fail-snap/manifest.json" scratch)))))
        (enchiridion.memory.store:close-store store)))))

(deftest online-backup-refuses-custom-db-path-and-symlinks ()
  (with-scratch-directory (scratch)
    (let* ((elsewhere (merge-pathnames "other.db" scratch))
           (store (enchiridion.memory.store:open-store :path elsewhere)))
      (unwind-protect
           (let ((context (enchiridion.channel.cli:make-command-context :directory scratch :store store)))
             (write-text-file (merge-pathnames "SOUL.md" scratch) "soul text")
             (write-text-file (merge-pathnames "memory.db" scratch) "stale")
             (let ((text (enchiridion.channel.discord::run-admin-command
                          nil context "backup" '("wrong-db"))))
               (ok (search "unsupported for backup" text))
               (ng (probe-file (merge-pathnames "backups/wrong-db/manifest.json" scratch)))))
        (enchiridion.memory.store:close-store store))))
  #+sbcl
  (with-scratch-directory (scratch)
    (let ((context (scratch-context scratch))
          (outside (merge-pathnames "outside.txt" scratch)))
      (write-text-file outside "secret")
      (sb-posix:symlink (namestring outside) (namestring (merge-pathnames "SOUL.md" scratch)))
      (let ((text (enchiridion.channel.discord::run-admin-command
                   nil context "backup" '("sym-snap"))))
        (ok (or (search "non-regular" text) (search "backup:" text)))
        (ng (probe-file (merge-pathnames "backups/sym-snap/manifest.json" scratch))))
      (testing "identity refuses symlinks under safe bounded reader"
        (let ((id-text (enchiridion.channel.discord::run-admin-command
                        nil context "identity" '("persona"))))
          (ok (search "cannot read" id-text))))
      (testing "skills list ignores symlinked skills directory"
        (let ((outside-dir (merge-pathnames "outside-skills/" scratch)))
          (ensure-directories-exist outside-dir)
          (write-text-file (merge-pathnames "evil.lsp" outside-dir)
                           "(defparameter +trigger+ \"leaked\")")
          (sb-posix:symlink (namestring outside-dir)
                            (namestring (merge-pathnames "skills" scratch)))
          (let ((skills-text (enchiridion.channel.discord::run-admin-command
                              nil context "skills" '("list"))))
            (ok (search "no skills" skills-text))
            (ng (search "leaked" skills-text))))))))

(deftest context-command-previews-discord-channel ()
  (with-scratch-directory (scratch)
    (write-text-file (merge-pathnames "SOUL.md" scratch) "soul text")
    (let* ((agent (enchiridion.kernel:make-agent :name "test" :directory scratch))
           (context (enchiridion.channel.cli:make-command-context :directory scratch :agent agent))
           (text (enchiridion.channel.discord::run-admin-command
                  nil context "context" nil)))
      (ok (search "(discord)" text)))))
