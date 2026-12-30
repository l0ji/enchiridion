;;;; discord-commands.lsp --- Discord slash command schema, parsing, and admin dispatch.

(in-package #:enchiridion.channel.discord)

;;;; Command specifications.

(defparameter +commands+
  (list
   (list :name "health" :description "Show supervisor status, channels, and heartbeat")
   (list :name "doctor" :description "Check local dependencies, config, and broker")
   (list :name "pause" :description "Pause new supervisor work")
   (list :name "resume" :description "Reopen supervisor admission")
   (list :name "stop-if-idle" :description "Stop the supervisor when it is idle")
   (list :name "reload" :description "Verify and hot-reload plugins and skills")
   (list :name "heartbeat" :description "Turn background ticks on or off, or run one now"
         :options
         (list (list :type :string :name "action"
                     :description "Tick action (default on)"
                     :max-length 20 :choices '("on" "off" "run"))))
   (list :name "channels" :description "List, enable, replace, or disable channels"
         :allow-empty-options t
         :default-arguments '("list")
         :options
         (list (list :type :subcommand :name "list" :description "List channels")
               (list :type :subcommand :name "enable" :description "Enable a channel"
                     :options (list (list :type :string :name "name"
                                          :description "Channel name" :required t :max-length 16
                                          :choices '("cli" "http" "discord" "fluxer"))))
               (list :type :subcommand :name "replace" :description "Replace a channel"
                     :options (list (list :type :string :name "name"
                                          :description "Channel name" :required t :max-length 16
                                          :choices '("cli" "http" "discord" "fluxer"))))
               (list :type :subcommand :name "disable" :description "Disable a channel"
                     :options (list (list :type :string :name "name"
                                          :description "Channel name" :required t :max-length 16
                                          :choices '("cli" "http" "discord" "fluxer"))))))
   (list :name "version" :description "Show version and git provenance")
   (list :name "usage" :description "Show token usage by model, channel, and day")
   (list :name "budget" :description "Show tick and 24h background token caps")
   (list :name "providers" :description "List providers, show one, list models, or refresh"
         :allow-empty-options t
         :default-arguments '("list")
         :options
         (list (list :type :subcommand :name "list" :description "List providers")
               (list :type :subcommand :name "show" :description "Show one provider"
                     :options (list (list :type :string :name "id"
                                          :description "Provider id"
                                          :required t :max-length 100)))
               (list :type :subcommand :name "models" :description "List a provider's models"
                     :options (list (list :type :string :name "id"
                                          :description "Provider id"
                                          :required t :max-length 100)))
               (list :type :subcommand :name "refresh" :description "Refresh the provider catalog")))
   (list :name "router" :description "Inspect or clear provider and model cooldowns"
         :allow-empty-options t
         :default-arguments '("status")
         :options
         (list (list :type :subcommand :name "status" :description "Show active cooldowns")
               (list :type :subcommand :name "release" :description "Release active cooldowns"
                     :options (list (list :type :string :name "provider"
                                          :description "Provider id, or * for all" :default-before "model"
                                          :max-length 100)
                                    (list :type :string :name "model"
                                          :description "Model id, or * for all"
                                          :max-length 200)))))
   (list :name "secrets" :description "List loaded secret names and sources")
   (list :name "paperclips" :description "Review, reply to, or resolve agent paperclips"
         :options
         (list
          (list :type :subcommand :name "list" :description "List paperclips"
                :options (list (list :type :boolean :name "all"
                                     :description "Include closed paperclips"
                                     :flag "--all")))
          (list :type :subcommand :name "show" :description "Show one paperclip"
                :options (list (list :type :integer :name "id"
                                     :description "Paperclip id"
                                     :required t :min-value 1)))
          (list :type :subcommand :name "reply" :description "Reply to a paperclip"
                :options (list (list :type :integer :name "id"
                                     :description "Paperclip id"
                                     :required t :min-value 1)
                               (list :type :string :name "text"
                                     :description "Reply text"
                                     :required t :max-length 1000)))
          (list :type :subcommand :name "resolve" :description "Resolve a paperclip"
                :options (list (list :type :integer :name "id"
                                     :description "Paperclip id"
                                     :required t :min-value 1)
                               (list :type :string :name "note"
                                     :description "Optional resolution note"
                                     :max-length 1000)))
          (list :type :subcommand :name "dismiss" :description "Dismiss a paperclip"
                :options (list (list :type :integer :name "id"
                                     :description "Paperclip id"
                                     :required t :min-value 1)
                               (list :type :string :name "note"
                                     :description "Optional dismissal note"
                                     :max-length 1000)))
          (list :type :subcommand :name "vent" :description "File a paperclips vent"
                :options (list (list :type :string :name "topic"
                                     :description "Vent topic"
                                     :required t :max-length 20
                                     :choices '("harness" "tools" "memory" "channels"
                                                "workflow" "bug" "other"))
                               (list :type :string :name "title"
                                     :description "Short title"
                                     :required t :max-length 200)
                               (list :type :string :name "message"
                                     :description "What happened and what would fix it"
                                     :required t :max-length 1500)))))
   (list :name "tasks" :description "List, add, or remove background tasks"
         :allow-empty-options t
         :default-arguments '("list")
         :options
         (list (list :type :subcommand :name "list" :description "List background tasks"
                     :options (list (list :type :string :name "status"
                                          :description "Status filter"
                                          :max-length 20
                                          :choices '("pending" "running" "done" "failed"))))
               (list :type :subcommand :name "add" :description "Add a background task"
                     :options (list (list :type :string :name "text"
                                          :description "Task text"
                                          :required t :max-length 1000)))
               (list :type :subcommand :name "rm" :description "Remove a background task"
                     :options (list (list :type :integer :name "id"
                                          :description "Task id"
                                          :required t :min-value 1)))))
   (list :name "memory" :description "Search memory or inspect memory state"
         :options
         (list
          (list :type :subcommand :name "search" :description "Search memory and sessions"
                :options (list (list :type :string :name "query"
                                     :description "Search query"
                                     :required t :max-length 500)))
          (list :type :subcommand :name "status" :description "Show memory status")
          (list :type :subcommand :name "sim" :description "Show recent SIM entries")
          (list :type :subcommand :name "trace" :description "Inspect retrieval metadata"
                :options (list (list :type :integer :name "id"
                                     :description "Retrieval id"
                                     :min-value 1)))
          (list :type :subcommand :name "candidates" :description "List generations")
          (list :type :subcommand :name "gates" :description "Show generation gate checks"
                :options (list (list :type :integer :name "id"
                                     :description "Generation id"
                                     :required t :min-value 1)))
          (list :type :subcommand :name "canaries" :description "Show canary coverage")
          (list :type :subcommand :name "preflight" :description "Run T2 preflight")))
   (list :name "blocks" :description "Show memory block sizes and limits"
         :allow-empty-options t
         :default-arguments '("show")
         :options
         (list (list :type :subcommand :name "show" :description "Show block sizes and limits"
                     :options (list (list :type :string :name "name"
                                          :description "Block name"
                                          :max-length 100)))))
   (list :name "identity" :description "View SOUL.md, OPERATOR.md, or WORLD.md"
         :options
         (list (list :type :subcommand :name "persona" :description "View SOUL.md")
               (list :type :subcommand :name "operator" :description "View OPERATOR.md")
               (list :type :subcommand :name "world" :description "View WORLD.md")))
   (list :name "sessions" :description "List stored sessions with turn counts")
   (list :name "journey" :description "Inspect agent directory history (read-only)"
         :default-arguments '("list")
         :options
         (list (list :type :integer :name "n"
                     :description "Change number to show"
                     :flag "show" :min-value 1)))
   (list :name "context" :description "Preview the next turn prompt, blocks, and tools"
         :options
         (list (list :type :string :name "cue"
                     :description "Optional cue text"
                     :flag "--cue" :max-length 1000)))
   (list :name "quarantine" :description "Inspect or release quarantined memory entries"
         :allow-empty-options t
         :default-arguments '("list")
         :options
         (list (list :type :subcommand :name "list" :description "List quarantined entries")
               (list :type :subcommand :name "release" :description "Release quarantined entries"
                     :options (list (list :type :string :name "key"
                                          :description "Entry key, or all"
                                          :max-length 200)))))
   (list :name "tools" :description "List tools, hooks, or show a tool schema"
         :allow-empty-options t
         :default-arguments '("list")
         :options
         (list (list :type :subcommand :name "list" :description "List registered tools")
               (list :type :subcommand :name "show" :description "Show one tool schema"
                     :options (list (list :type :string :name "name"
                                          :description "Tool name"
                                          :required t :max-length 100)))
               (list :type :subcommand :name "hooks" :description "List lifecycle hooks"
                     :options (list (list :type :string :name "stage"
                                          :description "Optional hook stage"
                                          :max-length 64)))))
   (list :name "skills" :description "List agent skills or show one"
         :allow-empty-options t
         :default-arguments '("list")
         :options
         (list (list :type :subcommand :name "list" :description "List skills")
               (list :type :subcommand :name "show" :description "Show one skill file"
                     :options (list (list :type :integer :name "number"
                                          :description "Skill number"
                                          :required t :min-value 1)))))
   (list :name "backup" :description "Create a verified backup under the agent directory"
         :options
         (list (list :type :string :name "dest"
                     :description "Plain backup name under backups/"
                     :required t :max-length 64)))
   (list :name "presence" :description "Read or set the bot's presence"
         :allow-empty-options t
         :options
         (list (list :type :subcommand :name "status" :description "Show current presence")
               (list :type :subcommand :name "set" :description "Set presence text"
                     :options (list (list :type :string :name "text"
                                          :description "Presence text"
                                          :required t :max-length 128)))
               (list :type :subcommand :name "clear" :description "Clear presence text")))
   (list :name "logs" :description "Tail service logs"
         :options
         (list (list :type :integer :name "lines"
                     :description "Number of lines"
                     :flag "--lines" :min-value 1 :max-value 1000)
               (list :type :string :name "grep"
                     :description "Only lines matching this text"
                     :flag "--grep" :max-length 500)))
   (list :name "quiet" :description "Inspect or override quiet hours"
         :options
         (list (list :type :string :name "action"
                     :description "Quiet action (default status)"
                     :max-length 20 :choices '("status" "on" "off" "reset"))))
   (list :name "config" :description "Show a safe summary of startup config")
   (list :name "stop" :description "Cancel the turn in flight" :guild t)
   (list :name "ask" :description "Run one turn from the channel"
         :guild t :ephemeral nil
         :options
         (list (list :type :string :name "prompt"
                     :description "Prompt text"
                     :required t :max-length 4000)
               (list :type :boolean :name "ephemeral"
                     :description "Reply only to you"
                     :role :ephemeral)))
   (list :name "recall" :description "Search memory and files to answer a question"
         :guild t :ephemeral nil
         :options
         (list (list :type :string :name "question"
                     :description "Question to search and answer"
                     :required t :max-length 4000)))
   (list :name "digest" :description "Summarize messages since your last message"
         :guild t :ephemeral nil))
  "Slash command specifications shared by registration and parsing.")

;;;; Schema conversion.

(defun find-command-spec (name)
  "Return the command spec called NAME, or NIL."
  (find name +commands+ :key (lambda (spec) (getf spec :name)) :test #'string-equal))

(defun option-json-type (type)
  "Return the Discord JSON type number for option TYPE."
  (ecase type
    (:subcommand 1)
    (:string 3)
    (:integer 4)
    (:boolean 5)))

(defun choice-definition (choice)
  "Return one Discord choice table for CHOICE."
  (let ((table (make-hash-table :test #'equal)))
    (setf (gethash "name" table)
          (if (consp choice) (first choice) choice)
          (gethash "value" table)
          (if (consp choice) (second choice) choice))
    table))

(defun option-definition (spec)
  "Return SPEC as a Discord application command option hash table."
  (let ((table (make-hash-table :test #'equal)))
    (setf (gethash "name" table) (getf spec :name)
          (gethash "description" table) (getf spec :description)
          (gethash "type" table) (option-json-type (getf spec :type)))
    (when (getf spec :required)
      (setf (gethash "required" table) t))
    (when (getf spec :min-length)
      (setf (gethash "min_length" table) (getf spec :min-length)))
    (when (getf spec :max-length)
      (setf (gethash "max_length" table) (getf spec :max-length)))
    (when (getf spec :min-value)
      (setf (gethash "min_value" table) (getf spec :min-value)))
    (when (getf spec :max-value)
      (setf (gethash "max_value" table) (getf spec :max-value)))
    (let ((choices (getf spec :choices)))
      (when choices
        (setf (gethash "choices" table)
              (coerce (mapcar #'choice-definition choices) 'vector))))
    (let ((options (getf spec :options)))
      (when options
        (setf (gethash "options" table)
              (coerce (mapcar #'option-definition options) 'vector))))
    table))

(defun command-definition (spec &key integration-types contexts default-member-permissions)
  "Return SPEC as a Discord application command hash table."
  (let ((table (make-hash-table :test #'equal)))
    (setf (gethash "name" table) (getf spec :name)
          (gethash "description" table) (getf spec :description)
          (gethash "type" table) 1)
    (when integration-types
      (setf (gethash "integration_types" table) integration-types))
    (when contexts
      (setf (gethash "contexts" table) contexts))
    (when default-member-permissions
      (setf (gethash "default_member_permissions" table) default-member-permissions))
    (let ((options (getf spec :options)))
      (when options
        (setf (gethash "options" table)
              (coerce (mapcar #'option-definition options) 'vector))))
    table))

(defun command-definitions (&key guild-only-p integration-types contexts default-member-permissions)
  "Return the Discord application command definitions as a vector of hash tables.
When GUILD-ONLY-P is true, include only commands marked :GUILD T."
  (let ((specs (if guild-only-p
                   (remove-if-not (lambda (spec) (getf spec :guild)) +commands+)
                   +commands+)))
    (coerce (mapcar (lambda (spec)
                      (command-definition spec
                                          :integration-types integration-types
                                          :contexts contexts
                                          :default-member-permissions default-member-permissions))
                    specs)
            'vector)))

;;;; Interaction parsing.

(defun proper-plist-p (value)
  "Return T when VALUE is a proper list of even length."
  (and (listp value)
       (let ((length (list-length value)))
         (and length (evenp length)))))

(defun option-value (plist key)
  "Return the value at KEY in PLIST and whether KEY was present."
  (loop for rest on plist by #'cddr
        when (eq (first rest) key)
          return (values (second rest) t)
        finally (return (values nil nil))))

(defun validate-options-list (options)
  "Check that OPTIONS is a list of named option plists."
  (cond
    ((null options) nil)
    ((not (and (listp options) (list-length options)))
     (error "Discord command options must be a list."))
    (t
     (dolist (option options)
       (unless (proper-plist-p option)
         (error "Each Discord command option must be an object."))
       (let ((name (getf option :name)))
         (unless (and (stringp name) (plusp (length name)))
           (error "Each Discord command option needs a non-empty name.")))))))

(defun find-specified-option (name specs)
  "Return the spec in SPECS whose name matches NAME, or NIL."
  (find name specs :key (lambda (spec) (getf spec :name)) :test #'string-equal))

(defun validate-option-value (spec option)
  "Check that OPTION supplies a valid value for SPEC."
  (multiple-value-bind (value present)
      (option-value option :value)
    (unless present
      (error "Option ~A is missing a value." (getf spec :name)))
    (ecase (getf spec :type)
      (:string
       (unless (stringp value)
         (error "Option ~A must be a string." (getf spec :name)))
       (let ((minimum (getf spec :min-length))
             (maximum (getf spec :max-length)))
         (when (and minimum (< (length value) minimum))
           (error "Option ~A is shorter than ~D characters." (getf spec :name) minimum))
         (when (and maximum (> (length value) maximum))
           (error "Option ~A is longer than ~D characters." (getf spec :name) maximum)))
       (when (and (getf spec :required) (zerop (length value)))
         (error "Option ~A must not be empty." (getf spec :name))))
      (:integer
       (unless (integerp value)
         (error "Option ~A must be an integer." (getf spec :name)))
       (let ((minimum (getf spec :min-value))
             (maximum (getf spec :max-value)))
         (when (and minimum (< value minimum))
           (error "Option ~A must be at least ~D." (getf spec :name) minimum))
         (when (and maximum (> value maximum))
           (error "Option ~A must be at most ~D." (getf spec :name) maximum))))
      (:boolean
       (unless (or (eq value t) (null value))
         (error "Option ~A must be a boolean." (getf spec :name)))))
    (let ((choices (getf spec :choices)))
      (when choices
        (unless (member value choices
                        :test (ecase (getf spec :type)
                                (:string #'string=)
                                (:integer #'eql)
                                (:boolean #'eql)))
          (error "Option ~A must be one of ~{~A~^, ~}."
                 (getf spec :name) choices))))))

(defun parse-plain-options (options specs ephemeral)
  "Validate options and emit CLI arguments in schema order."
  (validate-options-list options)
  (let ((entries nil) (arguments nil))
    (dolist (option options)
      (let* ((name (getf option :name))
             (spec (find-specified-option name specs)))
        (unless spec (error "Unknown option ~A." name))
        (when (assoc name entries :test #'string-equal)
          (error "Duplicate option ~A." name))
        (let ((type (option-json-type (getf spec :type))))
          (unless (eql (getf option :type type) type)
            (error "Option ~A has the wrong type." name)))
        (validate-option-value spec option)
        (push (cons name (getf option :value)) entries)))
    (dolist (spec specs)
      (let* ((name (getf spec :name))
             (entry (assoc name entries :test #'string-equal))
             (value (cdr entry))
             (flag (getf spec :flag)))
        (cond ((not entry)
               (when (getf spec :required) (error "Missing required option ~A." name))
               (when (and (getf spec :default-before)
                          (assoc (getf spec :default-before) entries :test #'string-equal))
                 (push "*" arguments)))
              ((eq (getf spec :role) :ephemeral) (setf ephemeral value))
              ((eq (getf spec :type) :boolean) (when (and value flag) (push flag arguments)))
              (t (when flag (push flag arguments))
                 (push (princ-to-string value) arguments)))))
    (values (nreverse arguments) ephemeral)))

(defun parse-command (data)
  "Return a validated command name, its arguments and the response visibility."
  (unless (and (proper-plist-p data) (stringp (getf data :name)))
    (error "Missing command name."))
  (let* ((name (string-downcase (getf data :name)))
         (spec (find-command-spec name))
         (options (getf data :options))
         (specs (getf spec :options))
         (private (getf spec :ephemeral t)))
    (unless spec (error "Unknown command ~A." name))
    (cond
      ((and (null options) (getf spec :allow-empty-options))
       (values name (copy-list (getf spec :default-arguments)) private))
      ((eq (getf (first specs) :type) :subcommand)
       (validate-options-list options)
       (let* ((option (first options))
              (sub (find-specified-option (getf option :name) specs)))
         (unless (and sub (null (rest options)) (eql 1 (getf option :type 1)))
           (error "Expected one subcommand for ~A." name))
         (let ((args (parse-plain-options (getf option :options) (getf sub :options) private)))
           (values name (cons (getf sub :name) args) private))))
      (t
       (multiple-value-bind (args ephemeral) (parse-plain-options options specs private)
         (values name (or args (getf spec :default-arguments)) ephemeral))))))

;;;; Admin dispatch.

(defparameter +admin-commands+
  '("health" "pause" "resume" "stop-if-idle" "reload" "heartbeat"
    "channels" "version" "usage" "budget" "providers" "router" "secrets"
    "paperclips" "tasks" "memory" "blocks" "identity" "sessions" "journey"
    "context" "quarantine" "tools" "skills" "backup")
  "Slash commands dispatched through the shared CLI command table.")

(defparameter +extra-commands+
  '("doctor" "presence" "logs" "quiet" "config" "stop")
  "Slash commands implemented by the Discord operations module.")

(defun mutating-admin-command-p (name arguments)
  "Return T when slash command NAME with ARGUMENTS mutates agent or runtime state
and should be refused while admission is paused."
  (let ((cmd (string-downcase (or name "")))
        (sub (string-downcase (or (first arguments) ""))))
    (not (null
          (cond
            ((string= cmd "backup") t)
            ((string= cmd "tasks") (member sub '("add" "rm") :test #'string=))
            ((string= cmd "quarantine") (string= sub "release"))
            ((string= cmd "paperclips") (member sub '("reply" "resolve" "dismiss" "vent") :test #'string=))
            ((string= cmd "presence") (member sub '("set" "clear") :test #'string=))
            ((string= cmd "quiet") (member sub '("on" "off" "reset" "auto" "config") :test #'string=))
            ((string= cmd "router") (string= sub "release"))
            ((string= cmd "providers") (string= sub "refresh"))
            (t nil))))))

(defun extra-command-p (name arguments)
  "Return T when NAME and ARGUMENTS belong to the Discord operations module."
  (or (member name +extra-commands+ :test #'string=)
      (and (string= name "paperclips")
           (string-equal (first arguments) "vent"))))

(defun resolve-backup-destination (context dest)
  "Return a fresh leaf path under AGENT-DIRECTORY/backups, or signal.
DEST must be a plain name: no separators, no leading dot, and no existing entry."
  (unless (and (stringp dest) (plusp (length dest)))
    (error "Backup needs a destination name."))
  (when (or (member dest '("." "..") :test #'string=)
            (char= #\. (char dest 0))
            (find #\/ dest)
            (find #\\ dest))
    (error "Backup destination must be a plain name under backups/."))
  (unless (every (lambda (character)
                   (find character "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_."))
                 dest)
    (error "Backup destination must use only letters, digits, dot, dash, or underscore."))
  (let* ((agent (uiop:ensure-directory-pathname
                 (or (enchiridion.channel.cli:command-context-directory context)
                     (enchiridion:agent-directory))))
         (agent-entry (enchiridion.memory::strip-trailing-slash agent))
         (backups-entry (merge-pathnames "backups" agent))
         (backups-kind (enchiridion.compat:file-kind backups-entry))
         (destination-entry (merge-pathnames dest
                                             (uiop:ensure-directory-pathname backups-entry))))
    (unless (eq (enchiridion.compat:file-kind agent-entry) :directory)
      (error "Agent directory is not a real directory: ~A" agent))
    (when (and backups-kind (not (eq backups-kind :directory)))
      (error "Approved backups directory is not a directory: ~A" backups-entry))
    (when (enchiridion.compat:file-kind destination-entry)
      (error "Backup destination already exists: ~A" destination-entry))
    (uiop:ensure-directory-pathname destination-entry)))

(defun run-memory-search (context query)
  "Search CONTEXT's store for QUERY and return the CLI-shaped text.
Direct search avoids the CLI's bare-query path where a query like build could
select a mutating action."
  (let ((store (enchiridion.channel.cli:command-context-store context)))
    (unless store
      (return-from run-memory-search
        "memory needs the memory store, and none is open in this process."))
    (let ((memories (ignore-errors (enchiridion.memory.store:search-memories store query)))
          (turns (ignore-errors (enchiridion.memory.store:search-sessions store query))))
      (with-output-to-string (stream)
        (let ((*standard-output* stream))
          (format stream "memories: ~D~%" (length memories))
          (dolist (row memories) (enchiridion.channel.cli::print-row row))
          (format stream "turns: ~D~%" (length turns))
          (dolist (row turns) (enchiridion.channel.cli::print-row row)))))))

(defun run-backup-command (context arguments)
  "Run live online /backup directly via CREATE-BACKUP without altering CLI arity."
  (unless (= 1 (length arguments))
    (error "backup takes one destination name."))
  (let* ((dir (or (enchiridion.channel.cli:command-context-directory context)
                  (enchiridion:agent-directory)))
         (store (and context (enchiridion.channel.cli:command-context-store context)))
         (cfg (and context (enchiridion.channel.cli:command-context-config context)))
         (configured-db (and cfg (enchiridion:config-memory-db cfg)))
         (db-path (or (and store (enchiridion.memory.store:store-path store))
                      (and (stringp configured-db) (plusp (length configured-db))
                           (pathname configured-db))))
         (dest (resolve-backup-destination context (first arguments))))
    (handler-case
        (let ((result (enchiridion.memory:create-backup
                       (pathname dir) dest :online-p t :db-path db-path)))
          (format nil "Backed up ~D file~:P to ~A"
                  (length (getf result :files)) (getf result :directory)))
      (error (c)
        (format nil "backup: ~A"
                (or (and (typep c 'enchiridion.errors:enchiridion-error)
                         (enchiridion.errors:error-detail c))
                    c))))))

(defun run-blocks-command (context arguments)
  "Run read-only blocks slash command ARGUMENTS and return text.
A block name prints that block's file; no name prints sizes and limits."
  (cond
    ((null arguments)
     (run-cli-captured context "blocks" '("show")))
    ((and (string-equal (first arguments) "show")
          (<= (length arguments) 2))
     (let ((name (second arguments)))
       (if (null name)
           (run-cli-captured context "blocks" '("show"))
           (let ((entry (find name enchiridion.channel.cli::+block-files+
                              :key #'first :test #'string-equal)))
             (unless entry
               (error "Unknown block ~A. Use one of ~{~A~^, ~}."
                      name
                      (mapcar #'first enchiridion.channel.cli::+block-files+)))
             (let ((output
                     (with-output-to-string (stream)
                       (let ((*standard-output* stream)
                             (enchiridion.channel.cli:*command-context* context))
                         (enchiridion.channel.cli::show-or-edit
                          nil (first entry) (cdr entry))))))
               (string-trim '(#\Newline #\Return #\Tab #\Space) output))))))
    (t
     (error "blocks is read-only from Discord; use show [name]."))))

(defun run-memory-command (context arguments)
  "Run read-only memory slash command ARGUMENTS and return text."
  (when (null arguments)
    (error "memory requires a subcommand."))
  (let* ((action (string-downcase (first arguments)))
         (rest (rest arguments)))
    (cond
      ((string= action "search")
       (when (or (null rest) (rest rest))
         (error "memory search takes one query."))
       (run-memory-search context (first rest)))
      ((member action '("status" "sim" "candidates" "gates" "trace" "canaries"
                        "preflight")
               :test #'string=)
       (when (and (string= action "canaries") rest)
         (error "memory canaries takes no arguments from Discord."))
       (run-cli-captured context "memory" (cons action rest)))
      (t
       (error "memory action ~A is not available from Discord." action)))))

(defun translate-admin-command (context name arguments)
  "Return (VALUES CLI-NAME CLI-ARGUMENTS) for admin slash NAME and ARGUMENTS.
The schema owns option shapes; this enforces the read-only allowlist and
performs the identity and context transformations."
  (declare (ignore context))
  (cond
    ((string= name "identity")
     (let ((target (string-downcase (or (first arguments) ""))))
       (unless (and (= 1 (length arguments))
                    (member target '("persona" "operator" "world") :test #'string=))
         (error "identity takes persona, operator, or world."))
       (values target '("show"))))
    ((string= name "journey")
     (unless (or (null arguments)
                 (member (string-downcase (first arguments))
                         '("list" "show") :test #'string=))
       (error "journey is read-only from Discord."))
     (values "journey" arguments))
    ((string= name "context")
     (unless (or (null arguments)
                 (and (= 2 (length arguments))
                      (string= (first arguments) "--cue")
                      (plusp (length (second arguments)))))
       (error "context takes an optional cue."))
     (values "context" (append (list "--channel" "discord") arguments)))
    ((string= name "backup")
     (error "backup must be dispatched through RUN-BACKUP-COMMAND."))
    (t (values name arguments))))

(defun run-cli-captured (context name arguments)
  "Run CLI command NAME with ARGUMENTS under CONTEXT and return its output."
  (let* ((status nil)
         (output
           (with-output-to-string (stream)
             (let ((*standard-output* stream)
                   (enchiridion.channel.cli:*command-context* context))
               (setf status (enchiridion.channel.cli:run-command name arguments)))))
         (text (string-trim '(#\Newline #\Return #\Tab #\Space) output)))
    (if (plusp (length text))
        text
        (format nil "~A finished with status ~D." name status))))

(defun scrubbed-text (text)
  "Return TEXT as a string with loaded secrets scrubbed."
  (let ((string (cond
                  ((stringp text) text)
                  ((null text) "")
                  (t (princ-to-string text)))))
    (enchiridion.llm.secrets:scrub string)))

(defun run-admin-command (channel context name arguments)
  "Run slash command NAME with ARGUMENTS and return reply text.

Admin commands go through the shared CLI table with output captured and
secrets scrubbed. Operational additions are forwarded to RUN-EXTRA-COMMAND.
Unknown commands and disallowed forms return a short refusal text."
  (handler-case
      (scrubbed-text
       (let ((normalized (string-downcase name))
             (enchiridion.channel.cli::*safe-read-max-bytes* 65536))
         (cond
           ((extra-command-p normalized arguments)
            (when (and (string= normalized "paperclips")
                       (< (length arguments) 4))
              (error "paperclips vent needs a topic, title, and message."))
            (run-extra-command channel context normalized arguments))
           ((not (member normalized +admin-commands+ :test #'string=))
            (error "~A is not available from Discord." normalized))
           ((string= normalized "memory")
            (run-memory-command context arguments))
           ((string= normalized "blocks")
            (run-blocks-command context arguments))
           ((string= normalized "backup")
            (run-backup-command context arguments))
           (t
            (multiple-value-bind (cli-name cli-arguments)
                (translate-admin-command context normalized arguments)
              (run-cli-captured context cli-name cli-arguments))))))
    (error (condition)
      (scrubbed-text (format nil "~A" condition)))))
