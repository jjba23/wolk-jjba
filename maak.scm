;; wolk-jjba - my Lisp machine cloud server
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; Commentary:
;;
;; Repository tasks, run with maak.
;;
;; maak executes every task with the working directory it was started
;; from, and never changes it.  A task that says `./src' or `config.scm'
;; therefore works only when maak happens to be started in the repository
;; root; started anywhere else it fails with something unrelated to the
;; real cause -- `guix system reconfigure' reports
;; `loading "config.scm" failed: No such file or directory', which reads
;; like a broken configuration rather than a wrong directory.
;;
;; So this file changes the process's working directory to the directory
;; it lives in, once, at load time.  Every task then runs from the
;; checkout, children inherit it (including `guix shell', which execs its
;; command directly rather than through a shell, so a `cd ... &&' prefix
;; would not work there), and the relative paths below mean what they say.
;;
;; `require-checkout' covers the other half of that failure: a directory
;; that is being cloned or updated underneath the task -- which is what a
;; Byggsteg job does to /etc/byggsteg/job-clone/<project>/trunk -- would
;; otherwise look exactly like a broken configuration.

(define-module (maak)
  #:export (agents default diagrams docs fetch-skill first-existing-file fmt 
            fr full-gc full-rebuild gfs-backup guix-channel-module-directory 
            guix-pull joe-reconfigure jr pulled-guix repl repository-root 
            require-checkout secrets slurp sr system-reconfigure test 
            test-jobs test-load-path version version-check sync-version 
            release)
  #:declarative? #t
  #:use-module (ice-9 threads)
  ;; `scandir' and `in-vicinity' are what the `diagrams' task reads the
  ;; resources/diagrams directory with.
  #:use-module (ice-9 ftw)
  #:use-module (srfi srfi-1)
  #:use-module (srfi srfi-13)
  #:use-module (maak maak)
  ;; A release finds a version by a pattern rather than by a
  ;; line number.
  #:use-module (ice-9 regex)
  #:use-module ((ice-9 rdelim) #:select (read-line)))

(define (repository-root)
  "Return the directory holding this file.

`current-filename' is the real path of maak.scm -- maak resolves it with
`realpath' before loading it -- so this is right however the task was
started: absolute path, relative path, or through a symlink."
  (or (and=> (current-filename) dirname)
      (getcwd)))

;; From here on, every command a task runs starts in the checkout.
(unless (string=? (getcwd) (repository-root))
  (chdir (repository-root)))

;; ... and with the guix the task is running, not the one the login shell
;; remembers.  An exported GUILE_LOAD_PATH (usually pointing at a guix
;; profile from an older `guix pull') makes every `guix' command in a task
;; import (gnu packages ...) from that older tree, and the failure names a
;; variable inside a package definition and a line in manifest.scm --
;; `git-fetch: variable not bound', `license:lgpl3+: variable not bound' --
;; which reads like a broken manifest rather than a stale environment.
;; Guix sets up its own load path; these two variables must not override it.
(unsetenv "GUILE_LOAD_PATH")
(unsetenv "GUILE_LOAD_COMPILED_PATH")

;; ... and with a certificate store the Git support can find.  Guix links its
;; Git support against OpenSSL, whose compiled-in trust store is its own store
;; directory and therefore empty; libgit2 then falls back to
;; /etc/ssl/certs/ca-certificates.crt, which openSUSE does not have -- it keeps
;; the bundle in /etc/ssl/ca-bundle.pem.  Every channel fetch then fails with
;; "Git-fout: the SSL certificate is invalid" before a single object moves,
;; which reads like a network or a channel problem rather than a missing CA
;; file, and it is what `guix time-machine --channels=channels.scm' reported.
;; Point the environment at whichever bundle this machine has: SSL_CERT_FILE is
;; what OpenSSL and libgit2 read, GIT_SSL_CAINFO what a plain `git' reads.  An
;; SSL_CERT_FILE already set wins, so a machine with its own bundle keeps it.
(define ca-bundle-candidates
  '("/etc/ssl/certs/ca-certificates.crt"
    "/etc/ssl/ca-bundle.pem"
    "/etc/pki/tls/certs/ca-bundle.crt"
    "/etc/ssl/cert.pem"))

