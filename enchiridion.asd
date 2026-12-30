;;;; enchiridion.asd --- The core system.

(defsystem "enchiridion"
  :description "An autonomous agent harness with a strange memory model"
  :author "penny <penny@hexmani.ac>"
  :license "0BSD"
  :version "0.1.0"
  :homepage "https://tangled.org/hexmani.ac/enchiridion"

  ;; Deterministic load order. Packages before the files that use them,
  ;; conditions before the code that signals them.
  ;;
  ;; dbi and dbd-sqlite3 are the SQLite binding the memory store opens. The
  ;; driver is named rather than left to DBI's own loader, so opening a store
  ;; never depends on a system load inside a query.
  ;;
  ;; hunchentoot serves the webhook. clack was named in the plan for that job,
  ;; but the core clack system ships no handler: clackup needs
  ;; clack-handler-hunchentoot, which is the same hunchentoot plus a
  ;; middleware layer nothing here uses. websocket-driver-client serves the chat
  ;; gateway: dexador is an HTTP client and has no WebSocket support at all.
  :serial t
  :depends-on ("alexandria" "cl-ppcre" "dexador" "com.inuoe.jzon"
               "cl-jschema" "usocket" "bordeaux-threads"
               "hunchentoot" "websocket-driver-client"
               "dbi" "dbd-sqlite3"
               ;; The cloud handlers sign their requests: AWS with HMAC-SHA256
               ;; and GCP with an RS256 JWT. Ironclad is the one primitive
               ;; source, and cl-base64 turns the JWT into the URL-safe text
               ;; the token endpoint wants.
               "ironclad" "cl-base64")
  :components
  ((:module "src"
    :serial t
    :default-component-class "cl-source-file.lsp"
    :components
    ((:module "enchiridion"
      :serial t
      :default-component-class "cl-source-file.lsp"
      :components
      ((:file "packages")
       (:file "compat")
       (:file "config")
       (:file "git")
       (:file "errors")
       (:file "log")
       (:file "media")
       (:file "media-history")
       (:module "mcp"
        :serial t
        :default-component-class "cl-source-file.lsp"
        :components
        ((:file "jsonrpc")
         (:file "server")
         (:file "client")))
       (:module "llm"
        :serial t
        :default-component-class "cl-source-file.lsp"
        :components
        ((:file "secrets")
         (:file "protocol")
         ;; Vendor-neutral plumbing. JSON and HTTP live here and not inside a
         ;; provider file, so no adapter owns infrastructure the others need.
         (:file "json")
         (:file "http")
         ;; The adapter registry and the declarative quirk profiles. Vendor
         ;; files register themselves here; nothing above names a vendor.
         (:file "registry")
         (:file "dialects")
         (:file "auth")
         (:file "oauth")
         ;; The generic handlers. Each owns one wire schema that many vendors
         ;; speak, and consults a dialect rather than branching on a provider.
         (:file "openai")
         (:file "openai-oauth")
         (:file "openai-responses")
         (:file "anthropic")
         ;; Vendor-only APIs, one file per vendor, each reusing a schema above
         ;; and owning its transport, path and signing.
         (:file "aws-sigv4")
         (:file "bedrock")
         (:file "gcp-oauth")
         (:file "vertex")
         ;; The runtime catalog and the provider table that consumes it.
         (:file "catalog")
         (:file "providers")
         (:file "router")
         (:file "acp")))
       (:module "memory"
        :serial t
        :default-component-class "cl-source-file.lsp"
        :components
        ((:file "settings")
         (:file "blocks")
         ;; The EPISODIC DDL is data only and loads before the store so
         ;; OPEN-STORE can create the whole schema from one list.
         (:file "episodic-ddl")
         (:file "store")
         ;; The memory model loads after the store because every function that
         ;; writes reaches the store primitives. It loads before the tools and
         ;; the kernel, which are its callers.
         (:file "tiers")
         (:file "episodic")
         ;; Dense candidates. After the scorer, whose candidate shape it
         ;; reuses, and before the hooks, which call it.
         (:file "vectors")
         (:file "cue")
         (:file "episodic-hooks")
         (:file "sim")
         (:file "procedures")
         (:file "generations")
         (:file "canaries")
         (:file "gates")
         (:file "derive")
         (:file "seed")
         (:file "state")
         (:file "backup")))
       (:module "tools"
        :serial t
        :default-component-class "cl-source-file.lsp"
        :components
        ((:file "schema")
         (:file "registry")
         (:file "pipe")
         (:file "broker")
         (:module "builtin"
          :serial t
          :default-component-class "cl-source-file.lsp"
          :components
          ((:file "file")
           (:file "shell")
           (:file "search")
           (:file "blockops")
           (:file "memory")
           (:file "meta")
           (:file "presence")
           (:file "proactive")
           (:file "reply")
           (:file "web")
           (:file "paperclips")
           (:file "register")))))
       (:file "hooks")
       (:module "plugin"
        :serial t
        :default-component-class "cl-source-file.lsp"
        :components
        ((:file "loader")
         (:file "verify")
         (:file "manifest")))
       ;; The channel protocol is what the supervisor speaks, so it loads
       ;; first. The command table is the top of the stack: it calls the
       ;; supervisor and one kernel function, so it loads after both. The
       ;; alternative, forward declarations for nine signatures, is a second
       ;; copy of those signatures and a copy is a thing that drifts.
       (:module "channel"
        :serial t
        :default-component-class "cl-source-file.lsp"
        :components
        ((:file "protocol")
         ;; The webhook is a channel like the terminal one, and it needs only
         ;; the protocol, the JSON writer and the server: it never mentions a
         ;; supervisor, a store or a kernel, which is why it can load here.
         (:file "http")
         ;; The Fluxer channel is a second channel and not a branch in the
         ;; supervisor: it was written only after a live gateway stayed up.
         ;; It needs the protocol, the scrubber, the configuration reader,
         ;; and the websocket client, all of which load before this module.
         (:file "fluxer")
         (:file "discord")))
       (:file "supervisor")
       (:file "browser")
       (:file "kernel")
       ;; The bearing, the evidence checks, and the one proposal a maintenance
       ;; pass may leave. It loads after the kernel because it reads agents and
       ;; before sleep because the maintenance pass calls it.
       (:file "adaptation")
       ;; The heartbeat, the sleep agent and compaction. It is in the kernel
       ;; package and it loads after it, because it calls RUN-TURN and because
       ;; the supervisor schedules a tick through a hook rather than reaching
       ;; forward for one.
       (:file "sleep")
       (:module "cli"
        :pathname "channel"
        :serial t
        :default-component-class "cl-source-file.lsp"
        :components
        ((:file "cli")
         (:file "discord-ops")
         (:file "discord-commands"))))))))

  ;; A warning is a failure. Style warnings nobody reads are warnings nobody
  ;; fixes, and #check is the gate every commit passes through, so the gate
  ;; has to actually fail. The agent runs the same code path, which is why a
  ;; problem the operator can see is a problem the agent cannot hide.
  ;; A warning is a failure. Three things have to hold for that to be true.
  ;;
  ;; The handler catches a warning raised while this file compiles. The binding
  ;; makes UIOP:COMPILE-FILE*, which decides whether a file's warnings are
  ;; fatal, treat them as fatal. :OVERRIDE catches the warning SBCL defers to
  ;; the end of the outermost compilation unit: ASDF keeps a unit open for the
  ;; whole plan, so without it an undefined function in this file is reported
  ;; after this hook returned and no handler is left to see it.
  ;;
  ;; The binding is scoped to this one file, so a dependency that compiles with
  ;; a warning of its own does not stop this system's build.
  :around-compile
  (lambda (compile-function)
    (handler-bind ((warning #'error))
      (let ((asdf:*compile-file-warnings-behaviour* :error))
        (with-compilation-unit (:override t)
          (funcall compile-function)))))

  :in-order-to ((test-op (test-op "enchiridion-tests"))))

;;;; src/main.lsp is the script the wrapper runs with --script. It is not a
;;;; system component because loading a system must never start an agent, and
;;;; this file's top level form is the program. #check compiles it explicitly,
;;;; so it is still covered by the gate.