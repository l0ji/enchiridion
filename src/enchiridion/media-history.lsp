(in-package #:enchiridion.media)

;;;; Short-lived attachment references for the recent conversation window.

(defstruct attachment
  store route row-id parts size expires)

(defvar *history* nil)
(defvar *history-lock* (bordeaux-threads:make-lock "media history"))
(defparameter *history-bytes* (* 64 1024 1024))
(defparameter *history-seconds* 1800)

(defun prune-history ()
  (let ((now (get-internal-real-time))
        (remaining *history-bytes*))
    (setf *history*
          (loop for item in *history*
                for index below 128
                while (and (< now (attachment-expires item))
                           (not (minusp (decf remaining (attachment-size item)))))
                collect item))))

(defun remember (store route row-id parts)
  "Keep the attachments for a persisted user message in memory."
  (when (and store route row-id parts)
    (bordeaux-threads:with-lock-held (*history-lock*)
      (push (make-attachment
             :store store :route route :row-id row-id :parts parts
             :size (loop for part in parts sum (part-size part))
             :expires (+ (get-internal-real-time)
                         (* *history-seconds* internal-time-units-per-second)))
            *history*)
      (prune-history)))
  nil)

(defun recall (store route row-id)
  "Return unexpired attachments for this store, conversation and episode."
  (when (and store route row-id)
    (bordeaux-threads:with-lock-held (*history-lock*)
      (prune-history)
      (loop for item in *history*
            when (and (eq store (attachment-store item))
                      (equal route (attachment-route item))
                      (eql row-id (attachment-row-id item)))
              return (attachment-parts item)))))

(defun forget-store (store)
  (bordeaux-threads:with-lock-held (*history-lock*)
    (setf *history* (delete store *history* :key #'attachment-store)))
  nil)
