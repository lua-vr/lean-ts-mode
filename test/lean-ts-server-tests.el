;;; lean-ts-server-tests.el --- Tests for lean-ts-server  -*- lexical-binding: t; -*-

;;; Commentary:

;; Integration tests: they run a real Lean server, so they need `lean'
;; and `lake' on the PATH and are skipped otherwise.  The server plugin
;; is built (or reused) in `lean-ts-server-plugin-directory', as in
;; normal use; the first run for a Lean version therefore takes as long
;; as the plugin build.
;;
;; Run with "make test", or:
;;
;;   emacs -Q --batch -L . -l test/lean-ts-server-tests.el \
;;         -f ert-run-tests-batch-and-exit

;;; Code:

(require 'ert)
(require 'lean-ts-server)

(defvar lean-ts-server-tests-timeout 600
  "Seconds to wait for the server to connect and to answer a request.
Generous, since connecting may include building the plugin.")

;; Eglot never manages buffers in `fundamental-mode' (see
;; `eglot-current-server'), and `lean-ts-mode' needs the tree-sitter
;; grammar and the infoview's dependencies, which these tests do not
;; exercise.  A bare major mode suffices.
(define-derived-mode lean-ts-server-tests-mode prog-mode "Lean-test"
  "Major mode for the Lean buffers of the lean-ts-server tests.")

(defconst lean-ts-server-tests--source
  "macro \"mkdef \" x:ident : command => `(def $x := 1)
mkdef qux
def foo := 1
"
  "Lean source on which the plugin's document symbols differ from Lean's.
The built-in handler reads the syntax of each command and so does
not see `qux', which only the expansion of `mkdef' declares; the
plugin reads the info trees, which contain that declaration.")

(defun lean-ts-server-tests--symbol-names (symbols)
  "Return the names of the DocumentSymbol vector SYMBOLS and their children."
  (seq-mapcat (lambda (sym)
                (cons (plist-get sym :name)
                      (lean-ts-server-tests--symbol-names
                       (plist-get sym :children))))
              symbols))

(defmacro lean-ts-server-tests--with-stderr (dir &rest body)
  "Run BODY; if it signals an error, fail with the stderr of DIR's server.
The server reports why it died (e.g. \"error loading plugin, ...\")
only there.  Its buffer is named after the project, i.e. DIR."
  (declare (indent 1) (debug t))
  `(condition-case err
       (progn ,@body)
     (error
      (let ((name (regexp-quote
                   (file-name-nondirectory (directory-file-name ,dir)))))
        (ert-fail
         (list err
               (mapconcat (lambda (b) (with-current-buffer b (buffer-string)))
                          (seq-filter
                           (lambda (b)
                             (string-match-p (concat "EGLOT (" name "/.*stderr")
                                             (buffer-name b)))
                           (buffer-list))
                          "\n")))))))

(ert-deftest lean-ts-server-tests-plugin-starts ()
  "The server starts with the plugin loaded, and the plugin answers requests."
  (skip-unless (and (executable-find "lean") (executable-find "lake")))
  (let* ((dir (file-name-as-directory
               (make-temp-file "lean-ts-server-test" t)))
         (default-directory dir)
         (project (cons 'transient dir))
         (eglot-sync-connect t)
         (eglot-connect-timeout lean-ts-server-tests-timeout)
         (buffer nil)
         (server nil))
    (unwind-protect
        (progn
          (with-temp-file "lakefile.toml" (insert "name = \"test\"\n"))
          (with-temp-file "Test.lean" (insert lean-ts-server-tests--source))
          (setq buffer (find-file-noselect (expand-file-name "Test.lean" dir)))
          (with-current-buffer buffer
            (lean-ts-server-tests-mode)
            ;; A temporary directory is no project of its own; Eglot
            ;; looks the project up again when it manages the buffer.
            (setq-local project-find-functions (list (lambda (_) project)))
            ;; The contact as Eglot computes it, building the plugin
            ;; if needed.
            (let ((contact (funcall (alist-get 'lean-ts-mode
                                               eglot-server-programs)
                                    nil project)))
              (should (eq (car contact) 'lean-ts-eglot-server))
              (let ((plugin (cadr (member "--plugin" contact))))
                (should plugin)
                (should (file-exists-p plugin)))
              (setq server (lean-ts-server-tests--with-stderr dir
                             (eglot (list major-mode) project
                                    (car contact) (cdr contact) '("lean")))))
            (should (jsonrpc-running-p server))
            (should eglot--managed-mode)
            ;; A server that fails to load the plugin exits at once
            ;; ("error loading plugin, ..."), so a request fails with
            ;; "Server died" rather than silently falling back.
            (let ((names (lean-ts-server-tests--symbol-names
                          (lean-ts-server-tests--with-stderr dir
                            (jsonrpc-request
                             server :textDocument/documentSymbol
                             (list :textDocument
                                   (eglot--TextDocumentIdentifier))
                             :timeout lean-ts-server-tests-timeout)))))
              (should (member "foo" names))
              (should (member "qux" names))
              ;; The declarations that `macro' generates are internal.
              (should (equal (sort names #'string<) '("foo" "qux"))))
            (should (jsonrpc-running-p server))))
      (when (and server (jsonrpc-running-p server))
        (ignore-errors (eglot-shutdown server)))
      (when (buffer-live-p buffer)
        (with-current-buffer buffer (set-buffer-modified-p nil))
        (kill-buffer buffer))
      (delete-directory dir t))))

(provide 'lean-ts-server-tests)
;;; lean-ts-server-tests.el ends here
