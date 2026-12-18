(defpackage #:enchiridion-episodic-hooks-test
  (:use #:cl)
  (:import-from #:rove #:deftest #:ok #:ng #:testing)
  (:export #:run))

(in-package #:enchiridion-episodic-hooks-test)

(defstruct (recording-backend (:constructor make-recording-backend))
  (transcript '() :type list))

(defmethod enchiridion.llm:complete ((backend recording-backend) messages
                                     &key model tools budget)
  (declare (ignore model tools budget))
  (setf (recording-backend-transcript backend) messages)
  (enchiridion.llm::%make-completion
   :text "fake reply"
   :model "fake-model"
   :input-tokens 7
   :output-tokens 3))

(defmethod enchiridion.llm:model-capabilities ((backend recording-backend))
  (declare (ignore backend))
  '(:tools nil))

(defmethod enchiridion.llm:backend-name ((backend recording-backend))
  (declare (ignore backend))
  "recording")

(defun scratch-store ()
  "Return a fresh store and its directory."
  (let* ((directory (uiop:ensure-directory-pathname
                     (merge-pathnames
                      (format nil "enchiridion-episodic-hooks-test-~D/"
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

(defun make-test-agent (backend)
  (enchiridion.kernel:make-agent
   :blocks (list (enchiridion.memory:make-block
                  :label :persona :text "identity" :limit 100))
   :backend backend
   :tools-p nil))

(defun count-rows (store sql &optional parameters)
  (enchiridion.memory.store:field
   (first (enchiridion.memory.store:query-rows store sql parameters))
   "n"))

(deftest a-turn-with-a-store-writes-one-episode-per-turn ()
  (with-store (store directory)
    (let* ((backend (make-recording-backend))
           (agent (make-test-agent backend))
           (session (enchiridion.kernel:make-session :agent agent)))
      (enchiridion.kernel:run-turn agent "the index is on port 8080"
                                   :session session :store store)
      (testing "the transcript and the log both record the turn pair"
        (ok (= 2 (count-rows store "SELECT COUNT(*) AS n FROM turns")))
        (ok (= 2 (count-rows store "SELECT COUNT(*) AS n FROM episodes"))))
      (testing "a first turn has no earlier record to retrieve"
        (ok (zerop (count-rows store "SELECT COUNT(*) AS n FROM retrievals")))))))


(deftest media-replay-follows-episode-and-route ()
  (with-store (store directory)
    (let* ((enchiridion.media::*history* nil)
           (backend (make-recording-backend))
           (agent (make-test-agent backend))
           (session (enchiridion.kernel:make-session :agent agent))
           (part (enchiridion.media:from-bytes #(37 80 68 70 45) "application/pdf")))
      (flet ((turn (route &optional parts)
               (enchiridion.kernel:run-turn agent "review this" :parts parts
                                            :session session :store store :route route)
               (loop for message in (recording-backend-transcript backend)
                     append (enchiridion.llm:message-parts message))))
        (ok (equal (list part) (turn '(:fluxer "alice") (list part))))
        (ok (equal (list part) (turn '(:fluxer "alice"))))
        (ng (turn '(:fluxer "bob")))))))

(deftest a-later-turn-receives-a-pack-in-the-user-message-only ()
  (with-store (store directory)
    (let* ((backend (make-recording-backend))
           (agent (make-test-agent backend))
           (session (enchiridion.kernel:make-session :agent agent)))
      (enchiridion.kernel:run-turn agent "the index is on port 8080"
                                   :session session :store store)
      (enchiridion.kernel:run-turn agent "what port is the index on"
                                   :session (enchiridion.kernel:make-session :agent agent) :store store)
      (let ((transcript (recording-backend-transcript backend)))
        (testing "the system prompt is the frozen snapshot, not the pack"
          (ok (string= "system" (enchiridion.llm:message-role (first transcript))))
          (ng (search "Retrieved records"
                      (enchiridion.llm:message-content (first transcript)))))
        (testing "the pack reaches this turn's user message and no history row"
          (let ((current (car (last transcript)))
                (history (butlast transcript)))
            (ok (string= "user" (enchiridion.llm:message-role current)))
            (ok (search "Retrieved records"
                        (enchiridion.llm:message-content current)))
            (ok (search "[ref episode-"
                        (enchiridion.llm:message-content current)))
            (ok (null (find-if (lambda (message)
                                 (search "Retrieved records"
                                         (enchiridion.llm:message-content message)))
                               history))))))
      (testing "the stored user turn is the operator's text, not the pack"
        (let ((row (first (enchiridion.memory.store:search-sessions
                           store "what port is the index on"))))
          (ok row)
          (ok (string= "what port is the index on"
                       (enchiridion.memory.store:turn-row-body row)))))
      (testing "the retrieval prediction was written"
        (ok (plusp (count-rows store "SELECT COUNT(*) AS n FROM retrievals")))))))


(deftest people-keep-full-private-history-outside-the-prompt-window ()
  (with-store (store directory)
    (let ((long (make-string 1500 :initial-element #\x)))
      (enchiridion.memory.store:remember-person store "a" long "quartz" "Likes maps")
      (enchiridion.memory.store:remember-person store "b" "private" "quartz" nil)
      (ok (equal long (enchiridion.memory.store:field
                       (first (enchiridion.memory.store:query-rows
                               store "SELECT message FROM person_exchanges WHERE person = 'a'"))
                       "message"))))
    (dotimes (i 6)
      (enchiridion.memory.store:remember-person store "a" (princ-to-string i) "reply" nil))
    (multiple-value-bind (note recent) (enchiridion.memory.store:person-memory store "a")
      (ok (equal "Likes maps" note))
      (ok (= 4 (length recent)))
      (ok (equal "2" (aref (aref recent 0) 0))))
    (multiple-value-bind (note context)
        (enchiridion.memory:person-context store "a" "remember quartz?")
      (ok (equal "Likes maps" note))
      (ok (= 5 (length context)))
      (ok (equal "quartz" (aref (aref context 0) 1))))
    (ng (enchiridion.memory.store:recent-turns store))
    (enchiridion.memory.store:remember-person store "b" "hello" "hi" "Prefers short replies")
    (enchiridion.memory.store:forget-person store "a")
    (ng (enchiridion.memory.store:person-memory store "a"))
    (ng (enchiridion.memory.store:query-rows
         store "SELECT id FROM person_exchanges WHERE person = 'a'"))
    (ok (equal "Prefers short replies" (enchiridion.memory.store:person-memory store "b")))))

(deftest current-voice-follows-background-and-refreshes-without-a-restart ()
  (with-store (store directory)
    (let* ((backend (make-recording-backend))
           (path (merge-pathnames "SOUL.md" directory))
           (agent (enchiridion.kernel:make-agent :directory directory :backend backend
                                                  :store store :tools-p nil)))
      (flet ((prompt (channel)
               (enchiridion.kernel:run-turn agent "hello" :channel channel)
               (enchiridion.llm:message-content (first (recording-backend-transcript backend)))))
        (enchiridion.memory:write-block-file path "old register")
        (ok (search "old register" (prompt :cli)))
        (enchiridion.memory:write-block-file path "current register")
        (let ((text (prompt :fluxer)))
          (ng (search "old register" text))
          (ok (< (search "## ledger" text) (search "current register" text)))
          (ok (search enchiridion.kernel::+operator-privacy-note+ text)))
        (dolist (channel '(:sleep :http))
          (let ((text (prompt channel)))
            (ok (search enchiridion.kernel::+privacy-note+ text))
            (ng (search enchiridion.kernel::+operator-privacy-note+ text))))))))

(deftest recent-conversation-takes-precedence-over-automatic-recall ()
  (with-store (store directory)
    (let* ((backend (make-recording-backend))
           (agent (make-test-agent backend))
           (session (enchiridion.kernel:make-session :agent agent)))
      (enchiridion.memory.store:record-turn
       store :session "old" :role "user" :channel :cli
       :body "The index port was 8080. Quartz is blue.")
      (enchiridion.memory.store:record-turn
       store :session (enchiridion.kernel:session-id session) :role "user"
       :channel :cli :body "The index port is now 9090.")
      (flet ((ask (text)
               (enchiridion.kernel:run-turn agent text :session session :store store)
               (mapcar #'enchiridion.llm:message-content
                       (recording-backend-transcript backend))))
        (let ((messages (ask "what port is the index on")))
          (ok (some (lambda (text) (search "9090" text)) messages))
          (ng (some (lambda (text) (search "8080" text)) messages))
          (ng (search "Retrieved records" (car (last messages)))))
        (dolist (text '("yeah what about that" "quartz quartz" "quartz pendulum"))
          (ng (search "Retrieved records" (car (last (ask text))))))
        (ok (zerop (count-rows store "SELECT COUNT(*) AS n FROM retrievals")))
        (ok (search "Quartz is blue" (car (last (ask "remember quartz?")))))))))

(deftest the-transcript-and-saved-memories-are-episodes ()
  (with-store (store directory)
    (enchiridion.memory.store:record-turn store :session "s" :role "user"
                                          :body "the build failed")
    (enchiridion.memory.store:save-memory store "note" "the linker could not find the library")
    (testing "one log holds both rows"
      (ok (= 2 (count-rows store "SELECT COUNT(*) AS n FROM episodes"))))
    (testing "the transcript view sees the turn and not the memory"
      (ok (= 1 (count-rows store "SELECT COUNT(*) AS n FROM turns")))
      (ok (= 1 (length (enchiridion.memory.store:search-sessions store "build")))))
    (testing "the memories view sees the memory and not the turn"
      (ok (= 1 (count-rows store "SELECT COUNT(*) AS n FROM memories")))
      (ok (= 1 (length (enchiridion.memory.store:search-memories store "linker")))))))


(deftest the-recent-window-can-carry-each-turns-time ()
  (with-store (store directory)
    (enchiridion.memory.store:record-turn store :session "s" :role "user" :body "hello"
                                          :channel :fluxer :ts 1700000000)
    (enchiridion.memory.store:record-turn store :session "s" :role "assistant" :body "hi"
                                          :channel :fluxer :ts 1700000060)
    (testing "with-time keeps the stored time beside each turn"
      (ok (equal '(("user" "hello" 1700000000) ("assistant" "hi" 1700000060))
                 (enchiridion.memory:conversation-window store :session "s" :with-time t))))
    (testing "the default stays the pair older callers expect"
      (ok (equal '(("user" . "hello") ("assistant" . "hi"))
                 (enchiridion.memory:conversation-window store :session "s"))))))

(deftest recent-history-is-limited-within-the-session
  (with-store (store directory)
    (enchiridion.memory.store:record-turn store :session "dm" :body "private history")
    (enchiridion.memory.store:record-turn store :session "dm" :body "maintenance"
                                         :channel :sleep)
    (dotimes (i 6)
      (enchiridion.memory.store:record-turn store :session "room" :body "room chatter"))
    (ok (equal '(("user" . "private history"))
               (enchiridion.memory:conversation-window store :session "dm" :limit 1)))
    (ok (null (enchiridion.memory:conversation-window store :session nil :limit 1)))))

(deftest status-reports-the-log-and-the-live-layer ()
  (with-store (store directory)
    (let ((status (enchiridion.memory:memory-status store)))
      (ok (getf status :enabled))
      (ok (= 0 (getf status :live-generation)))
      (ok (= 0 (getf status :episodes)))
      (testing "and the disk side is part of the status"
        (ok (plusp (getf status :store-bytes)))
        (ok (integerp (getf status :store-reclaimable-bytes)))
        (ng (getf status :store-oldest-ts))))))


(deftest configuration-binds-the-switches ()
  (let ((enchiridion.memory::*memory-enabled-p* t))
    (unwind-protect
         (progn
           (enchiridion.memory:configure-memory
            '(:memory (:enabled nil) (:retrieve nil) (:push t) (:pack-chars 100)))
           (testing "the master switch and the derived switches follow the section"
             (ok (not (enchiridion.memory:enabled-p)))
             (ok (not (enchiridion.memory:retrieval-enabled-p)))
             (ok (not (enchiridion.memory:push-enabled-p))))
           (testing "the pack budget follows the section"
             (ok (= 100 enchiridion.memory::*memory-pack-chars*)))
           (enchiridion.memory:configure-memory
            '(:memory (:block-limits (:persona 9000)) (:graph-limit 7)
                      (:push-max-fraction 0.25) (:gate-margin 0.3)
                      (:gate-min-n 3) (:t2-writes-per-episode 9)))
           (testing "a block limit the operator sets is the one a block gets"
             (ok (= 9000 (enchiridion.memory:default-block-limit :persona)))
             (ok (= 9000 (enchiridion.memory:block-limit
                          (enchiridion.memory:make-block :label :persona)))))
           (testing "and the limits the operator left out keep their shipped value"
             (ok (= (getf (enchiridion:config-section-value
                           (enchiridion:default-config) :memory :block-limits)
                          :world)
                    (enchiridion.memory:default-block-limit :world))))
           (testing "the retrieval, push, and gate settings follow the section"
             (ok (= 7 enchiridion.memory:*memory-graph-limit*))
             (ok (= 0.25 enchiridion.memory:*push-max-fraction*))
             (ok (= 0.3 enchiridion.memory:*memory-gate-margin*))
             (ok (= 3 enchiridion.memory:*memory-gate-min-n*))
             (ok (= 9 enchiridion.memory:*memory-writes-per-episode*)))
           (enchiridion.memory:configure-memory
            '(:memory (:enabled t) (:push t)))
           (testing "push needs the master switch and its own flag"
             (ok (enchiridion.memory:enabled-p))
             (ok (enchiridion.memory:push-enabled-p))))
      (enchiridion.memory:configure-memory
       (enchiridion:default-config)))))


(deftest every-episode-gets-an-activation-row-from-its-own-time ()
  (with-store (store directory)
    (let ((old (enchiridion.memory.store:record-turn
                store :session "s" :role "user" :body "the old plan" :ts 1000))
          (memory (enchiridion.memory.store:save-memory
                   store "note" "the saved plan" :ts 2000)))
      (testing "a turn's row starts at its write time with one encoding"
        (let ((row (first (enchiridion.memory.store:query-rows
                           store "SELECT * FROM activation WHERE kind = 'episode' AND id = ?"
                           (list (enchiridion.memory.store:turn-row-id old))))))
          (ok (= 1000 (enchiridion.memory.store:field row "created_ts")))
          (ok (= 1 (enchiridion.memory.store:field row "n_enc")))
          (ok (= 3 (enchiridion.memory.store:field row "imp")))))
      (testing "a saved memory starts more important than a turn"
        (ok (= 7 (count-rows store "SELECT imp AS n FROM activation
                                     WHERE kind = 'episode' AND id = ?"
                             (list memory)))))
      (testing "the candidate carries the stored write time, so age can rank"
        (let ((candidate (first (enchiridion.memory:candidates-for
                                 store "old plan" :now 5000))))
          (ok (= 1000 (enchiridion.memory::activation-created-ts
                       (getf candidate :activation))))))
      (testing "deleting the session removes its activation rows"
        (enchiridion.memory.store:delete-session store "s")
        (ok (= 0 (count-rows store "SELECT COUNT(*) AS n FROM activation
                                     WHERE kind = 'episode' AND id = ?"
                             (list (enchiridion.memory.store:turn-row-id old)))))))))

(deftest a-store-without-activation-rows-is-backfilled-on-open ()
  (multiple-value-bind (store directory) (scratch-store)
    (unwind-protect
         (let ((path (enchiridion.memory.store:store-path store)))
           (enchiridion.memory.store:record-turn store :session "s" :body "kept text" :ts 42)
           ;; A store from before the trigger: no activation row, version 1.
           (enchiridion.memory.store::exec store "DELETE FROM activation")
           (enchiridion.memory.store::set-schema-version store 1)
           (enchiridion.memory.store:close-store store)
           (setf store (enchiridion.memory.store:open-store :path path))
           (ok (= 42 (count-rows store "SELECT created_ts AS n FROM activation")))
           (ok (= enchiridion.memory.store::+schema-version+
                  (enchiridion.memory.store::schema-version store))))
      (ignore-errors (enchiridion.memory.store:close-store store))
      (uiop:delete-directory-tree directory :validate t :if-does-not-exist :ignore))))

(deftest a-candidate-carries-its-bm25-relevance ()
  (with-store (store directory)
    (enchiridion.memory.store:record-turn
     store :session "s" :body "zebra zebra zebra stripes")
    (enchiridion.memory.store:record-turn
     store :session "s" :body "a long note that mentions a zebra once among many other words about the weather and the road and the town")
    (let* ((candidates (enchiridion.memory:candidates-for store "zebra stripes"))
           (scores (mapcar (lambda (c) (getf c :lexical)) candidates)))
      (testing "every candidate has a score and the closer match scores higher"
        (ok (= 2 (length candidates)))
        (ok (every #'realp scores))
        (ok (> (getf (find-if (lambda (c) (search "stripes" (getf c :body))) candidates)
                     :lexical)
               (getf (find-if (lambda (c) (search "weather" (getf c :body))) candidates)
                     :lexical)))))
    (testing "with only the lexical weight, the closer match ranks first"
      (let* ((enchiridion.memory:*memory-parameters*
               (let ((p (copy-list enchiridion.memory:*memory-parameters*)))
                 (dolist (key '(:base-weight :spread-weight :temporal-weight
                                :importance-weight :cue-type-weight :context-weight
                                :inhibition-weight :distinct-weight)
                               p)
                   (setf (getf p key) 0.0))
                 (setf (getf p :lexical-weight) 1.0)
                 p))
             (rows (enchiridion.memory:retrieve-rows-for-turn store "zebra stripes")))
        (ok (search "stripes" (getf (getf (first rows) :item) :body)))))))

(deftest the-asking-session-is-the-context-term-a-turn-was-written-for ()
  ;; Every live row used to score zero on the context term: the store wrote
  ;; "alpha,alpha,cli" while retrieval compares ",alpha,cli". Two identical
  ;; bodies in two sessions are the smallest case the term can decide.
  (with-store (store directory)
    (enchiridion.memory.store:record-turn store :session "alpha" :role "user"
                                          :body "the deploy key lives in vault ops"
                                          :ts 3900000000)
    (enchiridion.memory.store:record-turn store :session "beta" :role "user"
                                          :body "the deploy key lives in vault ops"
                                          :ts 3900000060)
    (let ((rows (enchiridion.memory:retrieve-rows-for-turn store "deploy key"
                                                          :session "alpha")))
      (testing "both rows match, and the one from this session comes first"
        (ok (= 2 (length rows)))
        (ok (string= "alpha" (getf (getf (first rows) :item) :session))))
      (testing "the context term is what separates identical text"
        (let ((first-terms (getf (first rows) :terms))
              (second-terms (getf (second rows) :terms)))
          (ok (> (enchiridion.memory::terms-context first-terms)
                 (enchiridion.memory::terms-context second-terms)))
          (ok (= (enchiridion.memory::terms-lexical first-terms)
                 (enchiridion.memory::terms-lexical second-terms)))))
      (testing "a legacy key is read as the current form"
        (ok (= 1.0 (enchiridion.memory:context-match
                    (enchiridion.memory::split-context-key "alpha,alpha,cli")
                    '("" "alpha" "cli"))))))))

(deftest a-cue-excerpt-shows-the-matching-middle-of-a-long-record ()
  (let* ((filler (format nil "~{~A~^ ~}" (make-list 120 :initial-element "weather")))
         (body (format nil "~A I graduated with a degree in Business Administration. ~A"
                       filler filler))
         (rows (list (list :item (list :kind "episode" :id 1 :body body)))))
    (testing "the head excerpt misses a fact in the middle"
      (let ((enchiridion.memory:*memory-parameters*
              (list* :pack-excerpt :head enchiridion.memory:*memory-parameters*)))
        (ok (null (search "Business" (enchiridion.memory:render-pack
                                      rows :cue "what degree did I graduate with"))))))
    (testing "the cue excerpt shows it, marked as cut on both sides"
      (let* ((enchiridion.memory:*memory-parameters*
               (list* :pack-excerpt :cue enchiridion.memory:*memory-parameters*))
             (pack (enchiridion.memory:render-pack
                    rows :cue "what degree did I graduate with")))
        (ok (search "Business Administration" pack))
        (ok (search "…" pack))
        (ok (<= (length pack) (+ 400 120)))))
    (testing "the second value is the rows the budget let in"
      (multiple-value-bind (pack included)
          (enchiridion.memory:render-pack (append rows rows) :budget 500)
        (ok pack)
        (ok (= 1 (length included)))))))

(defmacro with-parameters ((&rest overrides) &body body)
  `(let ((enchiridion.memory:*memory-parameters*
           (list* ,@overrides enchiridion.memory:*memory-parameters*)))
     ,@body))

(deftest maintenance-writes-links-only-when-a-term-reads-them ()
  (with-store (store directory)
    (enchiridion.memory.store:record-turn store :session "s" :body "red kite over the hill")
    (enchiridion.memory.store:record-turn store :session "s" :body "a red kite again")
    (testing "with the graph terms at 0, episodes are derived and no link is written"
      (with-parameters (:spread-weight 0.0 :distinct-weight 0.0)
        (ok (= 2 (getf (enchiridion.memory:maintenance store) :derived)))
        (ok (= 0 (count-rows store "SELECT COUNT(*) AS n FROM links")))))
    (testing "turning spread on and rebuilding derives the links"
      (with-parameters (:spread-weight 0.5)
        (ok (= 2 (enchiridion.memory:rebuild-derived store)))
        (ok (= 2 (getf (enchiridion.memory:maintenance store) :derived)))
        (ok (plusp (count-rows store "SELECT COUNT(*) AS n FROM links")))))))

(deftest a-pack-can-carry-dates-roles-and-neighbouring-turns ()
  (with-store (store directory)
    (enchiridion.memory.store:record-turn store :session "s" :role "user"
                                          :body "where should I park" :ts 3900000000)
    (enchiridion.memory.store:record-turn store :session "s" :role "assistant"
                                          :body "the blue garage on fifth" :ts 3900000060)
    (enchiridion.memory.store:record-turn store :session "t" :role "user"
                                          :body "unrelated text" :ts 3900000120)
    (with-parameters (:pack-neighbours 1 :pack-header t)
      (let* ((rows (enchiridion.memory:retrieve-rows-for-turn store "blue garage"))
             (expanded (enchiridion.memory:pack-rows store rows))
             (pack (enchiridion.memory:render-pack expanded :cue "blue garage")))
        (testing "the hit comes first and its session neighbour follows it"
          (ok (= 1 (length rows)))
          (ok (= 2 (length expanded)))
          (ok (search "garage" (getf (getf (first expanded) :item) :body)))
          (ok (search "park" (getf (getf (second expanded) :item) :body))))
        (testing "a turn from another session is not a neighbour"
          (ok (null (search "unrelated" pack))))
        (testing "each record shows its UTC date and role after the ref tag"
          (ok (search "] (2023-08-02, assistant) the blue garage" pack))
          (ok (search "] (2023-08-02, user) where should I park" pack)))))
    (testing "with both off, the pack is what it was"
      (with-parameters (:pack-neighbours 0 :pack-header nil)
        (let ((rows (enchiridion.memory:retrieve-rows-for-turn store "blue garage")))
          (ok (equal rows (enchiridion.memory:pack-rows store rows)))
          (ok (search "[ref episode-2] the blue garage"
                      (enchiridion.memory:render-pack rows :cue "blue garage"))))))))

(deftest every-record-in-a-pack-starts-its-own-line ()
  ;; The header used to run straight into the first record, and a claim into
  ;; its episode's line, because ~& does nothing at the start of a built string.
  (with-store (store directory)
    (enchiridion.memory.store:record-turn store :session "s" :role "user"
                                          :body "where is the deploy key kept"
                                          :ts 3900000000)
    (enchiridion.memory.store:record-turn store :session "s" :role "assistant"
                                          :body "the deploy key is in vault ops"
                                          :ts 3900000060)
    (multiple-value-bind (pack included)
        (enchiridion.memory:render-pack
         (enchiridion.memory:retrieve-rows-for-turn store "deploy key")
         :cue "deploy key")
      (let ((lines (uiop:split-string pack :separator '(#\Newline))))
        (testing "the header keeps a line of its own"
          (ok (eql 0 (search "Retrieved records" (first lines)))))
        (testing "and every record after it starts a line with its ref"
          (ok (= 2 (length (rest lines))))
          (ok (every (lambda (line) (eql 0 (search "[ref " line)))
                     (rest lines)))))
      (ok (= 2 (length included))))
    (testing "a budget no record fits in shows nothing, not a bare header"
      (multiple-value-bind (pack id)
          (let ((enchiridion.memory:*memory-pack-chars* 10))
            (enchiridion.memory:retrieve-for-turn store "deploy key" :session "s"))
        (ok (null pack))
        (ok (null id)))
      (ok (zerop (count-rows store "SELECT COUNT(*) AS n FROM retrievals"))))))

(deftest retrieval-logs-the-generation-used-before-reranking
  (with-store (store directory)
    (enchiridion.memory.store:exec
     store "INSERT OR REPLACE INTO memory_state (id, live_generation_id) VALUES (1, 7)")
    (enchiridion.memory.store:record-turn store :session "s" :body "release checklist")
    (let ((enchiridion.memory::*memory-reranker*
            (lambda (cue bodies)
              (declare (ignore cue bodies))
              (enchiridion.memory.store:exec
               store "UPDATE memory_state SET live_generation_id = 8 WHERE id = 1")
              nil)))
      (multiple-value-bind (pack id)
          (enchiridion.memory:retrieve-for-turn store "release checklist" :session "s")
        (ok (and pack id))
        (ok (= 8 (enchiridion.memory::live-generation-id store)))
        (ok (= 7 (count-rows store "SELECT generation_id AS n FROM retrievals WHERE id = ?"
                            (list id))))))))

(deftest opted-in-retrieval-reports-ranking-without-copying-episode-bodies
  (with-store (store directory)
    (enchiridion.memory.store:record-turn store :session "s" :body "release checklist alpha")
    (enchiridion.memory.store:record-turn store :session "s" :body "release checklist beta")
    (let ((enchiridion.memory::*retrieval-capture-p* t)
          (enchiridion.memory::*memory-reranker* (lambda (cue bodies)
                                                  (declare (ignore cue bodies))
                                                  '(1 0))))
      (multiple-value-bind (pack id ranking)
          (enchiridion.memory:retrieve-for-turn store "release checklist" :session "s")
        (ok (and pack id))
        (ok (= 2 (gethash "ranked-count" ranking)))
        (let ((ranked (gethash "ranked" ranking))
              (reranked (gethash "reranked" ranking)))
          (ok (equal (gethash "ref" (aref ranked 1)) (aref reranked 0)))
          (ok (numberp (gethash "score" (aref ranked 0))))
          (ng (search "checklist" (enchiridion.llm:stringify ranking))))))))

(deftest a-vector-survives-the-blob-round-trip ()
  (let* ((v (enchiridion.memory::normalise-vector #(3.0 4.0 0.0 -1.5)))
         (back (enchiridion.memory:decode-vector (enchiridion.memory:encode-vector v))))
    (ok (= 16 (length (enchiridion.memory:encode-vector v))))
    (ok (every #'= v back))
    (ok (< (abs (- 1.0 (enchiridion.memory::dot back back))) 1e-5))))

(deftest the-embeddings-wire-returns-vectors-in-input-order ()
  (let* ((sent nil)
         (enchiridion.llm::*http-post-function*
           (lambda (request)
             (setf sent request)
             ;; Out of order on purpose: the index decides the position.
             "{\"data\":[{\"index\":1,\"embedding\":[0.0,1.0]},
                         {\"index\":0,\"embedding\":[1.0,0.0]}]}"))
         (vectors (enchiridion.llm:embed
                   (enchiridion.llm:openai-backend :api-key "test-key")
                   '("first" "second") :model "emb-model" :dimensions 2)))
    (ok (= 2 (length vectors)))
    (ok (= 1.0 (aref (first vectors) 0)))
    (ok (= 1.0 (aref (second vectors) 1)))
    (ok (search "embeddings" (enchiridion.llm::http-request-url sent)))
    (ok (search "\"dimensions\":2" (enchiridion.llm::http-request-body sent)))))

(defun fake-embedder (texts)
  "Map a text to a two-dimensional vector by meaning, for the test only: the
car words and the vehicle words land together, everything else apart."
  (mapcar (lambda (text)
            (if (or (search "car" text) (search "vehicle" text) (search "sedan" text))
                (vector 1.0 0.0)
                (vector 0.0 1.0)))
          texts))

(deftest dense-candidates-reach-a-paraphrase-bm25-cannot ()
  (with-store (store directory)
    (enchiridion.memory.store:record-turn store :session "s" :body "I bought a used sedan last week")
    (enchiridion.memory.store:record-turn store :session "s" :body "the weather was cold and grey")
    (testing "BM25 alone finds nothing for a cue with no shared word"
      (ok (null (enchiridion.memory:retrieve-rows-for-turn store "which vehicle is mine"))))
    (let ((enchiridion.memory:*memory-embedder* #'fake-embedder)
          (enchiridion.memory:*memory-embed-model* "fake"))
      (testing "the embedder writes one vector per episode"
        (ok (= 2 (enchiridion.memory:embed-pending store)))
        (ok (= 0 (enchiridion.memory:embed-pending store))))
      (testing "with dense candidates the paraphrase ranks first"
        (let ((rows (enchiridion.memory:retrieve-rows-for-turn store "which vehicle is mine")))
          (ok (search "sedan" (getf (getf (first rows) :item) :body)))))
      (testing "a failing cue embedding falls back to BM25"
        (let ((enchiridion.memory:*memory-embedder*
                (lambda (texts) (declare (ignore texts)) (error "no network")))
              (*error-output* (make-broadcast-stream)))
          (ok (search "weather"
                      (getf (getf (first (enchiridion.memory:retrieve-rows-for-turn
                                          store "cold weather"))
                                  :item)
                            :body))))))
    (testing "deleting the session removes its vectors"
      (enchiridion.memory.store:delete-session store "s")
      (ok (= 0 (count-rows store "SELECT COUNT(*) AS n FROM episode_vectors"))))))

(deftest a-reranker-only-reorders-and-a-failure-changes-nothing ()
  (let ((rows (loop for i from 1 to 5
                    collect (list :item (list :kind "episode" :id i
                                              :body (format nil "record ~D" i))))))
    (flet ((ids (rows) (mapcar (lambda (r) (getf (getf r :item) :id)) rows)))
      (testing "the named rows come first, in the reranker's order, nothing is lost"
        (ok (equal '(4 2 1 3 5)
                   (ids (enchiridion.memory:rerank-rows
                         rows "q" :pool 5
                         :reranker (lambda (cue bodies)
                                     (declare (ignore cue bodies))
                                     (enchiridion.memory:parse-rerank-reply "4, 2, 2, 9" 5)))))))
      (testing "rows past the pool keep their place"
        (ok (equal '(2 1 3 4 5)
                   (ids (enchiridion.memory:rerank-rows
                         rows "q" :pool 3
                         :reranker (lambda (cue bodies)
                                     (declare (ignore cue bodies))
                                     '(1)))))))
      (testing "an error or an empty reply keeps the score order"
        (let ((*error-output* (make-broadcast-stream)))
          (ok (equal '(1 2 3 4 5)
                     (ids (enchiridion.memory:rerank-rows
                           rows "q" :pool 5
                           :reranker (lambda (cue bodies)
                                       (declare (ignore cue bodies))
                                       (error "timeout")))))))
        (ok (equal '(1 2 3 4 5)
                   (ids (enchiridion.memory:rerank-rows
                         rows "q" :pool 5
                         :reranker (lambda (cue bodies)
                                     (declare (ignore cue bodies))
                                     (enchiridion.memory:parse-rerank-reply "none" 5))))))))))

(deftest capture-settings-follow-the-config-section ()
  (unwind-protect
       (progn
         (enchiridion.memory:configure-memory
          '(:memory (:capture t) (:capture-entries 7)))
         (testing "keys the shipped defaults do not name are still read"
           (ok enchiridion.memory:*retrieval-capture-p*)
           (ok (= 7 enchiridion.memory:*retrieval-capture-entries*)))
         (testing "an absent retention key keeps its fallback"
           (enchiridion.memory:configure-memory '(:memory (:capture nil)))
           (ng enchiridion.memory:*retrieval-capture-p*)
           (ok (= 200 enchiridion.memory:*retrieval-capture-entries*)))
         (testing "a non-positive retention count is rejected"
           (ok (handler-case
                   (progn
                     (enchiridion.memory:configure-memory
                      '(:memory (:capture-entries 0)))
                     nil)
                 (enchiridion.errors:configuration-error () t)))))
    (enchiridion.memory:configure-memory (enchiridion:default-config))))

(defun capture-scratch-directory ()
  "Return a fresh, existing directory for a capture test."
  (let ((directory
          (uiop:ensure-directory-pathname
           (merge-pathnames
            (format nil "enchiridion-capture-test-~D/"
                    (random most-positive-fixnum))
            (uiop:ensure-directory-pathname *default-pathname-defaults*)))))
    (ensure-directories-exist directory)
    directory))

(deftest capture-is-off-by-default-and-stays-out-of-the-agent-directory ()
  (let ((directory (capture-scratch-directory)))
    (unwind-protect
         (let ((path (enchiridion.memory:retrieval-capture-path directory))
               (enchiridion.memory:*retrieval-capture-p* nil)
               (enchiridion.memory::*retrieval-capture-file* nil))
           (testing "the default path is the agent's private directory"
             (ok (uiop:pathname-equal
                  path
                  (merge-pathnames "private/retrieval-capture.jsonl"
                                   directory))))
           (testing "nothing is queued or created while the switch is off"
             (ng (enchiridion.memory:capture-retrieval-block
                  "Retrieved records" :retrieval-id 1 :directory directory))
             (ng (probe-file path))))
      (uiop:delete-directory-tree directory
                                  :validate t :if-does-not-exist :ignore))))

(deftest capture-keeps-the-newest-blocks-in-a-private-file ()
  (let ((directory (capture-scratch-directory)))
    (unwind-protect
         (let* ((path (enchiridion.memory:retrieval-capture-path directory))
                (enchiridion.memory:*retrieval-capture-p* t)
                (enchiridion.memory::*retrieval-capture-file* path)
                (enchiridion.memory:*retrieval-capture-entries* 2))
           (dotimes (index 3)
             (ok (enchiridion.memory:capture-retrieval-block
                  (format nil "block ~D" index)
                  :retrieval-id (1+ index) :session "s" :channel :cli
                  :db "test.db" :now 1000)))
           (ok (enchiridion.memory:flush-retrieval-captures))
           (let ((lines (uiop:read-file-lines path :external-format :utf-8)))
             (testing "retention keeps the newest blocks, not the first"
               (ok (= 2 (length lines)))
               (ok (search "block 1" (first lines)))
               (ok (search "block 2" (second lines))))
             (testing "the file and its directory are private"
               (ok (= #o600 (enchiridion.compat:file-mode path)))
               (ok (= #o700 (enchiridion.compat:file-mode
                             (make-pathname :name nil :type nil
                                            :defaults path)))))
             (testing "one record names its retrieval and exact text"
               (let ((record (enchiridion.memory:read-retrieval-capture
                              path 3 "test.db" 1000)))
                 (ok record)
                 (ok (= 3 (gethash "id" record)))
                 (ok (string= "test.db" (gethash "db" record)))
                 (ok (= 1000 (gethash "ts" record)))
                 (ok (string= "block 2" (gethash "text" record)))
                 (ok (string= "s" (gethash "session" record)))
                 (ok (string= "cli" (gethash "channel" record)))))
             (testing "a different database or timestamp does not match"
               (ng (enchiridion.memory:read-retrieval-capture
                    path 3 "other.db" 1000))
               (ng (enchiridion.memory:read-retrieval-capture
                    path 3 "test.db" 999)))))
      (uiop:delete-directory-tree directory
                                  :validate t :if-does-not-exist :ignore))))

(deftest capture-redacts-secrets-and-skips-empty-blocks ()
  (let ((directory (capture-scratch-directory)))
    (unwind-protect
         (let* ((path (enchiridion.memory:retrieval-capture-path directory))
                (enchiridion.memory:*retrieval-capture-p* t)
                (enchiridion.memory::*retrieval-capture-file* path))
           (ok (enchiridion.memory:capture-retrieval-block
                "Retrieved records: key sk-abcdefghijklmn" :retrieval-id 1))
           (ng (enchiridion.memory:capture-retrieval-block "" :retrieval-id 2))
           (ok (enchiridion.memory:flush-retrieval-captures))
           (let ((lines (uiop:read-file-lines path :external-format :utf-8)))
             (testing "only the non-empty block was kept, with the secret redacted"
               (ok (= 1 (length lines)))
               (ok (search "[redacted]" (first lines)))
               (ng (search "sk-abcdefghijklmn" (first lines))))))
      (uiop:delete-directory-tree directory
                                  :validate t :if-does-not-exist :ignore))))

(deftest capture-refuses-a-symlink-and-leaves-its-target-alone ()
  (let ((directory (capture-scratch-directory)))
    (unwind-protect
         (let* ((private (merge-pathnames "private/" directory))
                (target (merge-pathnames "target.jsonl" directory))
                (path (merge-pathnames "retrieval-capture.jsonl" private))
                (enchiridion.memory:*retrieval-capture-p* t)
                (enchiridion.memory::*retrieval-capture-file* path))
           (enchiridion.compat:make-directory private :mode #o700)
           (with-open-file (stream target :direction :output
                                        :if-exists :supersede
                                        :if-does-not-exist :create)
             (write-line "original" stream))
           (sb-posix:symlink (namestring target) (namestring path))
           (ok (enchiridion.memory:capture-retrieval-block
                "Retrieved records" :retrieval-id 1))
           (ok (enchiridion.memory:flush-retrieval-captures))
           (testing "the link is not followed and the target is unchanged"
             (ok (string= "original"
                          (string-trim '(#\Newline #\Return)
                                       (uiop:read-file-string target))))
             (ok (enchiridion.compat:symlink-target path))))
      (uiop:delete-directory-tree directory
                                  :validate t :if-does-not-exist :ignore))))

(deftest capture-refuses-a-non-private-directory-or-file ()
  (let ((directory (capture-scratch-directory)))
    (unwind-protect
         (let* ((private (merge-pathnames "private/" directory))
                (path (merge-pathnames "retrieval-capture.jsonl" private))
                (enchiridion.memory:*retrieval-capture-p* t)
                (enchiridion.memory::*retrieval-capture-file* path))
           (enchiridion.compat:make-directory private :mode #o700)
           (enchiridion.compat:set-file-mode private #o755)
           (ok (enchiridion.memory:capture-retrieval-block
                "Retrieved records" :retrieval-id 1))
           (ok (enchiridion.memory:flush-retrieval-captures))
           (testing "an existing directory is refused, not repaired"
             (ok (= #o755 (enchiridion.compat:file-mode private)))
             (ng (probe-file path)))
           (enchiridion.compat:set-file-mode private #o700)
           (with-open-file (stream path :direction :output
                                        :if-exists :supersede
                                        :if-does-not-exist :create)
             (write-line "old" stream))
           (enchiridion.compat:set-file-mode path #o644)
           (ok (enchiridion.memory:capture-retrieval-block
                "Retrieved records" :retrieval-id 2))
           (ok (enchiridion.memory:flush-retrieval-captures))
           (testing "an existing file is refused, not repaired"
             (ok (= #o644 (enchiridion.compat:file-mode path)))
             (ok (string= "old"
                          (string-trim '(#\Newline #\Return)
                                       (uiop:read-file-string path))))))
      (uiop:delete-directory-tree directory
                                  :validate t :if-does-not-exist :ignore))))

(deftest capture-bounds-the-file-by-bytes-even-when-entries-allow-more ()
  (let ((directory (capture-scratch-directory)))
    (unwind-protect
         (let* ((path (enchiridion.memory:retrieval-capture-path directory))
                (enchiridion.memory:*retrieval-capture-p* t)
                (enchiridion.memory::*retrieval-capture-file* path)
                (enchiridion.memory:*retrieval-capture-entries* 100)
                (enchiridion.memory::+retrieval-capture-file-max-bytes+ 400))
           (dotimes (index 8)
             (ok (enchiridion.memory:capture-retrieval-block
                  (format nil "block ~D ~A" index
                          (make-string 60 :initial-element #\x))
                  :retrieval-id (1+ index))))
           (ok (enchiridion.memory:flush-retrieval-captures))
           (let ((lines (uiop:read-file-lines path :external-format :utf-8))
                 (size (with-open-file (stream path
                                               :element-type '(unsigned-byte 8))
                         (file-length stream))))
             (testing "the newest blocks fit inside the byte bound"
               (ok (plusp (length lines)))
               (ok (< (length lines) 8))
               (ok (<= size 400))
               (ok (search "block 7" (car (last lines)))))))
      (uiop:delete-directory-tree directory
                                  :validate t :if-does-not-exist :ignore))))

(deftest capture-refuses-the-root-uid ()
  (testing "root and an unreadable uid both refuse"
    (ng (enchiridion.memory::capture-allowed-p 0))
    (ng (enchiridion.memory::capture-allowed-p nil)))
  (testing "a normal user may capture"
    (ok (enchiridion.memory::capture-allowed-p 501))))

(deftest capture-skips-an-oversized-block ()
  (let ((directory (capture-scratch-directory)))
    (unwind-protect
         (let* ((path (enchiridion.memory:retrieval-capture-path directory))
                (enchiridion.memory:*retrieval-capture-p* t)
                (enchiridion.memory::*retrieval-capture-file* path)
                (enchiridion.memory::+retrieval-capture-line-max-bytes+ 100))
           (ng (enchiridion.memory:capture-retrieval-block
                (make-string 200 :initial-element #\x) :retrieval-id 1))
           (ng (probe-file path)))
      (uiop:delete-directory-tree directory
                                  :validate t :if-does-not-exist :ignore))))
