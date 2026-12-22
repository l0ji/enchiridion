;;;; jsonrpc.lsp --- Shared JSON-RPC 2.0 codec for MCP and ACP transports.

(in-package #:enchiridion.mcp)

(declaim (ftype (function (t string &optional t) string) make-jsonrpc-request))

(defun make-jsonrpc-request (id method &optional params)
  "Encode a JSON-RPC 2.0 request object as a single-line JSON string."
  (let ((obj (make-hash-table :test #'equal)))
    (setf (gethash "jsonrpc" obj) "2.0"
          (gethash "id" obj) id
          (gethash "method" obj) method)
    (when params
      (setf (gethash "params" obj) params))
    (com.inuoe.jzon:stringify obj)))

(declaim (ftype (function (string &optional t) string) make-jsonrpc-notification))

(defun make-jsonrpc-notification (method &optional params)
  "Encode a JSON-RPC 2.0 notification object as a single-line JSON string."
  (let ((obj (make-hash-table :test #'equal)))
    (setf (gethash "jsonrpc" obj) "2.0"
          (gethash "method" obj) method)
    (when params
      (setf (gethash "params" obj) params))
    (com.inuoe.jzon:stringify obj)))

(declaim (ftype (function (t t) string) make-jsonrpc-result))

(defun make-jsonrpc-result (id result)
  "Encode a JSON-RPC 2.0 success response object as JSON."
  (let ((obj (make-hash-table :test #'equal)))
    (setf (gethash "jsonrpc" obj) "2.0"
          (gethash "id" obj) (if (null id) 'null id)
          (gethash "result" obj) (if (null result) (make-hash-table :test #'equal) result))
    (com.inuoe.jzon:stringify obj)))

(declaim (ftype (function (t integer string &optional t) string) make-jsonrpc-error))

(defun make-jsonrpc-error (id code message &optional data)
  "Encode a JSON-RPC 2.0 error response object as JSON."
  (let ((obj (make-hash-table :test #'equal))
        (err (make-hash-table :test #'equal)))
    (setf (gethash "code" err) code
          (gethash "message" err) message)
    (when data
      (setf (gethash "data" err) data))
    (setf (gethash "jsonrpc" obj) "2.0"
          (gethash "id" obj) (if (null id) 'null id)
          (gethash "error" obj) err)
    (com.inuoe.jzon:stringify obj)))

(declaim (ftype (function (t) (or null hash-table)) parse-jsonrpc-message))

(defun parse-jsonrpc-message (text)
  "Parse one JSON-RPC 2.0 JSON object string into a hash-table, or NIL on invalid input."
  (when (and (stringp text) (plusp (length text)))
    (handler-case
        (let ((parsed (com.inuoe.jzon:parse text)))
          (when (hash-table-p parsed) parsed))
      (error () nil))))

(declaim (ftype (function (t) keyword) jsonrpc-message-kind))

(defun jsonrpc-message-kind (msg)
  "Classify parsed JSON-RPC MSG as :REQUEST, :NOTIFICATION, :RESPONSE, :ERROR, or :UNKNOWN."
  (if (not (hash-table-p msg))
      :unknown
      (multiple-value-bind (id has-id) (gethash "id" msg)
        (declare (ignore id))
        (let ((method (gethash "method" msg)))
          (multiple-value-bind (err has-err) (gethash "error" msg)
            (declare (ignore err))
            (multiple-value-bind (res has-res) (gethash "result" msg)
              (declare (ignore res))
              (cond
                ((and (stringp method) has-id) :request)
                ((stringp method) :notification)
                ((and has-id has-err) :error)
                ((and has-id has-res) :response)
                (t :unknown))))))))
