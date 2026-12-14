defmodule Oban.Queues.WatchmanTest do
  use Oban.Case, async: true

  alias Oban.Queues.Watchman

  defmodule SlowProducer do
    use GenServer

    def start_link(delay), do: GenServer.start_link(__MODULE__, delay)

    @impl GenServer
    def init(delay), do: {:ok, delay}

    @impl GenServer
    def handle_call(:shutdown, _from, delay) do
      Process.sleep(delay)

      {:reply, :ok, delay}
    end

    def handle_call(:check, _from, delay) do
      {:reply, %{running: [1]}, delay}
    end
  end

  describe "terminate/2" do
    test "safely shutting down with missing processes" do
      opts = [
        name: WatchmanTest,
        shutdown: 1_000,
        producer: Watchman.Producer
      ]

      start_supervised!({Watchman, opts})

      assert :ok = stop_supervised(Watchman)
    end

    test "counting a slow producer against the shutdown period" do
      ref = :telemetry_test.attach_event_handlers(self(), [[:oban, :queue, :shutdown]])

      opts = [
        name: WatchmanTest,
        interval: 30,
        shutdown: 50,
        producer: start_supervised!({SlowProducer, 40}),
        queue: "alpha"
      ]

      start_supervised!({Watchman, opts})

      assert :ok = stop_supervised(Watchman)

      assert_receive {[:oban, :queue, :shutdown], ^ref, %{elapsed: 50}, %{orphaned: [1]}}
    end
  end
end
