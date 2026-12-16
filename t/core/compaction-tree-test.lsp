(defpackage #:enchiridion-compaction-tree-test
  (:use #:cl)
  (:import-from #:rove #:deftest #:ok #:ng #:testing)
  (:export #:run))

(in-package #:enchiridion-compaction-tree-test)

(defstruct (compact-fake-backend (:constructor make-compact-fake-backend))
  (seen-prompts '() :type list))

(defmethod enchiridion.llm:complete ((backend compact-fake-backend) messages
                                     &key model tools budget)
  (declare (ignore model tools budget))
  (dolist (m messages)
    (when (string-equal "user" (string (enchiridion.llm:message-role m)))
      (push (enchiridion.llm:message-content m)
            (compact-fake-backend-seen-prompts backend))))
  (enchiridion.llm::%make-completion
   :text "Worked on project setup."
   :model "fake-model"
   :input-tokens 10
   :output-tokens 5))

(defmethod enchiridion.llm:model-capabilities ((backend compact-fake-backend))
  (declare (ignore backend))
  '(:tools nil))

(defmethod enchiridion.llm:backend-name ((backend compact-fake-backend))
  (declare (ignore backend))
  "compact-fake")

(defun scratch-store ()
  "Return a fresh store and its directory."
  (let* ((directory (uiop:ensure-directory-pathname
                     (merge-pathnames
                      (format nil "enchiridion-compaction-tree-test-~D/"
                              (random most-positive-fixnum))
                      (uiop:ensure-directory-pathname *default-pathname-defaults*))))
         (store (enchiridion.memory.store:open-store
                 :path (merge-pathnames "memory.db" directory))))
    (values store directory)))

(defmacro with-store ((store directory) &body body)
  `(multiple-value-bind (,store ,directory) (scratch-store)
     (unwind-protect (progn ,@body)
       (ignore-errors (enchiridion.memory.store:close-store ,store))
       (uiop:delete-directory-tree ,directory
                                   :validate t
                                   :if-does-not-exist :ignore))))

(deftest pinned-constraints-survive-compaction-and-summary-tree-recalls ()
  (with-store (store directory)
    (let* ((ep1 (enchiridion.memory:write-episode
                 store :session "default" :role "user"
                 :body "Always reply with plain bullet points."
                 :provenance "owner" :derive-p nil))
           (ep2 (enchiridion.memory:write-episode
                 store :session "default" :role "assistant"
                 :body "Understood, plain bullet points."
                 :provenance "agent" :derive-p nil))
           ;; Create and promote a generation so summary tree nodes can attach.
           (gen (enchiridion.memory:start-candidate store)))
      (declare (ignore ep2))
      (enchiridion.memory::set-generation-status store gen "candidate")
      (ok (getf (enchiridion.memory:promote-generation store gen) :promoted))
      (let* ((backend (make-compact-fake-backend))
             (agent (enchiridion.kernel:make-agent
                     :name "compactor"
                     :backend backend
                     :directory directory
                     :blocks (list (enchiridion.memory:make-block
                                    :label :persona :text "Compact.")))))
        ;; First incremental compaction extracts pinned constraints.
        (multiple-value-bind (text refusal)
            (enchiridion.kernel::compact-session agent store :model "fake-model")
          (ng refusal)
          (ok (string= "Worked on project setup." text))
          (ok (search "Always reply with plain bullet points."
                      (enchiridion.memory.store:constraints-block store))))
        ;; Rebase compaction preserves pinned constraints and passes them in prompt.
        (multiple-value-bind (text refusal)
            (enchiridion.kernel::compact-session agent store :model "fake-model" :rebase-p t)
          (ng refusal)
          (ok (string= "Worked on project setup." text))
          (ok (search "Always reply with plain bullet points."
                      (enchiridion.memory.store:constraints-block store)))
          (ok (some (lambda (p) (search "Pinned constraints" p))
                    (compact-fake-backend-seen-prompts backend))))
        ;; Summary tree has 2 linked nodes (depth 0 -> depth 1) and recall-summary-children works.
        (let* ((nodes (enchiridion.memory.store:query-rows
                       store "SELECT id, parent_id, depth FROM summaries ORDER BY id ASC"))
               (root-id (enchiridion.memory.store:field (first nodes) "id"))
               (recall (enchiridion.memory:recall-summary-children store root-id)))
          (ok (= 2 (length nodes)))
          (ok (= 0 (enchiridion.memory.store:field (first nodes) "depth")))
          (ok (= 1 (enchiridion.memory.store:field (second nodes) "depth")))
          (ok (= root-id (enchiridion.memory.store:field (second nodes) "parent_id")))
          (ok (= 1 (length (getf recall :children))))
          (ok (some (lambda (e) (= (enchiridion.memory:episode-id ep1)
                                   (enchiridion.memory.store:field e "id")))
                    (getf recall :episodes)))
          (let ((updated (first (enchiridion.memory.store:query-rows
                                 store "SELECT use_count FROM summaries WHERE id = ?"
                                 (list root-id)))))
            (ok (= 1 (enchiridion.memory.store:field updated "use_count")))))))))

(deftest applicability-gating-filters-low-score-and-channel-mismatch ()
  (with-store (store directory)
    (ok (pathnamep directory))
    (let ((enchiridion.memory:*memory-min-pack-score* 0.5)
          (enchiridion.memory:*memory-scope-filter-p* t)
          (rows (list
                 (list :item (list :kind "episode" :id 1 :role "user"
                                   :body "low score" :context '("s1" "cli"))
                       :score 0.2)
                 (list :item (list :kind "episode" :id 2 :role "user"
                                   :body "wrong channel" :context '("s1" "fluxer"))
                       :score 0.9)
                 (list :item (list :kind "episode" :id 3 :role "user"
                                   :body "right channel" :context '("s1" "cli"))
                       :score 0.8))))
      (let ((filtered (enchiridion.memory::filter-applicable-rows rows :channel :cli)))
        (ok (= 1 (length filtered)))
        (ok (= 3 (getf (getf (first filtered) :item) :id))))
      ;; If nothing passes, filter returns NIL.
      (let ((empty (enchiridion.memory::filter-applicable-rows
                    (list (first rows)) :channel :cli)))
        (ok (null empty))))))

(deftest apply-adaptation-settings-enables-fluxer-evidence ()
  (with-store (store directory)
    (let ((enchiridion.kernel:*adaptation-operator-channels* '("cli"))
          (turn (enchiridion.memory.store:record-turn
                 store :role "user" :channel :fluxer
                 :body "Please keep replies concise.")))
      (let ((proposal (list :kind "explicit"
                            :category "style"
                            :text "Keep replies concise."
                            :quote "keep replies concise"
                            :evidence (list (enchiridion.memory.store:turn-row-id turn)))))
        ;; Refused under default CLI-only channels.
        (let ((refused (enchiridion.kernel:adaptation-apply-proposal store directory proposal)))
          (ok (eq :refused (getf refused :status))))
        ;; Accepted once config enables fluxer.
        (enchiridion.kernel:apply-adaptation-settings
         '(:llm (:adaptation-operator-channels ("cli" "fluxer"))))
        (ok (member "fluxer" enchiridion.kernel:*adaptation-operator-channels*
                    :test #'string=))
        (let ((applied (enchiridion.kernel:adaptation-apply-proposal store directory proposal)))
          (ok (eq :applied (getf applied :status))))))))

(deftest learned-state-block-filters-ebm-and-context ()
  (with-store (store directory)
    (ok (pathnamep directory))
    (enchiridion.memory.store:exec
     store "INSERT INTO generations (id, number, status, created_ts, promoted_ts) VALUES (1, 1, 'live', 1, 1)")
    (enchiridion.memory.store:exec
     store "INSERT OR REPLACE INTO memory_state (id, live_generation_id) VALUES (1, 1)")
    (let* ((ep-cli (enchiridion.memory.store:turn-row-id
                    (enchiridion.memory.store:record-turn
                     store :session "s1" :role "user" :channel :cli :body "cli turn")))
           (ep-flx (enchiridion.memory.store:turn-row-id
                    (enchiridion.memory.store:record-turn
                     store :session "s2" :role "user" :channel :fluxer :body "fluxer turn"))))
      (flet ((add-assertion (id subj rel obj ep status retracted imp)
               (enchiridion.memory.store:exec
                store
                "INSERT INTO assertions
                   (id, generation_id, subject, relation, object, polarity, episode_id,
                    tx_from, belief_status, retracted_p, run_id)
                 VALUES (?, 1, ?, ?, ?, 1, ?, 1, ?, ?, 1)"
                (list id subj rel obj ep status retracted))
               (enchiridion.memory.store:exec
                store
                "INSERT INTO activation (kind, id, created_ts, imp) VALUES ('assertion', ?, 1, ?)"
                (list id imp))))
        (add-assertion 101 "user" "prefers" "lisp" ep-cli "supported" 0 9)
        (add-assertion 102 "user" "might_use" "nix" ep-cli "hypothesized" 0 8)
        (add-assertion 103 "user" "hates" "tests" ep-cli "contradicted" 0 10)
        (add-assertion 104 "user" "lives_in" "old_city" ep-cli "supported" 1 10)
        (add-assertion 105 "room" "topic" "fluxer_chat" ep-flx "supported" 0 9))
      (let ((block (enchiridion.memory:learned-state-block
                    store :generation 1 :channel :cli :scope-filter-p t)))
        (ok (search "user prefers lisp" block))
        (ok (search "[hypothesis] user might_use nix" block))
        (ng (search "hates tests" block))
        (ng (search "old_city" block))
        (ng (search "fluxer_chat" block))))))

(deftest copy-live-generation-remaps-summary-parents-and-allows-old-gen-delete ()
  (with-store (store directory)
    (ok (pathnamep directory))
    (let* ((ep1 (enchiridion.memory:write-episode
                 store :session "default" :role "user"
                 :body "Summary source episode."
                 :provenance "owner" :derive-p nil))
           (gen1 (enchiridion.memory:start-candidate store)))
      (enchiridion.memory::set-generation-status store gen1 "candidate")
      (ok (getf (enchiridion.memory:promote-generation store gen1) :promoted))
      (let* ((root1 (enchiridion.kernel::record-summary-node
                     store "Root summary" (list (enchiridion.memory:episode-id ep1))))
             (child1 (enchiridion.kernel::record-summary-node
                      store "Child summary" (list (enchiridion.memory:episode-id ep1)))))
        (ok (integerp root1))
        (ok (integerp child1))
        ;; Copy live generation into a new candidate generation.
        (let* ((gen2 (enchiridion.memory:start-candidate store))
               (nodes2 (enchiridion.memory.store:query-rows
                        store
                        "SELECT id, parent_id, depth FROM summaries
                          WHERE generation_id = ? ORDER BY id ASC"
                        (list gen2)))
               (root2 (enchiridion.memory.store:field (first nodes2) "id"))
               (child2-parent (enchiridion.memory.store:field (second nodes2) "parent_id")))
          (ok (= 2 (length nodes2)))
          (ok (= root2 child2-parent))
          (ng (= root1 child2-parent))
          ;; recall-summary-children works on the remapped root in gen2.
          (let ((recall (enchiridion.memory:recall-summary-children store root2)))
            (ok (= 1 (length (getf recall :children)))))
          ;; Promote gen2 and delete gen1's summaries; FK constraints must succeed.
          (enchiridion.memory::set-generation-status store gen2 "candidate")
          (ok (getf (enchiridion.memory:promote-generation store gen2) :promoted))
          (ok (= 2 (enchiridion.memory.store:exec
                    store "DELETE FROM summaries WHERE generation_id = ?" (list gen1))))
          (let ((recall-after (enchiridion.memory:recall-summary-children store root2)))
            (ok (= 1 (length (getf recall-after :children))))))))))

(deftest pinned-constraints-chronological-and-tight-and-settings-reset ()
  (with-store (store directory)
    (ok (pathnamep directory))
    (enchiridion.memory.store:record-turn
     store :session "s1" :role "user" :channel :cli
     :body "Always use concise bullets.")
    (enchiridion.memory.store:record-turn
     store :session "s1" :role "user" :channel :cli
     :body "That must have been tricky and it always rains here.")
    (enchiridion.memory.store:record-turn
     store :session "s1" :role "user" :channel :cli
     :body "Never push directly to main.")
    (let* ((recent (enchiridion.memory.store:recent-turns store :limit 10))
           (pinned (enchiridion.kernel:extract-pinned-constraints
                    recent :existing "Format: plain text")))
      (ok (search "Format: plain text" pinned))
      (ok (search "Always use concise bullets." pinned))
      (ok (search "Never push directly to main." pinned))
      (ng (search "tricky" pinned))
      ;; Existing precedes earlier turn, which precedes later turn.
      (ok (< (search "Format: plain text" pinned)
             (search "Always use concise bullets." pinned)
             (search "Never push directly to main." pinned))))
    ;; apply-adaptation-settings resets to ("cli") when absent or empty.
    (let ((enchiridion.kernel:*adaptation-operator-channels* '("cli" "fluxer")))
      (enchiridion.kernel:apply-adaptation-settings '(:llm ()))
      (ok (equal '("cli") enchiridion.kernel:*adaptation-operator-channels*))
      (enchiridion.kernel:apply-adaptation-settings
       '(:llm (:adaptation-operator-channels ("cli" "fluxer"))))
      (ok (equal '("cli" "fluxer") enchiridion.kernel:*adaptation-operator-channels*))
      (enchiridion.kernel:apply-adaptation-settings
       '(:llm (:adaptation-operator-channels ())))
      (ok (equal '("cli") enchiridion.kernel:*adaptation-operator-channels*)))))

(defun run ()
  (rove:run-suite *package*))