(define (first-existing-file files)
  "Return the first of FILES that exists, or #f."
  (cond ((null? files) #f)
        ((file-exists? (car files)) (car files))
        (else (first-existing-file (cdr files)))))

(let ((bundle (or (getenv "SSL_CERT_FILE")
                  (first-existing-file ca-bundle-candidates))))
  (when bundle
    (setenv "SSL_CERT_FILE" bundle)
    (setenv "GIT_SSL_CAINFO" bundle)))

(define (require-checkout)
  "Fail with an explanation when this is not a complete checkout.

Called before a reconfigure: an empty or half-cloned directory used to
surface as `guix system: error: loading \"config.scm\" failed', which
says nothing about what to do.  This says what is missing, where it
looked, and how to repair a Byggsteg job clone."
  (let ((root (getcwd)))
    (unless (and (file-exists? "config.scm")
                 (file-exists? "src/wolk-jjba")
                 (file-is-directory? "src/wolk-jjba"))
      (task-error "~a is not a complete wolk-jjba checkout"
                  #:args (list root)
                  #:hint
                  (~ "It needs config.scm and src/wolk-jjba -- both are in git.  A Byggsteg job clone is re-cloned for every CI job; if this happens again, repair it with: git -C ~a reset --hard origin/trunk"
                     root)))))

(define (default)
  "Default task to run, call program's help."
  (list-tasks))

(define (repl)
  "Development REPL."
  (time-machine-manifest-shell
   (list "guile" "-L" "./src"
         "-c" "'((@ (ares server) run-nrepl-server))'")))

(define (gfs-backup . args)
  "Clean the long-term backup archive with the GFS strategy.

Runs as a dry run unless --apply is passed; the server runs the same
program with --apply once a day as the gfs-backup Shepherd timer."
  (time-machine-manifest-shell
   (append (list "guile" "-L" "./src" "./scripts/gfs-backup.scm")
           args)))

;; ====== Secrets ======
;;
;; The whole contract lives in (wolk-jjba secrets) -- what a secret is on
;; the machine, and what is derived from it -- and in scripts/secrets.scm,
;; which is the half that runs wherever a human is sitting.  This task is
;; the two lines that connect them, plus the docstring that says how.
;;
;; Deploying a secret is therefore one command, and it is one command
;; because the alternative -- ssh in, `sudo install -m 600 /dev/stdin',
;; paste the token, hope the editor did not write a trailing newline --
;; is done wrong eventually.  The three things this does instead:
;;
;;   * the plaintext never lands on either disk: gpg decrypts into a pipe
;;     that ssh carries into `install /dev/stdin', and the machine writes
;;     it root-only;
;;   * the token is never an argument: it does not reach a shell history,
;;     an argv or `ps';
;;   * the machine derives the files that consume it by itself (the
;;     secrets-apply timer in (wolk-jjba containers)), so `podman pull'
;;     of a private image works without `podman login' ever being typed
;;     on the machine, and survives a reinstalled home.
;;
;; It runs wherever it is started: from this machine over ssh, with the
;; host named by WOLK_JJBA_HOST (default `wolk-jjba', which is the alias
;; in ~/.ssh/config).
(define (secrets . args)
  "Deploy a secret to wolk-jjba, or manage the encrypted copy of one.

The encrypted copies live in ~/.config/wolk-jjba/secrets, one GPG file
per secret, and are never committed.  A secret is pushed over ssh into
/etc/secrets on the machine, root-only, and the machine derives from
there whatever consumes it.

  maak secrets                 push every secret, then apply them
  maak secrets list            what is encrypted here, and what the machine has
  maak secrets set NAME        encrypt a value for NAME (hidden prompt), then push it
  maak secrets edit NAME       edit the value in $EDITOR, then push it
  maak secrets get NAME        print the decrypted value here
  maak secrets push [NAME...]  push every secret, or the ones named
  maak secrets apply           only apply them on the machine
  maak secrets keygen          create the GPG key the secrets are encrypted to
  maak secrets bootstrap       make this machine's own secrets (the radio's
                               four passwords) and install them in /etc/secrets

The first use case is the Docker Hub token:

  printf '%s' \"$TOKEN\" | maak secrets set dockerhub-token

which leaves /etc/secrets/dockerhub-token on the machine and, through the
secrets-apply timer, ~/.config/containers/auth.json for both accounts that
build containers -- so pulling a private image needs no `podman login'.
The host is WOLK_JJBA_HOST (default wolk-jjba, the alias in ~/.ssh/config);
the whole flow is documented in docs/secrets.org.

`maak secrets bootstrap' is the one subcommand that runs on the machine
itself, and the one that needs neither ssh nor gpg: it is what a fresh
machine runs before its first reconfigure, when neither is available yet.
The four passwords it makes are the ones config.scm reads while it is
evaluated (see wolk-jjba-generated-secrets in (wolk-jjba secrets)), so it
is also the reason no page of the manual asks anybody to run
`openssl rand | sudo tee' by hand."
  (require-command "guile"
                   #:hint
                   "This task runs scripts/secrets.scm, which is plain Guile: it needs `guile' on PATH (the manifest shell has one).")
  ;; Every subcommand but `bootstrap' encrypts or decrypts something, and
  ;; bootstrap is the one a machine fresh out of the installer runs -- where
  ;; gnupg is not installed yet.  Requiring gpg there would turn the one
  ;; command that sets a new machine up into one that cannot run on it.
  (unless (and (pair? args) (string=? (car args) "bootstrap"))
    (require-command "gpg"
                     #:hint
                     "The secrets are GPG files: install gnupg and run `maak secrets keygen' once if you have no key yet."))
  (run (append (list "guile" "-L" "./src" "./scripts/secrets.scm")
               args)))

;; ====== How many processes the suite runs in ======
;;
;; One process per spec file is what makes the suite quick -- the
;; operating-system spec, which evaluates config.scm in a child Guile, is
;; several times the cost of everything else -- but the count is not the
;; same on every machine.  Four workers on a laptop with a dozen cores are
;; free; four workers on a one-core CI runner share that core, and the
;; memory of four Guile processes one of which imports all of Guix, and
;; turn a suite that passes locally into a job that fails once in a while
;; with no failing assertion to point at.
;;
;; So the count is this machine's, capped at four, and VERITAS_JOBS in the
;; environment wins over it.  "This machine's" means what the process may
;; really use, not what the box has: inside a container the kernel reports
;; every core of the *host* while the cgroup gives the job one, and a
;; runner that limits CPU is exactly the one that must not be given four
;; Guile processes -- so a CPU quota wins over /proc, and a runner that
;; limits CPU and memory both can still say VERITAS_JOBS=1.
(define (test-jobs)
  "Return how many worker processes the suite should run in, as a string.

VERITAS_JOBS wins when it is set -- that is how a CI job reruns a failure
serially (`VERITAS_JOBS=1 maak test'), and how a developer reproduces it.
Otherwise: the cgroup CPU quota when there is one, else the processor
count, capped at four."
  (let* ((max-jobs 4)
         (quota-file "/sys/fs/cgroup/cpu.max")
         (quota-text (and (file-exists? quota-file)
                          (read-file quota-file)))
         (quota-fields (and (string? quota-text)
                            (string-split (string-trim-both quota-text)
                                          #\space)))
         ;; cgroup v2 writes "<quota> <period>", or "max <period>" when
         ;; nothing is limited.  A quota of 150000 per 100000 is one and a
         ;; half CPUs, which rounds up to two: the point is to stop
         ;; oversubscribing a throttled container, not to be exact.  Any
         ;; shape this does not recognize -- "max", an empty file, a host
         ;; with no such file -- falls back to the processor count instead
         ;; of failing the task.
         (quota (and quota-fields
                     (string->number (car quota-fields))))
         (period (and quota-fields
                      (> (length quota-fields) 1)
                      (string->number (list-ref quota-fields 1))))
         (cpus (if (and quota period (> quota 0) (> period 0))
                   (ceiling (/ quota period))
                   (or (current-processor-count) 1))))
    (or (getenv "VERITAS_JOBS")
        (format #f "~a" (max 1 (min max-jobs cpus))))))

;; ====== Where the channel's modules are ======
;;
;; The suite needs one directory that the pinned shell does not carry: the
;; jointhefreeworld channel, because config.scm imports (wolk-jjba packages)
;; which imports (jointhefreeworld packages applications).  `guix pull`
;; installs the channel's modules into the guix profile in $HOME, and that
;; is where the suite finds them on a machine someone uses.
;;
;; "In $HOME" is not good enough for CI.  A Byggsteg job runs as root, and
;; root's $HOME has no pulled guix at all -- the machine's guix is the one
;; in the system profile -- so this task exported nothing, the child that
;; evaluates config.scm could not import the channel, and the job failed
;; with `no code for module (jointhefreeworld packages applications)' while
;; the same suite passed on the machine it was written on.
;;
;; Nothing outside guix knows where that module comes from on such a
;; machine, so the task asks it: `guix time-machine --channels=channels.scm
;; -- repl' runs with exactly the channels `maak sr' and `maak test' pin,
;; and its load path is the answer.  The expression prints that path with a
;; marker of its own because `guix repl' prints a banner as well.
(define (guix-channel-module-directory)
  "Return the directory the pinned channels' modules live in, or #f.

#f when guix cannot say, which leaves the suite exactly where it was before:
with whatever channel it finds in $HOME, or with an honest `no code for
module'."
  (let* ((expression
          "(format #t \"WOLK-JJBA-LOAD-PATH ~s~%\" %load-path)")
         (command (string-append
                   "printf '%s' " (shell-quote expression)
                   " | " (pulled-guix)
                   " time-machine --channels=channels.scm -- repl"))
         (output (capture command
                          #:allow-failure? #t
                          #:error? #t))
         (marker "WOLK-JJBA-LOAD-PATH ")
         (line (find (lambda (line)
                       (string-prefix? marker line))
                     (string-split output #\newline))))
    (and line
         (let ((directories
                (catch #t
                  (lambda ()
                    (read (open-input-string
                           (string-drop line (string-length marker)))))
                  (lambda arguments '()))))
           (and (list? directories)
                (find (lambda (directory)
                        (and (string? directory)
                             (file-exists?
                              (string-append
                               directory
                               "/jointhefreeworld/packages/applications.scm"))))
                      directories))))))

(define (test-load-path)
  "Return a GUILE_LOAD_PATH that lets the suite import the channel, or #f.

The pulled guix's profile is the cheap answer, and the right one on a
machine a person uses.  When it is not there, the guix that pinned the
channels is asked (see above)."
  (let* ((guix (pulled-guix))
         (profile (and (not (string=? guix "guix"))
                       (dirname (dirname guix))))
         (site (and profile
                     (format #f "~a/share/guile/site/3.0" profile))))
    (if (and site (file-exists? site))
        site
        (guix-channel-module-directory))))

(define (test)
  "Run the Veritas unit-test suite, one process per test file.

Runs inside the manifest shell like the other Scheme tasks: the suite
imports (guix gexp) and (gnu services ...) and needs veritas, none of
which are in the machine's system profile, so a bare `guile' fails with
`no code for module (veritas runner)' -- which is what the Byggsteg CI
task `maak-test' used to hit.

The files run in parallel, one process each, in as many processes as
this machine may use up to four; VERITAS_JOBS overrides that count.
Four things are deliberate, so that a failure here is a failure of the
code under test rather than of the schedule:

  - the order the files run in is shuffled, and the seed is printed:
    `VERITAS_SEED=<the seed> VERITAS_SHUFFLE_FILES=true maak test'
    replays a failing order, and `VERITAS_SHUFFLE_FILES=false' runs them
    in the fixed one;
  - every fixture is created under a name unique to the run and removed
    when it ends (see test/veritas/temp.scm), so two workers -- or two CI
    jobs sharing /tmp -- cannot collide on one;
  - GUILE_LOAD_PATH names the channel's module directory, because
    evaluating config.scm needs the jointhefreeworld channel and the pinned
    shell does not carry it -- worked out from the pulled guix when there is
    one and from the guix that pinned the channels when there is not (see
    the comments above);
  - a suite that needs the network or the machine's own root-only files
    is a suite that fails for reasons nobody can act on, and there is
    none of those: see the Commentary of each spec."
  (let* ((jobs (test-jobs))
         ;; The tests need the jointhefreeworld channel on their load path;
         ;; see `test-load-path' above for why it has to be worked out
         ;; rather than assumed, and why `guix shell' prepending its own
         ;; profile to it is the order we want: the pinned libraries stay
         ;; first and the channel's modules follow.
         (load-path (test-load-path)))
    (time-machine-manifest-shell
     ;; The suite runs under `env' for two variables that must reach Guile and
     ;; nothing else.  GUILE_LOAD_PATH cannot be one of them -- `guix shell'
     ;; has to see it to append the channel after the pinned profile -- so it
     ;; stays in #:env below; these two belong to the interpreter.
     ;;
     ;; Bytecode in Guile's auto-compilation cache (normally
     ;; ~/.cache/guile/ccache) is keyed by source path, and nothing in that
     ;; key names the Guile revision whose macros expanded the file.  So a
     ;; spec, or config.scm, compiled while channels.scm pinned one Guix is a
     ;; plain cache hit after `maak guix-pull' moves the pin, and expanding
     ;; its old record macros against the new records stops the run with
     ;; "record ABI mismatch; recompilation needed" -- in a file nobody
     ;; touched.
     ;;
     ;; GUILE_AUTO_COMPILE=0 alone does not help: it stops Guile from
     ;; *compiling*, not from *loading* a cached .go that is at least as
     ;; recent as its source (`fresh-compiled-thunk' in ice-9/boot-9.scm
     ;; returns that thunk before it ever looks at the flag).  The cache must
     ;; also be somewhere else, and this path is never created: with
     ;; compilation off nothing writes it, every lookup misses, and the few
     ;; .scm files of this checkout are simply interpreted -- about a second,
     ;; next to a suite that imports all of (gnu services), while the store's
     ;; modules still load compiled.
     ;;
     ;; XDG_CACHE_HOME is deliberately not put on the `guix time-machine'
     ;; command itself: Guix keeps the channel checkouts under the same
     ;; variable, and a per-run value there would re-clone the channels on
     ;; every test run.
     (list "env"
           "GUILE_AUTO_COMPILE=0"
           (format #f "XDG_CACHE_HOME=~a/wolk-jjba-test-~a-cache"
                   (or (getenv "TMPDIR") "/tmp") (getpid))
           "guile" "-L" "./src" "-L" "./test"
           "-c" "'(use-modules (veritas runner)) (run-tests)'")
     #:env (append (list (format #f "VERITAS_JOBS=~a" jobs))
                   (if load-path
                       (list (format #f "GUILE_LOAD_PATH=~a" load-path))
                       '())))))

;; ====== Documentation ======

;; The URL for the CSS stylesheet the API reference is read with: the same
;; stylesheet the rest of the collection's manuals use.
(define api-docs-css-url
  "https://jointhefreeworld.org/static/css/jointhefreeworld.css")

(define (docs)
  "Export the manual to HTML beside its sources, and the API reference.

The manual half writes docs/index.html and one page per capability, plus
README.html; the .gitignore keeps both out of the tree.  A page lands next to
the .org it came from rather than in a tree of its own, because the manual links
relatively -- ../src/wolk-jjba/nginx.scm, ../README.org,
monitoring.org::#abuse-limits -- and exporting in place is what makes those
links resolve in a browser.  Emacs comes from manifest.scm, which is why this
runs in the manifest shell.

The reference half is `dokgen', which reads the modules under src/wolk-jjba --
the record and procedure each capability exports, with the docstring that
documents it -- and writes the chapter to doc/api.  It draws every mermaid
diagram a commentary carries into doc/api/diagrams, and `texi2any' renders the
chapter to doc/api-dist/index.html with the stylesheet and the script `dokgen'
writes copied beside it, because `texi2any' copies no asset and no image itself.

`dokgen' loads every module it documents, so the run needs what `test' needs:
(wolk-jjba packages) imports the jointhefreeworld channel, and the pinned shell
does not carry that channel's modules.  See `test-load-path' above for how the
directory is found; GUILE_LOAD_PATH goes in #:env for the reason given there.

The command runs through the shell's `guile' rather than through the `dokgen'
launcher.  The launcher is wrapped with the Guile it was built against (3.0.9),
and that interpreter does not accept the compiled files the shell's Guile
(3.0.11) reads from the store: it recompiles (gnu packages ...) from source
instead, thousands of files that take tens of minutes and end in `use-service-
modules: unbound variable' -- the macro in (gnu) is not there when its module
was only half compiled.  `(dokgen cli)' is the same command, and calling it
with the shell's Guile runs it against the compiled tree in about a minute."
  (time-machine-manifest-shell
   (list "emacs" "--batch" "-l" "scripts/export-docs.el"))
  (delete-file-recursively "doc")
  (time-machine-manifest-shell
   (list "guile" "-L" "./src"
         "-c" (shell-quote
               (string-append
                "(begin (use-modules (dokgen cli))"
                " (call (list \"dokgen\" \"api\""
                " \"--destination\" \"doc/api\""
                " \"./src/wolk-jjba\") spec))")))
   #:env (let ((load-path (test-load-path)))
           (if load-path
               (list (format #f "GUILE_LOAD_PATH=~a" load-path))
               '()))
   #:verbose? #t)
  (mkdir-p "doc/api-dist")
  ;; `-I doc/api' is what finds the diagrams beside the chapter, and
  ;; `--no-split' keeps the reference one page.
  (time-machine-manifest-shell
   (list "texi2any" "-v" "--html" "--no-split"
         (~ "--css-ref=~a" api-docs-css-url)
         "-I" "doc/api"
         "-c" (shell-quote
               (string-append
                "EXTRA_HEAD="
                "<link rel=\"stylesheet\" href=\"dokgen.css\">"
                "<script src=\"dokgen.js\" defer></script>"))
         "-o" "doc/api-dist/index.html"
         "./doc/api/index.texi")
   #:verbose? #t)
  ;; `dokgen' writes the stylesheet, the script, the bundled Mermaid and the
  ;; chapter's index beside the Texinfo, and `texi2any' copies none of them, so
  ;; the names are read off the directory rather than listed here.
  (for-each (lambda (name)
              (cp (~ "doc/api/~a" name) "doc/api-dist"
                  #:force? #t #:verbose? #t))
            (scandir "doc/api" (lambda (name) (string-prefix? "dokgen" name))))
  (when (file-exists? "doc/api/diagrams")
    (cp "doc/api/diagrams" "doc/api-dist" #:force? #t #:verbose? #t)))

(define (diagrams)
  "Render every mermaid source under resources/diagrams to the SVG beside it.

The images are committed, so this runs only when a diagram's source changes; the
diagrams the API reference itself shows are drawn by `dokgen' during `docs'."
  (for-each
   (lambda (name)
     (let* ((source (in-vicinity "resources/diagrams" name))
            (image (string-append (string-drop-right source 4) ".svg")))
       (run (list "mmdc" "-i" source "-o" image
                  "--backgroundColor" "transparent")
            #:verbose? #t)))
   (scandir "resources/diagrams"
            (lambda (name)
              (and (not (member name '("." "..")))
                   (string-suffix? ".mmd" name))))))

(define has-formatted-already?
  #f)
(define (fmt)
  "Format Scheme source code files according to the Guix style guide."
  (unless has-formatted-already?
    (run (list "find" "." "-maxdepth" "8" "-name" "*.scm"
               "-type" "f" "-exec" "guix" "style" "-f" "{}" ";")
         #:verbose? #t)
    (set! has-formatted-already? #t)))

(define (full-gc)
  "Performs a full garbage collection across Guix and Nix stores.

The server runs the age-limited version of this on its own every Sunday
(guix-gc in (wolk-jjba maintenance)); this is the by-hand version, which
deletes every old generation first."
  (run (list "guix" "home" "delete-generations"))
  (run (list "guix" "system" "delete-generations") #:sudo? #t)
  (run (list "guix" "gc") #:sudo? #t)
  (run (list "nix-store" "--gc")))

;; The guix the tasks build with.
;;
;; `sudo guix' runs root's guix, which has root's own channel list and no
;; jointhefreeworld channel there, so config.scm would fail while it imports
;; (wolk-jjba packages) with "wolk-jjba-system-packages: variabele niet
;; gebonden" -- the module is registered but the failed channel import left it
;; empty.  The user's pulled guix carries the channels from channels.scm, so
;; name that binary explicitly, also under sudo.  SUDO_USER covers the weekly
;; job, which runs `sudo maak fr'.
(define (pulled-guix)
  "Return the guix binary the invoking user pulled, or \"guix\"."
  (let* ((sudo-user (getenv "SUDO_USER"))
         (home (if sudo-user
                   (~ "/home/~a" sudo-user)
                   (or (getenv "HOME") "")))
         (candidate (~ "~a/.config/guix/current/bin/guix" home)))
    (if (file-exists? candidate) candidate "guix")))

(define (guix-pull)
  "Update Guix and the jointhefreeworld channel to the pinned revisions.

The system and the Home environment are built with the guix this leaves in
place, so a reconfigure after a pull picks up the newer maak, veritas and
Guile libraries the channel carries.

channels.scm is copied to ~/.config/guix/trusted-channels.scm first.  Guix
only pulls a channel that carries an introduction if the channel is among the
trusted ones -- the channels in that file, or else the channels the running
guix already has -- and without it the first pull after a channel is added
warns that the channel is not trusted."
  (run (list "install" "-D" "-m" "644" "channels.scm"
             (~ "~a/.config/guix/trusted-channels.scm" (home-dir)))
       #:verbose? #t)
  (run (list (pulled-guix) "pull" "--channels=channels.scm")
       #:verbose? #t)
  ;; `hash' is a shell builtin rather than a program on PATH, so there is
  ;; nothing for `run' to exec.
  ($ '("hash guix")
     #:verbose? #t))

(define (system-reconfigure)
  "Pull updates, provision web directories, and reconfigure the Guix System.

The reconfigure runs as root but with the guix the user pulled, because the
channels in channels.scm -- jointhefreeworld included -- are installed there
and not in root's own guix.  Run `maak guix-pull' first when the channels
should move; this task reconfigures with the guix the machine already has."
  (require-checkout)
  ;; The git wrappers have no `#:sudo?' of their own, and these two run in a
  ;; checkout that belongs to root, so they are spelled with `run'.
  (run (list "git" "fetch" "--all") #:sudo? #t #:allow-failure? #t)
  (run (list "git" "pull") #:sudo? #t #:allow-failure? #t)
  ;; The web root itself, for the placeholder page below; the directories
  ;; the vhosts serve from are made by the nginx activation during the
  ;; reconfigure (see nginx-roots-capability in (wolk-jjba nginx)), so
  ;; there is no list of site directories to keep in step here.
  (run (list "mkdir" "-p" "/srv/http") #:sudo? #t)
  ;; A pipe into a privileged `tee' has no argv spelling.
  ($ '("echo \"Hello World! (from wolk-jjba)\" | sudo tee /srv/http/index.html"))
  (run (list (pulled-guix) "system" "reconfigure" "-L" "./src"
             "config.scm" "--fallback")
       #:sudo? #t))

(define (joe-reconfigure)
  "Pull updates and reconfigure the Guix Home environment for user 'joe'."
  (require-checkout)
  (run (list "git" "fetch" "--all") #:sudo? #t #:allow-failure? #t)
  (run (list "git" "pull") #:sudo? #t #:allow-failure? #t)
  (run (list (pulled-guix) "home" "reconfigure" "-L" "./src"
             "home/joe.scm" "--fallback")))

(define (full-rebuild)
  "Orchestrate a sequential rebuild of both Guix System and Guix Home profiles."
  (system-reconfigure)
  (joe-reconfigure))

(define (sr)
  "Alias for system-reconfigure."
  (system-reconfigure))

(define (jr)
  "Alias for joe-reconfigure."
  (joe-reconfigure))

(define (fr)
  "Alias for full-rebuild."
  (full-rebuild))

;; ====== Agent skills ======

;; AGENTS.md is generated, never edited by hand.  The section has two halves:
;; the data below, which is this project's, and the task itself, which is not.
;; Another repository copies the whole section and replaces the data - the
;; header, the pinned skills (repository, commit, path, licence) and the
;; practices - and `maak agents' writes its own AGENTS.md.  Regeneration is
;; deterministic: the same pins and the same text produce the same file, byte
;; for byte, and it needs nothing but curl.  The skill URLs assume GitHub, so a
;; skill hosted elsewhere needs a URL of its own.

(define ponytail-commit
  "96608e078b2d5ea607c5c3b8b5a54d1c1fba6846")

(define tdd-commit
  "22f0b463e7a5e579904dd6211a520321035526f7")

;; Name, repository, commit, the path the repository keeps the skill at and the
;; licence.  A skill arrives whole: trimming it means scanning for headings, and
;; such a scan cannot tell a heading from a `##' line inside a code fence.
(define agent-skills
  (list (list "ponytail"
              "DietrichGebert/ponytail"
              ponytail-commit
              "skills/ponytail/SKILL.md"
              "MIT")
        (list "test-driven-development"
              "obra/superpowers"
              tdd-commit
              "skills/test-driven-development/SKILL.md"
              "MIT")))

(define agent-skills-dir
  "reports/agent-skills")

(define agents-header
  "# AGENTS.md

Generated by `maak agents` from the pinned skills and the practices in
`maak.scm`; edit that task, never this file.  The pins and the text are the whole
input, so regenerating gives the same document.  The repository's own rules win
over general advice, and the narrowest rule here wins over the broadest.
")

;; Practices this project keeps.  They are short on purpose: a rule a reader
;; checks in a second is a rule that gets followed.  The pinned skills are the
;; long form of the same habits.
(define agent-practices
  (list
   "## Documentation

- Every user-visible change reaches the documentation: the page that owns the
  feature, the manual page for a flag or an environment variable, and the
  release notes under the unreleased heading.
- Keep the table of contents in step with the headings.  A section with no entry
  is a section nobody finds.
- The guide is Org: one `*` heading per page, `**` for sections, `#+TITLE` and
  `#+EMAIL` at the top, a `CUSTOM_ID` on anything linked from elsewhere, and
  `file:` links between pages.
- Explain why and when, never what: the code already says what.  A docstring's
  first line works as a summary on its own.
- Spell an identifier the way the code spells it - the exact name, not a
  description of it.
- An example must run as written, copied from a real invocation.
- No promises about the future and no changelog in the guide; history lives in
  the release notes.
"
   "## Security

- No secrets in the tree.  Tokens, keys and passwords arrive through the
  environment, and no recipe, workflow or example embeds one.
- Validate at the edge: anything from a file, a report, a path or a subprocess
  is untrusted until it has been checked.
- Never build a shell string out of data.  Tasks pass argument lists, and Guile
  calls `(system \"program\" \"arg\")` or `open-pipe*`, never a command
  assembled with `string-append`.
- Do not `eval` or `read` input you did not write; parse with `(json)` or a
  reader built for the format.
- Escape what leaves the process: a name that came from input is escaped when
  it is written to XML, HTML or a data file.
- Fail closed.  A file that cannot be read is an error, not an empty result.
- Input never chooses the path of a written file; writes stay inside the
  directory reserved for them.
- A dependency is a security decision: it must be needed, MIT compatible and
  pinned.
- Report a vulnerability privately, not in a public issue.
"
   "## Performance

- Measure first.  A before and after belongs in the benchmark, and a speedup
  claimed without a number is not a speedup.
- Prefer not doing the work: cache it, skip it, batch it, or delete the call,
  before making the call faster.
- Then the algorithm, then the data structure (hash table, vector), then the
  micro-optimisation.  In that order, for that reason.
- Guile specifics: keep module resolution and long `assoc` chains out of loops,
  use `#:declarative?` modules and compiled `.go` files at startup, and reach
  for `statprof` instead of guessing where the time goes.
- A shortcut that buys speed costs clarity; it gets a measurement and a
  `shortcut:` comment saying what it costs and when to revisit it.
- Coverage instrumentation is slow by design: iterate without it, and measure
  before finishing.
"
   "## Architecture decisions

- A decision that is expensive to reverse gets a short record: the context, the
  decision, the consequences, and the alternatives that lost.  A small decision
  belongs in the commit body instead.
- Two paragraphs beat a design document; record the choice while it is still a
  choice, not after it has become a fact.
- An accepted record is not rewritten.  Supersede it with a new one and link the
  two directions.
- The record lives next to its subject: the documentation for anything a user
  would notice, the release notes for the release-level result.
- Changes to the public API, a file format, the pipeline or the licence get this
  treatment at a minimum in the commit body.
"
   "## Semantic versioning

- The project follows SemVer 2.0.0 for its public API: the exported functions,
  the CLI flags and environment variables, and the shape of its file formats.
- A breaking change bumps MAJOR, a new feature MINOR, a fix PATCH.  A new export
  is MINOR; removing or changing one is MAJOR.
- One version string, named everywhere it appears: the source, the build
  recipes, the manual page and the packaging.
- A release is a dated release-notes section, an annotated `vX.Y.Z` tag on the
  release commit, and a packaging checksum updated afterwards from the published
  archive.
"
   "## Conventional commits

- `type(scope): summary`, imperative, lower case, no full stop, about seventy
  characters.
- Types in use: `feat`, `fix`, `perf`, `refactor`, `test`, `docs`, `build`, `ci`,
  `chore`.  A `!` after the type or a `BREAKING CHANGE:` footer marks a MAJOR
  change, and says what breaks.
- The subject says what changed.  The body says why, and what was rejected.
- One logical change per commit: a refactor and a fix travel apart, so either
  can be reverted alone.
- Run the full validation task before committing, and never commit a red suite
  without saying so in the message.
- Reference the issue in the footer - `Closes #12` - not in the subject.
"
   "## Functional programming and immutability

- Pure functions in the core, effects at the edges.  Whatever touches the file
  system or the clock sits at the edge; the core does not.
- Prefer `let` and new values to `set!`.  Build results with `map`, `filter`,
  `fold` and named `let`, not with index loops that push into a list.
- A record is a value: construct a new one instead of mutating a shared one, and
  pass configuration as arguments or parameters rather than as globals.
- Handle an exception at the boundary: catch it there, turn it into a result
  record, and let the caller decide what it means.
- A function that both computes and prints is two functions.
- Temporary effects - a changed directory, a bound environment variable - go
  through `dynamic-wind`.
- Prefer the expression style: `if` and `cond` that return a value, not a branch
  that assigns one.
"
   "## Do not reinvent the wheel

- Guile's standard library first: `(ice-9 ...)` for the runtime, `(srfi srfi-1)`
  for lists, `(srfi srfi-9)` for records, `(srfi srfi-13)` for strings, `(json)`
  for JSON.  The project already depends on all of them.
- Then this codebase: read the existing modules before writing a helper, and use
  the one that is nearly right instead of adding a second one.
- A new dependency needs a reason the standard library cannot meet, a licence
  the project can carry, and a paragraph in the commit body.
- Prefer deleting a special case to writing code that handles it.
- The best diff removes lines and keeps the behaviour; the second best is a
  small diff that is obvious a year later.
"))

(define (slurp path)
  "Return the whole of @var{path} as a string."
  (call-with-input-file path
    (lambda (port)
      (let loop ((lines '())
                 (line (read-line port)))
        (if (eof-object? line)
            (string-concatenate-reverse lines)
            (loop (cons (string-append line "\n") lines)
                  (read-line port)))))))

(define (fetch-skill name repository commit path)
  "Download one skill pinned at @var{commit}, into the reports tree.

  Returns the skill's text."
  (let ((target (~ "~a/~a.md" agent-skills-dir name))
        (url (~ "https://raw.githubusercontent.com/~a/~a/~a"
                repository commit path)))
    (run (list "curl" "--fail" "--silent" "--show-error" "--location"
               "--output" target url)
         #:verbose? #t)
    (slurp target)))

(define (agents)
  "Regenerate AGENTS.md from the pinned skills and the practices."
  (run (list "mkdir" "-p" agent-skills-dir))
  ;; Every download happens before the file is opened, so a fetch that fails
  ;; leaves the previous AGENTS.md in place rather than a half-written one.
  (let ((skills (map (lambda (skill)
                       (append skill
                               (list (fetch-skill (list-ref skill 0)
                                                  (list-ref skill 1)
                                                  (list-ref skill 2)
                                                  (list-ref skill 3)))))
                     agent-skills)))
    (call-with-output-file "AGENTS.md"
      (lambda (port)
        (display agents-header port)
        (for-each (lambda (skill)
                    (format port
                            "~%## ~a~%~%`~a` at `~a`, `~a`, ~a licensed.~%~%"
                            (list-ref skill 0)
                            (list-ref skill 1)
                            (list-ref skill 2)
                            (list-ref skill 3)
                            (list-ref skill 4))
                    (display (list-ref skill 5) port))
                  skills)
        (for-each (lambda (practice)
                    (newline port)
                    (display practice port))
                  agent-practices)))))

;; ====== Releases ======
;;
;; One ritual, the same in every repository that keeps this block:
;;
;;   maak version        the version this checkout would be released as
;;   maak version-check  do the files that name the version name the same one?
;;   maak sync-version   write the version source's version into its copies
;;   maak release [X.Y.Z] [NOTES]
;;                       the whole ritual: the copies, the notes, the gate, the
;;                       commit, the tag, the push, and the release on the forge
;;
;; The version is written by hand once, in the version source.  Every other
;; place that cannot read it carries a copy, found by a regular expression
;; rather than by a line number, and only the captured span is ever rewritten,
;; so each file keeps its own wording, quoting and alignment.  A pattern that
;; stops matching is reported instead of silently checking nothing.
;;
;; The tasks are `version', `version-check', `sync-version' and `release'; the
;; procedures they are made of are hidden from the listings.

;; ---- What this repository calls things ------------------------------------

(define package-name "wolk-jjba")

;; The file the version is written by hand in, and the pattern that finds it
;; there -- the first group is the version.  #f when the repository keeps no
;; version of its own; then the newest tag is the version and `maak release
;; X.Y.Z' is how it moves.
(define version-source #f)
(define version-source-pattern
  "")

;; Every other file that carries the version, and the pattern that finds it
;; there.  The first group of each pattern is the version.
(define version-copies
  '())

;; The file the release notes are kept in, the level its release headings are
;; written at, and the heading its notes sit under.  #f when the repository
;; keeps no notes of its own.
(define changelog-file #f)
(define changelog-level "*")

;; The Debian changelog and the distribution recipe whose %changelog is a list
;; of releases.  #f where the repository has neither.
(define debian-changelog-file #f)
(define spec-file #f)

;; What has to pass before the release commit is made, as tasks of this file.
(define release-gate '("test"))

;; #t when the tag workflow publishes the release itself, with the artefacts
;; that repository ships; #f when `maak release' opens it on the forge.
(define release-by-workflow? #f)

;; Files whose *name* carries the version -- a badge that shows it, a formula
;; that is matched by it -- are listed here as the directory they live in and
;; the prefix their name carries, and `sync-version' renames them: rewriting the
;; references without renaming the file would leave a link to nothing.
(define version-paths '())

;; A file that records the version and has to be regenerated rather than
;; written -- a lock file naming the package's own version -- is refreshed by
;; this command once the copies are written.  `()' where there is none.
(define version-refresh '())

;; The library's own helpers, bound under names of this block's making: a
;; repository is free to name a task `run' or `git', and such a task would
;; otherwise be what this ritual called.
(define release-run (@ (maak maak) run))
(define release-capture (@ (maak maak) capture))
(define release-read (@ (maak maak) read-file))
(define release-write (@ (maak maak) write-file))
(define release-move (@ (maak maak) mv))
(define release-git (@ (maak maak) git))
(define release-git-output (@ (maak maak) git-output))
(define release-git-tags (@ (maak maak) git-tags))
(define release-git-tag (@ (maak maak) git-tag))
(define release-git-describe-tag (@ (maak maak) git-describe-tag))
(define release-git-dirty? (@ (maak maak) git-dirty?))

;; ---- Reading and writing the version --------------------------------------

(define (release-text file)
  "Return the whole of FILE, or #f when the checkout does not keep it."
  (and file (file-exists? file) (release-read file)))

(define (release-match pattern text)
  "Return the version PATTERN finds in TEXT, or #f."
  (let ((found (and text (string-match pattern text))))
    (and found (match:substring found 1))))

(define (release-rewrite pattern text version)
  "Return TEXT with the span PATTERN captures replaced by VERSION."
  (regexp-substitute/global
   #f pattern text 'pre
   (lambda (match)
     (regexp-substitute/global #f "[0-9]+\\.[0-9]+\\.[0-9]+"
                               (match:substring match 0)
                               'pre version 'post))
   'post))

(define (release-version)
  "Return the version this checkout would be released as.

The version source answers, and a repository that keeps none is released as
the newest tag says."
  (or (release-match version-source-pattern (release-text version-source))
      (let ((tag (release-git-describe-tag)))
        (if (and tag (not (string=? tag "")))
            (let ((bare (if (string-prefix? "v" tag)
                            (substring tag 1)
                            tag)))
              (if (release-match "([0-9]+\\.[0-9]+\\.[0-9]+)" bare)
                  (release-match "([0-9]+\\.[0-9]+\\.[0-9]+)" bare)
                  (task-error "release: the newest tag (~a) names no version"
                              #:args (list tag)
                              #:hint "Name the version source, or tag a version.")))
            (task-error "release: this checkout names no version"
                        #:hint "Write one in the version source, or tag one.")))))

(define (release-disagreements version)
  "Return the copies that do not say VERSION, as (FILE . WHAT IT SAYS)."
  (let loop ((sites version-copies) (found '()))
    (if (null? sites)
        (reverse found)
        (let* ((site (car sites))
               (file (car site))
               (text (release-text file))
               (said (release-match (cdr site) text)))
          (cond ((not text)
                 (loop (cdr sites)
                       (cons (cons file "is not in the working tree") found)))
                ((not said)
                 (loop (cdr sites)
                       (cons (cons file "has no version this task can find")
                             found)))
                ((string=? said version) (loop (cdr sites) found))
                (else (loop (cdr sites) (cons (cons file said) found))))))))

(define (release-rename-in dir prefix names version)
  "Rename the NAMES under DIR that carry PREFIX and another version."
  (let loop ((names names) (renamed '()))
    (if (null? names)
        renamed
        (let* ((name (car names))
               (wanted (~ "^~a([0-9]+\\.[0-9]+\\.[0-9]+)" (regexp-quote prefix)))
               (found (string-match wanted name)))
          (if (and found (not (string=? (match:substring found 1) version)))
              (let* ((start (match:start found 1))
                     (end (match:end found 1))
                     (target (~ "~a~a~a"
                                (substring name 0 start)
                                version
                                (substring name end))))
                (release-move (~ "~a/~a" dir name) (~ "~a/~a" dir target))
                (loop (cdr names)
                      (cons (cons (~ "~a/~a" dir name) (~ "~a/~a" dir target))
                            renamed)))
              (loop (cdr names) renamed))))))

(define (release-rename! version)
  "Rename every file whose name carries another version, and return the pairs.

A missing directory is not an error: a project that keeps no badge keeps no
directory either, and a checkout is allowed to be a source tarball."
  (let loop ((places version-paths) (renamed '()))
    (if (null? places)
        (reverse renamed)
        (let* ((place (car places))
               (dir (car place))
               (prefix (cdr place))
               (names (if (file-exists? dir)
                          (string-split
                           (string-trim-both (release-capture (~ "ls -1 ~a" dir)))
                           #\newline)
                          '())))
          (loop (cdr places)
                (append (reverse (release-rename-in dir prefix names version))
                        renamed))))))

(define (release-stale-names version)
  "Return the files whose name carries a version other than VERSION."
  (let loop ((places version-paths) (stale '()))
    (if (null? places)
        (reverse stale)
        (let* ((place (car places))
               (dir (car place))
               (prefix (cdr place))
               (names (if (file-exists? dir)
                          (string-split
                           (string-trim-both (release-capture (~ "ls -1 ~a" dir)))
                           #\newline)
                          '())))
          (loop (cdr places)
                (append (reverse
                         (release-stale-in dir prefix names version))
                        stale))))))

(define (release-stale-in dir prefix names version)
  "Return the NAMES under DIR whose PREFIX is followed by another version."
  (let loop ((names names) (stale '()))
    (if (null? names)
        stale
        (let* ((name (car names))
               (wanted (~ "^~a([0-9]+\\.[0-9]+\\.[0-9]+)" (regexp-quote prefix)))
               (found (string-match wanted name)))
          (if (and found
                   (not (string=? (match:substring found 1) version)))
              (loop (cdr names) (cons (~ "~a/~a" dir name) stale))
              (loop (cdr names) stale))))))

(define (release-sync! version)
  "Write VERSION into every copy, and return the files that changed."
  (let loop ((sites version-copies) (changed '()))
    (if (null? sites)
        (reverse changed)
        (let* ((site (car sites))
               (file (car site))
               (text (release-text file)))
          (if (not text)
              (loop (cdr sites) changed)
              (let ((rewritten (release-rewrite (cdr site) text version)))
                (if (string=? text rewritten)
                    (loop (cdr sites) changed)
                    (begin
                      (release-write file rewritten)
                      (loop (cdr sites) (cons file changed))))))))))

;; ---- The words a release carries ------------------------------------------

(define (release-refresh!)
  "Regenerate the files that record the version rather than carry a copy."
  (unless (null? version-refresh)
    (release-run version-refresh #:verbose? #t)))

(define (release-indent text)
  "Return TEXT as the body of an Org bullet, its later lines indented."
  (let ((lines (string-split (string-trim-both text) #\newline)))
    (string-join
     (cons (car lines) (map (lambda (line) (~ "  ~a" line)) (cdr lines)))
     "\n")))

(define (release-day) (string-trim-both (release-capture "date +%Y-%m-%d")))

(define (release-stamp) (string-trim-both (release-capture "date -R")))

(define (release-maintainer)
  "Return the name and address a changelog entry is signed with."
  (~ "~a <~a>"
     (string-trim-both (release-git-output (list "config" "user.name")))
     (string-trim-both (release-git-output (list "config" "user.email")))))

(define (release-changelog-heading text)
  "Return the match of the first release heading in TEXT, or #f.

A release heading is `** v1.2.3' -- the level this file says its releases are
written at, and a version that may carry the `v' the file gives it.  It is
found by walking the matches rather than by anchoring with `^', which this
regexp engine reads as the start of the whole string rather than of a line."
  (let ((pattern (~ "~a(v?)([0-9]+\\.[0-9]+\\.[0-9]+)"
                    (regexp-quote (string-append changelog-level " ")))))
    (let loop ((offset 0))
      (let ((found (string-match pattern text offset)))
        (cond ((not found) #f)
              ((or (= (match:start found) 0)
                   (char=? (string-ref text (1- (match:start found))) #\newline))
               found)
              (else (loop (+ 1 (match:start found)))))))))

(define (release-changelog! version notes)
  "Write the entry for VERSION into the changelog, where the releases begin.

Returns the file when it changed, and #f when the repository keeps no notes or
the entry was already there."
  (let ((text (release-text changelog-file)))
    (if (not text)
        #f
        (let* ((heading (release-changelog-heading text))
               (prefix (if heading (match:substring heading 1) ""))
               (wanted (~ "~a ~a~a" changelog-level prefix version))
               (entry (~ "~a ~a~a (~a)\n\n~a* Changed\n\n- ~a\n\n"
                         changelog-level prefix version (release-day)
                         changelog-level (release-indent notes))))
          (if (string-contains text wanted)
              #f
              (if heading
                  (begin
                    (release-write changelog-file
                                   (~ "~a~a~a"
                                      (substring text 0 (match:start heading))
                                      entry
                                      (substring text (match:start heading))))
                    changelog-file)
                  (task-error "release: ~a has no release heading this task can find"
                              #:args (list changelog-file)
                              #:hint "Write one as (** v0.0.1 (2026-01-01)).")))))))

(define (release-debian! version notes)
  "Write the Debian changelog entry for VERSION, signed and dated today."
  (let ((text (release-text debian-changelog-file)))
    (and text
         (let* ((package (or (release-match "^(\\S+) \\(" text) package-name))
                (entry (~ "~a (~a-1) unstable; urgency=medium\n\n  * ~a\n\n -- ~a  ~a\n\n"
                          package version (release-indent notes)
                          (release-maintainer) (release-stamp))))
           (release-write debian-changelog-file (~ "~a~a" entry text))
           debian-changelog-file))))

(define (release-spec! version notes)
  "Write the %changelog entry for VERSION into the distribution recipe."
  (let ((text (release-text spec-file))
        ;; The recipe's dates are read in the C locale whatever the machine
        ;; says, so `rpm -q --changelog' reads the same everywhere.
        (stamp (string-trim-both (release-capture "LC_ALL=C date +'%a %b %d %Y'"))))
    (and text (string-contains text "%changelog")
         (let* ((at (+ (string-contains text "%changelog")
                       (string-length "%changelog")))
                (entry (~ "\n* ~a ~a - ~a\n- ~a"
                          stamp (release-maintainer) version
                          (release-indent notes))))
           (release-write spec-file (~ "~a~a~a"
                                    (substring text 0 at)
                                    entry
                                    (substring text at)))
           spec-file))))

(define (release-notes-text version notes)
  "Return the release notes for VERSION, read from a file when NOTES names one."
  (let ((notes (and notes (string-trim-both notes))))
    (cond ((not notes) "A version bump; nothing else changed.")
          ((file-exists? notes) (string-trim-both (read-file notes)))
          (else notes))))

(define (release-body version notes)
  "Return the body the release is published with.

A repository that keeps no notes file has none to point at, so the sentence
says what that checkout does instead of describing one it does not have."
  (~ "## Changed\n\n- ~a\n\n## Notes\n\n~a ~a: ~a\n"
     (release-indent notes) package-name version
     (if changelog-file
         "the notes are the changelog's, and the tag is on the commit that wrote them."
         "no tracked file carries the version, so the tag is the version and this release is its record.")))

;; ---- The gate, the commit, the tag, the push, the release -----------------

(define (release-gate!)
  "Run every task the release has to pass, in the order they are named."
  (for-each (lambda (task) (release-run (list "maak" task) #:verbose? #t))
            release-gate))

(define (release-commit! version notes)
  "Commit the release VERSION, and return what was committed.

A repository whose version lives in the tag has nothing to write into the tree,
and the release commit is still the record the tag points at, so it is allowed
to be empty."
  (let ((message (~ "chore: Release v~a\n\nWrite ~a into the files that carry the version, and the notes\nthat say what the release is.\n\n~a"
                    version version notes)))
    (release-git (list "commit" "--allow-empty" "--all" "-m" message) #:verbose? #t)
    message))

(define (release-tag! version)
  "Tag the release commit, and return the tag."
  (let ((tag (~ "v~a" version)))
    (if (member tag (release-git-tags))
        (task-error "release: ~a is already a tag; bump the version first"
                    #:args (list tag)
                    #:hint "Write the next version into the version source.")
        (begin
          (release-git-tag tag #:message (~ "~a ~a" package-name version))
          tag))))

(define (release-publish! version notes)
  "Push the release, and open it on the forge unless the tag workflow does."
  (let* ((tag (~ "v~a" version))
         (branch (string-trim-both
                  (release-git-output (list "rev-parse" "--abbrev-ref" "HEAD")))))
    (release-git (list "push" "origin" branch) #:verbose? #t)
    (release-git (list "push" "origin" tag) #:verbose? #t)
    (if release-by-workflow?
        (log-info "Tagged ~a; the tag workflow publishes the release." tag)
        (begin
          (release-run (list "gh" "release" "create" tag
                     "--title" (~ "~a ~a" package-name version)
                     "--notes" (release-body version notes))
               #:verbose? #t)
          (log-info "Released ~a ~a." package-name version)))))

;; ---- The tasks ------------------------------------------------------------

(define (version)
  "Print the version this checkout would be released as."
  (log-info "~a ~a" package-name (release-version)))

(define (version-check)
  "Check that every file that names the version names the same one.

This is the reading half of `sync-version', and what a pipeline runs: a copy
that drifted is a release that would ship two answers to what it is."
  (let* ((version (release-version))
         (wrong (append (release-disagreements version)
                        (map (lambda (file)
                               (cons file "is named for another version"))
                             (release-stale-names version)))))
    (if (null? wrong)
        (log-info "Every file that names the version says ~a~a."
                  version
                  (if (null? version-copies)
                      ""
                      (~ " (~a file~a)"
                         (length version-copies)
                         (if (= 1 (length version-copies)) "" "s"))))
        (begin
          (for-each (lambda (each)
                      (log-error "~a says ~a" (car each) (cdr each)))
                    wrong)
          (task-error "version-check: ~a file(s) disagree with ~a"
                      #:args (list (length wrong) version)
                      #:hint "Run `maak sync-version' to write the copies.")))))

(define (sync-version)
  "Write the version source's version into every file that carries a copy."
  (let* ((version (release-version))
         (changed (release-sync! version))
         (renamed (begin (release-refresh!) (release-rename! version))))
    (when (null? changed)
      (log-info "Every copy already says ~a." version))
    (for-each (lambda (file) (log-info "Wrote ~a into ~a." version file))
              changed)
    (for-each (lambda (pair)
                (log-info "Renamed ~a to ~a." (car pair) (cdr pair)))
              renamed)))

(define* (release #:optional version notes)
  "Cut a release: the copies, the notes, the gate, the commit, the tag, the push.

With VERSION, the version moves to it first -- written into the version source
-- and without one the version already written is released.  NOTES is what the
release says about itself: a sentence, or the name of a file that holds it.
They go into the changelog, the Debian changelog, the distribution recipe, and
the release on the forge.

The worktree has to be clean before this runs, so that the release commit is
the release and not everything a reader had in progress.  A version whose tag
already exists is refused rather than retagged, and a release whose gate fails
is not committed at all."
  (when (release-git-dirty?)
    (task-error "release: the worktree is not clean"
                #:hint "Commit or stash what is in progress, then run it again."))
  (let* ((version (if version
                      (begin
                        (unless (release-match "^([0-9]+\\.[0-9]+\\.[0-9]+)$" version)
                          (task-error "release: ~a does not look like a version"
                                      #:args (list version)
                                      #:hint "Name one as X.Y.Z."))
                        (when version-source
                          (let ((text (release-text version-source)))
                            (unless text
                              (task-error "release: no ~a in the working tree"
                                          #:args (list version-source)))
                            (release-write version-source
                                        (release-rewrite version-source-pattern
                                                         text version))))
                        version)
                      (release-version)))
         (tag (~ "v~a" version))
         (notes (release-notes-text version notes)))
    (when (member tag (release-git-tags))
      (task-error "release: ~a is already a tag; bump the version first"
                  #:args (list tag)
                  #:hint "Run `maak release X.Y.Z' with the next version."))
    (log-info "Releasing ~a ~a." package-name version)
    (release-sync! version)
    (release-refresh!)
    (release-rename! version)
    (release-changelog! version notes)
    (release-debian! version notes)
    (release-spec! version notes)
    (let ((wrong (release-disagreements version)))
      (unless (null? wrong)
        (for-each (lambda (each) (log-error "~a says ~a" (car each) (cdr each)))
                  wrong)
        (task-error "release: the copies do not agree on ~a" #:args (list version))))
    (release-gate!)
    (release-commit! version notes)
    (release-tag! version)
    (release-publish! version notes)))

;; The procedures above are what the tasks are made of, not tasks of their own:
;; the module's export list names the four tasks a project runs, and maak reads
;; the task list from it.
