;;;; settings.lsp --- Memory module settings bound from the :memory config section.
;;;;
;;;; Loads first in the module; initialized from DEFAULT-CONFIG at load time
;;;; and rebound by CONFIGURE-MEMORY.

(in-package #:enchiridion.memory)

(defvar *memory-enabled-p*)
(setf (documentation '*memory-enabled-p* 'variable)
      "Master switch. NIL makes every integration hook a no-op.")

(defvar *memory-retrieve-p*)
(setf (documentation '*memory-retrieve-p* 'variable)
      "When true, a turn asks for a cue pack.")

(defvar *memory-push-p*)
(setf (documentation '*memory-push-p* 'variable)
      "When true, the four push channels compete for the pack. Off until measured.")

(defvar *memory-record-sleep-p*)
(setf (documentation '*memory-record-sleep-p* 'variable)
      "When true, sleep and compaction turns are appended to the log.")

(defvar *memory-maintenance-batch*)
(setf (documentation '*memory-maintenance-batch* 'variable)
      "Episodes one maintenance pass may derive links and rarity for.")

(defvar *memory-t2-episodes-per-tick*)
(setf (documentation '*memory-t2-episodes-per-tick* 'variable)
      "Episodes one T2 candidate build may parse in one tick. The build is
resumable, so a large log is processed in bounded batches.")

(defvar *memory-embed-settings*)
(setf (documentation '*memory-embed-settings* 'variable)
      "The :memory section's embedding keys, as a plist. The harness builds the
embedder from these; nothing here makes a connection.")

(defvar *memory-rerank-p*)
(setf (documentation '*memory-rerank-p* 'variable)
      "When true, the harness installs a cheap-model reranker. Off until measured.")

(defvar *memory-pack-chars*)
(setf (documentation '*memory-pack-chars* 'variable)
      "The cue pack budget in characters. The resident blocks are charged
separately, so this is not the whole prompt.")

(defvar *memory-min-pack-score* 0.0)
(setf (documentation '*memory-min-pack-score* 'variable)
      "Minimum retrieval score required for an item to enter the cue pack.")

(defvar *memory-scope-filter-p* nil)
(setf (documentation '*memory-scope-filter-p* 'variable)
      "When true, drop episodic candidates from other channels unless high-authority.")

(defvar *retrieval-capture-p*)
(setf (documentation '*retrieval-capture-p* 'variable)
      "When true, a turn's first backend call keeps its exact scrubbed
retrieval block in the agent's private directory. Off by default.")

(defvar *retrieval-capture-entries*)
(setf (documentation '*retrieval-capture-entries* 'variable)
      "How many captured blocks the private capture file retains.")

(defvar *push-max-fraction*)
(setf (documentation '*push-max-fraction* 'variable)
      "Maximum fraction of the cue pack budget that push channels may occupy.")

(defvar *memory-graph-limit*)
(setf (documentation '*memory-graph-limit* 'variable)
      "Link rows one retrieval may load.")

(defvar *memory-gate-margin*)
(setf (documentation '*memory-gate-margin* 'variable)
      "The least outcome delta by which consolidation must beat retention-only.")

(defvar *memory-gate-min-n*)
(setf (documentation '*memory-gate-min-n* 'variable)
      "The fewest outcome rows each arm needs before the utility gate can open.")

(defvar *memory-gate-alpha*)
(setf (documentation '*memory-gate-alpha* 'variable)
      "The one-sided sign test's significance level for the utility gate.")

(defvar *gate-pack-chars*)
(setf (documentation '*gate-pack-chars* 'variable)
      "Pack budget in characters used to score both utility gate arms.")

(defvar *memory-tail-margin*)
(setf (documentation '*memory-tail-margin* 'variable)
      "How far the candidate's recall on rare answers may fall below
retention-only before the tail gate fails.")

(defvar *t2-max-tokens-per-episode*)
(setf (documentation '*t2-max-tokens-per-episode* 'variable)
      "The most cost-weighted tokens the candidates built since the last
promotion may have cost for each episode they derived, for the next one to be
promoted; output counts four times input.")

(defvar *memory-writes-per-episode*)
(setf (documentation '*memory-writes-per-episode* 'variable)
      "Maximum semantic rows a T2 candidate may write per derived episode (volume gate).")

(defparameter +built-in-canaries+
  '((:name "builtin-retrieval" :family "retrieval"
     :cue "velarium map" :expect "copper cabinet")
    (:name "builtin-update" :family "update"
     :cue "torvane dispatch current address" :expect "blue annex" :stale "red annex")
    (:name "builtin-tail" :family "tail"
     :cue "quenvora" :expect "paper sextant"))
  "The shipped retrieval smoke checks. Safety checks are operator-authored.")

(defvar *memory-canaries*
  nil "The configured behavioral checks.")

(defvar *canary-min-families*)
(setf (documentation '*canary-min-families* 'variable)
      "How many canary families must be covered before promotion can be checked.")

(defvar *canary-loss-budget*)
(setf (documentation '*canary-loss-budget* 'variable)
      "Maximum non-safety canary failures tolerated during candidate gating (0 = strict).")

(defvar *tail-rarity-fraction*)
(setf (documentation '*tail-rarity-fraction* 'variable)
      "The share of episodes, rarest first, that the tail gate treats as rare.")

(defvar *tail-min-n*)
(setf (documentation '*tail-min-n* 'variable)
      "The fewest rare tasks a tail sample needs before the gate can be checked.")

(defvar *utility-max-tasks*)
(setf (documentation '*utility-max-tasks* 'variable)
      "The most question-and-answer pairs one utility run scores, newest first.")

(defvar *precision-min*)
(defvar *precision-window*)
(defvar *precision-min-checked*)
(setf (documentation '*precision-min* 'variable)
      "The least share of recent promotions that must pass their post-promotion
check, below which promotion freezes until the operator resets it.")

(defvar *quarantine-max*)
(defvar *quarantine-window*)
(defvar *quarantine-min-candidates*)
(setf (documentation '*quarantine-max* 'variable)
      "The most share of recently gated candidates that may be quarantined,
above which promotion freezes and T2 runs at the frozen interval.")

(defvar *t2-enabled-p*)
(setf (documentation '*t2-enabled-p* 'variable)
      "True when the heartbeat runs T2 passes on their schedule.")

(defvar *t2-episode-threshold*)
(setf (documentation '*t2-episode-threshold* 'variable)
      "New episodes since the last pass that make a T2 pass due before its
interval has elapsed. Ignored while the quarantine rate is over its ceiling.")

(defvar *t2-max-tokens-per-pass*)
(setf (documentation '*t2-max-tokens-per-pass* 'variable)
      "Most cost-weighted tokens T2 may spend in any rolling twenty-four hours;
output counts four times input. A candidate that reaches it pauses and resumes
once the window has room.")

(defvar *t2-deriver-max-tokens*)
(setf (documentation '*t2-deriver-max-tokens* 'variable)
      "The baseline reply cap of one T2 deriver call. The deriver gets a backend
of its own with this cap, so the chat path keeps the :llm section's :max-tokens.")

(defvar *t2-deriver-reasoning-max-tokens*)
(setf (documentation '*t2-deriver-reasoning-max-tokens* 'variable)
      "Reply cap used by the T2 deriver when the model emits reasoning tokens,
giving thinking + JSON output room without inflating cold-start reservations.")

(defvar *t2-deriver-reasoning-effort*)
(setf (documentation '*t2-deriver-reasoning-effort* 'variable)
      "Optional reasoning_effort hint (e.g. \"low\") sent on T2 deriver calls,
or NIL to omit the field.")

(defvar *t2-deriver-batch-size*)
(setf (documentation '*t2-deriver-batch-size* 'variable)
      "Maximum episodes packed into one batched T2 deriver call (1 disables batching).")

(defvar *t2-deriver-batch-chars*)
(setf (documentation '*t2-deriver-batch-chars* 'variable)
      "Maximum total record characters packed into one batched T2 deriver call.")

(defvar *t2-deriver-deadline-seconds*)
(setf (documentation '*t2-deriver-deadline-seconds* 'variable)
      "Maximum wall time in seconds for one T2 derivation HTTP request.")

(defvar *t2-deriver-concurrency*)
(setf (documentation '*t2-deriver-concurrency* 'variable)
      "Maximum concurrent T2 deriver calls (1 derives episodes serially).")

(defvar *t2-deriver-model*)
(setf (documentation '*t2-deriver-model* 'variable)
      "Model used by the T2 deriver, or NIL to use the cheap tier's model.")

(defvar *t2-interval-seconds*)
(defvar *t2-frozen-interval-seconds*)
(setf (documentation '*t2-frozen-interval-seconds* 'variable)
      "The T2 interval while the quarantine rate is over its ceiling.")

(defvar *compaction-rebase-every*)
(setf (documentation '*compaction-rebase-every* 'variable)
      "Rebuild the session block from raw turns every N compaction passes to avoid summary drift.")

(defvar *compaction-rebase-turns*)
(setf (documentation '*compaction-rebase-turns* 'variable)
      "How many raw turns a rebase pass reads.")

(defvar *block-limits*)
(setf (documentation '*block-limits* 'variable)
      "Character limits per block label, merged key by key over the shipped :block-limits.")

(defvar *unlisted-block-limit*)
(setf (documentation '*unlisted-block-limit* 'variable)
      "The limit for a block whose label *BLOCK-LIMITS* does not name.")

(defvar *recent-turn-count* 6
  "How many recent turns a prompt may carry, before the character budget.")

(defvar *recent-window-chars* 4000
  "Maximum total characters of recent conversation carried in a prompt (joint bound with *RECENT-TURN-COUNT*).")

(declaim (ftype (function (list list) list) merge-plist))

(defun merge-plist (base overrides)
  "Return a fresh copy of BASE with each key of OVERRIDES set over it."
  (let ((merged (copy-list base)))
    (loop for (key value) on overrides by #'cddr
          do (setf (getf merged key) value))
    merged))

(defun memory-option (config key default)
  "Return KEY from CONFIG's :memory section, or DEFAULT when it is absent.
Reads a key the shipped configuration does not name yet."
  (let ((entry (assoc key (enchiridion:config-section config :memory) :test #'eq)))
    (if entry (second entry) default)))

(declaim (ftype (function (t) t) apply-memory-settings))

(defun configured-canaries (value)
  "Return the canary list configured by VALUE."
  (cond ((eq value :built-in) +built-in-canaries+)
        ((listp value) value)
        (t (error 'enchiridion.errors:configuration-error
                  :key :canaries :detail "Use :built-in or a list of canaries."))))

(defun apply-memory-settings (config)
  "Bind every memory special from the :memory section of CONFIG, falling back
key by key to the shipped defaults. Return NIL."
  (flet ((setting (key)
           (enchiridion:config-setting config :memory key))
         (shipped (key)
           (enchiridion:config-setting (enchiridion:default-config) :memory key)))
    (setf *t2-deriver-deadline-seconds*
          (let ((seconds (setting :t2-deriver-deadline-seconds)))
            (unless (typep seconds '(integer 1 *))
              (error 'enchiridion.errors:configuration-error
                     :key :t2-deriver-deadline-seconds :detail "Use a positive integer."))
            seconds)
          *memory-canaries* (configured-canaries (setting :canaries))
          *memory-enabled-p* (not (null (setting :enabled)))
          *memory-retrieve-p* (not (null (setting :retrieve)))
          *memory-push-p* (not (null (setting :push)))
          *memory-record-sleep-p* (not (null (setting :record-sleep)))
          *memory-rerank-p* (not (null (setting :rerank)))
          *memory-embed-settings* (list :enabled (not (null (setting :embed)))
                                        :model (setting :embed-model)
                                        :dimensions (setting :embed-dimensions)
                                        :base-url (setting :embed-base-url)
                                        :key-env (setting :embed-key-env))
          *memory-maintenance-batch* (setting :maintenance-batch)
          *memory-t2-episodes-per-tick* (setting :t2-max-episodes-per-tick)
          *memory-pack-chars* (setting :pack-chars)
          *memory-min-pack-score* (float (setting :min-pack-score))
          *memory-scope-filter-p* (not (null (setting :scope-filter)))
          *recent-turn-count* (max 0 (setting :recent-turns))
          *recent-window-chars* (max 0 (setting :recent-window-chars))
          *retrieval-capture-p*
          (not (null (memory-option config :capture nil)))
          *retrieval-capture-entries*
          (let ((entries (memory-option config :capture-entries 200)))
            (unless (typep entries '(integer 1 *))
              (error 'enchiridion.errors:configuration-error
                     :key :capture-entries
                     :detail "Use a positive integer."))
            entries)
          *push-max-fraction* (setting :push-max-fraction)
          *memory-graph-limit* (setting :graph-limit)
          *memory-gate-margin* (setting :gate-margin)
          *memory-gate-min-n* (setting :gate-min-n)
          *memory-writes-per-episode* (setting :t2-writes-per-episode)
          *memory-gate-alpha* (setting :gate-alpha)
          *memory-tail-margin* (setting :tail-margin)
          *gate-pack-chars* (or (setting :gate-pack-chars) *memory-pack-chars*)
          *t2-max-tokens-per-episode* (setting :t2-max-tokens-per-episode)
          *canary-min-families* (setting :canary-min-families)
          *canary-loss-budget* (max 0 (setting :canary-loss-budget))
          *tail-rarity-fraction* (setting :tail-rarity-fraction)
          *tail-min-n* (setting :tail-min-n)
          *utility-max-tasks* (setting :utility-max-tasks)
          *precision-min* (setting :precision-min)
          *precision-window* (setting :precision-window)
          *precision-min-checked* (setting :precision-min-checked)
          *quarantine-max* (setting :quarantine-max)
          *quarantine-window* (setting :quarantine-window)
          *quarantine-min-candidates* (setting :quarantine-min-candidates)
          *t2-enabled-p* (not (null (setting :t2-enabled)))
          *t2-episode-threshold* (setting :t2-episode-threshold)
          *t2-max-tokens-per-pass* (setting :t2-max-tokens-per-pass)
          *t2-deriver-max-tokens* (setting :t2-deriver-max-tokens)
          *t2-deriver-reasoning-max-tokens* (setting :t2-deriver-reasoning-max-tokens)
          *t2-deriver-reasoning-effort* (let ((effort (setting :t2-deriver-reasoning-effort)))
                                          (and (stringp effort) (plusp (length effort)) effort))
          *t2-deriver-batch-size* (max 1 (setting :t2-deriver-batch-size))
          *t2-deriver-batch-chars* (max 1000 (setting :t2-deriver-batch-chars))
          *t2-deriver-concurrency* (max 1 (setting :t2-deriver-concurrency))
          *t2-deriver-model* (let ((own (setting :t2-deriver-model)))
                               (cond
                                 ((and (stringp own) (plusp (length own))) own)
                                 ((and (consp own) (not (null own))) own)
                                 (t nil)))
          *t2-interval-seconds* (setting :t2-interval-seconds)
          *t2-frozen-interval-seconds* (setting :t2-frozen-interval-seconds)
          *compaction-rebase-every* (setting :compaction-rebase-every)
          *compaction-rebase-turns* (setting :compaction-rebase-turns)
          ;; An operator who writes (:persona 8000) keeps the other limits.
          *block-limits* (merge-plist (shipped :block-limits)
                                      (let ((own (setting :block-limits)))
                                        (if (listp own) own '())))
          *unlisted-block-limit* (setting :unlisted-block-limit)))
  nil)

(apply-memory-settings (enchiridion:default-config))
