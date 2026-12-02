(require :asdf)
(asdf:load-system "enchiridion")

(in-package #:enchiridion.memory)

(defun read-shadow-probes (path)
  "Read session, channel, cue, and expected evidence from a TSV file."
  (with-open-file (stream path)
    (loop for line = (read-line stream nil)
          for number from 1
          while line
          unless (or (zerop (length line)) (char= (char line 0) #\#))
            collect (let ((fields (uiop:split-string line :separator '(#\Tab))))
                      (unless (and (= (length fields) 4)
                                   (every (lambda (field) (plusp (length (string-trim " " field))))
                                          fields))
                        (error "Expected four nonempty TSV fields on line ~D." number))
                      (destructuring-bind (session channel cue evidence) fields
                        (list :session session :channel channel :cue cue
                              :evidence evidence))))))

(defun shadow-score (store task generation now budget)
  (let* ((cue (task-cue-text (getf task :cue)))
         (rows (retrieve-rows-for-turn store cue :session (getf task :session)
                                       :channel (getf task :channel)
                                       :generation generation :now now)))
    (if (getf task :evidence)
        (let ((pack (render-pack (select-pack-rows store cue rows)
                                 :cue cue :budget budget)))
          (if (and pack (search (getf task :evidence) pack :test #'char-equal))
              1 0))
        (answer-scorer store task nil rows))))

(defun shadow-summary (scores label arm baseline)
  (let ((wins 0) (losses 0) (total 0.0))
    (dolist (row scores)
      (let ((delta (- (nth arm row) (nth baseline row))))
        (incf total delta)
        (cond ((plusp delta) (incf wins))
              ((minusp delta) (incf losses)))))
    (format t "~A: delta ~,4F, wins ~D, losses ~D, ties ~D~%" label
            (/ total (length scores)) wins losses (- (length scores) wins losses))))

(defun report-shadow-scores (store tasks arms now budget probes-path)
  (unless tasks (error "No tasks to score."))
  (let ((scores (loop for task in tasks
                      collect (loop for arm in arms
                                    collect (shadow-score store task arm now budget)))))
    (format t "~D tasks; ~D chars; live ~D; candidate ~D; metric: ~A~%"
            (length scores) budget (second arms) (third arms)
            (if probes-path "literal evidence hit rate" "historical source-rank proxy"))
    (format t "Raw ~,4F; live ~,4F; candidate ~,4F~%"
            (/ (reduce #'+ scores :key #'first) (length scores))
            (/ (reduce #'+ scores :key #'second) (length scores))
            (/ (reduce #'+ scores :key #'third) (length scores)))
    (shadow-summary scores "Candidate vs live" 2 1)
    (shadow-summary scores "Candidate vs raw" 2 0)
    (shadow-summary scores "Live vs raw" 1 0)))

(defun run-shadow-utility (args)
  (unless (<= 2 (length args) 4)
    (error "Usage: shadow-utility.lisp <backup-db> <candidate-id> [budget] [probes.tsv]"))
  (destructuring-bind (path id &optional budget-arg probes-path) args
    (let* ((candidate (parse-integer id))
           (budget (if budget-arg (parse-integer budget-arg) *memory-pack-chars*))
           (probes (and probes-path (read-shadow-probes probes-path)))
           (*memory-embedder* nil)
           (*memory-reranker* nil)
           (*gate-pack-chars* budget)
           (now (get-universal-time))
           (store (enchiridion.memory.store:open-store :path (truename path))))
      (unwind-protect
           (let* ((live (live-generation-id store))
                  (arms (list nil live candidate))
                  (tasks (if probes-path probes (utility-tasks store))))
             (unless (and (plusp budget) (plusp candidate) (generation-row store candidate))
               (error "Expected a positive budget and an existing candidate generation."))
             (when (= live candidate)
               (error "Candidate must differ from live generation ~D." live))
             (report-shadow-scores store tasks arms now budget probes-path))
        (enchiridion.memory.store:close-store store)))))


(run-shadow-utility (uiop:command-line-arguments))
