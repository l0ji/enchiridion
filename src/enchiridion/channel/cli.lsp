;;;; cli.lsp --- Shared command table and REPL for shell and interactive use.

(in-package #:enchiridion.channel.cli)

;;;; Context.

(defstruct command-context
  (directory nil :type t)                  ; agent directory
  (config nil :type t)                     ; active configuration
  (store nil :type t)                      ; open memory store
  (agent nil :type t)                      ; live agent, or NIL
  (session nil :type t)                    ; live session, or NIL
  (broker nil :type t)                     ; broker handle, or NIL
  (generation nil :type (or null integer)) ; loaded plugin generation
  (supervisor nil :type t)                 ; process-owned supervisor
  (channel nil :type t)                    ; originating channel
  (respond nil :type (or null function))   ; string -> turn exit status
  (cancel nil :type (or null function))    ; cancel turn in flight
  ;; (text steer cancel-p) -> exit status; runs a turn on a REPL worker
  (respond-interactive nil :type (or null function)))

(defparameter *command-context* (make-command-context)
  "Live state bound around RUN-COMMAND and RUN-REPL.")

(defvar *repl-p* nil
  "True when evaluating a command from the REPL rather than the shell.")

(declaim (special *commands*))

;;;; Small helpers.

(declaim (ftype (function (string &rest t) null) say))

(defun say (control &rest arguments)
  "Write one line to the command output and return NIL."
  (apply #'format *standard-output* control arguments)
  (terpri *standard-output*)
  nil)

(declaim (ftype (function (t) string) command-label))

(defun command-label (name)
  "Return NAME as the operator types it: /name at the REPL, name at a shell.

A table row holds a bare name, because the table does not know which surface is
reading it. Every line that tells the operator to type a command goes through
here, so the REPL and the shell each name the command their own way."
  (if *repl-p*
      (concatenate 'string "/" (string name))
      (string name)))

(declaim (ftype (function (t) t) strip-command-slash))

(defun strip-command-slash (name)
  "Return NAME without one leading slash, so /help and help name the same row.

A name that is not a string, or has no slash, is returned unchanged."
  (if (and (stringp name) (plusp (length name)) (char= #\/ (char name 0)))
      (subseq name 1)
      name))

(declaim (ftype (function () t) context))

(defun context ()
  "Return the command context the caller bound."
  *command-context*)

(declaim (ftype (function () (or string pathname)) context-directory))

(defun context-directory ()
  "Return the agent directory this command works in."
  (or (command-context-directory (context)) (enchiridion:agent-directory)))

(declaim (ftype (function () pathname) agent-root))

(defun agent-root ()
  "Return the agent directory as a directory pathname."
  (uiop:ensure-directory-pathname (context-directory)))

(declaim (ftype (function (string) (or null integer)) require-respond))

(defun require-respond (command)
  "Return 1 after one readable line when COMMAND has no live agent, else NIL."
  (unless (command-context-respond (context))
    ;; CHAT is shell-only, so it is named the way a shell invocation names it
    ;; and not through COMMAND-LABEL: the fix is to leave the REPL, which the
    ;; slash form would not say.
    (say "~A needs a live agent. Start one with `enchiridion chat` in a shell, or run `ask`."
         (command-label command))
    1))

(declaim (ftype (function (string) (or null integer)) require-store))

(defun require-store (command)
  "Return 1 after one readable line when COMMAND has no store, else NIL."
  (unless (command-context-store (context))
    (say "~A needs the memory store, and none is open in this process."
         (command-label command))
    1))

(declaim (ftype (function () t) supervisor-status))

(defun supervisor-status ()
  "Return the status a live supervisor wrote, or NIL when none is running."
  (let ((status (enchiridion.supervisor:read-status)))
    (when (enchiridion.supervisor:status-fresh-p status)
      status)))

(declaim (ftype (function (string) integer) no-supervisor))

(defun no-supervisor (command)
  "Say that COMMAND found no running supervisor and return 1."
  (say "~A: no supervisor is running, so nothing was asked."
       (command-label command))
  1)

(declaim (ftype (function (t) integer) report-control))

(defun report-control (status)
  "Print the one line a supervisor wrote back about STATUS and return 0."
  (let ((report (enchiridion.supervisor:status-report status)))
    (when report (say "~A" report)))
  (say "generation ~A." (enchiridion.supervisor:status-generation status))
  0)

(declaim (ftype (function (string t) integer) report-unanswered))

(defun report-unanswered (command detail)
  "Say that COMMAND was sent and not answered within the wait, and return 1.

The request is still queued or being handled, so this is not the absence of a
supervisor; an operator who reads it that way starts a second one. The answer
that eventually lands is in the status file."
  (say "~A: the supervisor did not answer within ~D second~:P."
       (command-label command)
       enchiridion.supervisor:+control-wait-seconds+)
  (when (and (stringp detail) (plusp (length detail)))
    (say "  ~A" detail))
  (say "  the answer lands in the status file; `enchiridion health` prints it.")
  1)

(declaim (ftype (function (string t t t) integer) report-control-state))

(defun report-control-state (command status state detail)
  "Print the outcome of a control request and return its exit status.

STATUS and STATE are REQUEST-CONTROL's first two values. A refused generation is
an answer, so it is reported and the status is 1."
  (case state
    (:no-supervisor (no-supervisor command))
    (:answered (if (enchiridion.supervisor:status-report-ok-p status)
                   (report-control status)
                   (progn (report-control status) 1)))
    (t (report-unanswered command detail))))

(declaim (ftype (function (t) string) status-channel-line))

(defun status-channel-line (row)
  "Return one line for ROW, a channel entry from the status file."
  (if (hash-table-p row)
      (format nil "~A ~A" (gethash "name" row) (gethash "state" row))
      (format nil "~A" row)))

(declaim (ftype (function (list) string) join-arguments))

(defun join-arguments (arguments)
  "Return ARGUMENTS joined by single spaces."
  (format nil "~{~A~^ ~}" arguments))

(declaim (ftype (function (string) list) split-line))

(defun split-line (line)
  "Split LINE on spaces, dropping the empty parts a run of spaces leaves."
  (remove-if (lambda (part) (zerop (length part)))
             (uiop:split-string line :separator " ")))

(declaim (ftype (function (t) (or null integer)) parse-index))

(defun parse-index (text)
  "Return TEXT as a positive integer, or NIL when it is not one."
  (let ((number (and (stringp text) (parse-integer text :junk-allowed t))))
    (and number (plusp number) number)))

(defparameter *safe-read-max-bytes* 262144
  "Maximum bytes SAFE-READ-FILE reads from a regular file.")

(declaim (ftype (function (t) string) safe-read-file))

(defun safe-read-file (path)
  "Return regular file PATH as a bounded string without following symlinks."
  (handler-case
      (multiple-value-bind (text truncated-p)
          (enchiridion.compat:read-regular-file-bounded path *safe-read-max-bytes*)
        (if truncated-p
            (format nil "~A~%[truncated at ~D bytes]" text *safe-read-max-bytes*)
            text))
    (error (condition) (format nil "cannot read ~A: ~A" path condition))))

(declaim (ftype (function (t) boolean) lisp-source-p))

(defun lisp-source-p (path)
  "Return T when PATH is a .lsp file whose name does not start with a dot."
  (let ((name (file-namestring path)))
    (and (plusp (length name))
         (not (char= #\. (char name 0)))
         (equal "lsp" (string-downcase (or (pathname-type path) ""))))))

(declaim (ftype (function (string) list) agent-files-in))

(defun agent-files-in (subdirectory)
  "Return the Lisp files directly under real directory SUBDIRECTORY of the agent directory."
  (let* ((root (agent-root))
         (path (merge-pathnames subdirectory root))
         (entry (enchiridion.memory::strip-trailing-slash path)))
    (when (eq (enchiridion.compat:file-kind entry) :directory)
      (sort (remove-if-not (lambda (p)
                             (and (lisp-source-p p)
                                  (eq (enchiridion.compat:file-kind p) :file)))
                           (uiop:directory-files path))
            #'string< :key #'file-namestring))))

(declaim (ftype (function (list) integer) list-numbered))

(defun list-numbered (files)
  "Print FILES numbered from one and return how many there were."
  (loop for file in files
        for index from 1
        do (say "~2D. ~A" index (file-namestring file)))
  (length files))

(declaim (ftype (function (list t) integer) show-numbered))

(defun show-numbered (files argument)
  "Print the file ARGUMENT names in FILES, counting from one."
  (let ((index (parse-index argument)))
    (unless index
      (say "expected the number of an entry.")
      (return-from show-numbered 2))
    (let ((file (nth (1- index) files)))
      (unless file
        (say "there is no entry ~D." index)
        (return-from show-numbered 1))
      (say "~A" (safe-read-file file))
      0)))

(declaim (ftype (function ((or list enchiridion.memory.store:turn-row)) null) print-row))

(defun print-row (row)
  "Print ROW, a store plist or a turn row, one column per line, and return NIL.
A session search returns turn rows, and printing one as a plist failed on the
first turn it found."
  (let ((row (if (typep row 'enchiridion.memory.store:turn-row)
                 (list :id (enchiridion.memory.store:turn-row-id row)
                       :session (enchiridion.memory.store:turn-row-session row)
                       :role (enchiridion.memory.store:turn-row-role row)
                       :channel (enchiridion.memory.store:turn-row-channel row)
                       :ts (enchiridion.memory.store:turn-row-ts row)
                       :body (enchiridion.memory.store:turn-row-body row))
                 row)))
    (loop for (key value) on row by #'cddr
          do (say "  ~(~A~): ~A" key value)))
  nil)

(declaim (ftype (function (t integer) (or null string)) revision-at))

(defun revision-at (directory index)
  "Return the revision at 1-based INDEX in DIRECTORY's log, or NIL."
  (let ((log (ignore-errors (enchiridion.git:git-log directory :limit index))))
    (let ((entry (nth (1- index) log)))
      (and entry (car entry)))))

(declaim (ftype (function (t (or null string)) (or null string)) resolve-revision))

(defun resolve-revision (directory argument)
  "Return the revision ARGUMENT names: a 1-based log position, or a hash."
  (let ((index (parse-index argument)))
    (if index (revision-at directory index) argument)))

;;;; The table and its lookups.
;;;;
;;;; The handlers come first in the file only because a row names one; the
;;;; lookups below read *COMMANDS*, which is filled at the foot of the file.

(declaim (ftype (function () list) command-table))

(defun command-table ()
  "Return the shared command table: one row per command.

A row is (name minimum maximum handler summary requirements). MAXIMUM is NIL
for a command that takes any number of arguments, which only ASK and MEMORY do,
because their argument is free text. REQUIREMENTS is a plist of :DEFAULT and
:ACTIONS; see COMMAND-REQUIREMENTS."
  *commands*)

(declaim (ftype (function (t) (or null list)) find-command))

(defun find-command (name)
  "Return the command row called NAME, or NIL. NAME is a string or a symbol."
  (find (string name) *commands* :key #'first :test #'string-equal))

(declaim (ftype (function () list) command-names))

(defun command-names ()
  "Return every command name, in table order."
  (mapcar #'first *commands*))

(declaim (ftype (function (list) string) arity-text))

(defun arity-text (row)
  "Return a short phrase for how many arguments ROW takes."
  (let ((minimum (second row))
        (maximum (third row)))
    (cond
      ((and (zerop minimum) (eql 0 maximum)) "no arguments")
      ((null maximum) (format nil "at least ~D argument~:P" minimum))
      ((= minimum maximum) (format nil "exactly ~D argument~:P" minimum))
      (t (format nil "~D to ~D arguments" minimum maximum)))))

(declaim (ftype (function (t &optional list) (values list boolean))
                command-requirements))

(defun command-requirements (name &optional arguments)
  "Return NAME's capabilities and whether NAME is a command.

The first value is a list of keywords from the row's REQUIREMENTS plist. When
ARGUMENTS selects an action whose requirements differ, that action's list is
returned; otherwise the :DEFAULT list is. The second value is NIL for an
unknown NAME. This function reads metadata only: it does not validate arity,
dispatch a handler, or load anything."
  (let ((row (find-command name)))
    (if (null row)
        (values nil nil)
        (let* ((spec (sixth row))
               (action (and arguments (first arguments)
                            (string-downcase (string (first arguments)))))
               (entry (and action (assoc action (getf spec :actions)
                                         :test #'string=))))
          (values (if entry (cdr entry) (getf spec :default)) t)))))

(declaim (ftype (function (t list) (or null string)) command-problem))

(defun command-problem (name arguments)
  "Return NIL when NAME and ARGUMENTS may be dispatched, else one line.

The line is the one RUN-COMMAND prints for an unknown command or an argument
count outside the table's range. It is returned rather than printed so a shell
entry point can reject the call before loading configuration, and RUN-COMMAND
reuses it so the messages cannot drift. Subcommand actions are not validated
here: their handlers own that refusal."
  (let ((row (find-command name)))
    (unless row
      (return-from command-problem
        (format nil "There is no command called ~A. Try `~A`."
                name (command-label "help"))))
    (let ((count (length arguments))
          (minimum (second row))
          (maximum (third row)))
      (unless (and (>= count minimum) (or (null maximum) (<= count maximum)))
        (format nil "~A takes ~A; got ~D."
                (command-label (first row)) (arity-text row) count)))))

(defparameter +repl-only-commands+
  '(("stop" "Cancel the turn in flight")
    ("quit" "Leave the REPL")
    ("who" "Show the active channel and supervisor state"))
  "Commands available only in the REPL, as (name summary).")

(defparameter +not-in-repl+ '("chat" "serve")
  "Shell-only commands omitted from REPL help.")

(defparameter +help-groups+
  '(("Run" "init" "chat" "ask" "serve")
    ("Agent and memory" "persona" "operator" "world" "blocks" "bootstrap"
     "memory" "forget" "sessions" "journey" "undo" "tasks")
    ("Tools, skills, and providers" "skills" "tools" "providers" "auth" "secrets"
     "usage" "budget")
    ("Supervisor and diagnostics" "health" "paperclips" "context" "router"
     "quarantine" "backup" "restore" "stop-if-idle"
     "pause" "resume" "reload" "channels" "heartbeat"
     "doctor" "check" "version" "help"))
  "Display order and section headings for `help`.")

(defparameter +command-help-details+
  '(("init"
     ("init [dir]" "Create the agent directory and seed files (never overwrites existing files)."))
    ("ask"
     ("ask [--attach FILE]... <prompt...>" "Run one turn, optionally attaching files, and print the reply to stdout."))
    ("check"
     ("check" "Compile all system files and entry scripts with warnings as errors (requires Nix)."))
    ("skills"
     ("skills [list]" "List .lsp skills under skills/ with their triggers (default).")
     ("skills show <n>" "Print the Nth skill file."))
    ("tools"
     ("tools [list]" "List registered tools with schema token estimates (default).")
     ("tools show <name>" "Print one tool's JSON schema.")
     ("tools hooks [stage]" "List registered runtime lifecycle hooks, optionally filtered by stage."))
    ("blocks"
     ("blocks [show]" "Show memory blocks with character counts and limits (default).")
     ("blocks edit <n>" "Print the path of the Nth memory block file."))
    ("persona"
     ("persona [show]" "Print SOUL.md (default).")
     ("persona edit" "Print the path to SOUL.md."))
    ("operator"
     ("operator [show]" "Print OPERATOR.md (default).")
     ("operator edit" "Print the path to OPERATOR.md."))
    ("world"
     ("world [show]" "Print WORLD.md (default).")
     ("world edit" "Print the path to WORLD.md."))
    ("memory"
     ("memory <query...>" "Full-text search over saved memories and past turns.")
     ("memory status" "Show episode counts, live generation, and retrieval switches.")
     ("memory sim" "List recent Self-Improvement Memory (SIM) problems and attempts.")
     ("memory trace [id [--show-pack]]" "List recent retrievals or show references; --show-pack prints the exact captured block.")
     ("memory preflight" "Check T2 promotion readiness without building a candidate.")
     ("memory candidates" "List all generations and their gate verdicts.")
     ("memory gates <id>" "Show gate check results for generation ID.")
     ("memory build" "Derive the next batch of episodes for a candidate generation.")
     ("memory promote <id>" "Run promotion gates on candidate ID.")
     ("memory regate <id>" "Re-run promotion gates on a quarantined generation.")
     ("memory adopt <id>" "Make a completed generation live without the gates (operator override).")
     ("memory rollback <id>" "Roll back a live generation to its parent.")
     ("memory canaries" "List configured, approved, and shadow canary checks.")
     ("memory canaries approve|discard|revoke <id>" "Approve, discard, or revoke a canary.")
     ("memory import <file>" "Import turns from a JSON Lines file.")
     ("memory export --session <id> [--up-to <ep>] [--exclude <ids>] [--dry-run]"
      "Export a session (or prefix) as JSON Lines.")
     ("memory replay <id> [budget] [probes.tsv]"
      "Replay retrieval for candidate ID against live and raw history."))
    ("forget"
     ("forget <channel> <account-id>" "Delete the private history and note for this account and its links."))
    ("sessions"
     ("sessions" "List stored sessions with their turn counts."))
    ("journey"
     ("journey [list]" "List recent commits in the agent directory (default).")
     ("journey show <rev>" "Show a commit by 1-based index or git hash.")
     ("journey edit <rev>" "Print the agent directory and revision to edit by hand.")
     ("journey rm <rev>" "Revert a commit by 1-based index or git hash."))
    ("undo"
     ("undo <n|rev>" "Revert the Nth most recent commit (or git hash) in the agent directory."))
    ("usage"
     ("usage" "Show token usage (input, output, cache read/write) by model, channel, and day."))
    ("budget"
     ("budget" "Show configured tick and 24-hour background token caps."))
    ("tasks"
     ("tasks [list [pending|running|done|failed]]" "List queued background tasks (default).")
     ("tasks add <text...>" "Queue a new background task.")
     ("tasks rm <id>" "Remove a task by numeric ID."))
    ("auth"
     ("auth status [provider]" "Show OAuth/subscription login status.")
     ("auth login <provider> [--callback URL]" "Sign in to an OAuth/subscription provider.")
     ("auth logout <provider>" "Remove stored OAuth credentials for a provider."))
    ("secrets"
     ("secrets" "List loaded secret names, sources, and secrets file status (never values)."))
    ("providers"
     ("providers [list]" "List known providers, endpoints, and key status (default).")
     ("providers show <id>" "Show the merged configuration row for provider ID.")
     ("providers models <id>" "Fetch and list models available to your key for provider ID.")
     ("providers refresh" "Fetch the latest provider catalog from models.dev."))
    ("version"
     ("version" "Show the version, source path, git branch, and HEAD commit."))
    ("help"
     ("help [command]" "List all commands, or show usage and subcommands for one."))
    ("bootstrap"
     ("bootstrap [status]" "Show current bootstrap progress (default).")
     ("bootstrap run" "List remaining bootstrap steps.")
     ("bootstrap step <n>" "Mark step N as complete.")
     ("bootstrap reset" "Restore BOOTSTRAP.md from BOOTSTRAP.done.md and clear progress."))
    ("doctor"
     ("doctor" "Check git, config.lsp, configured provider keys, and the tool broker."))
    ("health"
     ("health" "Show the running supervisor's status, channels, and heartbeat."))
    ("paperclips"
     ("paperclips [list [--all]]" "List open (or all) harness feedback vents filed by the agent.")
     ("paperclips show <id>" "Show the full text, suggestion, reply, and resolution for one paperclip.")
     ("paperclips reply <id> <text...>" "Reply to a paperclip and mark it acknowledged.")
     ("paperclips resolve <id> [note...]" "Mark a paperclip resolved with an optional note.")
     ("paperclips dismiss <id> [note...]" "Dismiss a paperclip with an optional note."))
    ("context"
     ("context [preview] [--cue TEXT] [--full]" "Dry-run preview of the next turn's prompt, blocks, tools, and optional retrieval pack."))
    ("router"
     ("router [status]" "Show active provider/model cooldowns.")
     ("router release [provider|*] [model|*]" "Manually clear matching provider/model cooldowns."))
    ("quarantine"
     ("quarantine [list]" "List capped or incomplete T2 derivation cache entries.")
     ("quarantine release [key|all]" "Release one or all quarantined T2 derivation entries for retry."))
    ("backup"
     ("backup <dest-dir>" "Create a SHA-256 verified snapshot of memory.db and identity files."))
    ("restore"
     ("restore <backup-dir> [--preview]" "Verify a backup and preview additions and replacements.")
     ("restore <backup-dir> --apply" "Save a verified preimage and apply a backup.")
     ("restore --rollback" "Roll back the last applied restore from its verified preimage."))
    ("stop-if-idle"
     ("stop-if-idle" "Stop the running supervisor only when no turn, tick, or T2 wave is in flight."))
    ("pause"
      ("pause" "Refuse new work and let admitted work finish."))
     ("resume"
      ("resume" "Reopen supervisor admission."))
     ("reload"
      ("reload" "Ask the running supervisor to verify and hot-reload plugins and skills."))
    ("channels"
     ("channels [list]" "List supervised channels and their states (default).")
     ("channels enable <name>" "Start a channel on the running supervisor.")
     ("channels replace <name>" "Restart a channel in place.")
     ("channels disable <name>" "Stop a channel on the running supervisor."))
    ("heartbeat"
     ("heartbeat [on]" "Enable scheduled background work (default).")
     ("heartbeat off" "Pause scheduled background work.")
     ("heartbeat run" "Trigger one background tick now."))
    ("chat"
     ("chat [--channel cli|http|fluxer|discord] [--bind ADDR] [--port N] [--token-env VAR]"
      "Start the interactive REPL with a live supervisor."))
    ("serve"
     ("serve [--channel cli|http|fluxer|discord] [--bind ADDR] [--port N] [--token-env VAR]"
      "Start the supervisor, enabled channels, and background schedule."))
    ("stop"
     ("stop" "Cancel the turn currently in flight."))
    ("quit"
     ("quit" "Exit the REPL."))
    ("who"
     ("who" "Show the attached channel and running supervisor state.")))
  "Detailed usage lines per command: (name (usage description) ...).")

(declaim (ftype (function (string) string) format-usage-for-surface))

(defun format-usage-for-surface (usage)
  "Prefix USAGE with a slash in the REPL; keep it bare in the shell."
  (if *repl-p*
      (concatenate 'string "/" usage)
      usage))

(declaim (ftype (function (string string list) null) print-command-detail))

(defun print-command-detail (name summary arity-row)
  "Print detailed help for one command."
  (let ((entries (cdr (assoc name +command-help-details+ :test #'string-equal))))
    (say "~A -- ~A" (command-label name) summary)
    (when entries
      (say "  usage:")
      (dolist (entry entries)
        (say "    ~A" (format-usage-for-surface (first entry)))
        (say "      ~A" (second entry))))
    (when arity-row
      (say "  arguments: ~A" (arity-text arity-row))))
  nil)

(declaim (ftype (function (&optional t) integer) command-help))

(defun command-help (&optional name)
  "Print the command list, or usage details for NAME. Return 0, or 2 if unknown."
  (fresh-line *standard-output*)
  (if name
      (let* ((label (strip-command-slash name))
             (row (find-command label))
             (repl-row (and *repl-p*
                            (assoc label +repl-only-commands+ :test #'string-equal))))
        (cond
          (repl-row
           (print-command-detail (first repl-row) (second repl-row) nil)
           0)
          ((null row)
           (say "There is no command called ~A." label)
           2)
          ((and *repl-p* (member label +not-in-repl+ :test #'string-equal))
           (say "~A is a shell-only command, so the REPL does not have it." label)
           2)
          (t
           (print-command-detail (first row) (fifth row) row)
           0)))
      (progn
        (unless *repl-p*
          (say "Usage: enchiridion [flags] <command> [args...]"))
        (dolist (group +help-groups+)
          (let ((heading (first group))
                (names (remove-if (lambda (cmd)
                                    (and *repl-p*
                                         (member cmd +not-in-repl+ :test #'string-equal)))
                                  (rest group))))
            (when names
              (say "")
              (say "~A:" heading)
              (dolist (cmd names)
                (let ((row (find-command cmd)))
                  (when row
                    (say "  ~A~VT~A" (command-label (first row)) 16 (fifth row))))))))
        (when *repl-p*
          (say "")
          (say "REPL:")
          (dolist (row +repl-only-commands+)
            (say "  ~A~VT~A" (command-label (first row)) 16 (second row))))
        (unless *repl-p*
          (say "")
          (say "Flags (for chat and serve):")
          (say "  --channel NAME      Enable cli, http, fluxer, or discord for this run")
          (say "  --bind ADDRESS      HTTP bind address (requires --channel http)")
          (say "  --port NUMBER       HTTP port, 1 to 65535 (requires --channel http)")
          (say "  --token-env NAME    Env var for HTTP bearer token (requires --channel http)")
          (say "  --verify-plugin DIR Verify plugins and skills in DIR and exit"))
        (say "")
        (say "Run `~A <command>` for usage and subcommands."
             (if *repl-p* "/help" "enchiridion help"))
        0)))

(declaim (ftype (function (t list) integer) run-command))

(defun run-command (name arguments)
  "Run the command NAME with ARGUMENTS and return its exit status.

The table's minimum and maximum are checked before dispatch. An unknown name,
or a call outside the range, prints one line and returns 2 without running
anything. A command that succeeded returns 0; a command that refused its
situation returns 1 and says why."
  (let ((problem (command-problem name arguments)))
    (when problem
      (say "~A" problem)
      (return-from run-command 2)))
  (let* ((row (find-command name))
         (status (funcall (fourth row) arguments)))
    (if (integerp status) status 0)))

;;;; The REPL surface.

(declaim (ftype (function () list) repl-only-commands))

(defun repl-only-commands ()
  "Return the commands only the REPL has, because they act on the live turn."
  (mapcar #'first +repl-only-commands+))

(declaim (ftype (function (string) boolean) repl-command-name-p))

(defun repl-command-name-p (name)
  "Return T when the REPL accepts NAME as a command.

A bare word earns the slash hint only when its slash form would work, so the
shell-only rows are left out and a bare `chat` stays a turn like any other."
  (and (not (member name +not-in-repl+ :test #'string-equal))
       ;; NOT NULL and not the row itself: the proclamation promises BOOLEAN,
       ;; and FIND-COMMAND returns the row, which is a list. Safety 3 catches
       ;; the mismatch and the gate makes it fatal.
       (not (null (or (find-command name)
                      (member name (repl-only-commands) :test #'string-equal))))))

(declaim (ftype (function () t) request-cancel))

(defun request-cancel ()
  "Ask the turn in flight to stop, or say there is nothing to stop."
  (let ((cancel (command-context-cancel (context))))
    (if cancel
        (progn (funcall cancel) (say "cancellation requested.") 0)
        (progn (say "there is no turn to stop.") 1))))

(declaim (ftype (function () integer) report-who))

(defun report-who ()
  "Print which channel is live and what the supervisor says it is doing.

The context slot holds a channel object when a supervisor started one, and a
name when the command came straight from the shell. Both answers are useful,
and neither is worth an error."
  (let ((channel (command-context-channel (context))))
    (cond
      ((null channel)
       (say "no channel is attached to this command context."))
      ((typep channel 'enchiridion.channel:channel)
       (say "channel ~A is ~(~A~)"
            (enchiridion.channel:channel-name channel)
            (enchiridion.channel:channel-state channel)))
      (t
       (say "channel ~(~A~) is attached to this command context." channel))))
  (let ((status (supervisor-status)))
    (if status
        (progn
          (say "supervisor generation ~A" (enchiridion.supervisor:status-generation status))
          (dolist (row (enchiridion.supervisor:status-channels status))
            (say "  ~A" (status-channel-line row))))
        (say "no supervisor is running.")))
  0)

(declaim (ftype (function (string) t) run-plain-turn))

(defun run-plain-turn (text)
  "Send TEXT through the respond function, or say that no agent is live."
  (let ((respond (command-context-respond (context))))
    (unless respond
      (say "There is no live agent to answer that. /quit leaves.")
      (return-from run-plain-turn 1))
    (funcall respond text)))

(declaim (ftype (function (string list) t) evaluate-repl-command))

(defun evaluate-repl-command (name arguments)
  "Evaluate a slash line: one of the REPL-only commands, or a table command."
  (cond
    ((string= name "quit") :quit)
    ((string= name "stop") (request-cancel))
    ((string= name "who") (report-who))
    (t (run-command name arguments))))

(declaim (ftype (function (string) t) repl-evaluate))

(defun repl-evaluate (line)
  "Evaluate one REPL LINE. Return :QUIT to leave the session.

A line beginning with a slash is a command; anything else is a turn sent
through the respond function, so the REPL and the shell share one path. One
bare word is the exception: when it names a command the REPL has, the operator
left off the slash, and the REPL says so instead of spending a turn on it."
  (let ((*repl-p* t))
    (let ((trimmed (string-trim '(#\Space #\Tab #\Return) line)))
      (cond
        ((zerop (length trimmed)) 0)
        ((char= #\/ (char trimmed 0))
         (let ((parts (split-line trimmed)))
           (evaluate-repl-command (string-downcase (subseq (first parts) 1))
                                  (rest parts))))
        (t
         (let* ((parts (split-line trimmed))
                (word (string-downcase (first parts))))
           (if (and (= 1 (length parts)) (repl-command-name-p word))
               (progn
                 ;; The word the operator typed, not a fixed `help`: the slash
                 ;; form of the command they reached for is the one they need.
                 (say "Commands start with a slash: try `~A`."
                      (command-label word))
                 0)
               (run-plain-turn trimmed))))))))

;;;; The interactive REPL.
;;;;
;;;; With RESPOND-INTERACTIVE bound, a turn runs on a worker thread while the
;;;; REPL reads. A line typed before the turn's final empty drain steers that
;;;; turn; a line typed after it waits as the next turn. The worker takes the
;;;; queue lock only to hand the kernel its follow-up list, never around a
;;;; model call or a socket.

(defparameter +repl-followup-count+ 4
  "The number of follow-up lines one turn accepts, matching the Fluxer channel.")

(defparameter +repl-followup-characters+ 16000
  "The characters of follow-up text one turn accepts, matching the Fluxer channel.")

(defparameter +repl-queued-turns+ 4
  "How many later turns may wait while one turn runs.")

(defparameter +repl-stop-seconds+ 5
  "Seconds to wait for a cancelled turn before destroying its worker.")

(defparameter +repl-reap-seconds+ 1
  "Seconds to wait for a destroyed worker to leave before returning anyway.")

(defparameter +repl-eof-seconds+ 30
  "Seconds to let queued work finish after the input closes.")

(defparameter +repl-live-commands+ '("stop" "quit" "who" "help" "health" "pause" "resume")
  "Commands the interactive REPL keeps for the operator while a turn runs.")

(defstruct (repl-turn (:constructor make-repl-turn))
  (pending nil :type list)                ; texts admitted, not yet drained
  (followups 0 :type integer)             ; texts accepted for this turn
  (characters 0 :type integer)            ; their total length
  (sealed-p nil :type boolean)            ; the final empty drain has passed
  (cancelled-p nil :type boolean))        ; /stop or Ctrl-C asked it to end

(defstruct (repl-state (:constructor make-repl-state))
  (lock (bordeaux-threads:make-lock "enchiridion repl") :read-only t)
  (ready (bordeaux-threads:make-condition-variable :name "enchiridion repl")
         :read-only t)
  (responder nil :type (or null function))
  (active nil :type (or null repl-turn))
  (queued nil :type list)                 ; later turns, oldest first
  (queued-count 0 :type integer)
  (paused-p nil :type boolean)
  (stopping-p nil :type boolean)
  (stopped-p nil :type boolean)
  (reading-p nil :type boolean)           ; READ-LINE is waiting for input
  (reader-thread nil :type t)             ; thread running RUN-REPL's READ-LINE loop
  (thread nil :type t))

(defvar *repl-stop-catch-active* nil
  "Bound to T while a REPL loop can unwind cleanly via THROW 'REPL-STOP.")

(declaim (ftype (function ((or null repl-state)) boolean) repl-stopping-p))

(defun repl-stopping-p (state)
  "Return T when STATE has been asked to stop."
  (and (not (null state))
       (bordeaux-threads:with-lock-held ((repl-state-lock state))
         (repl-state-stopping-p state))))

(declaim (ftype (function (repl-state) null) request-repl-stop))

(defun request-repl-stop (state)
  "Mark STATE stopping, wake its worker, and interrupt any thread blocked on READ-LINE."
  (let ((reader nil))
    (bordeaux-threads:with-lock-held ((repl-state-lock state))
      (setf (repl-state-stopping-p state) t)
      (setf reader (repl-state-reader-thread state))
      (bordeaux-threads:condition-notify (repl-state-ready state)))
    (when (and reader
               (not (eq reader (bordeaux-threads:current-thread)))
               (bordeaux-threads:thread-alive-p reader))
      #+sbcl
      (ignore-errors
        (sb-thread:interrupt-thread
         reader
         (lambda ()
           (when (and *repl-stop-catch-active* (repl-state-stopping-p state))
             (throw 'repl-stop :stopped)))))))
  nil)

(declaim (ftype (function (repl-state) boolean) repl-busy-p))

(defun repl-busy-p (state)
  "Return T while a turn runs or later turns wait."
  (bordeaux-threads:with-lock-held ((repl-state-lock state))
    (or (not (null (repl-state-active state)))
        (plusp (repl-state-queued-count state)))))

(declaim (ftype (function (repl-state string) null) enqueue-repl-turn))

(defun enqueue-repl-turn (state text)
  "Append TEXT to the waiting turns. Call with the state lock held."
  (setf (repl-state-queued state)
        (append (repl-state-queued state) (list text)))
  (incf (repl-state-queued-count state))
  nil)

(declaim (ftype (function (repl-state string) (values keyword (or null string)))
                admit-interactive-line))

(defun admit-interactive-line (state text)
  "Admit TEXT while a turn may be running, returning its kind and a notice."
  (let ((size (length text)))
    (when (> size +repl-followup-characters+)
      (return-from admit-interactive-line
        (values :rejected
                (format nil "not accepted: ~D characters is over the ~D character limit."
                        size +repl-followup-characters+))))
    (bordeaux-threads:with-lock-held ((repl-state-lock state))
      (let ((active (repl-state-active state)))
        (cond
          ((or (repl-state-paused-p state) (repl-state-stopping-p state))
           (values :rejected "not accepted: terminal admission is closed."))
          ((and active
                (not (repl-turn-cancelled-p active))
                (not (repl-turn-sealed-p active))
                (< (repl-turn-followups active) +repl-followup-count+)
                (<= (+ (repl-turn-characters active) size)
                    +repl-followup-characters+))
           (setf (repl-turn-pending active)
                 (append (repl-turn-pending active) (list text)))
           (incf (repl-turn-followups active))
           (incf (repl-turn-characters active) size)
           (values :follow-up
                   (format nil "follow-up ~D/~D queued."
                           (repl-turn-followups active)
                           +repl-followup-count+)))
          ((< (repl-state-queued-count state) +repl-queued-turns+)
           (enqueue-repl-turn state text)
           (bordeaux-threads:condition-notify (repl-state-ready state))
           (values :queued
                   (when active
                     (format nil "the turn is no longer taking follow-ups; queued as the next turn (~D waiting)."
                             (repl-state-queued-count state)))))
          (t
           (values :rejected
                   (format nil "not accepted: ~D turns are already waiting; wait for a reply or /stop."
                           (repl-state-queued-count state)))))))))

(declaim (ftype (function (repl-state repl-turn t) list) drain-followups))

(defun drain-followups (state turn phase)
  "Return TURN's pending follow-ups and close it at an empty final drain."
  (bordeaux-threads:with-lock-held ((repl-state-lock state))
    (if (or (repl-turn-cancelled-p turn)
            (not (eq (repl-state-active state) turn)))
        nil
        (let ((texts (repl-turn-pending turn)))
          (setf (repl-turn-pending turn) nil)
          (when (and (eq phase :before-final) (null texts))
            (setf (repl-turn-sealed-p turn) t))
          texts))))

(declaim (ftype (function (repl-state) (values boolean integer))
                request-repl-cancel))

(defun request-repl-cancel (state)
  "Ask the active turn to stop and drop its undrained follow-ups.
Return whether a turn was active and how many follow-ups were dropped."
  (bordeaux-threads:with-lock-held ((repl-state-lock state))
    (let ((turn (repl-state-active state)))
      (if turn
          (let ((dropped (length (repl-turn-pending turn))))
            (setf (repl-turn-cancelled-p turn) t
                  (repl-turn-pending turn) nil)
            (values t dropped))
          (values nil 0)))))

(declaim (ftype (function (repl-state) integer) request-interactive-cancel))

(defun request-interactive-cancel (state)
  "Handle /stop in the interactive REPL and return its status."
  (multiple-value-bind (requested dropped) (request-repl-cancel state)
    (if requested
        (progn
          (say "cancellation requested.")
          (when (plusp dropped)
            (say "dropped ~D unsent follow-up~:P." dropped))
          0)
        (progn
          (say "there is no turn to stop.")
          1))))

(declaim (ftype (function (repl-state) t) take-repl-work))

(defun take-repl-work (state)
  "Wait for the next turn and return (text . turn), or NIL when stopping."
  (bordeaux-threads:with-lock-held ((repl-state-lock state))
    (loop
      (cond
        ((repl-state-stopping-p state)
         (return nil))
        ((plusp (repl-state-queued-count state))
         (let ((text (pop (repl-state-queued state))))
           (decf (repl-state-queued-count state))
           (let ((turn (make-repl-turn)))
             (setf (repl-state-active state) turn)
             (return (cons text turn)))))
        (t
         (bordeaux-threads:condition-wait (repl-state-ready state)
                                          (repl-state-lock state)))))))

(declaim (ftype (function (repl-state boolean) boolean) set-repl-reading))

(defun set-repl-reading (state value)
  "Record whether the main thread is waiting in READ-LINE."
  (bordeaux-threads:with-lock-held ((repl-state-lock state))
    (setf (repl-state-reading-p state) value)))

(declaim (ftype (function (repl-state) null) finish-repl-work))

(defun finish-repl-work (state)
  "Mark the active turn finished and wake an EOF waiter."
  (bordeaux-threads:with-lock-held ((repl-state-lock state))
    (setf (repl-state-active state) nil)
    (bordeaux-threads:condition-notify (repl-state-ready state)))
  nil)

(declaim (ftype (function (repl-state t) null) note-repl-idle-prompt))

(defun note-repl-idle-prompt (state output)
  "Draw an idle prompt when the REPL waits and no work remains.

The worker writes this after a reply, so a reply that lands while READ-LINE is
blocked does not leave the operator without a prompt. A person already typing
can have that partial line split by this write; a canonical terminal offers no
portable way to ask before drawing."
  (let ((waiting nil))
    (bordeaux-threads:with-lock-held ((repl-state-lock state))
      (setf waiting (and (repl-state-reading-p state)
                         (null (repl-state-active state))
                         (zerop (repl-state-queued-count state))
                         (not (repl-state-stopping-p state)))))
    (when waiting
      (format output "~&enchiridion> ")
      (finish-output output))))

(declaim (ftype (function (repl-state t) null) run-repl-worker))

(defun run-repl-worker (state output)
  "Run queued turns until STATE stops, then return."
  (unwind-protect
       (loop for job = (take-repl-work state)
             while job
             do (let ((text (car job))
                      (turn (cdr job)))
                  (format output "~&")
                  (finish-output output)
                  (handler-case
                      (funcall (repl-state-responder state) text
                               (lambda (phase) (drain-followups state turn phase))
                               (lambda ()
                                 (bordeaux-threads:with-lock-held
                                     ((repl-state-lock state))
                                   (repl-turn-cancelled-p turn))))
                    (error (condition)
                      ;; A normal turn error must not take the next queued turn
                      ;; with it. A stop has to escape, or the worker outlives
                      ;; the REPL.
                      (if (repl-state-stopping-p state)
                          (error condition)
                          (progn
                            (format output "~&enchiridion: the turn failed: ~A~%"
                                    condition)
                            (finish-output output)))))
                  (finish-repl-work state)
                  (note-repl-idle-prompt state output)))
    (bordeaux-threads:with-lock-held ((repl-state-lock state))
      (setf (repl-state-active state) nil)
      (bordeaux-threads:condition-notify (repl-state-ready state))))
  nil)

(declaim (ftype (function (t real) boolean) join-repl-worker))

(defun join-repl-worker (thread seconds)
  "Wait up to SECONDS for THREAD, destroying it if it remains.
Return T when it had to be destroyed."
  (when (and thread (bordeaux-threads:thread-alive-p thread))
    (let ((deadline (+ (get-internal-real-time)
                       (* seconds internal-time-units-per-second))))
      (loop while (and (bordeaux-threads:thread-alive-p thread)
                       (< (get-internal-real-time) deadline))
            do (sleep 0.01))
      (if (bordeaux-threads:thread-alive-p thread)
          (progn
            (ignore-errors (bordeaux-threads:destroy-thread thread))
            ;; DESTROY-THREAD returns before the target has left, and a join
            ;; of an aborted thread signals, so poll for the exit instead.
            (let ((reap (+ (get-internal-real-time)
                           (* +repl-reap-seconds+
                              internal-time-units-per-second))))
              (loop while (and (bordeaux-threads:thread-alive-p thread)
                               (< (get-internal-real-time) reap))
                    do (sleep 0.01)))
            t)
          nil))))

(declaim (ftype (function (repl-state real) boolean) wait-for-repl-idle))

(defun wait-for-repl-idle (state seconds)
  "Wait up to SECONDS for the active turn and the waiting turns to finish."
  (let ((deadline (+ (get-internal-real-time)
                     (* seconds internal-time-units-per-second))))
    (bordeaux-threads:with-lock-held ((repl-state-lock state))
      (loop
        (when (and (null (repl-state-active state))
                   (zerop (repl-state-queued-count state)))
          (return t))
        (let ((remaining (/ (- deadline (get-internal-real-time))
                            internal-time-units-per-second)))
          (when (<= remaining 0)
            (return nil))
          (bordeaux-threads:condition-wait (repl-state-ready state)
                                           (repl-state-lock state)
                                           :timeout remaining))))))

(declaim (ftype (function (repl-state) (values integer integer boolean))
                stop-repl-worker))

(defun stop-repl-worker (state)
  "Stop the worker, returning dropped turns, dropped follow-ups, and whether
the worker had to be destroyed."
  (if (repl-state-stopped-p state)
      (values 0 0 nil)
      (progn
        ;; Stop admission before cancelling, so the worker cannot take a queued
        ;; turn in the gap and leave it running.
        (bordeaux-threads:with-lock-held ((repl-state-lock state))
          (setf (repl-state-stopping-p state) t)
          (bordeaux-threads:condition-notify (repl-state-ready state)))
        (multiple-value-bind (requested followups) (request-repl-cancel state)
          (declare (ignore requested))
          (let ((destroyed (join-repl-worker (repl-state-thread state)
                                             +repl-stop-seconds+))
                (turns nil))
            (bordeaux-threads:with-lock-held ((repl-state-lock state))
              (setf turns (repl-state-queued-count state)
                    (repl-state-queued state) nil
                    (repl-state-queued-count state) 0
                    (repl-state-active state) nil
                    (repl-state-stopped-p state) t))
            (when destroyed
              (format *standard-output*
                      "~&enchiridion: the turn did not stop; its worker was terminated.~%")
              (finish-output *standard-output*))
            (values turns followups destroyed))))))

(declaim (ftype (function (repl-state) t) finish-interactive-quit))

(defun finish-interactive-quit (state)
  "Stop the worker for /quit and return :QUIT."
  (when (repl-busy-p state)
    (say "leaving; stopping the worker."))
  (multiple-value-bind (turns followups destroyed) (stop-repl-worker state)
    (declare (ignore destroyed))
    (when (plusp followups)
      (say "dropped ~D unsent follow-up~:P." followups))
    (when (plusp turns)
      (say "dropped ~D waiting turn~:P." turns)))
  :quit)

(declaim (ftype (function (repl-state) t) finish-interactive-eof))

(defun finish-interactive-eof (state)
  "Let queued work finish after EOF, then return :EOF.

EOF is not a cancellation, so a pipe of several lines still runs. The wait is
bounded; work that outlives it is cancelled like a quit."
  (if (repl-busy-p state)
      (progn
        (say "input closed; waiting up to ~D second~:P for queued work."
             +repl-eof-seconds+)
        (if (wait-for-repl-idle state +repl-eof-seconds+)
            (progn
              (say "input closed.")
              :eof)
            (progn
              (say "input closed; work is still running, so it was cancelled.")
              (multiple-value-bind (turns followups destroyed)
                  (stop-repl-worker state)
                (declare (ignore destroyed))
                (when (plusp followups)
                  (say "dropped ~D unsent follow-up~:P." followups))
                (when (plusp turns)
                  (say "dropped ~D waiting turn~:P." turns)))
              :eof)))
      :eof))

(declaim (ftype (function (repl-state) integer) handle-interactive-interrupt))

(defun handle-interactive-interrupt (state)
  "Turn Ctrl-C into a cancellation of the active turn, or abandon the line."
  (multiple-value-bind (requested dropped) (request-repl-cancel state)
    (fresh-line *standard-output*)
    (if requested
        (progn
          (say "interrupted; cancellation requested.")
          (when (plusp dropped)
            (say "dropped ~D unsent follow-up~:P." dropped)))
        (say "interrupted.")))
  0)

(declaim (ftype (function (repl-state) string) repl-prompt))

(defun repl-prompt (state)
  "Return the prompt, ending a live turn's prompt with a line break.

A worker prints its reply while the main thread waits in READ-LINE. A prompt
that ends the line keeps that reply, and any follow-up notice, at column zero."
  (if (repl-busy-p state)
      (format nil "enchiridion [turn]>~%")
      "enchiridion> "))

(declaim (ftype (function (repl-state string) t) evaluate-interactive-line))

(defun evaluate-interactive-line (state line)
  "Evaluate one line in the interactive REPL.

A slash line is a command and never enters the model prompt. Plain text is a
follow-up while a turn is open, and a later turn otherwise."
  (let ((*repl-p* t))
    (let ((trimmed (string-trim '(#\Space #\Tab #\Return) line)))
      (cond
        ((zerop (length trimmed)) 0)
        ((char= #\/ (char trimmed 0))
         (let* ((parts (split-line trimmed))
                (name (string-downcase (subseq (first parts) 1))))
           (cond
             ((string= name "quit") :quit)
             ((string= name "stop") (request-interactive-cancel state))
             ((and (repl-busy-p state)
                   (or (repl-command-name-p name) (find-command name))
                   (not (member name +repl-live-commands+ :test #'string=)))
              (say "~A is not available while a turn is running; /stop it first."
                   (command-label name))
              1)
             (t (evaluate-repl-command name (rest parts))))))
        (t
         (let* ((parts (split-line trimmed))
                (word (string-downcase (first parts))))
           (if (and (= 1 (length parts)) (repl-command-name-p word))
               (progn
                 (say "Commands start with a slash: try `~A`."
                      (command-label word))
                 0)
               (progn
                 (multiple-value-bind (kind line)
                     (admit-interactive-line state trimmed)
                   (declare (ignore kind))
                   (when line (say "~A" line)))
                 0))))))))

(declaim (ftype (function (t t function &optional repl-state) (values t t))
                run-interactive-repl))

(defun run-interactive-repl (input output responder &optional (state (make-repl-state)))
  "Run the REPL with RESPONDER on a worker thread. Return the result and worker."
  (bordeaux-threads:with-lock-held ((repl-state-lock state))
    (when (repl-state-stopped-p state)
      (setf (repl-state-stopping-p state) nil
            (repl-state-stopped-p state) nil))
    (when (repl-state-stopping-p state)
      (return-from run-interactive-repl (values :stopped nil)))
    (setf (repl-state-responder state) responder
          (repl-state-reader-thread state) (bordeaux-threads:current-thread)))
  (let ((thread (bordeaux-threads:make-thread
                  (lambda ()
                    (let ((*standard-output* output))
                      (run-repl-worker state output)))
                  :name "enchiridion repl turn")))
    (setf (repl-state-thread state) thread)
    (unwind-protect
         (loop
           (when (repl-stopping-p state)
             (return (values :stopped thread)))
           (let ((result
                   (catch 'repl-interrupt
                     (enchiridion.compat:with-interrupt-handler
                         ((lambda (condition)
                            ;; Declining is a normal return: the search
                            ;; continues to the entry point's handler, which
                            ;; throws out of the process.
                            (unless (enchiridion.compat:shutdown-interrupt-p
                                     condition)
                              (throw 'repl-interrupt :interrupted))))
                       (let ((line
                               (unwind-protect
                                    (progn
                                      (set-repl-reading state t)
                                      (format output "~&~A" (repl-prompt state))
                                      (finish-output output)
                                      (catch 'repl-stop
                                        (let ((*repl-stop-catch-active* t))
                                          (when (repl-state-stopping-p state)
                                            (throw 'repl-stop :stopped))
                                          (read-line input nil :eof))))
                                 (set-repl-reading state nil))))
                         (cond
                           ((or (eq line :stopped) (repl-stopping-p state)) :stopped)
                           ((eq line :eof) :eof)
                           (t (evaluate-interactive-line state line))))))))
             (cond
               ((eq result :stopped)
                (return (values :stopped thread)))
               ((eq result :eof)
                (return (values (finish-interactive-eof state) thread)))
               ((eq result :interrupted)
                (handle-interactive-interrupt state))
               ((eq result :quit)
                (return (values (finish-interactive-quit state) thread)))
               (t nil))))
      (bordeaux-threads:with-lock-held ((repl-state-lock state))
        (when (eq (repl-state-reader-thread state) (bordeaux-threads:current-thread))
          (setf (repl-state-reader-thread state) nil)))
      (stop-repl-worker state))))

(declaim (ftype (function (t t &optional (or null repl-state)) t) run-synchronous-repl))

(defun run-synchronous-repl (input output &optional state)
  "Run the REPL one turn at a time, the way it worked before follow-ups."
  (when state
    (bordeaux-threads:with-lock-held ((repl-state-lock state))
      (when (repl-state-stopped-p state)
        (setf (repl-state-stopping-p state) nil
              (repl-state-stopped-p state) nil))
      (when (repl-state-stopping-p state)
        (return-from run-synchronous-repl :stopped))
      (setf (repl-state-reader-thread state) (bordeaux-threads:current-thread))))
  (unwind-protect
       (loop
         (when (repl-stopping-p state)
           (return :stopped))
         (let ((result
                 (catch 'repl-interrupt
                   (enchiridion.compat:with-interrupt-handler
                       ((lambda (condition)
                          ;; Declining is a normal return: the search continues
                          ;; to the handler the entry point installed, which
                          ;; throws out of the process.
                          (unless (enchiridion.compat:shutdown-interrupt-p condition)
                            (format output "~&interrupted.~%")
                            (finish-output output)
                            (throw 'repl-interrupt :interrupted))))
                     (format output "~&enchiridion> ")
                     (finish-output output)
                     (let ((line
                             (catch 'repl-stop
                               (let ((*repl-stop-catch-active* t))
                                 (when (and state (repl-state-stopping-p state))
                                   (throw 'repl-stop :stopped))
                                 (read-line input nil :eof)))))
                       (cond
                         ((or (eq line :stopped) (repl-stopping-p state)) :stopped)
                         ((eq line :eof) :eof)
                         (t (repl-evaluate line))))))))
           (when (eq result :stopped)
             (return :stopped))
           (when (eq result :eof)
             (return :eof))
           (when (eq result :quit)
             (return :quit))))
    (when state
      (bordeaux-threads:with-lock-held ((repl-state-lock state))
        (when (eq (repl-state-reader-thread state) (bordeaux-threads:current-thread))
          (setf (repl-state-reader-thread state) nil))
        (setf (repl-state-stopped-p state) t)))))

(declaim (ftype (function (&key (:context t) (:input t) (:output t) (:state (or null repl-state))) t)
                run-repl))

(defun run-repl (&key (context *command-context*)
                      (input *standard-input*)
                      (output *standard-output*)
                      state)
  "Read lines from INPUT and evaluate each until /quit, EOF, or channel stop.

With RESPOND-INTERACTIVE in CONTEXT, one turn runs on a worker thread while the
REPL keeps reading. The second value is that worker, or NIL when turns run
synchronously. SIGINT cancels the turn in flight or abandons the current line;
SIGTERM and SIGHUP are declined so the top-level shutdown handler stops the
process."
  (let ((*command-context* context)
        (*standard-input* input)
        (*standard-output* output))
    (let ((responder (command-context-respond-interactive context)))
      (if responder
          (run-interactive-repl input output responder (or state (make-repl-state)))
          (values (run-synchronous-repl input output state) nil)))))

;;;; The handlers.
;;;;
;;;; Each one takes the argument list, reads *COMMAND-CONTEXT*, prints, and
;;;; returns an exit status. Nothing here signals for a usage mistake.

(declaim (ftype (function (list) integer) cmd-init))

(defun cmd-init (arguments)
  "Create the agent directory and its seed files, never overwriting one."
  (declare (ignore arguments))
  (let ((result (enchiridion.memory:init-agent (context-directory))))
    (say "~A" (enchiridion.memory:init-status-line result))
    (dolist (name (enchiridion.memory:init-created result))
      (say "  created ~A" name))
    (dolist (name (enchiridion.memory:init-existing result))
      (say "  kept    ~A" name))
    (dolist (problem (enchiridion.memory:init-problems result))
      (say "  problem ~A" problem))
    (if (enchiridion.memory:init-problems result) 1 0)))

(declaim (ftype (function (list) integer) cmd-ask))

(declaim (ftype (function (list) (values (or null string) list (or null string)))
                parse-ask-arguments))

(defun parse-ask-arguments (arguments)
  "Return prompt and attachment paths from ARGUMENTS, or an error string."
  (let ((prompt nil)
        (attachments nil)
        (remaining arguments))
    (loop while remaining
          for argument = (pop remaining)
          do (if (string= argument "--attach")
                 (if (and remaining (plusp (length (first remaining)))
                          (not (uiop:string-prefix-p "--" (first remaining))))
                     (push (pop remaining) attachments)
                     (return-from parse-ask-arguments
                       (values nil nil "--attach needs a file path.")))
                 (push argument prompt)))
    (values (join-arguments (nreverse prompt)) (nreverse attachments) nil)))

(defun cmd-ask (arguments)
  "Run one turn in a short lived session, print the reply, and exit."
  (multiple-value-bind (prompt attachments problem) (parse-ask-arguments arguments)
    (when problem
      (say "ask: ~A" problem)
      (return-from cmd-ask 2))
    (let ((missing (require-respond "ask")))
      (when missing (return-from cmd-ask missing)))
    (handler-case
        (progn
          (when (> (length attachments) enchiridion.media:+max-parts+)
            (error "at most ~D attachments are allowed" enchiridion.media:+max-parts+))
          (let ((parts nil)
                (size 0)
                (respond (command-context-respond (context))))
            (dolist (path attachments)
              (let ((part (enchiridion.media:from-file path)))
                (incf size (enchiridion.media:part-size part))
                (when (> size enchiridion.media:+max-bytes+)
                  (error "attachments exceed the ~D-byte limit"
                         enchiridion.media:+max-bytes+))
                (push part parts)))
            (setf parts (nreverse parts))
            (if parts
                (funcall respond prompt :parts parts)
                (funcall respond prompt))))
      (error (condition)
        (say "ask: ~A" condition)
        2))))

(declaim (ftype (function (list) integer) cmd-check))

(defun cmd-check (arguments)
  "Compile the whole tree through the same gate nix runs."
  (declare (ignore arguments))
  (multiple-value-bind (output status)
      (handler-case
          (enchiridion.compat:run-program-capture
           "nix" (list "--option" "eval-cache" "false" "run" ".#check") :timeout 3600)
        (error (condition) (values (format nil "~A" condition) :unavailable)))
    (say "~A" output)
    (if (eql 0 status) 0 1)))

(declaim (ftype (function (t) t) skill-trigger))

(defun skill-trigger (path)
  "Return the trigger line a skill file declares, or NIL.

The trigger is the string in a top-level (defparameter +trigger+ ...) form. The
file is read with *READ-EVAL* NIL and nothing is evaluated: a listing must not
run the code it lists. A file that will not read has no trigger, and that is
not an error for a listing."
  (handler-case
      (multiple-value-bind (text truncated-p)
          (enchiridion.compat:read-regular-file-bounded path 16384)
        (declare (ignore truncated-p))
        (with-input-from-string (stream text)
          (let ((*read-eval* nil)
                (*package* (find-package :enchiridion.channel.cli)))
            (loop for form = (read stream nil :eof)
                  until (eq form :eof)
                  when (and (consp form)
                            (eq (first form) 'defparameter)
                            (symbolp (second form))
                            (string-equal "+TRIGGER+" (symbol-name (second form)))
                            (stringp (third form)))
                    do (return (third form))))))
    (error () nil)))

(declaim (ftype (function (list) integer) cmd-skills))

(defun cmd-skills (arguments)
  "List the agent's skills with their trigger line, or show one.

The trigger line is charged on every turn, which is why it is short and why it
belongs in the listing the operator reads."
  (let ((files (agent-files-in "skills/"))
        (action (string-downcase (or (first arguments) "list"))))
    (cond
      ((string= action "list")
       (if files
           (loop for path in files
                 for index from 1
                 do (say "~D. ~A~@[ -- ~A~]"
                         index (file-namestring path) (skill-trigger path)))
           (say "no skills yet."))
       0)
      ((string= action "show") (show-numbered files (second arguments)))
      (t (say "skills takes list or show NUMBER.") 2))))

(declaim (ftype (function (list) integer) cmd-tools))

(defun cmd-tools (arguments)
  "List every registered tool with its schema token cost, or show one schema."
  (let ((action (string-downcase (or (first arguments) "list"))))
    (cond
      ((string= action "list")
       (let ((tools (enchiridion.tools:list-tools)))
         (if tools
             (dolist (tool tools)
               (say "~A ~D tokens - ~A"
                    (enchiridion.tools:tool-name tool)
                    (enchiridion.tools:schema-tokens (enchiridion.tools:tool-schema tool))
                    (enchiridion.tools:tool-description tool)))
             (say "no tools are registered in this process."))
       0))
      ((string= action "show")
       (let ((name (second arguments)))
         (unless name
           (say "tools show needs a tool name.")
           (return-from cmd-tools 2))
         (let ((tool (find name (enchiridion.tools:list-tools)
                           :key #'enchiridion.tools:tool-name :test #'string-equal)))
           (unless tool
             (say "There is no tool called ~A." name)
             (return-from cmd-tools 1))
           (say "~A" (enchiridion.tools:schema-json-string
                      (enchiridion.tools:tool-schema tool)))
           0)))
      ((string= action "hooks")
       (cmd-hooks (rest arguments)))
      (t (say "tools takes list, show NAME, or hooks [STAGE].") 2))))

(defparameter +block-files+
  '(("soul" . "SOUL.md")
    ("persona" . "SOUL.md")
    ("operator" . "OPERATOR.md")
    ("world" . "WORLD.md")
    ("adapt" . "ADAPT.md"))
  "The memory block labels that have a Markdown file, and the file each uses.
ADAPT.md is harness-maintained; the listing shows its size, and edits belong in
a maintenance proposal rather than this command.")

(declaim (ftype (function (list) integer) cmd-blocks))

(defun cmd-blocks (arguments)
  "Show the memory blocks with their character counts and capacity, or name the
file a block is backed by."
  (let ((action (string-downcase (or (first arguments) "show"))))
    (cond
      ((string= action "show")
       (loop for (label . file) in +block-files+
             for path = (merge-pathnames file (agent-root))
             do (if (string= label "persona")
                    (say "persona (alias for soul)")
                    (let ((text (if (probe-file path) (safe-read-file path) "")))
                      (say "~(~A~) ~D/~D ~A" label (length text)
                           (enchiridion.memory:default-block-limit
                            (intern (string-upcase label) :keyword))
                           path))))
       0)
      ((string= action "edit")
       (let ((index (parse-index (second arguments))))
         (unless index
           (say "blocks edit needs the number of a block.")
           (return-from cmd-blocks 2))
         (let ((file (nth (1- index) (mapcar #'cdr +block-files+))))
           (unless file
             (say "there is no block ~D." index)
             (return-from cmd-blocks 1))
           (say "~A" (merge-pathnames file (agent-root)))
           0)))
      (t (say "blocks takes show or edit NUMBER.") 2))))

(declaim (ftype (function (list string string) integer) show-or-edit))

(defun show-or-edit (arguments name file)
  "Show or point at the agent file FILE for the command called NAME."
  (let ((path (merge-pathnames file (agent-root)))
        (action (string-downcase (or (first arguments) "show"))))
    (cond
      ((string= action "show") (say "~A" (safe-read-file path)) 0)
      ((string= action "edit") (say "~A" path) 0)
      (t (say "~A takes show or edit." name) 2))))

(declaim (ftype (function (list) integer) cmd-persona))

(defun cmd-persona (arguments)
  "Show or point at SOUL.md, the agent's identity."
  (show-or-edit arguments "persona" "SOUL.md"))

(declaim (ftype (function (list) integer) cmd-operator))

(defun cmd-operator (arguments)
  "Show or point at OPERATOR.md, who the agent works for."
  (show-or-edit arguments "operator" "OPERATOR.md"))

(declaim (ftype (function (list) integer) cmd-world))

(defun cmd-hooks (arguments)
  "List registered lifecycle hooks, optionally filtered by STAGE."
  (let* ((stage-arg (first arguments))
         (stage (when stage-arg
                  (find stage-arg enchiridion.hooks:+hook-stages+
                        :key #'symbol-name
                        :test #'string-equal))))
    (when (and stage-arg (null stage))
      (say "Unknown hook stage ~A. Valid stages: ~{~(~A~)~^, ~}."
           stage-arg enchiridion.hooks:+hook-stages+)
      (return-from cmd-hooks 2))
    (let ((hooks (enchiridion.hooks:list-hooks :stage stage)))
      (if (null hooks)
          (say "no hooks registered~@[ for ~(~A~)~]." stage)
          (dolist (hook hooks)
            (say "~(~A~)  prio=~D  gen=~D  ~:[off~;on ~]  ~A~@[ — ~A~]"
                 (enchiridion.hooks:hook-stage hook)
                 (enchiridion.hooks:hook-priority hook)
                 (enchiridion.hooks:hook-generation hook)
                 (enchiridion.hooks:hook-enabled-p hook)
                 (enchiridion.hooks:hook-name hook)
                 (let ((d (enchiridion.hooks:hook-description hook)))
                   (and (plusp (length d)) d))))))
    0))

(defun cmd-world (arguments)
  "Show or point at WORLD.md, the agent's environment."
  (show-or-edit arguments "world" "WORLD.md"))

(defun print-canary-proposal (check state)
  (say "~A ~A ~A, episode ~D: cue ~S; expect ~S~@[; stale ~S~]"
       state (getf check :name) (getf check :family) (getf check :episode)
       (getf check :cue) (getf check :expect) (getf check :stale)))

(defun cmd-canaries (store arguments)
  "List or manage the operator's canary checks."
  (destructuring-bind (&optional action id &rest extra) arguments
    (cond
      ((null action)
       (let* ((configured enchiridion.memory:*memory-canaries*)
              (approved (enchiridion.memory:approved-canaries))
              (shadows (enchiridion.memory:canary-proposals store)))
         (dolist (check configured)
           (say "configured ~A ~A: ~S" (getf check :family) (getf check :name) (getf check :cue)))
         (dolist (check approved) (print-canary-proposal check "approved"))
         (dolist (check shadows)
           (unless (member check approved :test #'equal)
             (print-canary-proposal check "shadow")))
         (multiple-value-bind (families covered-p)
             (enchiridion.memory:canary-coverage (append configured approved))
           (say "~D famil~:@P covered (~{~A~^, ~}), ~D needed: ~:[not enough for a T2 pass~;enough~]."
                (length families) families enchiridion.memory:*canary-min-families* covered-p))
         0))
      ((or (null id) extra (not (member action '("approve" "discard" "revoke") :test #'equal)))
       (say "Use `memory canaries` or `memory canaries {approve|discard|revoke} ID`.")
       2)
      ((equal action "approve")
       (say "Approved canary ~A." (enchiridion.memory:approve-canary store id))
       0)
      ((equal action "discard")
       (enchiridion.memory:discard-canary store id)
       (say "Removed shadow proposal ~A if present." id)
       0)
      (t
       (if (enchiridion.memory:revoke-canary id)
           (progn (say "Revoked canary ~A." id) 0)
           (progn (say "No approved canary ~A." id) 1))))))

(defun print-t2-preflight (store)
  (let ((report (enchiridion.memory:t2-preflight store)))
    (say "utility pairs: ~D/~D" (getf report :utility-tasks) enchiridion.memory:*memory-gate-min-n*)
    (say "tail pairs: ~D/~D (~D answers awaiting rarity)"
         (getf report :tail-tasks) enchiridion.memory:*tail-min-n* (getf report :tail-pending))
    (say "canary families: ~D/~D"
         (length (getf report :families)) enchiridion.memory:*canary-min-families*)
    (say "T2 preflight checks this process, not a running supervisor.")
    (say "assertion deriver: ~:[not installed~;installed~]" enchiridion.memory:*assertion-deriver*)
    (cond
      ((getf report :missing) (say "missing: ~{~(~A~)~^, ~}" (getf report :missing)))
      ((getf report :ready-p) (say "instruments ready"))
      (t (say "waiting for rarity scores")))))

(declaim (ftype (function (list) integer) cmd-memory-trace))

(defun cmd-memory-trace (arguments)
  "Inspect recorded retrieval metadata without opening the writable store."
  (let* ((raw-id (first arguments))
         (flags (rest arguments))
         (show-pack-p (and flags (member "--show-pack" flags :test #'string=)))
         (id (and raw-id (parse-integer raw-id :junk-allowed t))))
    (when (or (and flags (not (equal flags '("--show-pack"))))
              (and raw-id
                   (not (and id (<= 1 id (1- (expt 2 63)))
                             (every #'digit-char-p raw-id)))))
      (say "Usage: ~A trace [id [--show-pack]]" (command-label "memory"))
      (return-from cmd-memory-trace 2))
    (let* ((config (command-context-config (context)))
           (path (or (and config (enchiridion:config-memory-db config))
                     (enchiridion.memory.store:default-store-path (context-directory))))
           (database
             (enchiridion.memory:retrieval-capture-database
              (merge-pathnames path (uiop:getcwd))))
           (sql (if id
                    (format nil "SELECT id, ts, generation_id, pack_refs, observed
                                  FROM retrievals WHERE id = ~D AND kind = 'pack'" id)
                    "SELECT id, ts, generation_id FROM retrievals
                       WHERE kind = 'pack' ORDER BY id DESC LIMIT 20")))
      (unless (probe-file database)
        (say "No memory store at ~A." database)
        (return-from cmd-memory-trace 1))
      (handler-case
          (let* ((json (uiop:run-program (list "sqlite3" "-batch" "-init" "/dev/null"
                                              "-readonly" "-json" database sql)
                                         :output :string :error-output :string))
                 (rows (unless (zerop (length json)) (com.inuoe.jzon:parse json))))
            (when (zerop (length rows))
              (if id (say "No retrieval ~D." id) (say "No recorded retrievals."))
              (return-from cmd-memory-trace (if id 1 0)))
            (map nil (lambda (row)
                       (say "~D  generation ~D  time ~D"
                            (gethash "id" row) (gethash "generation_id" row)
                            (gethash "ts" row))
                       (when id
                         (say "References: ~A" (gethash "pack_refs" row))
                         (let ((observed (gethash "observed" row)))
                           (when (integerp observed) (say "Observed: ~D" observed)))
                         (when show-pack-p
                           (let ((capture
                                   (enchiridion.memory:read-retrieval-capture
                                    (enchiridion.memory:retrieval-capture-path
                                     (context-directory))
                                    id database (gethash "ts" row))))
                             (if capture
                                 (progn
                                   (say "Captured block:")
                                   (say "~A" (gethash "text" capture))
                                   (let ((ranking (gethash "ranking" capture)))
                                     (when (hash-table-p ranking)
                                       (say "Ranking: ~A" (enchiridion.llm:stringify ranking)))))
                                 (say "No captured block matches this retrieval."))))))
                 rows)
            0)
        (error ()
          (say "Could not read retrievals from ~A." database)
          1)))))

(declaim (ftype (function (list) integer) cmd-memory))

(defun parse-positive-int (text)
  "Parse TEXT as a positive integer with no trailing junk, or return NIL."
  (when (and (stringp text) (plusp (length text)) (every #'digit-char-p text))
    (let ((value (ignore-errors (parse-integer text))))
      (and (integerp value) (plusp value) value))))

(defun print-replay-comparison (label comparison)
  (say "~A: delta ~,4F, wins ~D, losses ~D, ties ~D"
       label (getf comparison :delta) (getf comparison :wins)
       (getf comparison :losses) (getf comparison :ties)))

(defun cmd-memory-replay (store arguments)
  "Replay candidate retrieval against raw history and live generation."
  (unless (<= 1 (length arguments) 3)
    (say "Usage: ~A replay <candidate-id> [budget] [probes.tsv]" (command-label "memory"))
    (return-from cmd-memory-replay 2))
  (let* ((candidate (parse-positive-int (first arguments)))
         (budget-arg (second arguments))
         (budget (if budget-arg
                     (parse-positive-int budget-arg)
                     enchiridion.memory:*memory-pack-chars*))
         (probes-path (third arguments)))
    (unless (and candidate budget)
      (say "Usage: ~A replay <candidate-id> [budget] [probes.tsv]" (command-label "memory"))
      (return-from cmd-memory-replay 2))
    (when (and probes-path (not (probe-file probes-path)))
      (say "No probe file at ~A." probes-path)
      (return-from cmd-memory-replay 2))
    (handler-case
        (let* ((probes (and probes-path (enchiridion.memory:read-replay-probes probes-path)))
               (report (enchiridion.memory:replay-generation
                        store candidate :budget budget :probes probes)))
          (cond
            ((not (getf report :replayed))
             (say "no tasks to score.")
             1)
            (t
             (say "~D tasks; ~D chars; live ~D; candidate ~D; metric: ~A"
                  (getf report :tasks) (getf report :budget)
                  (getf report :live) (getf report :candidate)
                  (if (eq (getf report :metric) :evidence)
                      "literal evidence hit rate"
                      "historical source-rank proxy"))
             (say "Raw ~,4F; live ~,4F; candidate ~,4F"
                  (getf report :raw) (getf report :live-score)
                  (getf report :candidate-score))
             (print-replay-comparison "Candidate vs live" (getf report :vs-live))
             (print-replay-comparison "Candidate vs raw" (getf report :vs-raw))
             (print-replay-comparison "Live vs raw" (getf report :live-vs-raw))
             0)))
      (enchiridion.errors:configuration-error (condition)
        (say "~A" (enchiridion.errors:condition-report-line condition))
        2))))

(defun cmd-memory-export (store arguments)
  "Export a session (or prefix) from STORE as JSON Lines."
  (let ((session nil) (up-to nil) (excluded '()) (dry-run nil) (rest arguments))
    (flet ((usage (&optional message)
             (when message (say "~A" message))
             (say "Usage: ~A export --session <id> [--up-to <ep>] [--exclude <id[,id...]>] [--dry-run]"
                  (command-label "memory"))
             (return-from cmd-memory-export 2)))
      (loop while rest
            do (let ((flag (pop rest)))
                 (cond
                   ((string= flag "--session")
                    (let ((value (pop rest)))
                      (when (or (null value) (zerop (length (string-trim " " value))))
                        (usage "--session requires a value."))
                      (setf session value)))
                   ((string= flag "--up-to")
                    (let ((value (parse-positive-int (pop rest))))
                      (unless value (usage "--up-to takes a positive integer episode id."))
                      (setf up-to value)))
                   ((string= flag "--exclude")
                    (let ((value (pop rest)))
                      (unless (and value (plusp (length value)))
                        (usage "--exclude requires one or more integer episode ids."))
                      (dolist (part (uiop:split-string value :separator '(#\,)))
                        (let ((id (parse-positive-int part)))
                          (unless id (usage "--exclude takes positive integer episode ids."))
                          (pushnew id excluded :test #'eql)))))
                   ((string= flag "--dry-run")
                    (setf dry-run t))
                   (t
                    (usage (format nil "Unknown option ~A." flag))))))
      (unless session (usage "--session is required."))
      (when (> (length excluded) 64)
        (usage "--exclude takes at most 64 ids.")))
    (let ((report (enchiridion.memory:export-session
                   store session :up-to up-to :excluded excluded
                   :stream (unless dry-run *standard-output*))))
      (unless (getf report :ok)
        (case (getf report :reason)
          (:no-session (say "no transcript rows for session ~A" session))
          (:missing-episode (say "episode ~D is not in session ~A" up-to session))
          (t (say "export failed: ~(~A~)" (getf report :reason))))
        (return-from cmd-memory-export 1))
      (cond
        (dry-run
         (let ((dropped (getf report :dropped))
               (excl (getf report :excluded)))
           (say "dry run, no records written")
           (say "  session   ~A  boundary  episode ~D (inclusive)"
                (getf report :session) (getf report :up-to))
           (say "  range     ~D rows read, ~D later, excluded ~A~A"
                (getf report :seen) (getf report :later)
                (if excl (format nil "~{~D~^, ~}" excl) "none")
                (if (getf report :limit-reached) ", cap reached" ""))
           (say "  records   ~D (user ~D, assistant ~D), dropped ~A"
                (getf report :exported) (getf report :user) (getf report :assistant)
                (if dropped
                    (format nil "~{~A~^, ~}"
                            (mapcar (lambda (pair) (format nil "~A ~D" (car pair) (cdr pair)))
                                    dropped))
                    "none"))))
        (t
         (format *error-output* "wrote ~D record~:P~%" (getf report :exported))
         (finish-output *error-output*)))
      0)))

(defun cmd-memory (arguments)
  "Search sessions, memories and episodes, or run a log action.
The first argument selects an action when it is STATUS, BUILD, IMPORT, EXPORT,
REPLAY, PREFLIGHT, CANDIDATES, GATES, PROMOTE, REGATE, ROLLBACK or CANARIES.
Anything else is a search query, so the common call keeps working."
  (when (string-equal (first arguments) "trace")
    (return-from cmd-memory (cmd-memory-trace (rest arguments))))
  (let ((missing (require-store "memory")))
    (if missing
        missing
        (let* ((store (command-context-store (context)))
               (action (string-downcase (or (first arguments) ""))))
          (cond
            ((string= action "status")
             (let ((status (enchiridion.memory:memory-status store)))
               (dolist (key '(:enabled :retrieve :push :capture :episodes
                              :retrievals :generations :live-generation
                              :cue-index :canaries))
                 (say "~(~A~): ~A" key (getf status key))))
             0)
            ((string= action "sim")
             (let ((attempts (enchiridion.memory:sim-attempts store :limit 20)))
               (if (null attempts)
                   (say "no SIM entries yet.")
                   (dolist (row attempts)
                     (flet ((f (name) (enchiridion.memory.store:field row name)))
                       (say "~D [~A] ~A (~A) ~A~@[ -> ~A~]"
                            (f "id") (f "problem_slug") (f "target_kind")
                            (f "verdict") (f "rationale")
                            (let ((o (f "observed_outcome")))
                              (and o (plusp (length o)) o)))))))
             0)
            ((string= action "preflight")
             (print-t2-preflight store)
             0)
            ((string= action "candidates")
             (let ((rows (enchiridion.memory.store:query-rows
                          store "SELECT id, status, episodes_derived, writes, tokens_used,
                                        promotion_result, quarantine_reason
                                   FROM generations ORDER BY id")))
               (if (null rows)
                   (say "no generations yet.")
                   (dolist (row rows)
                     (flet ((f (name) (enchiridion.memory.store:field row name)))
                       (say "~D ~A: ~D episode~:P processed, ~D assertion~:P, ~D write~:P, ~D tokens~@[, ~A~]~@[ (~A)~]"
                            (f "id") (f "status") (f "episodes_derived")
                            (enchiridion.memory:generation-assertion-count store (f "id"))
                            (f "writes")
                            (f "tokens_used")
                            (let ((r (f "promotion_result"))) (and r (plusp (length r)) r))
                            (let ((r (f "quarantine_reason"))) (and r (plusp (length r)) r))))))
               0))
            ((member action '("gates" "promote" "regate" "adopt" "rollback") :test #'string=)
             (let ((id (ignore-errors (parse-integer (or (second arguments) "")))))
               (cond
                 ((or (null id) (null (enchiridion.memory:generation-row store id)))
                  (say "memory ~A takes the id of a generation; `memory candidates` lists them." action)
                  2)
                 ((string= action "gates")
                  (let ((rows (enchiridion.memory.store:query-rows
                               store "SELECT kind, result, value, detail FROM generation_checks
                                       WHERE generation_id = ? ORDER BY id" (list id))))
                    (if (null rows)
                        (say "generation ~D has no checks yet." id)
                        (dolist (row rows)
                          (flet ((f (name) (enchiridion.memory.store:field row name)))
                            (say "~A ~A~@[ ~,4F~]  ~A" (f "kind") (f "result") (f "value")
                                 (let ((d (or (f "detail") "")))
                                   (subseq d 0 (min 160 (length d))))))))
                    0))
                 ((member action '("promote" "regate") :test #'string=)
                  ;; Through the gates, never around them: this is the same
                  ;; decision the heartbeat makes, asked for now. REGATE first
                  ;; returns a quarantined generation to them.
                  (let ((report
                          (if (string= action "regate")
                              (let ((requeue (enchiridion.memory:requeue-generation store id)))
                                (if (getf requeue :requeued)
                                    (enchiridion.memory:gate-candidate store id)
                                    (list :promoted nil :reason (getf requeue :reason)
                                          :status (getf requeue :status))))
                              (enchiridion.memory:gate-candidate store id))))
                    (cond ((getf report :promoted) (say "generation ~D promoted." id) 0)
                          (t (say "generation ~D not promoted: ~(~A~)~@[ at the ~A gate~]~@[ (~(~A~))~]."
                                  id (getf report :reason) (getf report :failed)
                                  (or (getf report :freeze) (getf report :status)))
                             1))))
                 ((string= action "adopt")
                  (let ((report (enchiridion.memory:adopt-generation store id)))
                    (if (getf report :promoted)
                        (progn (say "generation ~D adopted as live~:[.~; (already live).~]"
                                    id (getf report :already-live))
                               0)
                        (progn (say "generation ~D not adopted: ~(~A~)~@[ (~(~A~))~]."
                                    id (getf report :reason) (getf report :status))
                               1))))
                 (t
                  (let ((report (enchiridion.memory:rollback-generation store id)))
                    (if (getf report :rolled-back)
                        (progn (say "generation ~D rolled back; live is now ~D." id
                                    (enchiridion.memory:live-generation-id store))
                               0)
                        (progn (say "generation ~D not rolled back: ~(~A~)." id (getf report :reason))
                               1)))))))
            ((string= action "canaries")
             (cmd-canaries store (rest arguments)))
            ((string= action "import")
             (let ((path (second arguments)))
               (cond
                 ((or (null path) (not (probe-file path)))
                  (say "memory import takes a JSON Lines file: one turn per line, with session, role and body.")
                  2)
                 (t
                  (let ((report (enchiridion.memory:import-log store path)))
                    (say "imported ~D turn~:P in ~D session~:P~[~:;; ~:*~D session~:P already in the store skipped~]~[~:;; ~:*~D unreadable line~:P~]."
                         (getf report :turns) (getf report :sessions)
                         (getf report :skipped-sessions) (getf report :unreadable-lines))
                    (say "Scheduled T2 uses daily budget admission. Manual builds are not gated, but their usage counts.")
                    0)))))
            ((string= action "export")
             (cmd-memory-export store (rest arguments)))
            ((string= action "replay")
             (cmd-memory-replay store (rest arguments)))
            ((string= action "build")
             (let ((report (enchiridion.memory:build-candidate store)))
               (cond
                 ((getf report :built)
                  (say "generation ~D: ~D processed, ~D remaining, ~D assertion~:P, status ~(~A~)."
                       (getf report :generation-id)
                       (getf report :processed)
                       (getf report :remaining)
                       (getf report :assertions)
                       (getf report :status))
                  0)
                 (t
                  (say "no candidate built: ~(~A~)." (getf report :reason))
                  1))))
            (t
             (let* ((query (join-arguments arguments))
                    (memories (ignore-errors
                               (enchiridion.memory.store:search-memories store query)))
                    (turns (ignore-errors
                            (enchiridion.memory.store:search-sessions store query))))
               (say "memories: ~D" (length memories))
               (dolist (row memories) (print-row row))
               (say "turns: ~D" (length turns))
               (dolist (row turns) (print-row row))
               0)))))))

(declaim (ftype (function (list) integer) cmd-forget))

(defun cmd-forget (arguments)
  (or (require-store "forget")
      (destructuring-bind (channel author) arguments
        (let* ((config (command-context-config (context)))
               (platform (enchiridion:channel-key channel))
               (options (enchiridion:channel-config platform config))
               (person (enchiridion.channel:person-key options platform author)))
          (if (plusp (enchiridion.memory.store:forget-person
                      (command-context-store (context)) person))
              (progn (say "Cleared private history and note.") 0)
              (progn (say "No private history for this account.") 1))))))

(declaim (ftype (function (list) integer) cmd-sessions))

(defun cmd-sessions (arguments)
  "List stored sessions with their turn counts."
  (declare (ignore arguments))
  (let ((missing (require-store "sessions")))
    (if missing
        missing
        (let ((store (command-context-store (context))))
          (dolist (row (enchiridion.memory.store:recent-sessions store))
            (say "~A ~D turns" (getf row :id) (getf row :turns)))
          (say "~D session~:P in the store." (enchiridion.memory.store:session-count store))
          0))))

(declaim (ftype (function (list) integer) cmd-journey))

(defun cmd-journey (arguments)
  "List, show, edit or revert the changes written into the agent directory."
  (let* ((directory (context-directory))
         (action (string-downcase (or (first arguments) "list"))))
    (cond
      ((string= action "list")
       (let ((log (ignore-errors (enchiridion.git:git-log directory :limit 20))))
         (if log
             (loop for (revision . subject) in log do (say "~A ~A" revision subject))
             (say "the agent directory has no history yet.")))
       0)
      ((string= action "show")
       (let ((revision (resolve-revision directory (second arguments))))
         (unless revision
           (say "journey show needs a revision or a number.")
           (return-from cmd-journey 2))
         (say "~A" (ignore-errors (enchiridion.git:git-show directory revision)))
         0))
      ((string= action "edit")
       (let ((revision (resolve-revision directory (second arguments))))
         (unless revision
           (say "journey edit needs a revision or a number.")
           (return-from cmd-journey 2))
         (say "edit ~A by hand; the change is ~A." directory revision)
         0))
      ((string= action "rm")
       (let ((revision (resolve-revision directory (second arguments))))
         (unless revision
           (say "journey rm needs a revision or a number.")
           (return-from cmd-journey 2))
         (say "~A" (ignore-errors (enchiridion.git:git-revert directory revision)))
         0))
      (t (say "journey takes list, show, edit or rm.") 2))))

(declaim (ftype (function (list) integer) cmd-undo))

(defun cmd-undo (arguments)
  "Roll back the nth change in the agent directory."
  (let* ((directory (context-directory))
         (revision (resolve-revision directory (first arguments))))
    (unless revision
      (say "undo needs the number of a change.")
      (return-from cmd-undo 2))
    (let ((result (ignore-errors (enchiridion.git:git-revert directory revision))))
      (if result
          (progn (say "reverted ~A." revision) 0)
          (progn (say "could not revert ~A." revision) 1)))))

(declaim (ftype (function (list) integer) cmd-usage))

(defun print-usage-verdicts (store)
  "Print prompt-cache verdict summary for the most recent 200 ledger rows."
  (let* ((rows (handler-case (enchiridion.memory.store:recent-usage-rows store :limit 200)
                 (error () '())))
         (report (and rows (enchiridion.kernel:classify-usage-verdicts rows))))
    (say "cache verdicts")
    (if (and report (plusp (getf report :calls)))
        (let ((pct (round (* 100.0 (getf report :hit-ratio))))
              (verdicts (getf report :verdicts)))
          (say "  ~D call~:P, ~D% cache hit (~{~(~A~) ~D~^, ~})"
               (getf report :calls)
               pct
               (loop for (kind . count) in verdicts
                     collect kind collect count)))
        (say "  the ledger is empty."))
    nil))

(defun cmd-usage (arguments)
  "Print the token ledger grouped by model, channel, and day."
  (declare (ignore arguments))
  (let ((missing (require-store "usage")))
    (if missing
        missing
        (let ((store (command-context-store (context))))
          (print-usage-group store :model "model" "by model")
          (print-usage-group store :channel "channel" "by channel")
          (print-usage-group store :day "day" "by day")
          (print-usage-verdicts store)
          0))))

(declaim (ftype (function (t) string) one-line))

(defun one-line (text)
  "Return TEXT with every newline and tab turned into a space.
A name a provider chose can contain a line break, and a table row that breaks
in two shifts every number after it."
  (substitute-if #\Space (lambda (character)
                           (member character '(#\Newline #\Return #\Tab #\Page)))
                 (if (stringp text) text (format nil "~A" text))))

(declaim (ftype (function (t keyword string string) null) print-usage-group))

(defun print-usage-group (store group-by key heading)
  "Print one grouped ledger section for GROUP-BY."
  (let ((rows (handler-case (enchiridion.memory.store:usage-summary
                              store :group-by group-by)
                (error () '()))))
    (say "~A" heading)
    (if rows
        (progn
          ;; One line per group, built as a string and printed with ~A: a model
          ;; name is text a provider chose, and text is never a format control.
          (say "  ~A" (format nil "~12A ~10@A ~10@A ~11@A ~12@A ~6@A  ~A"
                              key "input" "output" "cache read" "cache write" "calls"
                              "reported (read/write)"))
          (dolist (row rows)
            (say "  ~A"
                 (format nil "~12A ~10D ~10D ~11D ~12D ~6D  ~D/~D"
                         ;; A model name is a provider's text and can contain a
                         ;; newline, which would break the table into two lines
                         ;; and shift every number after it.
                         (one-line (format nil "~A"
                                           (getf row (intern (string-upcase key)
                                                             :keyword))))
                         (getf row :input) (getf row :output)
                         (getf row :cache-read) (getf row :cache-write)
                         (getf row :calls)
                         (or (getf row :cache-read-reports) 0)
                         (or (getf row :cache-write-reports) 0)))))
        (say "  the ledger is empty.")))
  nil)

(declaim (ftype (function (list) integer) cmd-budget))

(defun cmd-budget (arguments)
  "Print the token caps and, when an agent is live, how much of each is spent.

The caps live in the :BUDGET section, so they are read with
CONFIG-SECTION-VALUE. CONFIG-VALUE reads the :LLM section and answered none
for a cap that was configured, which made an unattended budget look uncapped."
  (declare (ignore arguments))
  (let ((configuration (command-context-config (context))))
    (say "tick cap: ~A"
         (or (enchiridion:config-setting configuration :budget
                                         :max-tokens-per-tick)
             "none"))
    (say "day cap:  ~A"
         (or (enchiridion:config-setting configuration :budget
                                         :max-tokens-per-day)
             "none"))
    (let ((agent (command-context-agent (context))))
      (when agent
        (say "tick spent out: ~A" (enchiridion.kernel:budget-exhausted-p agent :window :tick))
        (say "day spent out:  ~A" (enchiridion.kernel:budget-exhausted-p agent :window :day))))
    0))

(declaim (ftype (function (list) integer) cmd-tasks))

(defun cmd-tasks (arguments)
  "List the task queue, add a task, or remove one by id.

`tasks list failed` and its three siblings exist because a task now has a
status that matters: a task the sleep agent failed is not a task that finished,
and the operator has to be able to see which is which."
  (let ((missing (require-store "tasks")))
    (if missing
        missing
        (let ((action (string-downcase (or (first arguments) "list")))
              (store (command-context-store (context))))
          (cond
            ((string= action "list")
             (let* ((word (second arguments))
                    (status (and word (intern (string-upcase word) :keyword))))
               (when (and status
                          (not (member status '(:pending :running :done :failed)
                                       :test #'eq)))
                 (say "tasks list takes pending, running, done or failed.")
                 (return-from cmd-tasks 2))
               (let ((tasks (enchiridion.memory.store:list-tasks
                             store :status status)))
                 (if tasks
                     (dolist (task tasks)
                       (say "~D ~(~A~) ~A"
                            (enchiridion.memory.store:task-row-id task)
                            (enchiridion.memory.store:task-row-status task)
                            (enchiridion.memory.store:task-row-body task)))
                     (say "no tasks~@[ with status ~(~A~)~]." status))))
             0)
            ((string= action "add")
             (unless (rest arguments)
               (say "tasks add needs the text of the task.")
               (return-from cmd-tasks 2))
             (let ((task (enchiridion.memory.store:enqueue-task
                          store (join-arguments (rest arguments)))))
               (say "task ~D queued." (enchiridion.memory.store:task-row-id task))
               0))
            ((string= action "rm")
             (let ((id (parse-index (second arguments))))
               (unless id
                 (say "tasks rm needs the id of a task.")
                 (return-from cmd-tasks 2))
               (if (enchiridion.memory.store:remove-task store id)
                   (say "task ~D removed." id)
                   (say "there is no task ~D." id))
               0))
            (t (say "tasks takes list, add or rm.") 2))))))

(declaim (ftype (function (list) integer) cmd-secrets))

(defun cmd-auth (arguments)
  "Manage OAuth / subscription logins: auth status|login|logout [provider]."
  (let* ((action (string-downcase (or (first arguments) "status")))
         (target (second arguments))
         (rest (cddr arguments)))
    (cond
      ((string= action "status")
       (let ((rows (enchiridion.llm:oauth-status target)))
         (if (null rows)
             (say "No OAuth providers registered~@[ matching ~A~]." target)
             (dolist (row rows)
               (say "~(~A~)~20T~A~48T~A~@[ (expires in ~Ds)~]"
                    (getf row :id)
                    (getf row :name)
                    (if (getf row :signed-in-p) "signed in" "signed out")
                    (and (getf row :signed-in-p) (getf row :expires-in)))))))
      ((string= action "login")
       (unless target
         (error 'enchiridion.errors:usage-error :argument "auth login <provider>"))
       (when (and (string= (or (first rest) "") "--callback")
                  (null (second rest)))
         (error 'enchiridion.errors:usage-error :argument "--callback requires a URL"))
       (let ((callback (when (string= (or (first rest) "") "--callback")
                         (second rest))))
         (enchiridion.llm:oauth-login target :manual-callback-url callback)
         (say "Signed in to ~A." target)))
      ((string= action "logout")
       (unless target
         (error 'enchiridion.errors:usage-error :argument "auth logout <provider>"))
       (enchiridion.llm:oauth-logout target)
       (say "Signed out of ~A." target))
      (t
       (error 'enchiridion.errors:usage-error
              :argument (format nil "auth ~A (use status, login, or logout)" action)))))
  nil)

(defun cmd-secrets (arguments)
  "List loaded secret names and sources (never values), plus secrets file status."
  (declare (ignore arguments))
  (let ((names (enchiridion.llm.secrets:secret-names)))
    (if names
        (dolist (name names)
          (say "~A from ~(~A~)" name (enchiridion.llm.secrets:secret-source name)))
        (say "no secrets are loaded.")))
  (let ((read (enchiridion.llm.secrets:secrets-file-read)))
    (if read
        ;; The file was opened, so it is the file this line is about, and it
        ;; may already be gone: `discarded` is the container steady state, and
        ;; it means the supervisor unlinked the copy as promised.
        (let ((mode (enchiridion.llm.secrets:secrets-file-mode-read)))
          (say "secrets file ~A mode ~A ~:[discarded~;present~]"
               read
               (if mode (format nil "#o~O" mode) "unknown")
               (probe-file read)))
        ;; No file was read, so there is nothing to remember and the line
        ;; answers where the loader would have looked.
        (let* ((path (enchiridion.llm.secrets:operator-secrets-file))
               (present (probe-file path))
               (resolved (or present path))
               (mode (enchiridion.compat:file-mode resolved)))
          (say "secrets file ~A mode ~A ~:[absent~;present~]"
               resolved
               (if mode (format nil "#o~O" mode) "unknown")
               present))))
  0)

;;;; Providers.
;;;;
;;;; The provider table lives in the LLM module and knows about models.dev,
;;;; config.lsp and the secret store. This file only prints what it is told, so
;;;; the catalog can change shape without a change here.
;;;;
;;;; The three functions below are forward referenced so the file compiles
;;;; whatever order the LLM module lands in: a DECLAIM (FTYPE FUNCTION ...)
;;;; carries no lambda list, which is the same idiom BROKER-CALL uses.

(declaim (ftype function enchiridion.llm:list-providers))
(declaim (ftype function enchiridion.llm:provider-models))
(declaim (ftype function enchiridion.llm:refresh-catalog))
(declaim (ftype function enchiridion.llm:resolve-provider))

(declaim (ftype (function (t) string) provider-label))

(defun provider-label (id)
  "Return ID as one lowercase word, for matching what the operator typed."
  (string-downcase (string id)))

(declaim (ftype (function (list t) (or null list)) provider-row-for))

(defun provider-row-for (rows id)
  "Return the row in ROWS whose id is ID, or NIL.

The comparison is on the printed form, because the operator types `deepseek`
at a shell and the row may hold the keyword :DEEPSEEK or the string
\"deepseek\"; the two name one provider everywhere else in this tree and they
name one here."
  (find (string-downcase (string id)) rows
        :key (lambda (row) (provider-label (getf row :id)))
        :test #'string=))

(declaim (ftype (function (list) null) print-provider-list))

(defun print-provider-list (rows)
  "Print one line per provider: what it is, where it points, and its key."
  (if rows
      (dolist (row rows)
        ;; The key variable and whether it is loaded, and never the value: the
        ;; scrubber would catch one, and a listing must not depend on it.
        ;; The marker follows SUPPORTED-P and not the handler id: a row can
        ;; name a handler this build does not have, and the field that knows
        ;; that is the one the listing computes.
        ;; The variable is the column before, so the key column says only
        ;; whether it is loaded. Naming it again here consumed the source's
        ;; argument, and every provider with a key failed to print.
        (say "~A~@[ (~A)~] ~:[unsupported~;~A~]~@[ ~(~A~)~] ~A ~A ~:[no key~;key~] (~(~A~))"
             (getf row :id)
             (getf row :name)
             (getf row :supported-p)
             (getf row :api)
             (getf row :profile)
             (or (getf row :base-url) "no endpoint")
             (or (getf row :api-key-env) "no variable")
             (getf row :key-present-p)
             (getf row :source)))
      (say "No providers are known. Run `~A` to load the models.dev catalog."
           (command-label "providers"))))

(declaim (ftype (function (list t) integer) print-provider-detail))

(defun print-provider-detail (rows id)
  "Print every field of one provider row, or one line when there is no such id."
  (let ((row (provider-row-for rows id)))
    (if (null row)
        (progn
          (say "There is no provider called ~A." id)
          2)
        (progn
          (loop for (key value) on row by #'cddr
                do (say "~(~A~): ~A" key
                        (if (null value) "none" value)))
          0))))

(declaim (ftype (function (list t) integer) print-provider-models))

(defun print-provider-models (configuration id)
  "Ask provider ID which models its account can use, and print them.

The list comes from the provider, not from the tree: it is what the key in
hand can actually reach. A failure is reported as one line and returns 1,
rather than stopping a command that only wanted to look."
  (let* ((rows (enchiridion.llm:list-providers :config configuration))
         (row (provider-row-for rows id)))
    (if (null row)
        (progn
          (say "There is no provider called ~A." id)
          2)
        (let* ((config (list :provider (getf row :id)
                             :providers (enchiridion:config-value configuration
                                                                  :providers)
                             :offline (enchiridion:config-value configuration
                                                               :offline)))
               (provider (enchiridion.llm:resolve-provider config))
               ;; FORCE: `providers models' is the operator asking for one
               ;; request, and it is the documented exception to :offline.
               (models (enchiridion.llm:provider-models provider :force t)))
          (if models
              (progn
                (dolist (model models)
                  (say "~A~@[  (~A)~]~@[  context ~D~]~@[  output ~D~]"
                       (enchiridion.llm:model-info-id model)
                       (let ((name (enchiridion.llm:model-info-name model)))
                         (unless (string= name (enchiridion.llm:model-info-id model))
                           name))
                       (enchiridion.llm:model-info-context model)
                       (enchiridion.llm:model-info-output model)))
                (say "~D model~:P." (length models))
                0)
              (progn
                (say "~A offers no model list. Set :model-primary, or use a row with :models."
                     id)
                1))))))

(declaim (ftype (function (list) integer) cmd-providers))

(defun cmd-providers (arguments)
  "List the providers this build knows, show one, list its models, or refresh
the catalog.

Provider knowledge is generated at run time from models.dev and cached under
run/, so a command that only looks never writes anything: `refresh` is the one
action that goes to the network on the operator's behalf, and `models` is the
one that asks a provider what its account can reach."
  (let ((action (string-downcase (or (first arguments) "list")))
        (configuration (command-context-config (context))))
    (cond
      ((string= action "list")
       (print-provider-list (enchiridion.llm:list-providers :config configuration))
       0)
      ((string= action "show")
       (if (second arguments)
           (print-provider-detail (enchiridion.llm:list-providers
                                   :config configuration)
                                  (second arguments))
           (progn (say "providers show takes an ID.") 2)))
      ((string= action "models")
       (if (second arguments)
           (print-provider-models configuration (second arguments))
           (progn (say "providers models takes an ID.") 2)))
      ((string= action "refresh")
       (handler-case
           (let ((catalog (enchiridion.llm:refresh-catalog)))
             (say "provider catalog refreshed: ~D provider~:P." (length catalog))
             0)
         (enchiridion.errors:enchiridion-error (condition)
           ;; One line, not a backtrace: a refresh that could not reach
           ;; models.dev leaves the previous cache exactly where it was, and
           ;; that is a thing to report rather than a thing to crash on.
           (say "~A" condition)
           1)))
      (t
       (say "providers takes list, show ID, models ID or refresh.")
       2))))

(declaim (ftype (function (list) integer) cmd-version))

(defun cmd-version (arguments)
  "Print the version and the provenance of the checkout."
  (declare (ignore arguments))
  (say "enchiridion 0.1.0")
  (let ((root (enchiridion:project-root)))
    (if root
        (let ((branch (ignore-errors (enchiridion.git:git-current-branch root)))
              (head (ignore-errors (enchiridion.git:git-head root))))
          (say "source ~A" root)
          (when (and branch (plusp (length branch)))
            (say "branch ~A" branch))
          (when (and head (plusp (length head)))
            (say "head   ~A" head)))
        (say "no checkout was found above this directory.")))
  0)

(declaim (ftype (function (list) integer) cmd-help))

(defun cmd-help (arguments)
  "Print the command list, or the detail for one command."
  (command-help (first arguments)))

(defparameter *doctor-function* nil
  "The health check the process supplies, or NIL.

The check needs the state paths and the configuration reader, which live in the
entry script. The table row calls through this hook so that this file stays free
of the entry script and a test can supply its own check.")

(declaim (ftype (function (list) integer) cmd-doctor))

(defun cmd-doctor (arguments)
  "Run the process health check, or say that this process has none."
  (if *doctor-function*
      (funcall *doctor-function* arguments)
      (progn (say "This surface has no health check; run `enchiridion doctor` in a shell.")
             1)))

(defun heartbeat-time-line (timestamp)
  "Return the last heartbeat time in UTC, or never."
  (if (and (integerp timestamp) (plusp timestamp))
      (multiple-value-bind (second minute hour day month year)
          (decode-universal-time timestamp 0)
        (format nil "~4,'0D-~2,'0D-~2,'0DT~2,'0D:~2,'0D:~2,'0DZ"
                year month day hour minute second))
      "never"))

(declaim (ftype (function (t) null) report-health))

(defun report-health (status)
  "Print what STATUS says about a running supervisor.

Separate from CMD-HEALTH so a status table can be printed in a test without a
process."
  (say "supervisor pid ~A, generation ~A."
       (enchiridion.supervisor:status-pid status)
       (enchiridion.supervisor:status-generation status))
  (when (and (hash-table-p status) (eq t (gethash "paused" status)))
    (say "admission paused: ~:[draining~;drained~]." (eq t (gethash "drained" status))))
  (let ((report (enchiridion.supervisor:status-report status)))
    (when report (say "~A" report)))
  (let ((writes (enchiridion.supervisor:status-writes status)))
    (when (and (hash-table-p writes) (not (gethash "ok" writes)))
      (say "status writes failing: ~A (~D second~:P ago)."
           (or (gethash "report" writes) "no detail")
           (or (gethash "age" writes) 0))))
  (let ((beat (enchiridion.supervisor:status-heartbeat status)))
    (when (hash-table-p beat)
      (let ((ticks (or (gethash "ticks" beat) 0)))
        (say "heartbeat ~:[off~;on~], ~D tick~:P, last tick: ~A~@[; ~A~]"
             (gethash "enabled" beat)
             ticks
             (heartbeat-time-line (and (plusp ticks) (gethash "last-tick" beat)))
             (let ((line (gethash "report" beat)))
               (if (and (stringp line) (plusp (length line))) line nil))))
      ;; A schedule with no thread runs nothing and still looks configured.
      (when (and (gethash "enabled" beat) (not (gethash "alive" beat)))
        (say "  the schedule has no live thread, so nothing will tick."))
      ;; A tick that never returns stops unattended work and leaves the status
      ;; file looking healthy; how long it has run is the only visible sign.
      (when (gethash "running" beat)
        (let ((started (gethash "started" beat)))
          (say "  a tick has been running for ~D second~:P."
               (if (integerp started) (max 0 (- (get-universal-time) started)) 0))))))
  (let ((t2 (enchiridion.supervisor:status-t2 status)))
    (when (and (hash-table-p t2) (gethash "enabled" t2))
      (let* ((running (gethash "running" t2))
             (runs (or (gethash "runs" t2) 0))
             (phase (or (gethash "phase" t2) "idle"))
             (gen-id (gethash "generation-id" t2))
             (processed (gethash "processed" t2))
             (remaining (gethash "remaining" t2))
             (tokens (gethash "tokens-used" t2))
             (report (gethash "report" t2)))
        (if running
            (let ((started (gethash "started" t2))
                  (counts (when (and (integerp processed) (integerp remaining))
                            (if (integerp tokens)
                                (format nil " (~D processed, ~D remaining, ~D tokens)"
                                        processed remaining tokens)
                                (format nil " (~D processed, ~D remaining)"
                                        processed remaining)))))
              (say "t2 ~A~@[ gen ~D~]~@[~A~], running for ~D second~:P."
                   phase gen-id counts
                   (if (integerp started) (max 0 (- (get-universal-time) started)) 0)))
            (say "t2 idle, ~D run~:P, last run: ~A~@[; ~A~]"
                 runs
                 (heartbeat-time-line (and (plusp runs) (gethash "last-run" t2)))
                 (if (and (stringp report) (plusp (length report))) report nil))))))
  (dolist (row (enchiridion.supervisor:status-channels status))
    (say "channel ~A" (status-channel-line row)))
  nil)

(declaim (ftype (function (list) integer) cmd-health))

(defun cmd-health (arguments)
  "Read the status file and report whether a supervisor is up.

The heartbeat line is the answer to the question the status file could never
answer before: unattended work either happened, or said why it did not."
  (declare (ignore arguments))
  (let ((status (supervisor-status)))
    (unless status
      (say "no supervisor is running.")
      (return-from cmd-health 1))
    (report-health status)
    0))

(declaim (ftype (function (string) function) make-control-command))

(defun make-control-command (verb)
  (lambda (arguments)
    (declare (ignore arguments))
    (multiple-value-bind (status state detail)
        (enchiridion.supervisor:request-control verb)
      (report-control-state verb status state detail))))

(declaim (ftype (function (list) integer) cmd-reload))

(defun cmd-reload (arguments)
  "Ask the running supervisor to verify and load the agent code again.

Return 1 when the supervisor refused the generation. A refused reload keeps the
last good code serving, which is the right behaviour and the wrong exit status:
an operator script that reloads and carries on has to be able to see that the
agent is still running the old code."
  (declare (ignore arguments))
  (multiple-value-bind (status state detail)
      (enchiridion.supervisor:request-control "reload")
    (report-control-state "reload" status state detail)))

(declaim (ftype (function (list) integer) cmd-channels))

(defun cmd-channels (arguments)
  "List, enable, replace, or disable a channel on the running supervisor."
  (let ((action (string-downcase (or (first arguments) "list"))))
    (unless (member action '("list" "enable" "replace" "disable") :test #'string=)
      (say "channels takes list, enable NAME, replace NAME or disable NAME.")
      (return-from cmd-channels 2))
    (let* ((line (if (rest arguments)
                     (format nil "channels ~A ~A" action (second arguments))
                     (format nil "channels ~A" action)))
           (status nil)
           (state nil)
           (detail nil))
      (setf (values status state detail)
            (enchiridion.supervisor:request-control line))
      (report-control-state "channels" status state detail))))

(declaim (ftype (function (list) integer) cmd-heartbeat))

(defun cmd-heartbeat (arguments)
  "Turn the heartbeat on or off, or ask for one tick."
  (let ((action (string-downcase (or (first arguments) "on"))))
    (unless (member action '("on" "off" "run") :test #'string=)
      (say "heartbeat takes on, off or run.")
      (return-from cmd-heartbeat 2))
    (multiple-value-bind (status state detail)
        (enchiridion.supervisor:request-control (format nil "heartbeat ~A" action))
      (report-control-state "heartbeat" status state detail))))

(declaim (ftype (function (list) integer) cmd-chat))

(defun cmd-chat (arguments)
  "Start the REPL and return when the operator quits."
  (declare (ignore arguments))
  (run-repl :context (context))
  0)

(declaim (ftype (function (list) integer) cmd-serve))

(defun cmd-serve (arguments)
  "Start the supervisor and poll its control file until the process stops.

The poll loop and not a loop of POLL-CONTROL calls: the loop rewrites the
status file on every tick, and that rewrite is what keeps the file fresh
enough for a shell command in another process to believe it."
  (declare (ignore arguments))
  (let ((supervisor (command-context-supervisor (context))))
    (unless supervisor
      (say "serve needs a supervisor in the command context.")
      (return-from cmd-serve 1))
    (enchiridion.supervisor:supervisor-start supervisor)
    (enchiridion.supervisor:supervisor-poll-loop supervisor)
    (ignore-errors (enchiridion.supervisor:supervisor-finish supervisor))
    0))

;;;; Filling the table.
;;;;
;;;; This runs last, so every function the rows name already exists. The rows
;;;; are plain data: name, minimum, maximum, handler, summary, requirements.
;;;; MAXIMUM is NIL for ASK and MEMORY, whose argument is free text of any
;;;; length.

(declaim (ftype (function (list) integer) cmd-bootstrap))

(defun cmd-bootstrap (arguments)
  "Show the bootstrap state, record a step, list the remaining steps, or reset it.

The meta tool and `bootstrap step N` record a step. The last step hands over
and archives BOOTSTRAP.md."
  (let ((action (string-downcase (or (first arguments) "status")))
        (directory (context-directory)))
    (cond
      ((string= action "status")
       (say "~A" (enchiridion.memory:bootstrap-status-line directory))
       0)
      ((string= action "run")
       (let ((remaining (enchiridion.memory:bootstrap-remaining directory)))
         (if remaining
             (progn
               (say "bootstrap has ~D step~:P left:" (length remaining))
               (dolist (step remaining)
                 (say "  ~D. ~A" (car step) (cdr step)))
               0)
             (progn
               (say "bootstrap is complete; the agent owns the seed files.")
               0))))
      ((string= action "step")
       (let ((step (ignore-errors
                    (parse-integer (or (second arguments) "")))))
         (unless (and (integerp step) (plusp step))
           (say "bootstrap step needs a step number.")
           (return-from cmd-bootstrap 2))
         (unless (member step
                         (mapcar #'car (enchiridion.memory:bootstrap-steps directory))
                         :test #'=)
           (say "There is no bootstrap step ~D." step)
           (return-from cmd-bootstrap 2))
         (enchiridion.memory:mark-bootstrap-step directory step)
         (say "~A" (enchiridion.memory:bootstrap-status-line directory))
         0))
      ((string= action "reset")
       (enchiridion.memory:reset-bootstrap directory)
       (say "bootstrap reset to its first step.")
       0)
      (t
       (say "bootstrap takes status, run, step NUMBER or reset.")
       2))))

(declaim (ftype (function () list) build-command-table))

(declaim (ftype (function (list) integer) cmd-paperclips))

(defun cmd-paperclips (arguments)
  "List, inspect, reply to, resolve, or dismiss agent paperclips."
  (let* ((dir (command-context-directory (context)))
         (enchiridion.tools.builtin:*paperclip-directory* dir)
         (action (or (first arguments) "list"))
         (rest-args (rest arguments)))
    (cond
      ((string-equal action "list")
       (let* ((all-p (member "--all" rest-args :test #'string=))
              (entries (enchiridion.tools.builtin:list-paperclips
                        :status (if all-p "all" "open"))))
         (if (null entries)
             (say "No ~A paperclips." (if all-p "" "open"))
             (dolist (entry entries)
               (say "~A" (enchiridion.tools.builtin:format-paperclip-line entry))))
         0))
      ((string-equal action "show")
       (let ((id (and (first rest-args) (parse-integer (first rest-args) :junk-allowed t))))
         (unless id
           (say "paperclips show: give a numeric paperclip id.")
           (return-from cmd-paperclips 2))
         (let ((entry (enchiridion.tools.builtin:find-paperclip id)))
           (if entry
               (progn
                 (say "~A" (enchiridion.tools.builtin:format-paperclip-detail entry))
                 0)
               (progn
                 (say "paperclips show: #~D not found." id)
                 1)))))
      ((member action '("reply" "resolve" "dismiss") :test #'string-equal)
       (let ((id (and (first rest-args) (parse-integer (first rest-args) :junk-allowed t)))
             (text (join-arguments (rest rest-args))))
         (unless id
           (say "paperclips ~A: give a numeric paperclip id." action)
           (return-from cmd-paperclips 2))
         (when (and (string-equal action "reply") (zerop (length text)))
           (say "paperclips reply: give reply text.")
           (return-from cmd-paperclips 2))
         (let ((updated (cond
                          ((string-equal action "reply")
                           (enchiridion.tools.builtin:reply-paperclip id text))
                          ((string-equal action "resolve")
                           (enchiridion.tools.builtin:resolve-paperclip id :note text))
                          (t
                           (enchiridion.tools.builtin:dismiss-paperclip id :note text)))))
           (if updated
               (progn
                 (say "~A" (enchiridion.tools.builtin:format-paperclip-line updated))
                 0)
               (progn
                 (say "paperclips ~A: #~D not found." action id)
                 1)))))
      (t
       (say "paperclips: use list [--all], show <id>, reply <id> <text>, resolve <id> [note], or dismiss <id> [note].")
       2))))

(declaim (ftype (function (list) integer) cmd-context))

(defun cmd-context (arguments)
  "Dry-run preview of what the next turn would send to the model."
  (let ((agent (command-context-agent (context)))
        (store (command-context-store (context)))
        (cue nil)
        (full-p nil))
    (unless agent
      (say "context: no live agent in this command context.")
      (return-from cmd-context 1))
    (let ((channel :cli)
          (private-p t)
          (remaining (if (and arguments (string-equal (first arguments) "preview"))
                         (rest arguments)
                         arguments)))
      (loop while remaining
            for arg = (pop remaining)
            do (cond
                 ((string= arg "--cue")
                  (setf cue (pop remaining)))
                 ((string= arg "--channel")
                  (let ((raw (pop remaining)))
                    (when (and (stringp raw) (plusp (length raw)))
                      (setf channel (intern (string-upcase raw) :keyword)))))
                 ((string= arg "--public")
                  (setf private-p nil))
                 ((string= arg "--full")
                  (setf full-p t))))
      (let ((preview (enchiridion.kernel:preview-turn-context
                      agent :channel channel :cue cue :store store :private-p private-p)))
      (say "Agent: ~A (~(~A~))" (getf preview :agent) (getf preview :channel))
      (say "System prompt: ~D chars (~D est. tokens)"
           (getf preview :system-chars) (getf preview :system-tokens-approx))
      (say "Tools: ~D visible (~D est. schema tokens), ~D denied"
           (getf preview :visible-tool-count)
           (getf preview :tool-schema-tokens)
           (length (getf preview :denied-tools)))
      (dolist (blk (getf preview :blocks))
        (say "  block ~(~A~): ~D/~D chars~@[ [OVER CAP]~]"
             (getf blk :label) (getf blk :characters) (getf blk :limit)
             (minusp (getf blk :slack))))
      (when (getf preview :retrieval-pack)
        (say "Retrieval pack: ~D chars" (getf preview :retrieval-chars)))
        (when full-p
          (say "---~%~A" (getf preview :system-prompt)))))
    0))

(declaim (ftype (function (list) integer) cmd-router))

(defun cmd-router (arguments)
  "Show active provider/model cooldowns or release them manually."
  (let* ((agent (command-context-agent (context)))
         (backend (and agent (enchiridion.kernel:agent-backend agent)))
         (action (or (first arguments) "status"))
         (rest-args (rest arguments)))
    (unless (and backend (enchiridion.llm:router-backend-p backend))
      (say "router: active backend is not a multi-provider router.")
      (return-from cmd-router 0))
    (cond
      ((string-equal action "status")
       (let ((rows (enchiridion.llm:router-active-cooldowns backend)))
         (if (null rows)
             (say "No active provider cooldowns.")
             (dolist (row rows)
               (say "  ~A / ~A: ~Ds remaining"
                    (getf row :provider)
                    (if (plusp (length (getf row :model))) (getf row :model) "*")
                    (getf row :remaining-seconds))))
         0))
      ((string-equal action "release")
       (let* ((prov (first rest-args))
              (model (second rest-args))
              (provider-arg (and prov (not (string= prov "*")) prov))
              (model-arg (and model (not (string= model "*")) model))
              (cleared (enchiridion.llm:router-clear-cooldown
                        backend :provider provider-arg :model model-arg)))
         (say "Released ~D cooldown~:P." cleared)
         0))
      (t
       (say "router: use status or release [provider|*] [model|*].")
       2))))

(declaim (ftype (function (list) integer) cmd-backup))

(defun cmd-backup (arguments)
  "Create a SHA-256 verified backup of the agent directory into DEST-DIR."
  (let* ((ctx (context))
         (dir (command-context-directory ctx))
         (store (command-context-store ctx))
         (cfg (command-context-config ctx))
         (dest (first arguments)))
    (unless (and dest (plusp (length dest)) (null (rest arguments)))
      (say "backup: give a destination directory path.")
      (return-from cmd-backup 2))
    (let* ((configured-db (and cfg (enchiridion:config-memory-db cfg)))
           (db-path (or (and store (enchiridion.memory.store:store-path store))
                        (and (stringp configured-db) (plusp (length configured-db))
                             (pathname configured-db)))))
      (handler-case
          (let ((result (enchiridion.memory:create-backup
                         (pathname dir) (pathname dest) :db-path db-path)))
            (say "Backed up ~D file~:P to ~A"
                 (length (getf result :files)) (getf result :directory))
            0)
        (error (c)
          (say "backup: ~A"
               (or (and (typep c 'enchiridion.errors:enchiridion-error)
                        (enchiridion.errors:error-detail c))
                   c))
          1)))))

(declaim (ftype (function (list) integer) cmd-restore))

(defun cmd-restore (arguments)
  "Verify and preview, apply, or roll back a backup of the agent directory."
  (let ((dir (command-context-directory (context))))
    (cond
      ((member "--rollback" arguments :test #'string=)
       (handler-case
           (let ((result (enchiridion.memory:rollback-restore (pathname dir))))
             (say "Rolled back ~D file~:P from preimage." (length (getf result :files)))
             0)
         (error (c)
           (say "restore --rollback: ~A" c)
           1)))
      (t
       (let ((apply-p (member "--apply" arguments :test #'string=))
             (src (find-if-not (lambda (a) (uiop:string-prefix-p "--" a)) arguments)))
         (unless src
           (say "restore: give <backup-dir> [--preview | --apply] or --rollback.")
           (return-from cmd-restore 2))
         (handler-case
             (let ((result (enchiridion.memory:restore-backup
                            (pathname src) (pathname dir) :preview-p (not apply-p))))
               (say "Backup verified (~D additions, ~D replacements)."
                    (length (getf result :additions))
                    (length (getf result :replacements)))
               (if apply-p
                   (say "Applied restore (preimage saved at ~A)." (getf result :preimage))
                   (say "Preview only; pass --apply to restore."))
               0)
           (error (c)
             (say "restore: ~A" c)
             1)))))))

(declaim (ftype (function (list) integer) cmd-quarantine))

(defun cmd-quarantine (arguments)
  "Inspect or release quarantined (capped/incomplete) T2 derivation entries."
  (let ((store (command-context-store (context)))
        (action (or (first arguments) "list"))
        (arg (second arguments)))
    (unless store
      (say "quarantine: no memory store is open.")
      (return-from cmd-quarantine 1))
    (cond
      ((string-equal action "list")
       (let ((rows (enchiridion.memory:list-quarantined-derivations store)))
         (if (null rows)
             (say "No quarantined T2 derivations.")
             (dolist (row rows)
               (say "  ~A (~A, ts=~D)"
                    (getf row :key) (getf row :model) (getf row :created-ts))))
         0))
      ((string-equal action "release")
       (let* ((key (and arg (not (string-equal arg "all")) arg))
              (count (enchiridion.memory:release-quarantined-derivation store :key key)))
         (say "Released ~D quarantined T2 derivation~:P." count)
         0))
      (t
       (say "quarantine: use list or release [key|all].")
       2))))

(defun build-command-table ()
  "Return the shared command table.

Each row is (name min-args max-args handler summary requirements)."
  (list
   (list "init" 0 1 #'cmd-init "Create the agent directory and seed files"
         '(:default (:config :directory :git)))
   (list "ask" 1 nil #'cmd-ask "Run one turn and print the reply"
         '(:default (:config :directory :secrets :store :backend :agent)))
   (list "check" 0 0 #'cmd-check
         "Compile system files and entry scripts (requires Nix)"
          '(:default ()))
   (list "skills" 0 2 #'cmd-skills "List or show agent skills"
         '(:default (:directory)))
   (list "tools" 0 2 #'cmd-tools "List tools, hooks, or show a JSON schema"
         '(:default ()))
   (list "blocks" 0 2 #'cmd-blocks "Show memory block sizes and limits"
         '(:default (:config :directory)
           :actions (("edit" . (:directory)))))
   (list "persona" 0 1 #'cmd-persona "Show or locate SOUL.md"
         '(:default (:directory)))
   (list "operator" 0 1 #'cmd-operator "Show or locate OPERATOR.md"
         '(:default (:directory)))
   (list "world" 0 1 #'cmd-world "Show or locate WORLD.md"
         '(:default (:directory)))
   (list "memory" 1 nil #'cmd-memory "Search memory or manage episodic generations"
         '(:default (:config :store)
           :actions (("trace" . (:config))
                     ("preflight" . (:config :directory :secrets :store :backend))
                     ("build" . (:config :directory :secrets :store :backend))
                     ("promote" . (:config :directory :secrets :store :backend))
                     ("regate" . (:config :directory :secrets :store :backend)))))
   (list "forget" 2 2 #'cmd-forget "Clear one person's private history and note"
         '(:default (:config :store)))
   (list "sessions" 0 0 #'cmd-sessions "List stored sessions with turn counts"
         '(:default (:config :store)))
   (list "journey" 0 2 #'cmd-journey "Inspect or revert agent directory history"
         '(:default (:config :directory :git)))
   (list "undo" 1 1 #'cmd-undo "Revert the Nth change in the agent directory"
         '(:default (:config :directory :git)))
   (list "usage" 0 0 #'cmd-usage "Show token usage by model, channel, and day"
         '(:default (:config :store)))
   (list "budget" 0 0 #'cmd-budget "Show background token caps"
         '(:default (:config)))
   (list "tasks" 0 nil #'cmd-tasks "List, add, or remove background tasks"
         '(:default (:config :store)))
   (list "auth" 0 4 #'cmd-auth "Manage OAuth and subscription logins"
         '(:default ()))
   (list "secrets" 0 0 #'cmd-secrets "List loaded secret names and sources"
         '(:default (:config :secrets)))
   (list "providers" 0 2 #'cmd-providers "List providers, show details, list models, or refresh"
         '(:default (:config)
           :actions (("models" . (:config :secrets)))))
   (list "version" 0 0 #'cmd-version "Show version and git provenance"
         '(:default ()))
   (list "help" 0 1 #'cmd-help "Show command list or details for one command"
         '(:default ()))
   (list "bootstrap" 0 2 #'cmd-bootstrap "Show, advance, or reset bootstrap steps"
         '(:default (:directory)
           :actions (("step" . (:config :directory :git)))))
   (list "doctor" 0 0 #'cmd-doctor "Check local dependencies, config, and broker"
         '(:default ()))
   (list "health" 0 0 #'cmd-health "Show running supervisor status"
         '(:default ()))
   (list "paperclips" 0 nil #'cmd-paperclips "Review, reply to, or resolve agent paperclips"
         '(:default (:directory)))
   (list "context" 0 nil #'cmd-context "Dry-run preview of the next turn prompt and tools"
         '(:default (:config :directory :agent)))
   (list "router" 0 3 #'cmd-router "Show or release active provider cooldowns"
         '(:default (:config :directory :backend :agent)))
   (list "quarantine" 0 2 #'cmd-quarantine "Inspect or release quarantined T2 derivations"
         '(:default (:directory :store)))
   (list "backup" 1 1 #'cmd-backup "Create a verified offline backup of agent state"
         '(:default (:directory)))
   (list "restore" 1 2 #'cmd-restore "Preview, apply, or roll back a verified backup"
         '(:default (:directory)))
   (list "stop-if-idle" 0 0 (make-control-command "stop-if-idle") "Stop supervisor if idle"
         '(:default ()))
   (list "pause" 0 0 (make-control-command "pause") "Pause new supervisor work"
          '(:default ()))
   (list "resume" 0 0 (make-control-command "resume") "Reopen supervisor admission"
          '(:default ()))
   (list "reload" 0 0 #'cmd-reload "Verify and hot-reload plugins and skills"
         '(:default ()))
   (list "channels" 0 2 #'cmd-channels "List, enable, replace, or disable channels"
         '(:default ()))
   (list "heartbeat" 0 1 #'cmd-heartbeat "Turn scheduled background work on, off, or run now"
         '(:default ()))
   (list "chat" 0 0 #'cmd-chat "Start the interactive REPL"
         '(:default (:config :directory :secrets :store :backend :agent :supervised)))
   (list "serve" 0 0 #'cmd-serve "Start the supervisor and enabled channels"
         '(:default (:config :directory :secrets :store :backend :agent :supervised)))))
(defparameter *commands* (build-command-table)
  "The shared command table. One list of rows backs the shell and the REPL, so
the two surfaces cannot drift. A row is (name minimum maximum handler summary
requirements); COMMAND-REQUIREMENTS reads the last element.")

;;;; The CLI channel.

(defclass cli-channel (enchiridion.channel:channel)
  ((context :accessor cli-channel-context :initarg :context :initform nil :type t
            :documentation "The command context the REPL reads.")
   (repl-state :reader cli-channel-repl-state :initform (make-repl-state))
   (output :accessor cli-channel-output :initarg :output :initform *standard-output* :type t
           :documentation "The stream command output and the REPL prompt go to."))
  (:documentation
   "The terminal channel. Starting it runs the REPL to completion, and sending
through it prints, so the supervisor can own it on a thread exactly like every
other channel."))

(declaim (ftype (function (&key (:context t) (:output t))
                           (values cli-channel &rest t))
                make-cli-channel))

(defun make-cli-channel (&key (context *command-context*) (output *standard-output*))
  "Return a stopped CLI channel over CONTEXT, printing to OUTPUT."
  (make-instance 'cli-channel :name "cli" :context context :output output))

(defmethod enchiridion.channel:channel-start ((channel cli-channel) &key config)
  "Run the REPL until exit. Marks the channel :unavailable if stdin is not a TTY."
  (declare (ignore config))
  (unless (interactive-stream-p *standard-input*)
    (format *error-output*
            "~&enchiridion: stdin is not a terminal, so the cli channel stays down.~%")
    (finish-output *error-output*)
    (setf (enchiridion.channel:channel-live-p channel) nil
          (enchiridion.channel:channel-state channel) :unavailable)
    (return-from enchiridion.channel:channel-start channel))
  (let ((state (cli-channel-repl-state channel)))
    (bordeaux-threads:with-lock-held ((repl-state-lock state))
      (setf (repl-state-stopping-p state) nil
            (repl-state-stopped-p state) nil)))
  (setf (enchiridion.channel:channel-live-p channel) t
        (enchiridion.channel:channel-state channel) :live)
  (unwind-protect
       (run-repl :context (cli-channel-context channel)
                 :output (cli-channel-output channel)
                 :state (cli-channel-repl-state channel))
    (setf (enchiridion.channel:channel-live-p channel) nil
          (enchiridion.channel:channel-state channel) :stopped))
  channel)

(defmethod enchiridion.channel:channel-pause ((channel cli-channel))
  (when (and (enchiridion.channel:channel-live-p channel)
             (not (command-context-respond-interactive (cli-channel-context channel))))
    (return-from enchiridion.channel:channel-pause
      (values "synchronous terminal has no admission gate" nil)))
  (let ((state (cli-channel-repl-state channel)))
    (bordeaux-threads:with-lock-held ((repl-state-lock state))
      (setf (repl-state-paused-p state) t
            (enchiridion.channel:channel-paused-p channel) t)))
  (values "" t))

(defmethod enchiridion.channel:channel-resume ((channel cli-channel))
  (let ((state (cli-channel-repl-state channel)))
    (bordeaux-threads:with-lock-held ((repl-state-lock state))
      (setf (repl-state-paused-p state) nil
            (enchiridion.channel:channel-paused-p channel) nil)))
  (values "" t))

(defmethod enchiridion.channel:channel-drained-p ((channel cli-channel))
  (not (repl-busy-p (cli-channel-repl-state channel))))

(defmethod enchiridion.channel:channel-stop ((channel cli-channel))
  "Signal CHANNEL's REPL loop to stop reading stdin, mark CHANNEL stopped, and return it."
  (setf (enchiridion.channel:channel-live-p channel) nil
        (enchiridion.channel:channel-state channel) :stopped)
  (request-repl-stop (cli-channel-repl-state channel))
  channel)

(defmethod enchiridion.channel:channel-send ((channel cli-channel) target text &key reply-to)
  "Print TEXT on CHANNEL's output stream and return it."
  (declare (ignore target))
  (format (cli-channel-output channel) "~A~%" text)
  (when reply-to
    (format (cli-channel-output channel) "  (reply to ~A)~%" reply-to))
  text)

(defmethod enchiridion.channel:channel-status ((channel cli-channel))
  "Return CHANNEL's state."
  (enchiridion.channel:channel-state channel))

(declaim (ftype (function (&key (:context t)) (values cli-channel &rest t)) start-cli))

(defun start-cli (&key (context *command-context*))
  "Create the CLI channel, run the REPL to completion, and return the channel."
  (let ((channel (make-cli-channel :context context)))
    (enchiridion.channel:channel-start channel)
    channel))
