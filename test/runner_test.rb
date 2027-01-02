require 'stringio'
require 'timeout'
require File.expand_path('../test_helper', __FILE__)
require 'socket'

describe "dante runner" do

  describe "verify options fails" do
    it "should bubble up exception" do
      runner = Dante::Runner.new('test-process', {key1:"val2"}) {
        raise Exception.new("should not get here!!!")
      }

      runner.verify_options_hook = lambda { |opts|
        raise Exception.new("Look for this exception") if(opts[:key1] != "val1")
      }

      err = assert_raises(Exception) {
        runner.execute
      }

      assert_equal(err.message, "Look for this exception")
    end
  end

  describe "with no daemonize" do
    before do
      @process = TestingProcess.new('a', @tmpdir)
      @runner = Dante::Runner.new('test-process') { @process.run_a! }
      @stdout = capture_stdout { @runner.execute }
    end

    it "prints correct stdout" do
      assert_match(/Starting test-process/, @stdout)
    end

    it "starts successfully when executed" do
      @output = File.read(@process.tmp_path)
      assert_match(/Started/, @output)
    end
  end # no daemonize

  describe "with daemonize set to false and a log file" do
    it "writes its output to the log file" do
      logfile = tmp_path('dante-foreground.log')
      capture_stdout {
        pid = fork do
          Dante::Runner.new('test-process', :daemonize => false, :log_path => logfile) { puts "Started" }.execute
          exit!(0)
        end
        Process.wait(pid) }

      assert_equal "Started\n", (File.read(logfile) if File.exist?(logfile))
    end
  end # daemonize false

  describe "with no daemonize, stopped with a signal" do
    it "stops through its TERM handler" do
      started = tmp_path('started')
      status = nil
      output = capture_stdout {
        pid = fork { Dante::Runner.new('test-process') { File.write(started, ""); sleep 10; exit!(3) }.execute }
        wait_for_output(started)
        Process.kill('TERM', pid)
        status = Process.wait2(pid).last }

      assert_equal 0, status.exitstatus, status.inspect
      assert_match(/Trying to stop test-process/, output)
    end

    it "stops on TERM and INT when it can't write its message and the program rescues errors" do
      %w(TERM INT).each do |signal|
        started = tmp_path("started-#{signal}")
        pid = fork do
          Dante::Runner.new('test-process', :debug => false) { # with :debug, INT writes no message
            reader, writer = IO.pipe
            reader.close
            $stdout.reopen(writer) # writing to it raises Errno::EPIPE
            File.write(started, "")
            100.times { begin; sleep 0.1; rescue => e; end }
            exit!(3) }.execute
        end
        wait_for_output(started)
        Process.kill(signal, pid)
        status = Process.wait2(pid).last

        assert_equal 0, status.exitstatus, "#{signal}: #{status.inspect}"
      end
    end

    it "stops on TERM when its message can't be written from a signal handler and the program rescues errors" do
      started = tmp_path('started')
      pid = fork do
        Dante::Runner.new('test-process') {
          lock = Mutex.new # locking it in a signal handler raises ThreadError
          output = Object.new
          output.define_singleton_method(:write) { |*args| lock.synchronize { args.join.bytesize } }
          $stdout = output
          File.write(started, "")
          100.times { begin; sleep 0.1; rescue => e; end }
          exit!(3) }.execute
      end
      wait_for_output(started)
      Process.kill('TERM', pid)
      status = Process.wait2(pid).last

      assert_equal 0, status.exitstatus, status.inspect
    end
  end # stopped in the foreground

  describe "with daemonize flag" do
    before do
      @process = TestingProcess.new('b', @tmpdir)
      @pid_path = tmp_path('dante.pid')
      @run_options = { :daemonize => true, :pid_path => @pid_path, :port => 8080, :log_path => tmp_path('dante-daemon.log') }
      @runner = Dante::Runner.new('test-process-2', @run_options) { |opts|
        @process.run_b!(opts[:port]) }
      @stdout = capture_stdout { @runner.execute }
      wait_for_output(@process.tmp_path)
    end

    it "can properly handles aborts and starts / stops on INT" do
      refute_equal 0, @pid = daemon_pid(@pid_path)
      Process.kill "INT", @pid
      wait_for_exit(@pid)
      @output = File.read(@process.tmp_path)

      assert_match(/Started on 8080!!/, @output)
      assert_match(/Interrupt!!/, @output)
      assert_match(/Closing!!/, @output)
    end

    it "can properly handles aborts and starts / stops on TERM" do
      refute_equal 0, @pid = daemon_pid(@pid_path)
      Process.kill "TERM", @pid
      wait_for_exit(@pid)
      @output = File.read(@process.tmp_path)

      assert_match(/Started on 8080!!/, @output)
      assert_match(/Closing!!/, @output)
      refute_match(/Interrupt!!/, @output)
    end

    it "can be stopped with #stop, which removes the pid file" do
      refute_equal 0, @pid = daemon_pid(@pid_path)
      @stop_output = capture_stdout { @runner.stop }

      assert_match(/Daemonized process killed after term/, @stop_output)
      refute File.exist?(@pid_path), "pid file left behind after stop"
      assert_match(/Closing!!/, File.read(@process.tmp_path))
      refute_match(/Interrupt!!/, File.read(@process.tmp_path)) # stopped with TERM, not INT
    end
  end # daemonize

  describe "daemonize with block on sigterm" do
    before do
      @logfile = tmp_path('dante-logging.log')
      @pid_path = tmp_path('dante.pid')
      @process = TestingProcess.new('f1', @tmpdir)
      @run_options = { :daemonize => true, :pid_path => @pid_path, :log_path => @logfile }
      @runner = Dante::Runner.new('test-process-f1', @run_options) { |opts|
        @process.run_d! }
      @stdout = capture_stdout { @runner.execute }
      wait_for_output(@logfile, /The rescuer/)
    end

    it "cannot be stopped without force flag" do
      refute_equal 0, @pid = daemon_pid(@pid_path)
      @stop_output = capture_stdout { @runner.stop }
      @output = File.read(@logfile)

      assert_match(/Trying to stop test-process/, @output)
      assert_match(/Failed to kill daemonized process/, @stop_output)
      refute_match(/Daemonized process killed after kill/, @stop_output)
      assert File.exist?(@pid_path), "pid file removed although the daemon is still running"
    end
  end

  describe "daemonize with block on sigkill" do
    before do
      @logfile = tmp_path('dante-logging.log')
      @pid_path = tmp_path('dante.pid')
      @process = TestingProcess.new('f2', @tmpdir)
      @run_options = { :daemonize => true, :pid_path => @pid_path, :log_path => @logfile, force: true }
      @runner = Dante::Runner.new('test-process-f2', @run_options) { |opts|
        @process.run_d! }
      @stdout = capture_stdout { @runner.execute }
      wait_for_output(@logfile, /The rescuer/)
    end

    it "can be stopped with the force flag" do
      refute_equal 0, @pid = daemon_pid(@pid_path)
      @stop_output = capture_stdout { @runner.stop }
      @output = File.read(@logfile)

      assert_match(/Trying to stop test-process/, @output)
      assert_match(/Failed to kill daemonized process/, @stop_output)
      assert_match(/Daemonized process killed after kill/, @stop_output)
      refute File.exist?(@pid_path), "pid file left behind after a forced stop"
    end
  end

  describe "with daemonize flag and log file specified" do
    before do
      @logfile = tmp_path('dante-logging.log')
      @pid_path = tmp_path('dante.pid')
      @process = TestingProcess.new('c', @tmpdir)
      @run_options = { :daemonize => true, :pid_path => @pid_path, :port => 8081, :log_path => @logfile }
      @runner = Dante::Runner.new('test-process-2', @run_options) { |opts|
        @process.run_c!(opts[:port]) }
      @stdout = capture_stdout { @runner.execute }
      wait_for_output(@logfile, /Started on 8081!!/)
    end

    it "can properly handles log to file and aborts on INT" do
      refute_equal 0, @pid = daemon_pid(@pid_path)
      Process.kill "INT", @pid
      wait_for_exit(@pid)
      @output = File.read(@logfile)

      assert_match(/Started on 8081!!/, @output)
      assert_match(/Interrupt!!/, @output)
      assert_match(/Closing!!/, @output)
    end
  end

  describe "with daemonize flag and logging flag enabled, and debug flag disabled" do
    before do
      @logfile = tmp_path('dante-logging.log')
      @pid_path = tmp_path('dante.pid')
      @process = TestingProcess.new('c', @tmpdir)
      @run_options = { :daemonize => true, :pid_path => @pid_path, :port => 8081, :log_path => @logfile, :debug => false }
      @runner = Dante::Runner.new('test-process-2', @run_options) { |opts|
        @process.run_c!(opts[:port]) }
      @stdout = capture_stdout { @runner.execute }
      wait_for_output(@logfile, /Started on 8081!!/)
    end

    it "can properly handles log to file and aborts on INT" do
      refute_equal 0, @pid = daemon_pid(@pid_path)
      Process.kill "INT", @pid
      wait_for_exit(@pid)
      @output = File.read(@logfile)

      assert_match(/Started on 8081!!/, @output)
      assert_match(/Interrupt received/, @output)
      assert_match(/Closing!!/, @output)
    end
  end


  describe "with execute accepting block" do
    before do
      @process = TestingProcess.new('b', @tmpdir)
      @pid_path = tmp_path('dante.pid')
      @run_options = { :daemonize => true, :pid_path => @pid_path, :port => 8080, :log_path => tmp_path('dante-daemon.log') }
      @runner = Dante::Runner.new('test-process-2', @run_options)
      @stdout = capture_stdout { @runner.execute { |opts| @process.run_b!(opts[:port]) } }
      wait_for_output(@process.tmp_path)
    end

    it "can properly handles aborts and starts / stops on INT" do
      refute_equal 0, @pid = daemon_pid(@pid_path)
      Process.kill "INT", @pid
      wait_for_exit(@pid)
      @output = File.read(@process.tmp_path)

      assert_match(/Started on 8080!!/, @output)
      assert_match(/Interrupt!!/, @output)
      assert_match(/Closing!!/, @output)
    end
  end # execute with block

  describe "with daemonize flag, stopped while starting up" do
    before do
      # Holds the daemon at its "Starting" message, after its pid file is written and
      # before its startup block runs, and shows that it got there by creating @starting.
      # (It holds before writing the message, so the TERM below never lands mid-write.)
      starting = @starting = tmp_path('starting')
      slow_runner = Class.new(Dante::Runner) do
        define_method(:log) do |message|
          if message.start_with?("Starting")
            File.write(starting, "")
            sleep 10
          end
          super(message)
        end
      end
      @logfile = tmp_path('dante-starting.log')
      @pid_path = tmp_path('dante.pid')
      @runner = slow_runner.new('test-process', :daemonize => true, :pid_path => @pid_path, :log_path => @logfile) { sleep 100 }
      @stdout = capture_stdout { @runner.execute }
    end

    it "stops through its TERM handler once it has reported starting" do
      assert_match(/Daemon has started successfully/, @stdout)
      @pid = daemon_pid(@pid_path)
      wait_for_output(@starting)
      Process.kill "TERM", @pid
      wait_for_exit(@pid)

      assert_match(/Trying to stop test-process/, File.read(@logfile))
    end

    it "stops through its TERM handler as soon as its pid file names it" do
      signalled = tmp_path('signalled')
      eager_stop = Class.new(Dante::Runner) do
        define_method(:store_pid) do |pid|
          super(pid)
          File.write(signalled, pid.to_s)
          Process.kill('TERM', pid)
          sleep 10
        end
      end
      output = capture_stdout {
        eager_stop.new('test-process', :daemonize => true, :pid_path => tmp_path('eager.pid'), :log_path => @logfile) {
          sleep 100 }.execute
        wait_for_exit(daemon_pid(signalled)) }

      assert_match(/Trying to stop test-process/, output)
    end
  end # stopped while starting up

  describe "with daemonize flag and a umask" do
    before do
      @original_umask = File.umask(0027)
      @logfile = tmp_path('dante-umask.log')
      @pid_path = tmp_path('dante.pid')
      @created = tmp_path('created-by-daemon')
      created = @created
      @runner = Dante::Runner.new('test-process', :daemonize => true, :pid_path => @pid_path, :log_path => @logfile) {
        File.write(created, "x")
        sleep 100 }
      @stdout = capture_stdout { @runner.execute }
      wait_for_output(@created)
    end

    after do
      File.umask(@original_umask)
    end

    it "creates files with the umask of the process that started it" do
      assert_equal "640", "%o" % (File.stat(@created).mode & 0777)
    end

    it "creates the log file with mode 0644 less the umask" do
      assert_equal "640", "%o" % (File.stat(@logfile).mode & 0777)
    end
  end # umask

  describe "with daemonize flag and something at the pid file's path already" do
    before do
      @pid_path = tmp_path('dante.pid')
      @other = tmp_path('other-file')
      File.write(@other, "not a pid\n")
    end

    # Starts a daemon on @pid_path and returns its pid.
    def start_daemon
      started = tmp_path('started')
      capture_stdout {
        Dante::Runner.new('test-process', :daemonize => true, :pid_path => @pid_path, :log_path => tmp_path('dante.log')) {
          File.write(started, ""); sleep 100 }.execute }
      wait_for_output(started)
      daemon_pid(@pid_path)
    end

    it "replaces a symlink with the pid file instead of writing through it" do
      File.symlink(@other, @pid_path)
      pid = start_daemon

      refute File.symlink?(@pid_path), "the pid file is still a symlink"
      assert_equal "#{pid}\n", File.read(@pid_path)
      assert_equal "not a pid\n", File.read(@other)
      assert_empty Dir[File.join(@tmpdir, '*.tmp')], "temporary file left behind"
    end

    it "replaces a hard link to another file instead of writing into it" do
      File.link(@other, @pid_path)
      pid = start_daemon

      assert_equal "#{pid}\n", File.read(@pid_path)
      assert_equal "not a pid\n", File.read(@other)
    end
  end # pid file path taken

  describe "with daemonize flag and a pid file directory it cannot write" do
    before do
      skip "requires non-root (root can write to a 0555 directory)" if Process.euid == 0
      @dir = tmp_path('unwritable-pid-dir')
      Dir.mkdir(@dir, 0755)
      @pid_path = File.join(@dir, 'dante.pid')
    end

    after do
      File.chmod(0755, @dir) if @dir && File.exist?(@dir)
    end

    it "raises the original EACCES rather than ENOENT when no pid file exists" do
      File.chmod(0555, @dir)
      runner = Dante::Runner.new('test-process', :daemonize => true, :pid_path => @pid_path, :log_path => tmp_path('dante.log')) { sleep 100 }
      err = assert_raises(Errno::EACCES) { runner.send(:store_pid, Process.pid) }
      assert_nil err.cause

      lib = File.expand_path('../../lib', __FILE__)
      script = "p Dante::Runner.new('test-process', :daemonize => true, :pid_path => ARGV[0], :log_path => ARGV[1]) { sleep 30 }.execute"
      run = lambda { IO.popen([RbConfig.ruby, '-I', lib, '-rdante', '-e', script, @pid_path, tmp_path('dante.log')], :err => [:child, :out], &:read) }
      output = (defined?(Bundler) ? Bundler.with_unbundled_env(&run) : run.call).lines.grep_v(/: warning: /).join

      assert_match(/Daemonized process couldn't be started\nfalse\n\z/, output)
      assert_match(/Errno::EACCES/, output)
      refute_match(/Errno::ENOENT/, output)
    end

    it "writes an existing writable pid file in place" do
      File.write(@pid_path, "")
      File.chmod(0555, @dir)
      started = tmp_path('started')
      output = capture_stdout {
        @started = Dante::Runner.new('test-process', :daemonize => true, :pid_path => @pid_path, :log_path => tmp_path('dante.log')) {
          File.write(started, ""); sleep 100 }.execute }

      assert_equal true, @started
      assert_match(/Daemon has started successfully/, output)
      wait_for_output(started)
      pid = daemon_pid(@pid_path)
      assert_equal "#{pid}\n", File.read(@pid_path)
    end

    it "stops with -k, truncating a handed-over pid file in place" do
      File.write(@pid_path, "")
      File.chmod(0555, @dir)
      started = tmp_path('started')
      log_path = tmp_path('dante.log')
      capture_stdout {
        Dante::Runner.new('test-process', :argv => [], :daemonize => true, :pid_path => @pid_path, :log_path => log_path) {
          File.write(started, ""); sleep 100 }.execute
      }
      wait_for_output(started)
      pid = daemon_pid(@pid_path)

      stop_output = capture_stdout {
        Dante::Runner.new('test-process', :argv => ['-k', '-P', @pid_path]).execute
      }
      assert_match(/Daemonized process killed after term/, stop_output)
      assert_raises(Errno::ESRCH) { Process.kill(0, pid) }
      assert_equal "", File.read(@pid_path)
      refute Dante::Runner.new('test-process', :pid_path => @pid_path).daemon_running?
    end

    it "restarts a daemon whose pid file is handed over in an unwritable directory" do
      File.write(@pid_path, "")
      File.chmod(0555, @dir)
      started = tmp_path('started')
      log_path = tmp_path('dante.log')
      capture_stdout {
        Dante::Runner.new('test-process', :argv => [], :daemonize => true, :pid_path => @pid_path, :log_path => log_path) {
          File.write(started, "first"); sleep 100 }.execute
      }
      wait_for_output(started)
      first_pid = daemon_pid(@pid_path)

      restarted = tmp_path('restarted')
      restart_output = capture_stdout {
        @restarted = Dante::Runner.new('test-process', :argv => [], :daemonize => true, :restart => true,
          :pid_path => @pid_path, :log_path => log_path) { File.write(restarted, "second"); sleep 100 }.execute
      }
      assert_equal true, @restarted
      assert_match(/Daemonized process killed after term/, restart_output)
      assert_match(/Daemon has started successfully/, restart_output)
      wait_for_output(restarted)
      second_pid = daemon_pid(@pid_path)
      refute_equal first_pid, second_pid
      assert_raises(Errno::ESRCH) { Process.kill(0, first_pid) }
      assert_equal "#{second_pid}\n", File.read(@pid_path)
    end

    it "clears a handed-over pid file without EACCES when the daemon dies at startup" do
      File.write(@pid_path, "")
      File.chmod(0555, @dir)
      lib = File.expand_path('../../lib', __FILE__)
      script = "p Dante::Runner.new('test-process', :argv => [], :daemonize => true, :pid_path => ARGV[0], :log_path => ARGV[1]) { exit!(1) }.execute"
      run = lambda { IO.popen([RbConfig.ruby, '-I', lib, '-rdante', '-e', script, @pid_path, tmp_path('dante.log')], :err => [:child, :out], &:read) }
      output = (defined?(Bundler) ? Bundler.with_unbundled_env(&run) : run.call).lines.grep_v(/: warning: /).join

      assert_match(/Daemonized process couldn't be started\nfalse\n\z/, output)
      refute_match(/Errno::EACCES/, output)
      assert_equal "", File.read(@pid_path)
    end

    # A runner that read pid 12345 from the pid file before it was replaced
    def runner_after_read
      runner = Dante::Runner.new('test-process', :pid_path => @pid_path)
      runner.define_singleton_method(:read_pid) { |_| 12345 }
      runner
    end

    it "leaves a pid file that another start has rewritten" do
      File.write(@pid_path, "99999\n")
      File.chmod(0555, @dir)
      Dante::Runner.new('test-process', :pid_path => @pid_path).send(:remove_pid_file, 12345)
      runner_after_read.send(:remove_pid_file, 12345)
      assert_equal "99999\n", File.read(@pid_path)
    end

    it "raises EACCES when the pid file cannot be written either" do
      File.write(@pid_path, "12345\n")
      File.chmod(0444, @pid_path)
      File.chmod(0555, @dir)
      assert_raises(Errno::EACCES) { runner_after_read.send(:remove_pid_file, 12345) }
      assert_equal "12345\n", File.read(@pid_path)
    end

    it "leaves the target of a symlink at the pid path" do
      target = tmp_path('remove-target')
      File.write(target, "12345\n")
      File.symlink(target, @pid_path)
      File.chmod(0555, @dir)
      Dante::Runner.new('test-process', :pid_path => @pid_path).send(:remove_pid_file, 12345)
      assert_raises(Errno::ELOOP) { runner_after_read.send(:remove_pid_file, 12345) }
      assert File.symlink?(@pid_path)
      assert_equal "12345\n", File.read(target)
    end

    it "raises EACCES and leaves a pid file that has other hard links" do
      other = tmp_path('remove-other')
      File.write(other, "12345\n")
      File.link(other, @pid_path)
      File.chmod(0555, @dir)
      assert_raises(Errno::EACCES) { runner_after_read.send(:remove_pid_file, 12345) }
      assert_equal "12345\n", File.read(other)
    end

    it "raises EACCES without reading a FIFO at the pid path" do
      File.mkfifo(@pid_path)
      File.chmod(0555, @dir)
      Timeout.timeout(5) { assert_raises(Errno::EACCES) { runner_after_read.send(:remove_pid_file, 12345) } }
    ensure
      File.chmod(0755, @dir)
      File.delete(@pid_path) # teardown reads every pid file
    end

    it "raises ELOOP and leaves the target unwritten when the pid path is a symlink" do
      writable = tmp_path('symlink-writable-target')
      File.write(writable, "untouched\n")
      missing = tmp_path('symlink-missing-target')

      runner = Dante::Runner.new('test-process', :daemonize => true, :pid_path => @pid_path, :log_path => tmp_path('dante.log')) { sleep 100 }

      [writable, missing].each do |target|
        File.chmod(0755, @dir)
        FileUtils.rm_f(@pid_path)
        File.symlink(target, @pid_path)
        File.chmod(0555, @dir)

        assert_raises(Errno::ELOOP) { runner.send(:store_pid, Process.pid) }
        assert File.symlink?(@pid_path)
        if target == writable
          assert_equal "untouched\n", File.read(writable)
        else
          refute File.exist?(missing)
        end
      end
    ensure
      File.chmod(0755, @dir) if @dir && File.exist?(@dir)
      FileUtils.rm_f(@pid_path) if @pid_path
    end
  end # unwritable pid file directory

  describe "with a log file there already" do
    # Runs a runner in the foreground in a forked child, writing to log_path.
    def run_with_log(log_path)
      capture_stdout {
        pid = fork do
          Dante::Runner.new('test-process', :log_path => log_path) { puts "Started" }.execute
          exit!(0)
        end
        Process.wait(pid) }
    end

    it "appends to it and keeps its mode" do
      logfile = tmp_path('dante.log')
      File.write(logfile, "earlier line\n")
      File.chmod(0600, logfile)
      run_with_log(logfile)

      assert_equal "earlier line\nStarted\n", File.read(logfile)
      assert_equal "600", "%o" % (File.stat(logfile).mode & 0777)
    end

    it "follows a symlink to it, and keeps the mode of the file it points to" do
      target = tmp_path('target.log')
      File.write(target, "")
      File.chmod(0600, target)
      logfile = tmp_path('dante.log')
      File.symlink(target, logfile)
      run_with_log(logfile)

      assert File.symlink?(logfile)
      assert_equal "Started\n", File.read(target)
      assert_equal "600", "%o" % (File.stat(target).mode & 0777)
    end
  end # existing log file

  describe "with a log file" do
    it "creates the log's directory" do
      logfile = tmp_path('new/logs/dante.log')
      capture_stdout {
        Process.wait(fork { Dante::Runner.new('test-process', :log_path => logfile) { puts "Started" }.execute }) }

      assert_equal "Started\n", (File.read(logfile) if File.exist?(logfile))
    end

    it "runs the program when the output it had before can't be written" do
      skip "no /dev/full, where every write fails as on a full disk" unless File.exist?('/dev/full')
      logfile = tmp_path('dante.log')
      pid = fork do
        $stdout.reopen('/dev/full', 'w')
        $stdout.sync = false # buffered, as output that is not a terminal is
        Dante::Runner.new('test-process', :log_path => logfile) { puts "Started" }.execute
      end
      Process.wait(pid)

      assert_equal "Started\n", (File.read(logfile) if File.exist?(logfile))
    end
  end # log file

  describe "with daemonize flag and a log that can't be written" do
    it "starts and stops the daemon, though the program rescues errors" do
      skip "no /dev/full, where every write fails as on a full disk" unless File.exist?('/dev/full')
      started = tmp_path('started')
      pid_path = tmp_path('dante.pid')
      result = nil
      output = capture_stdout {
        result = Dante::Runner.new('test-process', :daemonize => true, :pid_path => pid_path, :log_path => '/dev/full') {
          File.write(started, "")
          loop { begin; sleep 0.1; rescue => e; end } }.execute }

      assert_equal true, result, output
      wait_for_output(started)
      pid = daemon_pid(pid_path)
      capture_stdout { Dante::Runner.new('test-process', :pid_path => pid_path).stop }

      refute process_alive?(pid), "the daemon is still running"
    end
  end # unwritable log

  describe "with the standard streams connected to a socket" do
    # Runs the block in a forked child whose stdin, stdout and stderr are one end of a
    # socket pair, as under Spring or Zeus. Returns the child's exit status and the
    # error it raised, if any. The error goes through a file rather than a pipe, which
    # a daemon started by the block would hold open.
    def run_with_socket_streams
      error_path = tmp_path('child-error')
      pid = fork do
        begin
          socket, _peer = UNIXSocket.pair
          [STDIN, STDOUT, STDERR].each { |io| io.reopen(socket) }
          $stdin, $stdout, $stderr = STDIN, STDOUT, STDERR
          yield
        rescue Exception => e
          File.write(error_path, "#{e.class}: #{e.message}")
          exit!(1)
        end
        exit!(0)
      end
      Process.wait(pid)
      [$?.exitstatus, File.exist?(error_path) ? File.read(error_path) : ""]
    end

    def null_device?(io)
      io.stat.chardev? && io.stat.rdev == File.stat(File::NULL).rdev
    end

    it "appends to the log file when run in the foreground" do
      @logfile = tmp_path('dante-socket.log')
      File.write(@logfile, "earlier line\n")
      status, error = run_with_socket_streams do
        Dante::Runner.new('test-process', :log_path => @logfile) { puts "Started" }.execute
      end

      assert_equal [0, ""], [status, error]
      assert_equal "earlier line\nStarted\n", File.read(@logfile)
      assert_equal 0644, File.stat(@logfile).mode & 0777
    end

    it "logs to the log file when daemonized" do
      @logfile = tmp_path('dante-socket.log')
      @pid_path = tmp_path('dante.pid')
      @process = TestingProcess.new('c', @tmpdir)
      status, error = run_with_socket_streams do
        Dante::Runner.new('test-process', :daemonize => true, :pid_path => @pid_path, :log_path => @logfile) {
          @process.run_c!(8082) }.execute
      end

      assert_equal [0, ""], [status, error]
      wait_for_output(@logfile, /Started on 8082!!/)
      assert_equal 0644, File.stat(@logfile).mode & 0777
    end

    it "gives the daemon /dev/null as its standard input" do
      stdin_path = tmp_path('daemon-stdin')
      status, error = run_with_socket_streams do
        Dante::Runner.new('test-process', :daemonize => true, :pid_path => tmp_path('dante.pid'), :log_path => tmp_path('dante.log')) {
          File.write("#{stdin_path}.tmp", null_device?($stdin) ? "/dev/null" : $stdin.stat.ftype)
          File.rename("#{stdin_path}.tmp", stdin_path)
          sleep 100 }.execute
      end

      assert_equal [0, ""], [status, error]
      wait_for_output(stdin_path)
      assert_equal "/dev/null", File.read(stdin_path)
    end

    it "gives the daemon /dev/null as its standard input when $stdin is not STDIN" do
      stdin_path = tmp_path('daemon-stdin')
      status, error = run_with_socket_streams do
        $stdin = StringIO.new("typed")
        started = Dante::Runner.new('test-process', :daemonize => true, :pid_path => tmp_path('dante.pid'), :log_path => tmp_path('dante.log')) {
          File.write("#{stdin_path}.tmp", null_device?(STDIN) ? "/dev/null" : STDIN.stat.ftype)
          File.rename("#{stdin_path}.tmp", stdin_path)
          sleep 100 }.execute
        raise "not started" unless started
      end

      assert_equal [0, ""], [status, error]
      wait_for_output(stdin_path)
      assert_equal "/dev/null", File.read(stdin_path)
    end

    it "gives the daemon /dev/null as its standard input when STDIN is closed" do
      stdin_path = tmp_path('daemon-stdin')
      status, error = run_with_socket_streams do
        STDIN.close
        started = Dante::Runner.new('test-process', :daemonize => true, :pid_path => tmp_path('dante.pid'), :log_path => tmp_path('dante.log')) {
          fd0 = IO.for_fd(0, autoclose: false)
          File.write("#{stdin_path}.tmp", null_device?(fd0) ? "/dev/null" : fd0.stat.ftype)
          File.rename("#{stdin_path}.tmp", stdin_path)
          sleep 100 }.execute
        raise "not started" unless started
      end

      assert_equal [0, ""], [status, error]
      wait_for_output(stdin_path)
      assert_equal "/dev/null", File.read(stdin_path)
    end

    it "redirects all three streams to /dev/null without a log file" do
      status, error = run_with_socket_streams do
        Dante::Runner.new('test-process', :log_path => false).send(:redirect_output!)
        streams = [STDIN, STDOUT, STDERR]
        raise "not redirected to /dev/null: #{streams.reject { |io| null_device?(io) }.map(&:fileno)}" unless streams.all? { |io| null_device?(io) }
      end

      assert_equal [0, ""], [status, error]
    end
  end # socket streams

  describe "with the pid file naming a process of another user" do
    before do
      @pid_path = tmp_path('dante.pid')
      if Process.euid == 0
        # A process of root's; the blocks below run as nobody.
        @foreign_pid = @sleeper = spawn('sleep', '60')
      else
        @foreign_pid = 1
        begin
          Process.kill(0, @foreign_pid)
          skip "pid #{@foreign_pid} can be signalled, so there is no process of another user to name"
        rescue Errno::EPERM
        end
      end
      File.write(@pid_path, "#{@foreign_pid}\n")
      File.chmod(0755, @tmpdir)
      File.chmod(0644, @pid_path)
    end

    after do
      FileUtils.rm_f(@pid_path) if @pid_path
      if @sleeper
        Process.kill('KILL', @sleeper)
        Process.wait(@sleeper)
      end
    end

    # Runs the block in a forked child that may not signal @foreign_pid (as nobody, when
    # the tests run as root). Returns what the block returned or raised, and what it
    # printed.
    def run_without_permission_to_signal
      out_path = tmp_path('out')
      reader, writer = IO.pipe
      pid = fork do
        reader.close
        $stdout = File.open(out_path, 'w')
        $stdout.sync = true
        result = begin
          if Process.euid == 0
            nobody = Etc.getpwnam('nobody')
            Process.groups = [nobody.gid]
            Process::GID.change_privilege(nobody.gid)
            Process::UID.change_privilege(nobody.uid)
          end
          raise "still root" if Process.euid == 0
          [:returned, yield]
        rescue Exception => e
          [:raised, "#{e.class}: #{e.message}"]
        end
        writer.write(Marshal.dump(result))
        exit!(0)
      end
      writer.close
      Process.wait(pid)
      [Marshal.load(reader.read), File.read(out_path)]
    ensure
      reader.close if reader && !reader.closed?
    end

    it "reports the daemon as running" do
      result, _output = run_without_permission_to_signal do
        Dante::Runner.new('test-process', :pid_path => @pid_path).daemon_running?
      end

      assert_equal [:returned, true], result
    end

    it "does not start a second daemon" do
      result, output = run_without_permission_to_signal do
        Dante::Runner.new('test-process', :daemonize => true, :pid_path => @pid_path, :log_path => tmp_path('dante.log')) {
          raise "should not get here" }.execute
        nil
      end

      assert_equal [:returned, nil], result
      assert_equal "Process is already started\n", output
    end

    it "reports that it could not stop it with -k, and keeps the pid file" do
      result, output = run_without_permission_to_signal do
        ARGV.replace(['-k', '-P', @pid_path])
        Dante::Runner.new('test-process').execute
        nil
      end

      assert_equal [:returned, nil], result
      assert_match(/Failed to stop! : Operation not permitted/, output)
      assert_match(/Failed to kill daemonized process/, output)
      assert_equal "#{@foreign_pid}\n", File.read(@pid_path)
    end

    it "stops waiting at once when it cannot signal it, even with :force" do
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      result, output = run_without_permission_to_signal do
        Dante::Runner.new('test-process', :pid_path => @pid_path, :force => true).stop
        nil
      end
      elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started

      assert_equal [:returned, nil], result
      assert_match(/Failed to kill daemonized process/, output)
      refute_match(/Sent SIG/, output)
      assert_operator elapsed, :<, Dante::Runner::MAX_START_TRIES / 2.0, "waited for a daemon it could not signal"
      assert_equal "#{@foreign_pid}\n", File.read(@pid_path)
    end
  end # another user's process

  describe "with an empty pid file, as left by a crash between creating and writing it" do
    before do
      @pid_path = tmp_path('dante.pid')
      File.write(@pid_path, "")
    end

    it "does not count as a running daemon, nor does a pid file naming no process" do
      ["", "0\n", "-1\n"].each do |content|
        File.write(@pid_path, content)
        assert_equal false, Dante::Runner.new('test-process', :pid_path => @pid_path).daemon_running?, "pid file #{content.inspect}"
      end
    end

    it "does not count a number too large for a pid as a daemon, running or to stop" do
      ["2147483648\n", "99999999999999999999\n"].each do |content|
        File.write(@pid_path, content)
        runner = Dante::Runner.new('test-process', :pid_path => @pid_path)
        assert_equal false, runner.daemon_running?, "pid file #{content.inspect}"
        assert_equal "No test-process processes are running\n", capture_stdout { runner.stop }, "pid file #{content.inspect}"
      end
    end

    it "starts a daemon in its place" do
      started = tmp_path('started')
      result = nil
      output = capture_stdout {
        result = Dante::Runner.new('test-process', :daemonize => true, :pid_path => @pid_path, :log_path => tmp_path('dante.log')) {
          File.write(started, ""); sleep 100 }.execute }

      assert_equal true, result
      assert_match(/Daemon has started successfully/, output)
      wait_for_output(started)
      assert process_alive?(daemon_pid(@pid_path))
    end

    it "reports that no daemon is running when asked to stop, and signals nothing" do
      # The stop runs in a child leading a process group of its own, which is all that a
      # signal to "pid 0" (the caller's process group) could reach.
      out_path = tmp_path('out')
      pid = fork do
        Process.setpgid(0, 0)
        $stdout = File.open(out_path, 'w')
        $stdout.sync = true
        p Dante::Runner.new('test-process', :pid_path => @pid_path).stop
        exit!(0)
      end
      Process.wait(pid)

      assert_equal "No test-process processes are running\nfalse\n", File.read(out_path)
      assert_equal 0, $?.exitstatus, "the stop ended with #{$?.inspect}"
      assert_equal "", File.read(@pid_path)
    end
  end # empty pid file

  describe "with daemonize flag, controlling a running daemon" do
    before do
      @pid_path = tmp_path('dante.pid')
      @logfile = tmp_path('dante.log')
      @first_started = tmp_path('first-started')
      @run_options = { :daemonize => true, :pid_path => @pid_path, :log_path => @logfile }
      first_started = @first_started
      @start_result = nil
      @stdout = capture_stdout {
        @start_result = Dante::Runner.new('test-process', @run_options) { File.write(first_started, ""); sleep 100 }.execute }
      wait_for_output(@first_started)
      @pid = daemon_pid(@pid_path)
    end

    it "runs the daemon in a session of its own, which it does not lead" do
      assert_equal true, @start_result
      refute_equal Process.getsid, Process.getsid(@pid)
      refute_equal @pid, Process.getsid(@pid)
    end

    it "does not start a second daemon on the same pid file" do
      second_started = tmp_path('second-started')
      result = :not_returned
      output = capture_stdout {
        result = Dante::Runner.new('test-process', @run_options) { File.write(second_started, "") }.execute }

      assert_equal ["Process is already started\n"], output.lines.grep_v(/: warning: /) # Ruby 2.7 -w warns on stderr
      assert_nil result
      assert_equal "#{@pid}\n", File.read(@pid_path)
      assert process_alive?(@pid)
    end

    it "stops the daemon and starts a new one with :restart" do
      second_started = tmp_path('second-started')
      result = nil
      output = capture_stdout {
        result = Dante::Runner.new('test-process', @run_options.merge(:restart => true)) {
          File.write(second_started, ""); sleep 100 }.execute }

      assert_equal true, result
      assert_match(/Daemonized process killed after term.*Daemon has started successfully/m, output)
      refute process_alive?(@pid), "the first daemon is still running"
      wait_for_output(second_started)
      new_pid = daemon_pid(@pid_path)
      refute_equal @pid, new_pid
      assert process_alive?(new_pid)
    end

    it "starts a new daemon with :restart when the caller's own output can't be written" do
      skip "no /dev/full, where every write fails as on a full disk" unless File.exist?('/dev/full')
      status = restart_in_child { $stdout.reopen('/dev/full', 'w') }

      assert_equal 0, status.exitstatus, status.inspect
      assert_restarted
    end

    { :execute => false, :restart => true }.each do |method, sync|
      it "starts a new daemon with ##{method} when its reader leaves and SIGPIPE ends the caller, #{sync ? 'un' : ''}buffered" do
        reader, writer = IO.pipe
        status = restart_in_child(method, sync, proc { writer.close; reader.gets; reader.close }) {
          reader.close
          $stdout.reopen(writer)
          writer.close
          trap('PIPE', 'SYSTEM_DEFAULT') }

        assert_restarted
        # The handler is back: unbuffered, the message after the start ends the caller
        assert_equal (sync ? Signal.list['PIPE'] : 0), status.termsig.to_i, status.inspect
      end
    end

    it "keeps the daemon running with :restart when what the caller printed before can't be written" do
      skip "no /dev/full, where every write fails as on a full disk" unless File.exist?('/dev/full')
      status = restart_in_child {
        $stdout.reopen('/dev/full', 'w')
        $stdout.sync = false
        $stderr.reopen(File::NULL)
        puts "restarting" }

      refute_equal 0, status.exitstatus
      assert process_alive?(@pid), "the daemon was stopped"
      assert_equal "#{@pid}\n", File.read(@pid_path)
    end

    it "keeps the daemon running with :restart in the foreground with a log file when what the program printed before can't be written" do
      skip "no /dev/full, where every write fails as on a full disk" unless File.exist?('/dev/full')
      @run_options = { :pid_path => @pid_path, :log_path => @logfile }
      status = restart_in_child(:execute, false, nil, proc {}) {
        $stdout.reopen('/dev/full', 'w')
        $stdout.sync = false
        $stderr.reopen(File::NULL)
        puts "restarting" }

      refute_equal 0, status.exitstatus
      assert process_alive?(@pid), "the daemon was stopped"
      assert_equal "#{@pid}\n", File.read(@pid_path)
    end

    it "runs the program in the foreground with :restart when what it printed before can't be written" do
      skip "no /dev/full, where every write fails as on a full disk" unless File.exist?('/dev/full')
      ran = tmp_path('ran')
      @run_options = { :pid_path => @pid_path }
      status = restart_in_child(:execute, false, nil, proc { File.write(ran, "") }) {
        $stdout.reopen('/dev/full', 'w')
        $stdout.sync = false
        puts "restarting" }

      assert_equal 0, status.exitstatus, status.inspect
      assert File.exist?(ran), "the program did not run"
      refute process_alive?(@pid), "the daemon is still running"
    end

    # Restarts the daemon from a child process, once the block has set up its output, and
    # returns the child's status: 0 if $stdout's sync mode is what it was. meanwhile runs in
    # this process.
    def restart_in_child(method = :execute, sync = false, meanwhile = nil, service = proc { sleep 100 })
      child = fork do
        yield
        $stdout.sync = sync # false, buffered, as output that is not a terminal is
        Dante::Runner.new('test-process', @run_options.merge(:restart => true), &service).public_send(method)
        exit!($stdout.sync == sync ? 0 : 4)
      end
      meanwhile.call if meanwhile
      Process.wait2(child).last
    end

    def assert_restarted
      refute process_alive?(@pid), "the first daemon is still running"
      assert File.size?(@pid_path), "no new daemon was started"
      new_pid = daemon_pid(@pid_path)
      refute_equal @pid, new_pid
      assert process_alive?(new_pid)
    end

    it "restarts the daemon as a daemon with #restart" do
      ran_in = tmp_path('ran-in')
      test_pid = Process.pid
      runner = Dante::Runner.new('test-process', @run_options) {
        File.write("#{ran_in}.tmp", Process.pid.to_s)
        File.rename("#{ran_in}.tmp", ran_in)
        sleep 100 unless Process.pid == test_pid } # returns if it runs in this process
      result = nil
      output = capture_stdout { result = runner.restart }

      wait_for_output(ran_in)
      refute_equal test_pid.to_s, File.read(ran_in), "the service ran in the caller"
      assert_equal true, result
      assert_match(/Daemonized process killed after term.*Daemon has started successfully/m, output)
      refute process_alive?(@pid), "the first daemon is still running"
      assert_equal daemon_pid(@pid_path).to_s, File.read(ran_in)
    end

    it "neither stops nor restarts the daemon with :kill or :restart given as false" do
      [{ :kill => false }, { :restart => false }].each do |off|
        output = capture_stdout {
          Dante::Runner.new('test-process', @run_options.merge(off)) { sleep 100 }.execute }

        assert_equal ["Process is already started\n"], output.lines.grep_v(/: warning: /), off.inspect
        assert_equal "#{@pid}\n", File.read(@pid_path), off.inspect
        assert process_alive?(@pid), off.inspect
      end
    end

    it "keeps the daemon running when the options hook refuses a stop or a restart" do
      [:kill, :restart].each do |action|
        runner = Dante::Runner.new('test-process', @run_options.merge(action => true)) { sleep 100 }
        runner.verify_options_hook = lambda { |_opts| raise ArgumentError, "refused" }
        capture_stdout { assert_raises(ArgumentError) { runner.execute } }

        assert process_alive?(@pid), "#{action} stopped the daemon"
        assert_equal "#{@pid}\n", File.read(@pid_path), action.inspect
      end
    end

    it "stops the daemon with -k and removes its pid file" do
      ARGV.replace(['-k', '-P', @pid_path])
      output = capture_stdout { Dante::Runner.new('test-process').execute }

      assert_match(/Sent SIGTERM to PID: #{@pid}/, output)
      assert_match(/Daemonized process killed after term/, output)
      refute process_alive?(@pid), "daemon still running after -k"
      refute File.exist?(@pid_path), "pid file left behind after -k"
    end
  end # controlling a running daemon

  describe "with daemonize flag, stopping a daemon while its pid file changes" do
    before do
      @pid_path = tmp_path('dante.pid')
      @ready = tmp_path('ready')
    end

    after do
      if @replacement
        Process.kill('KILL', @replacement)
        Process.wait(@replacement)
      end
    end

    # Starts a daemon that runs on_term when it gets SIGTERM, and returns its pid.
    def start_daemon(pid_path = @pid_path, &on_term)
      ready = @ready
      capture_stdout {
        Dante::Runner.new('test-process', :daemonize => true, :pid_path => pid_path, :log_path => tmp_path('dante.log')) {
          trap('TERM', &on_term) if on_term
          File.write(ready, "")
          sleep 100 }.execute }
      wait_for_output(ready)
      daemon_pid(pid_path)
    end

    it "stops it from two stops at once, neither of them failing" do
      pid = start_daemon { sleep 0.5; exit }
      output = capture_stdout {
        stoppers = 2.times.map { Thread.new { Dante::Runner.new('test-process', :pid_path => @pid_path).stop } }
        stoppers.each { |t| t.report_on_exception = false }
        stoppers.each(&:value) }

      assert_equal 2, output.scan(/Daemonized process killed after term/).size, output
      refute process_alive?(pid)
      refute File.exist?(@pid_path), "pid file left behind"
    end

    it "keeps the pid file when a new daemon recorded its pid there meanwhile" do
      replacement = @replacement = spawn('sleep', '60')
      pid_path = @pid_path
      pid = start_daemon { File.write(pid_path, "#{replacement}\n"); exit }
      output = capture_stdout { Dante::Runner.new('test-process', :pid_path => @pid_path).stop }

      assert_match(/Daemonized process killed after term/, output)
      refute process_alive?(pid)
      assert_equal "#{replacement}\n", File.read(@pid_path)
    end

    it "sends SIGKILL with :force to the daemon it signalled, not to a new one in the pid file" do
      replacement = @replacement = spawn('sleep', '60')
      pid_path = @pid_path
      pid = start_daemon { File.write(pid_path, "#{replacement}\n") } # survives SIGTERM
      output = capture_stdout { Dante::Runner.new('test-process', :pid_path => @pid_path, :force => true).stop }

      assert_match(/Sent SIGKILL to PID: #{pid} /, output)
      assert_match(/Daemonized process killed after kill/, output)
      refute process_alive?(pid)
      assert process_alive?(replacement), "the new daemon was killed"
      assert_equal "#{replacement}\n", File.read(@pid_path)
    end

    it "returns soon after the daemon stops, well within the second it used to wait first" do
      # A process of this test's that takes 0.2 seconds to stop on SIGTERM, reaped as soon
      # as it exits (a daemon is reaped by init), stands in for the daemon.
      script = "trap('TERM') { sleep 0.2; exit }; File.write(ARGV[0], ''); sleep 100"
      pid = spawn(RbConfig.ruby, '-e', script, @ready)
      reaper = Process.detach(pid)
      wait_for_output(@ready)
      File.write(@pid_path, "#{pid}\n")
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      output = capture_stdout { Dante::Runner.new('test-process', :pid_path => @pid_path).stop }
      elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started

      assert_match(/Daemonized process killed after term/, output)
      assert_operator elapsed, :<, 0.8
    ensure
      if reaper && reaper.alive?
        Process.kill('KILL', pid)
        reaper.join
      end
    end

    it "stops a daemon whose pid file path has glob characters in it" do
      pid_path = tmp_path('run[1]/dante.pid')
      pid = start_daemon(pid_path)
      output = capture_stdout { Dante::Runner.new('test-process', :pid_path => pid_path).stop }

      assert_match(/Daemonized process killed after term/, output)
      refute process_alive?(pid)
      refute File.exist?(pid_path), "pid file left behind"
    end
  end # pid file changes

  describe "with daemonize flag and no log path" do
    before do
      # Records the log path the daemon would redirect its output to, then sends the
      # output to a file of this test's instead of writing to /var/log.
      recorded = @recorded = tmp_path('recorded-log-path')
      logfile = tmp_path('dante.log')
      recording_runner = Class.new(Dante::Runner) do
        define_method(:redirect_output!) do
          File.write("#{recorded}.tmp", options[:log_path].inspect)
          File.rename("#{recorded}.tmp", recorded)
          options[:log_path] = logfile
          super()
        end
      end
      @pid_path = tmp_path('dante.pid')
      @stdout = capture_stdout {
        recording_runner.new('test-process', :daemonize => true, :pid_path => @pid_path) { sleep 100 }.execute }
      daemon_pid(@pid_path)
      wait_for_output(@recorded)
    end

    it "logs to /var/log/<name>.log" do
      assert_equal '"/var/log/test-process.log"', File.read(@recorded)
    end
  end # default log path

  describe "with daemonize flag, when the daemon dies before recording its pid" do
    it "reports that it could not be started" do
      # The daemon fails to create the pid file's directory, which is a device.
      pid_path = File.join(File::NULL, 'dante.pid')
      result = nil
      output = capture_stdout {
        result = Dante::Runner.new('test-process', :daemonize => true, :pid_path => pid_path,
                                   :log_path => tmp_path('dante.log')) { raise "should not get here" }.execute }

      assert_equal false, result
      assert_match(/Daemonized process couldn't be started/, output)
      refute_match(/started successfully/, output)
    end
  end # dies at once

  describe "with daemonize flag, when the daemon dies right after recording its pid" do
    it "reports that it could not be started" do
      pid_path = tmp_path('dante.pid')
      # After the check made before starting, checks for the daemon only once its pid is
      # recorded, so the check falls in the moment between the daemon starting up and dying.
      checking_runner = Class.new(Dante::Runner) do
        define_method(:daemon_running?) do
          if @checked_before_starting
            deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 10
            sleep 0.01 until (File.exist?(pid_path) && File.read(pid_path).to_i > 0) ||
                             Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
          end
          @checked_before_starting = true
          super()
        end
      end
      result = nil
      output = capture_stdout {
        result = checking_runner.new('test-process', :daemonize => true, :pid_path => pid_path,
                                     :log_path => tmp_path('dante.log')) { sleep 0.2; raise "boom" }.execute }

      assert_equal false, result
      assert_match(/Daemonized process couldn't be started/, output)
      refute_match(/started successfully/, output)
      assert_match(/Starting test-process/, File.read(tmp_path('dante.log'))) # it did start, then died
    end

    it "removes the pid file the daemon left" do
      pid_path = tmp_path('dante.pid')
      result = nil
      capture_stdout {
        result = Dante::Runner.new('test-process', :daemonize => true, :pid_path => pid_path,
                                   :log_path => tmp_path('dante.log')) { raise "boom" }.execute }

      assert_equal false, result
      assert_match(/Starting test-process/, File.read(tmp_path('dante.log'))) # it recorded its pid and started
      refute File.exist?(pid_path), "the dead daemon's pid file was left behind"
    end

    it "keeps the pid file when it names another process" do
      pid_path = tmp_path('dante.pid')
      other = spawn('sleep', '30')
      # The daemon records another process's pid, as if another start had replaced the
      # pid file after this daemon wrote it.
      other_runner = Class.new(Dante::Runner) do
        define_method(:store_pid) { |_pid| super(other) }
      end
      result = nil
      capture_stdout {
        result = other_runner.new('test-process', :daemonize => true, :pid_path => pid_path,
                                  :log_path => tmp_path('dante.log')) { raise "boom" }.execute }

      assert_equal false, result
      assert_equal "#{other}\n", File.read(pid_path)
    ensure
      if other
        Process.kill('KILL', other)
        Process.wait(other)
      end
    end
  end # dies after recording its pid

  describe "with daemonize flag, interrupted while the daemon starts up" do
    it "leaves no zombie behind" do
      pid_path = tmp_path('dante.pid')
      leader_path = tmp_path('leader')
      leader = nil
      # The daemon records its parent, the session leader, which then waits out the
      # grace period while the caller waits for it; that wait is interrupted.
      interrupter = Thread.new(Thread.current) do |caller|
        leader = wait_until { File.exist?(leader_path) && (n = File.read(leader_path).to_i) > 0 && n }
        caller.raise(Interrupt) if leader
      end
      capture_stdout {
        assert_raises(Interrupt) {
          Dante::Runner.new('test-process', :daemonize => true, :pid_path => pid_path, :log_path => tmp_path('dante.log')) {
            File.write("#{leader_path}.tmp", Process.ppid.to_s)
            File.rename("#{leader_path}.tmp", leader_path)
            sleep 100 }.execute } }
      interrupter.join
      assert leader, "the daemon never recorded its parent"

      # A zombie still answers signal 0; a reaped process does not.
      gone = wait_until(10) do
        begin
          Process.kill(0, leader)
          false
        rescue Errno::ESRCH
          true
        end
      end
      assert gone, "the session leader #{leader} was left as a zombie"
    ensure
      begin
        Process.waitpid(leader) if leader
      rescue Errno::ECHILD
      end
    end
  end # interrupted while starting

  describe "with daemonize flag, in a program of its own" do
    # Runs script with dante loaded in a separate Ruby process, passing it args, and
    # returns what it printed, without Ruby 2.7's -w warnings. A process of its own,
    # because the test harness keeps forked processes from running at_exit handlers.
    # It runs outside Bundler's environment: it needs only dante, and bundler/setup
    # would print git's errors where the tree is not a git checkout.
    def run_program(script, *args)
      lib = File.expand_path('../../lib', __FILE__)
      run = lambda { IO.popen([RbConfig.ruby, '-I', lib, '-rdante', '-e', script, *args], :err => [:child, :out], &:read) }
      output = defined?(Bundler) ? Bundler.with_unbundled_env(&run) : run.call
      output.lines.grep_v(/: warning: /).join
    end

    before do
      @pid_path = tmp_path('dante.pid')
      @logfile = tmp_path('dante.log')
    end

    it "reports a running daemon as started whatever the program's at_exit handlers do" do
      output = run_program(<<-RUBY, @pid_path, @logfile)
        main = Process.pid
        at_exit { exit 1 if Process.pid != main }
        p Dante::Runner.new('test-process', :daemonize => true, :pid_path => ARGV[0], :log_path => ARGV[1]) { sleep 30 }.execute
      RUBY

      assert_equal "Daemon has started successfully\ntrue\n", output
      pid = daemon_pid(@pid_path)
      Process.kill('TERM', pid)
      wait_for_exit(pid)
    end

    it "reports whether the daemon started when the program ignores SIGCHLD" do
      script = <<-RUBY
        trap('CHLD', 'IGNORE')
        p Dante::Runner.new('test-process', :daemonize => true, :pid_path => ARGV[0], :log_path => ARGV[1]) {
          raise "boom" if ARGV[2] == 'crash'
          sleep 30 }.execute
      RUBY

      assert_equal "Daemon has started successfully\ntrue\n", run_program(script, @pid_path, @logfile, 'run')
      pid = daemon_pid(@pid_path)
      Process.kill('TERM', pid)
      wait_for_exit(pid)

      crash_pid_path = tmp_path('crash.pid')
      assert_equal "Daemonized process couldn't be started\nfalse\n", run_program(script, crash_pid_path, @logfile, 'crash')
      refute File.exist?(crash_pid_path), "the dead daemon's pid file was left behind"
    end

    it "writes what the daemon prints to $stderr to the log file at once" do
      run_program(<<-RUBY, @pid_path, @logfile)
        Dante::Runner.new('test-process', :daemonize => true, :pid_path => ARGV[0], :log_path => ARGV[1]) {
          $stderr.puts "an error"
          sleep 30 }.execute
      RUBY
      daemon_pid(@pid_path) # stops it in teardown

      wait_for_output(@logfile, /^an error$/)
    end

    it "logs to the log file when $stdout and $stderr are StringIOs, as in a test that captures output" do
      output = run_program(<<-RUBY, @pid_path, @logfile)
        require 'stringio'
        puts "before"
        $stdout = $stderr = StringIO.new
        started = Dante::Runner.new('test-process', :daemonize => true, :pid_path => ARGV[0], :log_path => ARGV[1]) {
          puts "Started"
          $stderr.puts "an error"
          sleep 30 }.execute
        STDOUT.puts started, $stdout.string
      RUBY

      assert_equal "before\ntrue\nDaemon has started successfully\n", output
      daemon_pid(@pid_path) # stops it in teardown
      wait_for_output(@logfile, /^Started\nan error$/)
    end

    it "keeps the program's own $stderr object when it can be reopened onto the log file" do
      run_program(<<-RUBY, @pid_path, @logfile)
        stamp = Object.new
        def stamp.write(*args) STDERR.write("[stamp] ", *args) end
        def stamp.reopen(io) STDERR.reopen(io) end
        def stamp.flush; end
        $stderr = stamp
        Dante::Runner.new('test-process', :daemonize => true, :pid_path => ARGV[0], :log_path => ARGV[1]) {
          $stderr.write("an error\n")
          sleep 30 }.execute
      RUBY
      daemon_pid(@pid_path) # stops it in teardown

      wait_for_output(@logfile, /an error$/)
      assert_match(/^\[stamp\] an error$/, File.read(@logfile))
    end

    it "writes $stderr and $stdout to the log file in order, and at once, in the foreground" do
      run_program(<<-RUBY, @logfile)
        Dante::Runner.new('test-process', :log_path => ARGV[0]) {
          $stderr.puts "an error"
          $stdout.puts "Started"
          exit!(0) # flushes nothing
        }.execute
      RUBY

      assert_equal "an error\nStarted\n", File.read(@logfile)
    end
  end # program of its own

  describe "with the -p option" do
    it "passes the port to the startup block as an Integer" do
      ARGV.replace(['-p', '1234'])
      port = nil
      capture_stdout { Dante::Runner.new('test-process').execute { |opts| port = opts[:port] } }

      assert_equal 1234, port
      assert_kind_of Integer, port
    end
  end # -p

  describe "with the :argv option" do
    before do
      ARGV.replace(['--host-program-flag', 'file.rb']) # options dante does not know
    end

    # The port the startup block of runner gets, and ARGV afterwards.
    def port_from(runner, opts = {})
      port = :not_run
      capture_stdout { runner.execute(opts) { |o| port = o[:port] } }
      [port, ARGV]
    end

    it "parses the given options instead of ARGV, and leaves both arrays as they were" do
      argv = ['-p', '1234', 'extra'].freeze

      assert_equal [1234, ['--host-program-flag', 'file.rb']], port_from(Dante::Runner.new('test-process', :argv => argv))
      assert_equal ['-p', '1234', 'extra'], argv
    end

    it "parses nothing when given an empty array" do
      assert_equal [nil, ['--host-program-flag', 'file.rb']], port_from(Dante::Runner.new('test-process', :argv => []))
    end

    it "takes the options to parse from execute too" do
      assert_equal [4321, ['--host-program-flag', 'file.rb']], port_from(Dante::Runner.new('test-process'), :argv => ['-p', '4321'])
    end

    it "takes the options to parse from Dante.run" do
      port = :not_run
      capture_stdout { Dante.run('test-process', :argv => ['-p', '1234']) { |o| port = o[:port] } }

      assert_equal 1234, port
    end
  end # :argv

  describe "with parsing options" do
    before do
      ARGV.replace(['-t', 'test_text'])
      @process = TestingProcess.new('a', @tmpdir)
      @runner = Dante::Runner.new('test-process')
      @runner.with_options do |opts|
        opts.on("-t", "--test TEST", String, "Test this thing") { |test| options[:test] = test }
      end
      @stdout = capture_stdout { @runner.execute { |opts| @process.run_a!(opts[:test]) } }
    end

    it "prints correct stdout" do
      assert_match(/Starting test-process/, @stdout)
    end

    it "prints correct data" do
      @output = File.read(@process.tmp_path)
      assert_match(/^Data is: test_text$/, @output)
    end

    it "starts successfully when executed" do
      @output = File.read(@process.tmp_path)
      assert_match(/Started/, @output)
    end
  end # options parsing

  describe "with help command" do
    before do
      ARGV.replace(['--help'])
      @process = TestingProcess.new('a', @tmpdir)
      @runner = Dante::Runner.new('test-process')
      @runner.description = "Test process banana"
      @stdout = capture_stdout {
        assert_raises(SystemExit) { @runner.execute { @process.run_a! } }
      }
    end

    it "prints correct stdout" do
      assert_match(/test-process - Test process banana/, @stdout)
    end

    it "prints the same with -?" do
      ARGV.replace(['-?'])
      output = capture_stdout { assert_raises(SystemExit) { @runner.execute { @process.run_a! } } }

      assert_equal @stdout, output
    end
  end # help

  describe "with Dante::Runner.run" do
    it "returns a Runner instance configured with the given options and block" do
      ran_port = nil
      runner = Dante::Runner.run('test-process', :port => 4567, :argv => []) { |opts| ran_port = opts[:port] }

      assert_kind_of Dante::Runner, runner
      assert_equal 'test-process', runner.name
      assert_nil ran_port
      output = capture_stdout { runner.execute }
      assert_match(/Starting test-process service/, output)
      assert_equal 4567, ran_port
    end
  end # Runner.run

  describe "with no startup block" do
    it "starts cleanly in the foreground without raising" do
      output = capture_stdout { Dante::Runner.new('test-process', :argv => []).execute }
      assert_match(/Starting test-process service/, output)
    end
  end # no startup block

  describe "with a hard-linked pid file" do
    it "reports the daemon as stopped and refuses to stop the process" do
      pid_path = tmp_path('dante.pid')
      other = tmp_path('other.pid')
      sleeper = spawn('sleep', '60')
      File.write(other, "#{sleeper}\n")
      File.link(other, pid_path)
      runner = Dante::Runner.new('test-process', :pid_path => pid_path)

      assert_equal false, runner.daemon_running?
      assert_equal true, runner.daemon_stopped?
      result = nil
      output = capture_stdout { result = runner.stop }

      assert_equal false, result
      assert_match(/pid file #{Regexp.escape(pid_path)} has other hard links; not stopping it/, output)
      assert process_alive?(sleeper), "hard-linked pid file caused sleeper to be stopped"
      assert File.exist?(pid_path), "hard-linked pid file was removed"
    ensure
      if sleeper
        Process.kill('KILL', sleeper) rescue nil
        Process.wait(sleeper) rescue nil
      end
    end
  end # hard-linked pid file

  describe "with CLI daemon, log, force, and user/group flags" do
    it "daemonizes with -d, logs with -l, reports daemon_stopped?, and force-stops with -k -f" do
      pid_path = tmp_path('cli-dante.pid')
      logfile = tmp_path('cli-dante.log')
      process = TestingProcess.new('cli', @tmpdir)
      runner = Dante::Runner.new('test-cli', :argv => ['-d', '-l', logfile, '-P', pid_path]) { process.run_d! }

      start_output = capture_stdout { runner.execute }
      assert_match(/Daemon has started successfully/, start_output)
      wait_for_output(logfile, /The rescuer/)
      pid = daemon_pid(pid_path)
      assert_equal false, runner.daemon_stopped?

      stop_output = capture_stdout {
        Dante::Runner.new('test-cli', :argv => ['-k', '-f', '-P', pid_path]).execute
      }
      assert_match(/Failed to kill daemonized process/, stop_output)
      assert_match(/Daemonized process killed after kill/, stop_output)
      refute process_alive?(pid)
      refute File.exist?(pid_path)
      assert_equal true, runner.daemon_stopped?
    end

    # The options a runner given argv has when it runs its hook, before it starts or
    # stops anything.
    def parse(*argv)
      runner = Dante::Runner.new('test-cli', :argv => argv)
      runner.verify_options_hook = lambda { |opts| throw :parsed, opts }
      catch(:parsed) { runner.execute }
    end

    it "parses -u and -G into options[:user] and options[:group]" do
      parsed = parse('-u', 'alice', '-G', 'staff')

      assert_equal 'alice', parsed[:user]
      assert_equal 'staff', parsed[:group]
    end

    it "takes the long form of each flag" do
      { ['--port', '1234'] => { :port => 1234 },
        ['--pid', '/tmp/a.pid'] => { :pid_path => '/tmp/a.pid' },
        ['--daemon'] => { :daemonize => true },
        ['--log', '/tmp/a.log'] => { :log_path => '/tmp/a.log' },
        ['--kill', '1234'] => { :kill => '1234' },
        ['--user', 'alice'] => { :user => 'alice' },
        ['--group', 'staff'] => { :group => 'staff' },
        ['--force'] => { :force => true } }.each do |argv, expected|
        assert_equal parse.merge(:argv => argv).merge(expected), parse(*argv), argv.inspect
      end
    end

    it "makes a relative -P path absolute" do
      assert_equal File.expand_path('dante.pid'), parse('-P', 'dante.pid')[:pid_path]
    end

    it "defaults to host 0.0.0.0 and a pid file in /var/run named after the program" do
      assert_equal '0.0.0.0', parse[:host]
      assert_equal '/var/run/test-cli.pid', parse[:pid_path]
    end
  end # CLI flags
end
