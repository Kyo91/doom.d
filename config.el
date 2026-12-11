;;; $DOOMDIR/config.el -*- lexical-binding: t; -*-

;; Place your private configuration here! Remember, you do not need to run 'doom
;; sync' after modifying this file!
(defvar emacs-env "EMACS_ENV" "Environment variable used by emacs to determine the current environment.")
(defun sym-str-eq (a b)
  (or
   (and (stringp a) (stringp b) (string= a b))
   (and (symbolp a) (symbolp b) (eql a b))
   (and (stringp a) (symbolp b) (string= a (symbol-name b)))
   (and (symbolp a) (stringp b) (string= (symbol-name a) b))))
(defun flex-member (elt list comparison)
  (when list
    (if (funcall comparison elt (car list))
        t
      (flex-member elt (cdr list) comparison))))

(defmacro on-env (env-or-env-list body)
  (declare (indent defun))
  (let* ((env (getenv emacs-env)))
    `(when (or (sym-str-eq ,env ,env-or-env-list)
               (and (listp ,env-or-env-list) (flex-member ,env ,env-or-env-list 'sym-str-eq)))
       ,body)))

;; Some functionality uses this to identify you, e.g. GPG configuration, email
;; clients, file templates and snippets.
(on-env 'linux
  (setq user-full-name "Samuel Blumenthal"
        user-mail-address "me@itsleg.day"))
(on-env 'osx
  (setq user-full-name "Samuel Blumenthal"
        user-mail-address "sblumenthal@drw.com"))

;; Doom exposes five (optional) variables for controlling fonts in Doom. Here
;; are the three important ones:
;;
;; + `doom-font'
;; + `doom-variable-pitch-font'
;; + `doom-big-font' -- used for `doom-big-font-mode'; use this for
;;   presentations or streaming.
;;
;; They all accept either a font-spec, font string ("Input Mono-12"), or xlfd
;; font string. You generally only need these two:
;; (font-spec :family "monospace" :size 14) ; Default
(on-env 'osx (setq doom-font (font-spec :family "Fira Code" :size 12)))

;; There are two ways to load a theme. Both assume the theme is installed and
;; available. You can either set `doom-theme' or manually load a theme with the
;; `load-theme' function. This is the default:
;; (setq doom-theme 'doom-one)
(setq doom-theme 'doom-solarized-light)

;; Workaround for doom-themes + Emacs 31 face inheritance cycle:
;; Emacs's built-in `gnus-group-news-low' inherits from `gnus-group-news-low-empty',
;; while `doom-themes-base' reverses this (`gnus-group-news-low-empty' inherits from
;; `gnus-group-news-low'). Creating a new frame (e.g. Corfu's child frame) triggers
;; `face-spec-recalc' in an order that throws an inheritance cycle error.
(custom-theme-set-faces! doom-theme
  '(gnus-group-news-low-empty :inherit gnus-group-mail-1-empty :weight normal))

(setq hywiki-directory "~/hywiki/")

(load! "org")
(load! "jira")
(load! "magit-jira")


(defun open-ai-notes-dir ()
  "Open the AI notes directory in Dired in another window."
  (interactive)
  (dired-other-window (file-name-as-directory (expand-file-name "~/claude-notes"))))

;; This determines the style of line numbers in effect. If set to `nil', line
;; numbers are disabled. For relative line numbers, set this to `relative'.
(setq display-line-numbers-type 'relative)


;; Here are some additional functions/macros that could help you configure Doom:
;;
;; - `load!' for loading external *.el files relative to this one
;; - `use-package' for configuring packages
;; - `after!' for running code after a package has loaded
;; - `add-load-path!' for adding directories to the `load-path', relative to
;;   this file. Emacs searches the `load-path' when you load packages with
;;   `require' or `use-package'.
;; - `map!' for binding new keys
;;
;; To get information about any of these functions/macros, move the cursor over
;; the highlighted symbol at press 'K' (non-evil users must press 'C-c g k').
;; This will open documentation for it, including demos of how they are used.
;;
;; You can also try 'gd' (or 'C-c g d') to jump to their definition and see how
;; they are implemented.
(map! :gi "C-f" #'forward-char
      :gi "C-b" #'backward-char)


                                        ; Fix airflow dags path

(add-hook 'python-mode-hook #'(lambda () (electric-indent-mode -1)))

(remove-hook 'markdown-mode-hook #'auto-fill-mode)
(remove-hook 'text-mode-hook #'auto-fill-mode)

(setq conda-anaconda-home "$HOME/miniconda3/")

(setq display-line-numbers-type 'relative)


(setq doom-localleader-key ",")

(setenv "PATH" (concat "/home/sam/.local/bin/:/home/sam/.poetry/bin/:" (getenv "PATH")))
(add-to-list 'exec-path "/home/sam/.local/bin/")
(add-to-list 'exec-path "/home/sam/.poetry/bin/")


(load! "misc")
(load! "+bindings")

;; emacs/eshell
(after! eshell
  (set-eshell-alias!
   "f"   "find-file $1"
   "l"   "ls -lh"
   "d"   "dired $1"
   "gl"  "(call-interactively 'magit-log-current)"
   "gs"  "magit-status"
   "gc"  "magit-commit"
   "rg"  "rg --color=always $*"))

(on-env 'osx
  (plist-put! +ligatures-extra-symbols
              :true "⊤"
              :false "⊥"
              :str "Ꮥ"
              :bool "ℬ"
              :list "ℒ"))
(on-env 'osx
  (setq projectile-file-exists-remote-cache-expire (* 10 60)))

(use-package! blacken
  :init
  (setq blacken-executable "~/.local/bin/black"))

(add-hook 'clojure-mode-hook (lambda () (lispy-mode -1)))
(add-hook 'clojure-mode-hook (lambda () (paredit-mode 1)))

;; Lisp settings
(on-env 'linux
  (setq
   sly-complete-symbol-function 'sly-flex-completions
   inferior-lisp-program "/usr/local/bin/ros -Q run"
   ))

(pixel-scroll-precision-mode)

(after! scala-mode
  (setq scala-indent:use-javadoc-style nil))

;; Metals 1.6.x throws UnsupportedOperationException (synchronously, outside
;; its own error handler) whenever the client advertises
;; workspace.semanticTokens.refreshSupport -- which Eglot does by default.
;; That kills `initialized' and any command that triggers a refresh (e.g.
;; build-import).  Use a dedicated server class that doesn't advertise it.
(after! eglot
  (defclass +scala-metals-server (eglot-lsp-server) ()
    :documentation "Eglot server class for Metals.")

  (cl-defmethod eglot-client-capabilities ((s +scala-metals-server))
    (let* ((caps (cl-call-next-method))
           (ws (plist-get caps :workspace)))
      (plist-put caps :workspace
                 (plist-put ws :semanticTokens '(:refreshSupport :json-false))))))

(set-eglot-client! '(scala-mode scala-ts-mode)
                   '(+scala-metals-server
                     "metals"
                     "-J-Dmetals.startMcpServer=true"
                     "-J-Dmetals.mcpClient=claude"
                     :initializationOptions (:isHttpEnabled t)))

(defun +scala/metals-import-build ()
  "Ask Metals to re-run the build import (bloopInstall for Gradle).
Eglot equivalent of `lsp-metals-build-import'.  Run this when library
go-to-definition breaks: it regenerates .bloop/*.json and re-downloads
the -sources.jars Metals uses to jump into dependencies."
  (interactive)
  (let ((server (eglot--current-server-or-lose)))
    (message "Metals: build import started (see .metals/metals.log)...")
    (jsonrpc-async-request
     server :workspace/executeCommand '(:command "build-import" :arguments [])
     :timeout nil                       ; Gradle import can take minutes
     :success-fn (lambda (_) (message "Metals: build import finished"))
     :error-fn (lambda (err)
                 (message "Metals: build import failed: %s"
                          (plist-get err :message))))))

(setq
 projectile-project-root-functions '(projectile-root-local
                                     projectile-root-top-down
                                     projectile-root-top-down-recurring
                                     projectile-root-bottom-up))

;; After switching projects (SPC p p), open magit-status for git repos instead
;; of prompting for a file. Non-git projects fall back to the file picker.
(setq +workspaces-switch-project-function
      (lambda (dir)
        (if (file-exists-p (expand-file-name ".git" dir))
            (magit-status dir)
          (doom-project-find-file dir))))

(use-package! jsonnet-mode
  :defer t
  )

(defun shou/fix-apheleia-project-dir (orig-fn &rest args)
  (let ((project (project-current)))
    (if (not (null project))
        (let ((default-directory (project-root project))) (apply orig-fn args))
      (apply orig-fn args))))

(advice-add 'apheleia-format-buffer :around #'shou/fix-apheleia-project-dir)


(defun build-image (dev-build)
  (interactive "sDEV_BUILD=")
  (let* ((default-directory (project-root (project-current t)))
         (compilation-environment (list (concat "DEV_BUILD=" dev-build)))
         (build-command (format "~/bin/dev-image.sh %s" dev-build)))
    (message (car compilation-environment))
    (compile build-command)))

(setq compilation-scroll-output t)
(setq magit-list-refs-sortby "-creatordate")

(add-to-list '+format-on-save-disabled-modes 'python-mode)

(use-package! claude-code-ide
  :bind ("C-c C-'" . claude-code-ide-menu)
  :config (claude-code-ide-emacs-tools-setup)
  (setq claude-code-ide-vterm-render-delay 0.01)
  )

(use-package! acp)
(use-package! agent-shell
  :ensure-system-package
  ((claude . "brew install claude-code")
   (claude-agent-acp . "npm install -g @agentclientprotocol/claude-agent-acp"))
  :config
  (require 'acp)
  (require 'agent-shell)
  (setq agent-shell-anthropic-authentication (agent-shell-anthropic-make-authentication :login t))
  (map! :leader "b a" #'agent-shell-switch-buffer)
  (setq agent-shell-openai-authentication
        (agent-shell-openai-make-authentication :api-key "")))

(after! agent-shell
  (defcustom my/agent-shell-profiles
    '(("Codex (default, high)" . (codex "default" "High"))
      ("Codex Sol 6 (high)" . (codex "gpt-6-sol" "High"))
      ("Codex Luna 6 (high)" . (codex "gpt-6-luna" "High"))
      ("Claude (default, medium)" . (claude "default" "Medium")))
    "Profiles offered by `my/agent-shell-start-new'.

Each entry has the form (ALIAS . (PROVIDER MODEL THOUGHT-LEVEL)).
PROVIDER is either `codex' or `claude'.  MODEL is a provider model ID,
or \"default\" to use the provider default.  THOUGHT-LEVEL may be an
advertised ID or its display name, matched case-insensitively."
    :type '(alist :key-type string
            :value-type (list (choice (const codex) (const claude))
                              string
                              string))
    :group 'agent-shell)

  (defun my/agent-shell--thought-level-id (thought-level)
    "Resolve THOUGHT-LEVEL to the ID advertised by the current shell."
    (let* ((option (agent-shell--config-option-by-category
                    (agent-shell--state) "thought_level"))
           (values (map-elt option :options)))
      (or (seq-some
           (lambda (value)
             (when (or (string-equal-ignore-case
                        thought-level (map-elt value :value))
                       (and (map-elt value :name)
                            (string-equal-ignore-case
                             thought-level (map-elt value :name))))
               (map-elt value :value)))
           values)
          (downcase thought-level))))

  (defun my/agent-shell-start-new ()
    "Start a new agent shell using a profile from `my/agent-shell-profiles'."
    (interactive)
    (unless my/agent-shell-profiles
      (user-error "No profiles configured in `my/agent-shell-profiles'"))
    (let* ((alias (completing-read "Agent profile: "
                                   my/agent-shell-profiles nil t))
           (profile (cdr (assoc-string alias my/agent-shell-profiles)))
           (provider (nth 0 profile))
           (model (nth 1 profile))
           (thought-level (nth 2 profile))
           (config
            (pcase provider
              ('codex (agent-shell-openai-make-codex-config))
              ('claude (agent-shell-anthropic-make-claude-code-config))
              (_ (user-error "Unsupported agent-shell provider: %S" provider)))))
      (unless (and (= (length profile) 3)
                   (stringp model)
                   (stringp thought-level))
        (user-error "Invalid agent-shell profile: %S" profile))
      (map-put! config :default-model-id
                (if (string-equal-ignore-case model "default")
                    (lambda () nil)
                  (lambda () model)))
      (map-put! config :default-config-options
                (lambda ()
                  `(("thought_level" .
                     ,(my/agent-shell--thought-level-id thought-level)))))
      (agent-shell--start :config config
                          :session-strategy 'new
                          :new-session t)))

  (defcustom *my/agent-shell-reviewer-model* "gpt-5.6-sol"
    "Model used by `my/agent-shell-start-review'."
    :type 'string
    :group 'agent-shell)

  (defcustom *my/agent-shell-reviewer-effort-level* "high"
    "Reasoning effort used by `my/agent-shell-start-review'."
    :type 'string
    :group 'agent-shell)

  (defun my/agent-shell-start-review ()
    "Start a Codex code-review session and prepare an editable prompt."
    (interactive)
    (let* ((model *my/agent-shell-reviewer-model*)
           (effort-level *my/agent-shell-reviewer-effort-level*)
           (prompt (concat "Review the code changes on this branch. Focus on "
                           "readability, idiomatic Scala usage, and concise, "
                           "useful comments."))
           (config (agent-shell-openai-make-codex-config))
           (shell-buffer nil)
           (subscription nil))
      ;; Override the model for this review session without changing the
      ;; default used by other Codex sessions.
      (map-put! config :default-model-id (lambda () model))
      (setq shell-buffer
            (agent-shell--start :config config :new-session t :no-focus t))
      (setq subscription
            (agent-shell-subscribe-to
             :shell-buffer shell-buffer
             :event 'init-finished
             :on-event
             (lambda (_event)
               (agent-shell-unsubscribe :subscription subscription)
               (with-current-buffer shell-buffer
                 (agent-shell--config-option-set-thought-level-id
                  :thought-level-id effort-level
                  :on-success
                  (lambda ()
                    (agent-shell-insert :text prompt
                                        :shell-buffer shell-buffer)))))))
      (agent-shell--display-buffer shell-buffer))))

(use-package! agent-shell-sidebar
  :after agent-shell
  :custom
  (agent-shell-sidebar-width "25%")
  (agent-shell-sidebar-minimum-width 80)
  (agent-shell-sidebar-maximum-width "50%")
  (agent-shell-sidebar-position 'right)
  (agent-shell-sidebar-locked t)
  (agent-shell-sidebar-default-config
   (agent-shell-anthropic-make-claude-code-config))
  :bind
  (("C-c a s" . agent-shell-sidebar-toggle)
   ("C-c a f" . agent-shell-sidebar-toggle-focus)))
;;; Mermaid diagrams in org-babel
(use-package! ob-mermaid
  :after org
  :config
  ;; mmdc is installed only under asdf's Node 22, so the asdf shim fails in
  ;; directories pinned to another Node version.  Point at it directly.
  (let ((mmdc (expand-file-name
               "~/.asdf/installs/nodejs/22.22.3/bin/mmdc")))
    (when (file-executable-p mmdc)
      (setq ob-mermaid-cli-path mmdc)))
  (add-to-list 'org-babel-load-languages '(mermaid . t)))

(use-package! agent-shell-dispatch :after agent-shell
              :custom (agent-shell-dispatch-global-mode 1))

;;; Hyperbole
(use-package! hyperbole
  :bind (("M-RET" . hkey-either)
         ("M-<return>" . hkey-either))
  :init 
  (setq hsys-org-enable-smart-keys t)
  ;; Enable Hyperbole globally.
  (hyperbole-mode 1)

  ;; enable hywiki-mode and make HyWikiWords appear everywhere
  (hywiki-mode :all)
  (setq hyrolo-file-list (list "~/.rolo.org" org-directory hywiki-directory)))

(after! org
  (map! :map org-mode-map
        :n "M-RET" #'hkey-either
        :n "M-<return>" #'hkey-either))

;; HyRolo searches should include work-only notes regardless of the buffer
;; from which the search is invoked.  Keep other Consult searches unchanged.
(defun my/hyrolo-consult-include-gitignored (fn &rest args)
  "Include Git-ignored and hidden files in HyRolo Consult searches."
  (require 'consult)
  (let ((consult-ripgrep-args
         (if (listp consult-ripgrep-args)
             (append consult-ripgrep-args
                     '("--no-ignore-vcs" "--hidden"))
           (concat consult-ripgrep-args
                   " --no-ignore-vcs --hidden"))))
    (apply fn args)))

(after! hyrolo
  (advice-add 'hyrolo-consult-grep :around
              #'my/hyrolo-consult-include-gitignored)
  (advice-add 'hyrolo-consult-fgrep :around
              #'my/hyrolo-consult-include-gitignored))


(map! :leader
      :prefix ("H" . "hyperbole")
      :desc "Hyperbole menu" "h" #'hyperbole
      :desc "Action" "a" #'hkey-either
      :desc "Toggle Hyperbole mode" "m" #'hyperbole-mode)

(use-package! pilish

  :config
  (setopt pilish-input-window-height 0.25
          pilish-jump-to-answer t))

(defun my/pilish-start ()
  "Split the frame side by side and run `pilish' in the right window.
Only split when the selected window is the only window in the frame.
With a prefix argument, `pilish' prompts for a session name."
  (interactive)
  (when (one-window-p t)
    (select-window (split-window-right)))
  (call-interactively #'pilish))

;; Include Git-ignored files when searching the agenda project, but leave
;; other projects' ignore behavior unchanged.
(defun my/agenda-search-include-gitignored (args)
  "Add ripgrep's Git-ignore override to search ARGS for ~/agenda."
  (let ((root (or (plist-get args :in)
                  (doom-project-root)
                  default-directory)))
    (if (file-equal-p root (expand-file-name "~/agenda/"))
        (plist-put (copy-sequence args) :args
                   (append (plist-get args :args)
                           '("--no-ignore-vcs")))
      args)))

(advice-add '+vertico-file-search :filter-args
            #'my/agenda-search-include-gitignored)
