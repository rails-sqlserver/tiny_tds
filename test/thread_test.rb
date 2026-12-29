require "test_helper"
require "benchmark"
require "timeout"

class ThreadTest < TinyTds::TestCase
  describe "Threaded SELECT queries" do
    before do
      @poolsize = 4
      @numthreads = 10
      @query = "waitfor delay '00:00:01'"
      @pool = ConnectionPool.new(size: @poolsize, timeout: 5) { new_connection }
    end

    after do
      @pool.shutdown { |c| c.close }
    end

    it "should finish faster in parallel" do
      skip if sqlserver_azure?
      x = Benchmark.realtime do
        threads = []
        @numthreads.times do |i|
          threads << Thread.new do
            @pool.with { |c| c.execute(@query).do }
          end
        end
        threads.each { |t| t.join }
      end
      assert x < @numthreads, "#{x} is not faster than #{@numthreads} seconds"
      mintime = (1.0 * @numthreads / @poolsize).ceil
      assert x > mintime, "#{x} is not slower than #{mintime} seconds"
    end

    it "should not crash on error in parallel" do
      skip if sqlserver_azure?
      threads = []
      @numthreads.times do |i|
        threads << Thread.new do
          @pool.with do |client|
            result = client.execute "select dbname()"
            result.each { |r| puts r }
          rescue => _e
            # We are throwing an error on purpose here since 0.6.1 would
            # segfault on errors thrown in threads
          end
        end
      end
      threads.each { |t| t.join }
      assert true
    end

    it "should cancel when hitting timeout in thread" do
      exception = false

      thread = Thread.new do
        @pool.with do |client|
          delay = ("0" + (connection_timeout + 2).to_s)[-2, 2] # Two seconds longer than default.
          result = client.execute "waitfor delay '00:00:#{delay}'; select db_name()"
          result.each { |r| puts r }
        rescue TinyTds::Error => e
          if e.message.include?("connection timed out")
            exception = true
          end
        end
      end

      timer_thread = Thread.new do
        # Sleep until after the timeout should have been reached
        sleep(connection_timeout + 2)
        if !exception
          thread.kill
          raise "Timeout passed without query timing out"
        end
      end

      thread.join
      timer_thread.join

      assert exception
    end
  end

  describe "Interrupts while waiting for the server" do
    before do
      skip if sqlserver_azure?
      @client = new_connection
    end

    it "should not cancel when a child process ends" do
      child = Process.detach(Process.spawn(RbConfig.ruby, "--disable-gems", "-e", "sleep 0.3"))
      rows = @client.execute("waitfor delay '00:00:02'; select 42 as [n]").each
      assert_equal [{"n" => 42}], rows
      child.join
    end

    it "should not cancel for a raise that is held back" do
      rows = nil
      thread = Thread.new do
        Thread.current.report_on_exception = false
        Thread.handle_interrupt(RuntimeError => :never) do
          rows = @client.execute("waitfor delay '00:00:02'; select 42 as [n]").each
        end
      end
      sleep 0.3
      thread.raise("held back")

      assert_raises(RuntimeError) { thread.join }
      assert_equal [{"n" => 42}], rows
    end

    it "should cancel on Thread#kill" do
      thread = Thread.new { @client.execute("waitfor delay '00:00:06'").do }
      sleep 0.3
      thread.kill

      assert thread.join(3), "the killed thread still waits for the server"
      assert_client_works(@client)
    end

    it "should cancel on Timeout" do
      assert_raises(Timeout::Error) do
        Timeout.timeout(0.3) { @client.execute("waitfor delay '00:00:06'").do }
      end
      assert_client_works(@client)
    end

    it "should not raise the outer of two timeouts after its block" do
      inner = Timeout.timeout(0.5) do
        Timeout.timeout(0.3) { @client.execute("waitfor delay '00:00:03'").do }
      rescue Timeout::Error
        :inner
      end

      assert_equal :inner, inner
      @client.execute("waitfor delay '00:00:01'").do
      assert_client_works(@client)
    end

    it "should leave no results pending when the answer comes before the cancel" do
      assert_raises(Timeout::Error) do
        Timeout.timeout(0.2) { @client.execute("waitfor delay '00:00:00.500'; select 42 as [n]").each }
      end
      assert_client_works(@client)
    end
  end

  describe "Using a client that already waits for the server" do
    before do
      skip if sqlserver_azure?
      @client = new_connection
    end

    it "should raise in a signal handler and not send its SQL later" do
      skip if ruby_windows?
      @client.execute("create table #busy (n int)").do
      error = nil
      with_signal_handler(-> {
        begin
          @client.execute("insert into #busy values (1)").do
        rescue TinyTds::Error => e
          error = e
        end
      }) do
        rows = @client.execute("waitfor delay '00:00:01'; select 42 as [n]").each
        assert_equal [{"n" => 42}], rows
      end

      assert_equal [{"n" => 0}], @client.execute(" select count(*) as [n] from #busy").each
      assert_match(/busy/, error&.message)
    end

    it "should raise in another thread and not disturb the waiting call" do
      result = @client.execute("waitfor delay '00:00:01'; select 42 as [n]")
      waiting = Thread.new { result.each }
      sleep 0.3

      [
        -> { @client.execute("select 1 as [n]") },
        -> { @client.close },
        -> { result.cancel },
        -> { result.fields },
        -> { result.do },
        -> { result.insert }
      ].each do |use|
        error = assert_raises(TinyTds::Error) { use.call }
        assert_match(/busy/, error.message)
      end

      assert_equal [{"n" => 42}], waiting.value
      assert_client_works(@client)
    end

    it "should not stay busy when the waiting call ends early" do
      assert_raises(TinyTds::Error) { @client.execute("waitfor delay '00:00:00.200'; raiserror('early', 16, 1)").do }
      assert_client_works(@client)

      assert_raises(Timeout::Error) { Timeout.timeout(0.2) { @client.execute("waitfor delay '00:00:06'").do } }
      assert_client_works(@client)

      thread = Thread.new { @client.execute("waitfor delay '00:00:06'").do }
      sleep 0.2
      thread.kill.join
      assert_client_works(@client)

      skip if ruby_windows?
      thrown = catch(:early) do
        with_signal_handler(-> { throw :early, :thrown }) { @client.execute("waitfor delay '00:00:06'").do }
      end
      assert_equal :thrown, thrown
      assert_client_works(@client)
    end

    def with_signal_handler(handler)
      previous = Signal.trap("USR1") { handler.call }
      sender = Thread.new do
        sleep 0.3
        Process.kill("USR1", Process.pid)
      end
      yield
    ensure
      sender.join
      Signal.trap("USR1", previous || "DEFAULT")
    end
  end
end
