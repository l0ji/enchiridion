;;;; Copy to config.lsp. Keep API keys and tokens in .env.
;;;; All settings: docs/config-reference.md

(in-package #:enchiridion.user)

(defparameter *enchiridion-config*
  '(:llm
    ;; :openai, :opencode or :anthropic. NIL selects from available API keys
    (:provider nil)

    ;; NIL uses the default model. Cheap and sleep fall back to primary
    (:model-primary nil)             ; conversations and tools
    (:model-cheap nil)               ; memory summaries
    (:model-sleep nil)               ; background work
    (:max-tokens 4096)               ; reply token cap
    (:providers-ttl-seconds 86400)   ; catalog cache lifetime, seconds
    (:adaptation-operator-channels ("cli"))   ; add "fluxer" or "discord" so DMs count as ADAPT.md evidence

    :channels
    ;; HTTP, Fluxer and Discord are off until enabled here or with --channel
    (:http
     (:enabled nil)
     (:bind "127.0.0.1")
     (:port 8787)
     (:token-env "ENCHIRIDION_HTTP_TOKEN"))

    (:fluxer
     (:enabled nil)
     (:allowed-users nil)            ; e.g. ("your-user-id")
     (:token-env "FLUXER_BOT_TOKEN")
     (:dm-debounce-seconds 2)        ; coalesce rapid bursts of small DMs (0 disables)
     (:typing-wait-seconds 8)        ; wait for a sender who is typing
     (:outbound-typing t)            ; show typing indicator while working on a DM
     (:max-mid-turn-messages 8)      ; max send-message calls per DM turn (0 disables)
     (:custom-status t)              ; temporary public mood
     (:custom-status-user nil))      ; optionally restrict status to one user

    (:discord
     (:enabled nil)
     (:allowed-users nil)            ; e.g. ("your-discord-user-id")
     (:guild-id nil)                 ; guild for immediate slash command registration
     (:token-env "DISCORD_BOT_TOKEN")
     (:operator-user nil)            ; optional pinned operator user ID
     (:dm-debounce-seconds 2)        ; coalesce rapid bursts of small DMs (0 disables)
     (:typing-wait-seconds 8)        ; wait for a sender who is typing
     (:outbound-typing t)            ; show typing indicator while working on a DM
     (:max-mid-turn-messages 8)      ; max send-message calls per turn (0 disables)
     (:custom-status t)              ; temporary public mood
     (:custom-status-ttl-seconds 300)
     (:custom-status-cooldown-seconds 60))

    :sleep
    ;; Background work during serve. NIL disables the schedule
    (:enabled t)
    (:interval-seconds 900)
    ;; Proactive DMs during sleep passes (off until enabled)
    (:proactive nil)
    (:proactive-channel "fluxer")
    (:proactive-target nil)          ; optional DM channel ID; NIL uses last inbound DM
    (:proactive-interval-seconds 0)  ; idle seconds before a check-in; 0 every idle tick, NIL disables
    (:quiet-hours nil)               ; (start end) on your clock; NIL disables
    (:utc-offset nil)                ; e.g. -5 for EST, -4 for EDT; NIL uses local clock
    (:max-proactive-per-day nil)     ; optional 24h cap; NIL leaves frequency to the agent
    (:max-proactive-unanswered nil)  ; unanswered proactive DMs before a reply; NIL disables

    :budget
    (:max-tool-rounds 64)          ; per interactive or sleep turn
    ;; Background token caps, not spending limits for chat or ask
    (:max-tokens-per-tick 400000)
    (:max-tokens-per-day 40000000)))
