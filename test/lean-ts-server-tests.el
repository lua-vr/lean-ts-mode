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

(defvar lean-ts-server-tests-toolchain nil
  "If non-nil, the \"lean-toolchain\" written into each test project.
Without one the project uses elan's default toolchain, which must
then be installed.")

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

(defun lean-ts-server-tests--call-with-server (source fn &optional files)
  "Open SOURCE as a file of a fresh Lake project and call FN with its server.
FN runs in the file's buffer, managed by a server started as
`eglot-server-programs' says, with the plugin.  FILES is an alist
\(NAME . CONTENTS) of further files of the project."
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
          (when lean-ts-server-tests-toolchain
            (with-temp-file "lean-toolchain"
              (insert lean-ts-server-tests-toolchain "\n")))
          (pcase-dolist (`(,name . ,contents) files)
            (with-temp-file name (insert contents)))
          (with-temp-file "Test.lean" (insert source))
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
            (lean-ts-server-tests--with-stderr dir
              (funcall fn server))
            (should (jsonrpc-running-p server))))
      (when (and server (jsonrpc-running-p server))
        (ignore-errors (eglot-shutdown server)))
      (when (buffer-live-p buffer)
        (with-current-buffer buffer (set-buffer-modified-p nil))
        (kill-buffer buffer))
      (delete-directory dir t))))

(ert-deftest lean-ts-server-tests-plugin-starts ()
  "The server starts with the plugin loaded, and the plugin answers requests."
  (skip-unless (and (executable-find "lean") (executable-find "lake")))
  (lean-ts-server-tests--call-with-server
   lean-ts-server-tests--source
   (lambda (server)
     (let ((names (lean-ts-server-tests--symbol-names
                   (jsonrpc-request
                    server :textDocument/documentSymbol
                    (list :textDocument (eglot--TextDocumentIdentifier))
                    :timeout lean-ts-server-tests-timeout))))
       (should (member "foo" names))
       (should (member "qux" names))
       ;; The declarations that `macro' generates are internal.
       (should (equal (sort names #'string<) '("foo" "qux")))))))

(ert-deftest lean-ts-server-tests-symbols-before-proofs ()
  "Document symbols do not wait for the asynchronous elaboration of proofs."
  (skip-unless (and (executable-find "lean") (executable-find "lake")))
  (lean-ts-server-tests--call-with-server
   "theorem slow : True := by
  sleep 600000
  trivial
def after := 1
"
   (lambda (server)
     (should (equal (sort (lean-ts-server-tests--symbol-names
                           (jsonrpc-request
                            server :textDocument/documentSymbol
                            (list :textDocument (eglot--TextDocumentIdentifier))
                            :timeout 60))
                          #'string<)
                    '("after" "slow"))))))

(ert-deftest lean-ts-server-tests-try-tactics ()
  "`$/lean-ts/tryTactics' runs each tactic on the goal at the position."
  (skip-unless (and (executable-find "lean") (executable-find "lake")))
  (lean-ts-server-tests--call-with-server
   "example (p q : Prop) (hp : p) (hq : q) : p ∧ q := by
  constructor
  exact hp
  exact hq
"
   (lambda (server)
     (let* ((result (jsonrpc-request
                     server :$/lean-ts/tryTactics
                     (list :textDocument (eglot--TextDocumentIdentifier)
                           :position '(:line 1 :character 2)
                           :tactics ["constructor"
                                     "exact ⟨hp, hq⟩"
                                     "exact hq"
                                     "constructor\n· exact hp\n· exact hp"
                                     "exact ("])
                     :timeout lean-ts-server-tests-timeout))
            (attempts (plist-get result :attempts))
            (before ["p q : Prop\nhp : p\nhq : q\n⊢ p ∧ q"]))
       (should (= (length attempts) 5))
       (pcase-let ((`[,split ,closed ,wrong ,nested ,unparsable] attempts))
         (should (= (length (plist-get split :goals)) 2))
         (should (equal (plist-get split :messages) []))
         (should (equal (plist-get closed :goals) []))
         (should (equal (plist-get closed :messages) []))
         ;; A failing tactic reports its error, and the goals are those
         ;; before it, as the goal view shows them at its end.
         (should (equal (plist-get wrong :goals) before))
         (should (equal (plist-get (aref (plist-get wrong :messages) 0)
                                   :severity)
                        "error"))
         ;; The goal of the second `·', before its failing tactic.
         (should (= (length (plist-get nested :goals)) 1))
         (should (equal (plist-get unparsable :goals) before))
         (should (= (length (plist-get unparsable :messages)) 1))
         ;; Positions are relative to the attempt's own text.
         (let ((m (aref (plist-get unparsable :messages) 0)))
           (should (equal (list (plist-get m :line) (plist-get m :character))
                          '(0 7))))
         (let ((m (aref (plist-get nested :messages) 0)))
           (should (equal (list (plist-get m :line) (plist-get m :character))
                          '(2 2)))))))))

(defun lean-ts-server-tests--wait-for (pred)
  "Process server output until PRED returns non-nil, and return its value."
  (let ((deadline (+ (float-time) lean-ts-server-tests-timeout))
        value)
    (while (and (not (setq value (funcall pred)))
                (< (float-time) deadline))
      (accept-process-output nil 0.1))
    value))

(ert-deftest lean-ts-server-tests-dependency-errors ()
  "The errors of an import that fails to build are published on its file.
Closing the importing file withdraws them."
  (skip-unless (and (executable-find "lean") (executable-find "lake")))
  (lean-ts-server-tests--call-with-server
   "import Dep\n"
   (lambda (_server)
     (let* ((dep (file-truename (expand-file-name "Dep.lean")))
            (diags (lean-ts-server-tests--wait-for
                    (lambda ()
                      (cdr (assoc dep flymake-list-only-diagnostics))))))
       (should (equal (sort (mapcar (lambda (d) (flymake-diagnostic-beg d))
                                    diags)
                            (lambda (a b) (< (car a) (car b))))
                      '((1 . 24) (4 . 16))))
       (should (seq-some (lambda (d)
                           (string-match-p "⊢ 1 = 2"
                                           (flymake-diagnostic-text d)))
                         diags))
       (kill-buffer)
       (should (lean-ts-server-tests--wait-for
                (lambda ()
                  (not (assoc dep flymake-list-only-diagnostics)))))))
   '(("lakefile.toml" . "name = \"test\"\n\n[[lean_lib]]\nname = \"Dep\"\n")
     ("Dep.lean" . "theorem bad : 1 = 2 := by\n  skip\n\ndef x : Nat := foo\n"))))

(provide 'lean-ts-server-tests)
;;; lean-ts-server-tests.el ends here
