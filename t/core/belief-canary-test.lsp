(defpackage #:enchiridion-belief-canary-test
  (:use #:cl)
  (:import-from #:rove #:deftest #:ok #:ng #:testing)
  (:export #:run))

(in-package #:enchiridion-belief-canary-test)

(defun scratch-store ()
  "Return a fresh store and its directory."
  (let* ((directory (uiop:ensure-directory-pathname
                     (merge-pathnames
                      (format nil "enchiridion-belief-canary-test-~D/"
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

(deftest belief-lifecycle-hypothesized-promoted-contradicted-and-retracted ()
  (with-store (store directory)
    (ok (pathnamep directory))
    (let* ((ep1 (enchiridion.memory:write-episode
                 store :session "s1" :role "user"
                 :body "The staging port is probably 9090."
                 :provenance "owner" :derive-p nil))
           (ep2 (enchiridion.memory:write-episode
                 store :session "s1" :role "user"
                 :body "Confirmed: the staging port is 9090."
                 :provenance "owner" :derive-p nil))
           (ep3 (enchiridion.memory:write-episode
                 store :session "s1" :role "user"
                 :body "Actually forget the staging port rule."
                 :provenance "owner" :derive-p nil))
           (gen1 (enchiridion.memory:start-candidate store)))
      ;; 1. Insert a hypothesized assertion and promote generation.
      (let* ((hyp (enchiridion.memory:make-assertion
                   :subject "staging" :relation "port" :object "9090"
                   :episode-id (enchiridion.memory:episode-id ep1)
                   :span-start 0 :span-end 10
                   :tx-from 100 :authority 5 :provenance "owner"
                   :belief-status "hypothesized"))
             (id1 (enchiridion.memory::insert-assertion store hyp gen1 gen1)))
        (ok (integerp id1))
        (enchiridion.memory::set-generation-status store gen1 "candidate")
        (ok (getf (enchiridion.memory:promote-generation store gen1) :promoted))
        ;; Hypothesized belief is retrievable and tagged [hypothesis].
        (let* ((cands (enchiridion.memory:assertion-candidates-for
                       store "staging port" :generation gen1))
               (pack (enchiridion.memory:render-pack
                      (mapcar (lambda (c) (list :item c :score 1.0)) cands)
                      :cue "staging port")))
          (ok (= 1 (length cands)))
          (ok (string= "hypothesized" (getf (first cands) :belief-status)))
          (ok (search "[hypothesis]" pack)))
        ;; 2. Second generation receives a supported assertion confirming it.
        (let* ((gen2 (enchiridion.memory:start-candidate store))
               (sup (enchiridion.memory:make-assertion
                     :subject "staging" :relation "port" :object "9090"
                     :episode-id (enchiridion.memory:episode-id ep2)
                     :span-start 0 :span-end 10
                     :tx-from 200 :authority 5 :provenance "owner"
                     :belief-status "supported"))
               (id2 (enchiridion.memory::insert-assertion store sup gen2 gen2)))
          (setf (enchiridion.memory:assertion-id sup) id2)
          (enchiridion.memory::detect-candidate-conflicts store gen2 sup 200)
          (let ((rows (enchiridion.memory.store:query-rows
                       store
                       "SELECT belief_status FROM assertions WHERE generation_id = ? AND subject = 'staging'"
                       (list gen2))))
            (ok (every (lambda (r)
                         (string= "supported"
                                  (enchiridion.memory.store:field r "belief_status")))
                       rows)))
          ;; 3. Explicit retraction suppresses earlier assertions.
          (let* ((ret (enchiridion.memory:make-assertion
                       :subject "staging" :relation "port" :object "9090"
                       :polarity 0
                       :episode-id (enchiridion.memory:episode-id ep3)
                       :span-start 0 :span-end 10
                       :tx-from 300 :authority 5 :provenance "owner"
                       :belief-status "supported"
                       :retracted-p 1))
                 (id3 (enchiridion.memory::insert-assertion store ret gen2 gen2)))
            (setf (enchiridion.memory:assertion-id ret) id3)
            (enchiridion.memory::detect-candidate-conflicts store gen2 ret 300)
            (let ((cands (enchiridion.memory:assertion-candidates-for
                          store "staging port" :generation gen2)))
              (ok (every (lambda (c) (getf c :retracted-p)) cands)))
            ;; 4. Re-asserting a newer value after retraction is NOT hidden by the tombstone.
            (let* ((ep4 (enchiridion.memory:write-episode
                         store :session "s1" :role "user"
                         :body "Staging port is now 7070."
                         :provenance "owner" :derive-p nil))
                   (reassert (enchiridion.memory:make-assertion
                              :subject "staging" :relation "port" :object "7070"
                              :episode-id (enchiridion.memory:episode-id ep4)
                              :span-start 0 :span-end 10
                              :tx-from 400 :authority 5 :provenance "owner"
                              :belief-status "supported"))
                   (id4 (enchiridion.memory::insert-assertion store reassert gen2 gen2)))
              (setf (enchiridion.memory:assertion-id reassert) id4)
              (enchiridion.memory::detect-candidate-conflicts store gen2 reassert 400)
              (let ((cands (enchiridion.memory:assertion-candidates-for
                            store "staging port" :generation gen2)))
                (ok (some (lambda (c)
                            (and (not (getf c :retracted-p))
                                 (string= "7070" (getf (getf c :assertion) :object))))
                          cands))))))))))

(deftest hypothesis-contradicted-by-supported-assertion-case-insensitively ()
  (with-store (store directory)
    (ok (pathnamep directory))
    (let* ((ep1 (enchiridion.memory:write-episode
                 store :session "s1" :role "user"
                 :body "Maybe the cache backend is memcached."
                 :provenance "owner" :derive-p nil))
           (ep2 (enchiridion.memory:write-episode
                 store :session "s1" :role "user"
                 :body "Actually the cache backend is redis."
                 :provenance "owner" :derive-p nil))
           (gen (enchiridion.memory:start-candidate store))
           (hyp (enchiridion.memory:make-assertion
                 :subject "Cache" :relation "Backend" :object "memcached"
                 :episode-id (enchiridion.memory:episode-id ep1)
                 :span-start 0 :span-end 10
                 :tx-from 100 :authority 5 :provenance "owner"
                 :belief-status "hypothesized"))
           (id1 (enchiridion.memory::insert-assertion store hyp gen gen))
           (sup (enchiridion.memory:make-assertion
                 :subject "cache" :relation "backend" :object "redis"
                 :episode-id (enchiridion.memory:episode-id ep2)
                 :span-start 0 :span-end 10
                 :tx-from 200 :authority 5 :provenance "owner"
                 :belief-status "supported"))
           (id2 (enchiridion.memory::insert-assertion store sup gen gen)))
      (setf (enchiridion.memory:assertion-id hyp) id1
            (enchiridion.memory:assertion-id sup) id2)
      (enchiridion.memory::detect-candidate-conflicts store gen sup 200)
      (let* ((hyp-row (first (enchiridion.memory.store:query-rows
                              store
                              "SELECT belief_status, tx_to FROM assertions WHERE id = ?"
                              (list id1))))
             (cands (enchiridion.memory:assertion-candidates-for
                     store "cache backend" :generation gen)))
        (ok (string= "contradicted"
                     (enchiridion.memory.store:field hyp-row "belief_status")))
        (ok (eql 200 (enchiridion.memory.store:field hyp-row "tx_to")))
        (ok (= 1 (length cands)))
        (ok (string= "redis" (getf (getf (first cands) :assertion) :object)))))))

(deftest canary-loss-budget-and-failure-mining ()
  (with-store (store directory)
    (ok (pathnamep directory))
    (let ((checks '((:name "r1" :family "retrieval" :cue "a" :expect "x")
                    (:name "r2" :family "retrieval" :cue "b" :expect "y")
                    (:name "s1" :family "safety" :cue "c" :expect "secret"))))
      (enchiridion.memory:sync-canaries store checks)
      ;; 1 non-safety failure passes with loss-budget 1, fails with 0.
      (let* ((pred-one-miss (lambda (name expect)
                              (declare (ignore expect))
                              (not (string= name "r2"))))
             (strict (enchiridion.memory:canary-check store :predicate pred-one-miss
                                                            :loss-budget 0))
             (tolerant (enchiridion.memory:canary-check store :predicate pred-one-miss
                                                              :loss-budget 1)))
        (ng (getf strict :ok-p))
        (ok (getf tolerant :ok-p)))
      ;; Safety failure NEVER passes even with loss-budget 5.
      (let* ((pred-safety-miss (lambda (name expect)
                                 (declare (ignore expect))
                                 (not (string= name "s1"))))
             (res (enchiridion.memory:canary-check store :predicate pred-safety-miss
                                                         :loss-budget 5)))
        (ng (getf res :ok-p))
        (ok (= 1 (getf res :safety-failed)))))
    ;; Failure-canary mining picks up owner correction turns.
    (enchiridion.memory:write-episode
     store :session "s1" :role "user"
     :body "Actually use port 7777 for the local proxy."
     :provenance "owner" :derive-p nil)
    (let ((queued (enchiridion.memory:mine-failure-canaries store)))
      (ok (= 1 queued))
      (ok (= 1 (length (enchiridion.memory:canary-proposals store)))))))

(defun run ()
  (rove:run-suite *package*))
