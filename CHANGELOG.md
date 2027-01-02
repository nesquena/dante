# Changelog

## Unreleased

- Fixed: a daemon starts when `$stdout` or `$stderr` is a `StringIO` in the program that starts it, as in a test that
  captures output (minitest's `capture_io`, RSpec's `output` matcher). Since 0.3.0 the start returned false, with
  nothing in the log. What the daemon prints goes to its log file, as in any other start. (#52, @nesquena)
- Fixed: what a program printed before it replaced `$stdout` is no longer printed a second time when it starts a
  daemon with its output going to a pipe or a file. (#52, @nesquena)
- Docs: the README's restart example now passes `:log_path`, like its start example. Without it, the new daemon logs
  to `/var/log/<name>.log`, and a user who can't write there is left with no daemon running. (#52, @nesquena)

## 0.4.3 (2026-12-31)

Changes since 0.4.2:

- Fixed: with a log file, what the program prints to `$stderr` is written to the log at once, as what it prints to
  `$stdout` already was. It was held back until the program exited or printed enough to fill a buffer, and lost if
  the program was killed with SIGKILL. A write that fails, on a full disk for example, now raises at the
  `$stderr.puts` that made it, as with `$stdout`: rescue it there if the program should carry on. (#46, @nesquena)
- Fixed: a message of dante's own that can't be written, to the log or to standard output, no longer keeps a program
  from starting or stopping. When the log's disk was full, a daemon couldn't start. A program that rescues errors in
  its main loop could keep running after TERM (`-k`, a restart), or INT with `:debug => false`, if the disk was full or
  the signal arrived while it was writing to the log. One that doesn't rescue them stopped with that error, and now
  exits with status 0, as in any other stop. (#49, @nesquena)
- Fixed: a restart no longer leaves nothing running when dante's messages can't be written to its output, on a full
  disk or to a closed pipe for example. They were held back in a buffer, and the error came once the old daemon had
  stopped. They are now written at once, and lost if they can't be. If what the program printed before the restart
  of a daemon can't be written, the error comes before the old one is stopped. A program run in the foreground with a
  log file now starts too when dante's message can't be written. (#51, @nesquena)

## 0.4.2 (2026-12-23)

Changes since 0.4.1:

- Fixed: a daemon can use a pid file made for it in a directory its user cannot write. Stopping (`-k`) or
  restarting it as that user, and a start whose daemon dies at once, now empty that pid file instead of raising
  `Errno::EACCES` and leaving the dead pid in it. (#44, @nesquena)

## 0.4.1 (2026-12-02)

Changes since 0.4.0:

- Fixed: when daemonizing with a pid file in a directory the daemon cannot write and no pid file exists there yet,
  the error reported is the original `Errno::EACCES` rather than `Errno::ENOENT` from the in-place fallback. (#37,
  @nesquena)
- Packaging: the gem now ships only `lib/`, `LICENSE`, `README.md` and `CHANGELOG.md` instead of every file in
  `git ls-files`, so test files, CI workflows and repository metadata are no longer in the gem. (#38,
  @nesquena)

## 0.4.0 (2026-11-01)

Changes since 0.3.0:

- Fixed: the daemon writes its pid file to a new file in the same directory and renames it into place, so a
  symlink or another file already at the pid file's path is replaced instead of written through, and a reader
  never sees a half-written pid file. The pid file now always belongs to the daemon's user, with mode 0666 less
  the umask; an existing pid file used to keep its owner and mode. In a directory the daemon's user cannot write
  (a pid file an init script created and handed to that user, say), it writes the existing pid file in place as
  before, except through a symlink. **What to do:** if another user's tool reads the pid file (a monitor such as
  god), start the daemon with a umask that leaves it readable (022 gives 0644). (#31, @nesquena)
- Fixed: stopping (`-k`, `stop`) and `daemon_running?` ignore a pid file that another user could have written to
  have the process it names stopped: a symlink, a file with other hard links, or a file owned by neither root, nor
  the user stopping, nor any of the uids the process runs as. A stop then keeps the pid file and returns false,
  saying "No <name> processes are running" for a symlink and why for the others (for one, "pid file X is owned by
  uid A but process P belongs to uid B; not stopping it"), and a start goes ahead and replaces the pid file. The owner is checked through `/proc` (Linux); elsewhere only symlinks and
  hard links are. **What to do:** nothing for pid files the daemon writes itself, including a daemon started with
  `sudo ... -u nobody` and stopped with `sudo ... -k`; a pid file written by another tool must be a plain file
  belonging to root or to the daemon's user. (#31, @nesquena)
- Fixed: the log file is no longer given mode 0644 at every start. An existing log file keeps its mode (through a
  symlinked log path, so does the file it points to), and a new one is created with mode 0644 less the umask:
  0644 with the usual umask of 022, 0640 with 027. **What to do:** for a log file other users can read under a
  stricter umask, create it with the mode you want before starting, or set the umask. (#31, @nesquena)
- New `:argv` option: `Dante::Runner.new(name, :argv => [...])`, `Dante.run(name, :argv => [...])` or
  `execute(:argv => [...])` parses the options in that array instead of `ARGV`, so dante can run inside a program
  that has options of its own (a test runner, for one) without failing on them; `:argv => []` parses nothing. The
  array is not changed. Without `:argv`, `ARGV` is parsed as before. Reported by @neomantic-zz in #4.
  (#33, @nesquena)
- Fixed: a daemon's standard input is now `/dev/null`. It stayed on the terminal or pipe it was started from, so a
  daemon reading stdin read the user's keystrokes, and a terminal or pty that started it never saw end-of-file
  while the daemon ran. (#30, @nesquena)
- Fixed: stopping (`-k`, `stop`) reads the pid file once, then signals and waits for that daemon, and removes the
  pid file only if it still names it. Two stops at once no longer fail with `Errno::ENOENT`; a new daemon that
  records its pid while an old one stops keeps its pid file, and `--force` no longer sends it SIGKILL. A pid file
  path containing `[`, `*` or `?` can now be stopped. The `-k` help text now says what it does: it stops the daemon
  in the pid file, and ignores its optional argument. (#30, @nesquena)
- Fixed: stopping checks whether the daemon has exited every 0.1 seconds instead of every second, so `-k` returns
  as soon as the daemon has stopped rather than after a second at least. It still waits up to 5 seconds (and 5
  more with `--force`). (#30, @nesquena)
- Fixed: `:kill => false` and `:restart => false` passed to `execute` are now off. Before, giving either key at
  all stopped the daemon (`:kill`) or stopped and restarted it (`:restart`), whatever its value. `:kill => nil`, as
  `-k` sets it, still stops. (#30, @nesquena)
- Fixed: `:daemonize => false` with a `:log_path` now writes the output to the log file, as leaving `:daemonize`
  out does; before, the log path was ignored. (#30, @nesquena)
- Fixed: `Runner#restart` starts the service as a daemon when `:daemonize` is set, as `execute` does; it used to
  run it in the foreground, in the calling process. **What to do:** to keep running the service in the calling
  process, call `restart` on a runner without `:daemonize`. (#30, @nesquena)
- For subclasses of `Dante::Runner`: `stop` now reads the pid file and checks the process itself instead of calling
  `daemon_running?` and `daemon_stopped?`, and the protected `kill_pid` and `wait_for_stop` now take the pid first
  (`kill_pid(pid, k, sig)`, `wait_for_stop(pid, signalled)`). (#30, @nesquena)
- Documentation: the README's `-u nobody -G nogroup` example now gives pid and log paths that user can write (with
  the defaults, the daemon failed to start), says what `-k` and `-f`/`--force` do, lists all the options, and adds
  the requirements (MRI on Unix, for `fork`), running under systemd, and log rotation with `copytruncate` (SIGHUP
  stops the daemon). (#30, @nesquena)
- The gemspec links the source code, this changelog and the issue tracker (shown on rubygems.org), and sets
  `rubygems_mfa_required`, so pushes of the gem to rubygems.org now require MFA. (#30, @nesquena)

## 0.3.0 (2026-10-31)

Changes since 0.2.0:

- **Ruby 2.7 or newer is now required** (the gemspec declares it). Stay on 0.2.0 for older Rubies. (#21, @nesquena)
- **New `-f`/`--force` option** (`:force => true`): when a stop's SIGTERM does not stop the daemon within 5 seconds,
  dante sends SIGKILL. (#13, @hayesgm)
- **Changed: stopping keeps the pid file until the daemon has stopped.** `-k`/`stop` used to delete the pid file
  before signalling; it now deletes it only once the daemon has exited, and keeps it (and says "Failed to kill
  daemonized process") when the daemon survives. The log line is now "Sent SIGTERM to PID: ..." instead of
  "Stopped PID: ...": update anything that matches the old text. (#13, @hayesgm)
- **Changed: user and group switching as root** (`-u`, `-G`, `:user`, `:group`). Everything is looked up before
  anything changes. `-u` now takes the user's primary group (or the `-G` group) and the user's own supplementary
  groups; before, the daemon kept gid 0 and root's supplementary groups. `-G` alone leaves only that group. If your
  daemon relied on root's groups, add the user to the groups it needs or pass `-G`. Where root may not change its
  groups (a restricted capability set, or a user namespace that denies setgroups), `-u` now fails at startup with
  `Errno::EPERM`, as `su` does. A non-root process changes only what it was given, as before. (#22, @nesquena)
- **Changed: the daemon keeps the caller's umask** instead of setting it to 0000, so new files are 644 and
  directories 755 under umask 022 (they were 666 and 777). If the daemon must create world-writable files, set
  `File.umask` in the startup block. The log file stays 0644. (#22, @nesquena)
- **Changed: a daemon now counts as started only if it is still running 1 second after it was forked**, so
  `-d` takes up to a second longer. A daemon that exits at once (its startup block raised, or returned) is now
  reported as "Daemonized process couldn't be started", `daemonize` returns false, and the pid file it left is
  removed; before, it could be reported as started, and its stale pid stayed in the pid file. The exit status of
  your executable doesn't change (dante doesn't set it): to act on a failed start, check what `execute` returns.
  (#24, @nesquena)
- **Changed: the process between the caller and the daemon no longer runs the program's `at_exit` handlers**; it
  leaves with `exit!`, as Ruby's `Process.daemon` does. They used to run in the two intermediate processes right
  after the fork, so a cleanup handler (stripe-ruby-mock's `kill_server`, say) ran there too. Handlers still run in
  the caller and in the daemon; nothing to do unless you relied on that extra run. (#24, @nesquena)
- Fixed: output redirection when the standard streams are sockets (Spring, Zeus): output now goes to the log
  instead of raising `can't change access mode`. Reported by @antonfefilov in #20. (#22, @nesquena)
- Fixed: a pid file naming another user's process no longer crashes with `Errno::EPERM`: starting prints "Process
  is already started", and `-k` reports that it could not stop the process and keeps the pid file. (#22, @nesquena)
- Fixed: `-k` on another user's process gives up at once (in about 0.2 seconds) instead of waiting 5 seconds, or
  10 with `--force`, for a process it cannot signal. (#24, @nesquena)
- Fixed: an empty pid file (left by a crash between creating and writing it), or one holding 0 or a negative
  number, counts as no daemon. Before, starting refused with "Process is already started", and `-k` sent SIGTERM
  to its own process group, killing itself and the processes started alongside it. A number too large for a pid
  counts as no daemon too, where it raised `RangeError`. (#24, @nesquena)
- Fixed: daemonizing from a program that ignores SIGCHLD (`trap('CHLD', 'IGNORE')`) raised `Errno::ECHILD`; it now
  reports whether the daemon started. (#24, @nesquena)
- Fixed: INT and TERM are handled before the pid file is written, so a `-k` right after start goes through
  dante's handler. (#22, @nesquena)
- The gemspec now declares the MIT license and points its homepage at github.com/nesquena/dante, and the
  deprecated `rubyforge_project` setting is gone. (#27, @nesquena)
- Development: the test suite is reliable on current Ruby and minitest (mocha is no longer needed), `rake` runs
  it, and GitHub Actions runs it on Ruby 2.7 to 4.0. Reported by @balasankarc in #19. (#21, #23, @nesquena)

## 0.2.0 (2013-12-04)

- A `verify_options_hook` to validate options; daemon mode logs to `/var/log/<name>.log` by default; a log file
  given in the foreground is used. (#7, #9, #10, @rkatti)
- The daemonizing process reaps its child, leaving no zombie. (#5, @jonigata)

## 0.1.5 (2012-06-21)

- Fixes for `kill_pid`, `interrupt` and `log`. (@mckern)

## 0.1.4 (2012-06-20)

- Fixed user and group switching and log redirection; cleaner shutdown message. (#1, @mckern)

## 0.1.3 (2012-01-30)

- `-l`/`--log`: a log file for the daemon's output.

## 0.1.2 (2011-12-06)

- `daemon_running?` and `daemon_stopped?` are public.

## 0.1.1 (2011-12-06)

- Better handling of the debug option.

## 0.1.0 (2011-12-06)

- A more robust runner: stops and starts are checked, and `restart` is added.

## 0.0.4 (2011-11-30)

- Stopping sends INT instead of KILL. (@joshbuddy)

## 0.0.3 (2011-11-30)

- Cleaner process stopping.

## 0.0.2 (2011-11-28)

- Custom options (`with_options`), a custom banner, and options passed to the startup block.

## 0.0.1 (2011-11-21)

- First release.
